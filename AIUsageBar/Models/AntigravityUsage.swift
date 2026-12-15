import Foundation

struct AntigravityUsage: Equatable, Sendable {
    let sessionRemainingPercent: Int?
    let weeklyRemainingPercent: Int?
    let resetText: String
    let weeklyResetText: String
    let sessionResetAt: Date?
    let weeklyResetAt: Date?
    let weeklyUnavailableReason: UsageUnavailableReason?

    init(
        sessionRemainingPercent: Int?,
        weeklyRemainingPercent: Int?,
        resetText: String,
        weeklyResetText: String,
        sessionResetAt: Date? = nil,
        weeklyResetAt: Date? = nil,
        weeklyUnavailableReason: UsageUnavailableReason? = nil
    ) {
        self.sessionRemainingPercent = sessionRemainingPercent
        self.weeklyRemainingPercent = weeklyRemainingPercent
        self.resetText = resetText
        self.weeklyResetText = weeklyResetText
        self.sessionResetAt = sessionResetAt
        self.weeklyResetAt = weeklyResetAt
        self.weeklyUnavailableReason = weeklyRemainingPercent == nil
            ? (weeklyUnavailableReason ?? .absent)
            : nil
    }
}
