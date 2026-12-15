import Foundation

/// Disk DTO for a verified last-good usage snapshot.
///
/// Never persist cookies, tokens, session keys, auth headers, or relative
/// reset strings. Relative display is recomputed from `resetAt` on restore.
struct PersistedLastGoodRecord: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    var schemaVersion: Int
    var provider: String
    var accountKey: String
    var asOf: Date
    var health: String
    var sourceType: String
    var meters: [PersistedLastGoodMeter]
}

struct PersistedLastGoodMeter: Codable, Equatable, Sendable {
    var meterId: String
    var window: String
    var windowLabel: String? = nil
    var availability: String? = nil
    var unavailableReason: UsageUnavailableReason? = nil
    var remainingPercent: Int?
    var usedPercent: Int?
    var resetAt: Date?
    var isDisplayedPrimary: Bool
    var absoluteUsed: Double?
    var absoluteRemaining: Double?
    var absoluteLimit: Double?
    var overage: Double?
    var entitlement: String?
    var windowDurationSeconds: Int?
}

protocol LastGoodUsageStoring: AnyObject {
    func save(_ snapshot: UsageSnapshot)
    func load(provider: UsageProviderID, accountKey: String) -> UsageSnapshot?
    func remove(provider: UsageProviderID, accountKey: String)
}

final class LastGoodUsageStore: LastGoodUsageStoring, @unchecked Sendable {
    static let keyPrefix = "aiusgbar.lastGood.v1."

    private let defaults: UserDefaults
    private let lock = NSLock()

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func save(_ snapshot: UsageSnapshot) {
        guard let record = Self.record(from: snapshot) else {
            return
        }
        guard let data = try? JSONEncoder().encode(record) else {
            return
        }
        lock.lock()
        defaults.set(data, forKey: Self.storageKey(provider: record.provider, accountKey: record.accountKey))
        lock.unlock()
    }

    func load(provider: UsageProviderID, accountKey: String) -> UsageSnapshot? {
        lock.lock()
        let data = defaults.data(forKey: Self.storageKey(provider: provider.rawValue, accountKey: accountKey))
        lock.unlock()
        guard let data else {
            return nil
        }
        guard let record = try? JSONDecoder().decode(PersistedLastGoodRecord.self, from: data) else {
            return nil
        }
        return Self.snapshot(from: record, expectedProvider: provider, expectedAccountKey: accountKey)
    }

    func remove(provider: UsageProviderID, accountKey: String) {
        lock.lock()
        defaults.removeObject(forKey: Self.storageKey(provider: provider.rawValue, accountKey: accountKey))
        lock.unlock()
    }

    static func storageKey(provider: String, accountKey: String) -> String {
        keyPrefix + provider + "." + accountKey
    }

    static func record(from snapshot: UsageSnapshot) -> PersistedLastGoodRecord? {
        guard snapshot.health == .available,
              !snapshot.accountKeyUnavailable,
              let accountKey = snapshot.accountKey,
              !accountKey.isEmpty else {
            return nil
        }
        return PersistedLastGoodRecord(
            schemaVersion: PersistedLastGoodRecord.currentSchemaVersion,
            provider: snapshot.provider.rawValue,
            accountKey: accountKey,
            asOf: snapshot.asOf,
            health: snapshot.health.rawValue,
            sourceType: snapshot.sourceType.rawValue,
            meters: snapshot.meters.map { meter in
                PersistedLastGoodMeter(
                    meterId: meter.meterId,
                    window: meter.window.rawValue,
                    windowLabel: meter.windowLabel.rawValue,
                    availability: meter.availability.rawValue,
                    unavailableReason: meter.unavailableReason,
                    remainingPercent: meter.remainingPercent,
                    usedPercent: meter.usedPercent,
                    resetAt: meter.resetAt,
                    isDisplayedPrimary: meter.isDisplayedPrimary,
                    absoluteUsed: meter.absoluteUsed,
                    absoluteRemaining: meter.absoluteRemaining,
                    absoluteLimit: meter.absoluteLimit,
                    overage: meter.overage,
                    entitlement: meter.entitlement,
                    windowDurationSeconds: meter.windowDurationSeconds
                )
            }
        )
    }

