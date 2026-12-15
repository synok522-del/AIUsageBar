import Foundation
import Testing
@testable import AIUsageBar

@MainActor
struct Maintain6WindowTests {
    private func chat(_ primary: Any?, _ secondary: Any? = nil) throws -> UsageSnapshot {
        var limits: [String: Any] = [:]
        limits["primary_window"] = primary
        limits["secondary_window"] = secondary
        let usage = try ChatGPTService.parseUsage(["rate_limit": limits])
        return V1UsageAdapters.chatGPTSnapshot(usage: usage, token: "synthetic")
    }

    private func restore(_ snapshot: UsageSnapshot) throws -> UsageSnapshot {
        let record = try #require(LastGoodUsageStore.record(from: snapshot))
        let decoded = try JSONDecoder().decode(PersistedLastGoodRecord.self, from: JSONEncoder().encode(record))
        let key = try #require(snapshot.accountKey)
        return try #require(LastGoodUsageStore.snapshot(from: decoded,
            expectedProvider: snapshot.provider, expectedAccountKey: key))
    }

    @Test func lengthsControlBothRowsAndResets() throws {
        let short = ["limit_window_seconds": 18_000, "used_percent": 25, "reset_at": 2_000_000_000]
        let week = ["limit_window_seconds": 604_800, "used_percent": 90, "reset_at": 2_000_100_000]
        let unmarked = ["used_percent": 30]
        for (first, second, session, weekly) in [
            (week, nil, nil, 10), (unmarked, nil, 70, nil), (week, short, 75, 10),
            (short, short, nil, nil), (week, week, nil, nil), (unmarked, week, nil, 10),
            (short, unmarked, 75, nil), (unmarked, unmarked, 70, 70)
        ] as [([String: Int], [String: Int]?, Int?, Int?)] {
            let snapshot = try chat(first, second)
            for value in [snapshot, try restore(snapshot)] {
                let info = try #require(UsageInfoFromSnapshot.make(value, stale: false))
                #expect(info.sessionPercent == session)
                #expect((info.weeklyAvailable ? info.weeklyPercent : nil) == weekly)
                #expect(info.menuBarRemainingPercent(for: .chatGPT) == (session ?? weekly))
                #expect(value.displayedPrimaryMeter?.remainingPercent == (session ?? weekly))
                if session == 75 { #expect(info.sessionResetAt == Date(timeIntervalSince1970: 2_000_000_000)) }
                if weekly == 10 { #expect(info.weeklyResetAt == Date(timeIntervalSince1970: 2_000_100_000)) }
            }
        }
        for duration: Any in [3600, 18_000.1, "18000", true, NSNull()] as [Any] {
            let invalid: [String: Any] = ["used_percent": 1, "limit_window_seconds": duration]
            let snapshot = try chat(invalid, week)
            #expect(snapshot.meters.first?.remainingPercent == nil)
            #expect(snapshot.displayedPrimaryMeter?.remainingPercent == 10)
            let alone = try chat(invalid)
            #expect(alone.meters.allSatisfy { $0.remainingPercent == nil })
        }
    }

    @Test func restoredExplicitLengthsOverrideLegacyFlagsAndSlots() throws {
        var raw = try chat(["used_percent": 80], ["used_percent": 30])
        raw.meters[0].windowDurationSeconds = 604_800
        raw.meters[1].windowDurationSeconds = 18_000
        let reversed = try restore(raw)
        let rows = try #require(UsageInfoFromSnapshot.make(reversed, stale: true))
        #expect(rows.sessionPercent == 70)
        #expect(rows.weeklyPercent == 20)
        #expect(reversed.displayedPrimaryMeter?.remainingPercent == 70)
        raw.meters[1].windowDurationSeconds = 3_600
        let single = try restore(raw)
        let weekly = try #require(UsageInfoFromSnapshot.make(single, stale: true))
        #expect(weekly.sessionPercent == nil)
        #expect(weekly.weeklyPercent == 20)
        #expect(weekly.menuBarRemainingPercent(for: .chatGPT) == nil)
        raw.meters[1].windowDurationSeconds = 604_800
        let record = try #require(LastGoodUsageStore.record(from: raw))
        let key = try #require(raw.accountKey)
        #expect(LastGoodUsageStore.snapshot(from: record, expectedProvider: .chatGPT, expectedAccountKey: key) == nil)
    }

    @Test func missingAndBrokenSessionsPreserveWeekly() throws {
        for raw in [nil, NSNull(), true, ["utilization": false, "used_percent": false]] as [Any?] {
            var fields: [String: Any] = ["seven_day": ["utilization": 85]]
            fields["five_hour"] = raw
            let claude = try ClaudeService.parseUsage(fields)
            #expect(claude.sessionRemainingPercent == nil)
            #expect(claude.weeklyRemainingPercent == 15)
            let value = try chat(raw, ["used_percent": 85])
            #expect(value.meters.first?.remainingPercent == nil)
            #expect(value.displayedPrimaryMeter?.remainingPercent == 15)
            fields["seven_day"] = NSNull()
            #expect(throws: UsageReadError.self) { try ClaudeService.parseUsage(fields) }
        }
    }

    @Test func weeklyAlertsUseTheSelectedMeterAndNameIt() throws {
        let suite = "WindowTests-\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: UsageNotificationSettings.isEnabledKey)
        let manager = UsageNotificationManager(defaults: defaults)
        for used in [25, 90] {
            let gpt = try chat(["limit_window_seconds": 604_800, "used_percent": used])
            let usage = try ClaudeService.parseUsage(["seven_day": ["utilization": used]])
            let claude = V1UsageAdapters.claudeSnapshot(usage: usage, sessionKey: "synthetic", organizationID: nil)
            let c = try #require(UsageInfoFromSnapshot.make(claude, stale: false))
            let g = try #require(UsageInfoFromSnapshot.make(gpt, stale: false))
            #expect(c.menuBarRemainingPercent(for: .claude) == 100 - used)
            manager.evaluate(claude: c, chatGPT: g, grok: UsageInfo(), snapshots: [.claude: claude, .chatGPT: gpt])
        }
        #expect(manager.lastNotifiedMeterID(for: .claude) == "claude.seven_day")
        #expect(manager.lastNotifiedMeterID(for: .chatGPT) == "chatgpt.secondary_window")
        for provider in [UsageNotificationProvider.claude, .chatGPT] {
            #expect(manager.lastRecordedPercent(for: provider) == 10)
            #expect(provider.title(weekly: true).contains(L10n.weekly))
        }
    }

    @Test func failureAndElapsedValuesCannotNotifyOrFillMenu() throws {
        for failed in [true, false] {
            let suite = "WindowTests-\(UUID())"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: UsageNotificationSettings.isEnabledKey)
            let manager = UsageNotificationManager(defaults: defaults)
            let high = UsageInfo(sessionPercent: 80, weeklyPercent: 80, weeklyAvailable: true, isLoaded: true)
            manager.evaluate(claude: high, chatGPT: high, grok: high)
            let now = Date()
            let low = UsageInfo(sessionPercent: 5, weeklyPercent: 10, weeklyAvailable: true,
                isLoaded: true, errorMessage: failed ? "failed" : nil, observedAt: now,
                sessionResetAt: failed ? nil : now, weeklyResetAt: failed ? nil : now)
            manager.evaluate(claude: low, chatGPT: low, grok: low)
            for provider in [UsageProvider.claude, .chatGPT, .grok] {
                #expect(low.menuBarRemainingPercent(for: provider) == nil)
            }
            for provider in [UsageNotificationProvider.claude, .chatGPT, .grok] {
                #expect(!manager.hasNotified(provider))
                #expect(manager.lastRecordedPercent(for: provider) == 80)
            }
            #expect((low.providerFreshnessCaption() != nil) == failed)
            #expect((GrokCardPresentation.from(low).weeklyPercent != nil) == failed)
        }
    }

    @Test func legacyRestoreExpiresEachRowIndependently() throws {
        let now = Date()
        for shortExpired in [true, false] {
            var snapshot = try chat(["used_percent": 30], ["used_percent": 80])
            snapshot.meters[0].resetAt = shortExpired ? now : now.addingTimeInterval(60)
            snapshot.meters[1].resetAt = shortExpired ? now.addingTimeInterval(60) : now
            let restored = try restore(snapshot)
            var runtime = V2RuntimeState()
            let accepted = runtime.restoreLastGood(restored, expectedAccountKey: restored.accountKey, now: now)
            #expect(accepted)
            let info = try #require(UsageInfoFromSnapshot.make(restored, stale: true, now: now))
            #expect(info.sessionPercent == (shortExpired ? nil : 70))
            #expect(info.weeklyAvailable == shortExpired)
            #expect(info.menuBarRemainingPercent(for: .chatGPT, now: now) == nil)
            let fresh = try #require(UsageInfoFromSnapshot.make(snapshot, stale: false, now: now))
            #expect(fresh.menuBarRemainingPercent(for: .chatGPT, now: now) == (shortExpired ? nil : 70))
        }
    }
}
