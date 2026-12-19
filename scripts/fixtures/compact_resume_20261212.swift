import Foundation

// Only platform boundaries are stubbed. ACTUAL_* slots contain verbatim source.
// No network, database, model, UIKit or app build is used by this fixture.
enum Role: Sendable { case user, assistant, compactDivider, systemInfo }
enum Part: Sendable {
    case text(String), imageData(Data)
    case toolUse(String, String, String, String?)
    case toolResult(String, String, Bool, String?, String?, String?, String?, String?, String?)
}
struct AgentMessage: Sendable {
    var role: Role
    var parts: [Part] = []
    var dbMessageId: String? = nil
    var reasoningContent: String? = nil
    var reasoningEcho: String? = nil
}
struct FixtureToolBlock: Sendable {
    enum Status: Sendable, Equatable {
        case streaming(bytes: Int)
        case running
        case success
        case failed(message: String)
        case cancelled
    }
    var toolUseId: String?
    var toolStatus: Status?
}
struct ChatMessage: Sendable {
    var id = UUID()
    var role: Role
    var blocks: [FixtureToolBlock] = []
    var isQueued = false
    var isCompactedHistory = false
    var sourceSortOrder: Int? = nil
    var lastSourceSortOrder: Int? = nil
}
struct RawMessage: Sendable {
    var id: String
    var role: Role
    var sortOrder: Int
    var isInternalBridge = false
    var isToolResultOnly = false
}
struct CompactMarker: Sendable {
    var id: String
    var version = 2
    var lastCompactedMessageId: String?
}
struct SessionModelBinding: Sendable, Equatable { var value: String }
struct FixtureLogger: Sendable {
    func info(_ value: String) {}
}
let logger = FixtureLogger()
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var configRevision: UInt = 1
    var authRevision: UInt = 1
    var bindings = [String: SessionModelBinding]()
    func binding(for session: String) -> SessionModelBinding? { bindings[session] }
    func entry(for id: String) -> ModelEntry? { ModelEntry() }
    func instance(for id: String) -> ProviderInstance? { ProviderInstance(id: id) }
    func inferenceConfig(for session: String) -> FixtureInference { FixtureInference(revision: configRevision) }
    func reset() { configRevision = 1; authRevision = 1; bindings = [:] }
}
@MainActor final class SessionConcurrencyManager {
    static let shared = SessionConcurrencyManager()
    var runningSessions = Set<String>()
    var maxConcurrent = 10
    var hold = false
    var acquireStarted = false
    var waiter: CheckedContinuation<Void, Never>?
    func acquireSlot(sessionId: String) async throws {
        acquireStarted = true
        let didWait = hold
        if didWait { await withCheckedContinuation { waiter = $0 } }
        // Matches the real manager's queued wait; immediate path does not check.
        if didWait { try Task.checkCancellation() }
        runningSessions.insert(sessionId)
    }
    func releaseSlot(sessionId: String) { runningSessions.remove(sessionId) }
    func releaseWait() { hold = false; waiter?.resume(); waiter = nil }
    func reset() { precondition(waiter == nil); hold = false; acquireStarted = false; runningSessions = [] }
}
enum KernelStatus: Equatable { case ready, booting, failed(String) }

