import Darwin
import Foundation
import Testing
@testable import AIUsageBar

private final class MockAntigravityProcessRunner: AntigravityProcessRunning, @unchecked Sendable {
    struct Call: Equatable, Sendable {
        let executablePath: String
        let arguments: [String]
        let timeout: TimeInterval
    }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var handler: @Sendable (Call) async throws -> AntigravityProcessResult

    init(
        result: Result<AntigravityProcessResult, Error>
    ) {
        self.handler = { _ in try result.get() }
    }

    init(
        handler: @escaping @Sendable (Call) async throws -> AntigravityProcessResult
    ) {
        self.handler = handler
    }

    var calls: [Call] {
        lock.lock()
        defer { lock.unlock() }
        return _calls
    }

    var callCount: Int {
        calls.count
    }

    func setResult(_ result: Result<AntigravityProcessResult, Error>) {
        lock.lock()
        handler = { _ in try result.get() }
        lock.unlock()
    }

    func run(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> AntigravityProcessResult {
        let call = Call(executablePath: executablePath, arguments: arguments, timeout: timeout)
        lock.lock()
        _calls.append(call)
        let currentHandler = handler
        lock.unlock()
        return try await currentHandler(call)
    }
}

@MainActor
struct Maintain7AntigravityTests {
    private static let fixedNow = ISO8601DateFormatter().date(from: "2026-12-14T02:00:00Z")!

