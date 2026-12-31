import Foundation

// [T-p0-agent-job-registry] Component B of the sub-agent / scheduled-task
// design (docs: subagent_design_v4 §8.1–8.2): the single in-process registry
// for every job that can inject a prompt into a session later — a
// `minis-scheduled` timer, a `delegate_task` helper run, a completion hook.
//
// Deliberately NOT persisted. The app being killed empties it; that is the
// documented "best effort within the session's lifetime" boundary. Anything
// that must survive a kill (Android's AlarmManager tasks, the P2 insurance
// notification) lives elsewhere and only mirrors into here at runtime.
//
// There is no `kind` field. Purpose is fully expressed by `trigger` (when it
// fires) and `target` (where it lands); "is this a helper job" is
// `target.isChildOfCurrent`, "who made it" is `origin`. A separate kind enum
// would have to be kept consistent with both and adds nothing.
//
// P0 ships the data model, lifecycle (register / start / finish / cancel),
// the loop-end observer that closes running jobs, and the `.followUpParent`
// hook wired to component A. Nothing registers a job yet — P1's
// `delegate_task` and P2's `minis-scheduled` are the producers.

/// Who created the job.
enum AgentJobOrigin: String {
    /// The model called a tool (`delegate_task`).
    case tool
    /// The sandbox CLI (`minis-scheduled`).
    case cli
    /// An App Intent.
    case shortcut
}

/// When the job fires.
enum AgentJobTrigger: Equatable {
    /// Run now (helper runs; `minis-scheduled run --id`).
    case immediate
    /// Once, after a delay from registration.
    case once(after: TimeInterval)
    /// Repeatedly, every `interval`; `count == nil` means until cancelled.
    case loop(interval: TimeInterval, count: Int?)
    /// Calendar time. iOS P2 keeps it in-process (best effort); the fields
    /// mirror Android's `ScheduledTask` so the CLI contract stays identical.
    case cron(hour: Int, minute: Int, days: Set<Int>, start: Date?, end: Date?)
    /// When another job finishes.
    case onCompletion(ofJobId: String)

    var logLabel: String {
        switch self {
        case .immediate: return "immediate"
        case .once(let after): return "once(+\(Int(after))s)"
        case .loop(let interval, let count): return "loop(\(Int(interval))s×\(count.map(String.init) ?? "∞"))"
        case .cron(let h, let m, let days, _, _): return "cron(\(h):\(String(format: "%02d", m)) days=\(days.sorted()))"
        case .onCompletion(let id): return "onCompletion(\(id.prefix(8)))"
        }
    }
}

/// Where the job's prompt lands.
enum AgentJobTarget: Equatable {
    /// A brand-new top-level session (visible in the home list).
    case new
    /// Appended as a new turn to an existing session.
    case followUp(sessionId: String)
    /// Re-run an existing session from a given user message.
    case rerun(sessionId: String, messageId: String)
    /// A hidden child session of `parentSessionId` (`parent_session_id` set).
    /// `parentToolUseId` is the `delegate_task` block that spawned it, or nil
    /// for a CLI `--target child-of-current`.
    case childOfCurrent(parentSessionId: String, parentToolUseId: String?)

    var isChildOfCurrent: Bool {
        if case .childOfCurrent = self { return true }
        return false
    }

    var parentSessionId: String? {
        if case .childOfCurrent(let parent, _) = self { return parent }
        return nil
    }

    var logLabel: String {
        switch self {
        case .new: return "new"
        case .followUp(let sid): return "followUp(\(sid.prefix(8)))"
        case .rerun(let sid, let mid): return "rerun(\(sid.prefix(8))/\(mid.prefix(8)))"
        case .childOfCurrent(let p, let t): return "childOfCurrent(\(p.prefix(8)) tool=\(t?.prefix(8) ?? "-"))"
        }
    }
}

/// What happens when the job's run finishes.
enum AgentJobThen: Equatable {
    /// Nothing — the producer is awaiting the run in-process (wait-mode
    /// `delegate_task`) or nobody cares.
    case none
    /// Inject a structured result message into the parent session through
    /// component A. `template` may contain `{{result}}`; when nil the
    /// registry builds the default header + result body.
    case followUpParent(template: String?)
}

enum AgentJobState: String {
    case pending, running, done, cancelled, failed
    /// The wall-clock budget elapsed and the run was cut short.
    case timeout
}

enum AgentJobTerminationReason: String {
    case unknown, completed, budgetExceeded, parentStopped, userCancelled, failed
}

/// One registered job. A class so the registry can hand out a stable
/// reference while fields mutate; all access is main-actor.
@MainActor
final class AgentJob: Identifiable {
    let id: String
    let label: String?
    let origin: AgentJobOrigin
    let trigger: AgentJobTrigger
    let target: AgentJobTarget
    /// The prompt text for prompt-carrying targets (nil for `.rerun`).
    let prompt: String?
    /// Mutable: a wait-mode helper converts to `.followUpParent` when the
    /// user sends a follow-up while it is still running.
    var then: AgentJobThen
    /// User-facing title (helper `tool_title`, scheduled `--label`); shows on
    /// the capsule and in the completion header.
    let title: String

    private(set) var state: AgentJobState = .pending
    private(set) var firedCount = 0
    /// Remaining fires for `.loop(count:)`; nil = unbounded / not a loop.
    var remaining: Int?
    /// The Swift task driving the trigger (timer sleep) or awaiting the run.
    var task: Task<Void, Never>?
    /// Identifier of the insurance notification (P2), for cancellation.
    var notifId: String?
    /// The session the run executes in once known (the child session for
    /// `.childOfCurrent`, the target session otherwise).
    var runSessionId: String?
    /// Which model tier actually ran (helper jobs).
    /// [T-sub-agents-v1] "pinned" or "inherited" — where this job's model came
    /// from. Replaces the old primary/sub tier, which no longer exists.
    var modelOrigin: String?
    /// [T-sub-agents-v1] Display name of the sub agent definition this job runs
    /// under. Snapshotted at start; a later rename or delete does not rewrite it.
    var subAgentName: String?
    /// [T-sub-agents-steer] Course corrections that were queued but never read,
    /// because the run ended first. Reported back so the parent knows its steer
    /// did not shape this result.
    var missedSteers: [String] = []
    /// [T-sub-agents-resume] True when this job is a resumed run of a sub agent
    /// that was interrupted. Reported in the result so the parent model knows
    /// the run was not continuous — its tool context was lost midway, and the
    /// elapsed/turn counts below cover only the resumed part.
    var wasResumed = false
    var isContinuation = false
    var keepParentAnswer = false
    /// [T-agent-model-identity] tier / resolved / effective model of a child
    /// job. Seeded by the producer at start, merged with the child's live
    /// `lastEffectiveModel` while it runs and once more at finish.
    var modelIdentity: HelperModelIdentity?
    // [T-p2-minis-scheduled] Scheduler state.
    /// `minis-scheduled disable`: an armed job that must not fire.
    var isEnabled = true
    /// Next planned fire for timer triggers; nil for event triggers.
    var nextFireAt: Date?
    /// `--model <entry_id>` override for `.new` targets.
    var modelEntryId: String?
    /// [T-scheduled-session-ownership] The conversation this job was CREATED
    /// from — distinct from `target.parentSessionId`, which only exists for
    /// `.childOfCurrent` and means "the parent of the child session".
    ///
    /// Without it a job is unreachable from the session that made it: a
    /// `--target follow-up --session X` loop created in X is not
    /// `isChildOfCurrent`, so `hasActiveChildren(parent:)` and
    /// `cancelAll(parent:)` both miss it entirely — X's Stop button could not
    /// stop a timer X had started, and no surface could report that X still
    /// had one planned.
    var creatorSessionId: String?
    /// [T-scheduled-thinking-level] `--thinking off|low|medium|high|xhigh`.
    ///
    /// nil = don't touch the session's level: a `.followUp` / `.rerun` job keeps
    /// whatever the conversation it lands in already uses, and a `.new` session
    /// keeps whatever its group default gives it. Only an explicit flag
    /// overrides, so every existing job behaves exactly as before.
    var thinkingLevel: ThinkingLevel?
    /// Preset tool call attached by `minis-scheduled`; nil preserves legacy jobs.
    var presetToolCall: ScheduledPresetToolCall?
    /// Producer hook run by `finish` before `then` (background helpers use
    /// it to write the final JSON into the parent's tool block).
    var completionHook: ((AgentJob) -> Void)?
    // [T-p2-progress-report] Mid-run progress reports to the parent model.
    /// "none" | "frequent" (every 15s when something changed) | "moderate" (every 60s).
    var progressLevel: String = "none"
    /// The reporter task; cancelled with the job.
    var progressTask: Task<Void, Never>?
    /// The queued (not yet consumed) progress prompt in the parent, so a
    /// newer report replaces it instead of stacking up while the parent is busy.
    var pendingProgressPromptId: UUID?
    /// Signature of the last report sent (frequent mode skips unchanged ones).
    var lastProgressSignature: String?
    /// "Tools · turns · tokens" line maintained by the producer; appended to
    /// progress reports and to the completion header.
    var summaryLine: String?
    /// Session the most recent fire landed in / last fire outcome.
    private(set) var lastFireOk: Bool?
    let createdAt: Date
    private(set) var startedAt: Date?
    private(set) var finishedAt: Date?
    /// Final result text (last assistant message), filled by `finish`.
    private(set) var resultText: String?
    /// One monotonic run clock shared by wait and background watchers.
    var budgetClock: SubAgentBudgetClock?
    var terminationReason: AgentJobTerminationReason = .unknown
    /// One owner claims terminal publication. A wait-mode loop, its registered
    /// loop-end observer and the background watcher can finish almost together.
    var finishClaimed = false

