import Foundation

enum V1UsageAdapters {
    static func chatGPTSnapshot(
        usage: ChatGPTUsage,
        token: String,
        asOf: Date = Date()
    ) -> UsageSnapshot {
        var meters: [UsageMeter] = [
            UsageMeter(
                meterId: "chatgpt.primary_window",
                window: .unknown,
                windowLabel: .primaryWindow,
                availability: usage.sessionRemainingPercent == nil ? .unavailable : .available,
                remainingPercent: usage.sessionRemainingPercent,
                usedPercent: usage.sessionRemainingPercent.map { 100 - $0 },
                resetAt: usage.sessionResetAt,
                isDisplayedPrimary: usage.sessionRemainingPercent != nil,
                resetText: usage.resetText,
                windowDurationSeconds: usage.hasExplicitLengths && usage.sessionRemainingPercent != nil ? 18_000 : nil
            )
        ]
        let secondaryRemaining = usage.weeklyRemainingPercent
        meters.append(
            UsageMeter(
                meterId: "chatgpt.secondary_window",
                window: .unknown,
                windowLabel: .secondaryWindow,
                availability: usage.weeklyUnavailable ? .unavailable : .available,
                unavailableReason: usage.weeklyUnavailableReason,
                remainingPercent: secondaryRemaining,
                usedPercent: secondaryRemaining.map { max(0, 100 - $0) },
                resetAt: usage.weeklyUnavailable ? nil : usage.weeklyResetAt,
                isDisplayedPrimary: usage.sessionRemainingPercent == nil,
                resetText: usage.weeklyUnavailable ? nil : usage.weeklyResetText,
                windowDurationSeconds: usage.hasExplicitLengths && !usage.weeklyUnavailable ? 604_800 : nil
            )
        )
        let accountKey = UsageIdentity.accountKey(from: token)
        return UsageSnapshot(
            provider: .chatGPT,
            accountKey: accountKey,
            accountKeyUnavailable: accountKey == nil,
            sourceType: .appWebKit,
            asOf: asOf,
            meters: meters,
            health: .available
        )
    }

    static func claudeSnapshot(
        usage: ClaudeUsage,
        sessionKey: String,
        organizationID: String?,
        asOf: Date = Date()
    ) -> UsageSnapshot {
        let accountKey = UsageIdentity.accountKey(from: sessionKey)
            ?? organizationID.flatMap(UsageIdentity.accountKey(from:))
        return UsageSnapshot(
            provider: .claude,
            accountKey: accountKey,
            accountKeyUnavailable: accountKey == nil,
            sourceType: .appWebKit,
            asOf: asOf,
            meters: [
                UsageMeter(
                    meterId: "claude.five_hour",
                    window: .unknown,
                    windowLabel: .fiveHourWindow,
                    availability: usage.sessionRemainingPercent == nil ? .unavailable : .available,
                    remainingPercent: usage.sessionRemainingPercent,
                    usedPercent: usage.sessionRemainingPercent.map { 100 - $0 },
                    resetAt: usage.sessionResetAt,
                    isDisplayedPrimary: usage.sessionRemainingPercent != nil,
                    resetText: usage.resetText
                ),
                UsageMeter(
                    meterId: "claude.seven_day",
                    window: .unknown,
                    windowLabel: .sevenDayWindow,
                    availability: usage.weeklyRemainingPercent == nil ? .unavailable : .available,
                    unavailableReason: usage.weeklyUnavailableReason,
                    remainingPercent: usage.weeklyRemainingPercent,
                    usedPercent: usage.weeklyRemainingPercent.map { max(0, 100 - $0) },
                    resetAt: usage.weeklyRemainingPercent == nil ? nil : usage.weeklyResetAt,
                    isDisplayedPrimary: usage.sessionRemainingPercent == nil,
                    resetText: usage.weeklyRemainingPercent == nil ? nil : usage.weeklyResetText
                )
            ],
            health: .available
        )
    }

    static func droppingElapsedGrokWeekly(_ usage: GrokUsage, now: Date = Date()) -> GrokUsage {
        guard let weeklyResetAt = usage.weeklyResetAt, weeklyResetAt <= now else {
            return usage
        }
        return GrokUsage(
            sessionRemainingPercent: usage.sessionRemainingPercent,
            resetText: usage.resetText,
            sessionWindowSeconds: usage.sessionWindowSeconds,
            weeklyRemainingPercent: nil,
            weeklyResetText: nil,
            weeklyRelativeResetText: nil,
            sessionResetAt: usage.sessionResetAt,
            weeklyResetAt: nil,
            weeklyRateLimited: usage.weeklyRateLimited,
            weeklyRateLimitRetryAfter: usage.weeklyRateLimitRetryAfter
        )
    }

