// Intended native compilation with production branch and engine: Swift 5/6.
// Fake raw is NOT networking: it records synthetic wire counts before returning
// a fixed plan. The below-trigger history is also validated by the actual codec;
// this does not make the synthetic raw boundary a transport integration test.
import Foundation
import CryptoKit

enum RuntimeStorage {
    static let name = "TurnContinuationRuntime." + UUID().uuidString
    static var defaults: UserDefaults { UserDefaults(suiteName: name)! }
}
struct AppLogger: Sendable {
    init(category: String) {}
    func info(_ value: String) {}
    func error(_ value: String) {}
}
let logger = AppLogger(category: "RuntimeFixture")
enum TestRole: Sendable { case user, assistant }
enum TestPart: Sendable {
    case text(String)
    case toolUse(String, String, String, Bool)
    case toolResult(String, String, String, Bool, Data?, String?, String?, String?, Bool)
}
struct AgentMessage: Sendable {
    let role: TestRole
    var parts: [TestPart] = []
}
struct AgentToolDefinition: Sendable {}
enum ThinkingLevel: Sendable { case off }
enum AgentStopReason: Sendable { case endTurn, toolUse, maxTokens, refusal }
enum AgentBlockStart: Sendable { case text, toolUse(id: String, name: String) }
struct ToolCallMetadata: Sendable {}
enum AgentStreamEvent: @unchecked Sendable {
    case textDelta(String), thinkingDelta(String), usage(Int), done(AgentStopReason)
    case contentBlockStart(AgentBlockStart), toolInputDelta(name: String, accumulated: String)
    case toolCallComplete(id: String, name: String, args: [String: Any], metadata: ToolCallMetadata?)
}
enum LLMError: Error, Sendable {
    case transientError(message: String, statusCode: Int?)
    case networkError(underlying: Error), decodingError(underlying: Error)
    case providerError(message: String)
    var httpStatusCode: Int? {
        if case .transientError(_, let code) = self { return code }
        return nil
    }
}
enum ProviderChatAPIFormat: Sendable { case responses, chatCompletions }
struct ChatContext: Sendable {
    let scope: String
    let initial: ProviderChatAPIFormat
    let workingFormat: ProviderChatAPIFormat? = nil
}
struct ProviderChatAPIHistory: Sendable {
    static let shared = Self()
    func cached(_ scope: String) -> ProviderChatAPIFormat? { nil }
}
final class FakeProvider: @unchecked Sendable {
    var turnCompactionContext: ProviderTurnContext?
    var chatAPIContext: ChatContext?
    var usesChatCompletionsAPI = false
}
struct FakeError: Error, Sendable {}

/* ACTUAL_ENGINE */
/* ACTUAL_CODEC */