    static func snapshot(
        from record: PersistedLastGoodRecord,
        expectedProvider: UsageProviderID,
        expectedAccountKey: String
    ) -> UsageSnapshot? {
        // Schema/version mismatch fails closed. Unknown provider or health
        // values also fail closed rather than guessing.
        guard record.schemaVersion == PersistedLastGoodRecord.currentSchemaVersion else {
            return nil
        }
        guard record.provider == expectedProvider.rawValue,
              record.accountKey == expectedAccountKey,
              let provider = UsageProviderID(rawValue: record.provider),
              provider == expectedProvider,
              let health = UsageSourceHealth(rawValue: record.health),
              health == .available,
              let sourceType = UsageSourceType(rawValue: record.sourceType) else {
            return nil
        }

        var meters: [UsageMeter] = record.meters.compactMap { meter in
            guard let window = UsageWindow(rawValue: meter.window), !meter.meterId.isEmpty else {
                return nil
            }
            let windowLabel: UsageWindowLabel
            if let rawLabel = meter.windowLabel {
                guard let decoded = UsageWindowLabel(rawValue: rawLabel) else { return nil }
                windowLabel = decoded
            } else {
                windowLabel = defaultWindowLabel(for: meter.meterId)
            }
            let availability: UsageMeterAvailability
            if let rawAvailability = meter.availability {
                guard let decoded = UsageMeterAvailability(rawValue: rawAvailability) else { return nil }
                availability = decoded
            } else {
                availability = .available
            }
            return UsageMeter(
                meterId: meter.meterId,
                window: window,
                windowLabel: windowLabel,
                availability: availability,
                unavailableReason: meter.unavailableReason,
                remainingPercent: meter.remainingPercent,
                usedPercent: meter.usedPercent,
                resetAt: meter.resetAt,
                isDisplayedPrimary: provider == .grok ? meter.meterId == "grok.weekly" : meter.isDisplayedPrimary,
                resetText: nil,
                weeklyRelativeResetText: nil,
                absoluteUsed: meter.absoluteUsed,
                absoluteRemaining: meter.absoluteRemaining,
                absoluteLimit: meter.absoluteLimit,
                overage: meter.overage,
                entitlement: meter.entitlement,
                windowDurationSeconds: meter.windowDurationSeconds
            )
        }
        guard meters.count == record.meters.count, !meters.isEmpty else {
            return nil
        }

        if provider == .chatGPT || provider == .claude || provider == .antigravity {
            guard Set(meters.map(\.meterId)).count == meters.count else { return nil }
            let chat = provider == .chatGPT
            let shortID: String
            let weekID: String
            let shortLabel: UsageWindowLabel
            let weekLabel: UsageWindowLabel
            switch provider {
            case .chatGPT:
                shortID = "chatgpt.primary_window"
                weekID = "chatgpt.secondary_window"
                shortLabel = .primaryWindow
                weekLabel = .secondaryWindow
            case .claude:
                shortID = "claude.five_hour"
                weekID = "claude.seven_day"
                shortLabel = .fiveHourWindow
                weekLabel = .sevenDayWindow
            default:
                shortID = "antigravity.five_hour"
                weekID = "antigravity.weekly"
                shortLabel = .fiveHourWindow
                weekLabel = .weeklyWindow
            }
            let explicit = chat && meters.contains { $0.windowDurationSeconds != nil }
            func resolve(_ id: String, seconds: Int, label: UsageWindowLabel) -> UsageMeter? {
                let claims = meters.filter { explicit ? $0.windowDurationSeconds == seconds : $0.meterId == id }
                guard claims.count == 1 else { return nil }
                var meter = claims[0]
                meter.meterId = id
                meter.windowLabel = label
                return meter
            }
            var short = resolve(shortID, seconds: 18_000, label: shortLabel)
            var week = resolve(weekID, seconds: 604_800, label: weekLabel)
            let useShort = short?.remainingPercent != nil
            short?.isDisplayedPrimary = useShort
            week?.isDisplayedPrimary = !useShort
            meters = [short, week].compactMap { $0 }
            guard !meters.isEmpty else { return nil }
        }

        return UsageSnapshot(
            provider: provider,
            accountKey: record.accountKey,
            accountKeyUnavailable: false,
            sourceType: sourceType,
            asOf: record.asOf,
            meters: meters,
            health: health
        )
    }

    private static func defaultWindowLabel(for meterId: String) -> UsageWindowLabel {
        switch meterId {
        case "chatgpt.primary_window": .primaryWindow
        case "chatgpt.secondary_window": .secondaryWindow
        case "claude.five_hour": .fiveHourWindow
        case "claude.seven_day": .sevenDayWindow
        case "grok.short": .shortWindow
        case "grok.weekly": .weeklyWindow
        case "antigravity.five_hour": .fiveHourWindow
        case "antigravity.weekly": .weeklyWindow
        default: .primaryWindow
        }
    }
}