/* ACTUAL_TASK_BUDGET */
enum CompactLifecycle { @TaskLocal static var trigger: String? }
enum CompactOrigin { case slashCommand }
enum ContextVerdict { case ok, needsCompact, exhausted }
typealias AIChatViewModel = ResumeHarness
@MainActor final class ResumeHarness {
    static var activeSessionId: String? = "s"
    static let maxAgentTurns = 200
    var autoCompactEnabled = true
    var didCheckAutoCompactOnEntry = false
    var verdict = ContextVerdict.needsCompact
    var compactCalls = 0
    var failCompact = false
    var compactHook: (@MainActor () -> Void)?
    var resumedBudget: ProviderTurnTaskBudget?
    var sessionId: String? = "s"
    var learnedTurnRunToken = UUID()
    var helperConfig: String? = nil
    var remoteDeviceId: String? = nil
    var userDidCancel = false
    var pendingModelSwitch = false
    var isProcessing = false
    var isCompacting = false
    var isQueueBlockedByCompaction = false
    var promptQueue: [String] = []
    var postCompactDrainPending = false
    var agentHistory: [AgentMessage] = []
    var messages: [ChatMessage] = []
    var cachedLatestMarker: CompactMarker? = nil
    var canResume = false
    var currentTask: Task<Void, Never>?
    var resumed = 0
    var drained = 0
    var targets: [(UUID, String)] = []
    var kernelStatus = KernelStatus.ready
    var errorMessage: String? = nil
    var isSuspended = false
    var nativeRunCount = 0
    var compactionQueueBlockedSessionId: String? = nil
    var vmInstanceId = "fixture"
    var folderRuntimeContext: FixtureFolder? = nil
    var memoryEnabled = true
    var effectiveSoulPrompt: String? = "fixture soul"
    func resolveCurrentEntry() -> ModelEntry? { ModelEntry() }

/* ACTUAL_RESUME_REGION */
/* ACTUAL_USER_BUBBLE */
/* ACTUAL_PAIRING_KEY */
/* ACTUAL_UI_RANGE */
/* ACTUAL_RESTORED_ANCHOR */
/* ACTUAL_BUDGET_TARGET */
/* ACTUAL_DRAIN */
/* ACTUAL_ENTRY */
/* ACTUAL_COMPACT_ALL */

    // Spy only: proves permission handoff, not execution of the app's full loop.
    func resume(afterCompaction: Bool, inheritedTaskBudget: ProviderTurnTaskBudget? = nil) {
        precondition(afterCompaction && inheritedTaskBudget != nil)
        resumedBudget = inheritedTaskBudget; resumed += 1
    }
    func checkContextBeforeSend(site: String) -> ContextVerdict { verdict }
    func appendSystemInfo(_ text: String, icon: String) {}
    func startCompactTask(origin: CompactOrigin, operation: @escaping @MainActor () async -> Void) {
        currentTask = Task { @MainActor in await operation() }
    }
    func compactBefore(_ ui: UUID, includesBoundary: Bool = true, explicitRawAnchor: String? = nil) async {
        compactCalls += 1
        if let raw = explicitRawAnchor { targets.append((ui, raw)) }
        isCompacting = true
        compactHook?()
        isCompacting = false
        if failCompact { compactionQueueBlockedSessionId = sessionId; return }
        cachedLatestMarker = CompactMarker(id: UUID().uuidString,
            lastCompactedMessageId: explicitRawAnchor ?? "old-a")
        successTailProbe(wasProcessingOnEntry: false)
    }
    func endBackgroundProcessing() {}
    func beginBackgroundProcessing() {}
    func drainQueuedPrompts() async { drained += 1; promptQueue.removeAll() }
    func armForTest() {
        if activeCompactionTaskBudget == nil { activeCompactionTaskBudget = ProviderTurnTaskBudget() }
        activeCompactionTaskToken = learnedTurnRunToken
        activeCompactionCredentialSnapshot = ProviderMultiKeyManager.shared.snapshot("instance")
        armCompactionResume()
    }
    func stopBoundary() {
        // Source contracts separately verify production cancel invokes these.
        invalidateCompactionResume(); userDidCancel = true; currentTask?.cancel()
    }
    func scheduleProbe(afterCompaction: Bool = true, inheritedTaskBudget: ProviderTurnTaskBudget? = ProviderTurnTaskBudget()) {
        isProcessing = true
/* ACTUAL_ASSISTANT_SCOPE */
        currentTask = Task { [weak self] in
/* ACTUAL_ASSISTANT_PREFLIGHT */
            self.nativeRunCount += 1
            self.isProcessing = false
        }
    }
    func scheduleUnansweredProbe(afterCompaction: Bool = true, inheritedTaskBudget: ProviderTurnTaskBudget? = ProviderTurnTaskBudget()) {
        isProcessing = true
/* ACTUAL_UNANSWERED_SCOPE */
        currentTask = Task { [weak self] in
/* ACTUAL_UNANSWERED_PREFLIGHT */
            self.nativeRunCount += 1
            self.isProcessing = false
        }
    }
    func successTailProbe(wasProcessingOnEntry: Bool) {
        let markerHash = "fixture"
/* ACTUAL_SUCCESS_TAIL */
    }
}

