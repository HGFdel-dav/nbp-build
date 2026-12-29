// Portable boundary DTOs and in-memory effects only. ACTUAL slots are verbatim
// production Swift. The loop, inline decision, ledger, dispatch, commit and
// post-tool transitions are NOT reimplemented here. No second drain() call.
/* SUPPORT */

// AgentContentPart/AgentMessage are the actual production DTO declarations above.
struct ToolSnapshot: Sendable {}
struct ToolSnapshotItem: Sendable {}
struct ToolCallStatus: Sendable {}
struct TokenUsage: Sendable {
    var inputTokens = 0, outputTokens = 0, cacheReadTokens = 0, cacheCreationTokens = 0
    var latestContextTokens: Int? = 0
}
enum UIRole { case user, assistant, compactDivider, systemInfo }
enum ToolStatus: Equatable {
    case streaming(bytes: Int)
    case running
    case success
    case failed(message: String)
    case cancelled
}
final class Block {
    let id = UUID()
    var toolUseId: String? = nil
    var toolStatus: ToolStatus? = nil
}
final class ChatMessage {
    let id = UUID()
    let role: UIRole
    var content: String
    var blocks: [Block]
    var isCompactedHistory = false, isQueued = false, isAwaitingModelResponse = true
    var error: String? = nil
    var usage = TokenUsage()
    var completedAt: Date? = nil
    var streamInterruptCount = 0
    init(role: UIRole, content: String = "", blocks: [Block] = []) {
        self.role = role; self.content = content; self.blocks = blocks
    }
}
struct RawMessage: Sendable { let id: String; let message: AgentMessage; let session: String? }
final class OrdinaryModelAttempt: @unchecked Sendable {}
struct SessionModelBinding: Sendable, Equatable { let id: String }
// FixtureModel/ModelEntry are declared by the shared synthetic scope boundary.
typealias FixtureEntry = ModelEntry
struct HelperConfig { var maxTurns: Int }
struct CompactMarker {
    var id: String
    var version = 2
    var lastCompactedMessageId: String?
}
struct QueuedPrompt { var deferUntilIdle = false }
enum Verdict { case ok, needsCompact, exhausted }
enum CompactOutcome: String { case success, failed, cancelled, skipped }
enum SettleStep { case sendWithinWindow, sendUncalibratedOnce, stop }
struct SettleResult {
    var step = SettleStep.stop
    struct Measurement { var history = 1, fixed = 0, ratio = 1.0 }
    var measurement = Measurement()
}
enum UIApplication {
    enum State: Sendable { case active }
    struct Application: Sendable { let applicationState = State.active }
    static let shared = Application()
}
func AppLocalized(_ value: String) -> String { value }
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var configRevision: UInt = 1, authRevision: UInt = 1
    func binding(for session: String) -> SessionModelBinding? { SessionModelBinding(id: session) }
    func entry(for id: String) -> FixtureEntry? { FixtureEntry() }
    func instance(for id: String) -> ProviderInstance? { ProviderInstance(id: id) }
    func inferenceConfig(for session: String) -> FixtureInference { FixtureInference(revision: configRevision) }
}
@MainActor final class ChatStore {
    static let shared = ChatStore()
    var rows: [RawMessage] = []
    var batches: [[RawMessage]] = []
    func appendMessages(_ batch: [RawMessage]) async { rows += batch; batches.append(batch) }
    func appendMessage(_ raw: RawMessage) async { rows.append(raw) }
    func messageSessionId(id: String) async -> String? {
        rows.first(where: { $0.id == id })?.session
    }
    func updateMessageErrorInfo(messageId: String, errorInfo: String?) async {}
    func reset() { rows = []; batches = [] }
}
actor BatchImageBudget {
    let strippedSoFar = 0
    init(initial: Int) {}
}
struct ToolExecOutcome: Sendable {
    let toolId: String, toolName: String
    let resultPart: AgentContentPart
    var snapshotEntry: (toolName: String, snapshot: ToolSnapshot)? = nil
    var snapshotItem: ToolSnapshotItem? = nil
    let cancelled: Bool
}
struct StreamResult {
    struct ToolEntry: @unchecked Sendable {
        let id: String, name: String
        let args: [String: Any]
        let blockIdx: Int
        let metadata: ToolCallMetadata?
        let inputChunkRing: [String]
    }
    var assistantText = "", spokenTextOffset = 0
    var toolEntries: [ToolEntry] = []
    var stopReason: AgentStopReason? = nil
    var reasoningContent: String? = nil
}
// Lossless local JSON fixture. The production codec runs on the SAME local
// history supplied to the fake raw boundary, not a made-up count of four.
enum BridgeWire {
    static func body(_ messages: [AgentMessage]) -> [String: Any] {
        var input: [[String: Any]] = []
        for message in messages {
            for part in message.parts {
                switch part {
                case .imageData: preconditionFailure("bridge has no image boundary")
                case .text(let text):
                    input.append(["type":"message", "role":message.role == .user ? "user":"assistant", "content":text])
                case .toolUse(let id, let name, let args, _):
                    let data = try! JSONSerialization.data(withJSONObject: args, options: [.sortedKeys])
                    input.append(["type":"function_call", "call_id":id, "name":name, "arguments":String(data:data,encoding:.utf8)!])
                case .toolResult(let id, _, let value, _, _, _, _, _, _):
                    input.append(["type":"function_call_output", "call_id":id, "output":value])
                }
            }
        }
        return ["model":"fixture", "input":input]
    }
    static func users(_ body: [String: Any]) -> [Int] {
        let input = body["input"] as! [[String: Any]]
        return input.indices.last(where: { input[$0]["role"] as? String == "user" }).map { [$0] } ?? []
    }
    static func results(_ messages: [AgentMessage]) -> [String] {
        messages.flatMap { msg in msg.parts.compactMap { part in
            if case .toolResult(let id, _, _, _, _, _, _, _, _) = part { return id }
            return nil
        } }
    }
}

