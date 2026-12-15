import Foundation
import Testing
@testable import AIUsageBar

struct Maintain5ResetTests {
    private let now = Date(timeIntervalSince1970: 1_792_967_880) // 2026-10-25 22:38 UTC
    private var sessionDate: Date { now.addingTimeInterval(7_200) }
    private var weeklyDate: Date { now.addingTimeInterval(5 * 86_400 + 40 * 60) }

    // Frozen Build 5 algorithm, ec4586b (ServiceSupport + reset string catalog).
    private func build5(session: String, weekly: String, relativeTemplate: String = "Resets %@",
                        combinedTemplate: String = "%@ · %@") -> String {
        if !session.isEmpty && !weekly.isEmpty {
            return String(format: combinedTemplate, session, weekly)
        }
        if !session.isEmpty { return session }
        if !weekly.isEmpty { return String(format: relativeTemplate, weekly) }
        return ""
    }

    @Test func combinedResetMatchesBuild5InBothCatalogLanguages() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AIUsageBar/Localizable.xcstrings")
        let json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let strings = try #require(json["strings"] as? [String: Any])
        for language in ["en", "zh-Hant"] {
            func template(_ key: String) throws -> String {
                let entry = try #require(strings[key] as? [String: Any])
                let locales = try #require(entry["localizations"] as? [String: Any])
                let localized = try #require(locales[language] as? [String: Any])
                let unit = try #require(localized["stringUnit"] as? [String: Any])
                return try #require(unit["value"] as? String)
            }
            let relativeTemplate = language == "en" ? "Resets %@" : "重置於 %@"
            let combinedTemplate = language == "en" ? "%@ · %@" : "%@｜%@"
            #expect(try template("reset.relative") == relativeTemplate)
            #expect(try template("reset.absolute") == relativeTemplate)
            #expect(try template("reset.combined") == combinedTemplate)
            let formatter = RelativeDateTimeFormatter()
            formatter.locale = Locale(identifier: language)
            formatter.unitsStyle = .full
            let session = String(format: relativeTemplate,
                formatter.localizedString(for: sessionDate, relativeTo: now))
            let weekly = ServiceSupport.absoluteResetText(NSNumber(value: weeklyDate.timeIntervalSince1970),
                locale: Locale(identifier: language), timeZone: TimeZone(secondsFromGMT: 8 * 3600)!)
            for (s, w) in [(session, weekly), (session, ""), ("", weekly), ("", "")] {
                let expected = build5(session: s, weekly: w, relativeTemplate: relativeTemplate,
                    combinedTemplate: combinedTemplate)
                let actual = !s.isEmpty && !w.isEmpty ? String(format: try template("reset.combined"), s, w)
                    : !s.isEmpty ? s : !w.isEmpty ? String(format: try template("reset.absolute"), w) : ""
                #expect(actual == expected)
            }
            print("HPZ517 \(language) ChatGPT/Claude: \(build5(session: session, weekly: weekly, relativeTemplate: relativeTemplate, combinedTemplate: combinedTemplate))")
            print("HPZ517 \(language) Grok: \(String(format: relativeTemplate, weekly))")
        }
    }

    @Test func cardOmitsMissingHalvesAndUnavailableWeeklyData() {
        let session = ServiceSupport.resetText(NSNumber(value: sessionDate.timeIntervalSince1970), now: now)
        let weekly = ServiceSupport.absoluteResetText(NSNumber(value: weeklyDate.timeIntervalSince1970))
        for (s, w) in [(session, weekly), (session, ""), ("", weekly), ("", "")] {
            let info = UsageInfo(weeklyAvailable: true, resetText: s, weeklyResetText: w, isLoaded: true)
            let expected = !s.isEmpty && !w.isEmpty ? L10n.combinedReset(s, w)
                : !s.isEmpty ? s : !w.isEmpty ? L10n.resetsAbsolute(w) : ""
            #expect(info.cardResetText == expected)
        }
        let unavailable = UsageInfo(weeklyAvailable: false, weeklyUnavailable: true,
            resetText: session, weeklyResetText: weekly, isLoaded: true)
        #expect(unavailable.cardResetText == session)
        #expect(UsageInfo().cardResetText.isEmpty)
    }

    @Test @MainActor func restoredChatGPTAndClaudeUseBothResetDates() throws {
        for provider in [UsageProviderID.chatGPT, .claude] {
            let dates: [(Date?, Date?)] = [(sessionDate, weeklyDate), (sessionDate, nil), (nil, weeklyDate), (nil, nil)]
            for (s, w) in dates {
                let snapshot = provider == .chatGPT
                    ? V1UsageAdapters.chatGPTSnapshot(usage: ChatGPTUsage(
                        sessionRemainingPercent: 65, resetText: "discard relative",
                        weeklyRemainingPercent: 42, weeklyResetText: "discard absolute",
                        sessionResetAt: s, weeklyResetAt: w), token: "synthetic", asOf: now)
                    : V1UsageAdapters.claudeSnapshot(usage: ClaudeUsage(
                        sessionRemainingPercent: 65, weeklyRemainingPercent: 42,
                        resetText: "discard relative", weeklyResetText: "discard absolute",
                        sessionResetAt: s, weeklyResetAt: w), sessionKey: "synthetic", organizationID: nil, asOf: now)
                let record = try #require(LastGoodUsageStore.record(from: snapshot))
                let decoded = try JSONDecoder().decode(PersistedLastGoodRecord.self,
                    from: JSONEncoder().encode(record))
                let accountKey = try #require(snapshot.accountKey)
                let restored = try #require(LastGoodUsageStore.snapshot(from: decoded,
                    expectedProvider: provider, expectedAccountKey: accountKey))
                let menuProvider: UsageProvider = provider == .chatGPT ? .chatGPT : .claude
                let staleInfo = try #require(UsageInfoFromSnapshot.make(restored, stale: true, now: now))
                let freshInfo = try #require(UsageInfoFromSnapshot.make(snapshot, stale: false, now: now))
                #expect(staleInfo.menuBarRemainingPercent(for: menuProvider, now: now) == nil)
                #expect(MenuBarStatusView.accessibilityValue(for: menuProvider, info: staleInfo, now: now) == L10n.notLoaded)
                #expect(freshInfo.menuBarRemainingPercent(for: menuProvider, now: now) == 65)
                #expect(MenuBarStatusView.accessibilityValue(for: menuProvider, info: freshInfo, now: now) == "65%")
                for stale in [false, true] {
                    let info = try #require(UsageInfoFromSnapshot.make(restored, stale: stale, now: now))
                    let session = s.map { ServiceSupport.resetText(NSNumber(value: $0.timeIntervalSince1970), now: now) } ?? ""
                    let weekly = w.map { ServiceSupport.absoluteResetText(NSNumber(value: $0.timeIntervalSince1970)) } ?? ""
                    #expect(info.cardResetText == ServiceSupport.combinedResetText(session: session, weekly: weekly))
                }
            }
        }
    }

    @Test func grokBottomResetIsWeeklyAbsoluteOnly() {
        let weekly = ServiceSupport.absoluteResetText(NSNumber(value: weeklyDate.timeIntervalSince1970))
        for absolute in [weekly, ""] {
            let info = UsageInfo(sessionPercent: 99, weeklyPercent: 37, weeklyAvailable: true,
                resetText: "short-window fallback", weeklyResetText: absolute,
                sessionResetText: "short-window reset", weeklyRelativeResetText: "weekly relative", isLoaded: true)
            let card = GrokCardPresentation.from(info)
            #expect(card.weeklyResetText == (absolute.isEmpty ? nil : L10n.resetsAbsolute(absolute)))
            #expect(card.sessionResetText == nil && !card.showsSessionRow)
            #expect(card.weeklyPercent == 37)
        }
        let unavailable = GrokCardPresentation.from(UsageInfo(sessionPercent: 99, isLoaded: true))
        #expect(unavailable.weeklyResetText == nil)
        #expect(unavailable.weeklyUnavailableText == L10n.windowDataUnavailable + " · " + UsageUnavailableReason.absent.localizedDescription)
    }

    @Test func resetIsRenderedOnceAtCardLevelAndNeverInMeterRows() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("AIUsageBar/Views")
        let card = try String(contentsOf: root.appendingPathComponent("ModernCard.swift"), encoding: .utf8)
        let row = try #require(card.components(separatedBy: "private struct ProgressLine: View {").last)
        #expect(!row.contains("reset"))
        #expect(card.components(separatedBy: "Text(reset)").count == 2)
        let panel = try String(contentsOf: root.appendingPathComponent("UsagePanelView.swift"), encoding: .utf8)
        #expect(panel.contains("reset: info.cardResetText"))
        #expect(panel.contains("reset: presentation.weeklyResetText ?? \"\""))
        #expect(!panel.contains("sessionResetText:"))
        #expect(!panel.contains("weeklyResetText:"))
    }
}