    fileprivate init(id: String, label: String?, title: String, origin: AgentJobOrigin,
                     trigger: AgentJobTrigger, target: AgentJobTarget, prompt: String?, then: AgentJobThen,
                     createdAt: Date = Date()) {
        self.createdAt = createdAt
        self.id = id
        self.label = label
        self.title = title
        self.origin = origin
        self.trigger = trigger
        self.target = target
        self.prompt = prompt
        self.then = then
        if case .loop(_, let count) = trigger { self.remaining = count }
    }

    fileprivate func restoreCounters(firedCount: Int, lastFireOk: Bool?) {
        self.firedCount = firedCount
        self.lastFireOk = lastFireOk
    }

    fileprivate func markRunning(sessionId: String?) {
        state = .running
        startedAt = startedAt ?? Date()
        firedCount += 1
        if let sessionId { runSessionId = sessionId }
        if let r = remaining { remaining = max(0, r - 1) }
        appendFireLog(sessionId: sessionId, ok: nil)
    }

    /// One bounded in-memory row per fire. Persisted scheduled envelopes are
    /// merged by the detail page; this log preserves rerun/failed/child fires
    /// that have no envelope row to query from ChatStore.
    struct FireLogEntry: Equatable {
        let index: Int
        let at: Date
        let sessionId: String?
        /// nil means the child run has started but has no final outcome yet.
        let ok: Bool?
    }
    private(set) var fireLog: [FireLogEntry] = []
    static let fireLogLimit = 500

    private func appendFireLog(sessionId: String?, ok: Bool?) {
        fireLog.append(FireLogEntry(index: firedCount, at: Date(), sessionId: sessionId, ok: ok))
        if fireLog.count > Self.fireLogLimit {
            fireLog.removeFirst(fireLog.count - Self.fireLogLimit)
        }
    }

    fileprivate func recordFire(sessionId: String?, ok: Bool) {
        firedCount += 1
        lastFireOk = ok
        if let sessionId { runSessionId = sessionId }
        if let r = remaining { remaining = max(0, r - 1) }
        startedAt = startedAt ?? Date()
        appendFireLog(sessionId: sessionId, ok: ok)
    }

    fileprivate func markFinished(_ final: AgentJobState, result: String?) {
        state = final
        finishedAt = Date()
        resultText = result
        // Child-target scheduled fires enter through markRunning, before their
        // child finishes. Resolve that pending in-memory history row exactly
        // once so the detail page can show the actual outcome.
        if let index = fireLog.lastIndex(where: { $0.ok == nil }) {
            let previous = fireLog[index]
            fireLog[index] = FireLogEntry(index: previous.index, at: previous.at,
                                          sessionId: runSessionId ?? previous.sessionId,
                                          ok: final == .done)
            lastFireOk = final == .done
        }
        task?.cancel()
        task = nil
        progressTask?.cancel()
        progressTask = nil
    }

    /// [T-sub-agents-busy] Running far past any budget it could have been
    /// given. Used only to stop a wedged job from pinning the composer to
    /// Stop; see `AgentJobRegistry.stuckAfter`.
    var looksStuck: Bool {
        guard state == .running || state == .pending else { return false }
        return Date().timeIntervalSince(startedAt ?? createdAt) > AgentJobRegistry.stuckAfter
    }

    var elapsed: TimeInterval? {
        guard let s = startedAt else { return nil }
        return (finishedAt ?? Date()).timeIntervalSince(s)
    }

    /// [T-log-noise-privacy] Identity and shape, never the title. A job's
    /// title is the user's own task text ("调研 2021 年苹果发布会及销售情况"),
    /// and it appeared on every REGISTER / RUNNING / FINISH / CANCEL line —
    /// which sub agents multiplied, since a fan-out registers one job per
    /// delegation. The id is what correlates lines; the prose was never what
    /// anyone read a log for.
    var logLabel: String {
        "job \(id.prefix(8)) origin=\(origin.rawValue) trigger=\(trigger.logLabel) target=\(target.logLabel) state=\(state.rawValue)"
    }
}

@MainActor
final class AgentJobRegistry: ObservableObject {
    static let shared = AgentJobRegistry()

    /// Per-parent cap on concurrently running child-session jobs (design §4.3).
    /// Helpers do not take `SessionConcurrencyManager` slots — a parent that
    /// is awaiting its helper holds one, so routing helpers through the same
    /// pool of 5 could deadlock every parent behind its own children.
    static let maxConcurrentChildJobs = 3

    /// [T-sub-agents-queue] Delegations that arrived while all slots were busy.
    ///
    /// They are NOT rejected and they do NOT block the calling tool: the tool
    /// returns `status: queued` immediately (a turn cannot finish until every
    /// tool call in it returns, so suspending one would freeze the whole
    /// conversation — and the results of the sub agents that DID start could
    /// not reach the model either). When a slot frees, `finish()` starts the
    /// next one and it reports back through the same callback as any other
    /// background run, so the model never has to remember to re-delegate.
    ///
    /// Stored as the original tool arguments rather than a half-built job: the
    /// wait can be long, and re-running the whole entry point re-resolves the
    /// sub agent definition, the model group and every limit against the state
    /// that is true when it actually starts.
    struct QueuedDelegation {
        let parentSessionId: String
        let args: [String: Any]
        let toolUseId: String
        let queuedAt = Date()
    }

    private(set) var queuedDelegations: [QueuedDelegation] = []

    // Keep the gap between dequeue and markRunning accounted for. Tool IDs
    // can repeat across conversations; stop followed by retry uses a new token.
    struct ChildStart: Equatable {
        let parent: String
        let tool: String
        let id = UUID()
    }
    private var starts: [UUID: ChildStart] = [:]

    func hasSlot(parent: String) -> Bool {
        let held = starts.values.filter { $0.parent == parent }.count
        return runningCount(parent: parent) + held < Self.maxConcurrentChildJobs
    }
    func runningCount(parent: String) -> Int {
        jobs.values.filter { $0.target.parentSessionId == parent && $0.state == .running }.count
    }
    func holds(_ slot: ChildStart) -> Bool { starts[slot.id] == slot }
    func starting(parent: String, tool: String) -> Bool {
        starts.values.contains { $0.parent == parent && $0.tool == tool }
    }
    func reserve(parent: String, tool: String) -> ChildStart? {
        guard hasSlot(parent: parent), !starting(parent: parent, tool: tool) else { return nil }
        let slot = ChildStart(parent: parent, tool: tool)
        starts[slot.id] = slot
        return slot
    }
    func release(_ slot: ChildStart) {
        guard starts.removeValue(forKey: slot.id) != nil else { return }
        drainQueuedDelegations()
    }

