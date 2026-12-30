// Adapters are synthetic; the wrapper, parser, history and budget above are
// extracted verbatim from production. No URLSession/network or real settings.
enum TestRole: Sendable { case user, assistant }
struct AgentMessage: Sendable { let role: TestRole }
struct AgentToolDefinition: Sendable {}
enum ThinkingLevel: Sendable { case off }
enum AgentStopReason: Sendable { case endTurn, toolUse, maxTokens, refusal }
enum AgentBlockStart: Sendable { case text, toolUse(id: String, name: String) }
enum AgentStreamEvent: Sendable {
    case textDelta(String), thinkingDelta(String), done(AgentStopReason)
    case contentBlockStart(AgentBlockStart), toolInputDelta, toolCallComplete
}
enum ProviderChatAPIError: Error { case scopeChanged }
enum LLMError: Error { case transientError(message: String, statusCode: Int?) }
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
struct FakeError: Error {}
struct FixtureLogger: Sendable { func info(_ message: String) {} }
struct AppLogger: Sendable { init(category: String) {} ; func error(_ message: String) {} ; func info(_ message: String) {} }
let logger = FixtureLogger()
enum Plan: Sendable {
    case reject(Int, Bool), normal, empty, thinking, tool, truncated, fail, preludeReject
}
final class OpenAIAgentProvider: @unchecked Sendable {
    let provider = FakeProvider()
    var plans: [Plan]
    var opened = 0
    var endpoints: [String] = []
    var counts: [Int] = []
    var receivedToolStarts = 0
    init(_ plans: [Plan]) { self.plans = plans }
    /* ACTUAL_WRAPPER */
    // This fixture covers the preserved summary branch only. The request-record
    // branch has its own production-extracted runtime fixture.
    private func streamWithTurnContinuation(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel, context: ProviderTurnContext, run: ProviderTurnRun) -> AsyncThrowingStream<AgentStreamEvent, Error> {
        preconditionFailure("continuation belongs to its dedicated fixture")
    }
    private func streamAgentMessageUncompacted(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        try open(messages, endpoint: "ordinary")
    }
    private func streamResponsesAPI(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        try open(messages, endpoint: "responses")
    }
    private func streamChatCompletions(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        try open(messages, endpoint: "chat")
    }
    private func open(_ messages: [AgentMessage], endpoint: String) throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        opened += 1; endpoints.append(endpoint); counts.append(ProviderTurnRun.count(messages))
        let plan: Plan = plans.isEmpty ? .fail : plans.removeFirst()
        if case .reject(let limit, let responses) = plan {
            var error = ProviderTurnLimitRejection(limit: limit); error.responses = responses; throw error
        }
        return AsyncThrowingStream { continuation in
            switch plan {
            case .normal:
                continuation.yield(.textDelta("ok")); continuation.yield(.done(.endTurn)); continuation.finish()
            case .empty: continuation.yield(.done(.endTurn)); continuation.finish()
            case .thinking:
                continuation.yield(.thinkingDelta("thought")); continuation.yield(.done(.endTurn)); continuation.finish()
            case .tool: continuation.yield(.contentBlockStart(.toolUse(id: "t", name: "fake"))); continuation.yield(.toolCallComplete); continuation.yield(.done(.toolUse)); continuation.finish()
            case .truncated: continuation.yield(.textDelta("partial")); continuation.yield(.done(.maxTokens)); continuation.yield(.done(.endTurn)); continuation.finish()
            case .preludeReject:
                continuation.yield(.thinkingDelta("")); continuation.finish(throwing: ProviderTurnLimitRejection(limit: 100))
            default: continuation.finish(throwing: FakeError())
            }
        }
    }
}

