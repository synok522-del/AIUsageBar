import Foundation
import Testing
@testable import AIUsageBar

struct V2ProductionIntegrationTests {
    @Test("Claude organization identity is excluded from display state")
    @MainActor
    func claudeOrganizationIdentityDoesNotPropagateToDisplayState() async {
        let claude = ControllableClaudeUsageService()
        let model = makeModel(
            chatGPT: ImmediateChatGPTUsageService(),
            claude: claude,
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy()
        )
        claude.enqueue(.success(ClaudeUsage(
            sessionRemainingPercent: 70,
            weeklyRemainingPercent: 45,
            resetText: "session reset",
            weeklyResetText: "weekly reset",
            organizationID: "org-abcdef1234",
            organizationName: "Studio"
        )))
        model.setClaudeSessionKey("claude-session")

        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(model.claude.sessionPercent == 70)
        #expect(model.claude.weeklyPercent == 45)
        let fields = Mirror(reflecting: model.claude).children.compactMap(\.label)
        #expect(!fields.contains(where: { $0.lowercased().contains("organization") }))
    }

    @Test("Production refresh invokes V2 and commits ChatGPT Claude Grok snapshots")
    @MainActor
    func productionRefreshInvokesV2PathAndCommitsSnapshots() async {
        let chatGPT = ControllableChatGPTUsageService()
        let claude = ControllableClaudeUsageService()
        let grok = ControllableGrokUsageService()
        let restorer = GrokSessionRestorerSpy()
        let model = makeModel(
            chatGPT: chatGPT,
            claude: claude,
            grok: grok,
            restorer: restorer
        )

        chatGPT.enqueue(.success(sampleChatGPT(session: 55, weekly: 80)))
        claude.enqueue(.success(sampleClaude(session: 10, weekly: 20)))
        grok.enqueue(.success(sampleGrok(session: 40, weekly: 12)))

        model.setChatGPTCredential(
            WebCredential(
                cookieName: "__Secure-next-auth.session-token",
                value: "chatgpt-token",
                cookieHeader: "__Secure-next-auth.session-token=chatgpt-token"
            )
        )
        model.setClaudeSessionKey("claude-session")
        model.setGrokCredential(
            WebCredential(cookieName: "sso", value: "grok-token", cookieHeader: "sso=grok-token")
        )

        await grok.waitUntilFetchStartedCount(1)
        await waitUntilRefreshIdle(model)

        #expect(model.v2FetchInvocationCount(for: .chatGPT) >= 1)
        #expect(model.v2FetchInvocationCount(for: .claude) >= 1)
        #expect(model.v2FetchInvocationCount(for: .grok) >= 1)
        #expect(model.v2PathInvocationCount() >= 3)

        let chatSnap = model.v2Snapshot(for: .chatGPT)
        let claudeSnap = model.v2Snapshot(for: .claude)
        let grokSnap = model.v2Snapshot(for: .grok)
        #expect(chatSnap != nil)
        #expect(claudeSnap != nil)
        #expect(grokSnap != nil)
        #expect(chatSnap?.displayedPrimaryMeter?.remainingPercent == 55)
        #expect(claudeSnap?.displayedPrimaryMeter?.remainingPercent == 10)
        #expect(grokSnap?.displayedPrimaryMeter?.meterId == "grok.weekly")
        #expect(model.chatGPT.sessionPercent == 55)
        #expect(model.chatGPT.weeklyPercent == 80)
        #expect(model.claude.sessionPercent == 10)
        #expect(model.claude.weeklyPercent == 20)
        #expect(model.grok.sessionPercent == 40)
        #expect(model.grok.weeklyPercent == 12)
        #expect(model.grok.menuBarRemainingPercent(for: .grok) == 12)
        #expect(MenuBarStatusView.accessibilityValue(for: .grok, info: model.grok) == "12%")
        #expect(model.grok.weeklyUnavailable == false)
        #expect(model.grok.sessionResetText == "s")
        #expect(model.grok.weeklyRelativeResetText == "r")
        #expect(GrokCardPresentation.from(model.grok).displayedRowCount == 1)
        #expect(GrokCardPresentation.from(model.grok).weeklyResetText == L10n.resetsAbsolute(model.grok.weeklyResetText))
        #expect(chatGPT.cookieHeaders.count == 1)
        #expect(claude.sessionKeys.count == 1)
        #expect(grok.cookieHeaders.count == 1)
        #expect(restorer.restoreAfterCount == 0)
    }