    private static let verifiedFixtureJSON = """
    {
      "conversation_id": "synthetic-conv-id",
      "status": "SUCCESS",
      "response": "",
      "duration_seconds": 2.59,
      "num_turns": 0,
      "usage": {
        "input_tokens": 0,
        "output_tokens": 0,
        "thinking_tokens": 0,
        "cache_read_tokens": 0,
        "total_tokens": 0
      },
      "command": {
        "data": {
          "groups": [
            {
              "name": "Gemini Models",
              "description": "Gemini quota pool",
              "buckets": [
                {
                  "id": "gemini-weekly",
                  "name": "Weekly Limit Remaining",
                  "window": "weekly",
                  "remaining_fraction": 0.980177640914917,
                  "reset_time": "2026-12-21T00:50:23Z"
                },
                {
                  "id": "gemini-5h",
                  "name": "Five Hour Limit Remaining",
                  "window": "5h",
                  "remaining_fraction": 0.9207107424736023,
                  "reset_time": "2026-12-14T05:50:23Z"
                }
              ]
            },
            {
              "name": "Claude and GPT models",
              "description": "Ignored group",
              "buckets": [
                {
                  "id": "cg-weekly",
                  "name": "Weekly Limit Remaining",
                  "window": "weekly",
                  "remaining_fraction": 0.12
                },
                {
                  "id": "cg-5h",
                  "name": "Five Hour Limit Remaining",
                  "window": "5h",
                  "remaining_fraction": 0.05
                }
              ]
            }
          ]
        }
      }
    }
    """

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "Maintain7AntigravityTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    private func restore(_ snapshot: UsageSnapshot) throws -> UsageSnapshot {
        let record = try #require(LastGoodUsageStore.record(from: snapshot))
        let encoded = try JSONEncoder().encode(record)
        let decoded = try JSONDecoder().decode(PersistedLastGoodRecord.self, from: encoded)
        let key = try #require(snapshot.accountKey)
        return try #require(
            LastGoodUsageStore.snapshot(
                from: decoded,
                expectedProvider: snapshot.provider,
                expectedAccountKey: key
            )
        )
    }

    // MARK: - Locator

    @Test("CLI locator checks fixed paths in priority order without PATH")
    func cliLocatorUsesPriorityOrder() {
        let home = "/Users/synthetic"
        let candidates = AntigravityCLILocator.candidatePaths(homeDirectory: home)
        #expect(candidates == [
            "/Users/synthetic/.local/bin/agy",
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ])

        let allPresent = AntigravityCLILocator.findExecutable(
            homeDirectory: home,
            isExecutableFile: { _ in true }
        )
        #expect(allPresent == "/Users/synthetic/.local/bin/agy")

        let homebrewAndUsrLocal = AntigravityCLILocator.findExecutable(
            homeDirectory: home,
            isExecutableFile: { $0 != "/Users/synthetic/.local/bin/agy" }
        )
        #expect(homebrewAndUsrLocal == "/opt/homebrew/bin/agy")

        let usrLocalOnly = AntigravityCLILocator.findExecutable(
            homeDirectory: home,
            isExecutableFile: { $0 == "/usr/local/bin/agy" }
        )
        #expect(usrLocalOnly == "/usr/local/bin/agy")

        let noneFound = AntigravityCLILocator.findExecutable(
            homeDirectory: home,
            isExecutableFile: { _ in false }
        )
        #expect(noneFound == nil)
    }

    // MARK: - Parsing

    @Test("Parses verified CLI fixture shape for Gemini group only and ignores Claude/GPT group")
    func parsesVerifiedFixtureShape() throws {
        let data = Data(Self.verifiedFixtureJSON.utf8)
        let usage = try AntigravityService.parseUsage(data: data, now: Self.fixedNow)

        #expect(usage.sessionRemainingPercent == 92)
        #expect(usage.weeklyRemainingPercent == 98)
        #expect(usage.sessionResetAt == ISO8601DateFormatter().date(from: "2026-12-14T05:50:23Z"))
        #expect(usage.weeklyResetAt == ISO8601DateFormatter().date(from: "2026-12-21T00:50:23Z"))
        #expect(!usage.resetText.isEmpty)
        #expect(!usage.weeklyResetText.isEmpty)
        #expect(usage.weeklyUnavailableReason == nil)
    }

    @Test("Matches Gemini group name case-insensitively on prefix")
    func matchesGeminiGroupPrefixCaseInsensitively() throws {
        let json = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "gemini quota",
                  "buckets": [
                    { "window": "5h", "remaining_fraction": 0.456 },
                    { "window": "weekly", "remaining_fraction": 0.784 }
                  ]
                }
              ]
            }
          }
        }
        """
        let usage = try AntigravityService.parseUsage(data: Data(json.utf8), now: Self.fixedNow)
        #expect(usage.sessionRemainingPercent == 46)
        #expect(usage.weeklyRemainingPercent == 78)
    }

    @Test("Ignores unknown window values without inventing a meter")
    func ignoresUnknownWindows() throws {
        let json = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "window": "daily", "remaining_fraction": 0.5 },
                    { "window": "monthly", "remaining_fraction": 0.8 },
                    { "window": "weekly", "remaining_fraction": 0.75, "reset_time": "2026-12-21T00:50:23Z" }
                  ]
                }
              ]
            }
          }
        }
        """
        let usage = try AntigravityService.parseUsage(data: Data(json.utf8), now: Self.fixedNow)
        #expect(usage.sessionRemainingPercent == nil)
        #expect(usage.sessionResetAt == nil)
        #expect(usage.resetText.isEmpty)
        #expect(usage.weeklyRemainingPercent == 75)
        #expect(usage.weeklyResetAt == ISO8601DateFormatter().date(from: "2026-12-21T00:50:23Z"))
    }

    @Test("Marks duplicate window buckets as unavailable for that meter only")
    func duplicateWindowMakesMeterUnavailable() throws {
        let duplicate5hJSON = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "window": "5h", "remaining_fraction": 0.9, "reset_time": "2026-12-14T05:50:23Z" },
                    { "window": "5h", "remaining_fraction": 0.4, "reset_time": "2026-12-14T06:50:23Z" },
                    { "window": "weekly", "remaining_fraction": 0.88, "reset_time": "2026-12-21T00:50:23Z" }
                  ]
                }
              ]
            }
          }
        }
        """
        let duplicate5h = try AntigravityService.parseUsage(data: Data(duplicate5hJSON.utf8), now: Self.fixedNow)
        #expect(duplicate5h.sessionRemainingPercent == nil)
        #expect(duplicate5h.sessionResetAt == nil)
        #expect(duplicate5h.weeklyRemainingPercent == 88)

        let duplicateWeeklyJSON = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "window": "5h", "remaining_fraction": 0.65 },
                    { "window": "weekly", "remaining_fraction": 0.9 },
                    { "window": "weekly", "remaining_fraction": 0.5 }
                  ]
                }
              ]
            }
          }
        }
        """
        let duplicateWeekly = try AntigravityService.parseUsage(data: Data(duplicateWeeklyJSON.utf8), now: Self.fixedNow)
        #expect(duplicateWeekly.sessionRemainingPercent == 65)
        #expect(duplicateWeekly.weeklyRemainingPercent == nil)
        #expect(duplicateWeekly.weeklyUnavailableReason == .malformed)
    }

    @Test("Rejects out-of-range, missing, boolean, null, and non-numeric remaining_fraction")
    func invalidFractionsMakeMeterUnavailable() throws {
        let invalidValues: [String] = [
            "-0.01",
            "1.01",
            "null",
            "true",
            "false",
            "\"0.5\"",
            "[]"
        ]

        for rawValue in invalidValues {
            let json = """
            {
              "command": {
                "data": {
                  "groups": [
                    {
                      "name": "Gemini Models",
                      "buckets": [
                        { "window": "5h", "remaining_fraction": \(rawValue), "reset_time": "2026-12-14T05:50:23Z" },
                        { "window": "weekly", "remaining_fraction": 0.8 }
                      ]
                    }
                  ]
                }
              }
            }
            """
            let usage = try AntigravityService.parseUsage(data: Data(json.utf8), now: Self.fixedNow)
            #expect(usage.sessionRemainingPercent == nil, Comment(rawValue: "5h should be nil for \(rawValue)"))
            #expect(usage.sessionResetAt == nil)
            #expect(usage.weeklyRemainingPercent == 80)
        }

        let missingFractionJSON = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "window": "5h", "reset_time": "2026-12-14T05:50:23Z" },
                    { "window": "weekly", "remaining_fraction": 0.0 }
                  ]
                }
              ]
            }
          }
        }
        """
        let missingUsage = try AntigravityService.parseUsage(data: Data(missingFractionJSON.utf8), now: Self.fixedNow)
        #expect(missingUsage.sessionRemainingPercent == nil)
        #expect(missingUsage.weeklyRemainingPercent == 0)

        let boundaryJSON = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "window": "5h", "remaining_fraction": 0 },
                    { "window": "weekly", "remaining_fraction": 1 }
                  ]
                }
              ]
            }
          }
        }
        """
        let boundaryUsage = try AntigravityService.parseUsage(data: Data(boundaryJSON.utf8), now: Self.fixedNow)
        #expect(boundaryUsage.sessionRemainingPercent == 0)
        #expect(boundaryUsage.weeklyRemainingPercent == 100)
    }

    @Test("Missing reset_time keeps percentage valid and clears reset text for that meter")
    func missingResetTimeKeepsPercentageValid() throws {
        let json = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "window": "5h", "remaining_fraction": 1.0 },
                    { "window": "weekly", "remaining_fraction": 0.98, "reset_time": "2026-12-21T00:50:23Z" }
                  ]
                }
              ]
            }
          }
        }
        """
        let usage = try AntigravityService.parseUsage(data: Data(json.utf8), now: Self.fixedNow)
        #expect(usage.sessionRemainingPercent == 100)
        #expect(usage.sessionResetAt == nil)
        #expect(usage.resetText.isEmpty)
        #expect(usage.weeklyRemainingPercent == 98)
        #expect(usage.weeklyResetAt == ISO8601DateFormatter().date(from: "2026-12-21T00:50:23Z"))
        #expect(!usage.weeklyResetText.isEmpty)

        let snapshot = V1UsageAdapters.antigravitySnapshot(usage: usage, asOf: Self.fixedNow)
        let info = try #require(UsageInfoFromSnapshot.make(snapshot, stale: false, now: Self.fixedNow))
        #expect(info.sessionPercent == 100)
        #expect(info.resetText.isEmpty)
        #expect(info.cardResetText == L10n.resetsAbsolute(info.weeklyResetText))
    }

    @Test("Invalid reset_time makes only that meter unavailable while missing reset_time stays valid")
    func invalidResetTimeMakesOnlyThatMeterUnavailable() throws {
        let invalidResetValues: [String] = [
            "\"not-a-date\"",
            "\"\"",
            "\"2026-13-40T99:99:99Z\"",
            "1700000000",
            "true",
            "[]",
            "{}"
        ]

        for rawValue in invalidResetValues {
            let invalid5hJSON = """
            {
              "command": {
                "data": {
                  "groups": [
                    {
                      "name": "Gemini Models",
                      "buckets": [
                        { "window": "5h", "remaining_fraction": 0.42, "reset_time": \(rawValue) },
                        { "window": "weekly", "remaining_fraction": 0.80, "reset_time": "2026-12-21T00:50:23Z" }
                      ]
                    }
                  ]
                }
              }
            }
            """
            let usage5h = try AntigravityService.parseUsage(data: Data(invalid5hJSON.utf8), now: Self.fixedNow)
            #expect(usage5h.sessionRemainingPercent == nil, Comment(rawValue: "5h should be unavailable for \(rawValue)"))
            #expect(usage5h.sessionResetAt == nil)
            #expect(usage5h.resetText.isEmpty)
            #expect(usage5h.weeklyRemainingPercent == 80)
            #expect(usage5h.weeklyResetAt == ISO8601DateFormatter().date(from: "2026-12-21T00:50:23Z"))

            let invalidWeeklyJSON = """
            {
              "command": {
                "data": {
                  "groups": [
                    {
                      "name": "Gemini Models",
                      "buckets": [
                        { "window": "5h", "remaining_fraction": 0.65, "reset_time": "2026-12-14T05:50:23Z" },
                        { "window": "weekly", "remaining_fraction": 0.80, "reset_time": \(rawValue) }
                      ]
                    }
                  ]
                }
              }
            }
            """
            let usageWeekly = try AntigravityService.parseUsage(data: Data(invalidWeeklyJSON.utf8), now: Self.fixedNow)
            #expect(usageWeekly.sessionRemainingPercent == 65)
            #expect(usageWeekly.sessionResetAt == ISO8601DateFormatter().date(from: "2026-12-14T05:50:23Z"))
            #expect(usageWeekly.weeklyRemainingPercent == nil, Comment(rawValue: "weekly should be unavailable for \(rawValue)"))
            #expect(usageWeekly.weeklyResetAt == nil)
            #expect(usageWeekly.weeklyResetText.isEmpty)
            #expect(usageWeekly.weeklyUnavailableReason == .malformed)
        }
    }

    // MARK: - Service error states

    @Test("Reports CLI not found, sign-in stderr, non-zero exit, timeout, and malformed JSON")
    func serviceErrorStatesAndFixedArguments() async throws {
        // 1. CLI not found
        let unusedRunner = MockAntigravityProcessRunner(
            result: .success(AntigravityProcessResult(exitCode: 0, stdout: Data(), stderr: Data()))
        )
        let missingService = AntigravityService(
            processRunner: unusedRunner,
            findExecutable: { nil }
        )
        await #expect(throws: AntigravityServiceError.cliNotFound) {
            try await missingService.fetchUsage(now: Self.fixedNow)
        }
        #expect(unusedRunner.callCount == 0)
        #expect(AntigravityServiceError.cliNotFound.localizedDescription == L10n.antigravityCLINotFound)

        // 2. Sign-in stderr (both "sign in" and "login", case-insensitive)
        for stderrText in [
            "Error: Please sign in before running agy usage.",
            "Authentication required: LOGIN to Antigravity CLI first.",
            "Sign-in required"
        ] {
            let runner = MockAntigravityProcessRunner(
                result: .success(
                    AntigravityProcessResult(
                        exitCode: 1,
                        stdout: Data(),
                        stderr: Data(stderrText.utf8)
                    )
                )
            )
            let service = AntigravityService(
                processRunner: runner,
                findExecutable: { "/opt/homebrew/bin/agy" }
            )
            await #expect(throws: AntigravityServiceError.signInRequired) {
                try await service.fetchUsage(now: Self.fixedNow)
            }
            #expect(runner.calls.first?.arguments == ["usage", "--json"])
            #expect(runner.calls.first?.timeout == 15)
        }
        #expect(AntigravityServiceError.signInRequired.localizedDescription == L10n.antigravitySignInRequired)

        // 3. Other non-zero exit
        let nonZeroRunner = MockAntigravityProcessRunner(
            result: .success(
                AntigravityProcessResult(
                    exitCode: 2,
                    stdout: Data(),
                    stderr: Data("network unreachable".utf8)
                )
            )
        )
        let nonZeroService = AntigravityService(
            processRunner: nonZeroRunner,
            findExecutable: { "/usr/local/bin/agy" }
        )
        await #expect(throws: AntigravityServiceError.nonZeroExit(2)) {
            try await nonZeroService.fetchUsage(now: Self.fixedNow)
        }
        #expect(AntigravityServiceError.nonZeroExit(2).localizedDescription == L10n.windowDataUnavailable)

        // 4. Timeout
        let timeoutRunner = MockAntigravityProcessRunner(
            result: .failure(AntigravityServiceError.timedOut)
        )
        let timeoutService = AntigravityService(
            processRunner: timeoutRunner,
            findExecutable: { "/usr/local/bin/agy" }
        )
        await #expect(throws: AntigravityServiceError.timedOut) {
            try await timeoutService.fetchUsage(now: Self.fixedNow)
        }
        #expect(AntigravityServiceError.timedOut.localizedDescription == L10n.windowDataUnavailable)

        // 5. Malformed JSON (broken syntax, missing groups, missing Gemini group)
        for badPayload in [
            "not json",
            "{}",
            "{\"command\":{\"data\":{\"groups\":[{\"name\":\"Claude and GPT models\",\"buckets\":[]}]}}}"
        ] {
            let malformedRunner = MockAntigravityProcessRunner(
                result: .success(
                    AntigravityProcessResult(
                        exitCode: 0,
                        stdout: Data(badPayload.utf8),
                        stderr: Data()
                    )
                )
            )
            let malformedService = AntigravityService(
                processRunner: malformedRunner,
                findExecutable: { "/usr/local/bin/agy" }
            )
            await #expect(throws: AntigravityServiceError.malformedOutput) {
                try await malformedService.fetchUsage(now: Self.fixedNow)
            }
        }
        #expect(AntigravityServiceError.malformedOutput.localizedDescription == L10n.windowDataUnavailable)
    }

    // MARK: - Toggle off starts no process & ViewModel integration

    @Test("Default off toggle starts no CLI process and hides card, menu bar, and notifications")
    func toggleOffStartsNoProcess() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let runner = MockAntigravityProcessRunner(
            result: .success(
                AntigravityProcessResult(
                    exitCode: 0,
                    stdout: Data(Self.verifiedFixtureJSON.utf8),
                    stderr: Data()
                )
            )
        )
        let service = AntigravityService(
            processRunner: runner,
            findExecutable: { "/opt/homebrew/bin/agy" }
        )
        let viewModel = UsageViewModel(
            antigravityService: service,
            persistenceDefaults: defaults,
            observesWorkspaceWake: false,
            now: { Self.fixedNow }
        )

        #expect(viewModel.antigravityEnabled == false)
        await viewModel.refreshAll(trigger: .automatic)
        await viewModel.refreshAll(trigger: .userInitiated)
        #expect(runner.callCount == 0)

        let visibility = ProviderVisibilityPolicy(
            chatGPTSessionToken: "gpt",
            claudeSessionKey: "claude",
            grokSessionToken: "grok",
            isAntigravityEnabled: viewModel.antigravityEnabled
        )
        #expect(visibility.visibleProviders == [.chatGPT, .claude, .grok])
        #expect(!visibility.isVisible(.antigravity))
    }

    @Test("Enabling toggle runs CLI with fixed arguments, populates card below Grok, and disabling clears state")
    func toggleOnRefreshesAndToggleOffClears() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let runner = MockAntigravityProcessRunner(
            result: .success(
                AntigravityProcessResult(
                    exitCode: 0,
                    stdout: Data(Self.verifiedFixtureJSON.utf8),
                    stderr: Data()
                )
            )
        )
        let service = AntigravityService(
            processRunner: runner,
            findExecutable: { "/Users/synthetic/.local/bin/agy" }
        )
        let viewModel = UsageViewModel(
            antigravityService: service,
            persistenceDefaults: defaults,
            observesWorkspaceWake: false,
            now: { Self.fixedNow }
        )

        viewModel.setAntigravityEnabled(true)
        await viewModel.refreshAll(trigger: .userInitiated)

        #expect(viewModel.antigravityEnabled == true)
        #expect(runner.callCount >= 1)
        #expect(runner.calls.allSatisfy { $0.arguments == ["usage", "--json"] })
        #expect(viewModel.antigravity.isLoaded == true)
        #expect(viewModel.antigravity.sessionPercent == 92)
        #expect(viewModel.antigravity.weeklyPercent == 98)
        #expect(viewModel.antigravity.menuBarRemainingPercent(for: .antigravity, now: Self.fixedNow) == 92)

        let visibility = ProviderVisibilityPolicy(
            chatGPTSessionToken: "gpt",
            claudeSessionKey: "claude",
            grokSessionToken: "grok",
            isAntigravityEnabled: viewModel.antigravityEnabled
        )
        #expect(visibility.visibleProviders == [.chatGPT, .claude, .grok, .antigravity])
        #expect(visibility.menuBarHelpText == L10n.remainingUsageFour("ChatGPT", "Claude", "Grok", "Antigravity"))

        let callsBeforeDisable = runner.callCount
        viewModel.setAntigravityEnabled(false)
        await viewModel.refreshAll(trigger: .automatic)
        #expect(runner.callCount == callsBeforeDisable)
        #expect(viewModel.antigravity.isLoaded == false)
        #expect(viewModel.v2Snapshot(for: .antigravity) == nil)
    }

    @Test("Error states show required state text and no numbers even after a prior valid load")
    func errorStatesShowNoNumbers() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AntigravitySettings.isEnabledKey)

        let runner = MockAntigravityProcessRunner(
            result: .success(
                AntigravityProcessResult(
                    exitCode: 0,
                    stdout: Data(Self.verifiedFixtureJSON.utf8),
                    stderr: Data()
                )
            )
        )
        let service = AntigravityService(
            processRunner: runner,
            findExecutable: { "/opt/homebrew/bin/agy" }
        )
        let viewModel = UsageViewModel(
            antigravityService: service,
            persistenceDefaults: defaults,
            observesWorkspaceWake: false,
            now: { Self.fixedNow }
        )

        // First load succeeds
        await viewModel.refreshAll()
        #expect(viewModel.antigravity.sessionPercent == 92)

        // Timeout after prior load -> card shows Data unavailable, no meters/numbers, menu bar nil
        runner.setResult(.failure(AntigravityServiceError.timedOut))
        await viewModel.refreshAll()
        let timeoutPresentation = AntigravityCardPresentation.from(viewModel.antigravity, now: Self.fixedNow)
        #expect(timeoutPresentation.showsMeters == false)
        #expect(timeoutPresentation.stateText == L10n.windowDataUnavailable)
        #expect(timeoutPresentation.sessionPercent == nil)
        #expect(timeoutPresentation.weeklyPercent == nil)
        #expect(viewModel.antigravity.menuBarRemainingPercent(for: .antigravity, now: Self.fixedNow) == nil)

        // Sign-in stderr -> card shows Sign in to the Antigravity CLI, no numbers, menu bar nil
        runner.setResult(
            .success(
                AntigravityProcessResult(
                    exitCode: 1,
                    stdout: Data(),
                    stderr: Data("Please sign in to continue".utf8)
                )
            )
        )
        await viewModel.refreshAll()
        let signInPresentation = AntigravityCardPresentation.from(viewModel.antigravity, now: Self.fixedNow)
        #expect(signInPresentation.showsMeters == false)
        #expect(signInPresentation.stateText == L10n.antigravitySignInRequired)
        #expect(signInPresentation.sessionPercent == nil)
        #expect(signInPresentation.weeklyPercent == nil)
        #expect(viewModel.antigravity.menuBarRemainingPercent(for: .antigravity, now: Self.fixedNow) == nil)
    }

    // MARK: - Notifications & Menu Bar (MAINTAIN-6 rules)

    @Test("Low-usage notifications name the Antigravity window and suppress failed or elapsed readings")
    func notificationsFollowMaintain6Rules() throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: UsageNotificationSettings.isEnabledKey)

        // 5h window crossing
        let manager5h = UsageNotificationManager(defaults: defaults)
        for fraction in [0.50, 0.15] {
            let json = """
            {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
              {"window":"5h","remaining_fraction":\(fraction),"reset_time":"2099-12-14T05:50:23Z"},
              {"window":"weekly","remaining_fraction":0.80,"reset_time":"2099-12-21T00:50:23Z"}
            ]}]}}}
            """
            let now = Date()
            let usage = try AntigravityService.parseUsage(data: Data(json.utf8), now: now)
            let snapshot = V1UsageAdapters.antigravitySnapshot(usage: usage, asOf: now)
            let info = try #require(UsageInfoFromSnapshot.make(snapshot, stale: false, now: now))
            manager5h.evaluate(
                claude: UsageInfo(),
                chatGPT: UsageInfo(),
                grok: UsageInfo(),
                antigravity: info,
                snapshots: [.antigravity: snapshot]
            )
        }
        #expect(manager5h.hasNotified(.antigravity) == true)
        #expect(manager5h.lastNotifiedMeterID(for: .antigravity) == "antigravity.five_hour")
        #expect(UsageNotificationProvider.antigravity.title(weekly: false).contains(L10n.fiveHours))

        // Weekly-only fallback crossing
        let managerWeekly = UsageNotificationManager(defaults: defaults)
        for fraction in [0.50, 0.10] {
            let json = """
            {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
              {"window":"weekly","remaining_fraction":\(fraction),"reset_time":"2099-12-21T00:50:23Z"}
            ]}]}}}
            """
            let now = Date()
            let usage = try AntigravityService.parseUsage(data: Data(json.utf8), now: now)
            let snapshot = V1UsageAdapters.antigravitySnapshot(usage: usage, asOf: now)
            let info = try #require(UsageInfoFromSnapshot.make(snapshot, stale: false, now: now))
            #expect(info.menuBarRemainingPercent(for: .antigravity, now: now) == Int((fraction * 100).rounded()))
            managerWeekly.evaluate(
                claude: UsageInfo(),
                chatGPT: UsageInfo(),
                grok: UsageInfo(),
                antigravity: info,
                snapshots: [.antigravity: snapshot]
            )
        }
        #expect(managerWeekly.hasNotified(.antigravity) == true)
        #expect(managerWeekly.lastNotifiedMeterID(for: .antigravity) == "antigravity.weekly")
        #expect(UsageNotificationProvider.antigravity.title(weekly: true).contains(L10n.weekly))

        // Failed or elapsed values never notify and never fill menu bar
        for failed in [true, false] {
            let manager = UsageNotificationManager(defaults: defaults)
            let high = UsageInfo(sessionPercent: 80, weeklyPercent: 80, weeklyAvailable: true, isLoaded: true)
            manager.evaluate(claude: UsageInfo(), chatGPT: UsageInfo(), grok: UsageInfo(), antigravity: high)
            let now = Date()
            let low = UsageInfo(
                sessionPercent: 5,
                weeklyPercent: 10,
                weeklyAvailable: true,
                isLoaded: true,
                errorMessage: failed ? L10n.windowDataUnavailable : nil,
                observedAt: now,
                sessionResetAt: failed ? nil : now,
                weeklyResetAt: failed ? nil : now
            )
            manager.evaluate(claude: UsageInfo(), chatGPT: UsageInfo(), grok: UsageInfo(), antigravity: low)
            #expect(low.menuBarRemainingPercent(for: .antigravity, now: now) == nil)
            #expect(manager.hasNotified(.antigravity) == false)
            #expect(manager.lastRecordedPercent(for: .antigravity) == 80)
        }
    }

    // MARK: - Snapshot Restore (MAINTAIN-6 rules)

    @Test("Restored snapshots expire meters independently and preserve current weekly on elapsed 5h")
    func snapshotRestoreFollowsMaintain6Rules() throws {
        let now = Self.fixedNow
        let usage = try AntigravityService.parseUsage(
            data: Data(Self.verifiedFixtureJSON.utf8),
            now: now
        )
        let snapshot = V1UsageAdapters.antigravitySnapshot(usage: usage, asOf: now)

        // Both current, restored (stale) -> card retains values + stale caption, menu bar & VoiceOver withhold value
        let restoredBoth = try restore(snapshot)
        var runtimeBoth = V2RuntimeState()
        let acceptedBoth = runtimeBoth.restoreLastGood(restoredBoth, expectedAccountKey: restoredBoth.accountKey, now: now)
        #expect(acceptedBoth)
        let infoBoth = try #require(UsageInfoFromSnapshot.make(restoredBoth, stale: true, now: now))
        #expect(infoBoth.sessionPercent == 92)
        #expect(infoBoth.weeklyPercent == 98)
        #expect(infoBoth.isStale == true)
        #expect(infoBoth.menuBarRemainingPercent(for: .antigravity, now: now) == nil)
        #expect(MenuBarStatusView.accessibilityValue(for: .antigravity, info: infoBoth, now: now) == L10n.notLoaded)
        let restoredCard = AntigravityCardPresentation.from(infoBoth, now: now)
        #expect(restoredCard.sessionPercent == 92)
        #expect(restoredCard.weeklyPercent == 98)
        let expectedStaleCaption = try #require(infoBoth.providerFreshnessCaption(now: now))
        #expect(restoredCard.footnotes == [expectedStaleCaption])

        // Fresh (non-stale) reading appears in menu bar and VoiceOver
        let freshBoth = try #require(UsageInfoFromSnapshot.make(snapshot, stale: false, now: now))
        #expect(freshBoth.menuBarRemainingPercent(for: .antigravity, now: now) == 92)
        #expect(MenuBarStatusView.accessibilityValue(for: .antigravity, info: freshBoth, now: now) == "92%")

        // 5h elapsed, weekly still current -> 5h masked, weekly survives, menu bar nil (no silent switch)
        let afterFiveHourReset = ISO8601DateFormatter().date(from: "2026-12-14T06:00:00Z")!
        var runtimeElapsed5h = V2RuntimeState()
        let acceptedElapsed5h = runtimeElapsed5h.restoreLastGood(restoredBoth, expectedAccountKey: restoredBoth.accountKey, now: afterFiveHourReset)
        #expect(acceptedElapsed5h)
        let infoElapsed5h = try #require(UsageInfoFromSnapshot.make(restoredBoth, stale: true, now: afterFiveHourReset))
        #expect(infoElapsed5h.sessionPercent == nil)
        #expect(infoElapsed5h.weeklyAvailable == true)
        #expect(infoElapsed5h.weeklyPercent == 98)
        #expect(infoElapsed5h.menuBarRemainingPercent(for: .antigravity, now: afterFiveHourReset) == nil)

        // Both elapsed -> restore rejected
        let afterBothResets = ISO8601DateFormatter().date(from: "2026-12-22T00:00:00Z")!
        var runtimeElapsedAll = V2RuntimeState()
        let acceptedElapsedAll = runtimeElapsedAll.restoreLastGood(restoredBoth, expectedAccountKey: restoredBoth.accountKey, now: afterBothResets)
        #expect(!acceptedElapsedAll)

        // Weekly-only snapshot (5h absent) -> restored (stale) withheld from menu bar; fresh shows weekly
        let weeklyOnlyJSON = """
        {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
          {"window":"weekly","remaining_fraction":0.77,"reset_time":"2026-12-21T00:50:23Z"}
        ]}]}}}
        """
        let weeklyOnlyUsage = try AntigravityService.parseUsage(data: Data(weeklyOnlyJSON.utf8), now: now)
        let weeklyOnlySnapshot = try restore(V1UsageAdapters.antigravitySnapshot(usage: weeklyOnlyUsage, asOf: now))
        let weeklyOnlyInfo = try #require(UsageInfoFromSnapshot.make(weeklyOnlySnapshot, stale: true, now: now))
        #expect(weeklyOnlyInfo.sessionPercent == nil)
        #expect(weeklyOnlyInfo.weeklyPercent == 77)
        #expect(weeklyOnlyInfo.menuBarRemainingPercent(for: .antigravity, now: now) == nil)
        #expect(MenuBarStatusView.accessibilityValue(for: .antigravity, info: weeklyOnlyInfo, now: now) == L10n.notLoaded)

        let freshWeeklyOnlyInfo = try #require(UsageInfoFromSnapshot.make(weeklyOnlySnapshot, stale: false, now: now))
        #expect(freshWeeklyOnlyInfo.menuBarRemainingPercent(for: .antigravity, now: now) == 77)
        #expect(MenuBarStatusView.accessibilityValue(for: .antigravity, info: freshWeeklyOnlyInfo, now: now) == "77%")
    }

    @Test("Cold-launch restores persisted Antigravity snapshot only when toggle is enabled and withholds menu bar until first CLI fetch")
    func coldLaunchRestoresOnlyWhenEnabled() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Self.fixedNow
        let usage = try AntigravityService.parseUsage(data: Data(Self.verifiedFixtureJSON.utf8), now: now)
        let snapshot = V1UsageAdapters.antigravitySnapshot(usage: usage, asOf: now)
        let store = LastGoodUsageStore(defaults: defaults)
        store.save(snapshot)

        let runner = MockAntigravityProcessRunner(
            result: .success(
                AntigravityProcessResult(
                    exitCode: 0,
                    stdout: Data(Self.verifiedFixtureJSON.utf8),
                    stderr: Data()
                )
            )
        )
        let service = AntigravityService(
            processRunner: runner,
            findExecutable: { "/opt/homebrew/bin/agy" }
        )

        // Toggle off -> does not restore, does not invoke runner
        defaults.set(false, forKey: AntigravitySettings.isEnabledKey)
        let disabledVM = UsageViewModel(
            antigravityService: service,
            persistenceDefaults: defaults,
            lastGoodStore: store,
            observesWorkspaceWake: false,
            now: { now }
        )
        #expect(disabledVM.antigravity.isLoaded == false)
        #expect(runner.callCount == 0)

        // Toggle on -> restores persisted snapshot as stale; menu bar & VoiceOver stay withheld until first CLI fetch
        defaults.set(true, forKey: AntigravitySettings.isEnabledKey)
        let enabledVM = UsageViewModel(
            antigravityService: service,
            persistenceDefaults: defaults,
            lastGoodStore: store,
            observesWorkspaceWake: false,
            now: { now }
        )
        #expect(enabledVM.antigravity.isLoaded == true)
        #expect(enabledVM.antigravity.isStale == true)
        #expect(enabledVM.antigravity.sessionPercent == 92)
        #expect(enabledVM.antigravity.weeklyPercent == 98)
        #expect(enabledVM.v2RestoredFromPersistence(.antigravity) == true)
        #expect(enabledVM.antigravity.menuBarRemainingPercent(for: .antigravity, now: now) == nil)
        #expect(MenuBarStatusView.accessibilityValue(for: .antigravity, info: enabledVM.antigravity, now: now) == L10n.notLoaded)
        let staleCard = AntigravityCardPresentation.from(enabledVM.antigravity, now: now)
        #expect(staleCard.footnotes == [try #require(enabledVM.antigravity.providerFreshnessCaption(now: now))])
        #expect(runner.callCount == 0)

        // First successful CLI fetch clears stale and populates menu bar & VoiceOver
        await enabledVM.refreshAll()
        #expect(runner.callCount == 1)
        #expect(enabledVM.antigravity.isStale == false)
        #expect(enabledVM.antigravity.menuBarRemainingPercent(for: .antigravity, now: now) == 92)
        #expect(MenuBarStatusView.accessibilityValue(for: .antigravity, info: enabledVM.antigravity, now: now) == "92%")
    }

    // MARK: - Disable/launch race, expiry refresh scope & toggle-off coverage (BYZ812)

    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = false

        var value: Bool {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }

        func set(_ newValue: Bool) {
            lock.lock()
            _value = newValue
            lock.unlock()
        }
    }

    private final class AtomicPID: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: Int32?

        var value: Int32? {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }

        func set(_ newValue: Int32) {
            lock.lock()
            _value = newValue
            lock.unlock()
        }
    }

    private func makeExecutableScript(body: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aiusagebar-byz812-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let scriptURL = dir.appendingPathComponent("helper.sh")
        try body.write(to: scriptURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)
        return scriptURL
    }

    private func waitUntil(
        timeout: TimeInterval = 3.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    @Test("Disabling Antigravity between continuation registration and launch starts no process")
    func disableBetweenContinuationAndLaunchStartsNoProcess() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AntigravitySettings.isEnabledKey)

        let markerURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("aiusagebar-byz812-marker-\(UUID().uuidString)")
        let scriptURL = try makeExecutableScript(body: "#!/bin/sh\n/usr/bin/touch \"\(markerURL.path)\"\n")
        defer {
            try? FileManager.default.removeItem(at: scriptURL.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: markerURL)
        }

        let reachedBeforeLaunch = AtomicFlag()
        let skippedLaunch = AtomicFlag()
        let launchedPID = AtomicPID()
        let allowLaunchGate = DispatchSemaphore(value: 0)

        let runner = AntigravityCLIProcessRunner(
            beforeLaunch: {
                reachedBeforeLaunch.set(true)
                _ = allowLaunchGate.wait(timeout: .now() + 5)
            },
            afterLaunch: { pid in
                launchedPID.set(pid)
            },
            onSkippedCancelledLaunch: {
                skippedLaunch.set(true)
            }
        )
        let service = AntigravityService(
            processRunner: runner,
            findExecutable: { scriptURL.path },
            timeout: 5
        )
        let viewModel = UsageViewModel(
            antigravityService: service,
            credentialStore: KeychainManager(inMemory: true),
            persistenceDefaults: defaults,
            observesWorkspaceWake: false,
            now: { Self.fixedNow }
        )

        let refreshTask = Task {
            await viewModel.refreshAll(trigger: .automatic)
        }

        let pausedBeforeLaunch = await waitUntil { reachedBeforeLaunch.value }
        #expect(pausedBeforeLaunch == true)

        // Disable while continuation is registered and before process.run() is reached.
        viewModel.setAntigravityEnabled(false)
        allowLaunchGate.signal()

        await refreshTask.value
        let observedSkip = await waitUntil { skippedLaunch.value }
        #expect(observedSkip == true)
        #expect(launchedPID.value == nil)
        #expect(FileManager.default.fileExists(atPath: markerURL.path) == false)
        #expect(viewModel.antigravityEnabled == false)
        #expect(viewModel.antigravity.isLoaded == false)
    }

    @Test("Disabling Antigravity after process launch terminates the running child process")
    func disableAfterLaunchTerminatesRunningProcess() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AntigravitySettings.isEnabledKey)

        let scriptURL = try makeExecutableScript(body: "#!/bin/sh\nexec /bin/sleep 30\n")
        defer {
            try? FileManager.default.removeItem(at: scriptURL.deletingLastPathComponent())
        }

        let launchedPID = AtomicPID()
        defer {
            if let pid = launchedPID.value, pid > 0 {
                kill(pid, SIGKILL)
            }
        }

        let runner = AntigravityCLIProcessRunner(
            afterLaunch: { pid in
                launchedPID.set(pid)
            }
        )
        let service = AntigravityService(
            processRunner: runner,
            findExecutable: { scriptURL.path },
            timeout: 15
        )
        let viewModel = UsageViewModel(
            antigravityService: service,
            credentialStore: KeychainManager(inMemory: true),
            persistenceDefaults: defaults,
            observesWorkspaceWake: false,
            now: { Self.fixedNow }
        )

        let refreshTask = Task {
            await viewModel.refreshAll(trigger: .automatic)
        }

        let didLaunch = await waitUntil { launchedPID.value != nil }
        #expect(didLaunch == true)
        let pid = try #require(launchedPID.value)
        #expect(pid > 0)
        #expect(kill(pid, 0) == 0)

        viewModel.setAntigravityEnabled(false)
        await refreshTask.value

        let terminated = await waitUntil(timeout: 3.0) {
            kill(pid, 0) != 0 && errno == ESRCH
        }
        #expect(terminated == true)
        #expect(viewModel.antigravityEnabled == false)
        #expect(viewModel.antigravity.isLoaded == false)
    }

    @Test("Expiring an Antigravity window refreshes only Antigravity and preserves legacy provider schedule")
    func antigravityExpiryRefreshesOnlyAntigravity() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AntigravitySettings.isEnabledKey)

        let iso = ISO8601DateFormatter()
        let baseNow = Date()
        let antigravityReset = baseNow.addingTimeInterval(60)
        let antigravityNextReset = baseNow.addingTimeInterval(18_000)
        let antigravityWeeklyReset = baseNow.addingTimeInterval(86_400 * 6)
        let legacyReset = baseNow.addingTimeInterval(120)
        let nextLegacyReset = baseNow.addingTimeInterval(3_600)

        let initialAntigravityJSON = """
        {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
          {"window":"5h","remaining_fraction":0.92,"reset_time":"\(iso.string(from: antigravityReset))"},
          {"window":"weekly","remaining_fraction":0.98,"reset_time":"\(iso.string(from: antigravityWeeklyReset))"}
        ]}]}}}
        """

        let chatGPT = CountingChatGPTUsageService()
        chatGPT.enqueue(.success(ChatGPTUsage(
            sessionRemainingPercent: 75,
            resetText: "later",
            weeklyRemainingPercent: 80,
            weeklyResetText: "next week",
            sessionResetAt: legacyReset,
            weeklyResetAt: legacyReset.addingTimeInterval(86_400)
        )))
        let claude = CountingClaudeUsageService()
        claude.enqueue(.success(ClaudeUsage(
            sessionRemainingPercent: 70,
            weeklyRemainingPercent: 85,
            resetText: "later",
            weeklyResetText: "next week",
            sessionResetAt: legacyReset,
            weeklyResetAt: legacyReset.addingTimeInterval(86_400)
        )))
        let grok = ControllableGrokUsageService()
        grok.enqueue(.success(GrokUsage(
            sessionRemainingPercent: 90,
            resetText: "short",
            sessionWindowSeconds: 7200,
            weeklyRemainingPercent: 88,
            weeklyResetText: "next week",
            weeklyRelativeResetText: "in 6d",
            sessionResetAt: legacyReset,
            weeklyResetAt: legacyReset.addingTimeInterval(86_400)
        )))

        let runner = MockAntigravityProcessRunner(
            result: .success(
                AntigravityProcessResult(
                    exitCode: 0,
                    stdout: Data(initialAntigravityJSON.utf8),
                    stderr: Data()
                )
            )
        )
        let antigravityService = AntigravityService(
            processRunner: runner,
            findExecutable: { "/opt/homebrew/bin/agy" }
        )

        var currentNow = baseNow
        let viewModel = UsageViewModel(
            claudeService: claude,
            chatGPTService: chatGPT,
            grokService: grok,
            grokSessionRestorer: GrokSessionRestorerSpy(),
            grokCookieSource: EmptyGrokRefreshCookieSource(),
            antigravityService: antigravityService,
            credentialStore: KeychainManager(inMemory: true),
            persistenceDefaults: defaults,
            observesWorkspaceWake: false,
            now: { currentNow }
        )

        viewModel.setChatGPTSessionToken("synthetic-chatgpt")
        viewModel.setClaudeSessionKey("synthetic-claude")
        viewModel.setGrokSessionToken("synthetic-grok")
        let initialSettled = await waitUntil {
            !viewModel.isLoading
                && viewModel.chatGPT.isLoaded
                && viewModel.claude.isLoaded
                && viewModel.grok.isLoaded
                && viewModel.antigravity.isLoaded
        }
        #expect(initialSettled == true)

        let chatGPTBefore = chatGPT.fetchCount
        let claudeBefore = claude.fetchCount
        let grokBefore = grok.cookieHeaders.count
        let antigravityBefore = runner.callCount

        let refreshedAntigravityJSON = """
        {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
          {"window":"5h","remaining_fraction":0.85,"reset_time":"\(iso.string(from: antigravityNextReset))"},
          {"window":"weekly","remaining_fraction":0.95,"reset_time":"\(iso.string(from: antigravityWeeklyReset))"}
        ]}]}}}
        """
        runner.setResult(.success(
            AntigravityProcessResult(
                exitCode: 0,
                stdout: Data(refreshedAntigravityJSON.utf8),
                stderr: Data()
            )
        ))

        // Antigravity expires first -> firing its timer refreshes only Antigravity; ChatGPT, Claude, Grok stay untouched.
        #expect(viewModel.hasScheduledAntigravityResetTimer == true)
        currentNow = antigravityReset
        #expect(viewModel.fireAntigravityResetTimerForTesting() == true)
        let antigravityRefreshed = await waitUntil {
            runner.callCount == antigravityBefore + 1 && !viewModel.isLoading
        }
        #expect(antigravityRefreshed == true)
        #expect(viewModel.antigravity.sessionPercent == 85)
        #expect(chatGPT.fetchCount == chatGPTBefore)
        #expect(claude.fetchCount == claudeBefore)
        #expect(grok.cookieHeaders.count == grokBefore)

        // When a legacy provider expires later, the legacy refresh path still triggers as at 4bb6d95.
        chatGPT.enqueue(.success(ChatGPTUsage(
            sessionRemainingPercent: 60,
            resetText: "refreshed",
            weeklyRemainingPercent: 80,
            weeklyResetText: "next week",
            sessionResetAt: nextLegacyReset,
            weeklyResetAt: nextLegacyReset.addingTimeInterval(86_400)
        )))
        claude.enqueue(.success(ClaudeUsage(
            sessionRemainingPercent: 65,
            weeklyRemainingPercent: 85,
            resetText: "refreshed",
            weeklyResetText: "next week",
            sessionResetAt: nextLegacyReset,
            weeklyResetAt: nextLegacyReset.addingTimeInterval(86_400)
        )))
        grok.enqueue(.success(GrokUsage(
            sessionRemainingPercent: 85,
            resetText: "short",
            sessionWindowSeconds: 7200,
            weeklyRemainingPercent: 88,
            weeklyResetText: "next week",
            weeklyRelativeResetText: "in 6d",
            sessionResetAt: nextLegacyReset,
            weeklyResetAt: nextLegacyReset.addingTimeInterval(86_400)
        )))
        currentNow = legacyReset
        viewModel.expireInvalidUsage(now: legacyReset)
        let legacyRefreshed = await waitUntil {
            chatGPT.fetchCount == chatGPTBefore + 1 && !viewModel.isLoading
        }
        #expect(legacyRefreshed == true)
        #expect(viewModel.chatGPT.sessionPercent == 60)
    }

    @Test("Antigravity timer does not trigger legacy refresh when expired legacy identity was forgotten during backoff")
    func antigravityTimerDoesNotTriggerLegacyRefreshAfterBackoffForget() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AntigravitySettings.isEnabledKey)

        let iso = ISO8601DateFormatter()
        let baseNow = Date()
        let chatGPTReset = baseNow.addingTimeInterval(30)
        let antigravityReset = baseNow.addingTimeInterval(90)
        let antigravityNextReset = baseNow.addingTimeInterval(18_000)
        let antigravityWeeklyReset = baseNow.addingTimeInterval(86_400 * 6)
        let claudeAndGrokReset = baseNow.addingTimeInterval(300)
        let nextChatGPTReset = baseNow.addingTimeInterval(3_600)

        let initialAntigravityJSON = """
        {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
          {"window":"5h","remaining_fraction":0.92,"reset_time":"\(iso.string(from: antigravityReset))"},
          {"window":"weekly","remaining_fraction":0.98,"reset_time":"\(iso.string(from: antigravityWeeklyReset))"}
        ]}]}}}
        """

        let chatGPT = CountingChatGPTUsageService()
        chatGPT.enqueue(.success(ChatGPTUsage(
            sessionRemainingPercent: 75,
            resetText: "soon",
            weeklyRemainingPercent: 80,
            weeklyResetText: "next week",
            sessionResetAt: chatGPTReset,
            weeklyResetAt: chatGPTReset.addingTimeInterval(86_400)
        )))

        let claude = CountingClaudeUsageService()
        for _ in 0..<4 {
            claude.enqueue(.success(ClaudeUsage(
                sessionRemainingPercent: 70,
                weeklyRemainingPercent: 85,
                resetText: "later",
                weeklyResetText: "next week",
                sessionResetAt: claudeAndGrokReset,
                weeklyResetAt: claudeAndGrokReset.addingTimeInterval(86_400)
            )))
        }

        let grok = ControllableGrokUsageService()
        for _ in 0..<4 {
            grok.enqueue(.success(GrokUsage(
                sessionRemainingPercent: 90,
                resetText: "later",
                sessionWindowSeconds: 7200,
                weeklyRemainingPercent: 88,
                weeklyResetText: "next week",
                weeklyRelativeResetText: "in 6d",
                sessionResetAt: claudeAndGrokReset,
                weeklyResetAt: claudeAndGrokReset.addingTimeInterval(86_400)
            )))
        }

        let runner = MockAntigravityProcessRunner(
            result: .success(
                AntigravityProcessResult(
                    exitCode: 0,
                    stdout: Data(initialAntigravityJSON.utf8),
                    stderr: Data()
                )
            )
        )
        let antigravityService = AntigravityService(
            processRunner: runner,
            findExecutable: { "/opt/homebrew/bin/agy" }
        )

        var currentNow = baseNow
        let viewModel = UsageViewModel(
            claudeService: claude,
            chatGPTService: chatGPT,
            grokService: grok,
            grokSessionRestorer: GrokSessionRestorerSpy(),
            grokCookieSource: EmptyGrokRefreshCookieSource(),
            antigravityService: antigravityService,
            credentialStore: KeychainManager(inMemory: true),
            persistenceDefaults: defaults,
            observesWorkspaceWake: false,
            now: { currentNow }
        )

        let chatGPTToken = "synthetic-chatgpt-backoff"
        let chatGPTAccountKey = try #require(UsageIdentity.accountKey(from: chatGPTToken))
        viewModel.setChatGPTSessionToken(chatGPTToken)
        viewModel.setClaudeSessionKey("synthetic-claude-backoff")
        viewModel.setGrokSessionToken("synthetic-grok-backoff")

        let initialSettled = await waitUntil {
            !viewModel.isLoading
                && viewModel.chatGPT.isLoaded
                && viewModel.claude.isLoaded
                && viewModel.grok.isLoaded
                && viewModel.antigravity.isLoaded
        }
        #expect(initialSettled == true)

        // Put ChatGPT into HTTP backoff (baseNow + 5 ... baseNow + 65).
        currentNow = baseNow.addingTimeInterval(5)
        chatGPT.enqueue(.failure(AIUsageServiceError.rateLimited("ChatGPT", retryAfter: 60)))
        await viewModel.refreshAll()
        let backoffSettled = await waitUntil { !viewModel.isLoading }
        #expect(backoffSettled == true)
        #expect(viewModel.backoffUntil(provider: .chatGPT, accountKey: chatGPTAccountKey) != nil)

        // Legacy reset fires at chatGPTReset while ChatGPT is in backoff -> forgetResetRefresh drops ChatGPT's identity.
        let chatGPTCountBeforeBackoffExpiry = chatGPT.fetchCount
        let claudeCountBeforeBackoffExpiry = claude.fetchCount
        currentNow = chatGPTReset
        viewModel.expireInvalidUsage(now: chatGPTReset)
        let backoffExpirySettled = await waitUntil {
            claude.fetchCount == claudeCountBeforeBackoffExpiry + 1 && !viewModel.isLoading
        }
        #expect(backoffExpirySettled == true)
        #expect(chatGPT.fetchCount == chatGPTCountBeforeBackoffExpiry)
        #expect(viewModel.hasResetRefreshRequest(for: .chatGPT) == false)

        // Advance to antigravityReset (baseNow + 90, after ChatGPT backoff ended at baseNow + 65):
        // ChatGPT is still .expired with forgotten reset identity; Claude and Grok remain valid.
        currentNow = antigravityReset
        #expect(viewModel.backoffUntil(provider: .chatGPT, accountKey: chatGPTAccountKey) == nil)
        #expect(viewModel.v2PrimaryMeterValidity(for: .chatGPT, now: antigravityReset) == .expired)
        #expect(viewModel.v2PrimaryMeterValidity(for: .claude, now: antigravityReset) == .fresh)
        #expect(viewModel.v2PrimaryMeterValidity(for: .grok, now: antigravityReset) == .fresh)
        #expect(viewModel.hasScheduledAntigravityResetTimer == true)

        chatGPT.enqueue(.success(ChatGPTUsage(
            sessionRemainingPercent: 55,
            resetText: "later",
            weeklyRemainingPercent: 80,
            weeklyResetText: "next week",
            sessionResetAt: nextChatGPTReset,
            weeklyResetAt: nextChatGPTReset.addingTimeInterval(86_400)
        )))

        let refreshedAntigravityJSON = """
        {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
          {"window":"5h","remaining_fraction":0.85,"reset_time":"\(iso.string(from: antigravityNextReset))"},
          {"window":"weekly","remaining_fraction":0.95,"reset_time":"\(iso.string(from: antigravityWeeklyReset))"}
        ]}]}}}
        """
        runner.setResult(.success(
            AntigravityProcessResult(
                exitCode: 0,
                stdout: Data(refreshedAntigravityJSON.utf8),
                stderr: Data()
            )
        ))

        let chatGPTBefore = chatGPT.fetchCount
        let claudeBefore = claude.fetchCount
        let grokBefore = grok.cookieHeaders.count
        let chatGPTV2Before = viewModel.v2FetchInvocationCount(for: .chatGPT)
        let claudeV2Before = viewModel.v2FetchInvocationCount(for: .claude)
        let grokV2Before = viewModel.v2FetchInvocationCount(for: .grok)
        let antigravityBefore = runner.callCount

        #expect(viewModel.fireAntigravityResetTimerForTesting() == true)
        let antigravityRefreshed = await waitUntil {
            runner.callCount == antigravityBefore + 1 && !viewModel.isLoading
        }
        #expect(antigravityRefreshed == true)
        try? await Task.sleep(nanoseconds: 50_000_000)

        #expect(runner.callCount == antigravityBefore + 1)
        #expect(viewModel.antigravity.sessionPercent == 85)
        #expect(chatGPT.fetchCount == chatGPTBefore)
        #expect(claude.fetchCount == claudeBefore)
        #expect(grok.cookieHeaders.count == grokBefore)
        #expect(viewModel.v2FetchInvocationCount(for: .chatGPT) == chatGPTV2Before)
        #expect(viewModel.v2FetchInvocationCount(for: .claude) == claudeV2Before)
        #expect(viewModel.v2FetchInvocationCount(for: .grok) == grokV2Before)

        // Confirm the ChatGPT expired + forgotten state still refreshes when the legacy path runs.
        viewModel.expireInvalidUsage(now: antigravityReset)
        let legacyRefreshedAfter = await waitUntil {
            chatGPT.fetchCount == chatGPTBefore + 1 && !viewModel.isLoading
        }
        #expect(legacyRefreshedAfter == true)
        #expect(viewModel.chatGPT.sessionPercent == 55)
    }

    @Test("Wake path starts no Antigravity process while toggle is off")
    func wakePathStartsNoProcessWhileToggleOff() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let iso = ISO8601DateFormatter()
        let baseNow = Date()
        let futureReset = baseNow.addingTimeInterval(3_600)
        let antigravityJSON = """
        {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
          {"window":"5h","remaining_fraction":0.92,"reset_time":"\(iso.string(from: baseNow.addingTimeInterval(1_800)))"},
          {"window":"weekly","remaining_fraction":0.98,"reset_time":"\(iso.string(from: baseNow.addingTimeInterval(86_400 * 6)))"}
        ]}]}}}
        """
        let chatGPT = CountingChatGPTUsageService()
        for _ in 0..<6 {
            chatGPT.enqueue(.success(ChatGPTUsage(
                sessionRemainingPercent: 80,
                resetText: "later",
                weeklyRemainingPercent: nil,
                weeklyResetText: nil,
                sessionResetAt: futureReset
            )))
        }

        let runner = MockAntigravityProcessRunner(
            result: .success(
                AntigravityProcessResult(
                    exitCode: 0,
                    stdout: Data(antigravityJSON.utf8),
                    stderr: Data()
                )
            )
        )
        let service = AntigravityService(
            processRunner: runner,
            findExecutable: { "/opt/homebrew/bin/agy" }
        )
        let viewModel = UsageViewModel(
            claudeService: ImmediateClaudeUsageService(),
            chatGPTService: chatGPT,
            grokService: ImmediateGrokUsageService(),
            grokSessionRestorer: GrokSessionRestorerSpy(),
            grokCookieSource: EmptyGrokRefreshCookieSource(),
            antigravityService: service,
            credentialStore: KeychainManager(inMemory: true),
            persistenceDefaults: defaults,
            observesWorkspaceWake: false,
            wakeCoalesce: 0.01,
            now: { baseNow }
        )
        defer { viewModel.invalidateWakeObserver() }

        viewModel.setChatGPTSessionToken("synthetic-chatgpt")
        await viewModel.refreshAll()
        let signedIn = await waitUntil { !viewModel.isLoading && chatGPT.fetchCount >= 1 }
        #expect(signedIn == true)
        let chatGPTBeforeWake = chatGPT.fetchCount

        // Toggle off initially -> wake refreshes ChatGPT but starts no Antigravity process.
        #expect(viewModel.antigravityEnabled == false)
        viewModel.handleWake()
        let firstWakeDone = await waitUntil {
            viewModel.wakeTriggeredRefreshCount == 1
                && chatGPT.fetchCount > chatGPTBeforeWake
                && !viewModel.isLoading
        }
        #expect(firstWakeDone == true)
        #expect(runner.callCount == 0)

        // Enable, load, then disable -> subsequent wake starts no Antigravity process.
        viewModel.setAntigravityEnabled(true)
        let loadedAfterEnable = await waitUntil { runner.callCount >= 1 && !viewModel.isLoading }
        #expect(loadedAfterEnable == true)

        viewModel.setAntigravityEnabled(false)
        let callsBeforeDisable = runner.callCount
        let chatGPTBeforeSecondWake = chatGPT.fetchCount

        viewModel.handleWake()
        let secondWakeDone = await waitUntil {
            viewModel.wakeTriggeredRefreshCount == 2
                && chatGPT.fetchCount > chatGPTBeforeSecondWake
                && !viewModel.isLoading
        }
        #expect(secondWakeDone == true)
        #expect(runner.callCount == callsBeforeDisable)
    }

    @Test("Reset-expiry path starts no Antigravity process while toggle is off")
    func resetExpiryPathStartsNoProcessWhileToggleOff() async throws {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let iso = ISO8601DateFormatter()
        let baseNow = Date()
        let chatGPTReset = baseNow.addingTimeInterval(60)
        let antigravityReset = baseNow.addingTimeInterval(300)
        let antigravityJSON = """
        {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
          {"window":"5h","remaining_fraction":0.92,"reset_time":"\(iso.string(from: antigravityReset))"},
          {"window":"weekly","remaining_fraction":0.98,"reset_time":"\(iso.string(from: baseNow.addingTimeInterval(86_400 * 6)))"}
        ]}]}}}
        """
        let chatGPT = CountingChatGPTUsageService()
        chatGPT.enqueue(.success(ChatGPTUsage(
            sessionRemainingPercent: 75,
            resetText: "soon",
            weeklyRemainingPercent: nil,
            weeklyResetText: nil,
            sessionResetAt: chatGPTReset
        )))
        chatGPT.enqueue(.success(ChatGPTUsage(
            sessionRemainingPercent: 95,
            resetText: "refreshed",
            weeklyRemainingPercent: nil,
            weeklyResetText: nil,
            sessionResetAt: chatGPTReset.addingTimeInterval(3_600)
        )))

        let runner = MockAntigravityProcessRunner(
            result: .success(
                AntigravityProcessResult(
                    exitCode: 0,
                    stdout: Data(antigravityJSON.utf8),
                    stderr: Data()
                )
            )
        )
        let service = AntigravityService(
            processRunner: runner,
            findExecutable: { "/opt/homebrew/bin/agy" }
        )

        var currentNow = baseNow
        let viewModel = UsageViewModel(
            claudeService: ImmediateClaudeUsageService(),
            chatGPTService: chatGPT,
            grokService: ImmediateGrokUsageService(),
            grokSessionRestorer: GrokSessionRestorerSpy(),
            grokCookieSource: EmptyGrokRefreshCookieSource(),
            antigravityService: service,
            credentialStore: KeychainManager(inMemory: true),
            persistenceDefaults: defaults,
            observesWorkspaceWake: false,
            now: { currentNow }
        )

        // Toggle off -> legacy expiry triggers ChatGPT refresh but starts no Antigravity process.
        viewModel.setChatGPTSessionToken("synthetic-chatgpt")
        await viewModel.refreshAll()
        let initialDone = await waitUntil { !viewModel.isLoading && chatGPT.fetchCount == 1 }
        #expect(initialDone == true)
        #expect(runner.callCount == 0)

        currentNow = chatGPTReset
        viewModel.expireInvalidUsage(now: chatGPTReset)
        let chatGPTExpiredRefreshDone = await waitUntil { !viewModel.isLoading && chatGPT.fetchCount == 2 }
        #expect(chatGPTExpiredRefreshDone == true)
        #expect(runner.callCount == 0)

        // Toggle on to capture an Antigravity reset boundary, then toggle off before expiry -> no process starts.
        currentNow = baseNow
        viewModel.setAntigravityEnabled(true)
        let antigravityLoaded = await waitUntil {
            runner.callCount >= 1 && viewModel.antigravity.isLoaded && !viewModel.isLoading
        }
        #expect(antigravityLoaded == true)
        #expect(viewModel.hasScheduledAntigravityResetTimer == true)
        let capturedAntigravitySnapshot = try #require(viewModel.v2Snapshot(for: .antigravity))

        viewModel.setAntigravityEnabled(false)
        #expect(viewModel.hasScheduledAntigravityResetTimer == false)
        #expect(viewModel.v2Snapshot(for: .antigravity) == nil)
        let callsBeforeDisable = runner.callCount
        let antigravityFetchesBeforeDisable = viewModel.v2FetchInvocationCount(for: .antigravity)

        // Keep an expired Antigravity snapshot present while toggle is off so the !antigravityEnabled guard is exercised.
        viewModel.seedAntigravitySnapshotForTesting(capturedAntigravitySnapshot)
        #expect(viewModel.antigravityEnabled == false)
        #expect(viewModel.v2Snapshot(for: .antigravity) != nil)
        #expect(viewModel.v2PrimaryMeterValidity(for: .antigravity, now: antigravityReset) == .expired)

        currentNow = antigravityReset
        viewModel.expireAntigravityUsage(now: antigravityReset)
        try? await Task.sleep(nanoseconds: 50_000_000)
        #expect(viewModel.hasResetRefreshRequest(for: .antigravity) == false)
        #expect(runner.callCount == callsBeforeDisable)
        #expect(viewModel.v2FetchInvocationCount(for: .antigravity) == antigravityFetchesBeforeDisable)
        #expect(viewModel.antigravity.isLoaded == false)
    }

    // MARK: - Localization, Menu Bar Layout & Version

    @Test("Antigravity state copy matches required English and zh-Hant strings")
    func antigravityLocalizationStringsMatchSpec() throws {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("AIUsageBar")
            .appendingPathComponent("Localizable.xcstrings")
        let data = try Data(contentsOf: url)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(object["strings"] as? [String: Any])

        func value(_ key: String, _ locale: String) -> String? {
            guard let entry = strings[key] as? [String: Any],
                  let locs = entry["localizations"] as? [String: Any],
                  let loc = locs[locale] as? [String: Any],
                  let unit = loc["stringUnit"] as? [String: Any] else {
                return nil
            }
            return unit["value"] as? String
        }

        #expect(value("antigravity.cliNotFound", "en") == "Install the Antigravity CLI")
        #expect(value("antigravity.cliNotFound", "zh-Hant") == "請先安裝 Antigravity CLI")
        #expect(value("antigravity.signInRequired", "en") == "Sign in to the Antigravity CLI")
        #expect(value("antigravity.signInRequired", "zh-Hant") == "請在 Antigravity CLI 登入")
        #expect(value("meter.windowDataUnavailable", "en") == "Data unavailable")
        #expect(value("meter.windowDataUnavailable", "zh-Hant") == "目前無法取得資料")
    }

    @Test("Four-provider menu bar layout stays pixel-aligned and marketing version is 1.2.0 (6)")
    func fourProviderMenuBarLayoutAndVersion() {
        #expect(MenuBarStatusLayout.imageSize(providerCount: 4) == (24, 18))
        #expect(MenuBarStatusLayout.barHeight(providerCount: 4) == 3)
        #expect(MenuBarStatusLayout.barY(index: 0, providerCount: 4, imageHeight: 18, barHeight: 3) == 15)
        #expect(MenuBarStatusLayout.barY(index: 1, providerCount: 4, imageHeight: 18, barHeight: 3) == 10)
        #expect(MenuBarStatusLayout.barY(index: 2, providerCount: 4, imageHeight: 18, barHeight: 3) == 5)
        #expect(MenuBarStatusLayout.barY(index: 3, providerCount: 4, imageHeight: 18, barHeight: 3) == 0)

        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        #expect(version == "1.2.0")
        #expect(build == "6")
    }
}