    /// [T-sub-agents-queue-orphan] Is this tool call still in the queue?
    ///
    /// The queue lives only in memory, so after a restart a block persisted as
    /// `status: queued` has nothing behind it — the delegation it represents
    /// can never start. The UI asks this to tell a live wait from that
    /// orphaned state, the same way a `running` block is checked against the
    /// job list.
    func isQueued(toolUseId: String, parent: String? = nil) -> Bool {
        queuedDelegations.contains { $0.toolUseId == toolUseId && (parent == nil || $0.parentSessionId == parent) }
    }

    /// How many are waiting for a slot in `parent`.
    func queuedCount(parent parentSessionId: String) -> Int {
        queuedDelegations.filter { $0.parentSessionId == parentSessionId }.count
    }

    /// Cap on the backlog, so a model that fires off a dozen delegations in one
    /// turn cannot leave a queue that outlives the user's interest in it.
    ///
    /// With `maxConcurrentChildJobs` at 3, this puts the ceiling on how many
    /// delegations can be pending at one instant at 13. Past that a delegation
    /// is REFUSED rather than queued, and the refusal says so explicitly so
    /// the model re-delegates later instead of assuming it was accepted.
    static let maxQueuedDelegations = 10

    func enqueueDelegation(_ item: QueuedDelegation) -> Bool {
        guard !starting(parent: item.parentSessionId, tool: item.toolUseId),
              !queuedDelegations.contains(where: { $0.parentSessionId == item.parentSessionId && $0.toolUseId == item.toolUseId }),
              queuedCount(parent: item.parentSessionId) < Self.maxQueuedDelegations else {
            logger.warning("[Jobs] delegation queue full (\(Self.maxQueuedDelegations)) — refusing \(item.toolUseId.prefix(12))")
            return false
        }
        queuedDelegations.append(item)
        logger.info("[Jobs] QUEUED delegation tool=\(item.toolUseId.prefix(12)) depth=\(self.queuedDelegations.count)")
        return true
    }

    /// Drop anything queued for `parentSessionId` (session deleted, user stop).
    func dropQueuedDelegations(parent parentSessionId: String, reason: String) {
        starts = starts.filter { $0.value.parent != parentSessionId }
        let before = queuedDelegations.count
        queuedDelegations.removeAll { $0.parentSessionId == parentSessionId }
        if before != queuedDelegations.count {
            logger.info("[Jobs] dropped \(before - self.queuedDelegations.count) queued delegation(s) for \(parentSessionId.prefix(8)) — \(reason)")
        }
    }

    @Published private(set) var jobs: [String: AgentJob] = [:]
    /// runSessionId → jobId, for closing jobs from the loop-end notification.
    private var jobBySession: [String: String] = [:]
    private var loopEndObserver: Any?
    private var activityObserver: Any?