    @Test("Stale generation result cannot commit after account switch")
    @MainActor
    func staleGenerationCannotCommitAfterAccountSwitch() async {
        let chatGPT = ControllableChatGPTUsageService()
        let claude = ControllableClaudeUsageService()
        let grok = ControllableGrokUsageService(retainCancelledFetches: true)
        let model = makeModel(
            chatGPT: chatGPT,
            claude: claude,
            grok: grok,
            restorer: GrokSessionRestorerSpy()
        )
        chatGPT.enqueue(.success(sampleChatGPT(session: 1, weekly: 1)))
        claude.enqueue(.success(sampleClaude(session: 1, weekly: 1)))
        grok.enqueue(.success(sampleGrok(session: 11, weekly: 37)))
        model.setGrokCredential(
            WebCredential(cookieName: "sso", value: "token-A", cookieHeader: "sso=token-A")
        )
        await grok.waitUntilFetchStartedCount(1)
        await waitUntilRefreshIdle(model)
        #expect(model.v2Snapshot(for: .grok)?.accountKey == UsageIdentity.accountKey(from: "token-A"))

        let inFlight = Task { await model.refreshAll() }
        await grok.waitUntilFetchStartedCount(2)
        model.setGrokCredential(
            WebCredential(cookieName: "sso", value: "token-B", cookieHeader: "sso=token-B")
        )
        grok.enqueue(.success(sampleGrok(session: 88, weekly: 12)))
        await grok.waitUntilFetchStartedCount(3)
        grok.completeNext(sampleGrok(session: 11, weekly: 37))
        await inFlight.value
        await waitUntilRefreshIdle(model)

        #expect(model.grok.weeklyPercent == 12)
        #expect(model.v2Snapshot(for: .grok)?.accountKey == UsageIdentity.accountKey(from: "token-B"))
        #expect(model.v2Snapshot(for: .grok)?.displayedPrimaryMeter?.remainingPercent == 12)
    }