typealias AIChatViewModel = BridgeVM
@MainActor final class BridgeVM {
    static let maxAgentTurns = 200, maxConcurrentTools = 10, maxInLoopCompactions = 3, kImageContextKeepCount = 20
    static var activeSessionId: String? = "bridge"
    var sessionId: String? = "bridge"
    var learnedTurnRunToken = UUID()
    var helperConfig: HelperConfig? = nil
    var remoteDeviceId: String? = nil
    var userDidCancel = false, pendingModelSwitch = false, isProcessing = true
    var autoCompactEnabled = true, didCheckAutoCompactOnEntry = false
    var folderRuntimeContext: FixtureFolder? = nil
    var memoryEnabled = true
    var effectiveSoulPrompt: String? = "fixture soul"
    func resolveCurrentEntry() -> ModelEntry? { ModelEntry() }
    // The real entry/compactAll implementations are tested by the separately
    // compiled resume fixture below; this bridge must not invoke fake versions.
    func autoCompactOnEntryIfNeeded() { preconditionFailure("entry belongs to native ticket fixture") }
    func compactAll() { preconditionFailure("entry belongs to native ticket fixture") }
    var isCompacting = false, isQueueBlockedByCompaction = false, postCompactDrainPending = false
    var promptQueue: [QueuedPrompt] = []
    var cachedLatestMarker: CompactMarker? = nil
    var canResume = false
    var currentTask: Task<Void, Never>? = nil
    var automaticStarts = 0, dispatches = 0, compacts = 0
    var effects: [String: Int] = [:]
    var commitObservedBeforeNext = false
    var lastHitTurnLimit = false
    var recordError: String? = nil
    var activeRun: ProviderTurnRun? = nil
    var activeTurnRecoveryRun: ProviderTurnRun? { activeRun }
/* ACTUAL_ORDINARY_TYPES */
/* ACTUAL_OWNER */
    var stopBeforeDispatch = false, stopInTool = false, failCore = false
    var simulateLateToken = false
    var inlineCount = 0, inlineFails = false
    var measured = 100
    var compactHook: (@MainActor () -> Void)? = nil
    var agentHistory: [AgentMessage]
    var messages = [ChatMessage(role: .user), ChatMessage(role: .assistant),
                    ChatMessage(role: .user), ChatMessage(role: .assistant)]
    var compactionQueueBlockedSessionId: String? = nil
    var committedBlockCount = 0, prevCommittedBlockCount = 0
    var commandCancelledByUser = false, streamingUIUpdatesSuspended = false
    var helperWrapUpRequested = false, delegationResultsMuted = false
    var pendingSteerMessages: [String] = []
    let controls: Controls
    let provider: OpenAIAgentProvider

