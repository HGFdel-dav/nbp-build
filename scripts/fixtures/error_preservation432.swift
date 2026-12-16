// Bounded offline IO boundary. Production wrappers/errors/engine are extracted
// unchanged; these fake plans do not claim HTTP integration or tool execution.
/* ACTUAL_DECLARATIONS */

@MainActor final class ErrorControls { var owns = true; var enabled = true; var summaries = 0 }
enum Exposure: String, CaseIterable, Sendable { case none, model, usage, thinking, text, tool }
enum ErrorPlan: @unchecked Sendable {
    case reject, normal, metadataEnd(Exposure), openThrow(Error), fail(Exposure, Error), typed(Exposure, Error), loseOwner, cancel, beforeHeaders(Error)
}
private func failFast(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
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
        if plans.isEmpty { failFast("FAIL open(): unexpected replay opened=\(opened)") }
        let plan = plans.removeFirst()
        let state = ProviderTurnRun.continuationRequest ?? ProviderTurnRun.summaryRequest
        if state == nil || (ProviderTurnRun.continuationRequest != nil && ProviderTurnRun.summaryRequest != nil) {
            failFast("FAIL open(): invalid TaskLocal state cont=\(ProviderTurnRun.continuationRequest != nil) sum=\(ProviderTurnRun.summaryRequest != nil)")
        }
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
            default: failFast("FAIL open(): unexpected plan")
            }
        }
    }
}