    @Test("Recovery cannot succeed from cookie or WK readiness alone")
    @MainActor
    func recoveryCannotSucceedFromCookieOrWebKitAlone() async {
        let grok = ControllableGrokUsageService()
        let restorer = GrokSessionRestorerSpy()
        let model = makeModel(
            chatGPT: ImmediateChatGPTUsageService(),
            claude: ImmediateClaudeUsageService(),
            grok: grok,
            restorer: restorer
        )
        grok.enqueue(.failure(AIUsageServiceError.httpStatus("Grok", 401)))
        grok.enqueue(.failure(AIUsageServiceError.httpStatus("Grok", 401)))
        model.setGrokCredential(
            WebCredential(cookieName: "sso", value: "token-A", cookieHeader: "sso=token-A")
        )
        await grok.waitUntilFetchStartedCount(2)
        await waitUntilRefreshIdle(model)

        #expect(model.grok.isLoaded == false)
        #expect(model.v2Snapshot(for: .grok) == nil)
        #expect(model.v2GrokRecoveryState() == .requiresUserAction)
        #expect(restorer.restoreAfterCount == 1)
        #expect(
            GrokV2RecoveryGate.isRecovered(
                snapshot: nil,
                expectedAccountKey: UsageIdentity.accountKey(from: "token-A"),
                cookiePresent: true,
                webKitReady: true
            ) == false
        )
    }

    @Test("Recovery succeeds after valid post-recovery usage fetch")
    @MainActor
    func recoverySucceedsAfterValidPostRecoveryFetch() async {
        let grok = ControllableGrokUsageService()
        let restorer = GrokSessionRestorerSpy()
        let model = makeModel(
            chatGPT: ImmediateChatGPTUsageService(),
            claude: ImmediateClaudeUsageService(),
            grok: grok,
            restorer: restorer
        )
        grok.enqueue(.failure(AIUsageServiceError.wafBlocked("Grok")))
        grok.enqueue(.success(sampleGrok(session: 70, weekly: 25)))
        model.setGrokCredential(
            WebCredential(cookieName: "sso", value: "token-A", cookieHeader: "sso=token-A")
        )
        await grok.waitUntilFetchStartedCount(2)
        await waitUntilRefreshIdle(model)

        #expect(model.grok.isLoaded)
        #expect(model.grok.weeklyPercent == 25)
        #expect(model.v2Snapshot(for: .grok)?.displayedPrimaryMeter?.remainingPercent == 25)
        #expect(model.v2GrokRecoveryState() == .healthy)
        #expect(restorer.restoreAfterCount == 1)
        #expect(grok.cookieHeaders.count == 2)
    }

    @Test("ChatGPT reconciles a different WebKit credential after provider 401 and retries once")
    @MainActor
    func chatGPTReconcilesNewWebKitCredentialAfter401() async {
        let chatGPT = ControllableChatGPTUsageService()
        let webKit = MutableChatGPTRefreshCookieSource(cookies: [chatGPTCookie("new-token")])
        let keychain = KeychainManager(inMemory: true)
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy(),
            chatGPTCookieSource: webKit,
            credentialStore: keychain
        )
        model.setChatGPTCredential(chatGPTCredential("old-token"))
        chatGPT.enqueue(.failure(AIUsageServiceError.httpStatus("ChatGPT", 401)))
        chatGPT.enqueue(.success(sampleChatGPT(session: 73, weekly: 61)))

        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(chatGPT.cookieHeaders == [chatGPTCredential("old-token").cookieHeader, chatGPTCredential("new-token").cookieHeader])
        #expect(webKit.readCount == 1)
        #expect(keychain.read("chatGPTSessionToken") == "new-token")
        #expect(keychain.read("chatGPTCookieHeader") == chatGPTCredential("new-token").cookieHeader)
        #expect(model.chatGPT.sessionPercent == 73)
        #expect(model.v2Snapshot(for: .chatGPT)?.accountKey == UsageIdentity.accountKey(from: "new-token"))
    }

    @Test("ChatGPT 401 without a matching WebKit credential preserves login-expired behavior")
    @MainActor
    func chatGPT401WithoutWebKitCredentialExpiresLogin() async {
        let chatGPT = ControllableChatGPTUsageService()
        let webKit = MutableChatGPTRefreshCookieSource(cookies: [])
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy(),
            chatGPTCookieSource: webKit
        )
        model.setChatGPTCredential(chatGPTCredential("old-token"))
        chatGPT.enqueue(.failure(AIUsageServiceError.httpStatus("ChatGPT", 401)))

        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(chatGPT.cookieHeaders.count == 1)
        #expect(webKit.readCount == 1)
        #expect(model.chatGPT.errorMessage?.contains(L10n.sessionExpiredMarker) == true)
    }

    @Test("ChatGPT does not retry a 401 when WebKit and canonical credentials match")
    @MainActor
    func chatGPTIdenticalWebKitCredentialDoesNotRetry() async {
        let chatGPT = ControllableChatGPTUsageService()
        let credential = chatGPTCredential("same-token")
        let webKit = MutableChatGPTRefreshCookieSource(cookies: [chatGPTCookie("same-token")])
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy(),
            chatGPTCookieSource: webKit
        )
        model.setChatGPTCredential(credential)
        chatGPT.enqueue(.failure(AIUsageServiceError.httpStatus("ChatGPT", 401)))

        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(chatGPT.cookieHeaders == [credential.cookieHeader])
        #expect(webKit.readCount == 1)
        #expect(model.chatGPT.errorMessage?.contains(L10n.sessionExpiredMarker) == true)
    }

    @Test("ChatGPT stops after one retry when the reconciled credential also gets 401")
    @MainActor
    func chatGPTRetryUnauthorizedStopsAfterOneRetry() async {
        let chatGPT = ControllableChatGPTUsageService()
        let webKit = MutableChatGPTRefreshCookieSource(cookies: [chatGPTCookie("new-token")])
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy(),
            chatGPTCookieSource: webKit
        )
        model.setChatGPTCredential(chatGPTCredential("old-token"))
        chatGPT.enqueue(.failure(AIUsageServiceError.httpStatus("ChatGPT", 401)))
        chatGPT.enqueue(.failure(AIUsageServiceError.httpStatus("ChatGPT", 401)))

        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(chatGPT.cookieHeaders.count == 2)
        #expect(webKit.readCount == 1)
        #expect(model.chatGPT.errorMessage?.contains(L10n.sessionExpiredMarker) == true)
    }

    @Test("ChatGPT normal success does not read WebKit cookies")
    @MainActor
    func chatGPTSuccessSkipsWebKitReconciliation() async {
        let chatGPT = ControllableChatGPTUsageService()
        let webKit = MutableChatGPTRefreshCookieSource(cookies: [chatGPTCookie("new-token")])
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy(),
            chatGPTCookieSource: webKit
        )
        model.setChatGPTCredential(chatGPTCredential("old-token"))
        chatGPT.enqueue(.success(sampleChatGPT(session: 90, weekly: 80)))

        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(chatGPT.cookieHeaders.count == 1)
        #expect(webKit.readCount == 0)
        #expect(model.chatGPT.sessionPercent == 90)
    }

    @Test("Local ChatGPT credential mismatch does not trigger WebKit recovery")
    @MainActor
    func chatGPTLocalCredentialMismatchIsNotReconciled() async {
        let chatGPT = ControllableChatGPTUsageService()
        let webKit = MutableChatGPTRefreshCookieSource(cookies: [chatGPTCookie("new-token")])
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy(),
            chatGPTCookieSource: webKit
        )
        model.setChatGPTCredential(
            WebCredential(
                cookieName: "__Secure-next-auth.session-token",
                value: "old-token",
                cookieHeader: "__Secure-next-auth.session-token=different-local-token"
            )
        )

        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(chatGPT.cookieHeaders.isEmpty)
        #expect(webKit.readCount == 0)
        #expect(model.chatGPT.errorMessage?.contains(L10n.sessionExpiredMarker) != true)
    }

    @Test("Manual refresh clears the Grok user-action latch and can recover")
    @MainActor
    func manualRefreshClearsGrokLatchOnceAndRecovers() async {
        let grok = ControllableGrokUsageService()
        let restorer = GrokSessionRestorerSpy()
        let model = makeModel(
            chatGPT: ImmediateChatGPTUsageService(),
            claude: ImmediateClaudeUsageService(),
            grok: grok,
            restorer: restorer
        )
        grok.enqueue(.failure(AIUsageServiceError.httpStatus("Grok", 401)))
        grok.enqueue(.failure(AIUsageServiceError.httpStatus("Grok", 401)))
        model.setGrokCredential(WebCredential(cookieName: "sso", value: "token-A", cookieHeader: "sso=token-A"))
        await grok.waitUntilFetchStartedCount(2)
        await waitUntilRefreshIdle(model)
        #expect(model.v2GrokRecoveryState() == .requiresUserAction)

        grok.enqueue(.success(sampleGrok(session: 82, weekly: 64)))
        await model.refreshAll(trigger: .userInitiated)
        await waitUntilRefreshIdle(model)

        #expect(grok.cookieHeaders.count == 3)
        #expect(model.v2GrokRecoveryState() == .healthy)
        #expect(model.grok.weeklyPercent == 64)
        #expect(restorer.restoreAfterCount == 1)
    }

    @Test("Manual Grok retry keeps repeated WAF classified and bounded")
    @MainActor
    func manualGrokRetryKeepsRepeatedWAFBounded() async {
        let grok = ControllableGrokUsageService()
        let restorer = GrokSessionRestorerSpy()
        let model = makeModel(
            chatGPT: ImmediateChatGPTUsageService(),
            claude: ImmediateClaudeUsageService(),
            grok: grok,
            restorer: restorer
        )
        grok.enqueue(.failure(AIUsageServiceError.httpStatus("Grok", 401)))
        grok.enqueue(.failure(AIUsageServiceError.httpStatus("Grok", 401)))
        model.setGrokCredential(WebCredential(cookieName: "sso", value: "token-A", cookieHeader: "sso=token-A"))
        await grok.waitUntilFetchStartedCount(2)
        await waitUntilRefreshIdle(model)
        #expect(model.v2GrokRecoveryState() == .requiresUserAction)

        grok.enqueue(.failure(AIUsageServiceError.wafBlocked("Grok")))
        grok.enqueue(.failure(AIUsageServiceError.wafBlocked("Grok")))
        await model.refreshAll(trigger: .userInitiated)
        await waitUntilRefreshIdle(model)

        #expect(grok.cookieHeaders.count == 4)
        #expect(restorer.restoreAfterCount == 2)
        #expect(model.grok.errorMessage == L10n.wafBlocked("Grok"))
        #expect(model.grok.errorMessage?.contains(L10n.sessionExpiredMarker) != true)
        #expect(model.grok.isLoaded == false)
        #expect(model.v2GrokRecoveryState() == .backoff)
    }

    @Test("Provider diagnostic formatter contains only safe structured fields")
    func providerDiagnosticsDoNotExposeSecrets() {
        let event = ProviderSessionDiagnosticEvent(
            provider: .chatGPT,
            stage: .credentialReconciliation,
            httpStatus: 401,
            storedCredentialPresent: true,
            webKitCredentialPresent: true,
            credentialDiffers: true,
            reconciliationAttempted: true,
            recoveryState: .healthy,
            manualLatchReset: nil,
            retryCount: 1,
            responseClass: .unauthorized,
            finalClass: .credentialReconciled
        )

        #expect(event.message.contains("httpStatus=401"))
        #expect(event.message.contains("credentialDiffers=true"))
        for secret in ["sentinel-token", "sentinel-cookie", "Bearer secret", "person@example.com", "account-123", "private response body"] {
            #expect(event.message.contains(secret) == false)
        }
    }

    @Test("One restore and one retry bound is enforced on the production recovery path")
    @MainActor
    func oneRestoreAndOneRetryBoundIsEnforced() async {
        let grok = ControllableGrokUsageService()
        let restorer = GrokSessionRestorerSpy()
        let model = makeModel(
            chatGPT: ImmediateChatGPTUsageService(),
            claude: ImmediateClaudeUsageService(),
            grok: grok,
            restorer: restorer
        )
        grok.enqueue(.failure(AIUsageServiceError.httpStatus("Grok", 401)))
        grok.enqueue(.failure(AIUsageServiceError.httpStatus("Grok", 401)))
        model.setGrokCredential(
            WebCredential(cookieName: "sso", value: "token-A", cookieHeader: "sso=token-A")
        )
        await grok.waitUntilFetchStartedCount(2)
        await waitUntilRefreshIdle(model)
        #expect(restorer.restoreAfterCount == 1)
        #expect(model.v2GrokRecoveryState() == .requiresUserAction)

        let restoreIfNeededAfterLatch = restorer.restoreIfNeededCount
        grok.enqueue(.failure(AIUsageServiceError.httpStatus("Grok", 401)))
        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(restorer.restoreAfterCount == 1)
        #expect(restorer.restoreIfNeededCount == restoreIfNeededAfterLatch)
        #expect(model.v2GrokRecoveryState() == .requiresUserAction)
        #expect(model.grok.isLoaded == false)
    }

    @Test("resetAt crossing changes V2 validity on the production snapshot")
    @MainActor
    func resetAtCrossingChangesProductionValidity() async {
        let chatGPT = ControllableChatGPTUsageService()
        let resetAt = Date().addingTimeInterval(30)
        chatGPT.enqueue(
            .success(
                ChatGPTUsage(
                    sessionRemainingPercent: 40,
                    resetText: "soon",
                    weeklyRemainingPercent: nil,
                    weeklyResetText: nil,
                    sessionResetAt: resetAt
                )
            )
        )
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy()
        )
        model.setChatGPTCredential(
            WebCredential(
                cookieName: "__Secure-next-auth.session-token",
                value: "chatgpt-token",
                cookieHeader: "__Secure-next-auth.session-token=chatgpt-token"
            )
        )
        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        let snapshot = model.v2Snapshot(for: .chatGPT)
        #expect(snapshot?.displayedPrimaryMeter?.resetAt == resetAt)
        #expect(
            model.v2PrimaryMeterValidity(
                for: .chatGPT,
                now: resetAt.addingTimeInterval(-1)
            ) != .expired
        )
        #expect(model.v2PrimaryMeterValidity(for: .chatGPT, now: resetAt) == .expired)
        #expect(chatGPT.cookieHeaders.count == 1)
    }

    @Test("A secondary reset does not blank a valid primary on the production path")
    @MainActor
    func secondaryResetDoesNotBlankPrimaryProductionCard() async {
        let chatGPT = ControllableChatGPTUsageService()
        let primaryReset = Date().addingTimeInterval(3_600)
        let secondaryReset = Date().addingTimeInterval(-1)
        chatGPT.enqueue(.success(
            ChatGPTUsage(
                sessionRemainingPercent: 55,
                resetText: "5h",
                weeklyRemainingPercent: 80,
                weeklyResetText: "old",
                sessionResetAt: primaryReset,
                weeklyResetAt: secondaryReset
            )
        ))
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy()
        )
        model.setChatGPTSessionToken("chatgpt-token")
        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(model.chatGPT.isLoaded)
        #expect(model.chatGPT.sessionPercent == 55)
        #expect(model.chatGPT.weeklyUnavailable)
        #expect(!model.chatGPT.weeklyAvailable)
        #expect(model.chatGPT.weeklyResetText.isEmpty)
        #expect(model.v2Snapshot(for: .chatGPT)?.validity(
            now: Date(),
            expectedAccountKey: UsageIdentity.accountKey(from: "chatgpt-token")
        ) == .fresh)
        #expect(model.v2Snapshot(for: .chatGPT)?.validity(
            now: Date(),
            expectedAccountKey: UsageIdentity.accountKey(from: "chatgpt-token"),
            meterId: "chatgpt.secondary_window",
            window: .unknown
        ) == .expired)
    }

    @Test("A reset boundary requests one coalesced refresh and commits fresh data")
    @MainActor
    func resetBoundaryRequestsOneCoalescedRefresh() async {
        let chatGPT = ControllableChatGPTUsageService()
        let oldReset = Date().addingTimeInterval(60)
        let newReset = Date().addingTimeInterval(3_600)
        chatGPT.enqueue(.success(
            ChatGPTUsage(
                sessionRemainingPercent: 40,
                resetText: "old",
                weeklyRemainingPercent: nil,
                weeklyResetText: nil,
                sessionResetAt: oldReset
            )
        ))
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy()
        )
        model.setChatGPTSessionToken("chatgpt-token")
        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        chatGPT.enqueue(.success(
            ChatGPTUsage(
                sessionRemainingPercent: 65,
                resetText: "new",
                weeklyRemainingPercent: nil,
                weeklyResetText: nil,
                sessionResetAt: newReset
            )
        ))
        model.expireInvalidUsage(now: oldReset)
        model.expireInvalidUsage(now: oldReset)
        while chatGPT.cookieHeaders.count < 2 { await Task.yield() }
        await waitUntilRefreshIdle(model)

        #expect(chatGPT.cookieHeaders.count == 2)
        #expect(model.chatGPT.isLoaded)
        #expect(model.chatGPT.sessionPercent == 65)
        #expect(model.v2Snapshot(for: .chatGPT)?.displayedPrimaryMeter?.resetAt == newReset)
    }

    @Test("A failed reset refresh masks the elapsed percentage without auth latching")
    @MainActor
    func failedResetRefreshMasksDataWithoutAuthLatch() async {
        let chatGPT = ControllableChatGPTUsageService()
        let reset = Date().addingTimeInterval(60)
        chatGPT.enqueue(.success(
            ChatGPTUsage(
                sessionRemainingPercent: 40,
                resetText: "old",
                weeklyRemainingPercent: nil,
                weeklyResetText: nil,
                sessionResetAt: reset
            )
        ))
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy()
        )
        model.setChatGPTSessionToken("chatgpt-token")
        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        chatGPT.enqueue(.failure(URLError(.timedOut)))
        model.expireInvalidUsage(now: reset)
        while chatGPT.cookieHeaders.count < 2 { await Task.yield() }
        await waitUntilRefreshIdle(model)

        #expect(model.chatGPT.isLoaded)
        #expect(model.chatGPT.sessionPercent == nil)
        #expect(model.chatGPT.errorMessage != nil)
        #expect(!model.statusMessage.contains(L10n.sessionExpiredMarker))
    }

    @Test("Elapsed resetAt after a loaded card masks new remaining without payload error")
    @MainActor
    func elapsedResetAtAfterLoadMasksNewRemainingWithoutPayloadError() async {
        let chatGPT = ControllableChatGPTUsageService()
        let reset = Date().addingTimeInterval(60)
        chatGPT.enqueue(.success(
            ChatGPTUsage(
                sessionRemainingPercent: 40,
                resetText: "old",
                weeklyRemainingPercent: nil,
                weeklyResetText: nil,
                sessionResetAt: reset
            )
        ))
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy()
        )
        model.setChatGPTSessionToken("chatgpt-token")
        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        chatGPT.enqueue(.success(
            ChatGPTUsage(
                sessionRemainingPercent: 100,
                resetText: "rolled",
                weeklyRemainingPercent: nil,
                weeklyResetText: nil,
                sessionResetAt: Date().addingTimeInterval(-1)
            )
        ))
        model.expireInvalidUsage(now: reset)
        model.expireInvalidUsage(now: reset)
        while chatGPT.cookieHeaders.count < 2 { await Task.yield() }
        await waitUntilRefreshIdle(model)

        #expect(model.chatGPT.isLoaded)
        #expect(model.chatGPT.sessionPercent == nil)
        #expect(model.chatGPT.errorMessage == nil)
        #expect(!model.statusMessage.contains(L10n.invalidPayloadMarker))
        #expect(model.v2Snapshot(for: .chatGPT)?.displayedPrimaryMeter?.remainingPercent == 100)
    }

    @Test("Expired Grok weekly on first load remains unavailable")
    @MainActor
    func expiredGrokWeeklyOnFirstLoadRemainsUnavailable() async {
        let grok = ControllableGrokUsageService()
        let now = Date()
        grok.enqueue(.success(
            GrokUsage(
                sessionRemainingPercent: 55,
                resetText: "short",
                sessionWindowSeconds: 7200,
                weeklyRemainingPercent: 12,
                weeklyResetText: "weekly",
                weeklyRelativeResetText: "r",
                sessionResetAt: now.addingTimeInterval(1_800),
                weeklyResetAt: now.addingTimeInterval(-1)
            )
        ))
        let model = makeModel(
            chatGPT: ImmediateChatGPTUsageService(),
            claude: ImmediateClaudeUsageService(),
            grok: grok,
            restorer: GrokSessionRestorerSpy()
        )
        model.setGrokCredential(
            WebCredential(cookieName: "sso", value: "token-A", cookieHeader: "sso=token-A")
        )
        await grok.waitUntilFetchStartedCount(1)
        await waitUntilRefreshIdle(model)

        #expect(model.grok.isLoaded)
        #expect(model.grok.weeklyAvailable == false)
        #expect(model.grok.sessionPercent == 55)
        #expect(model.v2Snapshot(for: .grok)?.displayedPrimaryMeter?.meterId == "grok.weekly")
        #expect(model.grok.menuBarRemainingPercent(for: .grok) == nil)
        #expect(model.grok.errorMessage == nil)
        #expect(!model.statusMessage.contains(L10n.invalidPayloadMarker))
        #expect(model.v2GrokRecoveryState() != .requiresUserAction)
    }

    @Test("Loaded Grok drops elapsed weekly instead of keeping obsolete remaining")
    @MainActor
    func loadedGrokDropsElapsedWeeklyInsteadOfKeepingObsoleteRemaining() async {
        let grok = ControllableGrokUsageService()
        let weeklyEnd = Date().addingTimeInterval(3_600)
        let shortEnd = Date().addingTimeInterval(1_800)
        grok.enqueue(.success(
            GrokUsage(
                sessionRemainingPercent: 40,
                resetText: "short",
                sessionWindowSeconds: 7200,
                weeklyRemainingPercent: 12,
                weeklyResetText: "weekly",
                weeklyRelativeResetText: "r",
                sessionResetAt: shortEnd,
                weeklyResetAt: weeklyEnd
            )
        ))
        let model = makeModel(
            chatGPT: ImmediateChatGPTUsageService(),
            claude: ImmediateClaudeUsageService(),
            grok: grok,
            restorer: GrokSessionRestorerSpy()
        )
        model.setGrokCredential(
            WebCredential(cookieName: "sso", value: "token-A", cookieHeader: "sso=token-A")
        )
        await grok.waitUntilFetchStartedCount(1)
        await waitUntilRefreshIdle(model)
        #expect(model.grok.weeklyAvailable)
        #expect(model.grok.weeklyPercent == 12)
        #expect(model.v2Snapshot(for: .grok)?.displayedPrimaryMeter?.meterId == "grok.weekly")

        grok.enqueue(.success(
            GrokUsage(
                sessionRemainingPercent: 55,
                resetText: "short",
                sessionWindowSeconds: 7200,
                weeklyRemainingPercent: 12,
                weeklyResetText: "weekly",
                weeklyRelativeResetText: "r",
                sessionResetAt: shortEnd,
                weeklyResetAt: Date().addingTimeInterval(-1)
            )
        ))
        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(model.grok.isLoaded)
        #expect(model.grok.weeklyAvailable == false)
        #expect(model.grok.sessionPercent == 55)
        #expect(model.v2Snapshot(for: .grok)?.displayedPrimaryMeter?.meterId == "grok.weekly")
        #expect(model.grok.menuBarRemainingPercent(for: .grok) == nil)
        #expect(model.grok.errorMessage == nil)
        #expect(!model.statusMessage.contains(L10n.invalidPayloadMarker))
    }

    @Test("Post-recovery elapsed Grok weekly does not latch login")
    @MainActor
    func postRecoveryElapsedGrokWeeklyDoesNotLatchLogin() async {
        let grok = ControllableGrokUsageService()
        let restorer = GrokSessionRestorerSpy()
        let now = Date()
        grok.enqueue(.failure(AIUsageServiceError.httpStatus("Grok", 401)))
        grok.enqueue(.success(
            GrokUsage(
                sessionRemainingPercent: 70,
                resetText: "short",
                sessionWindowSeconds: 7200,
                weeklyRemainingPercent: 12,
                weeklyResetText: "weekly",
                weeklyRelativeResetText: "r",
                sessionResetAt: now.addingTimeInterval(1_800),
                weeklyResetAt: now.addingTimeInterval(-1)
            )
        ))
        let model = makeModel(
            chatGPT: ImmediateChatGPTUsageService(),
            claude: ImmediateClaudeUsageService(),
            grok: grok,
            restorer: restorer
        )
        model.setGrokCredential(
            WebCredential(cookieName: "sso", value: "token-A", cookieHeader: "sso=token-A")
        )
        await grok.waitUntilFetchStartedCount(2)
        await waitUntilRefreshIdle(model)

        #expect(model.grok.isLoaded)
        #expect(model.grok.weeklyAvailable == false)
        #expect(model.grok.sessionPercent == 70)
        #expect(model.v2GrokRecoveryState() == .healthy)
        #expect(restorer.restoreAfterCount == 1)
        #expect(!model.statusMessage.contains(L10n.invalidPayloadMarker))
    }

    @Test("Identity-unavailable recovery can succeed safely without cache reuse")
    @MainActor
    func identityUnavailableRecoverySucceedsWithoutCacheReuse() async throws {
        let grok = ControllableGrokUsageService()
        grok.enqueue(.success(sampleGrok(session: 40, weekly: 12)))
        let source = GrokProductionUsageSource(
            service: grok,
            rateLimitsCookieHeader: "",
            weeklyCookieHeader: "",
            accountCredential: ""
        )
        let snapshot = try await source.fetchSnapshot()
        #expect(snapshot.accountKey == nil)
        #expect(snapshot.accountKeyUnavailable)
        #expect(UsageIdentity.accountKey(from: "") == nil)
        var state = V2RuntimeState()
        let unavailableRejected = state.commit(snapshot)
        #expect(unavailableRejected == false)
        #expect(state.lastSnapshots[.grok] == nil)
        #expect(
            GrokV2RecoveryGate.isRecovered(
                snapshot: snapshot,
                expectedAccountKey: nil,
                cookiePresent: true,
                webKitReady: true
            )
        )
        #expect(
            GrokV2RecoveryGate.isRecovered(
                snapshot: nil,
                expectedAccountKey: nil,
                cookiePresent: true,
                webKitReady: true
            ) == false
        )

        var cache = UsageAccountCache()
        cache.store(snapshot)
        let other = UsageCacheIdentity(
            provider: .grok,
            accountKey: UsageIdentity.accountKey(from: "someone-else"),
            meterId: "grok.weekly",
            window: .weekly
        )
        #expect(cache.snapshot(for: other) == nil)
        #expect(
            cache.snapshot(
                for: UsageCacheIdentity(
                    provider: .grok,
                    accountKey: nil,
                    meterId: "grok.weekly",
                    window: .weekly
                )
            ) == nil
        )
    }

    @Test("Notification identity stays on the displayed primary meter")
    @MainActor
    func notificationStaysOnDisplayedPrimaryMeter() async {
        let grok = ControllableGrokUsageService()
        let model = makeModel(
            chatGPT: ImmediateChatGPTUsageService(),
            claude: ImmediateClaudeUsageService(),
            grok: grok,
            restorer: GrokSessionRestorerSpy()
        )
        grok.enqueue(.success(sampleGrok(session: 11, weekly: 40)))
        model.setGrokCredential(
            WebCredential(cookieName: "sso", value: "token-A", cookieHeader: "sso=token-A")
        )
        await grok.waitUntilFetchStartedCount(1)
        await waitUntilRefreshIdle(model)
        #expect(model.v2LastNotifiedMeterId(for: .grok) == nil)

        grok.enqueue(.success(sampleGrok(session: 5, weekly: 18)))
        await model.refreshAll()
        await waitUntilRefreshIdle(model)
        #expect(model.v2LastNotifiedMeterId(for: .grok) == "grok.weekly")
        #expect(model.v2Snapshot(for: .grok)?.displayedPrimaryMeter?.meterId == "grok.weekly")
        #expect(model.grok.primaryRemainingPercent == 18)
    }

    @Test("Preferred ChatGPT cookie still fetches when a second session cookie name is present")
    @MainActor
    func preferredChatGPTCookieStillFetchesWithSecondName() async {
        let chatGPT = ControllableChatGPTUsageService()
        chatGPT.enqueue(.success(sampleChatGPT(session: 44, weekly: nil)))
        let model = makeModel(
            chatGPT: chatGPT,
            claude: ImmediateClaudeUsageService(),
            grok: ImmediateGrokUsageService(),
            restorer: GrokSessionRestorerSpy()
        )
        model.setChatGPTCredential(
            WebCredential(
                cookieName: "__Secure-next-auth.session-token",
                value: "chatgpt-token",
                cookieHeader: "__Secure-next-auth.session-token=chatgpt-token; next-auth.session-token=other-token"
            )
        )
        await model.refreshAll()
        await waitUntilRefreshIdle(model)

        #expect(model.chatGPT.isLoaded)
        #expect(model.chatGPT.sessionPercent == 44)
        #expect(model.v2Snapshot(for: .chatGPT)?.displayedPrimaryMeter?.remainingPercent == 44)
        #expect(chatGPT.cookieHeaders.count == 1)
    }

    @MainActor
    private func makeModel(
        chatGPT: any ChatGPTUsageFetching,
        claude: any ClaudeUsageFetching,
        grok: GrokUsageFetching,
        restorer: GrokSessionRestorerSpy,
        chatGPTCookieSource: (any ChatGPTRefreshCookieSource)? = nil,
        credentialStore: KeychainManager? = nil
    ) -> UsageViewModel {
        UsageViewModel(
            claudeService: claude,
            chatGPTService: chatGPT,
            chatGPTCookieSource: chatGPTCookieSource,
            grokService: grok,
            grokSessionRestorer: restorer,
            grokCookieSource: EmptyGrokRefreshCookieSource(),
            credentialStore: credentialStore ?? KeychainManager(inMemory: true)
        )
    }

    private func chatGPTCredential(_ token: String) -> WebCredential {
        WebCredential(
            cookieName: "__Secure-next-auth.session-token",
            value: token,
            cookieHeader: "__Secure-next-auth.session-token=\(token)"
        )
    }

    private func chatGPTCookie(_ token: String) -> HTTPCookie {
        HTTPCookie(
            properties: [
                .domain: "chatgpt.com",
                .path: "/",
                .name: "__Secure-next-auth.session-token",
                .value: token,
                .secure: "TRUE"
            ]
        )!
    }

    @MainActor
    private func waitUntilRefreshIdle(_ model: UsageViewModel) async {
        while model.isLoading {
            await Task.yield()
        }
    }

    private func sampleChatGPT(session: Int, weekly: Int?) -> ChatGPTUsage {
        ChatGPTUsage(
            sessionRemainingPercent: session,
            resetText: "5h",
            weeklyRemainingPercent: weekly,
            weeklyResetText: weekly == nil ? nil : "w"
        )
    }

    private func sampleClaude(session: Int, weekly: Int) -> ClaudeUsage {
        ClaudeUsage(
            sessionRemainingPercent: session,
            weeklyRemainingPercent: weekly,
            resetText: "a",
            weeklyResetText: "b"
        )
    }

    private func sampleGrok(session: Int, weekly: Int?) -> GrokUsage {
        GrokUsage(
            sessionRemainingPercent: session,
            resetText: "s",
            sessionWindowSeconds: 7200,
            weeklyRemainingPercent: weekly,
            weeklyResetText: weekly == nil ? nil : "w",
            weeklyRelativeResetText: weekly == nil ? nil : "r"
        )
    }
}

