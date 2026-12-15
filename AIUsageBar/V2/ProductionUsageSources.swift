import Foundation

final class ChatGPTProductionUsageSource: UsageSource {
    let service: any ChatGPTUsageFetching
    let cookieHeader: String
    let accountCredential: String
    private(set) var lastUsage: ChatGPTUsage?
    var provider: UsageProviderID { .chatGPT }
    var sourceType: UsageSourceType { .appWebKit }

    init(
        service: any ChatGPTUsageFetching,
        cookieHeader: String,
        accountCredential: String
    ) {
        self.service = service
        self.cookieHeader = cookieHeader
        self.accountCredential = accountCredential
    }

    func fetchSnapshot() async throws -> UsageSnapshot {
        guard accountCredential.isEmpty || UsageIdentity.chatGPTCredential(in: cookieHeader) == accountCredential else {
            throw AIUsageServiceError.localCredentialMismatch("ChatGPT")
        }
        let usage = try await service.fetchUsage(cookieHeader: cookieHeader)
        lastUsage = usage
        return V1UsageAdapters.chatGPTSnapshot(
            usage: usage,
            token: accountCredential
        )
    }
}

final class ClaudeProductionUsageSource: UsageSource {
    let service: any ClaudeUsageFetching
    let sessionKey: String
    private(set) var lastUsage: ClaudeUsage?
    var provider: UsageProviderID { .claude }
    var sourceType: UsageSourceType { .appWebKit }

    init(service: any ClaudeUsageFetching, sessionKey: String) {
        self.service = service
        self.sessionKey = sessionKey
    }

    func fetchSnapshot() async throws -> UsageSnapshot {
        let usage = try await service.fetchUsage(sessionKey: sessionKey)
        lastUsage = usage
        return V1UsageAdapters.claudeSnapshot(
            usage: usage,
            sessionKey: sessionKey,
            organizationID: usage.organizationID
        )
    }
}

final class GrokProductionUsageSource: UsageSource {
    let service: GrokUsageFetching
    let rateLimitsCookieHeader: String
    let weeklyCookieHeader: String
    let accountCredential: String
    private(set) var lastUsage: GrokUsage?
    var provider: UsageProviderID { .grok }
    var sourceType: UsageSourceType { .appWebKit }

    init(
        service: GrokUsageFetching,
        rateLimitsCookieHeader: String,
        weeklyCookieHeader: String,
        accountCredential: String
    ) {
        self.service = service
        self.rateLimitsCookieHeader = rateLimitsCookieHeader
        self.weeklyCookieHeader = weeklyCookieHeader
        self.accountCredential = accountCredential
    }

    func fetchSnapshot() async throws -> UsageSnapshot {
        guard accountCredential.isEmpty || (
            GrokService.ssoToken(from: rateLimitsCookieHeader) == accountCredential &&
            GrokService.ssoToken(from: weeklyCookieHeader) == accountCredential
        ) else { throw AIUsageServiceError.httpStatus("Grok", 401) }
        let now = Date()
        let usage = V1UsageAdapters.droppingElapsedGrokWeekly(
            try await service.fetchUsage(
                rateLimitsCookieHeader: rateLimitsCookieHeader,
                weeklyCookieHeader: weeklyCookieHeader
            ),
            now: now
        )
        lastUsage = usage
        return V1UsageAdapters.grokSnapshot(usage: usage, sso: accountCredential, asOf: now)
    }
}

final class AntigravityProductionUsageSource: UsageSource {
    static let localCLIAccountKey = "local-cli"

    let service: any AntigravityUsageFetching
    let now: () -> Date
    private(set) var lastUsage: AntigravityUsage?
    var provider: UsageProviderID { .antigravity }
    var sourceType: UsageSourceType { .officialLocalQuotaState }

    init(
        service: any AntigravityUsageFetching,
        now: @escaping () -> Date = Date.init
    ) {
        self.service = service
        self.now = now
    }

    func fetchSnapshot() async throws -> UsageSnapshot {
        let observedAt = now()
        let usage = try await service.fetchUsage(now: observedAt)
        lastUsage = usage
        return V1UsageAdapters.antigravitySnapshot(
            usage: usage,
            accountKey: Self.localCLIAccountKey,
            asOf: observedAt
        )
    }
}

