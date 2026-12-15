import Darwin
import Foundation

enum AntigravitySettings {
    static let isEnabledKey = "antigravityEnabled"
    static let defaultEnabled = false
}

enum AntigravityServiceError: Error, Equatable, LocalizedError {
    case cliNotFound
    case signInRequired
    case timedOut
    case nonZeroExit(Int32)
    case malformedOutput

    var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return L10n.antigravityCLINotFound
        case .signInRequired:
            return L10n.antigravitySignInRequired
        case .timedOut, .nonZeroExit, .malformedOutput:
            return L10n.windowDataUnavailable
        }
    }
}

struct AntigravityProcessResult: Equatable, Sendable {
    let exitCode: Int32
    let stdout: Data
    let stderr: Data
}

protocol AntigravityProcessRunning: Sendable {
    func run(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> AntigravityProcessResult
}

protocol AntigravityUsageFetching: Sendable {
    func fetchUsage(now: Date) async throws -> AntigravityUsage
}

extension AntigravityUsageFetching {
    func fetchUsage() async throws -> AntigravityUsage {
        try await fetchUsage(now: Date())
    }
}

enum AntigravityCLILocator {
    static func candidatePaths(homeDirectory: String = NSHomeDirectory()) -> [String] {
        [
            (homeDirectory as NSString).appendingPathComponent(".local/bin/agy"),
            "/opt/homebrew/bin/agy",
            "/usr/local/bin/agy"
        ]
    }

    static func findExecutable(
        homeDirectory: String = NSHomeDirectory(),
        isExecutableFile: (String) -> Bool = defaultIsExecutableFile
    ) -> String? {
        candidatePaths(homeDirectory: homeDirectory).first(where: isExecutableFile)
    }

    static func defaultIsExecutableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
        return exists && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: path)
    }
}

/// Runs `agy` directly with `Process` (no shell, fixed arguments, bounded timeout).
final class AntigravityCLIProcessRunner: AntigravityProcessRunning, @unchecked Sendable {
    private let beforeLaunch: (@Sendable () -> Void)?
    private let afterLaunch: (@Sendable (Int32) -> Void)?
    private let onSkippedCancelledLaunch: (@Sendable () -> Void)?

    init(
        beforeLaunch: (@Sendable () -> Void)? = nil,
        afterLaunch: (@Sendable (Int32) -> Void)? = nil,
        onSkippedCancelledLaunch: (@Sendable () -> Void)? = nil
    ) {
        self.beforeLaunch = beforeLaunch
        self.afterLaunch = afterLaunch
        self.onSkippedCancelledLaunch = onSkippedCancelledLaunch
    }

