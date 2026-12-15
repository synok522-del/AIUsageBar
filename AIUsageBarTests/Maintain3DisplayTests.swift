import Foundation
import SwiftUI
import Testing
@testable import AIUsageBar

struct Maintain3DisplayTests {
    @Test func oldSnapshotLabelCasesStillDecodeAndDisplayShortLabels() throws {
        let fixtures: [(String, String, UsageProviderID, String)] = [
            ("chatgpt.primary_window", "primaryWindow", .chatGPT, L10n.fiveHours),
            ("chatgpt.secondary_window", "secondaryWindow", .chatGPT, L10n.weekly),
            ("claude.five_hour", "fiveHourWindow", .claude, L10n.fiveHours),
            ("claude.seven_day", "sevenDayWindow", .claude, L10n.weekly)
        ]
        for (id, rawLabel, provider, expectedLabel) in fixtures {
            let label = try JSONDecoder().decode(UsageWindowLabel.self, from: Data("\"\(rawLabel)\"".utf8))
            #expect(L10n.windowLabel(label) == expectedLabel)
            let snapshot = provider == .chatGPT
                ? V1UsageAdapters.chatGPTSnapshot(usage: ChatGPTUsage(
                    sessionRemainingPercent: 65, resetText: "",
                    weeklyRemainingPercent: 42, weeklyResetText: nil), token: "synthetic")
                : V1UsageAdapters.claudeSnapshot(usage: ClaudeUsage(
                    sessionRemainingPercent: 65, weeklyRemainingPercent: 42,
                    resetText: "", weeklyResetText: ""), sessionKey: "synthetic", organizationID: nil)
            let accountKey = try #require(snapshot.accountKey)
            var record = try #require(LastGoodUsageStore.record(from: snapshot))
            let index = try #require(record.meters.firstIndex(where: { $0.meterId == id }))
            record.meters[index].windowLabel = rawLabel
            let data = try JSONEncoder().encode(record)
            let decoded = try JSONDecoder().decode(PersistedLastGoodRecord.self, from: data)
            let restored = try #require(LastGoodUsageStore.snapshot(from: decoded,
                expectedProvider: provider, expectedAccountKey: accountKey))
            let meter = try #require(restored.meters.first(where: { $0.meterId == id }))
            #expect(meter.meterId == id)
            #expect(meter.windowLabel.rawValue == rawLabel)
            #expect(L10n.windowLabel(meter.windowLabel) == expectedLabel)
            // Legacy records without a label also retain the same display meaning.
            record.meters[index].windowLabel = nil
            let legacy = try #require(LastGoodUsageStore.snapshot(from: record,
                expectedProvider: provider, expectedAccountKey: accountKey))
            #expect(legacy.meters.first(where: { $0.meterId == id }).map { L10n.windowLabel($0.windowLabel) } == expectedLabel)
        }
    }

    @Test func grokWeeklyIsTheOnlyRowEvenWhenShortDataIsPresent() {
        for percent in [0, 37, 100] {
            let info = UsageInfo(sessionPercent: 99, weeklyPercent: percent, weeklyAvailable: true,
                resetText: "weekly fallback", weeklyResetText: "Sep 5 at 3:11 PM", sessionResetText: "short reset",
                weeklyRelativeResetText: "weekly reset", sessionWindowSeconds: 7200, isLoaded: true)
            let card = GrokCardPresentation.from(info)
            #expect(card.displayedRowCount == 1)
            #expect(card.showsWeeklyRow && !card.showsSessionRow)
            #expect(card.weeklyPercent == percent)
            #expect(card.weeklyResetText == L10n.resetsAbsolute(info.weeklyResetText))
            #expect(card.sessionPercent == nil && card.sessionResetText == nil)
            #expect(card.weeklyUnavailableText == nil)
        }
    }

    @Test func grokWeeklyResetMatchesOtherProvidersForBothDateLocales() {
        let resetAt = NSNumber(value: 1_792_890_000)
        for identifier in ["en", "zh-Hant"] {
            let absolute = ServiceSupport.absoluteResetText(resetAt,
                locale: Locale(identifier: identifier), timeZone: TimeZone(secondsFromGMT: 0)!)
            let info = UsageInfo(weeklyPercent: 37, weeklyAvailable: true,
                resetText: "Resets in 5 days", weeklyResetText: absolute,
                weeklyRelativeResetText: "重置於 5 天後", isLoaded: true)
            // ChatGPT and Claude weekly rows use this exact template with their absolute text.
            let grokRow = GrokCardPresentation.from(info).weeklyResetText
            #expect(grokRow == L10n.resetsAbsolute(absolute))
            #expect(grokRow?.contains(absolute) == true)
            #expect(grokRow?.contains("後") == false)
            #expect(grokRow?.contains("in ") == false)
        }
    }

    @Test func grokRestoredWeeklyResetUsesAbsoluteDateAndMissingResetHasNoLine() throws {
        let now = Date(timeIntervalSince1970: 1_792_458_000)
        for resetAt in [now.addingTimeInterval(5 * 86_400), nil] {
            let usage = GrokUsage(sessionRemainingPercent: 99, resetText: "short reset",
                sessionWindowSeconds: 7200, weeklyRemainingPercent: 37,
                weeklyResetText: resetAt.map { ServiceSupport.absoluteResetText(NSNumber(value: $0.timeIntervalSince1970)) },
                weeklyRelativeResetText: "Resets in 5 days", weeklyResetAt: resetAt)
            let snapshot = V1UsageAdapters.grokSnapshot(usage: usage, sso: "synthetic", asOf: now)
            let record = try #require(LastGoodUsageStore.record(from: snapshot))
            let decoded = try JSONDecoder().decode(PersistedLastGoodRecord.self,
                from: JSONEncoder().encode(record))
            let accountKey = try #require(snapshot.accountKey)
            let restored = try #require(LastGoodUsageStore.snapshot(from: decoded,
                expectedProvider: .grok, expectedAccountKey: accountKey))
            for stale in [false, true] {
                let info = try #require(UsageInfoFromSnapshot.make(restored, stale: stale, now: now))
                let card = GrokCardPresentation.from(info, now: now)
                #expect(card.weeklyPercent == 37)
                if let resetAt {
                    let absolute = ServiceSupport.absoluteResetText(NSNumber(value: resetAt.timeIntervalSince1970))
                    #expect(card.weeklyResetText == L10n.resetsAbsolute(absolute))
                    #expect(card.weeklyResetText?.contains("後") == false)
                    #expect(card.weeklyResetText?.contains("in ") == false)
                } else {
                    #expect(card.weeklyResetText == nil)
                }
            }
        }
    }

    @Test func grokMissingAbsoluteResetNeverFallsBackToRelativeOrShortReset() {
        let info = UsageInfo(weeklyPercent: 37, weeklyAvailable: true,
            resetText: "Resets in 5 days", sessionResetText: "short reset",
            weeklyRelativeResetText: "重置於 5 天後", isLoaded: true)
        let card = GrokCardPresentation.from(info)
        #expect(card.weeklyResetText == nil)
        #expect(card.weeklyPercent == 37)
        #expect(card.weeklyUnavailableText == nil)
    }

    @Test func grokAbsentAndMalformedWeeklyNeverFallBackToShortData() throws {
        for reason in [UsageUnavailableReason.absent, .malformed, .fetchFailed] {
            let usage = GrokUsage(sessionRemainingPercent: 99, resetText: "short reset",
                sessionWindowSeconds: 7200, weeklyRemainingPercent: nil,
                weeklyResetText: nil, weeklyRelativeResetText: nil, weeklyUnavailableReason: reason)
            let snapshot = V1UsageAdapters.grokSnapshot(usage: usage, sso: "synthetic")
            let info = try #require(UsageInfoFromSnapshot.make(snapshot, stale: false))
            let card = GrokCardPresentation.from(info)
            #expect(card.displayedRowCount == 1 && card.showsWeeklyRow)
            #expect(!card.showsSessionRow)
            #expect(card.weeklyPercent == nil && card.sessionPercent == nil)
            #expect(card.weeklyResetText == nil && card.sessionResetText == nil)
            #expect(card.weeklyUnavailableText == L10n.windowDataUnavailable + " · " + reason.localizedDescription)
        }
    }

    @Test func grokInitialFailureAndLegacyMissingWeeklyShowUnavailableWeeklyRow() {
        for info in [UsageInfo(), UsageInfo(errorMessage: "synthetic failure", unavailableReason: .fetchFailed),
                     UsageInfo(sessionPercent: 99, isLoaded: true)] {
            let card = GrokCardPresentation.from(info)
            #expect(card.displayedRowCount == 1 && card.showsWeeklyRow)
            #expect(!card.showsSessionRow)
            #expect(card.weeklyPercent == nil && card.sessionPercent == nil)
            let reason = info.unavailableReason ?? .absent
            #expect(card.weeklyUnavailableText == L10n.windowDataUnavailable + " · " + reason.localizedDescription)
        }
    }

    @Test func cardAndSettingsHaveNoOrganizationDisplayAndShareMeterStyle() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AIUsageBar")
        // Source checks cover SwiftUI binding sites that have no public view-tree inspection API.
        for file in ["Views/UsagePanelView.swift", "Views/SettingsView.swift"] {
            let source = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            #expect(!source.contains("organizationDiagnostic"))
            #expect(!source.contains("organizationName"))
            #expect(!source.contains("organizationID"))
        }
        let card = try String(contentsOf: root.appendingPathComponent("Views/ModernCard.swift"), encoding: .utf8)
        #expect(card.contains(".font(ModernCard.meterLabelFont)"))
        #expect(!card.contains("minimumScaleFactor"))
        #expect(ModernCard.meterLabelFont == Font.system(size: 11))
    }
}