@MainActor func expect(_ condition: @autoclosure () -> Bool, _ label: String) {
    guard condition() else { fatalError("FAIL: " + label) }
}
func call(_ id: String) -> Part { .toolUse(id, "tool", "{}", nil) }
func result(_ id: String) -> Part { .toolResult(id, "done", false, nil, nil, nil, nil, nil, nil) }
@MainActor func makeHarness() -> ResumeHarness {
    ProviderConfigStore.shared.reset()
    ResumeHarness.activeSessionId = "s"
    let h = ResumeHarness()
    h.agentHistory = [
        AgentMessage(role: .user, parts: [.text("old question")], dbMessageId: "old-u"),
        AgentMessage(role: .assistant, parts: [.text("old answer")], dbMessageId: "old-a"),
        AgentMessage(role: .user, parts: [.text("unfinished task")], dbMessageId: "task"),
        AgentMessage(role: .assistant, parts: [call("x|meta")], dbMessageId: "call"),
        AgentMessage(role: .user, parts: [result("x")], dbMessageId: "result")
    ]
    h.messages = [ChatMessage(role: .user), ChatMessage(role: .assistant),
                  ChatMessage(role: .user), ChatMessage(role: .assistant)]
    h.cachedLatestMarker = CompactMarker(id: "before", lastCompactedMessageId: "old-u")
    h.armForTest()
    h.cachedLatestMarker = CompactMarker(id: "after", lastCompactedMessageId: "old-a")
    return h
}
@MainActor func settle(_ h: ResumeHarness) async { if let task = h.currentTask { await task.value } }
@MainActor func waitFor(_ predicate: @MainActor () -> Bool, _ label: String) async {
    for _ in 0..<2000 { if predicate() { return }; await Task.yield() }
    fatalError("timeout waiting: " + label)
}

