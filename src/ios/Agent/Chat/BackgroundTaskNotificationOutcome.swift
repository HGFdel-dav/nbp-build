import Foundation

/// Outcome used by iOS local notifications when an agent run leaves the active queue.
/// Kept independent of ActivityKit so the task status works on iOS 15.5.
enum BackgroundTaskNotificationOutcome: Equatable {
    case completed
    case failed
    case userStopped
    case interrupted

    /// The system-expiry callback is an immediate terminal notification for this
    /// background slice, so expiry wins before loop cleanup has set `canResume`.
    /// The caller clears that latch when foreground continuation resumes, so a
    /// later failure or clean completion gets its own truthful final outcome.
    /// Errors from an earlier turn must be filtered by the caller.
    static func decide(
        systemInterrupted: Bool,
        turnError: String?,
        errorMessage: String?,
        canResume: Bool,
        userStopped: Bool,
        internalBridgeInterrupted: Bool = false
    ) -> BackgroundTaskNotificationOutcome {
        let hasError = [turnError, errorMessage].contains { value in
            !(value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }
        if systemInterrupted { return .interrupted }
        if hasError { return .failed }
        if userStopped { return .userStopped }
        if canResume || internalBridgeInterrupted { return .interrupted }
        return .completed
    }

    /// Finds this turn's last assistant row. A queued user row is not a sent
    /// boundary yet; an error attached to an earlier assistant must not leak
    /// into the notification for the current message.
    static func currentTurnAssistantIndex(
        count: Int,
        isSentUser: (Int) -> Bool,
        isAssistant: (Int) -> Bool
    ) -> Int? {
        guard count > 0 else { return nil }
        let start = (0..<count).last(where: isSentUser).map { $0 + 1 } ?? 0
        guard start < count else { return nil }
        return (start..<count).last(where: isAssistant)
    }
}