    private init() {
        // Every AIChatViewModel posts this when a loop finishes on a vm that
        // is not the one on screen — which is exactly every headless run.
        loopEndObserver = NotificationCenter.default.addObserver(
            forName: .sessionAgentLoopDidEnd, object: nil, queue: .main
        ) { [weak self] note in
            guard let sid = note.object as? String else { return }
            Task { @MainActor [weak self] in self?.sessionLoopDidEnd(sid) }
        }
        // [T-sub-agents-queue] Safety net on a signal that is NOT part of the
        // ending path. `sessionDidUpdate` fires whenever any session's rows
        // change — including each running sub agent's own writes — so if a
        // slot was freed without `finish()` running, the next thing any
        // sibling does recovers the queue. Deliberately not the loop-end
        // notification above: that is the same path as `finish()`, so it
        // could not cover a job that never reached it. `drainIfStalled`
        // returns immediately unless a slot is free AND work is waiting.
        activityObserver = NotificationCenter.default.addObserver(
            forName: .sessionDidUpdate, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.drainIfStalled() }
        }
    }

    // MARK: - Register / query

    @discardableResult
    func register(title: String,
                  label: String? = nil,
                  origin: AgentJobOrigin,
                  trigger: AgentJobTrigger,
                  target: AgentJobTarget,
                  prompt: String?,
                  then: AgentJobThen? = nil) -> AgentJob {
        // childOfCurrent defaults to reporting back to the parent — a hidden
        // child whose result goes nowhere has no entry point (design §8.1).
        let resolvedThen: AgentJobThen = then ?? (target.isChildOfCurrent ? .followUpParent(template: nil) : .none)
        let job = AgentJob(id: UUID().uuidString, label: label, title: title, origin: origin,
                           trigger: trigger, target: target, prompt: prompt, then: resolvedThen)
        jobs[job.id] = job
        logger.info("[Jobs] REGISTER \(job.logLabel) then=\(String(describing: resolvedThen))")
        return job
    }

    func restoreScheduled(_ r: ScheduledJobRecord, firedCount: Int, remaining: Int?) -> AgentJob? {
        guard jobs[r.id] == nil, let trigger = r.trigger.agentTrigger else { return nil }
        let then: AgentJobThen = r.followsUpParent ? .followUpParent(template: r.thenTemplate) : .none
        let job = AgentJob(id: r.id, label: r.label, title: r.title,
                           origin: AgentJobOrigin(rawValue: r.origin) ?? .cli,
                           trigger: trigger, target: r.target.agentTarget, prompt: r.prompt, then: then,
                           createdAt: r.createdAt)
        job.remaining = remaining
        job.restoreCounters(firedCount: firedCount, lastFireOk: r.lastFireOk)
        job.modelEntryId = r.modelEntryId
        job.thinkingLevel = r.thinkingLevel.flatMap(ThinkingLevel.init(rawValue:))
        job.presetToolCall = r.presetToolCall
        job.creatorSessionId = r.creatorSessionId
        job.isEnabled = r.isEnabled
        jobs[job.id] = job
        logger.info("[Jobs] RESTORE \(job.logLabel) fired=\(firedCount) remaining=\(remaining.map(String.init) ?? "∞") enabled=\(r.isEnabled)")
        return job
    }

    func job(id: String) -> AgentJob? { jobs[id] }

    func job(label: String) -> AgentJob? {
        jobs.values
            .filter { $0.label == label && ($0.state == .pending || $0.state == .running) }
            .sorted { $0.createdAt > $1.createdAt }
            .first
    }

    /// A timer fired (schedule jobs): bump counters without changing state.
    func recordFire(_ jobId: String, sessionId: String?, ok: Bool) {
        guard let job = jobs[jobId] else { return }
        job.recordFire(sessionId: sessionId, ok: ok)
        logger.info("[Jobs] FIRED \(job.logLabel) session=\(sessionId?.prefix(8) ?? "nil") ok=\(ok) fired=\(job.firedCount) remaining=\(job.remaining.map(String.init) ?? "∞")")
    }

    /// `minis-scheduled enable|disable` — re-arms or disarms the trigger.
    func setEnabled(jobId: String, enabled: Bool) {
        guard let job = jobs[jobId] else { return }
        job.isEnabled = enabled
        defer { ScheduledJobStore.shared.saveNow() }
        if enabled {
            ScheduledJobRunner.arm(job)
        } else {
            job.task?.cancel()
            job.task = nil
            job.nextFireAt = nil
            JobInsuranceNotification.cancel(jobId: jobId)
        }
        logger.info("[Jobs] \(enabled ? "ENABLE" : "DISABLE") \(job.logLabel)")
    }

    /// Drop a job entirely (after cancel).
    func remove(jobId: String) {
        jobs[jobId]?.task?.cancel()
        jobs[jobId] = nil
        ScheduledJobStore.shared.saveNow()
        JobInsuranceNotification.cancel(jobId: jobId)
    }

    /// CLI / RPC projection of a job — field names match Android's
    /// `taskJson` where the concept exists there.
    func jobDict(_ job: AgentJob) -> [String: Any] {
        var d: [String: Any] = [
            "id": job.id,
            "label": job.label ?? NSNull(),
            "title": job.title,
            "origin": job.origin.rawValue,
            "trigger": job.trigger.logLabel,
            "target": job.target.logLabel,
            "state": job.state.rawValue,
            "enabled": job.isEnabled,
            "firedCount": job.firedCount,
            "remaining": job.remaining ?? NSNull(),
            "createdAt": ScheduledJobRunner.iso(job.createdAt),
        ]
        if let n = job.nextFireAt { d["nextFireAt"] = ScheduledJobRunner.iso(n) }
        if let s = job.runSessionId { d["sessionId"] = s }
        if let p = job.target.parentSessionId { d["parentSessionId"] = p }
        if let t = job.modelOrigin { d["modelOrigin"] = t }
        // [T-scheduled-thinking-level] Only when set, so `list` output for an
        // existing job is unchanged.
        if let lvl = job.thinkingLevel { d["thinking"] = lvl.rawValue }
        // [T-scheduled-session-ownership] So `list` shows which conversation
        // owns a timer, and the model can tell its own from another chat's.
        if let c = job.creatorSessionId { d["creatorSessionId"] = c }
        if let id = job.modelIdentity { d["modelIdentity"] = id.payload() }
        if let ok = job.lastFireOk { d["lastFireOk"] = ok }
        if let p = job.prompt { d["prompt"] = String(p.prefix(200)) }
        if let preset = job.presetToolCall { d["prefillTool"] = preset.summary }
        return d
    }

    /// Every job, newest first.
    func list() -> [AgentJob] {
        jobs.values.sorted { $0.createdAt > $1.createdAt }
    }

    /// Running/pending child-session jobs of `parent` — the capsule's data.
    func activeChildren(parent parentSessionId: String) -> [AgentJob] {
        jobs.values.filter {
            $0.target.parentSessionId == parentSessionId && ($0.state == .running || $0.state == .pending)
        }.sorted { $0.createdAt < $1.createdAt }
    }

    /// [T-sub-agents-busy] True while `parent` still has a sub agent working.
    ///
    /// The conversation is not finished just because its own loop stopped: a
    /// background delegation keeps running and will post its result back as a
    /// new turn. The composer uses this so the button stays "stop", and the
    /// user is not shown an idle chat that is about to speak again.
    /// [T-sidebar-subagent-running] Every parent with work still in flight, in
    /// one pass — for the sidebar's folder aggregation, which asks about a
    /// whole list rather than one session at a time.
    var parentsWithActiveChildren: Set<String> {
        var out = Set(queuedDelegations.map(\.parentSessionId))
        out.formUnion(starts.values.map(\.parent))
        for job in jobs.values where job.state == .running || job.state == .pending {
            guard !job.looksStuck, let parent = job.target.parentSessionId else { continue }
            out.insert(parent)
        }
        return out
    }

    func hasActiveChildren(parent parentSessionId: String) -> Bool {
        // [T-sub-agents-queue] A queued delegation counts: it will start on its
        // own, so the conversation is not finished.
        if queuedCount(parent: parentSessionId) > 0 || starts.values.contains(where: { $0.parent == parentSessionId }) { return true }
        return jobs.values.contains {
            $0.target.parentSessionId == parentSessionId
                && ($0.state == .running || $0.state == .pending)
                && !$0.looksStuck
        }
    }

    /// Belt and braces for the composer: a job that has outlived the largest
    /// budget any delegation can ask for, plus the wrap-up grace and a wide
    /// margin, is treated as no longer active for UI purposes.
    ///
    /// Every path that ends a run calls `finish()` — the background watcher on
    /// its own Task, the loop-end observer, cancel, session delete — and the
    /// registry is in-memory so a kill empties it. This exists only so that a
    /// bug in one of those can never leave the user with a composer stuck on
    /// Stop and no way to send a message. It does not change the job's state,
    /// so `status` still reports the truth.
    static let stuckAfter: TimeInterval =
        TimeInterval(AIChatViewModel.helperMaxMinutes * 60) + AIChatViewModel.helperWrapUpGraceSeconds + 300

    var runningChildJobCount: Int {
        jobs.values.filter { $0.target.isChildOfCurrent && $0.state == .running }.count
    }



    // MARK: - Lifecycle

    /// The producer has started the run (loop launched in `sessionId`).
    func markRunning(_ jobId: String, sessionId: String?) {
        guard let job = jobs[jobId] else { return }
        job.markRunning(sessionId: sessionId)
        if let sid = sessionId { jobBySession[sid] = jobId }
        logger.info("[Jobs] RUNNING \(job.logLabel) session=\(sessionId?.prefix(8) ?? "nil") fired=\(job.firedCount)")
    }

    /// Close a job with its final state. Runs `then` for successful
    /// completions, fires any `.onCompletion(ofJobId:)` dependents, and drops
    /// the session mapping. Idempotent.
    func startBudget(jobId: String, minutes: Int, startedAt: Date, priorMinutes: Int = 0) -> Bool {
        guard (0...59).contains(priorMinutes), minutes <= SubAgentBudgetClock.maxTotalMinutes - priorMinutes else { return false }
        guard let job = jobs[jobId], job.state == .running, (1...60).contains(minutes) else { return false }
        guard job.budgetClock == nil else { return false }
        job.budgetClock = SubAgentBudgetClock(minutes: minutes, startedAt: startedAt)
        job.budgetClock?.priorMinutes = priorMinutes
        HelperRunLedger.shared.begin(job)
        return true
    }

    func tickBudget(jobId: String, now: Date = Date()) -> SubAgentBudgetClock.Action {
        guard let job = jobs[jobId], job.state == .running, var clock = job.budgetClock else { return .none }
        let action = clock.tick(now: now)
        if action == .cancel {
            _ = clock.markCut()
            job.terminationReason = .budgetExceeded
        }
        job.budgetClock = clock
        return action
    }

    func markBudgetCut(jobId: String) -> Bool {
        guard let job = jobs[jobId], job.state == .running, var clock = job.budgetClock else { return false }
        if !clock.isCut && !clock.markCut() { return false }
        job.budgetClock = clock
        job.terminationReason = .budgetExceeded
        return true
    }

    func extendBudget(jobId: String, minutes: Int, now: Date = Date()) -> Result<Date, SubAgentBudgetClock.ExtendError> {
        guard let job = jobs[jobId], job.state == .running, var clock = job.budgetClock else { return .failure(.cutOff) }
        let result = clock.extend(minutes: minutes, now: now)
        job.budgetClock = clock
        if case .success = result { HelperRunLedger.shared.update(job) }
        return result
    }

    func finish(_ jobId: String, state requested: AgentJobState, result: String?,
                keepIfChildRunning: Bool = false) {
        guard let job = jobs[jobId], job.state == .running || job.state == .pending else { return }
        guard !job.finishClaimed else {
            logger.info("[Jobs] FINISH raced with current owner — ignored duplicate for \(job.id.prefix(8))")
            return
        }
        // A timer whose last fire spawned a child that is still running must
        // stay open: the child's loop end closes it (and runs `then`).
        if keepIfChildRunning, job.state == .running, let sid = job.runSessionId,
           ViewModelCache.shared.get(for: sid)?.isProcessing == true {
            logger.info("[Jobs] finish deferred — child \(sid.prefix(8)) still running for \(job.id.prefix(8))")
            return
        }
        job.finishClaimed = true
        // Normalize all producers before publishing or releasing any resource.
        let final: AgentJobState
        if job.budgetClock?.isCut == true || job.terminationReason == .budgetExceeded {
            job.terminationReason = .budgetExceeded
            final = .timeout
        } else if job.budgetClock != nil, let sid = job.runSessionId,
                  let child = ViewModelCache.shared.get(for: sid), child.helperConfig?.jobId == job.id {
            if job.terminationReason == .parentStopped { final = .cancelled }
            else if child.userDidCancel || job.terminationReason == .userCancelled {
                job.terminationReason = .userCancelled
                final = .cancelled
            } else if child.errorMessage != nil && requested == .done {
                job.terminationReason = .failed
                final = .failed
            } else { final = requested }
        } else { final = requested }
        // [T-sub-agents-steer] A steer the child never reached (it finished
        // first) has to be reported, not dropped: the parent was told "queued"
        // and would otherwise assume its correction was applied to this result.
        if let sid = job.runSessionId, let child = ViewModelCache.shared.get(for: sid),
           !child.pendingSteerMessages.isEmpty {
            let missed = child.pendingSteerMessages
            child.pendingSteerMessages.removeAll()
            job.missedSteers = missed
            logger.info("[Jobs] \(job.id.prefix(8)) finished with \(missed.count) unconsumed steer(s)")
        }
        // [T-perf-cpu-probe] One sample per run, at the single point every
        // outcome passes through (completed / failed / cancelled). Folded into
        // an in-memory bucket; PerfProbe emits one summary line per agent per
        // minute rather than a line per run.
        PerfProbe.subAgentEnd(job: job.id, agent: job.subAgentName,
                              outcome: final.rawValue, started: job.startedAt)
        if job.terminationReason == .unknown {
            switch final {
            case .done: job.terminationReason = .completed
            case .failed: job.terminationReason = .failed
            case .cancelled: job.terminationReason = .parentStopped
            case .timeout: job.terminationReason = .budgetExceeded
            case .pending, .running: break
            }
        }
        job.markFinished(final, result: result)
        HelperRunLedger.shared.update(job, finished: true)
        if job.origin != .tool { ScheduledJobStore.shared.saveNow() }
        // [T-agent-model-identity] Last chance to read what the child really
        // ran on before the callback / completion hook serialise it.
        if let sid = job.runSessionId, let vm = ViewModelCache.shared.get(for: sid) {
            job.modelIdentity?.merge(vm.lastEffectiveModel)
        }
        if let sid = job.runSessionId { jobBySession[sid] = nil }
        JobInsuranceNotification.cancel(jobId: jobId)
        logger.info("[Jobs] FINISH \(job.logLabel) elapsed=\(Int(job.elapsed ?? 0))s result=\(result?.count ?? 0)ch")
        // [T-browser-agent-isolation] Give the agent's browser tabs back to
        // the shared pool the moment its job ends, whatever produced it
        // (delegate_task wait/background, minis-scheduled child-of-current).
        if job.target.isChildOfCurrent, let sid = job.runSessionId,
           let vm = ViewModelCache.shared.get(for: sid) {
            vm.browserTabPool.releaseTabs(owner: sid)
        }
        job.completionHook?(job)
        job.completionHook = nil
        // Every terminal state reports back — a parent that delegated in the
        // background must learn about a cancel / timeout / failure just as it
        // learns about success (the header carries `status`).
        runThen(for: job)
        // ONE notification per finish (the Android review caught the old
        // double post): `state` always, plus the ids of any `.onCompletion`
        // jobs this one arms, so an observer keyed on `object == jobId`
        // sees exactly one event.
        let dependents = jobs.values.filter { dep in
            guard dep.state == .pending, case .onCompletion(let of) = dep.trigger else { return false }
            return of == jobId
        }.map(\.id)
        if !dependents.isEmpty {
            logger.info("[Jobs] onCompletion dependents \(dependents.map { $0.prefix(8) }) armed by \(jobId.prefix(8)) — producer runs them")
        }
        NotificationCenter.default.post(name: .agentJobDidFinish, object: jobId,
                                        userInfo: ["state": final.rawValue, "dependentJobIds": dependents])
        // [T-sub-agents-queue] A slot just freed — start whatever was waiting.
        drainQueuedDelegations()
        // Terminal jobs stay listable until the parent is gone; a loop job
        // with fires left is re-armed by its producer, not here.
    }

    /// [T-sub-agents-queue] Start queued delegations while slots are free.
    ///
    /// Re-enters `executeDelegateTask` on the PARENT's view model with the
    /// original arguments, so a queued run is identical to one the model just
    /// made: same limits, same sub agent resolution, same block, and the same
    /// completion callback. `wait` is forced off — the tool call that queued it
    /// has long since returned, so there is nobody left to block.
    /// [T-sub-agents-queue] Periodic safety net for the drain.
    ///
    /// The queue normally moves on `finish()`, which every ending path calls.
    /// This exists for the case where one of them does not: a job killed
    /// off-path, a watcher that threw, anything that leaves a slot free with
    /// work still waiting. Without it the queue starves silently and forever,
    /// because nothing else ever re-checks. Cheap enough to call often — it
    /// returns immediately unless there is both a free slot and something
    /// queued.
    func drainIfStalled() {
        guard queuedDelegations.contains(where: { hasSlot(parent: $0.parentSessionId) }) else { return }
        drainQueuedDelegations()
    }

    func drainQueuedDelegations() {
        guard !queuedDelegations.isEmpty else { return }
        // Scan the whole queue: a full conversation must not block another.
        var waiting: [QueuedDelegation] = []
        var ready: [(QueuedDelegation, AIChatViewModel, ChildStart)] = []
        for item in queuedDelegations {
            let sid = item.parentSessionId
            guard hasSlot(parent: sid) else { waiting.append(item); continue }
            guard let parent = ViewModelCache.shared.get(for: sid),
                  let slot = reserve(parent: sid, tool: item.toolUseId) else { continue }
            ready.append((item, parent, slot))
        }
        queuedDelegations = waiting
        for (item, parent, slot) in ready {
            Task { @MainActor in
                defer { self.release(slot) }
                guard await ChatStore.shared.sessionExists(id: slot.parent), self.holds(slot),
                      parent.sessionId == slot.parent, !parent.delegationResultsAreMuted else { return }
                var args = item.args
                args["wait"] = false
                _ = await parent.executeDelegateTaskQueued(args: args, toolUseId: item.toolUseId, slot: slot)
            }
        }
    }

    /// Cancel one job (by id) — cancels its task and, for a running child
    /// session, the child's loop.
    /// - `silent`: skip the parent callback. Cancelling normally still reports
    ///   back, because a background delegation the model is waiting on must
    ///   learn it was cancelled. But when the USER pressed Stop, that callback
    ///   is the thing being stopped: it wakes the parent, which reads
    ///   "cancelled" as a failed sub-task and delegates it again — the user
    ///   watched three agents go grey and a fresh one start on its own, having
    ///   touched nothing. Stop means the conversation goes quiet.
    func cancel(jobId: String, reason: String, silent: Bool = false) {
        guard let job = jobs[jobId], job.state == .running || job.state == .pending else { return }
        if job.terminationReason == .unknown { job.terminationReason = .parentStopped }
        logger.info("[Jobs] CANCEL \(job.logLabel) reason=\(reason)\(silent ? " (silent)" : "")")
        if job.state == .running, let sid = job.runSessionId,
           let vm = ViewModelCache.shared.get(for: sid), vm.isProcessing {
            vm.cancel(userInitiated: false)
        }
        // Drop the follow-up before finishing: `finish` runs `then`, so the
        // callback has to be gone by the time it does.
        if silent { job.then = AgentJobThen.none }
        finish(jobId, state: .cancelled, result: nil)
    }

    // MARK: - Scheduled jobs owned by a session

    /// [T-scheduled-session-ownership] Scheduled jobs created from `sessionId`
    /// that will still fire again.
    ///
    /// "Still live" is `state == .pending || .running`. A loop / cron job sits
    /// at `.pending` BETWEEN fires: the scheduled path reports each firing
    /// through `recordFire`, which bumps counters and never touches `state`
    /// (only `markRunning`, used by helper runs, moves it to `.running`).
    /// `finish` — the terminal transition — is called only when the count is
    /// exhausted, the cron window closes, or someone cancels. So a job that is
    /// merely waiting for its next fire is correctly still listed here.
    ///
    /// `.immediate` is excluded: it is a one-shot `run --id` that is either
    /// happening now or already over, and offering to "cancel a planned task"
    /// for it would be misleading.
    func liveScheduledJobs(createdBy sessionId: String) -> [AgentJob] {
        jobs.values.filter {
            $0.creatorSessionId == sessionId
                && $0.trigger != .immediate
                && ($0.state == .pending || $0.state == .running)
                && $0.isEnabled
        }.sorted { $0.createdAt < $1.createdAt }
    }

    func hasLiveScheduledJobs(createdBy sessionId: String) -> Bool {
        !liveScheduledJobs(createdBy: sessionId).isEmpty
    }

    /// [T-scheduled-bka-keepalive] Sessions that own a timer still due to fire.
    ///
    /// A conversation that armed a scheduled job is NOT finished when its turn
    /// ends — it is waiting to be woken. `SessionActivityTracker.activeSessions`
    /// cannot express that: it means "streaming or running tools right now" and
    /// clears the moment the turn completes, which is exactly when a scheduled
    /// job starts waiting.
    ///
    /// BackgroundKeepAliveManager unions this with the tracker's set so such a
    /// conversation keeps its background allowance. Without it the app is free
    /// to be suspended, and since firing is driven by an in-process
    /// `Task`/sleep (ScheduledJobRunner), a suspended process simply never
    /// fires the timer.
    var sessionsAwaitingScheduledFire: Set<String> {
        var out: Set<String> = []
        for job in jobs.values
        where job.trigger != .immediate
            && (job.state == .pending || job.state == .running)
            && job.isEnabled {
            if let sid = job.creatorSessionId { out.insert(sid) }
        }
        return out
    }

    /// [T-scheduled-cancel-from-card] Is this specific job a timer that will
    /// still fire? Used by the callback card to decide whether to offer Cancel.
    func isLiveScheduled(jobId: String) -> Bool {
        guard let job = jobs[jobId] else { return false }
        return job.trigger != .immediate
            && (job.state == .pending || job.state == .running)
            && job.isEnabled
    }

    /// Cancel every still-live scheduled job this session created.
    ///
    /// Deliberately NOT silent: the user pressed Stop, so the model should see
    /// that its timer was cancelled rather than silently stop hearing from it
    /// (`silent` exists for the opposite case — tearing a job down without
    /// disturbing a conversation).
    @discardableResult
    func cancelScheduled(createdBy sessionId: String, reason: String) -> Int {
        let live = liveScheduledJobs(createdBy: sessionId)
        for job in live { cancel(jobId: job.id, reason: reason, silent: false) }
        if !live.isEmpty {
            logger.info("[Jobs] cancelled \(live.count) scheduled job(s) created by \(sessionId.prefix(8)): \(reason)")
        }
        return live.count
    }

    func cancel(label: String, reason: String) {
        for job in jobs.values where job.label == label { cancel(jobId: job.id, reason: reason) }
    }

    /// Cascade: the parent session stopped or was deleted.
    func cancelAll(parent parentSessionId: String, reason: String, silent: Bool = false) {
        dropQueuedDelegations(parent: parentSessionId, reason: reason)
        for job in activeChildren(parent: parentSessionId) {
            cancel(jobId: job.id, reason: reason, silent: silent)
        }
    }

    /// [T-stop-sibling-subagent] Which sessions a card's Stop must reach.
    ///
    /// Pure and static so the fan-out rule is pinned without a registry, view
    /// models or a running loop. `children` is (childSessionId, parentSessionId)
    /// for every job currently running or pending.
    ///
    /// Returns every child of the same parent as `stopped` — including
    /// `stopped` itself — or just `stopped` when no job claims it (a run left
    /// over from a previous process: the registry is in-memory).
    static func siblingSessions(ofChild stopped: String,
                                children: [(child: String, parent: String)]) -> [String] {
        guard let parent = children.first(where: { $0.child == stopped })?.parent else {
            return [stopped]
        }
        return children.filter { $0.parent == parent }.map(\.child)
    }

    /// [T-stop-sibling-subagent] The parent session that `childSessionId` was
    /// delegated from, if a live job still knows about it.
    ///
    /// The card UI only holds the CHILD id, so without this it can cancel one
    /// agent but has no way to name the turn that agent belongs to.
    func parentSession(ofChild childSessionId: String) -> String? {
        for job in jobs.values where job.runSessionId == childSessionId {
            if let parent = job.target.parentSessionId { return parent }
        }
        return nil
    }

    /// [T-stop-sibling-subagent] Stop every sub agent of the turn that
    /// `childSessionId` belongs to, not just that one child.
    ///
    /// Pressing Stop on a card means "stop this", but when a turn fanned out
    /// into several agents, stopping one of them and leaving the siblings
    /// running is never what the user is asking for: the siblings keep
    /// reporting in and the parent keeps going, so the run the user just
    /// stopped visibly continues. Cancels the whole sibling set silently and
    /// drops anything still queued behind it.
    ///
    /// Returns the number of jobs cancelled — 0 means nothing in the registry
    /// owned that session (a run from a previous process), and the caller
    /// should fall back to stopping the child's loop directly.
    @discardableResult
    func cancelSiblings(ofChild childSessionId: String, reason: String) -> Int {
        // Build the (child, parent) view the rule works on, from the jobs that
        // are still live — a finished sibling has nothing left to cancel.
        let live: [(child: String, parent: String)] = jobs.values.compactMap { job in
            guard job.state == .running || job.state == .pending,
                  let child = job.runSessionId,
                  let parent = job.target.parentSessionId else { return nil }
            return (child: child, parent: parent)
        }
        let targets = Set(Self.siblingSessions(ofChild: childSessionId, children: live))
        guard let parent = parentSession(ofChild: childSessionId) else {
            // Not a delegation this registry owns (a run from a previous
            // process): stop the one session we were given, if a job has it.
            return cancelAll(session: childSessionId, reason: reason, silent: true) ? 1 : 0
        }
        logger.info("[Jobs] STOP SIBLINGS parent=\(parent.prefix(8)) via child=\(childSessionId.prefix(8)) targets=\(targets.count) — \(reason)")
        // Drop the backlog FIRST: cancelling a running job drains the queue,
        // which would start the very delegations the user just stopped.
        ViewModelCache.shared.get(for: parent)?.muteDelegationResults(reason: reason)
        dropQueuedDelegations(parent: parent, reason: reason)
        var cancelled = 0
        // Snapshot before mutating: `cancel` calls `finish`, which mutates
        // `jobs` (and can drain the queue into it).
        for job in activeChildren(parent: parent) where targets.contains(job.runSessionId ?? "") {
            cancel(jobId: job.id, reason: reason, silent: true)
            cancelled += 1
        }
        return cancelled
    }

    /// The job whose child session IS `sessionId` (the session being
    /// deleted directly, e.g. a child row removed by an iCloud tombstone).
    /// Returns true if it found a job to cancel — the caller can then tell a
    /// registry-tracked run apart from a bare session with no job behind it.
    @discardableResult
    func cancelAll(session sessionId: String, reason: String, silent: Bool = false) -> Bool {
        var found = false
        for job in jobs.values where job.runSessionId == sessionId && (job.state == .running || job.state == .pending) {
            cancel(jobId: job.id, reason: reason, silent: silent)
            found = true
        }
        return found
    }

    /// Drop terminal jobs so the map does not grow without bound.
    func pruneFinished(olderThan age: TimeInterval = 3600) {
        let cutoff = Date().addingTimeInterval(-age)
        for (id, job) in jobs where job.state != .running && job.state != .pending {
            if (job.finishedAt ?? job.createdAt) < cutoff { jobs[id] = nil }
        }
    }

    // MARK: - Loop end → job end

    private func sessionLoopDidEnd(_ sessionId: String) {
        guard let jobId = jobBySession[sessionId], let job = jobs[jobId], job.state == .running else { return }
        // The wait-mode producer owns the terminal result and error mapping.
        // Only background jobs are closed by this detached loop-end observer.
        if job.budgetClock != nil, job.origin == .tool, job.target.isChildOfCurrent, job.then == .none { return }
        // The producer that awaits the run in-process (wait-mode helper)
        // finishes the job itself with the real status; this observer is the
        // backstop for background runs so a job never stays "running" after
        // its loop is gone.
        Task { @MainActor [weak self] in
            let text = await Self.lastAssistantText(sessionId: sessionId)
            guard let self, let job = self.jobs[jobId], job.state == .running else { return }
            let vm = ViewModelCache.shared.get(for: sessionId)
            let cancelled = vm?.userDidCancel ?? false
            let timedOut = job.terminationReason == .budgetExceeded || job.budgetClock?.isCut == true
            let failed = vm?.errorMessage != nil
            if cancelled, job.terminationReason == .unknown { job.terminationReason = .userCancelled }
            else if failed, job.terminationReason == .unknown { job.terminationReason = .failed }
            self.finish(jobId, state: timedOut ? .timeout : (cancelled ? .cancelled : (failed ? .failed : .done)), result: text)
        }
    }

    /// Last assistant text from the DB — the flushed truth, not the vm's
    /// in-memory list (same reasoning as Android's HeadlessChatRunner).
    static func lastAssistantText(sessionId: String) async -> String? {
        let raws = await ChatStore.shared.loadMessages(sessionId: sessionId)
        func text(of raw: RawMessage) -> String {
            raw.parts.compactMap { part -> String? in
                if case .text(let t) = part { return t }
                return nil
            }.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let assistants = raws.filter { $0.role == .assistant }
        guard let last = assistants.last else { return nil }
        let final = text(of: last)
        if !final.isEmpty { return final }
        // [T-agent-wrapup-turn] The run ended on a tool call (cancelled,
        // crashed, cut off). Fall back to the last thing the agent actually
        // said, clearly labelled, rather than returning nothing.
        guard let earlier = assistants.dropLast().reversed().map(text(of:)).first(where: { !$0.isEmpty }) else { return nil }
        return "(The agent did not write a final answer; this is its last message before the run ended.)\n" + earlier
    }

    // MARK: - then

    private func runThen(for job: AgentJob) {
        switch job.then {
        case .none:
            // Wait mode: this job returns through its own tool result, so
            // there is nothing to deliver here.
            return
        case .followUpParent(let template):
            guard let parent = job.target.parentSessionId else { return }
            // [T-agent-wrapup-turn] Never hand the parent an empty result:
            // say what happened so it re-delegates instead of digging.
            let result: String = {
                let r = job.resultText ?? ""
                return r.isEmpty ? AIChatViewModel.emptyResultNote(status: job.state.rawValue) : r
            }()
            let text: String
            if let template, !template.isEmpty {
                text = template.replacingOccurrences(of: "{{result}}", with: result)
            } else {
                // [T-p3-agent-callback-cell] Fixed XML so the parent UI can
                // draw this as a callback cell rather than a user bubble.
                text = Self.completionCallback(for: job, result: result).xml
            }
            // [T-sub-agents-batch-callback] A completion is NEVER held back.
            //
            // An earlier cut parked results here until the last sibling of a
            // fan-out finished, to spend one parent turn on the batch instead
            // of one per agent. That throttle was on the wrong callback: with
            // three agents running and two queued, the first result to land
            // was withheld for the entire run, so the parent could not report
            // progress from it, could not adjust the remaining tasks, and
            // could not decide to let a queued delegation start early. The
            // whole fan-out became a black box until every last agent was in.
            //
            // Coalescing belongs to the STARTUP acknowledgements — several
            // delegations reporting "running"/"queued" in the same turn say
            // nothing individually — and those already arrive together,
            // because the concurrent tool dispatcher waits for every tool call
            // in a turn before returning (tool_result order must mirror
            // tool_use order). A result, a progress report and a completion
            // each carry something the parent needs now, so each one wakes it.
            let payload = text
            Task { @MainActor in
                // [T-child-delete-storage] A parent deleted while its agent
                // ran must not be resurrected by the callback: getOrCreate
                // would mint a fresh VM and the prompt would persist rows
                // under an id that no longer exists.
                guard await ChatStore.shared.sessionExists(id: parent) else {
                    HelperRunLedger.shared.delivered(job, "parent_missing")
                    logger.warning("[Jobs] then.followUpParent \(job.id.prefix(8)) dropped — parent \(parent.prefix(8)) no longer exists")
                    return
                }
                let (vm, fresh) = ViewModelCache.shared.getOrCreate(for: parent)
                if fresh { await vm.loadSession() }
                // [T-stop-sibling-subagent] The stop may have landed while this
                // sibling was already finishing. `cancel(silent:)` drops the
                // callback of the job it cancels, but a job that closes on its
                // own a moment later still holds a live `then`, and delivering
                // it here restarts the very conversation the user stopped.
                // Checked at delivery time, not at finish time: this hop is
                // asynchronous, so the stop can arrive in between.
                guard !vm.delegationResultsAreMuted else {
                    HelperRunLedger.shared.delivered(job, "suppressed")
                    logger.info("[Jobs] then.followUpParent \(job.id.prefix(8)) dropped — parent \(parent.prefix(8)) was stopped by the user")
                    return
                }
                let outcome = vm.submitProgrammaticPrompt(payload, origin: .job(jobId: job.id), silent: true)
                switch outcome {
                case .sent: HelperRunLedger.shared.delivered(job, "sent")
                case .queued: HelperRunLedger.shared.delivered(job, "queued")
                case .rejected: HelperRunLedger.shared.delivered(job, "rejected")
                }
                logger.info("[Jobs] then.followUpParent \(job.id.prefix(8)) → parent \(parent.prefix(8)) outcome=\(String(describing: outcome))")
            }
        }
    }

    /// [T-sub-agents-sibling-status] One sentence about the OTHER sub agents of
    /// `parentSessionId`, or nil when this one is alone.
    ///
    /// Interrupted runs are counted from the parent's TRANSCRIPT, not from this
    /// registry: the registry is in-memory, so a kill leaves no job behind —
    /// which is exactly the case the parent model most needs told about, since
    /// nothing else will ever mention those runs again.
    static func siblingSummary(parentSessionId: String, excluding jobId: String) -> String? {
        var running = 0, queued = 0
        for j in AgentJobRegistry.shared.jobs.values
        where j.id != jobId && j.target.parentSessionId == parentSessionId {
            switch j.state {
            case .running: running += 1
            case .pending: queued += 1
            default: break
            }
        }
        queued += AgentJobRegistry.shared.queuedCount(parent: parentSessionId)

        var interrupted = 0
        if let vm = ViewModelCache.shared.get(for: parentSessionId) {
            for msg in vm.messages {
                for b in msg.blocks {
                    guard case .delegateTool = b.kind else { continue }
                    // A block still holding a "running" payload while no job
                    // backs it is one the app lost.
                    guard let obj = AIChatViewModel.parseDelegateResult(b.content),
                          (obj["status"] as? String) == "running",
                          let child = obj["child_session_id"] as? String else { continue }
                    let alive = AgentJobRegistry.shared.jobs.values.contains {
                        $0.runSessionId == child && ($0.state == .running || $0.state == .pending)
                    }
                    if !alive { interrupted += 1 }
                }
            }
        }

        var parts: [String] = []
        if running > 0 { parts.append("\(running) still running") }
        if queued > 0 { parts.append("\(queued) queued") }
        if interrupted > 0 {
            parts.append("\(interrupted) interrupted (the app was restarted; resume with action=resume, or leave them)")
        }
        guard !parts.isEmpty else { return nil }
        return "Other sub agents in this conversation: " + parts.joined(separator: ", ") + "."
    }

    static func completionCallback(for job: AgentJob, result: String) -> AgentCallback {
        AgentCallback(kind: .finished,
                      jobId: job.id,
                      childSessionId: job.runSessionId,
                      title: job.title,
                      status: job.state.rawValue,
                      tier: job.modelOrigin,
                      elapsed: Self.elapsedClock(job.elapsed),
                      tool: nil, activity: nil, turn: nil,
                      summary: job.summaryLine.flatMap { $0.hasPrefix("Summary: ") ? String($0.dropFirst(9)) : $0 },
                      body: result,
                      siblings: job.target.parentSessionId.flatMap {
                          siblingSummary(parentSessionId: $0, excluding: job.id)
                      },
                      modelIdentity: job.modelIdentity,
                      agent: job.subAgentName)
    }

    static func elapsedClock(_ e: TimeInterval?) -> String? {
        guard let e else { return nil }
        let s = Int(e)
        return s >= 60 ? "\(s / 60)m\(String(format: "%02d", s % 60))s" : "\(s)s"
    }

}

