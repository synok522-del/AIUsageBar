//
//  UsageInfo.swift
//  AIUsageBar
//
//  Created by Kenny Hung on 2026/8/17.
//


import CoreGraphics
import Foundation

struct UsageInfo {
    var sessionPercent: Int? = 0
    var weeklyPercent: Int = 0
    var weeklyAvailable: Bool = false
    var weeklyUnavailable: Bool = false
    var resetText: String = ""
    var weeklyResetText: String = ""
    var sessionResetText: String? = nil
    var weeklyRelativeResetText: String? = nil
    var sessionWindowLabel: UsageWindowLabel = .primaryWindow
    var weeklyWindowLabel: UsageWindowLabel = .secondaryWindow
    var sessionWindowSeconds: Int = 0
    var isLoaded: Bool = false
    var errorMessage: String?
    var isStale: Bool = false
    var observedAt: Date?
    var weeklyUnavailableReason: UsageUnavailableReason? = nil
    var unavailableReason: UsageUnavailableReason? = nil

    var sessionResetAt: Date?
    var weeklyResetAt: Date?

    // An elapsed session is still the selected meter. Only a missing session
    // selects weekly, so crossing a reset cannot silently switch the menu bar.
    var usesWeeklyOnly: Bool { sessionPercent == nil && sessionResetAt == nil }

    func current(at now: Date = Date()) -> UsageInfo {
        var result = self
        if let sessionResetAt, sessionResetAt <= now {
            result.sessionPercent = nil
            result.resetText = ""
            result.sessionResetText = nil
        }
        if let weeklyResetAt, weeklyResetAt <= now {
            result.weeklyAvailable = false
            result.weeklyUnavailable = true
            result.weeklyResetText = ""
            result.weeklyRelativeResetText = nil
        }
        return result
    }

    var primaryRemainingPercent: Int {
        menuBarRemainingPercent(for: .grok) ?? -1
    }

    var grokRemainingPercent: Int? {
        guard isLoaded, weeklyAvailable, !weeklyUnavailable,
              (0...100).contains(weeklyPercent) else { return nil }
        return weeklyPercent
    }

    func menuBarRemainingPercent(for provider: UsageProvider, now: Date = Date()) -> Int? {
        guard isLoaded, errorMessage == nil, !isStale else { return nil }
        let info = current(at: now)
        let percent = provider == .grok || usesWeeklyOnly ? info.grokRemainingPercent : info.sessionPercent
        return percent.map { min(max($0, 0), 100) }
    }

    var primaryResetText: String {
        if weeklyAvailable {
            return weeklyResetText.isEmpty
                ? resetText
                : L10n.resetsAbsolute(weeklyResetText)
        }
        return resetText
    }

    // Card-only formatting keeps menu-bar and notification reset behavior unchanged.
    var cardResetText: String {
        ServiceSupport.combinedResetText(
            session: resetText,
            weekly: weeklyAvailable && !weeklyUnavailable ? weeklyResetText : ""
        )
    }

    var staleCaption: String? {
        guard isStale, let observedAt else {
            return nil
        }
        return StaleUsagePresentation.caption(asOf: observedAt)
    }

    func providerFreshnessCaption(now: Date = Date()) -> String? {
        ProviderFreshnessPresentation.caption(for: self, now: now)
    }
}

enum ProviderFreshnessPresentation {
    static func caption(for info: UsageInfo, now: Date = Date()) -> String? {
        guard info.isLoaded, let observedAt = info.observedAt else { return nil }
        let relative = StaleUsagePresentation.relative(asOf: observedAt, now: now)
        if info.errorMessage != nil {
            return info.isStale
                ? L10n.providerRefreshFailedStale(relative)
                : L10n.providerRefreshFailed(relative)
        }
        return info.isStale
            ? L10n.providerDataStale(relative)
            : nil
    }
}