    static func grokSnapshot(
        usage: GrokUsage,
        sso: String,
        asOf: Date = Date()
    ) -> UsageSnapshot {
        let usage = droppingElapsedGrokWeekly(usage, now: asOf)
        var meters: [UsageMeter] = [
            UsageMeter(
                meterId: "grok.short",
                window: .rollingCustom,
                windowLabel: .shortWindow,
                remainingPercent: usage.sessionRemainingPercent,
                usedPercent: max(0, 100 - usage.sessionRemainingPercent),
                resetAt: usage.sessionResetAt,
                isDisplayedPrimary: false,
                resetText: usage.resetText,
                windowDurationSeconds: usage.sessionWindowSeconds > 0 ? usage.sessionWindowSeconds : nil
            )
        ]
        if let weekly = usage.weeklyRemainingPercent {
            meters.append(
                UsageMeter(
                    meterId: "grok.weekly",
                    window: .weekly,
                    windowLabel: .weeklyWindow,
                    remainingPercent: weekly,
                    usedPercent: max(0, 100 - weekly),
                    resetAt: usage.weeklyResetAt,
                    isDisplayedPrimary: true,
                    resetText: usage.weeklyResetText,
                    weeklyRelativeResetText: usage.weeklyRelativeResetText
                )
            )
        }
        if usage.weeklyRemainingPercent == nil {
            meters.append(UsageMeter(
                meterId: "grok.weekly", window: .weekly, windowLabel: .weeklyWindow,
                availability: .unavailable, unavailableReason: usage.weeklyUnavailableReason,
                remainingPercent: nil, usedPercent: nil, resetAt: nil, isDisplayedPrimary: true
            ))
        }
        let accountKey = UsageIdentity.accountKey(from: sso)
        return UsageSnapshot(
            provider: .grok,
            accountKey: accountKey,
            accountKeyUnavailable: accountKey == nil,
            sourceType: .appWebKit,
            asOf: asOf,
            meters: meters,
            health: .available
        )
    }

    static func antigravitySnapshot(
        usage: AntigravityUsage,
        accountKey: String = AntigravityProductionUsageSource.localCLIAccountKey,
        asOf: Date = Date()
    ) -> UsageSnapshot {
        let meters: [UsageMeter] = [
            UsageMeter(
                meterId: "antigravity.five_hour",
                window: .rolling5Hour,
                windowLabel: .fiveHourWindow,
                availability: usage.sessionRemainingPercent == nil ? .unavailable : .available,
                remainingPercent: usage.sessionRemainingPercent,
                usedPercent: usage.sessionRemainingPercent.map { max(0, 100 - $0) },
                resetAt: usage.sessionResetAt,
                isDisplayedPrimary: usage.sessionRemainingPercent != nil,
                resetText: usage.resetText,
                windowDurationSeconds: usage.sessionRemainingPercent != nil ? 18_000 : nil
            ),
            UsageMeter(
                meterId: "antigravity.weekly",
                window: .weekly,
                windowLabel: .weeklyWindow,
                availability: usage.weeklyRemainingPercent == nil ? .unavailable : .available,
                unavailableReason: usage.weeklyUnavailableReason,
                remainingPercent: usage.weeklyRemainingPercent,
                usedPercent: usage.weeklyRemainingPercent.map { max(0, 100 - $0) },
                resetAt: usage.weeklyRemainingPercent == nil ? nil : usage.weeklyResetAt,
                isDisplayedPrimary: usage.sessionRemainingPercent == nil,
                resetText: usage.weeklyRemainingPercent == nil ? nil : usage.weeklyResetText,
                windowDurationSeconds: usage.weeklyRemainingPercent != nil ? 604_800 : nil
            )
        ]
        return UsageSnapshot(
            provider: .antigravity,
            accountKey: accountKey,
            accountKeyUnavailable: accountKey.isEmpty,
            sourceType: .officialLocalQuotaState,
            asOf: asOf,
            meters: meters,
            health: .available
        )
    }
}