extension AgentJobRegistry {
    /// [T-agent-terminology] The one place that spells the child-session
    /// title prefix. delegate_task and `minis-scheduled --target
    /// child-of-current` both go through here so the session list never
    /// shows two different words for the same thing, and the prefix is the
    /// localized "Agent" noun (代理任务 / エージェント …), not a bare English
    /// literal.
    /// [T-sub-agents-v1] `subAgentName` is omitted for the built-in definition,
    /// so an ordinary delegation keeps exactly the title format it had.
    nonisolated static func childSessionTitle(_ title: String, subAgentName: String? = nil) -> String {
        if let name = subAgentName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return "\(AppLocalized("Agent")) · \(name) · \(title)"
        }
        return "\(AppLocalized("Agent")) · \(title)"
    }

    /// Strip the (current-locale or legacy) prefix back off a stored title.
    nonisolated static func stripChildSessionTitlePrefix(_ title: String) -> String {
        var t = title
        for prefix in ["\(AppLocalized("Agent")) · ", "Agent · ", "Helper · "] where t.hasPrefix(prefix) {
            t = String(t.dropFirst(prefix.count))
        }
        return t
    }
}

extension Notification.Name {
    /// Posted ONCE by `AgentJobRegistry.finish`. `object` is the job id;
    /// `userInfo["state"]` the final state and `userInfo["dependentJobIds"]`
    /// the `[String]` of `.onCompletion` jobs it armed (empty when none).
    static let agentJobDidFinish = Notification.Name("agentJobDidFinish")
}