enum UsageInfoFromSnapshot {
    static func make(_ snapshot: UsageSnapshot, stale: Bool, now: Date = Date()) -> UsageInfo? {
        guard let primary = snapshot.displayedPrimaryMeter
                ?? (snapshot.provider == .grok ? snapshot.meters.first : nil) else {
            return nil
        }

        switch snapshot.provider {
        case .chatGPT, .claude, .antigravity:
            let sessionID: String
            let weeklyID: String
            let sessionLabel: UsageWindowLabel
            let weeklyLabel: UsageWindowLabel
            switch snapshot.provider {
            case .chatGPT:
                sessionID = "chatgpt.primary_window"
                weeklyID = "chatgpt.secondary_window"
                sessionLabel = .primaryWindow
                weeklyLabel = .secondaryWindow
            case .claude:
                sessionID = "claude.five_hour"
                weeklyID = "claude.seven_day"
                sessionLabel = .fiveHourWindow
                weeklyLabel = .sevenDayWindow
            default:
                sessionID = "antigravity.five_hour"
                weeklyID = "antigravity.weekly"
                sessionLabel = .fiveHourWindow
                weeklyLabel = .weeklyWindow
            }
            let session = snapshot.meters.first { $0.meterId == sessionID }
            let weeklyMeter = snapshot.meters.first { $0.meterId == weeklyID }
            let weekly = displayedSecondary(weeklyMeter, observedAt: snapshot.asOf, now: now)
            let reset = relativeReset(session?.resetAt, now: now)
            return UsageInfo(
                sessionPercent: session?.remainingPercent,
                weeklyPercent: weekly?.percent ?? 0,
                weeklyAvailable: weekly != nil,
                weeklyUnavailable: weekly == nil,
                resetText: reset,
                weeklyResetText: weekly.flatMap { absoluteReset($0.resetAt) } ?? "",
                sessionResetText: reset,
                sessionWindowLabel: sessionLabel,
                weeklyWindowLabel: weeklyLabel,
                isLoaded: true,
                isStale: stale,
                observedAt: snapshot.asOf,
                weeklyUnavailableReason: weekly == nil ? (weeklyMeter?.unavailableReason ?? .absent) : nil,
                sessionResetAt: session?.resetAt,
                weeklyResetAt: weekly?.resetAt
            ).current(at: now)
        case .grok:
            let short = snapshot.meters.first(where: { $0.meterId == "grok.short" })
            let weekly = displayedSecondary(
                snapshot.meters.first(where: { $0.meterId == "grok.weekly" }),
                observedAt: snapshot.asOf,
                now: now
            )
            let sessionPercent = short?.remainingPercent ?? 0
            let sessionResetText = relativeReset(short?.resetAt ?? (weekly == nil ? primary.resetAt : nil), now: now)
            let weeklyRelativeResetText = weekly.map { relativeReset($0.resetAt, now: now) }
            return UsageInfo(
                sessionPercent: sessionPercent,
                weeklyPercent: weekly?.percent ?? 0,
                weeklyAvailable: weekly != nil,
                weeklyUnavailable: weekly == nil,
                resetText: weeklyRelativeResetText ?? sessionResetText,
                weeklyResetText: weekly.flatMap { absoluteReset($0.resetAt) } ?? "",
                sessionResetText: sessionResetText,
                weeklyRelativeResetText: weeklyRelativeResetText,
                sessionWindowSeconds: short?.windowDurationSeconds ?? 0,
                isLoaded: true,
                errorMessage: nil,
                isStale: stale,
                observedAt: snapshot.asOf,
                weeklyUnavailableReason: weekly == nil ? (snapshot.meters.first { $0.meterId == "grok.weekly" }?.unavailableReason ?? .absent) : nil,
                weeklyResetAt: weekly?.resetAt
            )
        default:
            return nil
        }
    }

    private struct SecondaryDisplay {
        var percent: Int
        var resetAt: Date?
    }

    private static func displayedSecondary(
        _ meter: UsageMeter?,
        observedAt: Date,
        now: Date
    ) -> SecondaryDisplay? {
        guard let meter,
              meter.availability == .available,
              let percent = meter.remainingPercent else {
            return nil
        }
        switch meter.validity(observedAt: observedAt, now: now, identityMatches: true) {
        case .fresh, .staleButValid:
            return SecondaryDisplay(percent: percent, resetAt: meter.resetAt)
        case .expired, .invalid:
            return nil
        }
    }

    private static func relativeReset(_ date: Date?, now: Date) -> String {
        guard let date else {
            return ""
        }
        return ServiceSupport.resetText(
            NSNumber(value: date.timeIntervalSince1970),
            now: now
        )
    }

    private static func absoluteReset(_ date: Date?) -> String? {
        guard let date else {
            return nil
        }
        let text = ServiceSupport.absoluteResetText(NSNumber(value: date.timeIntervalSince1970))
        return text.isEmpty ? nil : text
    }
}
