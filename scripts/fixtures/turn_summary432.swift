import Foundation
import CryptoKit

// Synthetic IO/adapter boundary ONLY. Production ProviderTurnRun,
// ProviderRequestFailure and streamAgentMessageClamped are inserted verbatim.
/* ACTUAL_ENGINE */

enum TestRole: Sendable { case user, assistant }
struct AgentMessage: Sendable { let role: TestRole; let tokens: Int }
struct AgentToolDefinition: Sendable {}
enum ThinkingLevel: Sendable { case off }
enum AgentStopReason: Sendable { case endTurn, toolUse, maxTokens, refusal }
enum AgentBlockStart: Sendable { case text, toolUse(id: String, name: String) }
enum AgentStreamEvent: Sendable {
    case textDelta(String), thinkingDelta(String), done(AgentStopReason)
    case contentBlockStart(AgentBlockStart), toolInputDelta, toolCallComplete
}
enum ProviderChatAPIError: Error { case scopeChanged }
enum LLMError: Error, Sendable {
    case networkError(Error)
    case decodingError(Error)
    case rateLimited(retryAfter: TimeInterval?)
    case transientError(message: String, statusCode: Int?)
    case providerError(message: String)
    case unknown(Error?)
}
enum ProviderChatAPIFormat { case chatCompletions, responses }
struct ChatContext {
    let scope: String
    let initial: ProviderChatAPIFormat
    let workingFormat: ProviderChatAPIFormat? = nil
}
struct ProviderChatAPIHistory {
    static let shared = Self()
    func cached(_ scope: String) -> ProviderChatAPIFormat? { nil }
}
final class FakeProvider: @unchecked Sendable {
    var turnCompactionContext: ProviderTurnContext?
    var chatAPIContext: ChatContext?
    var usesChatCompletionsAPI = true
}
struct FixtureLogger: Sendable { func info(_ message: String) {} }
struct AppLogger: Sendable { init(category: String) {} ; func error(_ message: String) {} ; func info(_ message: String) {} }
let logger = FixtureLogger()

enum Plan: Sendable {
    case reject(Int, Bool)
    case normal
    case capacity(Bool)
    case transient502
    case rateLimit429
    case partialThen502
    case unpairedTool
    case pairedTool
}