private let logger = AppLogger(category: "AgentJobRegistry")


// [116] Parent-scoped run metadata only: no task text, answers, errors or tool arguments.
// The live registry remains authoritative. A record is never itself work to enqueue.
@MainActor
final class HelperRunLedger {
    static let shared = HelperRunLedger()
    struct Row: Codable {
        let child: String
        let parent: String
        let job: String
        let started: Date
        var ended: Date?
        var status: String
        var reason: String
        var delivery: String
        let initial: Int
        var total: Int
        var extensions: Int
        var deadline: Date
        // Optional so records already written by build 438 still decode.
        var prior: Int?

        var payload: [String: Any] {
            ["job_id": job, "child_session_id": child, "termination_reason": reason,
             "state": status == "completed" ? "done" : status, "status": status,
             "delivery": delivery, "budget_initial_minutes": initial,
             "budget_total_minutes": total, "budget_extension_count": extensions,
             "budget_deadline": deadline.timeIntervalSince1970, "from_history": true]
        }
    }
    private let file = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("helper-runs-438-v1.json")
    private var rows: [String: Row] = [:]
    private var pendingRemoval = Set<String>()
    func removeDeletedSession(_ id: String) {
        ChatFloatingStore.shared.discard(id)
        pendingRemoval.insert(id)
        load()
        rows = rows.filter { $0.key != id && $0.value.parent != id }
        if loaded, !pendingRemoval.isEmpty, save() { pendingRemoval.removeAll() }
    }
    private var loaded = false

