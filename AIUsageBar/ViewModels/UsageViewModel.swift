//
//  UsageViewModel.swift
//  AIUsageBar
//
//

import AppKit
import Combine
import Foundation

enum UsageRefreshTrigger: Equatable {
    case automatic
    case userInitiated
}

@MainActor
final class UsageViewModel: ObservableObject {

    private enum StorageKey {
        static let claudeSessionKey = "claudeSessionKey"
        static let chatGPTSessionToken = "chatGPTSessionToken"
        static let chatGPTCookieHeader = "chatGPTCookieHeader"
        static let grokSessionToken = "grokSessionToken"
        static let grokCookieHeader = "grokCookieHeader"

        // 舊版 key
        static let oldChatGPTSessionToken = "chatgptSessionToken"
    }


    @Published var claude = UsageInfo()
    @Published var chatGPT = UsageInfo()
    @Published var grok = UsageInfo()
    @Published var antigravity = UsageInfo()
    @Published var statusMessage = ""
    @Published private(set) var isLoading = false
    @Published private(set) var lastUpdated: Date?


    @Published private(set) var claudeSessionKey: String = ""

    @Published private(set) var chatGPTSessionToken: String = ""

    @Published private(set) var grokSessionToken: String = ""

    @Published private(set) var antigravityEnabled: Bool = AntigravitySettings.defaultEnabled

    private var chatGPTCookieHeader = ""
    private var grokCookieHeader = ""
    private var grokHTTPAuthGeneration = GrokHTTPAuthGeneration()
    private var lanes = ProviderRefreshLaneBook()
    private var laneWaiters: [UsageProviderID: LaneWaiterBox] = [:]
    private var laneWork: [UsageProviderID: Task<Bool, Never>] = [:]
    private var wakeObserver: WorkspaceWakeObserver?
    private var wakeCoalesceTask: Task<Void, Never>?
    private var coalescedWakeExclusions: Set<UsageProviderID> = []
    private(set) var wakeTriggeredRefreshCount = 0


    private let claudeService: any ClaudeUsageFetching
    private let chatGPTService: any ChatGPTUsageFetching
    private let chatGPTCookieSource: any ChatGPTRefreshCookieSource
    private let grokService: GrokUsageFetching
    private let grokSessionRestorer: GrokSessionRestoring
    private let grokCookieSource: GrokRefreshCookieSource
    private let antigravityService: any AntigravityUsageFetching
    private let usageNotificationManager: UsageNotificationManager
    private let persistenceDefaults: UserDefaults
    private let lastGoodStore: LastGoodUsageStoring
    private let backoffStore: HTTPRateLimitBackoffStoring
    private let refreshDeadlines: ProviderRefreshDeadlines
    private let now: () -> Date
    private let wakeCoalesce: TimeInterval
    private var v2 = V2RuntimeState()

    private struct LaneWaiterBox {
        var epoch: UInt
        var waiters: [CheckedContinuation<Bool, Never>]
    }

    /// Claude last-good may be persisted, but cold-launch restore stays off
    /// until P0-5 org pinning can bind the snapshot to a stable organization.
    private static let coldLaunchRestoreProviders: Set<UsageProviderID> = [
        .chatGPT, .grok, .antigravity
    ]


    private var refreshTimer: Timer?
    private var displayExpiryTimer: Timer?
    private var resetRefreshTimer: Timer?
    private var antigravityResetRefreshTimer: Timer?
    private var resetRefreshRequests: Set<UsageCacheIdentity> = []
    private let credentialStore: KeychainManager


    init(
        claudeService: any ClaudeUsageFetching = ClaudeService(),
        chatGPTService: any ChatGPTUsageFetching = ChatGPTService(),
        chatGPTCookieSource: (any ChatGPTRefreshCookieSource)? = nil,
        grokService: GrokUsageFetching = GrokService(),
        grokSessionRestorer: GrokSessionRestoring? = nil,
        grokCookieSource: GrokRefreshCookieSource? = nil,
        antigravityService: any AntigravityUsageFetching = AntigravityService(),
        usageNotificationManager: UsageNotificationManager? = nil,
        credentialStore: KeychainManager? = nil,
        persistenceDefaults: UserDefaults? = nil,
        lastGoodStore: LastGoodUsageStoring? = nil,
        backoffStore: HTTPRateLimitBackoffStoring? = nil,
        refreshDeadlines: ProviderRefreshDeadlines = .production,
        observesWorkspaceWake: Bool? = nil,
        wakeNotificationCenter: NotificationCenter? = nil,
        wakeCoalesce: TimeInterval = 0.02,
        now: @escaping () -> Date = Date.init
    ) {

        self.credentialStore = credentialStore ?? KeychainManager(inMemory: KeychainManager.isTestProcess)
        self.claudeService = claudeService
        self.chatGPTService = chatGPTService
        self.chatGPTCookieSource = chatGPTCookieSource ?? WebSessionManager.shared
        self.grokService = grokService
        self.grokSessionRestorer =
            grokSessionRestorer ?? GrokWebKitSessionRestorer.shared
        self.grokCookieSource =
            grokCookieSource ?? WebSessionManager.shared
        self.antigravityService = antigravityService
        self.usageNotificationManager =
            usageNotificationManager ?? UsageNotificationManager()
        let defaults = persistenceDefaults ?? {
            if KeychainManager.isTestProcess {
                return UserDefaults(suiteName: "aiusgbar.tests.\(UUID().uuidString)") ?? .standard
            }
            return .standard
        }()
        self.persistenceDefaults = defaults
        self.antigravityEnabled = defaults.object(forKey: AntigravitySettings.isEnabledKey) != nil
            ? defaults.bool(forKey: AntigravitySettings.isEnabledKey)
            : AntigravitySettings.defaultEnabled
        self.lastGoodStore = lastGoodStore ?? LastGoodUsageStore(defaults: defaults)
        self.backoffStore = backoffStore ?? HTTPRateLimitBackoffStore(defaults: defaults)
        self.refreshDeadlines = refreshDeadlines
        self.now = now
        self.wakeCoalesce = max(0, wakeCoalesce)

        if !KeychainManager.isTestProcess { migrateToKeychain() }

        self.claudeSessionKey =
            self.credentialStore.read(
                StorageKey.claudeSessionKey
            ) ?? ""

        let savedChatGPTToken =
            self.credentialStore.read(
                StorageKey.chatGPTSessionToken
            ) ?? ""

        self.chatGPTSessionToken = savedChatGPTToken
        self.chatGPTCookieHeader =
            self.credentialStore.read(
                StorageKey.chatGPTCookieHeader
            ) ?? {
                guard !savedChatGPTToken.isEmpty else {
                    return ""
                }

                return "__Secure-next-auth.session-token=\(savedChatGPTToken)"
            }()

        let savedGrokToken =
            self.credentialStore.read(
                StorageKey.grokSessionToken
            ) ?? ""

        self.grokSessionToken = savedGrokToken
        self.grokCookieHeader =
            self.credentialStore.read(
                StorageKey.grokCookieHeader
            ) ?? {
                guard !savedGrokToken.isEmpty else {
                    return ""
                }

                return "sso=\(savedGrokToken)"
            }()

        restorePersistedLastGoodIfNeeded(now: now())

        if observesWorkspaceWake ?? !KeychainManager.isTestProcess {
            wakeObserver = WorkspaceWakeObserver(
                center: wakeNotificationCenter ?? NSWorkspace.shared.notificationCenter
            ) { [weak self] in
                self?.handleWake()
            }
        }

        if !KeychainManager.isTestProcess { startAutoRefresh() }
    }


    deinit {
        displayExpiryTimer?.invalidate()
        refreshTimer?.invalidate()
        resetRefreshTimer?.invalidate()
        antigravityResetRefreshTimer?.invalidate()
        wakeCoalesceTask?.cancel()
    }



    // MARK: - Keychain Migration

    private func migrateToKeychain() {

        let defaults = UserDefaults.standard


        // Claude

        if self.credentialStore.read(
            StorageKey.claudeSessionKey
        ) == nil {

            if let oldValue = defaults.string(
                forKey: StorageKey.claudeSessionKey
            ) {

                self.credentialStore.save(
                    oldValue,
                    forKey: StorageKey.claudeSessionKey
                )

                defaults.removeObject(
                    forKey: StorageKey.claudeSessionKey
                )
            }
        }


        // ChatGPT 新 key

        if self.credentialStore.read(
            StorageKey.chatGPTSessionToken
        ) == nil {


            let newValue =
            defaults.string(
                forKey: StorageKey.chatGPTSessionToken
            )


            let oldValue =
            defaults.string(
                forKey: StorageKey.oldChatGPTSessionToken
            )


            if let token = newValue ?? oldValue {

                self.credentialStore.save(
                    token,
                    forKey: StorageKey.chatGPTSessionToken
                )


                defaults.removeObject(
                    forKey: StorageKey.chatGPTSessionToken
                )

                defaults.removeObject(
                    forKey: StorageKey.oldChatGPTSessionToken
                )
            }
        }
    }