struct GrokCardPresentation: Equatable {
    var showsSessionRow: Bool
    var showsWeeklyRow: Bool
    var sessionPercent: Int?
    var weeklyPercent: Int?
    var sessionResetText: String?
    var weeklyResetText: String?
    var weeklyUnavailableText: String?

    var displayedRowCount: Int {
        (showsSessionRow ? 1 : 0) + (showsWeeklyRow ? 1 : 0)
    }

    static func from(_ info: UsageInfo, now: Date = Date()) -> GrokCardPresentation {
        let info = info.current(at: now)
        // Short-window fields remain available internally but are never displayed.
        let weeklyAvailable = info.grokRemainingPercent != nil
        let reason = info.weeklyUnavailableReason ?? info.unavailableReason ?? .absent
        return GrokCardPresentation(
            showsSessionRow: false,
            showsWeeklyRow: true,
            sessionPercent: nil,
            weeklyPercent: weeklyAvailable ? info.weeklyPercent : nil,
            sessionResetText: nil,
            weeklyResetText: weeklyAvailable && !info.weeklyResetText.isEmpty
                ? L10n.resetsAbsolute(info.weeklyResetText)
                : nil,
            weeklyUnavailableText: weeklyAvailable ? nil
                : L10n.windowDataUnavailable + " · " + reason.localizedDescription
        )
    }
}

struct AntigravityCardPresentation: Equatable {
    var showsMeters: Bool
    var stateText: String?
    var sessionPercent: Int?
    var weeklyPercent: Int?
    var weeklyUnavailableText: String?
    var resetText: String
    var footnotes: [String]

    static func from(_ info: UsageInfo, now: Date = Date()) -> AntigravityCardPresentation {
        let current = info.current(at: now)
        if let error = current.errorMessage {
            return AntigravityCardPresentation(
                showsMeters: false,
                stateText: error,
                sessionPercent: nil,
                weeklyPercent: nil,
                weeklyUnavailableText: nil,
                resetText: "",
                footnotes: [current.providerFreshnessCaption(now: now)].compactMap { $0 }
            )
        }
        guard current.isLoaded else {
            return AntigravityCardPresentation(
                showsMeters: true,
                stateText: nil,
                sessionPercent: nil,
                weeklyPercent: nil,
                weeklyUnavailableText: nil,
                resetText: "",
                footnotes: [L10n.updating]
            )
        }
        let weeklyRow = OptionalMeterRowBinding(
            isSupported: current.weeklyAvailable || current.weeklyUnavailable,
            info: current,
            unavailableText: L10n.windowDataUnavailable
                + (current.weeklyUnavailableReason.map { " · " + $0.localizedDescription } ?? ""),
            resetText: nil
        )
        return AntigravityCardPresentation(
            showsMeters: true,
            stateText: nil,
            sessionPercent: current.sessionPercent,
            weeklyPercent: weeklyRow.percent,
            weeklyUnavailableText: weeklyRow.unavailableText,
            resetText: current.cardResetText,
            footnotes: [current.providerFreshnessCaption(now: now)].compactMap { $0 }
        )
    }
}

enum UsageProvider: Hashable {
    case chatGPT
    case claude
    case grok
    case antigravity
}

struct ProviderVisibilityPolicy {
    let isChatGPTAuthenticated: Bool
    let isClaudeAuthenticated: Bool
    let isGrokAuthenticated: Bool
    let isAntigravityEnabled: Bool

    init(
        isChatGPTAuthenticated: Bool,
        isClaudeAuthenticated: Bool,
        isGrokAuthenticated: Bool = false,
        isAntigravityEnabled: Bool = false
    ) {
        self.isChatGPTAuthenticated = isChatGPTAuthenticated
        self.isClaudeAuthenticated = isClaudeAuthenticated
        self.isGrokAuthenticated = isGrokAuthenticated
        self.isAntigravityEnabled = isAntigravityEnabled
    }