    // A protected file unavailable before unlock must never be replaced with an
    // empty table. In-memory changes win when the file becomes readable again.
    private func load() {
        guard !loaded else { return }
        do {
            let data = try Data(contentsOf: file)
            let disk = try JSONDecoder().decode([String: Row].self, from: data)
            var changed = !rows.isEmpty || disk.count > 500
            for (key, saved) in disk where key == saved.child && rows[key] == nil {
                var row = saved
                // Only records loaded from a previous process can be orphaned.
                if row.status == "running" {
                    row.status = "interrupted"
                    row.reason = "interrupted"
                    row.delivery = "not_sent"
                    row.ended = Date()
                    changed = true
                } else if row.delivery == "pending" {
                    row.delivery = "unconfirmed"
                    changed = true
                }
                rows[key] = row
            }
            loaded = true
            if changed || !pendingRemoval.isEmpty { save() }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            loaded = true
        } catch { return }
    }
    @discardableResult private func save() -> Bool {
        if !pendingRemoval.isEmpty {
            rows = rows.filter { !pendingRemoval.contains($0.key) && !pendingRemoval.contains($0.value.parent) }
        }
        if rows.count > 500 {
            let oldest = rows.values.filter { $0.status != "running" }.sorted { $0.started < $1.started }
            for row in oldest.prefix(rows.count - 500) { rows[row.child] = nil }
        }
        guard loaded, let data = try? JSONEncoder().encode(rows) else { return false }
        do {
            try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            pendingRemoval.removeAll()
            return true
        } catch { return false }
    }
    // Never issue a model turn before a durable claim. A crash after the claim
    // can lose a notice but cannot issue it twice on the next launch.
    func claimNotice(_ previous: Row) -> Bool {
        guard loaded, var row = rows[previous.child], row.parent == previous.parent,
              row.job == previous.job, row.status == "interrupted", row.delivery == "not_sent" else { return false }
        row.delivery = "notice_claimed"
        rows[row.child] = row
        if save() { return true }
        rows[row.child] = previous
        return false
    }
    func finishNotice(_ previous: Row, delivered: Bool) {
        guard var row = rows[previous.child], row.job == previous.job, row.parent == previous.parent,
              row.status == "interrupted", row.delivery == "notice_claimed" else { return }
        row.delivery = delivered ? "notified" : "not_sent"
        rows[row.child] = row
        save()
    }
    private var starting = Set<String>()
    func claimResume(_ child: String) -> Bool { starting.insert(child).inserted }
    func releaseResume(_ child: String) { starting.remove(child) }
    func isStarting(_ child: String) -> Bool { starting.contains(child) }
    func canReadHistory() -> Bool {
        load()
        return loaded
    }
    func begin(_ job: AgentJob) {
        guard job.origin == .tool, let child = job.runSessionId, let parent = job.target.parentSessionId,
              let clock = job.budgetClock else { return }
        load()
        guard rows[child]?.job != job.id else { return }
        rows[child] = Row(child: child, parent: parent, job: job.id, started: clock.startedAt,
                          status: "running", reason: "unknown", delivery: "pending",
                          initial: clock.initialMinutes, total: clock.lifetimeMinutes,
                          extensions: clock.extensions, deadline: clock.deadline, prior: clock.priorMinutes)
        save()
    }
    func update(_ job: AgentJob, finished: Bool = false) {
        guard let child = job.runSessionId, let clock = job.budgetClock,
              var row = rows[child], row.job == job.id, row.status == "running" else { return }
        row.total = clock.lifetimeMinutes
        row.extensions = clock.extensions
        row.deadline = clock.deadline
        if finished {
            row.ended = job.finishedAt ?? Date()
            let state = job.state == .done ? "completed" : job.state.rawValue
            row.status = AIChatViewModel.resolvedStatus(state, result: job.resultText ?? "")
            row.reason = row.status == "no_deliverable" ? row.status : job.terminationReason.rawValue
            row.delivery = job.then != .none ? "pending" : (job.terminationReason == .parentStopped ? "suppressed" : "tool_result")
        }
        rows[child] = row
        load(); save()
    }
    func delivered(_ job: AgentJob, _ state: String) {
        guard let child = job.runSessionId, var row = rows[child], row.job == job.id,
              row.parent == job.target.parentSessionId, row.status != "running" else { return }
        row.delivery = state
        rows[child] = row
        load(); save()
    }
    func record(child: String, parent: String) -> Row? {
        load()
        guard let row = rows[child], row.parent == parent else { return nil }
        return row
    }
    func history(parent: String, prefix: String) -> [Row] {
        load()
        return rows.values.filter { $0.parent == parent && $0.job.hasPrefix(prefix) && $0.status != "running" }
            .sorted { $0.started > $1.started }
    }
}