final class OpenAIAgentProvider: @unchecked Sendable {
    let provider = FakeProvider()
    var plans: [Plan]
    var opened = 0
    init(_ plans: [Plan]) { self.plans = plans }
    /* ACTUAL_WRAPPER */
    private func streamWithTurnContinuation(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel, context: ProviderTurnContext, run: ProviderTurnRun) -> AsyncThrowingStream<AgentStreamEvent, Error> {
        preconditionFailure("432 uses real summary branch")
    }
    private func streamAgentMessageUncompacted(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> { try open() }
    private func streamResponsesAPI(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> { try open() }
    private func streamChatCompletions(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> { try open() }
    private func open() throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        opened += 1
        let plan: Plan = plans.isEmpty ? .transient502 : plans.removeFirst()
        switch plan {
        case .reject(let limit, let responses):
            var e = ProviderTurnLimitRejection(limit: limit); e.responses = responses; throw e
        case .transient502:
            throw LLMError.transientError(message: "502", statusCode: 502)
        case .rateLimit429:
            throw LLMError.rateLimited(retryAfter: 5)
        default:
            return AsyncThrowingStream { c in
                switch plan {
                case .normal:
                    c.yield(.textDelta("ok")); c.yield(.done(.endTurn)); c.finish()
                case .capacity(let partial):
                    if partial { c.yield(.textDelta("partial")) }
                    c.finish(throwing: ProviderContextCapacityRejection(message: "context_length_exceeded"))
                case .partialThen502:
                    c.yield(.textDelta("part")); c.finish(throwing: LLMError.transientError(message: "502", statusCode: 502))
                case .unpairedTool:
                    c.yield(.contentBlockStart(.toolUse(id: "t1", name: "x"))); c.yield(.done(.toolUse)); c.finish()
                case .pairedTool:
                    c.yield(.contentBlockStart(.toolUse(id: "t1", name: "x"))); c.yield(.toolCallComplete); c.yield(.done(.toolUse)); c.finish()
                default: c.finish()
                }
            }
        }
    }
}

@MainActor @main struct TurnSummary432Fixture {
    static var checks = 0
    static func expect(_ ok: Bool, _ label: String) { precondition(ok, label); checks += 1 }
    static func msgs(_ n: Int, tokens: Int) -> [AgentMessage] {
        (0..<n).map { _ in AgentMessage(role: .assistant, tokens: tokens) } + [AgentMessage(role: .user, tokens: 10)]
    }
    static func runOnce(_ agent: OpenAIAgentProvider, _ history: [AgentMessage], _ run: ProviderTurnRun) async -> Error? {
        do {
            try await ProviderTurnRun.$current.withValue(run) {
                let s = try await agent.streamAgentMessageClamped(messages: history, systemPrompt: nil, tools: [], maxTokens: 128, thinkingLevel: .off)
                for try await _ in s {}
            }
            return nil
        } catch { return error }
    }
    static func main() async {
        let tokenMeter: @Sendable ([AgentMessage]) -> Int = { $0.reduce(0) { $0 + $1.tokens } }
        let mayRetry: @Sendable (Error) -> Bool = { ProviderRequestFailure.mayRetryBeforeFirstEvent($0) }
        // 1. Token count not reduced despite fewer rows must stop with .notReduced
        do {
            let a = OpenAIAgentProvider([.reject(100, true), .normal])
            a.provider.turnCompactionContext = ProviderTurnContext(seed: "s1", entryId: "e", validate: { true })
            let r = ProviderTurnRun(usesContinuation: false, historyTokens: tokenMeter, mayRetryTransient: mayRetry,
                                    enabled: { true }, compact: { _ in msgs(2, tokens: 1000) })
            let e = await runOnce(a, msgs(10, tokens: 100), r) as? ProviderTurnLimitRejection
            expect(e?.stop == .notReduced && a.opened == 1, "token inflation rejected")
        }
        // 2. Post-summary 502 before first event retries on same provider up to budget
        do {
            let a = OpenAIAgentProvider([.reject(100, true), .transient502, .normal])
            a.provider.turnCompactionContext = ProviderTurnContext(seed: "s2", entryId: "e", validate: { true })
            let r = ProviderTurnRun(usesContinuation: false, historyTokens: tokenMeter, mayRetryTransient: mayRetry,
                                    enabled: { true }, compact: { _ in msgs(2, tokens: 100) })
            let e = await runOnce(a, msgs(10, tokens: 100), r)
            expect(e == nil && a.opened == 3 && r.hasSummaryRecovery(), "post-summary 502 recovers within budget")
        }
        // 3. Post-summary 429 is NOT auto-retried and is wrapped in NoReplayFailure with kind=rate_limit
        do {
            let a = OpenAIAgentProvider([.reject(100, true), .rateLimit429, .normal])
            a.provider.turnCompactionContext = ProviderTurnContext(seed: "s3", entryId: "e", validate: { true })
            let r = ProviderTurnRun(usesContinuation: false, historyTokens: tokenMeter, mayRetryTransient: mayRetry,
                                    enabled: { true }, compact: { _ in msgs(2, tokens: 100) })
            let e = await runOnce(a, msgs(10, tokens: 100), r)
            expect(e is ProviderChatAPINoReplayFailure && a.opened == 2, "429 wrapped no replay")
            expect(ProviderRequestFailure.kind(e!) == "rate_limit", "429 diagnosed as rate_limit")
            expect(!ProviderRequestFailure.mayRetryBeforeFirstEvent(e!), "no-replay forbids outer retry")
        }
        // 4. Partial output before 502 never retries
        do {
            let a = OpenAIAgentProvider([.reject(100, true), .partialThen502, .normal])
            a.provider.turnCompactionContext = ProviderTurnContext(seed: "s4", entryId: "e", validate: { true })
            let r = ProviderTurnRun(usesContinuation: false, historyTokens: tokenMeter, mayRetryTransient: mayRetry,
                                    enabled: { true }, compact: { _ in msgs(2, tokens: 100) })
            let e = await runOnce(a, msgs(10, tokens: 100), r)
            expect(e is ProviderChatAPINoReplayFailure && a.opened == 2, "exposed output never replays")
        }
        // 5. Unpaired tool call fails .retryIncomplete; paired tool call passes and keeps ledger active across streams
        do {
            let a = OpenAIAgentProvider([.reject(100, true), .unpairedTool])
            a.provider.turnCompactionContext = ProviderTurnContext(seed: "s5", entryId: "e", validate: { true })
            let r = ProviderTurnRun(usesContinuation: false, historyTokens: tokenMeter, mayRetryTransient: mayRetry,
                                    enabled: { true }, compact: { _ in msgs(2, tokens: 100) })
            let e = await runOnce(a, msgs(10, tokens: 100), r) as? ProviderTurnLimitRejection
            expect(e?.stop == .retryIncomplete, "unpaired tool rejected")
        }
        do {
            let a = OpenAIAgentProvider([.reject(100, true), .pairedTool])
            a.provider.turnCompactionContext = ProviderTurnContext(seed: "s6", entryId: "e", validate: { true })
            let r = ProviderTurnRun(usesContinuation: false, historyTokens: tokenMeter, mayRetryTransient: mayRetry,
                                    enabled: { true }, compact: { _ in msgs(2, tokens: 100) })
            let e = await runOnce(a, msgs(10, tokens: 100), r)
            r.beginStream()
            expect(e == nil && r.isRewritingStream(), "paired tool passes and ledger persists across streams")
        }
        // 6. A healthy first request is not a recovery. Owner checks still run on events.
        do {
            let a = OpenAIAgentProvider([.normal])
            a.provider.turnCompactionContext = ProviderTurnContext(seed: UUID().uuidString, entryId: "e", validate: { true })
            var ownersAtOpen: [Int] = []
            let r = ProviderTurnRun(enabled: { true }, ownsTurn: {
                ownersAtOpen.append(a.opened); return true
            }, compact: { _ in nil })
            let e = await runOnce(a, msgs(10, tokens: 100), r)
            expect(e == nil && a.opened == 1 && !r.hasSpentRecovery(), "ordinary send unaffected")
            expect(ownersAtOpen == [1, 1], "ordinary text and end checked, no premature owner check")
        }
        // 7. The first enabled check after compact validates its result. The second
        // is immediately before reopening. A failed first guard clause must not call ownsTurn.
        for stop in ["disabled", "switched", "cancelled"] {
            let a = OpenAIAgentProvider([.reject(100, true), .normal])
            a.provider.turnCompactionContext = ProviderTurnContext(seed: UUID().uuidString, entryId: "e", validate: { true })
            var reduced = false
            var calls: [String] = []
            let r = ProviderTurnRun(historyTokens: tokenMeter, mayRetryTransient: mayRetry, enabled: {
                guard reduced else { return true }
                calls.append("enabled")
                return stop != "disabled" || calls.count == 1
            }, ownsTurn: {
                calls.append("owner")
                if stop == "cancelled" { withUnsafeCurrentTask { $0?.cancel() } }
                return false
            }, compact: { _ in reduced = true; return msgs(2, tokens: 100) })
            let error = await runOnce(a, msgs(10, tokens: 100), r)
            let order = stop == "disabled" ? ["enabled", "enabled"] : ["enabled", "enabled", "owner"]
            expect(calls == order, "short-circuit order: " + stop)
            expect(a.opened == 1 && r.hasSpentRecovery() && !r.hasStreamEvents(), "no replay: " + stop)
            expect(r.lifecycle()?.cancellation() == "scope_invalidated", "scope cancellation recorded: " + stop)
            if stop == "cancelled" {
                expect(error is CancellationError, "worker cancellation wins")
            } else {
                let failure = error as? ProviderTurnLimitRejection
                expect(failure?.stop == .scopeChanged && failure?.limit == 100 && failure?.responses == true,
                       "preserve rejecting endpoint and limit: " + stop)
            }
        }
        // 8. Learned preflight: a lost owner must not send even a first request.
        do {
            let a = OpenAIAgentProvider([.normal])
            let context = ProviderTurnContext(seed: UUID().uuidString, entryId: "e", validate: { true })
            a.provider.turnCompactionContext = context
            let row = ProviderTurnHistory.shared.observe(scope: context.scope(responses: false), limit: 10, count: 10)
            expect(ProviderTurnHistory.shared.verify(row, reducedCount: 2), "learn proactive threshold")
            let r = ProviderTurnRun(historyTokens: tokenMeter, enabled: { true }, ownsTurn: { false },
                                    compact: { _ in msgs(2, tokens: 100) })
            let e = await runOnce(a, msgs(10, tokens: 100), r) as? ProviderTurnLimitRejection
            expect(e?.stop == .scopeChanged && e?.confirmedServerRejection == false, "no fabricated refusal")
            expect(a.opened == 0 && r.hasSummaryRecovery(), "preflight cannot send to a different turn")
        }
        // 9. After a paired tool, local retry flags reset on the next stream;
        // the run-wide summary flag alone must still protect the next open.
        do {
            let a = OpenAIAgentProvider([.reject(100, true), .pairedTool, .normal])
            a.provider.turnCompactionContext = ProviderTurnContext(seed: UUID().uuidString, entryId: "e", validate: { true })
            var owned = true
            let r = ProviderTurnRun(historyTokens: tokenMeter, enabled: { true }, ownsTurn: { owned },
                                    compact: { _ in msgs(2, tokens: 100) })
            let first = await runOnce(a, msgs(10, tokens: 100), r)
            expect(first == nil && a.opened == 2 && r.hasSummaryRecovery(), "one actual tool round")
            owned = false
            r.beginStream()
            let e = await runOnce(a, msgs(2, tokens: 100), r) as? ProviderTurnLimitRejection
            expect(e?.stop == .scopeChanged && a.opened == 2 && !r.hasStreamEvents(), "no stale next stream")
            expect(r.isRewritingStream() && !r.takeRecovery(), "same ledger and spent recovery budget")
        }
        // Capacity errors belong to the VM recovery gate, not a second
        // retry here. Preserve the actual output exposure across this wrapper.
        for partial in [false, true] {
            let a = OpenAIAgentProvider([.capacity(partial), .normal])
            a.provider.turnCompactionContext = ProviderTurnContext(seed: UUID().uuidString, entryId: "e", validate: { true })
            var compacts = 0
            let r = ProviderTurnRun(historyTokens: tokenMeter, enabled: { true }, compact: { _ in
                compacts += 1; return msgs(2, tokens: 100)
            })
            let error = await runOnce(a, msgs(10, tokens: 100), r) as? ProviderContextCapacityRejection
            expect(error?.exposedOutput == partial, "capacity carries real exposed-output state")
            expect(a.opened == 1 && compacts == 0, "wrapper neither retries nor summarizes capacity error")
            expect(r.hasStreamEvents() == partial && !r.hasSpentRecovery(), "VM receives unchanged recovery budget and event ledger")
        }
        print("TURN_SUMMARY432_PASS checks=\(checks)")
    }
}