@main struct CompactResumeTests {
    @MainActor static func main() async {
        let mode = CommandLine.arguments.dropFirst().first ?? "core"
        if mode == "core" { await core() }
        else if mode == "known-defects" { knownDefects() }
        else if mode == "preflight" { await preflight() }
        else if mode == "entry-budget" { await entryBudget() }
        else if mode == "within-turn" { await withinTurn() }
        else { fatalError("unknown mode") }
        print("PASS native " + mode)
    }
    @MainActor static func entryBudget() async {
        await withinTurn()
        let h = makeHarness()
        let budget = h.activeCompactionTaskBudget!
        budget.recordTurns(199)
        h.autoCompactOnEntryIfNeeded()
        await settle(h); await settle(h)
        expect(h.compactCalls == 1 && h.resumed == 1, "real entry -> compactAll -> success -> one handoff")
        expect(h.targets.first?.1 == "old-a", "actual target precedes task")
        expect(h.resumedBudget === budget && h.resumedBudget?.turns == 199, "same budget inherited, no reset")
        h.successTailProbe(wasProcessingOnEntry: false); await settle(h)
        expect(h.resumed == 1 && !budget.takeHandoff(), "one handoff per task")
        do {
            let cold = ResumeHarness(); cold.agentHistory = h.agentHistory; cold.messages = h.messages
            cold.canResume = true; cold.cachedLatestMarker = h.cachedLatestMarker
            cold.autoCompactOnEntryIfNeeded(); await settle(cold); await settle(cold)
            expect(cold.compactCalls == 1 && cold.resumed == 0, "cold history can compact, never dispatch")
        }
        do {
            let stopped = makeHarness(); stopped.compactHook = { stopped.stopBoundary() }
            stopped.autoCompactOnEntryIfNeeded(); await settle(stopped)
            expect(stopped.resumed == 0, "Stop during commit cannot handoff")
        }
        do {
            let failed = makeHarness(); failed.failCompact = true
            failed.autoCompactOnEntryIfNeeded(); await settle(failed)
            expect(failed.resumed == 0 && failed.compactionQueueBlockedSessionId == "s", "failed commit keeps gate")
        }
        do {
            let capped = makeHarness(); capped.activeCompactionTaskBudget!.recordTurns(200)
            expect(!capped.resumeAfterSuccessfulCompaction(), "200-turn task cannot buy next turn")
        }
        do {
            let shared = ProviderTurnTaskBudget()
            expect(shared.takeRecovery() && !shared.takeRecovery(), "task recovery budget bounded")
            shared.recordTurns(190); shared.recordTurns(3)
            expect(shared.turns == 190, "task budget monotonic")
        }
    }
    @MainActor static func withinTurn() async {
        func longTask() -> ResumeHarness {
            let h = makeHarness()
            h.agentHistory = [AgentMessage(role: .user, parts: [.text("keep current request verbatim")], dbMessageId: "task")]
            for i in 0..<120 {
                h.agentHistory.append(AgentMessage(role: .assistant, parts: [call("long-\(i)|item")], dbMessageId: "call-\(i)"))
                h.agentHistory.append(AgentMessage(role: .user, parts: [result("long-\(i)")], dbMessageId: "result-\(i)"))
            }
            h.messages = [ChatMessage(role: .user), ChatMessage(role: .assistant)]
            h.cachedLatestMarker = CompactMarker(id: "previous", lastCompactedMessageId: "result-39")
            h.armForTest()
            return h
        }
        do {
            let h = longTask()
            expect(h.budgetCompactionTarget(before: "task") == nil, "one prompt has no older user-turn prefix")
            expect(h.withinTurnCompactionTarget(before: "task")?.rawId == "result-116", "120 completed rounds keep latest three pairs")
            expect(h.withinTurnCompactionTarget(before: "missing") == nil, "missing task anchor is rejected")
            h.cachedLatestMarker = CompactMarker(id: "near-tail", lastCompactedMessageId: "result-118")
            expect(h.withinTurnCompactionTarget(before: "task") == nil, "never recompact behind the previous marker")
        }
        do {
            let h = longTask()
            h.agentHistory[20].parts = [result("foreign-orphan")]
            expect(h.withinTurnCompactionTarget(before: "task") == nil, "orphan result prevents single-turn cut")
        }
        do {
            let h = longTask()
            h.agentHistory.append(AgentMessage(role: .assistant, parts: [call("unanswered")], dbMessageId: "unanswered"))
            expect(h.withinTurnCompactionTarget(before: "task") == nil, "no cut while a tool is unanswered")
        }
        do {
            let h = longTask()
            h.messages[1].blocks = [FixtureToolBlock(toolUseId: "unfinished", toolStatus: .running)]
            expect(h.withinTurnCompactionTarget(before: "task") == nil, "running UI tool prevents cut")
        }
        do {
            let h = longTask()
            h.compactionQueueBlockedSessionId = "s"
            let expected = h.compactionResumeTarget()!.rawId
            let before = h.agentHistory.map(\.dbMessageId)
            h.compactAll(); await settle(h); await settle(h)
            expect(h.targets.first?.1 == expected, "paused same-turn compact uses exact paired raw anchor")
            expect(h.resumed == 1 && h.agentHistory.map(\.dbMessageId) == before, "one successful handoff without tool replay/history deletion")
        }
        do {
            let h = longTask()
            h.cachedLatestMarker = CompactMarker(id: "unscheduled", lastCompactedMessageId: "result-116")
            expect(!h.resumeAfterSuccessfulCompaction(), "arbitrary mid-task marker never grants a handoff")
        }
        do {
            let h = longTask()
            h.compactHook = { h.stopBoundary() }
            h.compactAll(); await settle(h)
            expect(h.resumed == 0, "Stop during same-turn summary cancels handoff")
        }
    }
    @MainActor static func core() async {
        do {
            let ui = [ChatMessage(role: .assistant, sourceSortOrder: 1, lastSourceSortOrder: 4),
                      ChatMessage(role: .user, sourceSortOrder: 6)]
            let raw = RawMessage(id: "a", role: .assistant, sortOrder: 4)
            let bridge = RawMessage(id: "b", role: .assistant, sortOrder: 2, isInternalBridge: true)
            let result = RawMessage(id: "r", role: .user, sortOrder: 3, isToolResultOnly: true)
            let hidden = RawMessage(id: "h", role: .user, sortOrder: 5)
            let user = RawMessage(id: "u", role: .user, sortOrder: 6)
            let rows = [bridge, result, raw, hidden, user]
            for merged in [false, true] {
                for row in [bridge, result, hidden] {
                    expect(ResumeHarness.restoredCompactAnchor(row, from: rows, in: ui, allowMerged: merged).index == nil,
                           "no adjacent or enclosing bubble for a hidden row")
                }
                expect(ResumeHarness.restoredCompactAnchor(user, from: rows, in: ui, allowMerged: merged).index == 1,
                       "exact visible anchor")
                let hit = ResumeHarness.restoredCompactAnchor(raw, from: rows, in: ui, allowMerged: merged)
                expect(merged ? hit.index == 0 : hit.index == nil, "only v2 supports merged assistant ranges")
                let duplicate = RawMessage(id: "duplicate", role: .user, sortOrder: 6)
                expect(ResumeHarness.restoredCompactAnchor(user, from: rows + [duplicate], in: ui, allowMerged: merged).index == nil,
                       "ambiguous order cannot select a bubble")
            }
        }
        do {
            let prior = makeHarness(); let h = ResumeHarness()
            h.agentHistory = prior.agentHistory; h.messages = prior.messages
            h.cachedLatestMarker = prior.cachedLatestMarker; h.canResume = true
            h.successTailProbe(wasProcessingOnEntry: false); await settle(h)
            expect(h.currentTask == nil && h.resumed == 0, "persisted history alone cannot arm a restored session")
        }
        do {
            let h = makeHarness(); h.successTailProbe(wasProcessingOnEntry: false)
            ResumeHarness.activeSessionId = "other"; await settle(h)
            expect(h.resumed == 0, "frontmost session changed before handoff")
        }
        do {
            let h = makeHarness()
            expect(h.compactionResumeTarget()?.rawId == "old-a", "target strictly before task")
            expect(h.currentCompactionResumeTicket()?.userRawId == "task", "tool result is not user bubble")
            expect(h.resumeAfterSuccessfulCompaction(), "successful permission handoff")
            expect(!h.resumeAfterSuccessfulCompaction(), "ticket consumed exactly once")
            expect(h.resumed == 1, "one resume spy call")
        }
        do {
            let h = makeHarness(); h.stopBoundary()
            expect(!h.schedulePostCompactResume(), "Stop before schedule")
            expect(!h.resumeAfterSuccessfulCompaction(), "Stop before completion")
        }
        do {
            let h = makeHarness()
            expect(h.schedulePostCompactResume(), "schedule handoff")
            expect(!h.schedulePostCompactResume(), "deduplicate schedule")
            h.stopBoundary(); await settle(h)
            expect(h.resumed == 0, "Stop before handoff executes")
            expect(!h.postCompactDrainPending, "cancelled handoff resets pending")
        }
        do {
            let h = makeHarness(); expect(h.schedulePostCompactResume(), "idle schedule")
            await settle(h); expect(h.resumed == 1, "scheduled handoff executes once")
            h.stopBoundary(); expect(!h.resumeAfterSuccessfulCompaction(), "Stop after handoff consumes ticket")
        }
        let changes: [(String, @MainActor (ResumeHarness) -> Void)] = [
            ("session", { $0.sessionId = "other" }),
            ("run", { $0.learnedTurnRunToken = UUID() }),
            ("new work epoch", { $0.invalidateCompactionResume() }),
            ("binding", { _ in ProviderConfigStore.shared.bindings["s"] = SessionModelBinding(value: "new") }),
            ("config", { _ in ProviderConfigStore.shared.configRevision += 1 }),
            ("auth", { _ in ProviderConfigStore.shared.authRevision += 1 }),
            ("model switch", { $0.pendingModelSwitch = true })
        ]
        for (name, mutate) in changes {
            let h = makeHarness(); mutate(h)
            expect(h.currentCompactionResumeTicket() == nil, "changed " + name)
            expect(!h.resumeAfterSuccessfulCompaction(), "no resume for changed " + name)
        }
        for anchor in ["task", "call", "missing"] {
            let h = makeHarness(); h.cachedLatestMarker?.lastCompactedMessageId = anchor
            expect(!h.resumeAfterSuccessfulCompaction(), "reject anchor " + anchor)
        }
        do { let h = makeHarness(); h.cachedLatestMarker?.lastCompactedMessageId = nil
            expect(!h.resumeAfterSuccessfulCompaction(), "nil anchor") }
        do { let h = makeHarness(); h.cachedLatestMarker?.id = "before"
            expect(!h.resumeAfterSuccessfulCompaction(), "must be new marker") }
        do { let h = makeHarness(); h.cachedLatestMarker?.version = 1
            expect(!h.resumeAfterSuccessfulCompaction(), "must be v2 marker") }
        do { let h = makeHarness(); h.cachedLatestMarker = nil
            expect(!h.resumeAfterSuccessfulCompaction(), "missing marker") }
        do {
            let h = makeHarness()
            h.agentHistory.append(AgentMessage(role: .assistant, parts: [], dbMessageId: "error-carrier"))
            expect(h.currentCompactionResumeTicket() != nil, "empty assistant error carrier allowed")
            expect(h.resumeAfterSuccessfulCompaction(), "carrier does not supersede task")
        }
        let additions: [(String, AgentMessage)] = [
            ("assistant text", AgentMessage(role: .assistant, parts: [.text("new work")], dbMessageId: "new")),
            ("new tool", AgentMessage(role: .assistant, parts: [call("new")], dbMessageId: "new")),
            ("new user", AgentMessage(role: .user, parts: [.text("new task")], dbMessageId: "new")),
            ("reasoning", AgentMessage(role: .assistant, parts: [], reasoningContent: "thinking", dbMessageId: "new")),
            ("reasoning echo", AgentMessage(role: .assistant, parts: [], reasoningEcho: ReasoningEcho(providerKind: "fixture", modelId: "model", items: []), dbMessageId: "new")),
            ("empty user", AgentMessage(role: .user, parts: [], dbMessageId: "new"))
        ]
        for (name, addition) in additions {
            let h = makeHarness(); h.agentHistory.append(addition)
            expect(h.currentCompactionResumeTicket() == nil, "reject appended " + name)
        }
        do { let h = makeHarness(); h.agentHistory.removeLast()
            expect(h.currentCompactionResumeTicket() == nil, "history shrank") }
        do { let h = makeHarness(); h.agentHistory[4].dbMessageId = "replaced"
            expect(h.currentCompactionResumeTicket() == nil, "original tail replaced") }
        do { let h = makeHarness(); h.invalidateCompactionResume()
            expect(!h.schedulePostCompactResume(), "old session without ticket")
            expect(!h.resumeAfterSuccessfulCompaction(), "no auto-run from restored canResume") }
        do {
            let h = makeHarness(); h.promptQueue = ["new instruction"]
            expect(!h.schedulePostCompactResume(), "queue priority before schedule")
            expect(!h.resumeAfterSuccessfulCompaction(), "queue priority at execution")
            h.successTailProbe(wasProcessingOnEntry: false); await settle(h)
            expect(h.resumed == 0 && h.drained == 1, "success tail drains new queue")
            expect(h.compactionResumeTicket == nil, "queue supersedes ticket")
        }
        do {
            let h = makeHarness(); expect(h.schedulePostCompactResume(), "schedule before new queue")
            h.promptQueue = ["arrived during handoff"]; await settle(h)
            expect(h.resumed == 0, "new queue prevents handoff")
        }
        do {
            let h = makeHarness(); h.isProcessing = true
            let original = Task { @MainActor in }; h.currentTask = original
            h.successTailProbe(wasProcessingOnEntry: true)
            expect(!h.postCompactDrainPending && h.resumed == 0, "in-loop does not schedule or replace task")
            await original.value
        }
        do {
            let h = makeHarness(); h.successTailProbe(wasProcessingOnEntry: false)
            await settle(h); expect(h.resumed == 1 && h.drained == 0, "empty queue success resumes once")
        }
        let badPairs: [(String, [AgentMessage])] = [
            ("pending", [AgentMessage(role: .assistant, parts: [call("a")], dbMessageId: "p")]),
            ("orphan", [AgentMessage(role: .user, parts: [result("a")], dbMessageId: "o")]),
            ("duplicate pending", [AgentMessage(role: .assistant, parts: [call("a"), call("a")], dbMessageId: "d")]),
            ("duplicate result", [AgentMessage(role: .assistant, parts: [call("a"), result("a"), result("a")], dbMessageId: "d")])
        ]
        for (name, history) in badPairs {
            let h = makeHarness(); h.agentHistory.insert(contentsOf: history, at: 2); h.armForTest()
            h.cachedLatestMarker?.id = "after-pair-check"
            expect(h.currentCompactionResumeTicket() == nil, "bad pair invalidates the live content fingerprint before handoff")
            expect(!h.resumeAfterSuccessfulCompaction(), "reject " + name)
        }
        do {
            for badStatus in [FixtureToolBlock.Status.running, .streaming(bytes: 12), .cancelled] {
                let h = makeHarness()
                h.messages[3].blocks = [FixtureToolBlock(toolUseId: "t3", toolStatus: badStatus)]
                expect(h.compactionResumeTarget() == nil, "incomplete tool status clears target")
                expect(!h.resumeAfterSuccessfulCompaction(), "incomplete tool status blocks resume")
            }
            let nilBlock = makeHarness()
            nilBlock.messages[3].blocks = [FixtureToolBlock(toolUseId: "t4", toolStatus: nil)]
            expect(nilBlock.compactionResumeTarget() == nil, "nil tool status clears target")
            expect(!nilBlock.resumeAfterSuccessfulCompaction(), "nil tool status blocks resume")

            let paired = makeHarness()
            paired.messages[3].blocks = [
                FixtureToolBlock(toolUseId: "t1", toolStatus: .success),
                FixtureToolBlock(toolUseId: "t2", toolStatus: .failed(message: "exit 1")),
            ]
            expect(paired.compactionResumeTarget() != nil, "paired success and failed(message:) tools keep target")
            expect(paired.resumeAfterSuccessfulCompaction(), "paired success and failed(message:) tools may resume")
        }
        do {
            let h = makeHarness()
            h.helperConfig = "helper"; h.invalidateCompactionResume(); h.armForTest()
            expect(h.compactionResumeTicket == nil, "helper must not arm")
            h.helperConfig = nil; h.remoteDeviceId = "remote"; h.armForTest()
            expect(h.compactionResumeTicket == nil, "remote must not arm")
        }
    }
    // Strict desired safety properties. These intentionally fail while the
    // production pending-only implementation accepts completed duplicate IDs.
    @MainActor static func knownDefects() {
        let h = makeHarness()
        h.agentHistory.insert(AgentMessage(role: .assistant,
            parts: [call("repeat|a"), result("repeat"), call("repeat|b"), result("repeat")],
            dbMessageId: "duplicate-completed"), at: 2)
        h.armForTest()
        h.cachedLatestMarker?.id = "after-duplicate-check"
        expect(h.currentCompactionResumeTicket() == nil, "completed duplicate call IDs invalidate the task content and pairing lease")
        expect(!h.resumeAfterSuccessfulCompaction(), "completed duplicate call ID must be rejected")
        let target = makeHarness()
        target.agentHistory[1].parts = [result("orphan")]
        expect(target.compactionResumeTarget() == nil, "orphan result cannot enter summarized prefix")
    }
    // Actual pre-run Task bodies, not a rewritten model of the guards. These
    // exercise scope changes at two controlled platform suspension boundaries.
    @MainActor static func preflight() async {
        let changes: [(String, @MainActor (ResumeHarness) -> Void)] = [
            ("Stop", { $0.stopBoundary() }),
            ("session", { $0.sessionId = "changed" }),
            ("run", { $0.learnedTurnRunToken = UUID() }),
            ("new work epoch", { $0.invalidateCompactionResume() }),
            ("binding", { _ in ProviderConfigStore.shared.bindings["s"] = SessionModelBinding(value: "changed") }),
            ("config", { _ in ProviderConfigStore.shared.configRevision += 1 }),
            ("auth", { _ in ProviderConfigStore.shared.authRevision += 1 }),
            ("model", { $0.pendingModelSwitch = true })
        ]
        for unanswered in [false, true] {
            for boundary in ["kernel", "acquire"] {
                for (name, mutate) in changes {
                    let manager = SessionConcurrencyManager.shared; manager.reset()
                    let h = makeHarness()
                    if boundary == "kernel" { h.kernelStatus = .booting }
                    else { manager.hold = true }
                    if unanswered { h.scheduleUnansweredProbe() } else { h.scheduleProbe() }
                    if boundary == "kernel" { await Task.yield() }
                    else { await waitFor({ manager.acquireStarted }, "slot entry") }
                    mutate(h)
                    if boundary == "kernel" { h.kernelStatus = .ready }
                    else { manager.releaseWait() }
                    await settle(h)
                    expect(h.nativeRunCount == 0, "no run after \(name) at \(boundary), unanswered=\(unanswered)")
                    expect(manager.runningSessions.isEmpty, "slot released after invalid scope")
                }
            }
        }
        for unanswered in [false, true] {
            SessionConcurrencyManager.shared.reset(); let h = makeHarness()
            if unanswered { h.scheduleUnansweredProbe() } else { h.scheduleProbe() }
            await settle(h); expect(h.nativeRunCount == 1, "unchanged scope still runs once")
        }
    }
}