    init(
        chatGPTSessionToken: String,
        claudeSessionKey: String,
        grokSessionToken: String = "",
        isAntigravityEnabled: Bool = false
    ) {
        self.init(
            isChatGPTAuthenticated: !chatGPTSessionToken.isEmpty,
            isClaudeAuthenticated: !claudeSessionKey.isEmpty,
            isGrokAuthenticated: !grokSessionToken.isEmpty,
            isAntigravityEnabled: isAntigravityEnabled
        )
    }

    var visibleProviders: [UsageProvider] {
        var providers: [UsageProvider] = []

        if isChatGPTAuthenticated {
            providers.append(.chatGPT)
        }

        if isClaudeAuthenticated {
            providers.append(.claude)
        }

        if isGrokAuthenticated {
            providers.append(.grok)
        }

        if isAntigravityEnabled {
            providers.append(.antigravity)
        }

        return providers
    }

    var shouldShowSetupState: Bool {
        visibleProviders.isEmpty
    }

    var menuBarHelpText: String {
        let names = visibleProviders.map(\.displayName)

        switch names.count {
        case 0:
            return L10n.appName
        case 1:
            return L10n.remainingUsageOne(names[0])
        case 2:
            return L10n.remainingUsageTwo(names[0], names[1])
        case 3:
            return L10n.remainingUsageThree(names[0], names[1], names[2])
        default:
            return L10n.remainingUsageFour(names[0], names[1], names[2], names[3])
        }
    }

    func isVisible(_ provider: UsageProvider) -> Bool {
        visibleProviders.contains(provider)
    }
}

extension UsageProvider {
    var displayName: String {
        switch self {
        case .chatGPT:
            return "ChatGPT"
        case .claude:
            return "Claude"
        case .grok:
            return "Grok"
        case .antigravity:
            return "Antigravity"
        }
    }
}

enum UsageRefreshStatePolicy {
    static func shouldUpdateLastUpdated(
        claudeSucceeded: Bool,
        chatGPTSucceeded: Bool,
        grokSucceeded: Bool = false,
        antigravitySucceeded: Bool = false
    ) -> Bool {
        claudeSucceeded || chatGPTSucceeded || grokSucceeded || antigravitySucceeded
    }

    static func shouldClearStatusMessage(
        _ message: String,
        for provider: String
    ) -> Bool {
        message.hasPrefix("\(provider)：") ||
        message.hasPrefix("\(provider):") ||
        message.hasPrefix(L10n.rateLimitedPrefix(provider)) ||
        message == L10n.loginSucceeded(provider)
    }

    static func state(afterFailure current: UsageInfo, error: Error, now: Date = Date()) -> UsageInfo? {
        guard !isCancellation(error) else {
            return nil
        }

        let message = error.localizedDescription.isEmpty
            ? L10n.updateFailed
            : error.localizedDescription

        guard current.isLoaded else {
            return UsageInfo(errorMessage: message, unavailableReason: .forError(error))
        }

        var preserved = current
        preserved.errorMessage = message
        preserved.unavailableReason = .forError(error)
        if let observedAt = current.observedAt,
           now.timeIntervalSince(observedAt) >= UsageValidityPolicy.freshnessTTL {
            preserved.isStale = true
        }
        return preserved
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError ||
        (error as? URLError)?.code == .cancelled
    }
}

enum MenuBarStatusLayout {
    static func imageSize(providerCount: Int) -> (width: CGFloat, height: CGFloat) {
        if providerCount >= 4 {
            return (24, 18)
        }

        if providerCount >= 3 {
            return (24, 16)
        }

        return (24, 10)
    }

    static func barHeight(providerCount: Int) -> CGFloat {
        providerCount >= 3 ? 3 : 4
    }

    static func barY(
        index: Int,
        providerCount: Int,
        imageHeight: CGFloat,
        barHeight: CGFloat
    ) -> CGFloat {
        guard providerCount > 1 else {
            return (imageHeight - barHeight) / 2
        }

        let usable = imageHeight - barHeight
        let step = usable / CGFloat(providerCount - 1)
        return imageHeight - barHeight - CGFloat(index) * step
    }
}