    // MARK: - Login / Logout

    func setClaudeSessionKey(_ value: String) {
        let identityChanged = claudeSessionKey != value
        if identityChanged {
            let hadFlight = lanes.isInFlight(.claude)
            abortProviderLane(.claude)
            claude = UsageInfo()
            usageNotificationManager.resetTracking(for: .claude)
            let previousAccountKey = UsageIdentity.accountKey(from: claudeSessionKey)
            v2.invalidateProvider(
                .claude,
                accountKey: previousAccountKey
            )
            if let previousAccountKey {
                lastGoodStore.remove(provider: .claude, accountKey: previousAccountKey)
                backoffStore.clear(provider: .claude, accountKey: previousAccountKey)
            }
            resetRefreshRequests = Set(resetRefreshRequests.filter { $0.provider != .claude })
            scheduleNextResetRefresh()
            claudeSessionKey = value
            persistClaudeSessionKey(value)
            if hadFlight, !value.isEmpty {
                requestRefresh(.claude)
            }
            return
        }

        claudeSessionKey = value
        persistClaudeSessionKey(value)
        if !value.isEmpty {
            surfaceBackoffStatus(provider: .claude, providerName: "Claude")
        }
    }

    private func persistClaudeSessionKey(_ value: String) {
        if value.isEmpty {

            self.credentialStore.delete(
                StorageKey.claudeSessionKey
            )

        } else {

            self.credentialStore.save(
                value,
                forKey: StorageKey.claudeSessionKey
            )
        }
    }



    func setChatGPTSessionToken(_ value: String) {

        setChatGPTCredential(
            WebCredential(
                cookieName: "__Secure-next-auth.session-token",
                value: value,
                cookieHeader: "__Secure-next-auth.session-token=\(value)"
            )
        )
    }

    func setChatGPTCredential(_ credential: WebCredential) {
        let identityChanged =
            chatGPTSessionToken != credential.value
            || chatGPTCookieHeader != credential.cookieHeader
        if identityChanged {
            let hadFlight = lanes.isInFlight(.chatGPT)
            abortProviderLane(.chatGPT)
            chatGPT = UsageInfo()
            usageNotificationManager.resetTracking(for: .chatGPT)
            let previousAccountKey = UsageIdentity.accountKey(from: chatGPTSessionToken)
            v2.invalidateProvider(
                .chatGPT,
                accountKey: previousAccountKey
            )
            if let previousAccountKey {
                lastGoodStore.remove(provider: .chatGPT, accountKey: previousAccountKey)
                backoffStore.clear(provider: .chatGPT, accountKey: previousAccountKey)
            }
            resetRefreshRequests = Set(resetRefreshRequests.filter { $0.provider != .chatGPT })
            scheduleNextResetRefresh()
            persistChatGPTCredential(credential)
            if hadFlight, !credential.value.isEmpty {
                requestRefresh(.chatGPT)
            }
            return
        }

        persistChatGPTCredential(credential)
        if !credential.value.isEmpty {
            surfaceBackoffStatus(provider: .chatGPT, providerName: "ChatGPT")
        }
    }

    private func persistChatGPTCredential(_ credential: WebCredential) {
        chatGPTSessionToken = credential.value
        chatGPTCookieHeader = credential.cookieHeader

        if credential.value.isEmpty {

            self.credentialStore.delete(
                StorageKey.chatGPTSessionToken
            )
            self.credentialStore.delete(
                StorageKey.chatGPTCookieHeader
            )

        } else {

            self.credentialStore.save(
                credential.value,
                forKey: StorageKey.chatGPTSessionToken
            )
            self.credentialStore.save(
                credential.cookieHeader,
                forKey: StorageKey.chatGPTCookieHeader
            )
        }
    }

    func setGrokSessionToken(_ value: String) {

        setGrokCredential(
            WebCredential(
                cookieName: "sso",
                value: value,
                cookieHeader: "sso=\(value)"
            )
        )
    }

    var grokHTTPAuthGenerationValue: UInt {
        grokHTTPAuthGeneration.value
    }

    func setGrokCredential(_ credential: WebCredential) {
        let previousToken = grokSessionToken
        let previousHeader = grokCookieHeader
        let identityChanged =
            previousToken != credential.value || previousHeader != credential.cookieHeader

        if !identityChanged {
            if !credential.value.isEmpty {
                surfaceBackoffStatus(provider: .grok, providerName: "Grok")
                if skipDueToBackoff(
                    provider: .grok,
                    accountKey: UsageIdentity.accountKey(from: credential.value)
                ) {
                    requestRefresh(.grok)
                }
            }
            return
        }

        abortProviderLane(.grok)
        grokHTTPAuthGeneration.invalidate()
        let previousAccountKey = UsageIdentity.accountKey(from: previousToken)
        v2.invalidateProvider(
            .grok,
            accountKey: previousAccountKey
        )
        if let previousAccountKey {
            lastGoodStore.remove(provider: .grok, accountKey: previousAccountKey)
            backoffStore.clear(provider: .grok, accountKey: previousAccountKey)
        }
        resetRefreshRequests = Set(resetRefreshRequests.filter { $0.provider != .grok })
        scheduleNextResetRefresh()

        grokSessionToken = credential.value
        grokCookieHeader = credential.cookieHeader

        if credential.value.isEmpty {
            grok = UsageInfo()

            self.credentialStore.delete(
                StorageKey.grokSessionToken
            )
            self.credentialStore.delete(
                StorageKey.grokCookieHeader
            )
            grokSessionRestorer.reset()
            usageNotificationManager.resetTracking(for: .grok)
        } else {
            self.credentialStore.save(
                credential.value,
                forKey: StorageKey.grokSessionToken
            )
            self.credentialStore.save(
                credential.cookieHeader,
                forKey: StorageKey.grokCookieHeader
            )

            grok = UsageInfo()
            grokSessionRestorer.reset()
            usageNotificationManager.resetTracking(for: .grok)
            requestRefreshAll()
        }
    }

    func setAntigravityEnabled(_ enabled: Bool) {
        guard antigravityEnabled != enabled else {
            return
        }

        antigravityEnabled = enabled
        persistenceDefaults.set(enabled, forKey: AntigravitySettings.isEnabledKey)

        if enabled {
            antigravity = UsageInfo()
            requestRefresh(.antigravity)
        } else {
            abortProviderLane(.antigravity)
            antigravity = UsageInfo()
            usageNotificationManager.resetTracking(for: .antigravity)
            let accountKey = AntigravityProductionUsageSource.localCLIAccountKey
            v2.invalidateProvider(.antigravity, accountKey: accountKey)
            lastGoodStore.remove(provider: .antigravity, accountKey: accountKey)
            resetRefreshRequests = Set(resetRefreshRequests.filter { $0.provider != .antigravity })
            scheduleDisplayExpiry(now: now())
            scheduleAntigravityResetRefresh(now: now())
            clearStatusMessage(for: "Antigravity")
        }
    }



    // MARK: - Refresh

    func refreshAll(trigger: UsageRefreshTrigger = .automatic) async {
        async let chatGPTRefresh: Bool = refreshLane(.chatGPT)
        async let claudeRefresh: Bool = refreshLane(.claude)
        async let antigravityRefresh: Bool = antigravityEnabled ? refreshLane(.antigravity) : false

        // A manual click during an in-flight automatic Grok refresh waits for
        // that cycle, then gets its own explicit opportunity to clear a latch.
        if trigger == .userInitiated, lanes.isInFlight(.grok) {
            _ = await refreshLane(.grok)
        }

        let manualLatchReset = trigger == .userInitiated
            && v2.grokRecovery.resetRequiresUserActionForManualRefresh()
        ProviderSessionDiagnostics.record(
            ProviderSessionDiagnosticEvent(
                provider: .grok,
                stage: .manualLatchReset,
                httpStatus: nil,
                storedCredentialPresent: !grokSessionToken.isEmpty,
                webKitCredentialPresent: nil,
                credentialDiffers: nil,
                reconciliationAttempted: nil,
                recoveryState: v2.grokRecovery.state,
                manualLatchReset: manualLatchReset,
                retryCount: 0,
                responseClass: .success,
                finalClass: manualLatchReset ? .manualReset : .noManualResetNeeded
            )
        )

        // Keep Grok on this MainActor task so WKWebsiteDataStore.default()
        // first-touch cannot start on a child executor. ChatGPT/Claude remain
        // independently coalesced and can complete while Grok is in flight.
        let grokSucceeded = await refreshLane(
            .grok,
            manualGrokLatchReset: manualLatchReset
        )
        let (chatGPTSucceeded, claudeSucceeded, antigravitySucceeded) = await (
            chatGPTRefresh,
            claudeRefresh,
            antigravityRefresh
        )
        _ = (claudeSucceeded, chatGPTSucceeded, grokSucceeded, antigravitySucceeded)
    }

