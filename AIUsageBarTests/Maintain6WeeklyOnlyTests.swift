import Foundation
import Testing
@testable import AIUsageBar

@MainActor
struct Maintain6WeeklyOnlyTests {
    @Test func unavailableWeeklyNeverDisplaysOrNotifiesFromShortWindow() throws {
        let now = Date()
        for state in ["absent", "malformed", "fetchFailed", "rateLimited", "elapsed", "restoredShortOnly"] {
            for withSnapshots in [false, true] {
                let suite = "Maintain6-\(UUID().uuidString)"
                let defaults = UserDefaults(suiteName: suite)!
                defer { defaults.removePersistentDomain(forName: suite) }
                defaults.set(true, forKey: UsageNotificationSettings.isEnabledKey)
                let manager = UsageNotificationManager(defaults: defaults)
                let high = snapshot(short: 90, weekly: 60, now: now)
                let highInfo = try #require(UsageInfoFromSnapshot.make(high, stale: false, now: now))
                manager.evaluate(claude: UsageInfo(), chatGPT: UsageInfo(), grok: highInfo,
                    snapshots: withSnapshots ? [.grok: high] : nil)
                #expect(manager.lastRecordedPercent(for: .grok) == 60)

                var low = snapshot(short: 5, weekly: nil, now: now)
                let index = try #require(low.meters.firstIndex { $0.meterId == "grok.weekly" })
                switch state {
                case "malformed": low.meters[index].unavailableReason = .malformed
                case "fetchFailed": low.meters[index].unavailableReason = .fetchFailed
                case "rateLimited":
                    low = V1UsageAdapters.grokSnapshot(usage: GrokUsage(sessionRemainingPercent: 5,
                        resetText: "", sessionWindowSeconds: 7200, weeklyRemainingPercent: nil,
                        weeklyResetText: nil, weeklyRelativeResetText: nil, weeklyRateLimited: true),
                        sso: "synthetic", asOf: now)
                case "elapsed":
                    low.meters[index].availability = .available
                    low.meters[index].remainingPercent = 8
                    low.meters[index].usedPercent = 92
                    low.meters[index].resetAt = now.addingTimeInterval(-1)
                case "restoredShortOnly":
                    low.meters.remove(at: index)
                    low.meters[0].isDisplayedPrimary = true // Old schema-compatible record.
                    let record = try #require(LastGoodUsageStore.record(from: low))
                    let decoded = try JSONDecoder().decode(PersistedLastGoodRecord.self,
                        from: JSONEncoder().encode(record))
                    let accountKey = try #require(low.accountKey)
                    low = try #require(LastGoodUsageStore.snapshot(from: decoded,
                        expectedProvider: .grok, expectedAccountKey: accountKey))
                default: break
                }
                let info = try #require(UsageInfoFromSnapshot.make(low, stale: false, now: now))
                #expect(info.sessionPercent == 5) // Internal collection remains intact.
                #expect(info.menuBarRemainingPercent(for: .grok) == nil)
                #expect(info.primaryRemainingPercent == -1)
                let card = GrokCardPresentation.from(info)
                #expect(card.weeklyPercent == nil && card.sessionPercent == nil)
                #expect(card.weeklyUnavailableText != nil)
                #expect(low.displayedPrimaryMeter?.meterId != "grok.short")
                #expect(!low.meters.contains { $0.meterId == "grok.short" && $0.isDisplayedPrimary })
                manager.evaluate(claude: UsageInfo(), chatGPT: UsageInfo(), grok: info,
                    snapshots: withSnapshots ? [.grok: low] : nil)
                #expect(!manager.hasNotified(.grok))
                #expect(manager.lastRecordedPercent(for: .grok) == 60)
                #expect(manager.lastNotifiedMeterID(for: .grok) == nil)
            }
        }
    }

    @Test func weeklyValueDrivesCardMenuAndNotifications() throws {
        for withSnapshots in [false, true] {
            let suite = "Maintain6Available-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: UsageNotificationSettings.isEnabledKey)
            let manager = UsageNotificationManager(defaults: defaults)
            for weekly in [60, 18] {
                let value = snapshot(short: 99, weekly: weekly, now: Date())
                let info = try #require(UsageInfoFromSnapshot.make(value, stale: false))
                #expect(info.menuBarRemainingPercent(for: .grok) == weekly)
                #expect(info.primaryRemainingPercent == weekly)
                #expect(GrokCardPresentation.from(info).weeklyPercent == weekly)
                manager.evaluate(claude: UsageInfo(), chatGPT: UsageInfo(), grok: info,
                    snapshots: withSnapshots ? [.grok: value] : nil)
            }
            #expect(manager.hasNotified(.grok))
            #expect(manager.lastRecordedPercent(for: .grok) == 18)
            #expect(manager.lastNotifiedMeterID(for: .grok) == (withSnapshots ? "grok.weekly" : "grok"))
        }
    }

    @Test func restoredWeeklyOverridesLegacyShortPrimaryFlag() throws {
        let now = Date()
        var record = try #require(LastGoodUsageStore.record(from: snapshot(short: 5, weekly: 65, now: now)))
        for index in record.meters.indices {
            record.meters[index].isDisplayedPrimary = record.meters[index].meterId == "grok.short"
        }
        let restored = try #require(LastGoodUsageStore.snapshot(from: record,
            expectedProvider: .grok, expectedAccountKey: record.accountKey))
        #expect(restored.displayedPrimaryMeter?.meterId == "grok.weekly")
        #expect(restored.meters.first { $0.isDisplayedPrimary }?.meterId == "grok.weekly")
        let info = try #require(UsageInfoFromSnapshot.make(restored, stale: true, now: now))
        #expect(GrokCardPresentation.from(info, now: now).weeklyPercent == 65)
        #expect(info.menuBarRemainingPercent(for: .grok, now: now) == nil)
        #expect(MenuBarStatusView.accessibilityValue(for: .grok, info: info, now: now) == L10n.notLoaded)
    }

    @Test func otherProvidersKeepSessionMenuAndNotificationBehavior() {
        for provider in [UsageProvider.chatGPT, .claude] {
            let suite = "Maintain6Regression-\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: UsageNotificationSettings.isEnabledKey)
            let manager = UsageNotificationManager(defaults: defaults)
            for percent in [60, 18] {
                let info = UsageInfo(sessionPercent: percent, weeklyPercent: 99,
                    weeklyAvailable: true, isLoaded: true)
                #expect(info.menuBarRemainingPercent(for: provider) == percent)
                manager.evaluate(claude: provider == .claude ? info : UsageInfo(),
                    chatGPT: provider == .chatGPT ? info : UsageInfo(), grok: UsageInfo())
            }
            #expect(manager.hasNotified(provider == .claude ? .claude : .chatGPT))
            #expect(UsageInfo().menuBarRemainingPercent(for: provider) == nil)
        }
        #expect(UsageInfo(sessionPercent: 5, weeklyPercent: 60, weeklyAvailable: true,
            weeklyUnavailable: true, isLoaded: true).menuBarRemainingPercent(for: .grok) == nil)
        #expect(UsageInfo(sessionPercent: 5, weeklyPercent: 999, weeklyAvailable: true,
            isLoaded: true).menuBarRemainingPercent(for: .grok) == nil)
    }

    private func snapshot(short: Int, weekly: Int?, now: Date) -> UsageSnapshot {
        V1UsageAdapters.grokSnapshot(usage: GrokUsage(sessionRemainingPercent: short,
            resetText: "synthetic short reset", sessionWindowSeconds: 7200,
            weeklyRemainingPercent: weekly, weeklyResetText: nil, weeklyRelativeResetText: nil,
            sessionResetAt: now.addingTimeInterval(3600), weeklyResetAt: weekly.map { _ in now.addingTimeInterval(86400) }),
            sso: "synthetic", asOf: now)
    }
}