@MainActor final class Controls {
    var enabled = true, valid = true, confirmed = true, ownsTurn = true, pendingSwitch = false
    var summaries = 0
    var notices: [(String, Int, Int)] = []
    let receiptSession = UUID().uuidString
    let receipts = ProviderTurnContinuationReceipts(defaults: RuntimeStorage.defaults)
    var receiptCount: Int { receipts.records(for: receiptSession).count }
}
enum Plan: Sendable {
    case reject, normal, tools, partial, reasoningOnly, length, empty, refusal
    case oldTool, brokenNetwork, serverBusy
    case orphanTool, duplicateTool, incompleteTool, fail
    case postReasoningReject, postUsageReject, postToolReject, postTextReject
    case disable, invalidate, unconfirm, cancel, lostOwner, pendingSwitch, disableTools, pendingSwitchTools
}
struct WireRecord: Sendable {
    let endpoint: String
    let force: Bool, active: Bool, anticipated: Bool, rewritten: Bool
    let before: Int, after: Int
}
final class OpenAIAgentProvider: @unchecked Sendable {
    let provider = FakeProvider()
    let controls: Controls
    var plans: [Plan]
    var records: [WireRecord] = []
    // Deliberately differs from AgentMessage count (100) to prove metadata use.
    let wireBefore: Int
    init(_ plans: [Plan], controls: Controls, before: Int = 137) {
        self.plans = plans; self.controls = controls; self.wireBefore = before
    }
    /* ACTUAL_BRANCH */
    private func streamAgentMessageUncompacted(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        try await fakeRaw(endpoint: "ordinary")
    }
    private func streamResponsesAPI(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        try await fakeRaw(endpoint: "responses")
    }
    private func streamChatCompletions(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        preconditionFailure("continuation fixture must never route to chat")
    }
    private func fakeRaw(endpoint: String) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        guard let state = ProviderTurnRun.continuationRequest,
              let run = ProviderTurnRun.current,
              let context = provider.turnCompactionContext else { preconditionFailure("missing task-local request") }
        let scope = context.scope(responses: true)
        let active = run.continuationActive(scope)
        let anticipated = ProviderTurnHistory.shared.row(scope)?.continuationTrigger.map { wireBefore >= $0 } ?? false
        let rewrite = state.forceRewrite || active || anticipated
        let after = rewrite ? 4 : wireBefore
        state.record(before: wireBefore, after: after, rewritten: rewrite)
        if rewrite {
            run.markRewritingStream()
            run.activateContinuation(scope)
        }
        records.append(WireRecord(endpoint: endpoint, force: state.forceRewrite, active: active,
            anticipated: anticipated, rewritten: rewrite, before: wireBefore, after: after))
        let plan = plans.isEmpty ? Plan.fail : plans.removeFirst()
        var rejection = ProviderTurnLimitRejection(limit: 100); rejection.responses = true
        if case .reject = plan { throw rejection }
        if case .fail = plan { throw FakeError() }
        if case .serverBusy = plan {
            state.step("http", http: 503)
            throw LLMError.providerError(message: "fixture")
        }
        switch plan {
        case .disable, .disableTools: await MainActor.run { controls.enabled = false }
        case .pendingSwitch, .pendingSwitchTools: await MainActor.run { controls.pendingSwitch = true }
        case .lostOwner: await MainActor.run { controls.ownsTurn = false }
        case .invalidate: await MainActor.run { controls.valid = false }
        case .unconfirm: await MainActor.run { controls.confirmed = false }
        case .cancel: withUnsafeCurrentTask { $0?.cancel() }
        default: break
        }
        return AsyncThrowingStream { output in
            func start(_ id: String) { output.yield(.contentBlockStart(.toolUse(id: id, name: "synthetic"))) }
            func complete(_ id: String) { output.yield(.toolCallComplete(id: id, name: "synthetic", args: [:], metadata: nil)) }
            switch plan {
            case .normal, .disable, .invalidate, .unconfirm, .cancel, .lostOwner, .pendingSwitch:
                output.yield(.textDelta("synthetic answer")); output.yield(.done(.endTurn))
            case .tools, .disableTools, .pendingSwitchTools:
                start("a"); start("b"); output.yield(.toolInputDelta(name: "synthetic", accumulated: "{}"))
                complete("b"); complete("a"); output.yield(.done(.toolUse))
            case .partial: output.yield(.textDelta("partial"))
            case .reasoningOnly: output.yield(.thinkingDelta("synthetic")); output.yield(.done(.endTurn))
            case .empty: output.yield(.textDelta(" \n")); output.yield(.done(.endTurn))
            case .length: output.yield(.textDelta("cut off")); output.yield(.done(.maxTokens)); output.yield(.done(.endTurn))
            case .refusal: output.yield(.textDelta("refused")); output.yield(.done(.refusal))
            case .orphanTool: start("a"); complete("b"); output.yield(.done(.toolUse))
            case .duplicateTool: start("a"); complete("a"); complete("a"); output.yield(.done(.toolUse))
            case .incompleteTool: start("a"); output.yield(.done(.toolUse))
            case .postReasoningReject: output.yield(.thinkingDelta("")); output.finish(throwing: rejection); return
            case .postUsageReject: output.yield(.usage(0)); output.finish(throwing: rejection); return
            case .oldTool:
                start("done|different"); complete("done|different"); output.yield(.done(.toolUse))
            case .brokenNetwork:
                output.yield(.textDelta("partial"))
                output.finish(throwing: LLMError.networkError(underlying: URLError(.networkConnectionLost))); return
            case .postToolReject: start("a"); output.finish(throwing: rejection); return
            case .postTextReject: output.yield(.textDelta("partial")); output.finish(throwing: rejection); return
            default: preconditionFailure("unexpected synthetic plan")
            }
            output.finish()
        }
    }
}