    func run(
        executablePath: String,
        arguments: [String],
        timeout: TimeInterval
    ) async throws -> AntigravityProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        final class ExecutionState: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var timedOut = false
            var cancelled = false
            var launched = false
            var continuation: CheckedContinuation<AntigravityProcessResult, Error>?
            var timeoutWorkItem: DispatchWorkItem?
            var stdoutData = Data()
            var stderrData = Data()
            let readGroup = DispatchGroup()
        }

        let state = ExecutionState()
        let beforeLaunchHook = beforeLaunch
        let afterLaunchHook = afterLaunch
        let onSkippedCancelledLaunchHook = onSkippedCancelledLaunch

        let terminateProcess: @Sendable () -> Void = {
            guard process.isRunning else { return }
            process.terminate()
            let pid = process.processIdentifier
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                if process.isRunning, pid > 0 {
                    kill(pid, SIGKILL)
                }
            }
        }

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.lock.lock()
                if state.cancelled {
                    state.lock.unlock()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                state.continuation = continuation
                state.lock.unlock()

                let finishOnce: @Sendable (Result<AntigravityProcessResult, Error>) -> Void = { result in
                    state.lock.lock()
                    guard !state.finished else {
                        state.lock.unlock()
                        return
                    }
                    state.finished = true
                    let cont = state.continuation
                    state.continuation = nil
                    let workItem = state.timeoutWorkItem
                    state.timeoutWorkItem = nil
                    state.lock.unlock()

                    workItem?.cancel()
                    cont?.resume(with: result)
                }

                let timeoutItem = DispatchWorkItem {
                    state.lock.lock()
                    let alreadyFinished = state.finished
                    let wasLaunched = state.launched
                    if !alreadyFinished {
                        state.timedOut = true
                    }
                    state.lock.unlock()
                    guard !alreadyFinished else { return }
                    if wasLaunched {
                        terminateProcess()
                    }
                    finishOnce(.failure(AntigravityServiceError.timedOut))
                }

                state.lock.lock()
                state.timeoutWorkItem = timeoutItem
                state.lock.unlock()

                process.terminationHandler = { terminated in
                    state.readGroup.notify(queue: DispatchQueue.global(qos: .utility)) {
                        state.lock.lock()
                        let wasTimedOut = state.timedOut
                        let wasCancelled = state.cancelled
                        let out = state.stdoutData
                        let err = state.stderrData
                        state.lock.unlock()

                        if wasCancelled {
                            finishOnce(.failure(CancellationError()))
                        } else if wasTimedOut {
                            finishOnce(.failure(AntigravityServiceError.timedOut))
                        } else {
                            finishOnce(.success(AntigravityProcessResult(
                                exitCode: terminated.terminationStatus,
                                stdout: out,
                                stderr: err
                            )))
                        }
                    }
                }

                // Enter readGroup before process.run() so terminationHandler cannot
                // observe an empty group before the pipe readers start.
                state.readGroup.enter()
                state.readGroup.enter()

                beforeLaunchHook?()

                let launchedPID: Int32
                state.lock.lock()
                if state.cancelled {
                    state.lock.unlock()
                    state.readGroup.leave()
                    state.readGroup.leave()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    onSkippedCancelledLaunchHook?()
                    finishOnce(.failure(CancellationError()))
                    return
                }

                do {
                    try process.run()
                } catch {
                    state.lock.unlock()
                    state.readGroup.leave()
                    state.readGroup.leave()
                    try? stdoutPipe.fileHandleForReading.close()
                    try? stderrPipe.fileHandleForReading.close()
                    try? stdoutPipe.fileHandleForWriting.close()
                    try? stderrPipe.fileHandleForWriting.close()
                    let nsError = error as NSError
                    if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
                        finishOnce(.failure(AntigravityServiceError.cliNotFound))
                    } else {
                        finishOnce(.failure(AntigravityServiceError.nonZeroExit(-1)))
                    }
                    return
                }
                state.launched = true
                launchedPID = process.processIdentifier
                state.lock.unlock()

                try? stdoutPipe.fileHandleForWriting.close()
                try? stderrPipe.fileHandleForWriting.close()

                afterLaunchHook?(launchedPID)

                DispatchQueue.global(qos: .utility).async {
                    let data = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
                    try? stdoutPipe.fileHandleForReading.close()
                    state.lock.lock()
                    state.stdoutData = data
                    state.lock.unlock()
                    state.readGroup.leave()
                }

                DispatchQueue.global(qos: .utility).async {
                    let data = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
                    try? stderrPipe.fileHandleForReading.close()
                    state.lock.lock()
                    state.stderrData = data
                    state.lock.unlock()
                    state.readGroup.leave()
                }

                state.lock.lock()
                let shouldScheduleTimeout = !state.finished && !state.cancelled
                state.lock.unlock()
                if shouldScheduleTimeout {
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + max(0.01, timeout),
                        execute: timeoutItem
                    )
                }
            }
        } onCancel: {
            state.lock.lock()
            state.cancelled = true
            let shouldTerminate = state.launched
            let cont = state.finished ? nil : state.continuation
            if cont != nil {
                state.finished = true
                state.continuation = nil
            }
            let workItem = state.timeoutWorkItem
            state.timeoutWorkItem = nil
            state.lock.unlock()

            workItem?.cancel()
            if shouldTerminate {
                terminateProcess()
            }
            cont?.resume(throwing: CancellationError())
        }
    }
}

struct AntigravityService: AntigravityUsageFetching {
    static let fixedArguments = ["usage", "--json"]
    static let defaultTimeout: TimeInterval = 15

    private let processRunner: any AntigravityProcessRunning
    private let findExecutable: @Sendable () -> String?
    private let timeout: TimeInterval

    init(
        processRunner: any AntigravityProcessRunning = AntigravityCLIProcessRunner(),
        findExecutable: @escaping @Sendable () -> String? = { AntigravityCLILocator.findExecutable() },
        timeout: TimeInterval = AntigravityService.defaultTimeout
    ) {
        self.processRunner = processRunner
        self.findExecutable = findExecutable
        self.timeout = timeout
    }

    func fetchUsage(now: Date = Date()) async throws -> AntigravityUsage {
        try Task.checkCancellation()
        guard let executablePath = findExecutable() else {
            throw AntigravityServiceError.cliNotFound
        }

        try Task.checkCancellation()
        let result = try await processRunner.run(
            executablePath: executablePath,
            arguments: Self.fixedArguments,
            timeout: timeout
        )

        if result.exitCode != 0 {
            if Self.isSignInRequired(stderr: result.stderr) {
                throw AntigravityServiceError.signInRequired
            }
            throw AntigravityServiceError.nonZeroExit(result.exitCode)
        }

        return try Self.parseUsage(data: result.stdout, now: now)
    }