@main @MainActor struct ErrorPreservation432Tests {
    static var checks = 0, replays = 0, opens = 0
    static func check(_ value: @autoclosure () -> Bool, _ why: String, line: UInt = #line) {
        if !value() {
            failFast("FAIL line=\(line) checks=\(checks) replays=\(replays) opens=\(opens): \(why)")
        }
        checks += 1
    }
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
            check(ProviderTurnHistory.shared.verify(obs, reducedCount: 4, continuation: legacy), "seed learned proof (legacy=\(legacy))")
            if legacy { r.activateContinuation(scope) }
        }
        return (agent, r, c)
    }
    static func isOriginal(_ error: Error?) -> Bool {
        guard let error, !(error is ProviderChatAPINoReplayFailure) else { return false }
        let ns = error as NSError
        return ns.domain == "LocalFixture" && ns.code == 2 && ns.localizedDescription == "fixture-original-description"
    }
    static func describeCause(_ error: Error?) -> String {
        guard let error else { return "nil" }
        let ns = error as NSError
        return "type=\(type(of: error)) domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription)"
    }
    static func main() async {
        defer { RuntimeStorage.defaults.removePersistentDomain(forName: RuntimeStorage.name) }
        let original = NSError(domain: "LocalFixture", code: 2, userInfo: [NSLocalizedDescriptionKey: "fixture-original-description", "raw_body": "SECRET_BODY_KEY"])
        let ordinary = ProviderChatAPINoReplayFailure(underlying: original)
        check(ordinary.errorDescription == original.localizedDescription && ordinary.recoveryContext == nil && !ordinary.exposedOutput, "ordinary display unchanged (desc=\(ordinary.errorDescription ?? "nil"))")
        let once = ordinary.recovering(afterTurnRejection: true, exposedOutput: true, stage: "receive", httpStatus: 200)
        let twice = ProviderChatAPINoReplayFailure(underlying: once).recovering(afterTurnRejection: false, exposedOutput: false)
        check(isOriginal(twice.underlying), "exact original cause, no double wrapper (\(describeCause(twice.underlying)))")
        check(twice.errorDescription == once.errorDescription && twice.exposedOutput, "context and event flag monotonic")
        check(once.errorDescription?.contains("本次 HTTP 200，不代表回复已完整成功") == true && once.errorDescription?.contains("本地错误码 2") == true && once.errorDescription?.contains("fixture-original-description") == true, "accurate HTTP200/local code/original description (desc=\(once.errorDescription ?? "nil"))")
        let http502 = ProviderChatAPINoReplayFailure(underlying: LLMError.transientError(message: "upstream502", statusCode: 502))
            .recovering(afterTurnRejection: true, exposedOutput: false, stage: nil, httpStatus: 502)
        check(http502.errorDescription?.contains("本次 HTTP 502") == true && http502.errorDescription?.contains("不代表回复已完整成功") == false && http502.errorDescription?.contains("upstream502") == true, "non-2xx HTTP status keeps concise wording and original cause (desc=\(http502.errorDescription ?? "nil"))")
        check(!String(describing: once).contains("fixture-original") && !String(reflecting: once).contains("SECRET_BODY_KEY"), "descriptions redact body and original message (desc=\(String(describing: once)) refl=\(String(reflecting: once)))")
        let partialTyped = ProviderTurnLimitRejection(limit: 105, responses: true).stopped(.partialReply, code: 2)
        check(partialTyped.errorDescription?.contains("先前请求曾被轮数限制拒绝；本次恢复未正常完成") == true && partialTyped.errorDescription?.contains("本地错误码 2，不是 HTTP 状态") == true && partialTyped.errorDescription?.contains("部分内容") == false, "typed partialReply separates stages and local code (desc=\(partialTyped.errorDescription ?? "nil"))")
        let unsafe = LLMError.providerError(message: "keepReason Bearer exampleValue\npassword=exampleValue\nsk-synthetic-secret")
        let clean = ProviderChatAPINoReplayFailure(underlying: unsafe).recovering(afterTurnRejection: false, exposedOutput: true)
        check(clean.errorDescription?.contains("keepReason") == true && clean.errorDescription?.contains("exampleValue") == false && clean.errorDescription?.contains("synthetic-secret") == false, "sensitive segments scrubbed before display (desc=\(clean.errorDescription ?? "nil"))")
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
                    check(e != nil && isOriginal(e?.underlying), "both recovery branches preserve exact cause (legacy=\(legacy) learned=\(learned) exp=\(exposure.rawValue) got=\(String(describing: e)) cause=\(describeCause(e?.underlying)))")
                    check(e != nil && a.opened == (learned ? 1 : 2) && a.plans.count == 1, "every event or no-event local failure is terminal (legacy=\(legacy) learned=\(learned) exp=\(exposure.rawValue) opened=\(a.opened) plans=\(a.plans.count))")
                    check(e?.exposedOutput == (exposure != .none), "event exposure is not visible output (legacy=\(legacy) learned=\(learned) exp=\(exposure.rawValue) got=\(String(describing: e?.exposedOutput)))")
                    check(e?.errorDescription?.contains(learned ? "已记录" : "先前请求") == true, "initial rejection vs learned context (legacy=\(legacy) learned=\(learned) exp=\(exposure.rawValue) desc=\(e?.errorDescription ?? "nil"))")
                    check(e?.errorDescription?.contains("接收回复时失败") == true && e?.errorDescription?.contains("本次 HTTP 200") == true && e?.errorDescription?.contains("HTTP 400") == false, "only real synthetic headers supply current HTTP and receive stage (legacy=\(legacy) learned=\(learned) exp=\(exposure.rawValue) desc=\(e?.errorDescription ?? "nil"))")
                    check(e?.errorDescription?.contains("服务商明确拒绝") == false && e?.errorDescription?.contains("部分内容") == false, "later failure is not earlier refusal or proven text (desc=\(e?.errorDescription ?? "nil"))")
                    check(e.map { ProviderRequestFailure.kind($0) } == "unknown" && e.map { !ProviderRequestFailure.mayRetryBeforeFirstEvent($0) } == true, "diagnosis never unlocks replay")
                    check(c.summaries == (legacy ? 0 : 1), "summary once, legacy never summarizes (legacy=\(legacy) learned=\(learned) summaries=\(c.summaries))")
                }
                // Pre-open HTTP 502 error does not claim receive stage and carries HTTP 502.
                do {
                    let cause502 = LLMError.transientError(message: "gateway502", statusCode: 502)
                    let failures = !legacy ? 3 : 1
                    let plans: [ErrorPlan] = (learned ? [] : [.reject]) + Array(repeating: ErrorPlan.openThrow(cause502), count: failures) + [.normal]
                    let (a, r, _) = setup(legacy, learned, plans)
                    let e = await drain(a, r) as? ProviderChatAPINoReplayFailure
                    check(e != nil && a.opened == failures + (learned ? 0 : 1) && a.plans.count == 1, "pre-open 502 bounded and terminal (legacy=\(legacy) learned=\(learned) opened=\(a.opened) plans=\(a.plans.count) e=\(String(describing: e)))")
                    check(e?.errorDescription?.contains("本次 HTTP 502") == true && e?.errorDescription?.contains("接收回复时失败") == false && e?.errorDescription?.contains("不代表回复已完整成功") == false, "pre-open 502 omits receive stage and 2xx wording (legacy=\(legacy) learned=\(learned) desc=\(e?.errorDescription ?? "nil"))")
                }
                for exposure in [Exposure.model, .usage, .thinking] {
                    let (a, r, _) = setup(legacy, learned, (learned ? [] : [.reject]) + [.metadataEnd(exposure), .normal])
                    let e = await drain(a, r) as? ProviderTurnLimitRejection
                    check(e?.stop == .retryIncomplete && e?.httpStatus == 200 && e?.errorDescription?.contains("HTTP 400") == false && e?.exposedOutput == true && a.plans.count == 1, "metadata-only completion stops, never replays (legacy=\(legacy) learned=\(learned) exp=\(exposure.rawValue) stop=\(String(describing: e?.stop)) http=\(String(describing: e?.httpStatus)) exposed=\(String(describing: e?.exposedOutput)) plans=\(a.plans.count))")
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
                        check(e != nil && a.opened == failures + (learned ? 0 : 1) && a.plans.count == 1, "429/502/timeout bounded same concrete provider (legacy=\(legacy) learned=\(learned) exp=\(exposure.rawValue) kind=\(expectedKind) opened=\(a.opened) plans=\(a.plans.count))")
                        check(e.map { ProviderRequestFailure.kind($0) } == expectedKind && e.map { !ProviderRequestFailure.mayRetryBeforeFirstEvent($0) } == true, "original kind retained without replay (legacy=\(legacy) learned=\(learned) exp=\(exposure.rawValue) got=\(String(describing: e.map { ProviderRequestFailure.kind($0) })) want=\(expectedKind))")
                    }
                }
                // Typed stop semantics remain typed, including after metadata/tool events.
                let typed: [Error] = [ProviderTurnLimitRejection(limit: 105, responses: true),
                    ProviderContextCapacityRejection(message: "capacity"),
                    ProviderClientAdmissionRejection(message: "admission")]
                for cause in typed {
                    let (a, r, _) = setup(legacy, learned, (learned ? [] : [.reject]) + [.typed(.usage, cause), .normal])
                    let e = await drain(a, r)
                    check(e != nil && !(e is ProviderChatAPINoReplayFailure) && a.plans.count == 1, "typed turn/capacity/admission never replay (legacy=\(legacy) learned=\(learned) got=\(type(of: e as Any)) plans=\(a.plans.count))")
                    if cause is ProviderTurnLimitRejection { check(e is ProviderTurnLimitRejection, "turn stays typed (got=\(type(of: e as Any)))") }
                    if cause is ProviderContextCapacityRejection { check(e is ProviderContextCapacityRejection, "capacity stays typed (got=\(type(of: e as Any)))") }
                    if cause is ProviderClientAdmissionRejection { check(e is ProviderClientAdmissionRejection, "admission stays typed (got=\(type(of: e as Any)))") }
                }
                do {
                    let (a, r, _) = setup(legacy, learned, (learned ? [] : [.reject]) + [.beforeHeaders(original), .normal])
                    let e = await drain(a, r) as? ProviderChatAPINoReplayFailure
                    check(e != nil && a.plans.count == 1 && e?.errorDescription?.contains("接收回复时失败") == false && e?.errorDescription?.contains("本次 HTTP") == false, "returning a stream does not prove headers or events (legacy=\(legacy) learned=\(learned) plans=\(a.plans.count) desc=\(e?.errorDescription ?? "nil"))")
                }
                for plan in [ErrorPlan.cancel, .loseOwner, .fail(.none, LLMError.cancelled),
                             .fail(.usage, ProviderChatAPINoReplayFailure(underlying: LLMError.cancelled)),
                             .beforeHeaders(URLError(.cancelled))] {
                    let (a, r, _) = setup(legacy, learned, (learned ? [] : [.reject]) + [plan, .normal])
                    let e = await drain(a, r)
                    check(e is CancellationError && a.plans.count == 1, "cancellation/owner never wrapped or replayed (legacy=\(legacy) learned=\(learned) got=\(type(of: e as Any)) plans=\(a.plans.count))")
                }
                let (a, r, _) = setup(legacy, learned, (learned ? [] : [.reject]) + [.fail(.usage, ordinary), .normal])
                let e = await drain(a, r) as? ProviderChatAPINoReplayFailure
                check(e != nil && isOriginal(e?.underlying) && e?.exposedOutput == true, "existing envelope receives context without double wrap (legacy=\(legacy) learned=\(learned) got=\(String(describing: e)) cause=\(describeCause(e?.underlying)))")
            }
            // No recovery: direct pre-event errors keep their original display/type.
            let (a, r, _) = setup(legacy, false, [.fail(.none, original), .normal])
            let e = await drain(a, r)
            check(isOriginal(e) && a.plans.count == 1, "ordinary pre-event error unchanged (legacy=\(legacy) got=\(describeCause(e)) plans=\(a.plans.count))")
        }
        do {
            let budget = ProviderTurnTaskBudget()
            check(budget.takeTransientRetry() == 1, "spend one allowance before handoff")
            let gateway = LLMError.transientError(message: "gateway", statusCode: 502)
            let (a, r, c) = setup(false, false, [.reject, .openThrow(gateway), .beforeHeaders(original), .normal], budget: budget)
            let error = await drain(a, r) as? ProviderChatAPINoReplayFailure
            check(a.opened == 3 && a.plans.count == 1 && c.summaries == 1 && budget.takeTransientRetry() == nil, "only one transient retry left (opened=\(a.opened) plans=\(a.plans.count) summaries=\(c.summaries))")
            check(error != nil && error?.errorDescription?.contains("本次 HTTP") == false && isOriginal(error?.underlying), "new attempt cannot inherit earlier HTTP 502 (desc=\(error?.errorDescription ?? "nil") cause=\(describeCause(error?.underlying)))")
            for legacy in [false, true] {
                let (next, run, controls) = setup(legacy, false, [.reject, .normal], budget: budget)
                let stop = await drain(next, run) as? ProviderTurnLimitRejection
                check(stop != nil && next.opened == 1 && next.plans.count == 1 && controls.summaries == 0, "handoff cannot restore a spent recovery (legacy=\(legacy) opened=\(next.opened) plans=\(next.plans.count))")
            }
            let full = ProviderTurnTaskBudget()
            check(full.takeTransientRetry() == 1 && full.takeTransientRetry() == 2, "exhaust transient budget first")
            let (b, s, _) = setup(false, false, [.reject, .openThrow(gateway), .normal], budget: full)
            let err = await drain(b, s) as? ProviderChatAPINoReplayFailure
            check(err != nil && b.opened == 2 && b.plans.count == 1 && err?.errorDescription?.contains("本次 HTTP 502") == true, "spent transient budget cannot restart (opened=\(b.opened) plans=\(b.plans.count) desc=\(err?.errorDescription ?? "nil"))")
        }
        print("ERROR_PRESERVATION432_PASS checks=\(checks) replays=\(replays) opens=\(opens)")
    }
}
