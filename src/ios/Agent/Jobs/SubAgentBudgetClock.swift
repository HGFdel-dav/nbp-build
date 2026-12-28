import Foundation

// BEGIN SubAgentBudgetClock
/// [FEAT-261028-04] A sub agent run's wall-clock budget, as a value the
/// runner ticks every 500 ms on the shared job owner.
///
/// The budget used to be a fixed number at each use site (a `Date()` compare
/// in the wait loop, one `Task.sleep(minutes)` in background mode), so nothing
/// could move it. Holding it here lets the parent extend a run, lets a
/// wait-to-background conversion keep the clock it already had (it used to
/// start a fresh full budget), and gives every platform the same rules:
///
///   - shortly before the deadline: `.warn`, once per deadline;
///   - at the deadline: `.askWrapUp` (one tool-less turn for the deliverable);
///   - 20 s into the wrap-up: `.stopTool` if the child is stuck in a tool;
///   - 90 s into the wrap-up: `.cancel`.
///
/// `extend` works up to the cancel, including inside the wrap-up grace: it
/// pulls the run back to running and arms the warning again for the new
/// deadline. Kept byte-identical in behaviour with Android's
/// `SubAgentBudgetClock` and Windows' `agents::budget::BudgetClock`.
struct SubAgentBudgetClock: Equatable {
    static let maxTotalMinutes = 60
    static let maxExtensions = 5
    static let maxExtendMinutes = 30
    static let wrapUpGrace: TimeInterval = 90
    static let wrapUpToolPatience: TimeInterval = 20
    static let warnLeadMin: TimeInterval = 15
    static let warnLeadMax: TimeInterval = 60
    static let warnLeadFraction = 0.2

    enum Action: Equatable { case none, warn, askWrapUp, stopTool, cancel }

    enum ExtendError: String, Error {
        case invalidMinutes = "invalid_minutes"
        case budgetCap = "budget_cap"
        case extensionCap = "extension_cap"
        /// [FIX-261102-13] The run was stopped for time; resume goes on from there.
        case cutOff = "cut_off"
    }

    let initialMinutes: Int
    let startedAt: Date
    private(set) var extendedMinutes = 0
    private(set) var extensions = 0
    /// Start of the stretch that ends at `deadline`: the run start, or the
    /// last extension. The warning lead is a share of it.
    private(set) var segmentStart: Date
    private(set) var deadline: Date
    /// The deadline the warning was sent for; a new deadline warns again.
    private(set) var warnedFor: Date?
    private(set) var wrapUpAskedAt: Date?
    private(set) var toolStopped = false
    /// [FIX-261102-13] The run was stopped for time; nothing can bring it back.
    private(set) var isCut = false
    /// [FIX-261102-13] Minutes the same child already had in the runs before
    /// this one: a continued run shares the total cap.
    var priorMinutes = 0

    init(minutes: Int, startedAt: Date) {
        initialMinutes = minutes
        self.startedAt = startedAt
        segmentStart = startedAt
        deadline = startedAt.addingTimeInterval(TimeInterval(minutes * 60))
    }

    var totalMinutes: Int { initialMinutes + extendedMinutes }
    var isWrappingUp: Bool { wrapUpAskedAt != nil }
    /// [FIX-261102-13] This run's budget plus the runs before it.
    var lifetimeMinutes: Int { priorMinutes + totalMinutes }

    /// [FIX-261102-13] The watcher is about to stop the run. False when an
    /// extension got in after the tick that asked for this: the run goes on.
    mutating func markCut() -> Bool {
        guard wrapUpAskedAt != nil else { return false }
        isCut = true
        return true
    }

    /// [FIX-261102-13] A tool call that comes back after the deadline is not
    /// started; an extension that has not reached the loop yet lifts this.
    static func skipsTool(wrapUpRequested: Bool, wrapUpRevoked: Bool) -> Bool {
        wrapUpRequested && !wrapUpRevoked
    }

    /// [FIX-261102-13] At `.stopTool`: the child is still waiting on a model
    /// call from before the deadline, which may think past the grace. Stop
    /// waiting. The wrap-up turn has the whole grace, and a turn already
    /// writing text runs on, as it may be the answer.
    static func cutsModelWait(_ action: Action, awaitingModel: Bool) -> Bool {
        action == .stopTool && awaitingModel
    }

    func timeLeft(now: Date) -> TimeInterval { max(0, deadline.timeIntervalSince(now)) }

    /// About a minute; a fifth of a short stretch, never under 15 s.
    static func warnLead(segment: TimeInterval) -> TimeInterval {
        min(warnLeadMax, max(warnLeadMin, segment * warnLeadFraction))
    }

    var warnLead: TimeInterval { Self.warnLead(segment: deadline.timeIntervalSince(segmentStart)) }

    mutating func tick(now: Date) -> Action {
        if let asked = wrapUpAskedAt {
            let waited = now.timeIntervalSince(asked)
            if waited >= Self.wrapUpGrace { return .cancel }
            if waited >= Self.wrapUpToolPatience, !toolStopped {
                toolStopped = true
                return .stopTool
            }
            return .none
        }
        if now >= deadline {
            wrapUpAskedAt = now
            return .askWrapUp
        }
        if warnedFor != deadline, deadline.timeIntervalSince(now) <= warnLead {
            warnedFor = deadline
            return .warn
        }
        return .none
    }

    /// Add `minutes` to the budget. Inside the wrap-up grace (deadline
    /// passed) the new stretch is counted from now, so the grace already
    /// spent is not taken out of it.
    mutating func extend(minutes: Int, now: Date) -> Result<Date, ExtendError> {
        guard !isCut else { return .failure(.cutOff) }
        guard (1...Self.maxExtendMinutes).contains(minutes) else { return .failure(.invalidMinutes) }
        guard extensions < Self.maxExtensions else { return .failure(.extensionCap) }
        guard lifetimeMinutes + minutes <= Self.maxTotalMinutes else { return .failure(.budgetCap) }
        extensions += 1
        extendedMinutes += minutes
        let base = max(deadline, now)
        segmentStart = now
        deadline = base.addingTimeInterval(TimeInterval(minutes * 60))
        wrapUpAskedAt = nil
        toolStopped = false
        return .success(deadline)
    }

    /// Minutes the parent may still add.
    var extendableMinutes: Int {
        extensions >= Self.maxExtensions ? 0 : min(Self.maxExtendMinutes, max(0, Self.maxTotalMinutes - lifetimeMinutes))
    }

    /// "45s" / "1m05s".
    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds.rounded()))
        return s >= 60 ? "\(s / 60)m\(String(format: "%02d", s % 60))s" : "\(s)s"
    }
}
// END SubAgentBudgetClock