@MainActor
final class MutableChatGPTRefreshCookieSource: ChatGPTRefreshCookieSource {
    var cookies: [HTTPCookie]
    private(set) var readCount = 0

    init(cookies: [HTTPCookie]) {
        self.cookies = cookies
    }

    func chatGPTCookies() async -> [HTTPCookie] {
        readCount += 1
        return cookies
    }
}

final class ImmediateGrokUsageService: GrokUsageFetching, @unchecked Sendable {
    func fetchUsage(
        rateLimitsCookieHeader: String,
        weeklyCookieHeader: String
    ) async throws -> GrokUsage {
        GrokUsage(
            sessionRemainingPercent: 100,
            resetText: "ok",
            sessionWindowSeconds: 7200,
            weeklyRemainingPercent: nil,
            weeklyResetText: nil,
            weeklyRelativeResetText: nil
        )
    }
}

final class ImmediateChatGPTUsageService: ChatGPTUsageFetching, @unchecked Sendable {
    func fetchUsage(cookieHeader: String) async throws -> ChatGPTUsage {
        ChatGPTUsage(
            sessionRemainingPercent: 100,
            resetText: "ok",
            weeklyRemainingPercent: nil,
            weeklyResetText: nil
        )
    }
}

final class ImmediateClaudeUsageService: ClaudeUsageFetching, @unchecked Sendable {
    func fetchUsage(sessionKey: String) async throws -> ClaudeUsage {
        ClaudeUsage(
            sessionRemainingPercent: 100,
            weeklyRemainingPercent: 100,
            resetText: "ok",
            weeklyResetText: "ok"
        )
    }
}

final class ControllableChatGPTUsageService: ChatGPTUsageFetching, @unchecked Sendable {
    private var queued: [Result<ChatGPTUsage, Error>] = []
    private(set) var cookieHeaders: [String] = []

    func enqueue(_ result: Result<ChatGPTUsage, Error>) {
        queued.append(result)
    }

    func fetchUsage(cookieHeader: String) async throws -> ChatGPTUsage {
        cookieHeaders.append(cookieHeader)
        return try queued.removeFirst().get()
    }
}

final class ControllableClaudeUsageService: ClaudeUsageFetching, @unchecked Sendable {
    private var queued: [Result<ClaudeUsage, Error>] = []
    private(set) var sessionKeys: [String] = []

    func enqueue(_ result: Result<ClaudeUsage, Error>) {
        queued.append(result)
    }

    func fetchUsage(sessionKey: String) async throws -> ClaudeUsage {
        sessionKeys.append(sessionKey)
        return try queued.removeFirst().get()
    }
}