@MainActor
@main struct TurnFixture {
    static var cases = 0
    static func check(_ value: @autoclosure () -> Bool, _ label: String) {
        precondition(value(), label); cases += 1
    }
    static func messages(_ count: Int) -> [AgentMessage] {
        (0..<count).map { _ in AgentMessage(role: .assistant) } + [AgentMessage(role: .user)]
    }
    static func drain(_ agent: OpenAIAgentProvider, count: Int, run: ProviderTurnRun?) async -> Error? {
        do {
            try await ProviderTurnRun.$current.withValue(run) {
                let upstream = try await agent.streamAgentMessageClamped(messages: messages(count), systemPrompt: "system", tools: [], maxTokens: 128, thinkingLevel: .off)
                let stream = try await ProviderTurnOpenGate.prime(upstream)
                for try await event in stream {
                    if case .contentBlockStart(.toolUse) = event { agent.receivedToolStarts += 1 }
                }
            }
            return nil
        } catch { return error }
    }
    static func learnedContext(_ seed: String, validate: @escaping @MainActor () async -> Bool = { true }) -> ProviderTurnContext {
        let context = ProviderTurnContext(seed: seed, entryId: "e", validate: validate)
        let row = ProviderTurnHistory.shared.observe(scope: context.scope(responses: false), limit: 100, count: 100)
        check(ProviderTurnHistory.shared.verify(row, reducedCount: 3), "preflight learned scope verified")
        return context
    }
    static func main() async {
        let body = #"{"error":{"code":"session_turn_limit_exceeded","type":"invalid_request_error","message":"当前会话模型已回复 100 轮，达到上限。This conversation has reached 100 model turns."}}"#
        let relay = #"{"error":{"code":"invalid_request_error","type":"invalid_request_error","message":"当前会话已达 100 轮上限，请新开会话继续（前面已完成对话不受影响）"}}"#
        check(ProviderTurnLimitRejection.parse(status: 400, body: relay)?.limit == 100, "explicit generic relay turn refusal")
        check(ProviderTurnLimitRejection.parse(status: 422, body: relay.replacingOccurrences(of: "100", with: "73"))?.limit == 73, "not hard-coded to 100")
        for invalid in ["当前会话将达到 100 轮上限", "账户今日已达 100 轮上限", "当前会话已达 1 轮上限", "当前会话已达 100 token 上限", "当前会话已达 100 轮上限，但也可能余额不足", "当前会话已达 100 轮上限；请登录", "This conversation has reached 100 turns."] {
            let sample = #"{"error":{"type":"invalid_request_error","message":""# + invalid + #""}}"#
            check(ProviderTurnLimitRejection.parse(status: 400, body: sample) == nil, "ambiguous generic refusal")
        }
        for reason in ["insufficient_quota", "client_not_allowed", "rate_limit_exceeded", "context_length_exceeded"] {
            let other = relay.replacingOccurrences(of: "\"code\":\"invalid_request_error\"", with: "\"code\":\"\(reason)\"")
            check(ProviderTurnLimitRejection.parse(status: 400, body: other) == nil, "specific error takes priority")
        }
        check(ProviderTurnLimitRejection.parse(status: 400, body: body)?.limit == 100, "exact actual bilingual error")
        for status in [200,401,403,429,500] { check(ProviderTurnLimitRejection.parse(status: status, body: body) == nil, "status rejected") }
        for text in ["bad json", #"{"error":{"code":"invalid_request","message":"session_turn_limit_exceeded 100"}}"#, #"{"code":"session_turn_limit_exceeded","limit":100}"#] {
            check(ProviderTurnLimitRejection.parse(status: 400, body: text) == nil, "structure/code rejected")
        }
        check(ProviderTurnLimitRejection.parse(status: 400, body: body + String(repeating: " ", count: 17000)) == nil, "bounded")
        let unknown = #"{"error":{"code":"session_turn_limit_exceeded","message":"limit reached"}}"#
        check(ProviderTurnLimitRejection.parse(status: 400, body: unknown)?.limit == nil, "unknown is not 100")
        check(ProviderTurnLimitRejection.parse(status: 400, body: unknown) != nil, "symbolic unknown limit still authorizes recovery")
        for reason in ["insufficient_quota", "client_not_allowed", "rate_limit_exceeded", "context_length_exceeded"] {
            let otherType = relay.replacingOccurrences(of: "\"type\":\"invalid_request_error\"", with: "\"type\":\"\(reason)\"")
            check(ProviderTurnLimitRejection.parse(status: 400, body: otherType) == nil, "specific type takes priority over generic code")
        }
        for singleGeneric in [relay.replacingOccurrences(of: "\"code\":\"invalid_request_error\",", with: ""), relay.replacingOccurrences(of: "\"type\":\"invalid_request_error\",", with: "")] {
            check(ProviderTurnLimitRejection.parse(status: 400, body: singleGeneric)?.limit == 100, "one explicit generic field remains compatible")
        }
        let budget = ProviderTurnRun(enabled: { true }, compact: { _ in nil })
        check(budget.takeRecovery(), "first budget"); check(!budget.takeRecovery(), "second budget denied")
        check(budget.takeProactive("a"), "first proactive"); check(!budget.takeProactive("a"), "repeat proactive denied")
        let base = UUID().uuidString
        let suite = "TurnFixture." + base
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ProviderTurnHistory(defaults: defaults)
        let scope = String(repeating: "a", count: 64)
        let observation = store.observe(scope: scope, limit: 100, count: 100)
        check(store.row(scope)?.trigger == nil, "observed not proactive")
        store.verify(observation, reducedCount: 3)
        check(store.row(scope)?.trigger == 90, "verified proactive margin")
        let newer = store.observe(scope: scope, limit: 100, count: 90)
        store.verify(observation, reducedCount: 3)
        check(store.row(scope)?.verified == false, "old verification revoked")
        store.verify(newer, reducedCount: 90)
        check(store.row(scope)?.verified == false, "same size cannot verify")
        for count in 0..<150 { _ = store.observe(scope: String(format: "%064x", count), limit: nil, count: count) }
        check(store.row(scope) == nil, "bounded eviction")
        for plan in [Plan.normal, .empty, .thinking, .tool, .truncated, .fail, .reject(100,false), .preludeReject] {
            let agent = OpenAIAgentProvider([.reject(100,false), plan])
            let context = ProviderTurnContext(seed: base + String(cases), entryId: "e", validate: { true })
            agent.provider.turnCompactionContext = context
            var compacts = 0
            let run = ProviderTurnRun(enabled: { true }, compact: { id in
                check(id == "e", "entry forwarded"); compacts += 1; return messages(3)
            })
            let error = await drain(agent, count: 100, run: run)
            check(compacts == 1, "one compact only")
            check(agent.opened == 2, "at most two same-key HTTP opens")
            check(agent.endpoints == ["ordinary", "chat"], "actual rejecting chat endpoint")
            let row = ProviderTurnHistory.shared.row(context.scope(responses: false))
            if case .normal = plan {
                check(error == nil && row?.verified == true, "only completed nonempty verifies")
            } else {
                check(row?.verified == false, "empty/thinking/tool/truncated/error cannot verify")
            }
        }
        do {
            let agent = OpenAIAgentProvider([.reject(100,true), .normal])
            var recovered: [Bool] = []
            agent.provider.turnCompactionContext = ProviderTurnContext(seed: base + "responses", entryId: "entry",
                summaryRoute: { ProviderTurnRun.SummaryRoute(entryId:"entry", scope:"s", credentialFingerprint:"f", responses:$0) },
                recoveredFormat: { route, full in recovered.append(route && full) }, validate: { true })
            let run = ProviderTurnRun(enabled: { true }, compact: { _ in
                check(ProviderTurnRun.summaryRoute?.responses == true && ProviderTurnRun.summaryRoute?.scope == "s", "summary follows actual endpoint")
                return messages(2)
            })
            let error = await drain(agent, count: 100, run: run)
            check(error == nil && agent.endpoints == ["ordinary", "responses"], "actual rejecting responses endpoint")
            check(recovered == [true] && ProviderTurnRun.summaryRoute == nil, "successful recovery learned once, summary route released")
        }
        do {
            let agent = OpenAIAgentProvider([.preludeReject, .normal])
            agent.provider.turnCompactionContext = ProviderTurnContext(seed: base + "exposed", entryId: nil, validate: { true })
            var compacts = 0
            let run = ProviderTurnRun(enabled: { true }, compact: { _ in compacts += 1; return messages(2) })
            let error = await drain(agent, count: 100, run: run)
            check(error != nil && agent.opened == 1 && compacts == 0, "any event prohibits replay")
        }
        do {
            let agent = OpenAIAgentProvider([.reject(100,false), .normal])
            agent.provider.turnCompactionContext = ProviderTurnContext(seed: base + "off", entryId: nil, validate: { true })
            var compacts = 0
            let run = ProviderTurnRun(enabled: { false }, compact: { _ in compacts += 1; return messages(2) })
            let error = await drain(agent, count: 100, run: run)
            check(error != nil && agent.opened == 1 && compacts == 0, "switch off ordinary path")
        }
        do {
            let agent = OpenAIAgentProvider([.reject(100,false), .normal])
            var valid = true
            agent.provider.turnCompactionContext = ProviderTurnContext(seed: base + "invalidated", entryId: nil, validate: { valid })
            let run = ProviderTurnRun(enabled: { true }, compact: { _ in valid = false; return messages(2) })
            let error = await drain(agent, count: 100, run: run)
            check(error != nil && agent.opened == 1, "config invalidated during compact no resend")
        }
        do {
            let agent = OpenAIAgentProvider([.reject(100,false), .normal])
            agent.provider.turnCompactionContext = ProviderTurnContext(seed: base + "no-shrink", entryId: nil, validate: { true })
            let run = ProviderTurnRun(enabled: { true }, compact: { _ in messages(100) })
            let error = await drain(agent, count: 100, run: run)
            check(error != nil && agent.opened == 1, "nonshrinking compact not resent")
        }
        // A failed preflight must finish before any provider/tool event. The
        // spent reservation stays terminal; user recovery starts a fresh run.
        let preflightStops: [ProviderTurnLimitRejection.Stop?] = [nil, .summaryFailed, .skipped, .cancelled, .commitFailed, .notReduced, .summaryTimeout]
        for stop in preflightStops {
            let agent = OpenAIAgentProvider([.tool])
            let context = learnedContext(base + "preflight-failure-" + String(cases))
            agent.provider.turnCompactionContext = context
            var compacts = 0
            let run = ProviderTurnRun(enabled: { true }, compact: { id in
                check(id == "e", "preflight entry forwarded")
                compacts += 1
                if let stop {
                    ProviderTurnRun.current?.noteCompactionFailure(stop,
                        error: stop == .summaryFailed ? NSError(domain: "synthetic", code: 7) : nil)
                }
                return nil
            })
            let error = await drain(agent, count: 90, run: run)
            let rejection = error as? ProviderTurnLimitRejection
            check(rejection?.confirmedServerRejection == false && rejection?.limit == nil,
                  "preflight failure is not a server rejection")
            check(rejection?.stop == (stop ?? .unavailable), "preflight exact failure stage preserved")
            check(rejection?.causeCode == (stop == .summaryFailed ? 7 : nil), "preflight numeric cause preserved")
            check(agent.opened == 0 && agent.receivedToolStarts == 0 && compacts == 1,
                  "failed preflight sends no old history or tools")
            check(run.hasSpentRecovery() && !run.takeRecovery(), "failed preflight has no same-run second summary")
            let scope = context.scope(responses: false)
            check(ProviderTurnHistory.shared.row(scope)?.rejectedCount == 100 &&
                  ProviderTurnHistory.shared.row(scope)?.verified == true,
                  "synthetic failure is not learned as a new rejection")
            let freshAgent = OpenAIAgentProvider([.reject(100, false), .normal])
            freshAgent.provider.turnCompactionContext = context
            var freshCompacts = 0
            let freshRun = ProviderTurnRun(enabled: { true }, compact: { _ in
                freshCompacts += 1; return messages(3)
            })
            check(!freshRun.hasSpentRecovery(), "new run starts with its own recovery budget")
            // Below the learned trigger: exercise a genuinely later HTTP refusal.
            let freshError = await drain(freshAgent, count: 89, run: freshRun)
            check(freshError == nil && freshCompacts == 1 && freshAgent.counts == [89, 3] &&
                  freshAgent.endpoints == ["ordinary", "chat"],
                  "fresh run can recover a real refusal after failed preflight")
        }
        for unchanged in [90, 91] {
            let agent = OpenAIAgentProvider([.tool])
            agent.provider.turnCompactionContext = learnedContext(base + "preflight-not-reduced-" + String(unchanged))
            var compacts = 0
            let run = ProviderTurnRun(enabled: { true }, compact: { _ in compacts += 1; return messages(unchanged) })
            let error = await drain(agent, count: 90, run: run) as? ProviderTurnLimitRejection
            check(error?.stop == .notReduced && error?.confirmedServerRejection == false,
                  "equal or larger preflight history reports unconfirmed notReduced")
            check(agent.opened == 0 && agent.receivedToolStarts == 0 && compacts == 1,
                  "unreduced preflight never sends unchanged history or tools")
        }
        for returnsHistory in [false, true] {
            let agent = OpenAIAgentProvider([.tool])
            var valid = true
            agent.provider.turnCompactionContext = learnedContext(base + "preflight-scope-" + String(returnsHistory), validate: { valid })
            let run = ProviderTurnRun(enabled: { true }, compact: { _ in
                valid = false; return returnsHistory ? messages(3) : nil
            })
            let error = await drain(agent, count: 90, run: run) as? ProviderTurnLimitRejection
            check(error?.stop == .scopeChanged && error?.confirmedServerRejection == false && agent.opened == 0,
                  "scope invalidated during preflight prevents all sends")
        }
        do {
            let agent = OpenAIAgentProvider([.tool])
            var enabled = true
            agent.provider.turnCompactionContext = learnedContext(base + "preflight-disabled")
            let run = ProviderTurnRun(enabled: { enabled }, compact: { _ in enabled = false; return messages(3) })
            let error = await drain(agent, count: 90, run: run) as? ProviderTurnLimitRejection
            check(error?.stop == .scopeChanged && agent.opened == 0, "disabled during preflight prevents all sends")
        }
        do {
            let agent = OpenAIAgentProvider([.normal])
            let context = ProviderTurnContext(seed: base + "preempt", entryId: nil, validate: { true })
            agent.provider.turnCompactionContext = context
            let row = ProviderTurnHistory.shared.observe(scope: context.scope(responses: false), limit: 100, count: 100)
            ProviderTurnHistory.shared.verify(row, reducedCount: 3)
            var compacts = 0
            let run = ProviderTurnRun(enabled: { true }, compact: { _ in compacts += 1; return messages(3) })
            let error = await drain(agent, count: 90, run: run)
            check(error == nil && agent.counts == [3] && compacts == 1, "verified scope anticipates before HTTP")
        }
        for first in [Plan.normal, .tool] {
            let agent = OpenAIAgentProvider([first, .reject(100, false), .normal])
            agent.provider.turnCompactionContext = learnedContext(base + "preflight-success-" + String(cases))
            var compacts = 0
            let run = ProviderTurnRun(enabled: { true }, compact: { _ in compacts += 1; return messages(3) })
            let firstError = await drain(agent, count: 90, run: run)
            check(firstError == nil && agent.counts == [3] && run.hasSpentRecovery(), "successful preflight consumes one run budget")
            let nextError = await drain(agent, count: 90, run: run) as? ProviderTurnLimitRejection
            check(nextError?.confirmedServerRejection == true && nextError?.stop == .notAttempted,
                  "later real refusal retains its server identity")
            check(agent.opened == 2 && compacts == 1 && agent.endpoints == ["ordinary", "ordinary"],
                  "successful preflight then refusal never generates a second summary or resend")
            var expectedTools = 0
            if case .tool = first { expectedTools = 1 }
            check(agent.receivedToolStarts == expectedTools, "tool start delivered once across subsequent refusal")
        }
        do {
            let agent = OpenAIAgentProvider([.reject(100, false), .normal])
            agent.provider.turnCompactionContext = learnedContext(base + "preflight-immediate-refusal")
            var compacts = 0
            let run = ProviderTurnRun(enabled: { true }, compact: { _ in compacts += 1; return messages(3) })
            let error = await drain(agent, count: 90, run: run) as? ProviderTurnLimitRejection
            check(error?.confirmedServerRejection == true && compacts == 1 && agent.counts == [3],
                  "real refusal immediately after successful preflight cannot spend another budget")
        }
        for returnsHistory in [false, true] {
            let agent = OpenAIAgentProvider([.tool])
            agent.provider.turnCompactionContext = learnedContext(base + "preflight-cancel-" + String(returnsHistory))
            let entered = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let run = ProviderTurnRun(enabled: { !Task.isCancelled }, compact: { _ in
                entered.continuation.yield(())
                for await _ in release.stream { break }
                return returnsHistory ? messages(3) : nil
            })
            let task = Task { await drain(agent, count: 90, run: run) }
            for await _ in entered.stream { break }
            task.cancel(); release.continuation.finish(); entered.continuation.finish()
            let error = await task.value
            check(error is CancellationError && agent.opened == 0 && agent.receivedToolStarts == 0,
                  "parent cancellation during preflight is cancellation without any send")
        }
        do {
            let agent = OpenAIAgentProvider([.reject(100,false), .normal])
            agent.provider.turnCompactionContext = ProviderTurnContext(seed: base + "cancel", entryId: nil, validate: { true })
            let entered = AsyncStream<Void>.makeStream()
            let release = AsyncStream<Void>.makeStream()
            let run = ProviderTurnRun(enabled: { !Task.isCancelled }, compact: { _ in
                entered.continuation.yield(())
                for await _ in release.stream { break }
                return messages(2)
            })
            let task = Task { await drain(agent, count: 100, run: run) }
            for await _ in entered.stream { break }
            task.cancel(); release.continuation.finish(); entered.continuation.finish()
            let error = await task.value
            check(error != nil && agent.opened == 1, "cancel while compact no resend")
        }
        do {
            let run = ProviderTurnRun(enabled: { true }, compact: { _ in
                try? await Task.sleep(nanoseconds: 60_000_000)
                return [AgentMessage(role: .user)]
            })
            do {
                let stream = try await ProviderTurnRun.$current.withValue(run) {
                    let upstream = AsyncThrowingStream<AgentStreamEvent, Error> { c in
                        let t = Task {
                            _ = await run.performCompaction(nil)
                            if !Task.isCancelled { c.yield(.done(.endTurn)); c.finish() }
                        }
                        c.onTermination = { _ in t.cancel() }
                    }
                    return try await ProviderTurnOpenGate.prime(upstream, firstOutputTimeout: 0.02, summaryTimeout: 0.3)
                }
                for try await _ in stream {}
                check(!run.isCompacting(), "long summary excluded from first-output budget")
            } catch { check(false, "summary prematurely timed out") }
            run.noteCompactionFailure(.summaryFailed, error: NSError(domain: "synthetic", code: 7))
            let rejection = run.compactionFailure(ProviderTurnLimitRejection(limit: 100))
            check(rejection.stop == .summaryFailed && rejection.causeCode == 7, "summary cause preserved")
            check(rejection.errorDescription?.contains("生成摘要失败") == true, "summary stage visible")
        }
        print("NATIVE TurnFixture PASS checks=\(cases); actual production wrapper/parser/store/budget, synthetic adapters")
    }
}
