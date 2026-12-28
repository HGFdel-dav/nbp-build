import Foundation

private var failures = 0

private func check(_ label: String, _ condition: @autoclosure () -> Bool) {
    if condition() {
        print("PASS \(label)")
    } else {
        failures += 1
        fputs("FAIL \(label)\n", stderr)
    }
}

private struct Row {
    enum Role { case user, assistant, other }
    let role: Role
    let queued: Bool
}

@main
enum BackgroundTaskNotificationOutcomeTests {
    static func main() {
        typealias Outcome = BackgroundTaskNotificationOutcome
        check("ordinary end is completed", Outcome.decide(systemInterrupted: false, turnError: nil, errorMessage: nil, canResume: false, userStopped: false) == .completed)
        check("current-turn reply error is failed", Outcome.decide(systemInterrupted: false, turnError: "provider rejected", errorMessage: nil, canResume: true, userStopped: false) == .failed)
        check("turn-level error is failed", Outcome.decide(systemInterrupted: false, turnError: nil, errorMessage: "kernel unavailable", canResume: false, userStopped: false) == .failed)
        check("blank old error is not a failure", Outcome.decide(systemInterrupted: false, turnError: "  \n", errorMessage: nil, canResume: false, userStopped: false) == .completed)
        check("explicit Stop is distinct", Outcome.decide(systemInterrupted: false, turnError: nil, errorMessage: nil, canResume: true, userStopped: true) == .userStopped)
        check("error takes precedence over Stop", Outcome.decide(systemInterrupted: false, turnError: "stop raced with provider error", errorMessage: nil, canResume: true, userStopped: true) == .failed)
        check("resumable turn is paused", Outcome.decide(systemInterrupted: false, turnError: nil, errorMessage: nil, canResume: true, userStopped: false) == .interrupted)
        check("system expiry wins even before canResume is set", Outcome.decide(systemInterrupted: true, turnError: nil, errorMessage: nil, canResume: false, userStopped: false) == .interrupted)
        check("system expiry wins a transient error", Outcome.decide(systemInterrupted: true, turnError: "possibly retryable", errorMessage: nil, canResume: false, userStopped: false) == .interrupted)
        check("verified audio backing means the finite timer did not interrupt this run", Outcome.decide(systemInterrupted: false, turnError: nil, errorMessage: nil, canResume: false, userStopped: false) == .completed)
        check("resumed failure is no longer mislabeled as a system pause", Outcome.decide(systemInterrupted: false, turnError: "new failure after foreground", errorMessage: nil, canResume: false, userStopped: false) == .failed)
        check("internal bridge with no final answer is interrupted", Outcome.decide(systemInterrupted: false, turnError: nil, errorMessage: nil, canResume: false, userStopped: false, internalBridgeInterrupted: true) == .interrupted)
        check("a new assistant answer after a bridge may complete", Outcome.decide(systemInterrupted: false, turnError: nil, errorMessage: nil, canResume: false, userStopped: false, internalBridgeInterrupted: false) == .completed)

        let rows: [Row] = [
            .init(role: .user, queued: false), .init(role: .assistant, queued: false),
            .init(role: .user, queued: true), .init(role: .assistant, queued: false),
            .init(role: .user, queued: false), .init(role: .assistant, queued: false),
            .init(role: .other, queued: false)
        ]
        let index = Outcome.currentTurnAssistantIndex(
            count: rows.count,
            isSentUser: { rows[$0].role == .user && !rows[$0].queued },
            isAssistant: { rows[$0].role == .assistant }
        )
        check("queued prompt is not a sent-turn boundary", index == 5)
        let queuedOnly: [Row] = [.init(role: .user, queued: false), .init(role: .assistant, queued: false), .init(role: .user, queued: true)]
        let queuedIndex = Outcome.currentTurnAssistantIndex(
            count: queuedOnly.count,
            isSentUser: { queuedOnly[$0].role == .user && !queuedOnly[$0].queued },
            isAssistant: { queuedOnly[$0].role == .assistant }
        )
        check("queued tail still reports its current active answer", queuedIndex == 1)
        check("no assistant after the latest sent user", Outcome.currentTurnAssistantIndex(count: 1, isSentUser: { _ in true }, isAssistant: { _ in false }) == nil)

        print("checks=15 failures=\(failures)")
        if failures != 0 { exit(1) }
    }
}