    static func isSignInRequired(stderr: Data) -> Bool {
        let lower = String(decoding: stderr, as: UTF8.self).lowercased()
        return lower.contains("sign in") || lower.contains("sign-in") || lower.contains("login")
    }

    static func parseUsage(data: Data, now: Date = Date()) throws -> AntigravityUsage {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = root["command"] as? [String: Any],
              let commandData = command["data"] as? [String: Any],
              let rawGroups = commandData["groups"] as? [Any] else {
            throw AntigravityServiceError.malformedOutput
        }

        var groups: [[String: Any]] = []
        groups.reserveCapacity(rawGroups.count)
        for item in rawGroups {
            guard let dict = item as? [String: Any] else {
                throw AntigravityServiceError.malformedOutput
            }
            groups.append(dict)
        }

        let geminiGroups = groups.filter { group in
            guard let name = group["name"] as? String else { return false }
            return name.lowercased().hasPrefix("gemini")
        }

        guard geminiGroups.count == 1,
              let rawBuckets = geminiGroups[0]["buckets"] as? [Any] else {
            throw AntigravityServiceError.malformedOutput
        }

        var fiveHourBuckets: [[String: Any]] = []
        var weeklyBuckets: [[String: Any]] = []
        for item in rawBuckets {
            guard let bucket = item as? [String: Any] else {
                throw AntigravityServiceError.malformedOutput
            }
            guard let window = bucket["window"] as? String else {
                continue
            }
            switch window {
            case "5h":
                fiveHourBuckets.append(bucket)
            case "weekly":
                weeklyBuckets.append(bucket)
            default:
                continue
            }
        }

        let fiveHour = parseBucket(fiveHourBuckets)
        let weekly = parseBucket(weeklyBuckets)

        let sessionResetAt = fiveHour.resetAt
        let weeklyResetAt = weekly.resetAt
        let resetText = sessionResetAt.map {
            ServiceSupport.resetText(NSNumber(value: $0.timeIntervalSince1970), now: now)
        } ?? ""
        let weeklyResetText = weeklyResetAt.map {
            ServiceSupport.absoluteResetText(NSNumber(value: $0.timeIntervalSince1970))
        } ?? ""

        return AntigravityUsage(
            sessionRemainingPercent: fiveHour.percent,
            weeklyRemainingPercent: weekly.percent,
            resetText: resetText,
            weeklyResetText: weeklyResetText,
            sessionResetAt: sessionResetAt,
            weeklyResetAt: weeklyResetAt,
            weeklyUnavailableReason: weekly.unavailableReason
        )
    }

    private struct ParsedBucket {
        let percent: Int?
        let resetAt: Date?
        let unavailableReason: UsageUnavailableReason?
    }

    private static func parseBucket(_ buckets: [[String: Any]]) -> ParsedBucket {
        if buckets.isEmpty {
            return ParsedBucket(percent: nil, resetAt: nil, unavailableReason: .absent)
        }
        if buckets.count > 1 {
            return ParsedBucket(percent: nil, resetAt: nil, unavailableReason: .malformed)
        }

        let bucket = buckets[0]
        let fraction: Double
        do {
            fraction = try ServiceSupport.usageNumber(bucket["remaining_fraction"])
        } catch {
            return ParsedBucket(percent: nil, resetAt: nil, unavailableReason: .forError(error))
        }

        guard fraction >= 0.0, fraction <= 1.0 else {
            return ParsedBucket(percent: nil, resetAt: nil, unavailableReason: .malformed)
        }

        let percent = min(max(Int((fraction * 100.0).rounded()), 0), 100)
        let resetAt: Date?
        if let rawResetTime = bucket["reset_time"], !(rawResetTime is NSNull) {
            guard let parsedResetAt = parseISO8601Date(rawResetTime) else {
                return ParsedBucket(percent: nil, resetAt: nil, unavailableReason: .malformed)
            }
            resetAt = parsedResetAt
        } else {
            resetAt = nil
        }
        return ParsedBucket(percent: percent, resetAt: resetAt, unavailableReason: nil)
    }

    static func parseISO8601Date(_ value: Any?) -> Date? {
        guard let string = value as? String, !string.isEmpty else {
            return nil
        }

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) {
            return date
        }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}
