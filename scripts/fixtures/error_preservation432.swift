// Bounded offline IO boundary. Production wrappers/errors/engine are extracted
// unchanged; these fake plans do not claim HTTP integration or tool execution.
/* ACTUAL_DECLARATIONS */

@MainActor final class ErrorControls { var owns = true; var enabled = true; var summaries = 0 }
enum Exposure: String, CaseIterable, Sendable { case none, model, usage, thinking, text, tool }
enum ErrorPlan: @unchecked Sendable {
    case reject, normal, metadataEnd(Exposure), openThrow(Error), fail(Exposure, Error), typed(Exposure, Error), loseOwner, cancel, beforeHeaders(Error)
}
final class OpenAIAgentProvider: @unchecked Sendable {
    let provider = FakeProvider()
    let controls: ErrorControls
    var plans: [ErrorPlan]
    var opened = 0
    init(_ plans: [ErrorPlan], _ controls: ErrorControls) { self.plans = plans; self.controls = controls }
    /* ACTUAL_BRANCH */
    private func streamAgentMessageUncompacted(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> { try await open() }
    private func streamResponsesAPI(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> { try await open() }
    private func streamChatCompletions(messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> { try await open() }
    private func open() async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        opened += 1
        precondition(!plans.isEmpty, "unexpected replay")
        let plan = plans.removeFirst()
        let state = ProviderTurnRun.continuationRequest ?? ProviderTurnRun.summaryRequest
        precondition(state != nil && (ProviderTurnRun.continuationRequest == nil || ProviderTurnRun.summaryRequest == nil))
        state?.beginTransport()
        if let state {
            state.record(before: 120, after: state.forceRewrite ? 4 : 120, rewritten: state.forceRewrite)
        }
        var rejection = ProviderTurnLimitRejection(limit: 105, responses: true)
        rejection.httpStatus = 400
        if case .reject = plan { state?.step("http", http: 400); throw rejection }
        if case .openThrow(let cause) = plan {
            state?.step("http", http: (cause as? LLMError)?.httpStatusCode ?? 502)
            throw cause
        }
        if case .loseOwner = plan { await MainActor.run { controls.owns = false } }
        if case .beforeHeaders(let cause) = plan { return AsyncThrowingStream { $0.finish(throwing: cause) } }
        if case .cancel = plan { throw CancellationError() }
        state?.step("receive", http: 200)
        return AsyncThrowingStream { c in
            func expose(_ event: Exposure) {
                switch event {
                case .none: break
                case .model: c.yield(.responseModel("synthetic"))
                case .usage: c.yield(.usage(0))
                case .thinking: c.yield(.thinkingDelta(""))
                case .text: c.yield(.textDelta("part"))
                case .tool: c.yield(.contentBlockStart(.toolUse(id: "fresh", name: "synthetic")))
                }
            }
            switch plan {
            case .metadataEnd(let event): expose(event); c.yield(.done(.endTurn)); c.finish()
            case .loseOwner: c.yield(.usage(0)); c.finish(throwing: LLMError.providerError(message: "lost"))
            case .normal: c.yield(.textDelta("ok")); c.yield(.done(.endTurn)); c.finish()
            case .fail(let events, let cause), .typed(let events, let cause): expose(events); c.finish(throwing: cause)
            default: preconditionFailure("unexpected plan")
            }
        }
    }
}

@main @MainActor struct ErrorPreservation432Tests {
    static var checks = 0, replays = 0, opens = 0
    static func check(_ value: @autoclosure () -> Bool, _ why: String) { precondition(value(), why); checks += 1 }
    static func messages(_ count: Int) -> [AgentMessage] { Array(repeating: AgentMessage(role: .assistant, parts: [.text("synthetic")]), count: count) }
    static func drain(_ a: OpenAIAgentProvider, _ r: ProviderTurnRun) async -> Error? {
        replays += 1
        defer { opens += a.opened }
        do {
            try await ProviderTurnRun.$current.withValue(r) {
                let s = try await a.streamAgentMessageClamped(messages: messages(120), systemPrompt: nil, tools: [], maxTokens: 10, thinkingLevel: .off)
                for try await _ in s {}
            }
            return nil
        } catch { return error }
    }
    static func setup(_ legacy: Bool, _ learned: Bool, _ plans: [ErrorPlan], budget: ProviderTurnTaskBudget = ProviderTurnTaskBudget()) -> (OpenAIAgentProvider, ProviderTurnRun, ErrorControls) {
        let c = ErrorControls()
        let agent = OpenAIAgentProvider(plans, c)
        let ctx = ProviderTurnContext(seed: UUID().uuidString, entryId: "synthetic", validate: { true })
        agent.provider.turnCompactionContext = ctx
        let r = ProviderTurnRun(usesContinuation: legacy, taskBudget: budget, historyTokens: { $0.count * 100 },
            mayRetryTransient: { ProviderRequestFailure.mayRetryBeforeFirstEvent($0) },
            enabled: { c.enabled }, ownsTurn: { c.owns }, compact: { _ in c.summaries += 1; return messages(4) })
        if learned {
            let scope = ctx.scope(responses: true)
            let obs = ProviderTurnHistory.shared.observe(scope: scope, limit: 105, count: 120)
            check(ProviderTurnHistory.shared.verify(obs, reducedCount: 4, continuation: legacy), "seed learned proof")
            if legacy { r.activateContinuation(scope) }
        }
        return (agent, r, c)
    }
    static func main() async {
        defer { RuntimeStorage.defaults.removePersistentDomain(forName: RuntimeStorage.name) }
        let original = NSError(domain: "LocalFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "fixture-original-description", "raw_body": "SECRET_BODY_KEY"])
        let ordinary = ProviderChatAPINoReplayFailure(underlying: original)
        check(ordinary.errorDescription == original.localizedDescription && ordinary.recoveryContext == nil && !ordinary.exposedOutput, "ordinary display unchanged")
        let once = ordinary.recovering(afterTurnRejection: true, exposedOutput: true, stage: "receive", httpStatus: 200)
        let twice = ProviderChatAPINoReplayFailure(underlying: once).recovering(afterTurnRejection: false, exposedOutput: false)
        check((twice.underlying as NSError) === original && !(twice.underlying is ProviderChatAPINoReplayFailure), "exact original object, no double wrapper")
        check(twice.errorDescription == once.errorDescription && twice.exposedOutput, "context and event flag monotonic")
        check(once.errorDescription!.contains("本次 HTTP 200，不代表回复已完整成功") && once.errorDescription!.contains("本地错误码 2") && once.errorDescription!.contains("fixture-original-description"), "accurate HTTP200/local code/original description")
        let http502 = ProviderChatAPINoReplayFailure(underlying: LLMError.transientError(message: "upstream502", statusCode: 502))
            .recovering(afterTurnRejection: true, exposedOutput: false, stage: nil, httpStatus: 502)
        check(http502.errorDescription!.contains("本次 HTTP 502") && !http502.errorDescription!.contains("不代表回复已完整成功") && http502.errorDescription!.contains("upstream502"), "non-2xx HTTP status keeps concise wording and original cause")
        check(!String(describing: once).contains("fixture-original") && !String(reflecting: once).contains("SECRET_BODY_KEY"), "descriptions redact body and original message")
        let partialTyped = ProviderTurnLimitRejection(limit: 105, responses: true).stopped(.partialReply, code: 2)
        check(partialTyped.errorDescription!.contains("先前请求曾被轮数限制拒绝；本次恢复未正常完成") && partialTyped.errorDescription!.contains("本地错误码 2，不是 HTTP 状态") && !partialTyped.errorDescription!.contains("部分内容"), "typed partialReply separates stages and local code")
        let unsafe = LLMError.providerError(message: "keepReason Bearer exampleValue\npassword=exampleValue\nsk-synthetic-secret")
        let clean = ProviderChatAPINoReplayFailure(underlying: unsafe).recovering(afterTurnRejection: false, exposedOutput: true)
        check(clean.errorDescription!.contains("keepReason") && !clean.errorDescription!.contains("exampleValue") && !clean.errorDescription!.contains("synthetic-secret"), "sensitive segments scrubbed before display")
        var refusal = ProviderTurnLimitRejection(limit: 105, responses: true)
        refusal.httpStatus = 400
        check(refusal.stopped(.retryRejected).httpStatus == 400 && refusal.stopped(.retryIncomplete).httpStatus == nil, "refusal only, no stale HTTP on incomplete")
        let state = ProviderTurnContinuationRequest(rewrite: false)
        state.step("http", http: 403)
        state.beginTransport()
        check(state.diagnostic().http == nil && state.diagnostic().stage == "transport", "nested transport clears prior HTTP status")
        state.step("http", http: -1)
        check(state.diagnostic().http == nil, "unknown is not an HTTP code")
        for legacy in [false, true] {
            for learned in [false, true] {
                for exposure in Exposure.allCases {
                    let plans: [ErrorPlan] = (learned ? [] : [.reject]) + [.fail(exposure, original), .normal]
                    let (a, r, c) = setup(legacy, learned, plans)
                    let e = await drain(a, r) as? ProviderChatAPINoReplayFailure
                    check(e != nil && (e!.underlying as NSError) === original, "both recovery branches preserve exact cause")
                    check(a.opened == (learned ? 1 : 2) && a.plans.count == 1, "every event or no-event local failure is terminal")
                    check(e!.exposedOutput == (exposure != .none), "event exposure is not visible output")
                    check(e!.errorDescription!.contains(learned ? "已记录" : "先前请求"), "initial rejection vs learned context")
                    check(e!.errorDescription!.contains("接收回复时失败") && e!.errorDescription!.contains("本次 HTTP 200") && !e!.errorDescription!.contains("HTTP 400"), "only real synthetic headers supply current HTTP and receive stage")
                    check(!e!.errorDescription!.contains("服务商明确拒绝") && !e!.errorDescription!.contains("部分内容"), "later failure is not earlier refusal or proven text")
                    check(ProviderRequestFailure.kind(e!) == "unknown" && !ProviderRequestFailure.mayRetryBeforeFirstEvent(e!), "diagnosis never unlocks replay")
                    check(c.summaries == (legacy ? 0 : 1), "summary once, legacy never summarizes")
                }
                // Pre-open HTTP 502 error does not claim receive stage and carries HTTP 502.
                do {
                    let cause502 = LLMError.transientError(message: "gateway502", statusCode: 502)
                    let failures = !legacy ? 3 : 1
                    let plans: [ErrorPlan] = (learned ? [] : [.reject]) + Array(repeating: ErrorPlan.openThrow(cause502), count: failures) + [.normal]
                    let (a, r, _) = setup(legacy, learned, plans)
                    let e = await drain(a, r) as? ProviderChatAPINoReplayFailure
                    check(e != nil && a.opened == failures + (learned ? 0 : 1) && a.plans.count == 1, "pre-open 502 bounded and terminal")
                    check(e!.errorDescription!.contains("本次 HTTP 502") && !e!.errorDescription!.contains("接收回复时失败") && !e!.errorDescription!.contains("不代表回复已完整成功"), "pre-open 502 omits receive stage and 2xx wording")
                }
                for exposure in [Exposure.model, .usage, .thinking] {
                    let (a, r, _) = setup(legacy, learned, (learned ? [] : [.reject]) + [.metadataEnd(exposure), .normal])
                    let e = await drain(a, r) as? ProviderTurnLimitRejection
                    check(e?.stop == .retryIncomplete && e?.httpStatus == 200 && e?.errorDescription?.contains("HTTP 400") == false && e?.exposedOutput == true && a.plans.count == 1, "metadata-only completion stops, never replays")
                }
                for exposure in [Exposure.none, .usage, .text, .tool] {
                    let cases: [(Error, String, Int)] = [
                        (LLMError.rateLimited, "rate_limit", 1),
                        (LLMError.transientError(message: "busy", statusCode: 502), "http_5xx", 3),
                        (LLMError.networkError(underlying: URLError(.timedOut)), "transport", 3),
                    ]
                    for (cause, expectedKind, allowance) in cases {
                        let failures = !legacy && exposure == .none ? allowance : 1
                        let plans = (learned ? [] : [ErrorPlan.reject]) + Array(repeating: ErrorPlan.fail(exposure, cause), count: failures) + [.normal]
                        let (a, r, _) = setup(legacy, learned, plans)
                        let e = await drain(a, r) as? ProviderChatAPINoReplayFailure
                        check(e != nil && a.opened == failures + (learned ? 0 : 1) && a.plans.count == 1, "429/502/timeout bounded same concrete provider")
                        check(ProviderRequestFailure.kind(e!) == expectedKind && !ProviderRequestFailure.mayRetryBeforeFirstEvent(e!), "original kind retained without replay")
                    }
                }
                // Typed stop semantics remain typed, including after metadata/tool events.
                let typed: [Error] = [ProviderTurnLimitRejection(limit: 105, responses: true),
                    ProviderContextCapacityRejection(message: "capacity"),
                    ProviderClientAdmissionRejection(message: "admission")]
                for cause in typed {
                    let (a, r, _) = setup(legacy, learned, (learned ? [] : [.reject]) + [.typed(.usage, cause), .normal])
                    let e = await drain(a, r)
                    check(e != nil && !(e is ProviderChatAPINoReplayFailure) && a.plans.count == 1, "typed turn/capacity/admission never replay")
                    if cause is ProviderTurnLimitRejection { check(e is ProviderTurnLimitRejection, "turn stays typed") }
                    if cause is ProviderContextCapacityRejection { check(e is ProviderContextCapacityRejection, "capacity stays typed") }
                    if cause is ProviderClientAdmissionRejection { check(e is ProviderClientAdmissionRejection, "admission stays typed") }
                }
                do {
                    let (a, r, _) = setup(legacy, learned, (learned ? [] : [.reject]) + [.beforeHeaders(original), .normal])
                    let e = await drain(a, r) as? ProviderChatAPINoReplayFailure
                    check(e != nil && a.plans.count == 1 && !e!.errorDescription!.contains("接收回复时失败") && !e!.errorDescription!.contains("本次 HTTP"), "returning a stream does not prove headers or events")
                }
                for plan in [ErrorPlan.cancel, .loseOwner, .fail(.none, LLMError.cancelled),
                             .fail(.usage, ProviderChatAPINoReplayFailure(underlying: LLMError.cancelled)),
                             .beforeHeaders(URLError(.cancelled))] {
                    let (a, r, _) = setup(legacy, learned, (learned ? [] : [.reject]) + [plan, .normal])
                    let e = await drain(a, r)
                    check(e is CancellationError && a.plans.count == 1, "cancellation/owner never wrapped or replayed")
                }
                let (a, r, _) = setup(legacy, learned, (learned ? [] : [.reject]) + [.fail(.usage, ordinary), .normal])
                let e = await drain(a, r) as? ProviderChatAPINoReplayFailure
                check(e != nil && (e!.underlying as NSError) === original && e!.exposedOutput, "existing envelope receives context without double wrap")
            }
            // No recovery: direct pre-event errors keep their original display/type.
            let (a, r, _) = setup(legacy, false, [.fail(.none, original), .normal])
            let e = await drain(a, r)
            check(e != nil && (e! as NSError) === original && a.plans.count == 1, "ordinary pre-event error unchanged")
        }
        do {
            let budget = ProviderTurnTaskBudget()
            check(budget.takeTransientRetry() == 1, "spend one allowance before handoff")
            let gateway = LLMError.transientError(message: "gateway", statusCode: 502)
            let (a, r, c) = setup(false, false, [.reject, .openThrow(gateway), .beforeHeaders(original), .normal], budget: budget)
            let error = await drain(a, r) as? ProviderChatAPINoReplayFailure
            check(a.opened == 3 && a.plans.count == 1 && c.summaries == 1 && budget.takeTransientRetry() == nil, "only one transient retry left")
            check(error != nil && !error!.errorDescription!.contains("本次 HTTP") && (error!.underlying as NSError) === original, "new attempt cannot inherit earlier HTTP 502")
            for legacy in [false, true] {
                let (next, run, controls) = setup(legacy, false, [.reject, .normal], budget: budget)
                let stop = await drain(next, run) as? ProviderTurnLimitRejection
                check(stop != nil && next.opened == 1 && next.plans.count == 1 && controls.summaries == 0, "handoff cannot restore a spent recovery")
            }
            let full = ProviderTurnTaskBudget()
            check(full.takeTransientRetry() == 1 && full.takeTransientRetry() == 2, "exhaust transient budget first")
            let (b, s, _) = setup(false, false, [.reject, .openThrow(gateway), .normal], budget: full)
            let err = await drain(b, s) as? ProviderChatAPINoReplayFailure
            check(err != nil && b.opened == 2 && b.plans.count == 1 && err!.errorDescription!.contains("本次 HTTP 502"), "spent transient budget cannot restart")
        }
        print("ERROR_PRESERVATION432_PASS checks=\(checks) replays=\(replays) opens=\(opens)")
    }
}