    init(_ plans: [Plan], history: [AgentMessage]? = nil) {
        let controls = Controls(); self.controls = controls
        self.agentHistory = history ?? BridgeTests.history()
        self.provider = OpenAIAgentProvider(plans, controls: controls)
        self.provider.provider.turnCompactionContext = ProviderTurnContext(seed: UUID().uuidString,
            entryId: "fixture", confirm: { controls.confirmed }, validate: { controls.valid && controls.confirmed })
    }
    static func imageFocus(for session: String) -> UInt64? { _ = session; return nil }
/* ACTUAL_ORDINARY_STEP */
/* ACTUAL_RESUME_REGION */
/* ACTUAL_PAIRING_KEY */
/* ACTUAL_USER_BUBBLE */
/* ACTUAL_TARGET */
    func schedulePostCompactDrain() {}
    func resume(afterCompaction: Bool, inheritedTaskBudget: ProviderTurnTaskBudget? = nil) {
        precondition(afterCompaction && inheritedTaskBudget != nil)
        automaticStarts += 1
        currentTask = Task { @MainActor in
            do { try await self.runAgentLoop(inheritedTaskBudget: inheritedTaskBudget) }
            catch { self.recordError = String(describing: error) }
        }
    }
    func noteContextOverflow(errorText: String, modelId: String?) {}
/* ACTUAL_RESUME_WRAPPER */
    func runAgentLoopCore(resumingAt existingMsgIdx: Int? = nil, committedBlocks: Int? = nil,
                          taskBudget: ProviderTurnTaskBudget, taskToken: UUID) async throws {
        learnedTurnRunToken = taskToken
        if failCore { throw ProviderTurnLimitRejection(limit: nil).stopped(.historyBudget) }
        let learnedRun = ProviderTurnRun(session: sessionId, usesContinuation: true, taskBudget: taskBudget,
            notice: { [weak self] scope, before, after in
                guard let self else { return }
                self.controls.notices.append((scope,before,after))
                _ = self.controls.receipts.save(session: self.controls.receiptSession, scope: scope, before: before, after: after)
                if self.stopBeforeDispatch { self.userDidCancel = true; self.controls.ownsTurn = false }
            }, enabled: { [weak self] in self?.userDidCancel == false },
            ownsTurn: { [weak self] in self?.userDidCancel == false }, compact: { _ in nil })
        activeRun = learnedRun
        defer { activeRun = nil }
/* ACTUAL_LOOP_BUDGET */
        var compactionsThisLoop = 0, budgetCompactionsThisLoop = 0
        var budgetCompactionMadeNoProgress = false, lastInLoopCompactionMadeNoProgress = false
        let budgetProtectedRawId = agentHistory.last(where: { Self.isUserBubbleEntry($0) })?.dbMessageId
        var sentPastExtrapolatedLimitThisLoop = false
        var msgIdx = messages.count - 1
        var runMsgId = messages[msgIdx].id
        var committedBlockCount = 0
        var turnUsage = TokenUsage()
        let activeGroupId: String? = nil
        let activeEntryId: String? = "fixture"
        let entry = FixtureEntry(), activeModel = FixtureModel()
        let tools: [AgentToolDefinition] = []
        var toolSnapshots: [ToolSnapshotItem] = []
/* ACTUAL_LOOP_HEADER */
            try Task.checkCancellation()
            if userDidCancel { throw CancellationError() }
/* ACTUAL_INLINE */
/* ACTUAL_RETRY_LOCALS */
            dispatches += 1
            learnedRun.beginStream()
            let streamResult = try await ProviderTurnRun.$current.withValue(learnedRun) {
                let stream = try await provider.streamAgentMessageClamped(messages: agentHistory, systemPrompt: nil,
                    tools: [], maxTokens: 100, thinkingLevel: .off)
                return try await consume(stream)
            }
            let assistantText = streamResult.assistantText
            let toolEntries = streamResult.toolEntries
/* ACTUAL_LEDGER */
            let stopReason = streamResult.stopReason
            let sigMap: [String: String] = [:]
            var parts = toolEntries.map { AgentContentPart.toolUse(id: $0.id, name: $0.name, input: $0.args) }
            if !assistantText.isEmpty { parts.insert(.text(assistantText),at: 0) }
            let assistantMessage = AgentMessage(role: .assistant, parts: parts)
            let assistantAgentIdx = agentHistory.count
            agentHistory.append(assistantMessage)
/* ACTUAL_NO_TOOLS */
/* ACTUAL_TOOLS */
/* ACTUAL_TURN_LIMIT */
        lastHitTurnLimit = hitTurnLimit
        if simulateLateToken {
            activeCompactionTaskToken = UUID()
            activeCompactionTaskBudget = ProviderTurnTaskBudget()
        }
    }
    // Side-effect boundary only: counters, ordered in-memory persistence, UI no-ops.
    func executeSingleToolUse(tu: StreamResult.ToolEntry, msgIdx: Int, tools: [AgentToolDefinition], batchBudget: BatchImageBudget) async -> ToolExecOutcome {
        if userDidCancel || Task.isCancelled {
            return ToolExecOutcome(toolId: tu.id, toolName: tu.name,
                resultPart: .toolResult(id: tu.id, name: tu.name, content: "cancelled", isError: true), cancelled: true)
        }
        effects[tu.id, default: 0] += 1
        if stopInTool { userDidCancel = true }
        return ToolExecOutcome(toolId: tu.id, toolName: tu.name,
            resultPart: .toolResult(id: tu.id, name: tu.name, content: "stored:" + tu.id, isError: false), cancelled: false)
    }
    func consume(_ stream: AsyncThrowingStream<AgentStreamEvent, Error>) async throws -> StreamResult {
        var result = StreamResult()
        for try await event in stream {
            switch event {
            case .textDelta(let value): result.assistantText += value
            case .toolCallComplete(let id, let name, let args, let metadata):
                let blockIdx = result.toolEntries.count
                let harvestedRing: [String] = []
/* ACTUAL_TOOL_COLLECT */
            case .done(let reason):
/* ACTUAL_DONE */
            default: break
            }
        }
        try Task.checkCancellation()
        return result
    }
    func compactBefore(_ id: UUID, allowDuringProcessing: Bool, explicitRawAnchor: String?) async -> CompactOutcome {
        precondition(allowDuringProcessing && isProcessing)
        compacts += 1; inlineCount -= 1
        compactHook?()
        if userDidCancel { return .cancelled }
        if inlineFails { return .failed }
        measured -= 1
        return .success
    }
    func checkContextBeforeSend(site: String) -> Verdict { inlineCount > 0 ? .needsCompact : .ok }
    func shouldCompactForBudget() -> Bool { false }
    func measureOutboundContextTokens() -> Int { measured }
    func settleWithoutCompacting() -> SettleResult { SettleResult() }
    func appendSystemInfo(_ value: String, icon: String) {}
    func buildRawMessage(_ message: AgentMessage, thoughtSignatures: [String: String] = [:],
                         snapshots: [String: (toolName: String, snapshot: ToolSnapshot)] = [:],
                         toolStatuses: [String: String] = [:]) async -> RawMessage? {
        RawMessage(id: UUID().uuidString, message: message, session: sessionId)
    }
    func persistAgentMessage(_ message: AgentMessage, tokenUsage: TokenUsage, thoughtSignatures: [String: String],
                             streamInterruptCount: Int, modelEntryId: String?) async -> String? {
        let row = RawMessage(id: UUID().uuidString, message: message, session: sessionId)
        await ChatStore.shared.appendMessage(row); return row.id
    }
    func injectQueuedPromptsAsNewTurn(msgIdx: inout Int, committedBlockCount: inout Int, turnUsage: TokenUsage) async -> Bool { false }
    func effectiveContextWindow(for model: FixtureModel) -> Int { 10000 }
    func estimateContextTokens() -> Int { 1 }
    func speakQueued(_ text: String) {}
    func publishContextUsage() {}
    func waitIfBackgroundSuspended() async {}
    func waitIfBrowserTakeover() async {}
    func run(_ budget: ProviderTurnTaskBudget? = nil) async {
        do { try await runAgentLoop(inheritedTaskBudget: budget) }
        catch { recordError = String(describing: error) }
    }
}