enum GrokV2RecoveryGate {
    static func isRecovered(
        snapshot: UsageSnapshot?,
        expectedAccountKey: String?,
        cookiePresent: Bool,
        webKitReady: Bool,
        now: Date = Date()
    ) -> Bool {
        guard let snapshot else {
            return RecoverySuccessPolicy.isSuccess(
                fetchSucceeded: false,
                parsedValid: false,
                expectedAccountKey: expectedAccountKey,
                snapshotAccountKey: nil,
                accountKeyUnavailable: expectedAccountKey == nil,
                cookiePresent: cookiePresent,
                webKitReady: webKitReady
            )
        }

        // An elapsed primary reset is not an identity failure. Recovery may
        // succeed on .expired so a still-valid short window can replace an
        // elapsed Grok weekly overlay; commit still refuses first-load expiry.
        let parsedValid = snapshot.validity(now: now, expectedAccountKey: expectedAccountKey) != .invalid
        return RecoverySuccessPolicy.isSuccess(
            fetchSucceeded: true,
            parsedValid: parsedValid,
            expectedAccountKey: expectedAccountKey,
            snapshotAccountKey: snapshot.accountKey,
            accountKeyUnavailable: snapshot.accountKeyUnavailable,
            cookiePresent: cookiePresent,
            webKitReady: webKitReady
        )
    }
}

struct V2RuntimeState {
    var cache = UsageAccountCache()
    var grokRecovery = RecoveryCoordinator()
    var chatGPTRecovery = RecoveryCoordinator()
    var claudeRecovery = RecoveryCoordinator()
    var antigravityRecovery = RecoveryCoordinator()
    var lastSnapshots: [UsageProviderID: UsageSnapshot] = [:]
    var restoredFromPersistence: Set<UsageProviderID> = []
    var pathInvocations = 0
    var fetchInvocations: [UsageProviderID: Int] = [:]

    mutating func noteFetch(_ provider: UsageProviderID) {
        pathInvocations += 1
        fetchInvocations[provider, default: 0] += 1
    }

    private func hasCurrentWeekly(_ snapshot: UsageSnapshot, now: Date) -> Bool {
        guard snapshot.provider == .chatGPT
            || snapshot.provider == .claude
            || snapshot.provider == .antigravity else { return false }
        return snapshot.meters.contains {
            ($0.meterId == "chatgpt.secondary_window"
                || $0.meterId == "claude.seven_day"
                || $0.meterId == "antigravity.weekly") &&
            $0.remainingPercent != nil && ($0.resetAt ?? .distantFuture) > now
        }
    }

    @discardableResult
    mutating func commit(_ snapshot: UsageSnapshot, now: Date = Date()) -> Bool {
        guard !snapshot.accountKeyUnavailable, snapshot.accountKey != nil else {
            return false
        }
        if let existing = lastSnapshots[snapshot.provider],
           existing.accountKey != snapshot.accountKey {
            return false
        }

        switch snapshot.validity(now: now, expectedAccountKey: snapshot.accountKey) {
        case .fresh:
            lastSnapshots[snapshot.provider] = snapshot
            restoredFromPersistence.remove(snapshot.provider)
            cache.store(snapshot)
            return true
        case .expired:
            // Keep the snapshot for refresh tracking. Presentation masks expired meters.
            guard lastSnapshots[snapshot.provider] != nil || hasCurrentWeekly(snapshot, now: now) else {
                return false
            }
            lastSnapshots[snapshot.provider] = snapshot
            restoredFromPersistence.remove(snapshot.provider)
            cache.store(snapshot)
            return true
        case .staleButValid, .invalid:
            return false
        }
    }

    mutating func restoreLastGood(
        _ snapshot: UsageSnapshot,
        expectedAccountKey: String?,
        now: Date = Date()
    ) -> Bool {
        guard !snapshot.accountKeyUnavailable, let accountKey = snapshot.accountKey else {
            return false
        }
        guard expectedAccountKey == accountKey else {
            return false
        }
        if let existing = lastSnapshots[snapshot.provider],
           existing.accountKey != accountKey {
            return false
        }

        switch snapshot.validity(now: now, expectedAccountKey: expectedAccountKey) {
        case .expired where !hasCurrentWeekly(snapshot, now: now), .invalid:
            return false
        case .fresh, .staleButValid, .expired:
            lastSnapshots[snapshot.provider] = snapshot
            restoredFromPersistence.insert(snapshot.provider)
            return true
        }
    }

    mutating func invalidateProvider(_ provider: UsageProviderID, accountKey: String?) {
        switch provider {
        case .grok:
            grokRecovery.invalidate()
        case .chatGPT:
            chatGPTRecovery.invalidate()
        case .claude:
            claudeRecovery.invalidate()
        case .antigravity:
            antigravityRecovery.invalidate()
        default:
            break
        }
        if let accountKey {
            cache.invalidateAccount(provider: provider, accountKey: accountKey)
        }
        lastSnapshots[provider] = nil
        restoredFromPersistence.remove(provider)
    }
}
