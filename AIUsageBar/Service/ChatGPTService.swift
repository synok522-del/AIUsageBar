import Foundation

protocol ChatGPTUsageFetching {
    @MainActor func fetchUsage(cookieHeader: String) async throws -> ChatGPTUsage
}

struct ChatGPTService: ChatGPTUsageFetching {
    private let baseURL = URL(string: "https://chatgpt.com")!

    func fetchUsage(sessionToken: String) async throws -> ChatGPTUsage {
        try await fetchUsage(
            cookieHeader: "__Secure-next-auth.session-token=\(sessionToken)"
        )
    }

    func fetchUsage(cookieHeader: String) async throws -> ChatGPTUsage {
        let accessToken = try await fetchAccessToken(cookieHeader: cookieHeader)
        let usage = try await fetchUsage(accessToken: accessToken)

        return try Self.parseUsage(usage)
    }

    static func parseUsage(_ usage: [String: Any]) throws -> ChatGPTUsage {
        let rateLimit = try ServiceSupport.usageDictionary(usage["rate_limit"])
        let slots = [rateLimit["primary_window"], rateLimit["secondary_window"]]
        let lengths = slots.map { ($0 as? [String: Any])?["limit_window_seconds"] }
        let explicit = lengths.contains { $0 != nil }
        let seconds = lengths.map { try? ServiceSupport.usageNumber($0) }

        // Resolve claims before reading percentages. A broken duplicate still conflicts.
        func window(_ duration: Double, position: Int) -> Any? {
            guard explicit else { return slots[position] }
            let matches = seconds.indices.filter { seconds[$0] == duration }
            return matches.count == 1 ? slots[matches[0]] : nil
        }
        let session = window(18_000, position: 0)
        let weekly = window(604_800, position: 1)
        let pair = try UsageWindowPair(session: session, weekly: weekly, field: "used_percent",
                                       allowUnmapped: explicit && session == nil && weekly == nil)
        let sessionReset = pair.session?["reset_at"]
        let weeklyReset = pair.weekly?["reset_at"]
        let absolute = ServiceSupport.absoluteResetText(weeklyReset)
        var result = ChatGPTUsage(
            sessionRemainingPercent: pair.sessionRemaining,
            resetText: ServiceSupport.resetText(sessionReset),
            weeklyRemainingPercent: pair.weeklyRemaining,
            weeklyResetText: absolute.isEmpty ? nil : absolute,
            sessionResetAt: ServiceSupport.resetDate(sessionReset),
            weeklyResetAt: ServiceSupport.resetDate(weeklyReset),
            weeklyUnavailableReason: pair.weeklyReason
        )
        result.hasExplicitLengths = explicit
        return result
    }

    private func fetchAccessToken(cookieHeader: String) async throws -> String {
        let url = baseURL.appendingPathComponent("api/auth/session")
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")

        let data = try await ServiceSupport.data(for: request, serviceName: "ChatGPT")
        let object = try ServiceSupport.jsonObject(from: data, serviceName: "ChatGPT")
        guard let accessToken = object["accessToken"] as? String, !accessToken.isEmpty else {
            throw AIUsageServiceError.missingValue(L10n.missingChatGPTToken)
        }
        return accessToken
    }

    private func fetchUsage(accessToken: String) async throws -> [String: Any] {
        let url = baseURL.appendingPathComponent("backend-api/wham/usage")
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")

        let data = try await ServiceSupport.data(for: request, serviceName: "ChatGPT")
        return try ServiceSupport.jsonObject(from: data, serviceName: "ChatGPT")
    }
}