    func handleWake() {
        let providers = Set([
            UsageProviderID.chatGPT, .claude, .grok, .antigravity
        ].filter { lanes.isInFlight($0) })
        coalescedWakeExclusions.formUnion(providers)
        wakeCoalesceTask?.cancel()
        wakeCoalesceTask = Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            let delay = BoundedAsyncWait.nanoseconds(for: self.wakeCoalesce)
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled else {
                return
            }
            let excluded = self.coalescedWakeExclusions
            self.coalescedWakeExclusions.removeAll()
            self.wakeTriggeredRefreshCount += 1
            await self.refreshWakeLanes(excluding: excluded)
        }
    }

    func invalidateWakeObserver() {
        wakeObserver?.invalidate()
        wakeObserver = nil
        wakeCoalesceTask?.cancel()
        wakeCoalesceTask = nil
        coalescedWakeExclusions.removeAll()
    }

    func isProviderInFlight(_ provider: UsageProviderID) -> Bool {
        lanes.isInFlight(provider)
    }

    private func requestRefreshAll() {
        isLoading = true
        Task { @MainActor [weak self] in
            await self?.refreshAll()
        }
    }

    private func requestRefresh(_ provider: UsageProviderID) {
        isLoading = true
        Task { @MainActor [weak self] in
            _ = await self?.refreshLane(provider)
        }
    }

    private func refreshWakeLanes(excluding excluded: Set<UsageProviderID>) async {
        async let chatGPTRefresh = refreshWakeLane(.chatGPT, excluding: excluded)
        async let claudeRefresh = refreshWakeLane(.claude, excluding: excluded)
        async let antigravityRefresh = antigravityEnabled
            ? refreshWakeLane(.antigravity, excluding: excluded)
            : false

        let grokSucceeded: Bool
        if excluded.contains(.grok) {
            grokSucceeded = false
        } else {
            grokSucceeded = await refreshLane(.grok)
        }

        let (chatGPTSucceeded, claudeSucceeded, antigravitySucceeded) = await (
            chatGPTRefresh,
            claudeRefresh,
            antigravityRefresh
        )
        _ = (chatGPTSucceeded, claudeSucceeded, grokSucceeded, antigravitySucceeded)
    }

    private func refreshWakeLane(
        _ provider: UsageProviderID,
        excluding excluded: Set<UsageProviderID>
    ) async -> Bool {
        guard !excluded.contains(provider) else {
            return false
        }
        return await refreshLane(provider)
    }

    private func refreshLane(
        _ provider: UsageProviderID,
        manualGrokLatchReset: Bool = false
    ) async -> Bool {
        if lanes.isInFlight(provider) {
            return await withCheckedContinuation { continuation in
                let epoch = lanes.currentEpoch(provider)
                if var box = laneWaiters[provider], box.epoch == epoch {
                    box.waiters.append(continuation)
                    laneWaiters[provider] = box
                } else {
                    laneWaiters[provider] = LaneWaiterBox(epoch: epoch, waiters: [continuation])
                }
            }
        }

        let epoch = lanes.begin(provider)
        isLoading = true
        let result = await executeLane(
            provider,
            epoch: epoch,
            manualGrokLatchReset: manualGrokLatchReset
        )
        finishLane(provider, epoch: epoch)
        resumeLaneWaiters(provider, epoch: epoch, result: result)
        return result
    }

    private func finishLane(_ provider: UsageProviderID, epoch: UInt) {
        lanes.finish(provider, epoch: epoch)
        isLoading = lanes.anyInFlight
    }

    private func resumeLaneWaiters(
        _ provider: UsageProviderID,
        epoch: UInt,
        result: Bool
    ) {
        guard let box = laneWaiters[provider], box.epoch == epoch else {
            return
        }
        laneWaiters[provider] = nil
        for waiter in box.waiters {
            waiter.resume(returning: result)
        }
    }

    private func abortProviderLane(_ provider: UsageProviderID) {
        let epoch = lanes.currentEpoch(provider)
        lanes.abort(provider)
        laneWork[provider]?.cancel()
        laneWork[provider] = nil
        resumeLaneWaiters(provider, epoch: epoch, result: false)
        if provider == .grok {
            v2.grokRecovery.abortInFlightRecovery()
        }
        isLoading = lanes.anyInFlight
    }

    private func executeLane(
        _ provider: UsageProviderID,
        epoch: UInt,
        manualGrokLatchReset: Bool
    ) async -> Bool {
        let timeout = refreshDeadlines.timeout(for: provider)
        let work = Task { @MainActor in
            await self.performLane(
                provider,
                epoch: epoch,
                manualGrokLatchReset: manualGrokLatchReset
            )
        }
        laneWork[provider] = work
        defer {
            if laneWork[provider] == work {
                laneWork[provider] = nil
            }
        }

        let winner = await BoundedAsyncWait.race(timeout: timeout, work: work)
        switch winner {
        case .finished(let succeeded):
            return succeeded
        case .timedOut:
            work.cancel()
            if lanes.claim(provider, epoch: epoch, success: false) {
                if provider == .grok {
                    v2.grokRecovery.abortInFlightRecovery()
                }
                applyDeadlineOutcome(provider)
                evaluateNotifications()
                return false
            }
            return lanes.claimedSuccess(provider, epoch: epoch)
        }
    }

    private func performLane(
        _ provider: UsageProviderID,
        epoch: UInt,
        manualGrokLatchReset: Bool
    ) async -> Bool {
        switch provider {
        case .chatGPT:
            return await refreshChatGPT(epoch: epoch)
        case .claude:
            return await refreshClaude(epoch: epoch)
        case .grok:
            return await refreshGrok(
                epoch: epoch,
                manualGrokLatchReset: manualGrokLatchReset
            )
        case .antigravity:
            return await refreshAntigravity(epoch: epoch)
        default:
            return false
        }
    }

    private func applyDeadlineOutcome(_ provider: UsageProviderID) {
        let error = ProviderRefreshTimeoutError.timedOut
        switch provider {
        case .chatGPT:
            applyFailureState(&chatGPT, providerName: "ChatGPT", error: error)
        case .claude:
            applyFailureState(&claude, providerName: "Claude", error: error)
        case .grok:
            applyFailureState(&grok, providerName: "Grok", error: error)
        case .antigravity:
            applyAntigravityFailure(AntigravityServiceError.timedOut)
        default:
            break
        }
    }

    private func applyFailureState(
        _ info: inout UsageInfo,
        providerName: String,
        error: Error
    ) {
        if let nextState = UsageRefreshStatePolicy.state(afterFailure: info, error: error, now: now()) {
            info = nextState
            let message = nextState.errorMessage ?? L10n.updateFailed
            statusMessage = L10n.providerError(providerName, message)
        }
    }

    private func currentAccountKey(for provider: UsageProviderID) -> String? {
        switch provider {
        case .chatGPT:
            return UsageIdentity.accountKey(from: chatGPTSessionToken)
        case .claude:
            return UsageIdentity.accountKey(from: claudeSessionKey)
        case .grok:
            return UsageIdentity.accountKey(from: grokSessionToken)
        case .antigravity:
            return antigravityEnabled ? AntigravityProductionUsageSource.localCLIAccountKey : nil
        default:
            return nil
        }
    }

    private func canCommit(
        provider: UsageProviderID,
        epoch: UInt,
        capturedGeneration: UInt,
        expectedAccountKey: String?
    ) -> Bool {
        guard lanes.isCurrent(provider, epoch: epoch) else {
            return false
        }
        let generationMatches: Bool
        switch provider {
        case .chatGPT:
            generationMatches = v2.chatGPTRecovery.shouldCommit(captured: capturedGeneration)
        case .claude:
            generationMatches = v2.claudeRecovery.shouldCommit(captured: capturedGeneration)
        case .grok:
            generationMatches = true
        case .antigravity:
            generationMatches = antigravityEnabled && v2.antigravityRecovery.shouldCommit(captured: capturedGeneration)
        default:
            generationMatches = false
        }
        guard generationMatches else {
            return false
        }
        return currentAccountKey(for: provider) == expectedAccountKey
    }

    private func skipDueToBackoff(provider: UsageProviderID, accountKey: String?) -> Bool {
        guard let accountKey else {
            return false
        }
        return backoffStore.isBackingOff(
            provider: provider,
            accountKey: accountKey,
            now: now()
        )
    }

    private func recordRateLimitIfNeeded(
        provider: UsageProviderID,
        accountKey: String?,
        error: Error
    ) {
        guard error.isRateLimitedError, let accountKey else {
            return
        }
        backoffStore.record(
            provider: provider,
            accountKey: accountKey,
            retryAfter: error.rateLimitedRetryAfter,
            now: now()
        )
    }

    private func recordWeeklyRateLimit(
        provider: UsageProviderID,
        accountKey: String?,
        retryAfter: TimeInterval?
    ) {
        guard let accountKey else {
            return
        }
        backoffStore.record(
            provider: provider,
            accountKey: accountKey,
            retryAfter: retryAfter,
            now: now()
        )
    }

    private func forgetResetRefresh(for provider: UsageProviderID) {
        resetRefreshRequests = Set(resetRefreshRequests.filter { $0.provider != provider })
    }

    private func surfaceBackoffStatus(
        provider: UsageProviderID,
        providerName: String,
        accountKey: String? = nil
    ) {
        let key = accountKey ?? currentAccountKey(for: provider)
        guard let key,
              let until = backoffStore.backoffUntil(provider: provider, accountKey: key, now: now()) else {
            return
        }
        let seconds = max(1, Int(ceil(until.timeIntervalSince(now()))))
        statusMessage = L10n.rateLimitedRetry(providerName, seconds)
    }

    private func clearBackoff(provider: UsageProviderID, accountKey: String?) {
        guard let accountKey else {
            return
        }
        backoffStore.clear(provider: provider, accountKey: accountKey)
    }

    private func evaluateNotifications() {
        let snapshots = v2.lastSnapshots.filter {
            !v2.restoredFromPersistence.contains($0.key)
                && ($0.key != .antigravity || antigravityEnabled)
        }
        usageNotificationManager.evaluate(
            claude: claude,
            chatGPT: chatGPT,
            grok: grok,
            antigravity: antigravityEnabled ? antigravity : UsageInfo(),
            snapshots: snapshots
        )
    }

    private func restorePersistedLastGoodIfNeeded(now: Date = Date()) {
        restorePersistedLastGood(for: .chatGPT, now: now)
        restorePersistedLastGood(for: .grok, now: now)
        if antigravityEnabled {
            restorePersistedLastGood(for: .antigravity, now: now)
        }
        // Claude disk restore is intentionally skipped until P0-5 org pinning
        // can bind usage to a stable organization. Persistence still runs after
        // a verified network commit so the data is ready once org pin lands.
    }

    private func restorePersistedLastGood(for provider: UsageProviderID, now: Date) {
        guard Self.coldLaunchRestoreProviders.contains(provider) else {
            return
        }
        guard let accountKey = currentAccountKey(for: provider),
              let snapshot = lastGoodStore.load(provider: provider, accountKey: accountKey) else {
            return
        }
        guard v2.restoreLastGood(snapshot, expectedAccountKey: accountKey, now: now) else {
            return
        }
        guard let info = UsageInfoFromSnapshot.make(snapshot, stale: true, now: now) else {
            v2.invalidateProvider(provider, accountKey: accountKey)
            return
        }
        switch provider {
        case .chatGPT:
            chatGPT = info
        case .claude:
            claude = info
        case .grok:
            grok = info
        case .antigravity:
            antigravity = info
        default:
            break
        }
        if provider == .antigravity {
            scheduleDisplayExpiry(now: now)
            scheduleAntigravityResetRefresh(now: now)
        } else {
            scheduleNextResetRefresh(now: now)
        }
    }

    private func grokCookiesBounded() async -> [HTTPCookie] {
        let timeout = refreshDeadlines.cookieStore
        let source = grokCookieSource
        let work = Task { @MainActor in
            await source.grokCookies()
        }
        switch await BoundedAsyncWait.race(timeout: timeout, work: work) {
        case .finished(let cookies):
            return cookies
        case .timedOut:
            return []
        }
    }



    // MARK: - Auto Refresh

    private func startAutoRefresh() {

        refreshTimer?.invalidate()


        resetRefreshTimer?.invalidate()
        resetRefreshTimer = nil
        antigravityResetRefreshTimer?.invalidate()
        antigravityResetRefreshTimer = nil
        refreshTimer = Timer.scheduledTimer(
            withTimeInterval: 600,
            repeats: true
        ) { [weak self] _ in


            guard let self else {
                return
            }


            Task {
                await self.refreshAll()
            }

        }
        scheduleNextResetRefresh()
        scheduleAntigravityResetRefresh()
    }



    // MARK: - Claude

    private func refreshClaude(epoch: UInt) async -> Bool {

        let key =
        claudeSessionKey
            .trimmingCharacters(
                in: .whitespacesAndNewlines
            )


        guard !key.isEmpty else {

            claude = UsageInfo(
                errorMessage: L10n.notSignedIn
            )

            return false
        }

        let expectedAccountKey = UsageIdentity.accountKey(from: key)
        if skipDueToBackoff(provider: .claude, accountKey: expectedAccountKey) {
            forgetResetRefresh(for: .claude)
            surfaceBackoffStatus(
                provider: .claude,
                providerName: "Claude",
                accountKey: expectedAccountKey
            )
            return false
        }

        let captured = v2.claudeRecovery.generation
        v2.noteFetch(.claude)
        let source = ClaudeProductionUsageSource(
            service: claudeService,
            sessionKey: key
        )

        do {
            let snapshot = try await source.fetchSnapshot()
            guard canCommit(
                provider: .claude,
                epoch: epoch,
                capturedGeneration: captured,
                expectedAccountKey: expectedAccountKey
            ) else {
                return false
            }
            guard let usage = source.lastUsage else {
                return false
            }

            try Task.checkCancellation()
            guard canCommit(
                provider: .claude,
                epoch: epoch,
                capturedGeneration: captured,
                expectedAccountKey: expectedAccountKey
            ) else {
                return false
            }
            guard lanes.claim(.claude, epoch: epoch, success: true) else {
                return false
            }
            guard commitV2Snapshot(snapshot, now: now()) else { throw AIUsageServiceError.invalidPayload("Claude") }
            finishLane(.claude, epoch: epoch)
            applyClaude(usage, observedAt: snapshot.asOf)
            clearBackoff(provider: .claude, accountKey: expectedAccountKey)
            evaluateNotifications()
            lastUpdated = now()
            return true
        } catch {
            guard canCommit(
                provider: .claude,
                epoch: epoch,
                capturedGeneration: captured,
                expectedAccountKey: expectedAccountKey
            ) else {
                return false
            }
            recordRateLimitIfNeeded(
                provider: .claude,
                accountKey: expectedAccountKey,
                error: error
            )
            applyFailureState(&claude, providerName: "Claude", error: error)
            evaluateNotifications()
            return false
        }
    }



    // MARK: - ChatGPT

    private func refreshChatGPT(epoch: UInt) async -> Bool {

        let token =
        chatGPTSessionToken
            .trimmingCharacters(
                in: .whitespacesAndNewlines
            )


        guard !token.isEmpty else {

            chatGPT = UsageInfo(
                errorMessage: L10n.notSignedIn
            )

            return false
        }

        let expectedAccountKey = UsageIdentity.accountKey(from: token)
        if skipDueToBackoff(provider: .chatGPT, accountKey: expectedAccountKey) {
            forgetResetRefresh(for: .chatGPT)
            surfaceBackoffStatus(
                provider: .chatGPT,
                providerName: "ChatGPT",
                accountKey: expectedAccountKey
            )
            return false
        }

        let captured = v2.chatGPTRecovery.generation
        v2.noteFetch(.chatGPT)
        return await fetchChatGPTUsage(
            token: token,
            cookieHeader: chatGPTCookieHeader.isEmpty
                ? "__Secure-next-auth.session-token=\(token)"
                : chatGPTCookieHeader,
            capturedGeneration: captured,
            expectedAccountKey: expectedAccountKey,
            epoch: epoch,
            retryCount: 0
        )
    }

    private func fetchChatGPTUsage(
        token: String,
        cookieHeader: String,
        capturedGeneration: UInt,
        expectedAccountKey: String?,
        epoch: UInt,
        retryCount: Int
    ) async -> Bool {
        let source = ChatGPTProductionUsageSource(
            service: chatGPTService,
            cookieHeader: cookieHeader,
            accountCredential: token
        )

        do {
            let snapshot = try await source.fetchSnapshot()
            guard canCommit(
                provider: .chatGPT,
                epoch: epoch,
                capturedGeneration: capturedGeneration,
                expectedAccountKey: expectedAccountKey
            ) else {
                return false
            }
            guard let usage = source.lastUsage else {
                return false
            }

            try Task.checkCancellation()
            guard canCommit(
                provider: .chatGPT,
                epoch: epoch,
                capturedGeneration: capturedGeneration,
                expectedAccountKey: expectedAccountKey
            ) else {
                return false
            }
            guard lanes.claim(.chatGPT, epoch: epoch, success: true) else {
                return false
            }
            guard commitV2Snapshot(snapshot, now: now()) else { throw AIUsageServiceError.invalidPayload("ChatGPT") }
            finishLane(.chatGPT, epoch: epoch)
            applyChatGPT(usage, observedAt: snapshot.asOf)
            clearBackoff(provider: .chatGPT, accountKey: expectedAccountKey)
            evaluateNotifications()
            lastUpdated = now()
            logChatGPTDiagnostic(
                stage: retryCount == 0 ? .initialRequest : .retryRequest,
                error: nil,
                storedCredentialPresent: !token.isEmpty,
                webKitCredentialPresent: nil,
                credentialDiffers: nil,
                reconciliationAttempted: retryCount > 0,
                retryCount: retryCount,
                finalClass: .success
            )
            return true
        } catch {
            guard canCommit(
                provider: .chatGPT,
                epoch: epoch,
                capturedGeneration: capturedGeneration,
                expectedAccountKey: expectedAccountKey
            ) else {
                return false
            }

            let isProvider401 = Self.isChatGPTProviderUnauthorized(error)
            let responseClass = ProviderSessionDiagnostics.responseClass(for: error)
            if isProvider401, retryCount == 0 {
                let webKitCookies = await chatGPTCookieSource.chatGPTCookies()
                guard canCommit(
                    provider: .chatGPT,
                    epoch: epoch,
                    capturedGeneration: capturedGeneration,
                    expectedAccountKey: expectedAccountKey
                ) else {
                    return false
                }

                let webKitCredential = WebLoginProvider.chatGPT.credential(from: webKitCookies)
                let usableWebKitCredential = webKitCredential.flatMap { credential in
                    credential.value.isEmpty || credential.cookieHeader.isEmpty
                        ? nil
                        : credential
                }
                let differs = usableWebKitCredential.map {
                    $0.value != token || $0.cookieHeader != cookieHeader
                }
                logChatGPTDiagnostic(
                    stage: .webKitCredentialRead,
                    error: error,
                    storedCredentialPresent: !token.isEmpty,
                    webKitCredentialPresent: usableWebKitCredential != nil,
                    credentialDiffers: differs,
                    reconciliationAttempted: differs == true,
                    retryCount: retryCount,
                    finalClass: usableWebKitCredential == nil
                        ? .noMatchingWebKitCredential
                        : (differs == true ? .credentialReconciled : .identicalCredential)
                )

                if differs != true {
                    logChatGPTDiagnostic(
                        stage: .credentialReconciliation,
                        error: error,
                        storedCredentialPresent: !token.isEmpty,
                        webKitCredentialPresent: usableWebKitCredential != nil,
                        credentialDiffers: false,
                        reconciliationAttempted: false,
                        retryCount: retryCount,
                        finalClass: .loginExpired
                    )
                }

                if let usableWebKitCredential, differs == true {
                    reconcileChatGPTCredentialDuringRefresh(usableWebKitCredential)
                    let reconciledToken = chatGPTSessionToken
                    let reconciledAccountKey = UsageIdentity.accountKey(from: reconciledToken)
                    let reconciledGeneration = v2.chatGPTRecovery.generation
                    logChatGPTDiagnostic(
                        stage: .credentialReconciliation,
                        error: error,
                        storedCredentialPresent: !reconciledToken.isEmpty,
                        webKitCredentialPresent: true,
                        credentialDiffers: true,
                        reconciliationAttempted: true,
                        retryCount: retryCount,
                        finalClass: .credentialReconciled
                    )
                    return await fetchChatGPTUsage(
                        token: reconciledToken,
                        cookieHeader: chatGPTCookieHeader,
                        capturedGeneration: reconciledGeneration,
                        expectedAccountKey: reconciledAccountKey,
                        epoch: epoch,
                        retryCount: 1
                    )
                }
            } else {
                let finalClass: SessionDiagnosticFinalClass
                switch responseClass {
                case .unauthorized:
                    finalClass = retryCount > 0 ? .retryUnauthorized : .loginExpired
                case .forbidden:
                    finalClass = .forbidden
                case .rateLimited:
                    finalClass = .rateLimited
                case .network:
                    finalClass = .network
                case .parse:
                    finalClass = .parse
                case .localCredentialMismatch:
                    finalClass = .localCredentialMismatch
                case .wafHTML:
                    finalClass = .waf
                default:
                    finalClass = .otherFailure
                }
                logChatGPTDiagnostic(
                    stage: retryCount == 0 ? .initialRequest : .retryRequest,
                    error: error,
                    storedCredentialPresent: !token.isEmpty,
                    webKitCredentialPresent: nil,
                    credentialDiffers: nil,
                    reconciliationAttempted: retryCount > 0,
                    retryCount: retryCount,
                    finalClass: finalClass
                )
            }

            recordRateLimitIfNeeded(
                provider: .chatGPT,
                accountKey: expectedAccountKey,
                error: error
            )
            applyFailureState(&chatGPT, providerName: "ChatGPT", error: error)
            evaluateNotifications()
            return false
        }
    }

    private static func isChatGPTProviderUnauthorized(_ error: Error) -> Bool {
        guard let serviceError = error as? AIUsageServiceError,
              case .httpStatus("ChatGPT", 401) = serviceError else {
            return false
        }
        return true
    }

    /// Persists the new WebKit credential through the same Keychain-backed
    /// path as login, while keeping this provider lane alive for its one retry.
    private func reconcileChatGPTCredentialDuringRefresh(_ credential: WebCredential) {
        let previousAccountKey = UsageIdentity.accountKey(from: chatGPTSessionToken)
        chatGPT = UsageInfo()
        usageNotificationManager.resetTracking(for: .chatGPT)
        v2.invalidateProvider(.chatGPT, accountKey: previousAccountKey)
        if let previousAccountKey {
            lastGoodStore.remove(provider: .chatGPT, accountKey: previousAccountKey)
            backoffStore.clear(provider: .chatGPT, accountKey: previousAccountKey)
        }
        resetRefreshRequests = Set(resetRefreshRequests.filter { $0.provider != .chatGPT })
        scheduleNextResetRefresh()
        persistChatGPTCredential(credential)
    }

    private func logChatGPTDiagnostic(
        stage: SessionDiagnosticStage,
        error: Error?,
        storedCredentialPresent: Bool?,
        webKitCredentialPresent: Bool?,
        credentialDiffers: Bool?,
        reconciliationAttempted: Bool?,
        retryCount: Int,
        finalClass: SessionDiagnosticFinalClass
    ) {
        ProviderSessionDiagnostics.record(
            ProviderSessionDiagnosticEvent(
                provider: .chatGPT,
                stage: stage,
                httpStatus: error.flatMap(ProviderSessionDiagnostics.httpStatus(for:)),
                storedCredentialPresent: storedCredentialPresent,
                webKitCredentialPresent: webKitCredentialPresent,
                credentialDiffers: credentialDiffers,
                reconciliationAttempted: reconciliationAttempted,
                recoveryState: v2.chatGPTRecovery.state,
                manualLatchReset: nil,
                retryCount: retryCount,
                responseClass: error.map(ProviderSessionDiagnostics.responseClass(for:)) ?? .success,
                finalClass: finalClass
            )
        )
    }

    private func logGrokDiagnostic(
        stage: SessionDiagnosticStage,
        error: Error?,
        webKitCredentialPresent: Bool?,
        manualLatchReset: Bool,
        retryCount: Int,
        finalClass: SessionDiagnosticFinalClass
    ) {
        ProviderSessionDiagnostics.record(
            ProviderSessionDiagnosticEvent(
                provider: .grok,
                stage: stage,
                httpStatus: error.flatMap(ProviderSessionDiagnostics.httpStatus(for:)),
                storedCredentialPresent: !grokSessionToken.isEmpty,
                webKitCredentialPresent: webKitCredentialPresent,
                credentialDiffers: nil,
                reconciliationAttempted: nil,
                recoveryState: v2.grokRecovery.state,
                manualLatchReset: manualLatchReset,
                retryCount: retryCount,
                responseClass: error.map(ProviderSessionDiagnostics.responseClass(for:)) ?? .success,
                finalClass: finalClass
            )
        )
    }



    // MARK: - Grok

    private func refreshGrok(
        epoch: UInt,
        manualGrokLatchReset: Bool
    ) async -> Bool {

        let token =
        grokSessionToken
            .trimmingCharacters(
                in: .whitespacesAndNewlines
            )


        guard !token.isEmpty else {

            grok = UsageInfo(
                errorMessage: L10n.notSignedIn
            )

            return false
        }

        let expectedAccountKey = UsageIdentity.accountKey(from: token)
        if skipDueToBackoff(provider: .grok, accountKey: expectedAccountKey) {
            forgetResetRefresh(for: .grok)
            surfaceBackoffStatus(
                provider: .grok,
                providerName: "Grok",
                accountKey: expectedAccountKey
            )
            return false
        }


        let fallbackHeader = grokCookieHeader.isEmpty
            ? "sso=\(token)"
            : grokCookieHeader
        let authGeneration = grokHTTPAuthGeneration.value

        return await fetchGrokUsage(
            fallbackHeader: fallbackHeader,
            allowRecovery: true,
            authGeneration: authGeneration,
            epoch: epoch,
            expectedAccountKey: expectedAccountKey,
            manualLatchReset: manualGrokLatchReset
        )
    }

    private func fetchGrokUsage(
        fallbackHeader: String,
        allowRecovery: Bool,
        authGeneration: UInt,
        epoch: UInt,
        expectedAccountKey: String?,
        manualLatchReset: Bool
    ) async -> Bool {
        let recoveryLatched = v2.grokRecovery.state == .requiresUserAction
        guard canCommitGrok(epoch: epoch, authGeneration: authGeneration, expectedAccountKey: expectedAccountKey) else {
            return false
        }

        let webKitCookies = await grokCookiesBounded()
        guard canCommitGrok(epoch: epoch, authGeneration: authGeneration, expectedAccountKey: expectedAccountKey) else {
            return false
        }

        let webKitRateLimitsCookieHeader = GrokSessionContext.cookieHeaderForRequest(
            webKitCookies: webKitCookies,
            fallbackHeader: fallbackHeader,
            url: GrokSessionContext.rateLimitsURL
        )
        let webKitWeeklyCookieHeader = GrokSessionContext.cookieHeaderForRequest(
            webKitCookies: webKitCookies,
            fallbackHeader: fallbackHeader,
            url: GrokSessionContext.weeklyCreditsURL
        )
        let accountCredential = grokSessionToken.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        let webKitCredentialsMatch =
            GrokService.ssoToken(from: webKitRateLimitsCookieHeader) == accountCredential &&
            GrokService.ssoToken(from: webKitWeeklyCookieHeader) == accountCredential
        let rateLimitsCookieHeader = webKitCredentialsMatch
            ? webKitRateLimitsCookieHeader
            : fallbackHeader
        let weeklyCookieHeader = webKitCredentialsMatch
            ? webKitWeeklyCookieHeader
            : fallbackHeader
        let source = GrokProductionUsageSource(
            service: grokService,
            rateLimitsCookieHeader: rateLimitsCookieHeader,
            weeklyCookieHeader: weeklyCookieHeader,
            accountCredential: accountCredential
        )
        v2.noteFetch(.grok)

        do {
            let snapshot = try await source.fetchSnapshot()
            guard canCommitGrok(epoch: epoch, authGeneration: authGeneration, expectedAccountKey: expectedAccountKey) else {
                return false
            }
            guard let usage = source.lastUsage else {
                return false
            }

            try Task.checkCancellation()
            if v2.grokRecovery.state == .recovering {
                let recovered = GrokV2RecoveryGate.isRecovered(
                    snapshot: snapshot,
                    expectedAccountKey: expectedAccountKey,
                    cookiePresent: true,
                    webKitReady: true
                )
                if !recovered {
                    v2.grokRecovery.markRequiresUserAction()
                    applyGrokFailure(
                        AIUsageServiceError.invalidPayload("Grok recovery identity"),
                        authGeneration: authGeneration,
                        epoch: epoch,
                        expectedAccountKey: expectedAccountKey
                    )
                    return false
                }
            }

            try Task.checkCancellation()
            guard lanes.claim(.grok, epoch: epoch, success: true) else {
                return false
            }
            if v2.grokRecovery.state == .recovering {
                v2.grokRecovery.markSuccess()
            }
            guard commitV2Snapshot(snapshot, now: now()) else { throw AIUsageServiceError.invalidPayload("Grok") }
            finishLane(.grok, epoch: epoch)
            applyGrok(usage, observedAt: snapshot.asOf)
            if usage.weeklyRateLimited {
                recordWeeklyRateLimit(
                    provider: .grok,
                    accountKey: expectedAccountKey,
                    retryAfter: usage.weeklyRateLimitRetryAfter
                )
                surfaceBackoffStatus(
                    provider: .grok,
                    providerName: "Grok",
                    accountKey: expectedAccountKey
                )
            } else {
                clearBackoff(provider: .grok, accountKey: expectedAccountKey)
            }
            evaluateNotifications()
            lastUpdated = now()
            logGrokDiagnostic(
                stage: allowRecovery ? .initialRequest : .retryRequest,
                error: nil,
                webKitCredentialPresent: webKitCredentialsMatch,
                manualLatchReset: manualLatchReset,
                retryCount: allowRecovery ? 0 : 1,
                finalClass: .success
            )
            return true
        } catch {
            guard canCommitGrok(epoch: epoch, authGeneration: authGeneration, expectedAccountKey: expectedAccountKey) else {
                return false
            }

            let responseClass = ProviderSessionDiagnostics.responseClass(for: error)
            let attemptFinalClass: SessionDiagnosticFinalClass
            switch responseClass {
            case .wafHTML:
                attemptFinalClass = .waf
            case .rateLimited:
                attemptFinalClass = .rateLimited
            case .unauthorized, .forbidden:
                attemptFinalClass = recoveryLatched ? .recoveryLatched : .recoveryAttempt
            case .network:
                attemptFinalClass = .network
            case .parse:
                attemptFinalClass = .parse
            case .localCredentialMismatch:
                attemptFinalClass = .localCredentialMismatch
            default:
                attemptFinalClass = recoveryLatched ? .recoveryLatched : .otherFailure
            }
            logGrokDiagnostic(
                stage: allowRecovery ? .initialRequest : .retryRequest,
                error: error,
                webKitCredentialPresent: webKitCredentialsMatch,
                manualLatchReset: manualLatchReset,
                retryCount: allowRecovery ? 0 : 1,
                finalClass: attemptFinalClass
            )

            if error.isRateLimitedError {
                recordRateLimitIfNeeded(
                    provider: .grok,
                    accountKey: expectedAccountKey,
                    error: error
                )
                applyGrokFailure(
                    error,
                    authGeneration: authGeneration,
                    epoch: epoch,
                    expectedAccountKey: expectedAccountKey
                )
                evaluateNotifications()
                return false
            }

            if recoveryLatched {
                applyGrokFailure(
                    error,
                    authGeneration: authGeneration,
                    epoch: epoch,
                    expectedAccountKey: expectedAccountKey
                )
                evaluateNotifications()
                return false
            }

            if Task.isCancelled { return false }
            if GrokHTTPRefreshAuthPolicy.shouldAttemptRecovery(
                captured: authGeneration,
                current: grokHTTPAuthGeneration.value,
                didAlreadyRetry: !allowRecovery,
                error: error
            ) {
                guard let expectedAccountKey else {
                    applyGrokFailure(
                        error,
                        authGeneration: authGeneration,
                        epoch: epoch,
                        expectedAccountKey: expectedAccountKey
                    )
                    return false
                }
                let scope = RecoveryScope(
                    provider: .grok,
                    accountKey: expectedAccountKey
                )
                guard v2.grokRecovery.beginRecovery(scope: scope) else {
                    applyGrokFailure(
                        error,
                        authGeneration: authGeneration,
                        epoch: epoch,
                        expectedAccountKey: expectedAccountKey
                    )
                    return false
                }
                guard v2.grokRecovery.consumeRestoreAttempt() else {
                    v2.grokRecovery.markRequiresUserAction()
                    applyGrokFailure(
                        error,
                        authGeneration: authGeneration,
                        epoch: epoch,
                        expectedAccountKey: expectedAccountKey
                    )
                    return false
                }

                _ = await grokSessionRestorer.restoreAfterRecoverableFailure()
                guard canCommitGrok(epoch: epoch, authGeneration: authGeneration, expectedAccountKey: expectedAccountKey) else {
                    return false
                }
                guard v2.grokRecovery.consumeRetryFetch() else {
                    v2.grokRecovery.markRequiresUserAction()
                    applyGrokFailure(
                        error,
                        authGeneration: authGeneration,
                        epoch: epoch,
                        expectedAccountKey: expectedAccountKey
                    )
                    return false
                }
                return await fetchGrokUsage(
                    fallbackHeader: fallbackHeader,
                    allowRecovery: false,
                    authGeneration: authGeneration,
                    epoch: epoch,
                    expectedAccountKey: expectedAccountKey,
                    manualLatchReset: manualLatchReset
                )
            }

            if v2.grokRecovery.state == .recovering {
                if GrokSessionRecoveryPolicy.isAuthenticationFailure(error) {
                    v2.grokRecovery.markRequiresUserAction()
                } else {
                    v2.grokRecovery.markFailure()
                }
            } else if v2.grokRecovery.state != .requiresUserAction {
                // Keep transport and malformed-response failures recoverable;
                // only an explicit authentication response may demand login.
                v2.grokRecovery.markFailure()
            }

            applyGrokFailure(
                error,
                authGeneration: authGeneration,
                epoch: epoch,
                expectedAccountKey: expectedAccountKey
            )
            evaluateNotifications()
            return false
        }
    }

    private func canCommitGrok(
        epoch: UInt,
        authGeneration: UInt,
        expectedAccountKey: String?
    ) -> Bool {
        GrokHTTPRefreshAuthPolicy.shouldCommit(
            captured: authGeneration,
            current: grokHTTPAuthGeneration.value
        ) && canCommit(
            provider: .grok,
            epoch: epoch,
            capturedGeneration: 0,
            expectedAccountKey: expectedAccountKey
        )
    }

    private func applyClaude(_ usage: ClaudeUsage, observedAt: Date) {
        claude = UsageInfo(
            sessionPercent: usage.sessionRemainingPercent,
            weeklyPercent: usage.weeklyRemainingPercent ?? 0,
            weeklyAvailable: usage.weeklyRemainingPercent != nil,
            weeklyUnavailable: usage.weeklyRemainingPercent == nil,
            resetText: usage.resetText,
            weeklyResetText: usage.weeklyResetText,
            sessionResetText: usage.resetText,
            sessionWindowLabel: .fiveHourWindow,
            weeklyWindowLabel: .sevenDayWindow,
            isLoaded: true,
            errorMessage: nil,
            isStale: false,
            observedAt: observedAt,
            weeklyUnavailableReason: usage.weeklyUnavailableReason,
            sessionResetAt: usage.sessionResetAt,
            weeklyResetAt: usage.weeklyResetAt
        ).current(at: now())
        clearStatusMessage(for: "Claude")
    }

    private func applyChatGPT(_ usage: ChatGPTUsage, observedAt: Date) {
        chatGPT = UsageInfo(
            sessionPercent: usage.sessionRemainingPercent,
            weeklyPercent: usage.weeklyRemainingPercent ?? 0,
            weeklyAvailable: usage.weeklyRemainingPercent != nil,
            weeklyUnavailable: usage.weeklyUnavailable,
            resetText: usage.resetText,
            weeklyResetText: usage.weeklyResetText ?? "",
            sessionResetText: usage.resetText,
            sessionWindowLabel: .primaryWindow,
            weeklyWindowLabel: .secondaryWindow,
            isLoaded: true,
            errorMessage: nil,
            isStale: false,
            observedAt: observedAt,
            weeklyUnavailableReason: usage.weeklyUnavailableReason,
            sessionResetAt: usage.sessionResetAt,
            weeklyResetAt: usage.weeklyResetAt
        ).current(at: now())
        clearStatusMessage(for: "ChatGPT")
    }

    private func applyGrok(_ usage: GrokUsage, observedAt: Date) {
        grok = UsageInfo(
            sessionPercent: usage.sessionRemainingPercent,
            weeklyPercent: usage.weeklyRemainingPercent ?? 0,
            weeklyAvailable: usage.weeklyRemainingPercent != nil,
            weeklyUnavailable: usage.weeklyRemainingPercent == nil,
            resetText: usage.weeklyRemainingPercent != nil
                ? (usage.weeklyRelativeResetText ?? "")
                : usage.resetText,
            weeklyResetText: usage.weeklyResetText ?? "",
            sessionResetText: usage.resetText,
            weeklyRelativeResetText: usage.weeklyRelativeResetText,
            sessionWindowSeconds: usage.sessionWindowSeconds,
            isLoaded: true,
            errorMessage: nil,
            isStale: false,
            observedAt: observedAt,
            weeklyUnavailableReason: usage.weeklyUnavailableReason,
            sessionResetAt: usage.sessionResetAt,
            weeklyResetAt: usage.weeklyResetAt
        ).current(at: now())
        clearStatusMessage(for: "Grok")
    }

    // MARK: - Antigravity

    private func refreshAntigravity(epoch: UInt) async -> Bool {
        guard antigravityEnabled else {
            return false
        }

        let expectedAccountKey = AntigravityProductionUsageSource.localCLIAccountKey
        let captured = v2.antigravityRecovery.generation
        v2.noteFetch(.antigravity)
        let source = AntigravityProductionUsageSource(
            service: antigravityService,
            now: now
        )

        do {
            let snapshot = try await source.fetchSnapshot()
            guard canCommit(
                provider: .antigravity,
                epoch: epoch,
                capturedGeneration: captured,
                expectedAccountKey: expectedAccountKey
            ) else {
                return false
            }
            guard let usage = source.lastUsage else {
                return false
            }

            try Task.checkCancellation()
            guard canCommit(
                provider: .antigravity,
                epoch: epoch,
                capturedGeneration: captured,
                expectedAccountKey: expectedAccountKey
            ) else {
                return false
            }
            guard lanes.claim(.antigravity, epoch: epoch, success: true) else {
                return false
            }
            guard commitV2Snapshot(snapshot, now: now()) else {
                throw AntigravityServiceError.malformedOutput
            }
            finishLane(.antigravity, epoch: epoch)
            applyAntigravity(usage, observedAt: snapshot.asOf)
            evaluateNotifications()
            lastUpdated = now()
            return true
        } catch {
            guard canCommit(
                provider: .antigravity,
                epoch: epoch,
                capturedGeneration: captured,
                expectedAccountKey: expectedAccountKey
            ) else {
                return false
            }
            applyAntigravityFailure(error)
            evaluateNotifications()
            return false
        }
    }

    private func applyAntigravity(_ usage: AntigravityUsage, observedAt: Date) {
        antigravity = UsageInfo(
            sessionPercent: usage.sessionRemainingPercent,
            weeklyPercent: usage.weeklyRemainingPercent ?? 0,
            weeklyAvailable: usage.weeklyRemainingPercent != nil,
            weeklyUnavailable: usage.weeklyRemainingPercent == nil,
            resetText: usage.resetText,
            weeklyResetText: usage.weeklyResetText,
            sessionResetText: usage.resetText,
            sessionWindowLabel: .fiveHourWindow,
            weeklyWindowLabel: .weeklyWindow,
            isLoaded: true,
            errorMessage: nil,
            isStale: false,
            observedAt: observedAt,
            weeklyUnavailableReason: usage.weeklyUnavailableReason,
            sessionResetAt: usage.sessionResetAt,
            weeklyResetAt: usage.weeklyResetAt
        ).current(at: now())
        clearStatusMessage(for: "Antigravity")
    }

    private func applyAntigravityFailure(_ error: Error) {
        if error is CancellationError || (error as? URLError)?.code == .cancelled {
            return
        }

        let mappedError: AntigravityServiceError
        if let serviceError = error as? AntigravityServiceError {
            mappedError = serviceError
        } else if error is ProviderRefreshTimeoutError {
            mappedError = .timedOut
        } else {
            mappedError = .nonZeroExit(-1)
        }

        switch mappedError {
        case .cliNotFound, .signInRequired:
            let accountKey = AntigravityProductionUsageSource.localCLIAccountKey
            v2.invalidateProvider(.antigravity, accountKey: accountKey)
            lastGoodStore.remove(provider: .antigravity, accountKey: accountKey)
            let message = mappedError.localizedDescription
            antigravity = UsageInfo(
                sessionPercent: nil,
                weeklyPercent: 0,
                weeklyAvailable: false,
                weeklyUnavailable: true,
                isLoaded: false,
                errorMessage: message,
                unavailableReason: .forError(mappedError)
            )
            statusMessage = L10n.providerError("Antigravity", message)
        case .timedOut, .nonZeroExit, .malformedOutput:
            applyFailureState(&antigravity, providerName: "Antigravity", error: mappedError)
        }
    }

    private func applyGrokFailure(
        _ error: Error,
        authGeneration: UInt,
        epoch: UInt,
        expectedAccountKey: String?
    ) {
        guard canCommitGrok(
            epoch: epoch,
            authGeneration: authGeneration,
            expectedAccountKey: expectedAccountKey
        ) else {
            return
        }
        applyFailureState(&grok, providerName: "Grok", error: error)
    }

    @discardableResult
    private func commitV2Snapshot(_ snapshot: UsageSnapshot, now: Date = Date()) -> Bool {
        guard v2.commit(snapshot, now: now) else {
            return false
        }

        if snapshot.validity(now: now, expectedAccountKey: snapshot.accountKey) == .fresh {
            resetRefreshRequests = Set(resetRefreshRequests.filter {
                $0.provider != snapshot.provider || $0.accountKey != snapshot.accountKey
            })
            lastGoodStore.save(snapshot)
        }
        if snapshot.provider == .antigravity {
            scheduleDisplayExpiry(now: now)
            scheduleAntigravityResetRefresh(now: now)
        } else {
            scheduleNextResetRefresh(now: now)
        }
        return true
    }

    private func resetRefreshIdentity(for snapshot: UsageSnapshot) -> UsageCacheIdentity? {
        guard let meter = snapshot.displayedPrimaryMeter else {
            return nil
        }

        return UsageCacheIdentity(
            provider: snapshot.provider,
            accountKey: snapshot.accountKey,
            meterId: meter.meterId,
            window: meter.window,
            durationSeconds: meter.windowDurationSeconds
        )
    }

    // Repaint both meters at their boundaries without requesting another fetch.
    private func scheduleDisplayExpiry(now: Date) {
        displayExpiryTimer?.invalidate()
        guard let boundary = v2.lastSnapshots.values
            .filter({ $0.provider != .antigravity || antigravityEnabled })
            .flatMap(\.meters)
            .compactMap(\.resetAt).filter({ $0 > now }).min() else { return }
        let timer = Timer(timeInterval: boundary.timeIntervalSince(now), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = self.now()
                self.expireDisplayedMeters(now: now)
                self.scheduleDisplayExpiry(now: now)
            }
        }
        displayExpiryTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func expireDisplayedMeters(now: Date) {
        chatGPT = chatGPT.current(at: now)
        claude = claude.current(at: now)
        grok = grok.current(at: now)
        if antigravityEnabled {
            antigravity = antigravity.current(at: now)
        }
    }

    private func scheduleNextResetRefresh(now: Date = Date()) {
        scheduleDisplayExpiry(now: now)
        resetRefreshTimer?.invalidate()
        resetRefreshTimer = nil

        guard let nextReset = v2.lastSnapshots.values
            .filter({ $0.provider != .antigravity })
            .compactMap({ $0.displayedPrimaryMeter?.resetAt })
            .filter({ $0 > now })
            .min() else {
            return
        }

        let interval = max(0.1, nextReset.timeIntervalSince(now))
        resetRefreshTimer = Timer.scheduledTimer(
            withTimeInterval: interval,
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.resetRefreshTimer = nil
                self.expireInvalidUsage()
            }
        }
    }

    private func scheduleAntigravityResetRefresh(now: Date = Date()) {
        antigravityResetRefreshTimer?.invalidate()
        antigravityResetRefreshTimer = nil

        guard antigravityEnabled,
              let nextAntigravityReset = v2.lastSnapshots[.antigravity]?.displayedPrimaryMeter?.resetAt,
              nextAntigravityReset > now else {
            return
        }

        let interval = max(0.1, nextAntigravityReset.timeIntervalSince(now))
        antigravityResetRefreshTimer = Timer.scheduledTimer(
            withTimeInterval: interval,
            repeats: false
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.antigravityResetRefreshTimer = nil
                self.expireAntigravityUsage(now: self.now())
            }
        }
    }

    func v2Snapshot(for provider: UsageProviderID) -> UsageSnapshot? {
        v2.lastSnapshots[provider]
    }

    func v2PathInvocationCount() -> Int {
        v2.pathInvocations
    }

    func v2FetchInvocationCount(for provider: UsageProviderID) -> Int {
        v2.fetchInvocations[provider] ?? 0
    }

    func v2GrokRecoveryState() -> RecoveryState {
        v2.grokRecovery.state
    }

    func v2GrokRecoveryHasActiveScope() -> Bool {
        v2.grokRecovery.hasActiveScope
    }

    func v2GrokRestoresUsed() -> Int {
        v2.grokRecovery.restoresUsed
    }

    func v2GrokRetriesUsed() -> Int {
        v2.grokRecovery.retriesUsed
    }

    func v2LastNotifiedMeterId(for provider: UsageProviderID) -> String? {
        usageNotificationManager.lastNotifiedMeterID(for: provider)
    }

    func v2PrimaryMeterValidity(for provider: UsageProviderID, now: Date) -> UsageValidity? {
        guard let snapshot = v2.lastSnapshots[provider] else {
            return nil
        }
        return snapshot.validity(now: now, expectedAccountKey: snapshot.accountKey)
    }

    func v2RestoredFromPersistence(_ provider: UsageProviderID) -> Bool {
        v2.restoredFromPersistence.contains(provider)
    }

    func backoffUntil(provider: UsageProviderID, accountKey: String, now: Date? = nil) -> Date? {
        backoffStore.backoffUntil(provider: provider, accountKey: accountKey, now: now ?? self.now())
    }

    var hasScheduledAntigravityResetTimer: Bool {
        antigravityResetRefreshTimer != nil
    }

    func hasResetRefreshRequest(for provider: UsageProviderID) -> Bool {
        resetRefreshRequests.contains { $0.provider == provider }
    }

    @discardableResult
    func fireAntigravityResetTimerForTesting() -> Bool {
        guard let timer = antigravityResetRefreshTimer else {
            return false
        }
        timer.fire()
        return true
    }

    func seedAntigravitySnapshotForTesting(_ snapshot: UsageSnapshot) {
        guard snapshot.provider == .antigravity else {
            return
        }
        v2.lastSnapshots[.antigravity] = snapshot
    }

    func expireAntigravityUsage(now: Date = Date()) {
        expireDisplayedMeters(now: now)
        guard antigravityEnabled,
              let snapshot = v2.lastSnapshots[.antigravity],
              snapshot.validity(
                  now: now,
                  expectedAccountKey: snapshot.accountKey
              ) == .expired,
              let identity = resetRefreshIdentity(for: snapshot),
              resetRefreshRequests.insert(identity).inserted else {
            return
        }

        requestRefresh(.antigravity)
    }

    func expireInvalidUsage(now: Date = Date()) {
        expireDisplayedMeters(now: now)
        var shouldRefresh = false
        for snapshot in v2.lastSnapshots.values where snapshot.provider != .antigravity {
            guard snapshot.validity(
                now: now,
                expectedAccountKey: snapshot.accountKey
            ) == .expired,
            let identity = resetRefreshIdentity(for: snapshot),
            resetRefreshRequests.insert(identity).inserted else {
                continue
            }
            shouldRefresh = true
        }

        if shouldRefresh {
            requestRefreshAll()
        }
    }

    private func clearStatusMessage(for provider: String) {
        guard UsageRefreshStatePolicy.shouldClearStatusMessage(
            statusMessage,
            for: provider
        ) else {
            return
        }

        statusMessage = ""
    }
}