@MainActor @main struct BridgeTests {
    static var assertions = 0
    static var labels = Set<String>()
    static func check(_ value: Bool, _ label: String) {
        precondition(value, label); assertions += 1
    }
    static func receipt(_ label: String) {
        precondition(labels.insert(label).inserted, "duplicate case")
        print("CASE PASS: " + label)
    }
    static func history() -> [AgentMessage] {
        var result = [AgentMessage(role: .user, parts: [.text("earlier task")], dbMessageId: "old-u")]
        for n in 0..<110 { result.append(AgentMessage(role: .assistant,parts:[.text("old reply")],dbMessageId:"old-\(n)")) }
        result.append(AgentMessage(role: .user, parts: [.text("current unfinished task")],dbMessageId:"task"))
        return result
    }
    static func tools(_ rows: [RawMessage]) -> [String] { BridgeWire.results(rows.map(\.message)) }
    static func main() async {
        defer { RuntimeStorage.defaults.removePersistentDomain(forName: RuntimeStorage.name) }
        do {
            ChatStore.shared.reset()
            let vm = BridgeVM([.reject,.tools,.normal])
            vm.provider.onOpen = {
                if vm.provider.records.count == 2 {
                    vm.commitObservedBeforeNext = Set(tools(ChatStore.shared.rows)) == Set(["a","b"])
                }
            }
            await vm.run()
            check(vm.recordError == nil && vm.provider.records.count == 3, "rejection -> rewritten tools -> automatic next request")
            check(vm.dispatches == 2 && vm.automaticStarts == 0, "one original task, no manual second drain")
            check(vm.effects == ["a":1,"b":1], "effects each once")
            check(vm.commitObservedBeforeNext, "saved results visible before next model request")
            check(vm.provider.sentResults.last == ["b","a"], "completed tool order preserved in next payload")
            check(vm.controls.notices.count == 1 && vm.controls.receiptCount == 1, "one current reply receipt")
            check(!vm.lastHitTurnLimit && !vm.canResume, "normal finish not interrupted")
            check(vm.activeCompactionTaskBudget == nil && vm.activeCompactionTaskToken == nil, "own token destroyed on unwind")
            receipt("turn105_tools_store_auto_next")
        }
        do {
            ChatStore.shared.reset()
            let vm = BridgeVM([.normal]); vm.inlineCount = 1
            let b = ProviderTurnTaskBudget(); b.recordTurns(199)
            await vm.run(b)
            check(vm.compacts == 1 && vm.dispatches == 1 && vm.automaticStarts == 0, "inline compact stays in same production loop")
            check(b.turns == 200 && !vm.lastHitTurnLimit && vm.recordError == nil, "200th normal reply succeeds; maintenance does not spend turn")
            receipt("inline_compact_turn200_text")
        }
        do {
            ChatStore.shared.reset()
            let vm = BridgeVM([.tools,.normal]); let b = ProviderTurnTaskBudget(); b.recordTurns(199)
            await vm.run(b)
            check(vm.dispatches == 1 && b.turns == 200 && vm.lastHitTurnLimit, "200th tools commit once without 201st")
            check(vm.effects.count == 2 && tools(ChatStore.shared.rows).count == 2, "cap preserves finished tools")
            receipt("turn200_tools_cap")
        }
        let invalid: [(String, Plan)] = [("reject_after_thinking",.postReasoningReject),
            ("reject_after_usage",.postUsageReject),("reject_after_tool_start",.postToolReject),
            ("reject_after_text",.postTextReject),("tools_done_then_stream_tail_error",.toolsThenError),
            ("duplicate_tool",.duplicateTool),("incomplete_tool",.incompleteTool)]
        for (label,plan) in invalid {
            ChatStore.shared.reset()
            let vm = BridgeVM([.reject,plan,.normal]); await vm.run()
            check(vm.recordError != nil && vm.effects.isEmpty, "partial or invalid tool stream cannot execute")
            check(vm.provider.records.count == 2 && vm.controls.notices.isEmpty, "no replay or success receipt after broken stream")
            receipt(label)
        }
        do {
            ChatStore.shared.reset()
            let vm = BridgeVM([.reject,.tools,.fail]); await vm.run()
            check(vm.effects == ["a":1,"b":1] && vm.recordError != nil, "next request failure cannot replay tools or hide error")
            check(tools(ChatStore.shared.rows).count == 2 && vm.controls.notices.count == 1, "past receipt preserves error and saved results")
            receipt("next_request_failure_keeps_tools_and_error")
        }
        do {
            ChatStore.shared.reset()
            let vm = BridgeVM([.reject,.tools,.normal]); vm.stopBeforeDispatch = true; await vm.run()
            check(vm.effects.isEmpty && vm.provider.records.count == 2, "Stop after receipt before dispatch")
            receipt("stop_after_receipt_before_dispatch")
        }
        do {
            ChatStore.shared.reset()
            let vm = BridgeVM([.reject,.tools,.normal]); vm.stopInTool = true; await vm.run()
            check(vm.effects.values.reduce(0,+) == 1 && vm.provider.records.count == 2, "Stop during batch prevents next request")
            check(tools(ChatStore.shared.rows).count == 2, "completed and cancelled outcomes persisted")
            receipt("stop_during_batch")
        }
        do {
            let vm = BridgeVM([.normal]); vm.inlineCount = 1; vm.compactHook = { vm.userDidCancel = true }
            await vm.run(); check(vm.dispatches == 0, "Stop during inline compaction stays stopped")
            receipt("stop_during_inline_compaction")
        }
        do {
            let vm = BridgeVM([.normal]); vm.failCore = true
            await vm.run()
            check(vm.compactionResumeTicket != nil && vm.activeCompactionTaskBudget == nil, "catch signs ticket before owning token is destroyed")
            check(vm.compactionResumeTicket?.taskBudget.turns == 0, "ticket retains task budget reference")
            receipt("catch_ticket_then_token_destroyed")
        }
        do {
            let vm = BridgeVM([.normal]); vm.simulateLateToken = true; await vm.run()
            check(vm.activeCompactionTaskBudget != nil && vm.activeCompactionTaskToken != nil, "old defer cannot destroy replacement task token")
            receipt("old_token_cannot_clear_new_task")
        }
        do {
            let shared = ProviderTurnTaskBudget()
            let a = ProviderTurnRun(taskBudget:shared,enabled:{true},compact:{_ in nil})
            let b = ProviderTurnRun(taskBudget:shared,enabled:{true},compact:{_ in nil})
            check(a.takeRecovery() && !b.takeRecovery(), "recovery not reset across resume run")
            check(shared.takeHandoff() && !shared.takeHandoff(), "one automatic handoff")
            receipt("shared_resume_recovery_and_handoff_budget")
        }
        check(labels.count == 17, "all fixed cases ran")
        check(assertions == 38, "all fixed assertions ran")
        print("BRIDGE RECEIPT cases=\(labels.count) assertions=\(assertions)")
    }
}