@MainActor
@main struct TurnContinuationRuntime {
    static var assertions = 0
    static var scenarios = 0
    static func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        precondition(condition(), label); assertions += 1
    }
    static func messages() -> [AgentMessage] {
        Array(repeating: AgentMessage(role: .assistant), count: 99) + [
            AgentMessage(role: .assistant, parts: [.toolUse("done|original", "sample", "{}", false)]),
            AgentMessage(role: .user, parts: [.toolResult("done", "sample", "ok", false, nil, nil, nil, nil, false)])]
    }
    static func belowTriggerBody() -> [String: Any] {
        // Two real user tasks: eight foldable old replies, then four native-tail
        // replies. The production codec must reduce 12 -> 4, below trigger 90.
        let oldTask: [String: Any] = ["type": "message", "role": "user", "content": "old task"]
        let oldReply: [String: Any] = ["type": "message", "role": "assistant", "content": "old reply"]
        let currentTask: [String: Any] = ["type": "message", "role": "user", "content": "continue current task"]
        let currentReply: [String: Any] = ["type": "message", "role": "assistant", "content": "current reply"]
        let input = [oldTask] + Array(repeating: oldReply, count: 8)
            + [currentTask] + Array(repeating: currentReply, count: 4)
        return ["model": "synthetic", "input": input]
    }
    static func context(_ label: String, _ controls: Controls) -> ProviderTurnContext {
        ProviderTurnContext(seed: RuntimeStorage.name + label, entryId: "synthetic", confirm: { controls.confirmed }, validate: { controls.valid && controls.confirmed })
    }
    static func run(_ controls: Controls) -> ProviderTurnRun {
        ProviderTurnRun(session: "synthetic", usesContinuation: true,
            notice: { scope, before, after in
                controls.notices.append((scope, before, after))
                check(controls.receipts.save(session: controls.receiptSession, scope: scope, before: before, after: after) != nil, "receipt save/readback")
            },
            enabled: { controls.enabled && !controls.pendingSwitch },
            ownsTurn: { controls.ownsTurn },
            compact: { _ in controls.summaries += 1; return nil })
    }
    static func drain(_ agent: OpenAIAgentProvider, _ run: ProviderTurnRun, expectAnswer: Bool = false) async -> Error? {
        do {
            try await ProviderTurnRun.$current.withValue(run) {
                let stream = try await agent.streamAgentMessageClamped(messages: messages(), systemPrompt: "synthetic", tools: [], maxTokens: 100, thinkingLevel: .off)
                var text = "", ends = 0
                for try await event in stream {
                    if case .textDelta(let delta) = event { text += delta }
                    if case .done(.endTurn) = event { ends += 1 }
                }
                if expectAnswer { check(text == "synthetic answer" && ends == 1, "full answer delivered exactly once") }
            }
            return nil
        } catch { return error }
    }
    static func errorStop(_ error: Error?, _ stop: ProviderTurnLimitRejection.Stop) -> Bool {
        (error as? ProviderTurnLimitRejection)?.stop == stop
    }
    static func row(_ context: ProviderTurnContext) -> ProviderTurnObservation? {
        ProviderTurnHistory.shared.row(context.scope(responses: true))
    }
    static func scenario(_ name: String) { scenarios += 1; print("CASE PASS: " + name) }
    static func main() async {
        defer { RuntimeStorage.defaults.removePersistentDomain(forName: RuntimeStorage.name) }
        do {
            var owners: [String: String] = [:]
            var unique = Set<String>()
            var items: [[String:Any]] = [["role":"user", "content":"original"]]
            for n in 0..<105 {
                let key = "call_\(n)_123456789012345678901234"
                let id = OpenAIAgentProvider.syntheticItemID(key, owners: &owners)
                check(unique.insert(id).inserted && id.hasPrefix("fc_") && id.count <= 64, "unique item label")
                check(id == OpenAIAgentProvider.syntheticItemID(key, owners: &owners), "stable on replay")
                items.append(["type":"reasoning", "summary":[] as [[String:Any]]])
                items.append(["type":"function_call", "name":"sample", "id":id, "call_id":key, "arguments":"{}"])
                items.append(["type":"function_call_output", "call_id":key, "output":"ok"])
            }
            do {
                let reduced = try ProviderTurnContinuationCodec.rewrite(["model":"synthetic", "input":items], responses:true, taskIndices:[0])
                check(reduced.before == 105 && reduced.after == 8, "105 complete groups with one common suffix")
            } catch { preconditionFailure("valid history blocked: \(error)") }
            scenario("105 groups with identical suffixes")
        }
        for plan in [Plan.oldTool, .brokenNetwork, .serverBusy] {
            let c = Controls(), r = run(c), a = OpenAIAgentProvider([.reject, plan, .normal], controls:c)
            a.provider.turnCompactionContext = context("replay-\(plan)", c)
            let err = await drain(a, r) as? ProviderTurnLimitRejection
            check(a.records.count == 2 && a.plans.count == 1 && c.notices.isEmpty, "failed recovery is terminal")
            switch plan {
            case .oldTool: check(err?.stop == .brokenTools, "resource suffix cannot give new identity")
            case .brokenNetwork: check(err?.stop == .partialReply && err?.exposedOutput == true && err?.causeCode == -1005, "partial network error")
            default: check(err?.stop == .retryFailed && err?.httpStatus == 503, "HTTP status separate from cause")
            }
            scenario("terminal \(plan)")
        }
        do {
            let c = Controls(), r = run(c), a = OpenAIAgentProvider([.reject, .normal, .reject, .normal], controls:c)
            a.provider.turnCompactionContext = context("first-channel", c)
            let first = await drain(a, r)
            r.beginStream()
            check(first == nil && !r.isRewritingStream() && r.hasSpentRecovery(), "new stream keeps spent budget")
            a.provider.turnCompactionContext = context("fallback-channel", c)
            let second = await drain(a, r)
            check(errorStop(second, .recoveryUsed) && a.records.count == 3 && !a.records[2].rewritten, "no second recovery on fallback")
            scenario("same run different provider")
        }
        do {
            let c = Controls(), ctx = context("unobserved", Controls())
            let a = OpenAIAgentProvider([.normal], controls: c), r = run(c)
            a.provider.turnCompactionContext = ctx
            let error = await drain(a, r)
            check(error == nil && a.records.count == 1, "unobserved sends once")
            check(!a.records[0].rewritten && !r.hasSpentRecovery(), "unobserved never rewrites")
            check(row(ctx) == nil && (c.notices.isEmpty && c.receiptCount == 0) && c.summaries == 0, "unobserved no proof or summary")
            scenario("unobserved no rewrite")
        }
        do {
            let c = Controls(), r = run(c), ctx = context("complete-text", c)
            let a = OpenAIAgentProvider([.reject, .normal], controls: c)
            a.provider.turnCompactionContext = ctx
            let error = await drain(a, r)
            check(error == nil && a.records.count == 2, "one refusal, one retry")
            check(a.records.map { $0.endpoint } == ["ordinary", "responses"], "retry uses Responses")
            check(!a.records[0].rewritten && a.records[1].force && a.records[1].rewritten, "retry forces rewrite")
            check(r.hasSpentRecovery() && c.summaries == 0, "no AI summary")
            check(row(ctx)?.rejectedCount == 137 && row(ctx)?.continuationVerified == true, "wire count and continuation verified")
            check(row(ctx)?.verified == false && row(ctx)?.trigger == nil, "no legacy summary verification")
            check((c.notices.count == 1 && c.receiptCount == 1) && c.notices[0].1 == 137 && c.notices[0].2 == 4, "one notice uses wire before/after")
            check(c.notices[0].0 == ctx.scope(responses: true), "notice scoped")
            // Use real, reducible history below the learned trigger, not an
            // invented count that a production codec could never rewrite.
            let lowBody = belowTriggerBody()
            let lowBefore = ProviderTurnContinuationCodec.count(body: lowBody, responses: true)
            do {
                let reduced = try ProviderTurnContinuationCodec.rewrite(lowBody, responses: true, taskIndices: [9])
                check(lowBefore == 12 && reduced.before == lowBefore && reduced.after == 4, "below-trigger history really reduces 12 to 4")
            } catch { preconditionFailure("below-trigger fixture must be valid and reducible: \(error)") }
            check(row(ctx)?.continuationTrigger == 90 && lowBefore < row(ctx)!.continuationTrigger!, "history stays below actual learned trigger")
            let proofID = row(ctx)!.observationId
            // Negative control: the same learned scope below its trigger in a
            // fresh run cannot rewrite, spend recovery, or produce a receipt.
            let idleRun = run(c)
            let idleAgent = OpenAIAgentProvider([.normal], controls: c, before: lowBefore)
            idleAgent.provider.turnCompactionContext = ctx
            let idle = await drain(idleAgent, idleRun)
            check(idle == nil && idleAgent.records.count == 1, "fresh below-trigger sends once")
            check(!idleAgent.records[0].active && !idleAgent.records[0].anticipated && !idleAgent.records[0].force && !idleAgent.records[0].rewritten, "fresh below-trigger has no rewrite authority")
            check(!idleRun.hasSpentRecovery() && !idleRun.continuationActive(ctx.scope(responses: true)), "fresh below-trigger leaves recovery and activation untouched")
            check(row(ctx)?.observationId == proofID && c.notices.count == 1 && c.receiptCount == 1 && c.summaries == 0, "fresh below-trigger adds no evidence, receipt, or summary")
            // A later tool loop in this SAME run must stay rewritten and not notify twice.
            let activeAgent = OpenAIAgentProvider([.normal], controls: c, before: lowBefore)
            activeAgent.provider.turnCompactionContext = ctx
            let again = await drain(activeAgent, r)
            check(again == nil && activeAgent.records.count == 1 && activeAgent.records[0].rewritten, "same scope remains active")
            // Production initializes rewriting from continuationActive(scope),
            // then passes that value into the request's forceRewrite flag.
            check(activeAgent.records[0].active && !activeAgent.records[0].anticipated && activeAgent.records[0].force && activeAgent.records[0].force == activeAgent.records[0].active, "active scope rewrites even below learned trigger")
            check(activeAgent.records[0].before == lowBefore && activeAgent.records[0].after == 4 && r.hasSpentRecovery(), "active below-trigger rewrite preserves reduced count and spent recovery")
            check((c.notices.count == 1 && c.receiptCount == 1) && c.summaries == 0, "notice at most once per scope")
            // New scope and endpoint cannot inherit the active/learned proof.
            let other = context("different-scope", c)
            a.provider.turnCompactionContext = other; a.plans = [.normal]
            let isolated = await drain(a, r)
            check(isolated == nil && a.records.last?.rewritten == false, "different scope isolated")
            check(!r.continuationActive(other.scope(responses: true)) && row(other) == nil, "no inherited observation")
            check(a.records.last?.force == false && a.records.last?.active == false && a.records.last?.anticipated == false, "different scope has no rewrite authority")
            check(!r.continuationActive(ctx.scope(responses: false)), "endpoint scope isolated")
            // A fresh run can anticipate only independently verified continuation.
            a.provider.turnCompactionContext = ctx; a.plans = [.normal]
            let fresh = run(c)
            let anticipated = await drain(a, fresh)
            check(anticipated == nil && a.records.last?.anticipated == true, "verified continuation anticipates")
            check(a.records.last?.force == false && a.records.last?.active == false && a.records.last?.rewritten == true && c.notices.count == 2, "fresh run has own notice")
            scenario("complete text; continuation only; same/different scopes; learned next run")
        }
        do {
            let c = Controls(), ctx = context("complete-tools", c), r = run(c)
            let a = OpenAIAgentProvider([.reject, .tools, .tools], controls: c)
            a.provider.turnCompactionContext = ctx
            let first = await drain(a, r), second = await drain(a, r)
            check(first == nil && second == nil, "matched multi-tool completions succeed")
            check(row(ctx)?.continuationVerified == true && row(ctx)?.verified == false, "tool continuation proof only")
            check(a.records.count == 3 && (c.notices.count == 1 && c.receiptCount == 1) && c.summaries == 0, "tools notify once, no summary")
            scenario("complete matched tools callback once")
        }
        let incomplete: [(String, Plan)] = [
            ("partial", .partial), ("reasoning-only", .reasoningOnly), ("length-then-end", .length),
            ("empty", .empty), ("refusal", .refusal), ("orphan-tool", .orphanTool),
            ("duplicate-tool", .duplicateTool), ("incomplete-tool", .incompleteTool)
        ]
        for (name, plan) in incomplete {
            let c = Controls(), ctx = context(name, c), r = run(c)
            let a = OpenAIAgentProvider([.reject, plan], controls: c)
            a.provider.turnCompactionContext = ctx
            let error = await drain(a, r)
            check(errorStop(error, .retryIncomplete), name + " terminal incomplete")
            check(a.records.count == 2 && (c.notices.isEmpty && c.receiptCount == 0) && c.summaries == 0, name + " no notice/replay/summary")
            check(row(ctx)?.continuationVerified != true && row(ctx)?.rejectedCount == 137, name + " cannot verify or replace original count")
            scenario(name + " no receipt")
        }
        for (index, plan) in [Plan.postReasoningReject, .postUsageReject, .postToolReject, .postTextReject].enumerated() {
            for retrying in [false, true] {
                let c = Controls(), ctx = context("post-event-\(index)-\(retrying)", c), r = run(c)
                let a = OpenAIAgentProvider(retrying ? [.reject, plan] : [plan], controls: c)
                a.provider.turnCompactionContext = ctx
                let error = await drain(a, r)
                check(error != nil && a.records.count == (retrying ? 2 : 1), "any event closes replay window")
                check((c.notices.isEmpty && c.receiptCount == 0) && c.summaries == 0, "post-event no notice/summary")
                check(row(ctx)?.continuationVerified != true, "post-event cannot verify")
                check(retrying ? row(ctx)?.rejectedCount == 137 : row(ctx) == nil, "post-event does not create/rewrite evidence")
                scenario("post-event \(index) retrying=\(retrying) no replay")
            }
        }
        do {
            let c = Controls(), ctx = context("second-rejection", c), r = run(c)
            let a = OpenAIAgentProvider([.reject, .normal], controls: c)
            a.provider.turnCompactionContext = ctx
            let first = await drain(a, r)
            check(first == nil && row(ctx)?.continuationVerified == true, "establish prior proof")
            let priorID = row(ctx)!.observationId
            a.plans = [.reject, .normal]
            let second = await drain(a, r)
            check(errorStop(second, .retryRejected) && a.records.count == 3 && a.plans.count == 1, "active rewrite rejection terminal without third replay")
            check(row(ctx)?.observationId != priorID && row(ctx)?.continuationVerified != true, "real rejection revokes verified continuation")
            check(row(ctx)?.rejectedCount == 4, "rewritten rejection stores after count")
            check((c.notices.count == 1 && c.receiptCount == 1) && c.summaries == 0, "revocation adds no notice")
            scenario("second rejection revokes verified proof")
        }
        do {
            let c = Controls(), ctx = context("immediate-second-rejection", c), r = run(c)
            let a = OpenAIAgentProvider([.reject, .reject, .normal], controls: c)
            a.provider.turnCompactionContext = ctx
            let error = await drain(a, r)
            check(errorStop(error, .retryRejected) && a.records.count == 2 && a.plans.count == 1, "two refusals exhaust retry")
            check(row(ctx)?.rejectedCount == 4 && row(ctx)?.continuationVerified != true, "second refusal uses rewritten count")
            check((c.notices.isEmpty && c.receiptCount == 0) && c.summaries == 0, "double refusal no receipt")
            scenario("immediate second rejection terminal")
        }
        for plan in [Plan.disable, .pendingSwitch, .disableTools, .pendingSwitchTools] {
            let c = Controls(), ctx = context("healthy-\(plan)", c), r = run(c)
            let a = OpenAIAgentProvider([.reject, plan, .normal], controls: c)
            a.provider.turnCompactionContext = ctx
            let error = await drain(a, r)
            check(error == nil && a.records.count == 2, "healthy in-flight reply survives queued switch/toggle")
            check(c.notices.isEmpty && c.receiptCount == 0 && c.summaries == 0, "no stale observation receipt")
            check(row(ctx)?.continuationVerified != true, "inactive configuration cannot learn proof")
            let later = await drain(a, r)
            check(later != nil && a.records.count == 2 && a.plans.count == 1, "no new recovery open on inactive configuration")
            scenario("healthy \(plan), no later recovery")
        }
        for (name, plan) in [("scope-invalid", Plan.invalidate), ("confirm-invalid", .unconfirm)] {
            let c = Controls(), ctx = context(name, c), r = run(c)
            let a = OpenAIAgentProvider([.reject, plan, .normal], controls: c)
            a.provider.turnCompactionContext = ctx
            let error = await drain(a, r, expectAnswer: true)
            check(error == nil && a.records.count == 2, name + " complete reply retained")
            check(row(ctx)?.continuationVerified != true && (c.notices.isEmpty && c.receiptCount == 0) && c.summaries == 0, name + " no notice/proof/summary")
            let later = await drain(a, r)
            check(errorStop(later, .scopeChanged) && a.records.count == 2 && a.plans.count == 1, name + " invalid scope blocks next open")
            scenario(name + " no notice")
        }
        for (name, plan) in [("cancel", Plan.cancel), ("lost-owner", .lostOwner), ("raw-failure", .fail)] {
            let c = Controls(), ctx = context(name, c), r = run(c)
            let a = OpenAIAgentProvider([.reject, plan], controls: c)
            a.provider.turnCompactionContext = ctx
            let error = await drain(a, r)
            check(error != nil && a.records.count == 2, name + " terminal")
            check(row(ctx)?.continuationVerified != true && (c.notices.isEmpty && c.receiptCount == 0) && c.summaries == 0, name + " no notice/proof/summary")
            if name == "cancel" { check(error is CancellationError, "cancellation remains typed") }
            scenario(name + " no notice")
        }
        for oldVerified in [false, true] {
            let c = Controls(), ctx = context("old-summary-\(oldVerified)", c), r = run(c)
            let observed = ProviderTurnHistory.shared.observe(scope: ctx.scope(responses: true), limit: 100, count: 137)
            if oldVerified { check(ProviderTurnHistory.shared.verify(observed, reducedCount: 4), "establish old summary proof") }
            let a = OpenAIAgentProvider([.normal], controls: c)
            a.provider.turnCompactionContext = ctx
            let error = await drain(a, r)
            check(error == nil && a.records.count == 1 && !a.records[0].rewritten, "observation/old summary never anticipates")
            check(row(ctx)?.continuationTrigger == nil && row(ctx)?.continuationVerified != true, "old proof separate")
            check((c.notices.isEmpty && c.receiptCount == 0) && c.summaries == 0 && !r.hasSpentRecovery(), "old summary no preflight")
            scenario("old summary verified=\(oldVerified) never anticipates")
        }
        do {
            let c = Controls(), ctx = context("observation-identity", c), r = run(c)
            let first = ProviderTurnHistory.shared.observe(scope: ctx.scope(responses: true), limit: 100, count: 137)
            let newer = ProviderTurnHistory.shared.observe(scope: ctx.scope(responses: true), limit: 100, count: 4)
            let stale = await ctx.verify(first, count: 2, run: r, continuation: true)
            check(stale && row(ctx)?.observationId == newer.observationId, "active recovery verifies without replacing newer learning row")
            check(!ProviderTurnHistory.shared.verify(first, reducedCount: 2, continuation: true), "observation ticket is consumed after verification")
            check(!ProviderTurnHistory.shared.verify(newer, reducedCount: 4, continuation: true), "no reduction cannot verify")
            scenario("concurrent recovery proof accepted once; newer row retained; no reduction rejected")
        }
        print("NATIVE FIXTURE PASS: \(scenarios) scenarios; \(assertions) assertions; synthetic raw, actual below-trigger codec, no network")
    }
}
