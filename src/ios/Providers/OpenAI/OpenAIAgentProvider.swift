import Foundation
import CryptoKit
import os.log

// BEGIN ResponsesReasoningBuffer
// A single SSE stream owns this buffer. Never share it with retries or persist it.
private struct ResponsesReasoningBuffer {
    private var items: [String: [String: Any]] = [:]
    private var order: [String] = []
    private var positions: [String: Int] = [:]
    private var closed = false

    mutating func record(_ item: [String: Any], index: Int?) {
        guard !closed, item["type"] as? String == "reasoning",
              let id = item["id"] as? String, !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              item["status"] == nil || item["status"] as? String == "completed" else { return }
        if items[id] == nil { order.append(id) }
        if let index, index >= 0, positions[id] == nil { positions[id] = index }
        var value = items[id] ?? ["id": id, "type": "reasoning"]
        if let encrypted = item["encrypted_content"] as? String, !encrypted.isEmpty {
            value["encrypted_content"] = encrypted
        }
        if let summary = item["summary"] as? [[String: Any]], !summary.isEmpty {
            value["summary"] = summary
        }
        items[id] = value
    }

    mutating func finish(_ response: [String: Any]?, output: [[String: Any]]) -> [[String: Any]] {
        defer { self = Self(); closed = true }
        guard !closed, let response,
              response["status"] == nil || response["status"] as? String == "completed",
              response["error"] == nil || response["error"] is NSNull,
              response["incomplete_details"] == nil || response["incomplete_details"] is NSNull else { return [] }
        for (index, item) in output.enumerated() { record(item, index: index) }
        let sorted = order.enumerated().sorted { a, b in
            let left = positions[a.element] ?? a.offset
            let right = positions[b.element] ?? b.offset
            return left == right ? a.offset < b.offset : left < right
        }
        return sorted.compactMap { items[$0.element] }
    }
}
// END ResponsesReasoningBuffer

private let logger = AppLogger(category: "OpenAIAgent")

/// [T-thinking-rules-phase1] Separate category so the resolution trace can be grepped
/// on its own — "which rule produced this request" is the first question in any
/// thinking-parameter report (design §8).
private let thinkingLogger = AppLogger(category: "Thinking")

/// AgentProvider implementation that wraps OpenAIProvider for the unified agent loop.
/// Handles both Chat Completions (API key) and Responses API (OAuth/Codex) formats.
final class OpenAIAgentProvider: AgentProvider {

    /// Invisible (zero-width) marker prepended to the localized
    /// "Reasoning: N tokens (encrypted)" placeholder produced by the Responses-API
    /// path. Lets the Chat-Completions converter recognize this as a UI-only
    /// summary (not real model reasoning) regardless of the user's locale, and
    /// substitute an empty string when forwarding history to non-Codex providers
    /// like DeepSeek / Kimi — fabricated reasoning trains those models to imitate
    /// the placeholder (the same failure mode T249 hit with `[no prior reasoning]`).
    /// The marker is a U+FEFF (zero-width no-break space): invisible in all
    /// text renderers so the user-facing thinking block looks unchanged.
    static let encryptedReasoningMarker: String = "\u{FEFF}"

    /// Provider-family tag for `ReasoningEcho.providerKind`. Encrypted
    /// reasoning items are only safe to echo back inside the same family
    /// AND same model id.
    static let responsesAPIProviderKind: String = "openai-responses"

    /// [T-responses-reasoning-inherit issue #368] Identity an encrypted
    /// reasoning item may be replayed to.
    ///
    /// `providerKind` alone is a FAMILY tag, so two unrelated relays both
    /// speaking the Responses protocol share it; `model.id` alone changes on
    /// every model-group fallback hop even when the upstream is the same relay.
    /// Neither is the right question. What actually has to match is the
    /// endpoint that minted the blob, because `encrypted_content` is opaque and
    /// only that endpoint can decrypt it.
    ///
    /// So identity is the base URL (nil for official OpenAI). A fallback hop
    /// between two entries on the SAME instance now keeps its reasoning instead
    /// of silently dropping the head off a turn that still carries
    /// `function_call` items — the shape that produced the 400 in #368. A hop
    /// to a genuinely different upstream still degrades rather than replaying a
    /// foreign blob.
    var reasoningUpstreamIdentity: String {
        provider.customBaseURL ?? "openai-official"
    }

    /// Resource identity for Responses item IDs. The endpoint alone is not
    /// enough: two keys on the same base still belong to different
    /// accounts/projects, and item ids are not portable between them.
    var responsesResourceIdentity: String? {
        provider.credentialResourceIdentity
    }

    let provider: OpenAIProvider

    var name: String { provider.name }
    var model: LLMModel { provider.model }
    var defaultMaxTokens: Int { provider.usesChatCompletionsAPI ? 16_384 : 32_768 }

    init(provider: OpenAIProvider) {
        self.provider = provider
    }

    func streamAgentMessageClamped(
        messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition],
        maxTokens: Int, thinkingLevel: ThinkingLevel
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        try Task.checkCancellation()
        guard let context = provider.turnCompactionContext, let run = ProviderTurnRun.current,
              !ProviderTurnRun.isRecoverySummary else {
            return try await streamAgentMessageUncompacted(messages: messages, systemPrompt: systemPrompt,
                tools: tools, maxTokens: maxTokens, thinkingLevel: thinkingLevel)
        }
        guard await run.enabled(), await context.validate(), await run.enabled() else {
            try Task.checkCancellation()
            if run.hasSpentRecovery() {
                throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.scopeChanged)
            }
            return try await streamAgentMessageUncompacted(messages: messages, systemPrompt: systemPrompt,
                tools: tools, maxTokens: maxTokens, thinkingLevel: thinkingLevel)
        }
        if run.usesContinuation {
            return streamWithTurnContinuation(messages: messages, systemPrompt: systemPrompt, tools: tools,
                maxTokens: maxTokens, thinkingLevel: thinkingLevel, context: context, run: run)
        }
        let lifecycle = CompactLifecycleTrace(session: run.sessionForTrace)
        run.installTrace(lifecycle)
        return CompactLifecycle.$current.withValue(lifecycle) {
        AsyncThrowingStream { continuation in
            let worker = Task { [self] in
                var terminal = "not_restored"
                defer { lifecycle.event("end", ["outcome":terminal]) }
                var history = messages
                var observation: ProviderTurnObservation?
                var failure: ProviderTurnLimitRejection?
                var retried = false
                var proactiveCompacted = false
                var emitted = false
                let initialResponses = provider.chatAPIContext.map {
                    ($0.workingFormat ?? ProviderChatAPIHistory.shared.cached($0.scope) ?? $0.initial) == .responses
                } ?? !provider.usesChatCompletionsAPI
                let initialScope = context.scope(responses: initialResponses)
                do {
                    try Task.checkCancellation()
                    guard await context.validate() else { throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.scopeChanged) }
                    if await run.enabled(), let trigger = ProviderTurnHistory.shared.row(initialScope)?.trigger,
                       ProviderTurnRun.count(history) >= trigger, run.takeProactive(initialScope), run.takeRecovery() {
                        // Reserve the one summary attempt before awaiting. A failed preflight
                        // ends this run; never send the unchanged history with its budget spent.
                        let preflight = ProviderTurnLimitRejection(limit: nil, responses: initialResponses, confirmedServerRejection: false)
                        let reduced = await run.performCompaction(context.entryId, route: context.summaryRoute(initialResponses))
                        try Task.checkCancellation()
                        guard await context.validate(), await run.enabled() else { throw preflight.stopped(.scopeChanged) }
                        try Task.checkCancellation()
                        guard let reduced else { throw run.compactionFailure(preflight) }
                        guard ProviderTurnRun.count(reduced) < ProviderTurnRun.count(history) && run.historyTokens(reduced) < run.historyTokens(history) else { throw preflight.stopped(.notReduced) }
                        history = reduced; proactiveCompacted = true
                    }
                    while true {
                        let attempt = ProviderTurnContinuationRequest(rewrite: false)
                        var exposed = false, content = false, completed = false, sawTool = false, abnormalStop = false
                        var toolStarts = 0, toolCompletions = 0, toolEnd = false
                        do {
                            try Task.checkCancellation()
                            guard await context.validate() else { throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.scopeChanged) }
                            if retried || proactiveCompacted || run.hasSummaryRecovery() {
                                guard await run.enabled(), await run.ownsTurn() else {
                                    lifecycle.cancel("scope_invalidated")
                                    throw (failure ?? ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false)).stopped(.scopeChanged)
                                }
                            }
                            let stream: AsyncThrowingStream<AgentStreamEvent, Error> = try await ProviderTurnRun.$summaryRequest.withValue(attempt) {
                                let stream: AsyncThrowingStream<AgentStreamEvent, Error>
                                if let failure {
                                    lifecycle.event("retry_begin", ["route":failure.responses ? "responses":"chat_completions", "count":String(ProviderTurnRun.count(history))])
                                    // Recover on the ACTUAL rejecting endpoint, not a fresh format negotiation.
                                    if failure.responses {
                                        stream = try await streamResponsesAPI(messages: history, systemPrompt: systemPrompt, tools: tools,
                                            maxTokens: maxTokens, thinkingLevel: thinkingLevel)
                                    } else {
                                        stream = try await streamChatCompletions(messages: history, systemPrompt: systemPrompt, tools: tools,
                                            maxTokens: maxTokens, thinkingLevel: thinkingLevel)
                                    }
                                } else {
                                    stream = try await streamAgentMessageUncompacted(messages: history, systemPrompt: systemPrompt,
                                        tools: tools, maxTokens: maxTokens, thinkingLevel: thinkingLevel)
                                }
                                return stream
                            }
                            for try await event in stream {
                                try Task.checkCancellation()
                                // Even thinking, usage, empty prelude and tool-start prohibit a retry.
                                exposed = true; emitted = true
                                run.noteStreamEvent()
                                guard await run.ownsTurn() else { throw CancellationError() }
                                if case .textDelta(let text) = event { content = content || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                                switch event {
                                case .contentBlockStart(.toolUse): sawTool = true; toolStarts += 1
                                case .toolCallComplete: sawTool = true; toolCompletions += 1
                                case .toolInputDelta: sawTool = true
                                default: break
                                }
                                if case .done(let reason) = event {
                                    toolEnd = toolEnd || reason == .toolUse
                                    abnormalStop = abnormalStop || (reason != .endTurn && reason != .toolUse)
                                    completed = reason == .endTurn && !sawTool && !abnormalStop
                                }
                                continuation.yield(event)
                            }
                            try Task.checkCancellation()
                            if let failure, !sawTool, (!content || !completed) { throw failure.stopped(.retryIncomplete) }
                            if run.hasSummaryRecovery() {
                                // A tool continuation is not a completed answer. Only paired,
                                // terminal calls may reach the UI's existing fresh-ID ledger.
                                let completeTools = toolEnd && !completed && !abnormalStop && toolStarts > 0 && toolStarts == toolCompletions
                                guard !abnormalStop, (completed && content) || completeTools else {
                                    throw (failure ?? ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false)).stopped(.retryIncomplete)
                                }
                                guard await run.ownsTurn() else { throw CancellationError() }
                            }
                            // The direct retry uses the endpoint on the refusal, bypassing
                            // negotiation. Carry proven tool calls into this task; only
                            // a clean, non-empty text finish can update durable history.
                            if let failure, run.hasSummaryRecovery(), await run.enabled(),
                               await run.ownsTurn(), await context.validate() {
                                try Task.checkCancellation()
                                await context.recoveredFormat(failure.responses, content && completed && !sawTool)
                            }
                            var verifiedRecovery = false
                            if let observation, content && completed, await run.enabled(), await context.validate() {
                                try Task.checkCancellation()
                                let recorded = await context.verify(observation, count: ProviderTurnRun.count(history), run: run)
                                verifiedRecovery = recorded
                                lifecycle.event("verification", ["recorded":recorded ? "1":"0", "after":String(ProviderTurnRun.count(history))])
                                logger.info("[TurnCompact] verification recorded=\(recorded) reducedReplies=\(ProviderTurnRun.count(history))")
                            }
                            if observation == nil, proactiveCompacted, content && completed,
                               await run.enabled(), await context.validate() {
                                try Task.checkCancellation()
                                verifiedRecovery = true
                                lifecycle.event("verification", ["recorded":"0", "reason":"learned_limit", "after":String(ProviderTurnRun.count(history))])
                            }
                            terminal = verifiedRecovery ? "restored" : (toolEnd && sawTool ? "tool_calls" : "not_restored")
                            continuation.finish(); return
                        } catch let rejection as ProviderTurnLimitRejection {
                            try Task.checkCancellation()
                            if rejection.stop == .retryIncomplete {
                                var incomplete = rejection
                                incomplete.httpStatus = attempt.diagnostic().http
                                throw incomplete
                            }
                            // Only an actual pre-event HTTP rejection is new evidence.
                            // Synthetic terminal failure after a partial reply must not
                            // overwrite the original observation with a smaller count.
                            guard !exposed else { throw rejection }
                            guard rejection.confirmedServerRejection, rejection.stop == .notAttempted else { throw rejection }
                            guard let recorded = await context.observe(rejection, count: ProviderTurnRun.count(history), run: run) else { throw rejection }
                            observation = recorded
                            lifecycle.event("begin", ["trigger":"turn_limit"])
                            lifecycle.event("rejected", ["before":String(ProviderTurnRun.count(history)), "limit":String(rejection.limit ?? -1), "route":rejection.responses ? "responses":"chat_completions"])
                            logger.info("[TurnCompact] observed replies=\(ProviderTurnRun.count(history)) reportedLimit=\(rejection.limit ?? -1) responses=\(rejection.responses) exposed=\(exposed) retried=\(retried)")
                            if rejection.stop != .notAttempted { throw rejection }
                            if retried { throw rejection.stopped(.retryRejected) }
                            guard !exposed, !retried, run.takeRecovery() else { throw rejection }
                            failure = rejection; retried = true
                            guard let reduced = await run.performCompaction(context.entryId, route: context.summaryRoute(rejection.responses), refusal: rejection) else { throw run.compactionFailure(rejection) }
                            guard ProviderTurnRun.count(reduced) < ProviderTurnRun.count(history) && run.historyTokens(reduced) < run.historyTokens(history) else { throw rejection.stopped(.notReduced) }
                            try Task.checkCancellation()
                            guard await context.validate(), await run.enabled() else { throw rejection.stopped(.scopeChanged) }
                            history = reduced
                        } catch {
                            try Task.checkCancellation()
                            if Self.isTurnCancellation(error) { throw CancellationError() }
                            // Retain the exact cause but never let the key/group wrappers
                            // replay a recovered task. The only transient allowance is the
                            // existing task-wide budget, on this same concrete provider.
                            if error is ProviderClientAdmissionRejection || error is ProviderContextCapacityRejection { throw error }
                            // A previous tool round recovered. Do not invent a fresh
                            // learned-limit trigger on this request. Keep replay fences.
                            let recovering = retried || proactiveCompacted
                            let followingTool = run.hasSummaryRecovery() && !recovering
                            let info = attempt.diagnostic()
                            let stage = emitted || info.stage == "receive" ? "receive" : nil
                            let httpStatus: (Error) -> Int? = {
                                if let status = info.http { return status }
                                if case let LLMError.transientError(_, code) = $0 { return code }
                                return nil
                            }
                            if let noReplay = error as? ProviderChatAPINoReplayFailure {
                                if followingTool { throw noReplay.afterSummaryToolStep(exposed: emitted, status: httpStatus(noReplay.underlying)) }
                                throw recovering ? noReplay.recovering(afterTurnRejection: failure != nil, exposedOutput: emitted,
                                    stage: stage, httpStatus: info.http ?? httpStatus(noReplay.underlying)) : noReplay
                            }
                            guard recovering || followingTool || exposed else { throw error }
                            if !exposed, run.mayRetryTransient(error), !attempt.blocksPartialReplay(),
                               !run.usesReducedMarker() || !retried,
                               await run.enabled(), await run.ownsTurn(), await context.validate(),
                               let attempt = run.taskBudget.takeTransientRetry() {
                                lifecycle.event("retry_error", ["reason":"transient", "retry":String(attempt)])
                                try await Task.sleep(nanoseconds: UInt64(attempt + 1) * 1_000_000_000)
                                try Task.checkCancellation()
                                guard await run.enabled(), await run.ownsTurn(), await context.validate() else {
                                    throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.scopeChanged)
                                }
                                continue
                            }
                            let noReplay = ProviderChatAPINoReplayFailure(underlying: error, exposedOutput: emitted)
                            if followingTool { throw noReplay.afterSummaryToolStep(exposed: emitted, status: httpStatus(error)) }
                            throw recovering ? noReplay.recovering(afterTurnRejection: failure != nil, exposedOutput: emitted,
                                stage: stage, httpStatus: httpStatus(error)) : noReplay
                        }
                    }
                } catch {
                    // Failed recovery is terminal for this run, not a key/network/group retry.
                    if Task.isCancelled || Self.isTurnCancellation(error) {
                        lifecycle.cancel("parent_cancel"); terminal = "cancelled"
                        continuation.finish(throwing: CancellationError())
                    }
                    else if var capacity = error as? ProviderContextCapacityRejection {
                        capacity.exposedOutput = capacity.exposedOutput || emitted
                        continuation.finish(throwing: capacity)
                    }
                    else if error is ProviderClientAdmissionRejection || error is ProviderChatAPINoReplayFailure { continuation.finish(throwing: error) }
                    else if let rejection = error as? ProviderTurnLimitRejection {
                        lifecycle.event("verification", ["recorded":"0", "reason":rejection.traceStop, "error_code":String(rejection.causeCode ?? 0)])
                        logger.info("[TurnCompact] stopped stage=\(String(describing: rejection.stop)) serverRejection=\(rejection.confirmedServerRejection) causeCode=\(rejection.causeCode ?? 0)")
                        continuation.finish(throwing: rejection.afterOutput(emitted))
                    }
                    else if failure == nil && !proactiveCompacted && run.hasSummaryRecovery() {
                        continuation.finish(throwing: ProviderChatAPINoReplayFailure(underlying: error)
                            .afterSummaryToolStep(exposed: emitted, status: nil))
                    }
                    else if failure != nil || run.hasSummaryRecovery() {
                        lifecycle.event("verification", ["recorded":"0", "reason":"retry_failed", "error_code":String((error as NSError).code)])
                        let status: Int?
                        if case let LLMError.transientError(_, code) = error { status = code } else { status = nil }
                        continuation.finish(throwing: ProviderChatAPINoReplayFailure(underlying: error)
                            .recovering(afterTurnRejection: failure != nil, exposedOutput: emitted, httpStatus: status))
                    }
                    else { continuation.finish(throwing: error) }
                }
            }
            continuation.onTermination = { termination in
                if case .cancelled = termination { lifecycle.cancel("parent_cancel") }
                worker.cancel()
            }
        }
        }
    }

    // A stream parser can map task cancellation to LLMError or wrap it once.
    private static func isTurnCancellation(_ error: Error) -> Bool {
        let cause = (error as? ProviderChatAPINoReplayFailure)?.underlying ?? error
        if cause is CancellationError { return true }
        if case LLMError.cancelled = cause { return true }
        let ns = cause as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    /// Request-only history continuation. No summary call or UI progress row.
    private static func replayKey(_ id: String) -> String {
        let raw = id.prefix { $0 != "|" }
        return String(raw.prefix(64))
    }

    // Called only for rewritten Responses. UI display suffixes and resource
    // labels cannot give an already handled tool call a second identity.
    private static func pastCalls(_ messages: [AgentMessage]) -> Set<String> {
        var keys = Set<String>()
        for message in messages {
            for part in message.parts {
                switch part {
                case .toolUse(let id, _, _, _), .toolResult(let id, _, _, _, _, _, _, _, _):
                    keys.insert(replayKey(id))
                default: break
                }
            }
        }
        return keys
    }

    private func streamWithTurnContinuation(
        messages: [AgentMessage], systemPrompt: String?, tools: [AgentToolDefinition],
        maxTokens: Int, thinkingLevel: ThinkingLevel,
        context: ProviderTurnContext, run: ProviderTurnRun
    ) -> AsyncThrowingStream<AgentStreamEvent, Error> {
        let trace = CompactLifecycleTrace(session: run.sessionForTrace)
        run.installTrace(trace)
        return AsyncThrowingStream { continuation in
            let worker = Task { [self] in
                var terminal = "not_restored"
                defer { trace.event("end", ["outcome": terminal]) }
                let scope = context.scope(responses: true)
                let count = ProviderTurnRun.count(messages)
                var rewriting = run.continuationActive(scope)
                var observation: ProviderTurnObservation?
                var rejection: ProviderTurnLimitRejection?
                var retried = false
                var attempt: ProviderTurnContinuationRequest?
                var emitted = false
                do {
                    while true {
                        try Task.checkCancellation()
                        guard await run.enabled(), await context.validate() else {
                            throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.scopeChanged)
                        }
                        let request = ProviderTurnContinuationRequest(rewrite: rewriting, trace: trace)
                        attempt = request
                        if rewriting { run.markRewritingStream() }
                        var exposed = false
                        var text = false
                        var starts = Set<String>(), calls = Set<String>()
                        var priorCalls: Set<String>?
                        var incoming = Set<String>()
                        var invalidTools = false, normalEnd = false, toolEnd = false, abnormalEnd = false
                        do {
                            let stream = try await ProviderTurnRun.$continuationRequest.withValue(request) {
                                if retried {
                                    return try await streamResponsesAPI(messages: messages, systemPrompt: systemPrompt,
                                        tools: tools, maxTokens: maxTokens, thinkingLevel: thinkingLevel)
                                }
                                return try await streamAgentMessageUncompacted(messages: messages, systemPrompt: systemPrompt,
                                    tools: tools, maxTokens: maxTokens, thinkingLevel: thinkingLevel)
                            }
                            rewriting = rewriting || request.snapshot()?.rewritten == true
                            for try await event in stream {
                                try Task.checkCancellation()
                                // Any event, including thinking/usage/tool-start, closes the replay window.
                                exposed = true
                                emitted = true
                                run.noteStreamEvent()
                                guard await run.ownsTurn() else { throw CancellationError() }
                                switch event {
                                case .textDelta(let delta): text = text || !delta.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                case .contentBlockStart(.toolUse(let id, _)):
                                    if request.snapshot()?.rewritten == true {
                                        if priorCalls == nil { priorCalls = Self.pastCalls(messages) }
                                        let key = Self.replayKey(id)
                                        guard !key.isEmpty, priorCalls?.contains(key) == false,
                                              incoming.insert(key).inserted else {
                                            throw ProviderTurnLimitRejection(limit: nil, responses: true,
                                                confirmedServerRejection: false).stopped(.brokenTools)
                                        }
                                    }
                                    invalidTools = invalidTools || !starts.insert(id).inserted
                                case .toolCallComplete(let id, _, _, _):
                                    invalidTools = invalidTools || !starts.contains(id) || !calls.insert(id).inserted
                                case .done(let reason):
                                    switch reason {
                                    case .endTurn: normalEnd = true
                                    case .toolUse: toolEnd = true
                                    case .maxTokens, .refusal: abnormalEnd = true
                                    }
                                default: break
                                }
                                continuation.yield(event)
                            }
                            try Task.checkCancellation()
                            if let reduced = request.snapshot(), reduced.rewritten {
                                let completeText = normalEnd && !toolEnd && text && starts.isEmpty && calls.isEmpty
                                let completeTools = toolEnd && !normalEnd && !invalidTools && !calls.isEmpty && starts == calls
                                guard !abnormalEnd, completeText || completeTools else {
                                    throw (rejection ?? ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false)).stopped(.retryIncomplete)
                                }
                                // A complete answer belongs to the in-flight
                                // run. Cache/scope verification only authorizes
                                // future requests and learning, never erases it.
                                guard await run.ownsTurn() else { throw CancellationError() }
                                try Task.checkCancellation()
                                let scopeValid = await context.validate()
                                var verified = false
                                if scopeValid, await run.enabled(), let observation {
                                    verified = await context.verify(observation, count: reduced.after, run: run, continuation: true)
                                }
                                var recorded = false
                                if scopeValid { recorded = await run.reportContinuation(scope, before: reduced.before, after: reduced.after) }
                                try Task.checkCancellation()
                                guard await run.ownsTurn() else { throw CancellationError() }
                                trace.event("verification", ["outcome":"restored", "before":String(reduced.before),
                                    "after":String(reduced.after), "recorded":verified ? "1":"0"])
                                if !scopeValid || (observation != nil && !verified) {
                                    logger.info("[CapacityRecovery] complete_reply=retained new_request_veto=scope_or_learning")
                                }
                                terminal = "restored"
                                _ = recorded
                            }
                            continuation.finish(); return
                        } catch let failure as ProviderTurnLimitRejection {
                            try Task.checkCancellation()
                            if failure.stop == .retryIncomplete {
                                var incomplete = failure
                                incomplete.httpStatus = request.diagnostic().http
                                throw incomplete
                            }
                            guard !exposed, failure.confirmedServerRejection, failure.stop == .notAttempted,
                                  await run.enabled(), await run.ownsTurn(), await context.validate() else { throw failure }
                            let sent = request.snapshot()
                            let wasRewritten = sent?.rewritten == true
                            let rejectedCount = wasRewritten ? (sent?.after ?? count) : (sent?.before ?? count)
                            guard let row = await context.observe(failure, count: rejectedCount, run: run) else { throw failure }
                            observation = row
                            trace.event("begin", ["trigger":"turn_limit"])
                            trace.event("rejected", ["before":String(rejectedCount), "limit":String(failure.limit ?? -1),
                                "route":failure.responses ? "responses":"chat_completions"])
                            // This codec currently supports self-contained Responses only.
                            // A second refusal after rewriting revokes verification, then stops.
                            guard failure.responses else { throw failure.stopped(.unsupportedRoute) }
                            guard !wasRewritten, !rewriting, !retried, run.takeRecovery() else {
                                throw failure.stopped(wasRewritten || retried || rewriting ? .retryRejected : .recoveryUsed)
                            }
                            run.markRewritingStream()
                            rejection = failure; retried = true; rewriting = true
                            run.activateContinuation(scope)
                        }
                    }
                } catch {
                    if Task.isCancelled || Self.isTurnCancellation(error) {
                        terminal = "cancelled"; trace.cancel("parent_cancel")
                        continuation.finish(throwing: CancellationError())
                    } else if error is ProviderClientAdmissionRejection {
                        continuation.finish(throwing: error)
                    } else if let noReplay = error as? ProviderChatAPINoReplayFailure {
                        let info = attempt?.diagnostic()
                        let recovering = rewriting || retried || run.continuationActive(scope)
                        let status = info?.http ?? (noReplay.underlying as? LLMError)?.httpStatusCode
                        continuation.finish(throwing: recovering ? noReplay.recovering(afterTurnRejection: rejection != nil,
                            exposedOutput: emitted, stage: info?.stage, httpStatus: status) : noReplay)
                    } else if let failure = error as? ProviderTurnLimitRejection {
                        trace.event("verification", ["outcome":"not_restored", "reason":failure.traceStop,
                            "stage":attempt?.diagnostic().stage ?? "unknown", "retry":retried ? "1":"0"])
                        continuation.finish(throwing: failure.afterOutput(emitted))
                    } else if var failure = error as? ProviderContextCapacityRejection {
                        failure.exposedOutput = failure.exposedOutput || emitted
                        continuation.finish(throwing: failure)
                    } else if rewriting || retried || run.continuationActive(scope) {
                        let info = attempt?.diagnostic()
                        let cause: NSError
                        let category: String
                        if let llm = error as? LLMError {
                            switch llm {
                            case .networkError(let underlying): cause = underlying as NSError; category = "network"
                            case .decodingError(let underlying): cause = underlying as NSError; category = "decode"
                            case .transientError: cause = error as NSError; category = "transient"
                            default: cause = error as NSError; category = "provider"
                            }
                        } else {
                            cause = error as NSError
                            category = cause.domain == NSURLErrorDomain ? "network" : "other"
                        }
                        let status = info?.http ?? (error as? LLMError)?.httpStatusCode
                        trace.event("retry_error", ["stage":info?.stage ?? "unknown", "reason":category,
                            "http":String(status ?? -1), "error_code":String(cause.code),
                            "error_domain_hash":CompactLifecycleTrace.fingerprint(cause.domain)])
                        continuation.finish(throwing: ProviderChatAPINoReplayFailure(underlying: error)
                            .recovering(afterTurnRejection: rejection != nil, exposedOutput: emitted,
                                stage: info?.stage, httpStatus: status))
                    } else { continuation.finish(throwing: error) }
                }
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    private func streamAgentMessageUncompacted(
        messages: [AgentMessage],
        systemPrompt: String?,
        tools: [AgentToolDefinition],
        maxTokens: Int,
        thinkingLevel: ThinkingLevel
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        if provider.chatAPIContext != nil {
            return try await streamChatAPINegotiated(messages:messages,systemPrompt:systemPrompt,tools:tools,
                                                   maxTokens:maxTokens,thinkingLevel:thinkingLevel)
        }
        if provider.usesChatCompletionsAPI {
            return try await streamChatCompletions(messages: messages, systemPrompt: systemPrompt, tools: tools, maxTokens: maxTokens, thinkingLevel: thinkingLevel)
        } else {
            return try await streamResponsesAPI(messages: messages, systemPrompt: systemPrompt, tools: tools, maxTokens: maxTokens, thinkingLevel: thinkingLevel)
        }
    }

    // Validate only on an explicit pre-stream rejection. Tool results carry
    // the user role but are NOT new prompts. Require actual completed pairs
    // in both the outbound slice and the owning UI; never run a tool here.
    private static func completedToolHistory(_ messages: [AgentMessage], responses: Bool) -> Set<String>? {
        guard let last = messages.last, !last.parts.isEmpty,
              last.parts.allSatisfy({ if case .toolResult = $0 { return true }; return false }) else { return nil }
        var prior = Set<String>()
        var chatIDs = Set<String>()
        var pending = [String: (id: String, name: String)]()
        for message in messages {
            // A wire-level id collision is ambiguous even if the full ids
            // differ (Chat caps them earlier than Responses).
            if !pending.isEmpty {
                guard message.role == .user, !message.parts.isEmpty,
                      message.parts.allSatisfy({ if case .toolResult = $0 { return true }; return false }) else { return nil }
            }
            for part in message.parts {
                switch part {
                case .toolUse(let id, let name, _, _):
                    let key = replayKey(id)
                    guard message.role == .assistant, !message.isInterrupted,
                          !name.isEmpty, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          prior.insert(key).inserted,
                          responses || chatIDs.insert(capChatId(id)).inserted else { return nil }
                    pending[key] = (id, name)
                case .toolResult(let id, let name, _, let failed, _, _, _, _, _):
                    let key = replayKey(id)
                    guard message.role == .user, !message.isInterrupted,
                          let call = pending.removeValue(forKey: key), call.name == name,
                          call.id.prefix(while: { $0 != "|" }) == id.prefix(while: { $0 != "|" }),
                          responses || capChatId(call.id) == capChatId(id),
                          !failed || message.dbMessageId != nil else { return nil }
                default: break
                }
            }
        }
        return pending.isEmpty && !prior.isEmpty ? prior : nil
    }

    // Explicit, request-local choice: NEVER toggle a shared provider's format
    // while a stream is in flight. The existing serializers/parsers own both paths.
    func streamChatAPINegotiated(messages:[AgentMessage],systemPrompt:String?,tools:[AgentToolDefinition],
                                maxTokens:Int,thinkingLevel:ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent,Error> {
        guard let context=provider.chatAPIContext else{throw ProviderChatAPIError.unavailable}
        let budget=ProviderChatAPIBudget.current ?? ProviderChatAPIBudget()
        return AsyncThrowingStream { continuation in
            let worker=ProviderChatAPIBudget.worker(using: budget) {
                var format=context.workingFormat ?? ProviderChatAPIHistory.shared.cached(context.scope) ?? context.initial
                let run = ProviderTurnRun.current
                var priorCalls: Set<String>?
                var freshCalls = Set<String>()
                var finishedCalls = Set<String>()
                var corrected=false
                var exposedEvents=false
                func open(_ value:ProviderChatAPIFormat) async throws -> AsyncThrowingStream<AgentStreamEvent,Error> {
                    if value == .responses {
                        return try await self.streamResponsesAPI(messages:messages,systemPrompt:systemPrompt,tools:tools,maxTokens:maxTokens,thinkingLevel:thinkingLevel)
                    }
                    return try await self.streamChatCompletions(messages:messages,systemPrompt:systemPrompt,tools:tools,maxTokens:maxTokens,thinkingLevel:thinkingLevel)
                }
                do {
                    try Task.checkCancellation()
                    guard await context.validate() else{throw ProviderChatAPIError.requestScopeChanged}
                    let upstream:AsyncThrowingStream<AgentStreamEvent,Error>
                    do { upstream=try await open(format) }
                    catch let rejection as ProviderChatEndpointRejection {
                        // streamRaw throws this ONLY for a non-2xx entry rejection,
                        // before creating/yielding any parser stream or tool event.
                        guard let last = messages.last, last.role == .user, !last.isInterrupted,
                              !last.parts.isEmpty else { throw ProviderChatAPIError.unverified }
                        let toolTail = last.parts.contains { part in
                            switch part { case .toolUse, .toolResult: return true; default: return false }
                        }
                        if toolTail {
                            guard run != nil, let history = Self.completedToolHistory(messages, responses: rejection.target == .responses)
                                else { throw ProviderChatAPIError.unverified }
                            priorCalls = history
                        }
                        try Task.checkCancellation()
                        guard await context.validate() else{throw ProviderChatAPIError.requestScopeChanged}
                        if let run {
                            guard await run.ownsTurn(), !run.hasStreamEvents() else { throw ProviderChatAPIError.requestScopeChanged }
                            guard await run.permitsFormatCorrection(toolTail) else { throw ProviderChatAPIError.unverified }
                        }
                        try Task.checkCancellation()
                        guard rejection.target != format,budget.take(),
                              run?.reserveFormatCorrection(context.scope, toolTail: toolTail) != false else {
                            throw ProviderChatAPIError.correctionFailed
                        }
                        format = rejection.target;corrected=true
                        do {upstream=try await open(format)}
                        catch is CancellationError {throw CancellationError()}
                        catch let error as ProviderTurnLimitRejection { throw error }
                        catch let error as ProviderClientAdmissionRejection { throw error }
                        catch let error as ProviderContextCapacityRejection { throw error }
                        catch {throw ProviderChatAPINoReplayFailure(underlying: error)} // Keep the genuine cause; no key/group replay.
                    }
                    var content=false,completed=false,sawTool=false
                    var terminal:AgentStreamEvent?
                    for try await event in upstream {
                        try Task.checkCancellation()
                        exposedEvents=true
                        if let priorCalls {
                            // Inspect the provider's original ids before the UI can
                            // rename duplicates. A collision is terminal, not a retry.
                            switch event {
                            case .contentBlockStart(.toolUse(let id, _)):
                                let key = Self.replayKey(id)
                                guard !key.isEmpty, !priorCalls.contains(key), freshCalls.insert(key).inserted
                                    else { throw ProviderChatAPIError.unverified }
                            case .toolCallComplete(let id, _, _, _):
                                let key = Self.replayKey(id)
                                guard freshCalls.contains(key), finishedCalls.insert(key).inserted
                                    else { throw ProviderChatAPIError.unverified }
                            default: break
                            }
                        }
                        switch event {
                        case .textDelta(let text):
                            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                content = true; context.acceptWorkingFormat(format)
                            }
                        case .contentBlockStart(.toolUse): sawTool=true
                        case .toolCallComplete:
                            // Fully parsed tool call validates only this task's format.
                            sawTool=true; context.acceptWorkingFormat(format)
                        case .done(let reason):
                            terminal=event
                            switch reason {
                            case .endTurn: completed = !sawTool
                            case .maxTokens: completed=false
                            case .refusal,.toolUse: completed=false
                            }
                            continue // A normal, fully parsed finish is required before remembering.
                        default:break
                        }
                        continuation.yield(event)
                    }
                    try Task.checkCancellation()
                    if priorCalls != nil && sawTool {
                        guard !freshCalls.isEmpty, freshCalls == finishedCalls,
                              case .done(.toolUse)? = terminal else { throw ProviderChatAPIError.unverified }
                    }
                    if completed && content {
                        // A cache invalidation must not turn a valid reply into a chat error.
                        try? await context.record(format)
                    }
                    try Task.checkCancellation()
                    if let terminal {continuation.yield(terminal)}
                    continuation.finish()
                } catch {
                    // NO format retry from an error after output/tool events.
                    if Task.isCancelled {continuation.finish(throwing:CancellationError())}
                    else if let rejection = error as? ProviderTurnLimitRejection { continuation.finish(throwing: rejection) }
                    else if let rejection = error as? ProviderClientAdmissionRejection { continuation.finish(throwing: rejection) }
                    else if let rejection = error as? ProviderContextCapacityRejection { continuation.finish(throwing: rejection) }
                    else if exposedEvents || corrected {continuation.finish(throwing:ProviderChatAPINoReplayFailure(underlying: error))}
                    else {continuation.finish(throwing:error)}
                }
            }
            continuation.onTermination={_ in worker.cancel()}
        }
    }

    // MARK: - Chat Completions (API Key mode)

    private func streamChatCompletions(
        messages: [AgentMessage],
        systemPrompt: String?,
        tools: [AgentToolDefinition],
        maxTokens: Int,
        thinkingLevel: ThinkingLevel = .off
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        let openAIMessages = flattenChatCompletionsMessages(messages, thinkingLevel: thinkingLevel)
        let openAITools = convertToolsChatCompletions(tools)

        var allMessages = openAIMessages
        var toolsPayload = openAITools

        // DashScope Qwen cache control: inject cache_control breakpoints on
        // system prompt (content-block array), last tool, and last 2 user messages.
        let useDashScopeCache = provider.isDashScope && model.id.lowercased().contains("qwen")
        if useDashScopeCache {
            Self.injectDashScopeCacheControl(messages: &allMessages, tools: &toolsPayload)
        }

        if let sys = systemPrompt, !sys.isEmpty {
            if useDashScopeCache {
                // Content-block array format so we can attach cache_control
                allMessages.insert([
                    "role": "system",
                    "content": [
                        ["type": "text", "text": sys, "cache_control": ["type": "ephemeral"]],
                    ],
                ], at: 0)
            } else {
                allMessages.insert(["role": "system", "content": sys], at: 0)
            }
        }

        var body: [String: Any] = [
            "model": model.id,
            "messages": allMessages,
            "stream": true,
        ]
        // [T-codex-prompt-cache-headers] Same stable per-conversation key the
        // Responses path sends. OpenAI's prompt-caching guide states that on
        // GPT-5.6+ you *must* set `prompt_cache_key` to get the more reliable
        // prefix matching, and this path had no key at all — so any GPT-5.x
        // model reached over an OpenAI-compatible chat-completions endpoint
        // was matching on the weaker heuristic.
        //
        // [T-ios-prompt-cache-key-400] Gated as of this fix. The original
        // version sent the key UNCONDITIONALLY on the assumption that vendors
        // which don't recognise it would ignore it as a harmless extra key.
        // That assumption is false: strict-schema third-party gateways reject
        // unknown request fields outright with
        // `400 UNKNOWN_FIELD: 未知请求字段：prompt_cache_key`, which fails the
        // whole request rather than degrading to an uncached one. Only the
        // official OpenAI endpoint gets the key on this path.
        if Self.shouldSendPromptCacheKey(for: provider) {
            body["prompt_cache_key"] = Self.derivePromptCacheKey(from: messages)
        }
        if provider.useOpenRouterCompat {
            body["max_tokens"] = maxTokens
        } else {
            body["max_completion_tokens"] = maxTokens
            body["stream_options"] = ["include_usage": true]
        }
        // [GH#191] Opt this request into Anthropic prompt caching. OpenRouter
        // passes the field through to Anthropic but never injects it for us, so
        // without it Claude requests cache nothing at all. Top-level "automatic"
        // form: the breakpoint advances to the last cacheable block on its own as
        // the conversation grows, which is what an agent loop wants — the
        // per-block form would need us to manage a 4-breakpoint budget by hand.
        // Gated on host + `anthropic/` prefix, so no other model's body changes.
        if provider.needsOpenRouterAnthropicCacheControl {
            body["cache_control"] = ["type": "ephemeral"]
        }
        if !toolsPayload.isEmpty {
            body["tools"] = toolsPayload
        }
        // Inject provider-specific thinking parameters.
        // Some families (Qwen3, DeepSeek V4, etc.) think by default server-side —
        // when the user toggles thinking off, we MUST explicitly disable, otherwise
        // the server runs in thinking mode and later rejects our tool-call history
        // for missing `reasoning_content` (observed as DeepSeek 400 on
        // deepseek-v4-flash with the toggle off).
        // Always inject for these families and OpenRouter; other models only
        // when thinking is enabled.
        // `supportsReasoning == nil` (catalog unknown — e.g. DeepSeek V4 fetched
        // from /v1/models) is treated as "allowed"; the UI lets the user toggle
        // in this case, so honor their choice and send the params.
        if model.supportsReasoning ?? true {
            // Mistral rejects `reasoning: {effort: ...}` with 422. Don't
            // inject thinking params at all on this endpoint.
            //
            // [T-thinking-off-explicit] Previously the OFF case only injected
            // for the families that need an explicit disable (OpenRouter /
            // Qwen / DeepSeek-V4) and OMITTED the field everywhere else —
            // letting each vendor apply its own default reasoning tier. Now
            // injectThinkingParams is always consulted (it owns the per-family
            // rules, including which families must keep omitting) and receives
            // the provider-appropriate off value: official OpenAI understands
            // "none"; custom-base vendors get "minimal" (Ark's smallest tier,
            // also a valid OpenAI value, so relays serving gpt models work too).
            // [T-thinking-rules-phase1] The Mistral prohibition is now a RULE inside the
            // resolver (`mistral-official` → .omitEverything) rather than an `if` wrapped
            // around this call. Same outcome — zero thinking keys for Mistral — but the
            // reason is now visible in the trace instead of being invisible at the call
            // site, and it can no longer be lost when a second injection path is added
            // (which is exactly how the Responses API path ended up ungated, 37bab14c).
            let offEffort = Self.explicitOffEffort(for: provider, model: model, level: thinkingLevel)
            Self.injectThinkingParams(into: &body, model: model, level: thinkingLevel, isOpenRouter: provider.useOpenRouterCompat, maxTokens: maxTokens, offEffort: offEffort, unifiedReasoningEffort: provider.usesUnifiedReasoningEffort, isMistral: provider.isMistral, isXAI: provider.isXAI, isDashScope: provider.isDashScope, isCerebras: provider.isCerebras, providerInstanceId: provider.providerInstanceId)
        }

        // [T-xai-priority-processing] xAI Priority Processing, agent Chat
        // Completions path. This is the one that matters in practice: xAI is an
        // OpenAI-compatible Chat Completions provider, so normal Grok chat flows
        // through here rather than the Responses builders.
        if provider.sendsPriorityServiceTier {
            body["service_tier"] = "priority"
        }

        let (lineStream, _) = try await provider.streamRaw(body: body, isResponsesAPI: false)

        return AsyncThrowingStream { continuation in
            let task = Task {
                var emittedTextStart = false
                var hasToolCalls = false
                // Track parallel tool calls by index: [index: (id, name, accumulatedJSON)]
                var toolCallAccum: [Int: (id: String, name: String, json: String)] = [:]
                // Accumulate reasoning_content from thinking models (Kimi, DeepSeek, QwQ, etc.)
                var reasoningContent = ""
                // True once we've seen ANY reasoning field on the wire — even an empty
                // string. DeepSeek V4 emits `reasoning_content: ""` legitimately and we
                // round-trip that empty value back as history rather than fabricating
                // placeholder text the model would learn to imitate.
                var sawReasoningFieldEver = false
                // [T-openai-done-overwrite] GH#263. Set once a finish_reason chunk
                // has yielded `.done`. OpenRouter (and OpenAI) always follow it
                // with `data: [DONE]`, and the [DONE] branch used to yield a
                // SECOND `.done(.endTurn)` — which the consumer let win, so a
                // truncated reply (`length` → .maxTokens) or a content-filter
                // block (.refusal) was reported as "Model returned an empty
                // response". The first terminal reason is the real one.
                var emittedDone = false
                // [T-openrouter-reasoning-details] Count of opaque
                // `reasoning.encrypted` items seen, for the finish log line.
                var encryptedReasoningChunks = 0
                // [T-ios-think-prefix-live-stream] Parser for content-embedded
                // <think> prefixes (MiniMax M-series, Qwen, …): streams the
                // reasoning live and trims the post-</think> body.
                var thinkParser = ThinkPrefixStreamParser()
                // [T-dsml-tool-calls] Some relays (observed 2026-11-08 with
                // DeepSeek V4.1 Flash) put native tool calls in `content` as
                // DSML text instead of the OpenAI `tool_calls` array. Hold
                // that block back, stream the prose before it, and convert
                // the block into real tool events when the turn ends.
                var dsml = DSMLStreamFilter()

                /// Flush the DSML tail and emit any finished calls. Returns
                /// true when calls were emitted (the turn is a tool turn).
                func flushDSML() -> Bool {
                    let tail = dsml.finish()
                    if !tail.visible.isEmpty { emitParsed(thinkParser.consume(tail.visible)) }
                    guard !hasToolCalls, !tail.calls.isEmpty else { return false }
                    for (i, call) in tail.calls.enumerated() {
                        let id = "dsml-\(UUID().uuidString.prefix(8))-\(i)"
                        continuation.yield(.contentBlockStart(.toolUse(id: id, name: call.0)))
                        continuation.yield(.toolCallComplete(id: id, name: call.0, args: call.1, metadata: nil))
                    }
                    hasToolCalls = true
                    diagYieldedAnyContent = true
                    return true
                }

                // Diagnostic state: capture the first few raw SSE lines and a
                // count of chunks parsed so we can attribute "empty response"
                // failures to the actual on-wire shape (e.g. servers that
                // ship JSON without the `data: ` SSE prefix, send `\r\n`
                // separators we drop, or emit a single blob then close). The
                // capture is replayed only when the stream closes without
                // having yielded any visible content, so the happy path
                // stays quiet.
                var diagFirstLines: [String] = []
                var diagLineCount = 0
                var diagDataLineCount = 0
                var diagYieldedAnyContent = false
                let diagCaptureLimit = 8
                // [T-agent-model-identity] Chunk-level `model`, reported once.
                var reportedModel: String? = nil

                // Emit a (thinking, visible) pair from the think parser:
                // thinking accumulates for end-of-turn persistence and streams
                // live as .thinkingDelta (same gating as the reasoning_content
                // field path); visible opens the text block on first output.
                func emitParsed(_ out: (thinking: String, visible: String)) {
                    if !out.thinking.isEmpty {
                        reasoningContent += out.thinking
                        if thinkingLevel.isEnabled { continuation.yield(.thinkingDelta(out.thinking)) }
                    }
                    if !out.visible.isEmpty {
                        if !emittedTextStart {
                            continuation.yield(.contentBlockStart(.text))
                            emittedTextStart = true
                        }
                        continuation.yield(.textDelta(out.visible))
                        diagYieldedAnyContent = true
                    }
                }

                do {
                    for try await line in lineStream {
                        diagLineCount += 1
                        if diagFirstLines.count < diagCaptureLimit {
                            diagFirstLines.append(line.count > 240 ? String(line.prefix(240)) + "…" : line)
                        }
                        guard let payload = Self.ssePayload(from: line) else { continue }
                        diagDataLineCount += 1
                        if payload == "[DONE]" {
                            // Flush the think parser's tail (cross-chunk tag
                            // fragment / withheld trailing whitespace).
                            emitParsed(thinkParser.finishTurn())
                            _ = flushDSML()
                            if sawReasoningFieldEver || !reasoningContent.isEmpty {
                                continuation.yield(.reasoningContent(reasoningContent))
                            }
                            // A proxy that sends no finish_reason still needs
                            // [DONE] to end the turn.
                            if !emittedDone {
                                let reason: AgentStopReason = hasToolCalls ? .toolUse : .endTurn
                                continuation.yield(.done(stopReason: reason))
                                emittedDone = true
                            }
                            break
                        }

                        guard let data = payload.data(using: .utf8),
                              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

                        // HTTP 200 can still carry a structured service error.
                        // Preserve string codes/types; never synthesize an HTTP
                        // status from an arbitrary numeric JSON error code.
                        if let failure = self.provider.streamLimitRejection(in: event, payloadBytes: payload.utf8.count, responses: false) {
                            throw failure
                        }
                        if let error = ProviderServiceError.streamError(in: event) {
                            if case .providerError(let msg) = error { throw LLMError.providerError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)) }
                            if case .transientError(let msg, let code) = error { throw LLMError.transientError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048), statusCode: code) }
                            throw error
                        }

                        // [T-agent-model-identity] Every chunk carries the served
                        // model id; yield the first non-empty one.
                        if reportedModel == nil, let m = event["model"] as? String, !m.isEmpty {
                            reportedModel = m
                            continuation.yield(.responseModel(m))
                        }

                        // Usage
                        if let usage = event["usage"] as? [String: Any] {
                            let details = usage["prompt_tokens_details"] as? [String: Any]
                            // DeepSeek reports cache hits at `usage.prompt_cache_hit_tokens`
                            // instead of the OpenAI-native `prompt_tokens_details.cached_tokens`.
                            let cacheRead = (details?["cached_tokens"] as? Int)
                                ?? (usage["prompt_cache_hit_tokens"] as? Int)
                            let promptTokens = usage["prompt_tokens"] as? Int ?? 0
                            // `prompt_tokens` is the FULL input (cached + fresh); subtract the
                            // cached portion so `inputTokens` is fresh-only — matching
                            // OpenAIProvider.parseChatCompletionsUsage(). Without this,
                            // latestContextTokens = inputTokens + cacheReadTokens double-counts
                            // the cached tokens, inflating "Input (incl. cache)" by ~2x.
                            let freshInput = (cacheRead.map { promptTokens - $0 }).flatMap { $0 >= 0 ? $0 : nil } ?? promptTokens
                            let u = LLMUsage(
                                inputTokens: freshInput,
                                outputTokens: usage["completion_tokens"] as? Int ?? 0,
                                cacheCreationInputTokens: details?["cache_creation_input_tokens"] as? Int,
                                cacheReadInputTokens: cacheRead
                            )
                            continuation.yield(.usage(u))
                        }

                        guard let choices = event["choices"] as? [[String: Any]],
                              let choice = choices.first else { continue }

                        let finishReason = choice["finish_reason"] as? String
                        let delta = choice["delta"] as? [String: Any] ?? [:]

                        // Reasoning content from thinking models via dedicated fields.
                        // Preserve empty strings — DeepSeek V4 emits them legitimately
                        // and round-tripping the empty value avoids fabricating placeholder
                        // text that the model would otherwise learn to imitate.
                        var sawReasoningField = false
                        if let rc = delta["reasoning_content"] as? String {
                            sawReasoningField = true
                            reasoningContent += rc
                            if thinkingLevel.isEnabled, !rc.isEmpty { continuation.yield(.thinkingDelta(rc)) }
                        }
                        if let rc = delta["reasoning"] as? String {
                            sawReasoningField = true
                            reasoningContent += rc
                            if thinkingLevel.isEnabled, !rc.isEmpty { continuation.yield(.thinkingDelta(rc)) }
                        }
                        // [T-copilot-reasoning-fields] GitHub Copilot streams its
                        // reasoning as `delta.reasoning_text`:
                        //
                        //     "delta":{"content":null,"role":"assistant",
                        //              "reasoning_text":" this is a standard mod"}
                        //
                        // This branch knew only the two names above, so every such
                        // delta was parsed as nothing — 274 of them on one observed
                        // Android turn, ending with reasoningLen=0. The model really
                        // did reason and the user saw a blank Thinking block.
                        //
                        // The name is not new to this file: the Responses API branch
                        // has handled `response.reasoning_text.delta` all along. Only
                        // the chat-completions branch had never seen it, which is the
                        // path Copilot takes (it sets no forceResponsesAPI).
                        if let rc = delta["reasoning_text"] as? String {
                            sawReasoningField = true
                            reasoningContent += rc
                            if thinkingLevel.isEnabled, !rc.isEmpty { continuation.yield(.thinkingDelta(rc)) }
                        }
                        // [T-openrouter-reasoning-details] GH#263. OpenRouter also
                        // (and for some models ONLY) streams reasoning as a
                        // structured array:
                        //
                        //   "reasoning_details":[{"type":"reasoning.text","text":"…"},
                        //                        {"type":"reasoning.summary","summary":"…"},
                        //                        {"type":"reasoning.encrypted","data":"…"}]
                        //
                        // None of the string reads above see it, so a model that
                        // spent its whole budget reasoning this way ended with
                        // text empty AND reasoning empty — "empty response".
                        //
                        // When the same chunk already carried non-empty string
                        // reasoning, OpenRouter is sending the SAME text twice
                        // (string + details); reading both would double it.
                        let chunkHadStringReasoning = ["reasoning_content", "reasoning", "reasoning_text"]
                            .contains { ((delta[$0] as? String) ?? "").isEmpty == false }
                        if !chunkHadStringReasoning,
                           let details = delta["reasoning_details"] as? [[String: Any]] {
                            for item in details {
                                let text: String?
                                switch item["type"] as? String {
                                case "reasoning.text": text = item["text"] as? String
                                case "reasoning.summary": text = item["summary"] as? String
                                case "reasoning.encrypted":
                                    // Opaque: nothing to show, but the model did reason.
                                    sawReasoningField = true
                                    encryptedReasoningChunks += 1
                                    text = nil
                                default: text = nil
                                }
                                guard let rc = text else { continue }
                                sawReasoningField = true
                                reasoningContent += rc
                                if thinkingLevel.isEnabled, !rc.isEmpty { continuation.yield(.thinkingDelta(rc)) }
                            }
                        }
                        // Also check model-specific interleaved field (e.g. "reasoning_details")
                        if thinkingLevel.isEnabled,
                           let field = self.model.interleavedReasoningField,
                           field != "reasoning_content",
                           // [T-copilot-reasoning-fields] `reasoning` and
                           // `reasoning_text` are consumed above; without these
                           // a model configured with either as its interleaved
                           // field would have every delta counted twice.
                           field != "reasoning",
                           field != "reasoning_text",
                           let rc = delta[field] as? String {
                            sawReasoningField = true
                            reasoningContent += rc
                            if !rc.isEmpty { continuation.yield(.thinkingDelta(rc)) }
                        }
                        if sawReasoningField { sawReasoningFieldEver = true }

                        // Text delta — route through the think-prefix parser so
                        // models that embed reasoning in content (MiniMax
                        // M-series, Qwen, DeepSeek via OpenRouter, etc.) stream
                        // their thinking live and get a trimmed body.
                        if let text = delta["content"] as? String, !text.isEmpty {
                            let visible = dsml.consume(text)
                            if !visible.isEmpty { emitParsed(thinkParser.consume(visible)) }
                        }

                        // Tool call deltas
                        if let toolCalls = delta["tool_calls"] as? [[String: Any]] {
                            // Resolve a still-undecided short buffer (e.g. text
                            // shorter than "<think>") to visible body NOW —
                            // otherwise the ViewModel's pre-tool flush would
                            // commit a truncated snapshot and the trailing
                            // chars wouldn't reach the UI until finish_reason
                            // (seconds later, after the full tool_call
                            // arguments have streamed in).
                            emitParsed(thinkParser.resolveAtToolBoundary())
                            for tc in toolCalls {
                                guard let index = tc["index"] as? Int else { continue }
                                let fn = tc["function"] as? [String: Any] ?? [:]

                                // Guard against empty id/name: DeepSeek V4 Flash sends
                                // id:"" name:"" on every arguments delta chunk (unlike
                                // OpenAI, which omits them after the first chunk). Since
                                // `"" as? String` binds successfully, an unguarded check
                                // would treat each delta as a NEW tool call and overwrite
                                // the valid accumulator entry with empty values.
                                if let id = tc["id"] as? String, !id.isEmpty,
                                   let name = fn["name"] as? String, !name.isEmpty {
                                    // New tool call start
                                    emittedTextStart = false
                                    hasToolCalls = true
                                    toolCallAccum[index] = (id: id, name: name, json: "")
                                    continuation.yield(.contentBlockStart(.toolUse(id: id, name: name)))
                                    diagYieldedAnyContent = true
                                }

                                if let argDelta = fn["arguments"] as? String,
                                   var entry = toolCallAccum[index] {
                                    entry.json += argDelta
                                    toolCallAccum[index] = entry
                                    continuation.yield(.toolInputDelta(name: entry.name, accumulated: entry.json))
                                }
                            }
                        }

                        // Finish reason
                        // [T-intern-s2-empty-finish-reason] Some providers
                        // (e.g. intern-s2-preview) send `"finish_reason": ""` on
                        // EVERY streaming chunk instead of OpenAI's `null`/omitted.
                        // An empty string still binds via `if let`, so without the
                        // `!isEmpty` guard the very first chunk would flush the
                        // tool call before its arguments finished accumulating —
                        // emitting an empty-args ({}) tool call and orphaning the
                        // real argument deltas in later chunks.
                        if let fr = finishReason, !fr.isEmpty {
                            // Flush the think parser's tail (idempotent — the
                            // [DONE] handler may flush again harmlessly).
                            emitParsed(thinkParser.finishTurn())
                            _ = flushDSML()
                            logger.info("SSE finish_reason=\(fr) hasToolCalls=\(hasToolCalls) emittedTextStart=\(emittedTextStart) reasoningLen=\(reasoningContent.count) encryptedReasoningChunks=\(encryptedReasoningChunks)")
                            // Emit completed tool calls
                            for (_, entry) in toolCallAccum.sorted(by: { $0.key < $1.key }) {
                                let args = Self.parseJsonToDict(entry.json)
                                if args.isEmpty {
                                    Self.diagEmptyToolArgs(rawJson: entry.json, toolName: entry.name, toolId: entry.id, model: self.model.id, source: "chatCompletions.finishReason")
                                }
                                continuation.yield(.toolCallComplete(
                                    id: entry.id, name: entry.name, args: args, metadata: nil
                                ))
                            }
                            toolCallAccum.removeAll()

                            // Emit accumulated reasoning content from thinking models.
                            // Also emit when the field appeared on the wire as an empty
                            // string (DeepSeek V4) so the assistant turn round-trips an
                            // empty `reasoning_content` instead of nil → placeholder.
                            if sawReasoningFieldEver || !reasoningContent.isEmpty {
                                continuation.yield(.reasoningContent(reasoningContent))
                            }

                            let reason: AgentStopReason
                            switch fr {
                            case "tool_calls": reason = .toolUse
                            case "length": reason = .maxTokens
                            case "content_filter":
                                logger.warning("[OpenAIStream] finish_reason=content_filter — OpenAI safety system blocked this response")
                                reason = .refusal
                            default: reason = hasToolCalls ? .toolUse : .endTurn
                            }
                            if !emittedDone {
                                continuation.yield(.done(stopReason: reason))
                                emittedDone = true
                            }
                        }
                    }
                    _ = flushDSML()
                    // Empty-stream diagnostic. The "no content, no stop reason"
                    // detector higher up will throw transientError on this
                    // outcome; before that fires, dump what actually came over
                    // the wire so a third-party provider that ships raw JSON,
                    // unusual delimiters, or a one-shot blob can be triaged
                    // from logs without re-running the request.
                    if !diagYieldedAnyContent && !sawReasoningFieldEver {
                        let preview = diagFirstLines.joined(separator: " | ")
                        logger.warning("[OpenAIStream] empty stream diagnostic — totalLines=\(diagLineCount) dataLines=\(diagDataLineCount) firstLines=\(preview)")
                    }
                    continuation.finish()
                } catch {
                    let failure: Error = (error as? ProviderTurnLimitRejection).map { $0 as Error }
                        ?? (error as? ProviderContextCapacityRejection).map { $0 as Error }
                        ?? self.provider.mapError(error)
                    continuation.finish(throwing: failure)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Responses API (OAuth/Codex mode)

    private func streamResponsesAPI(
        messages: [AgentMessage],
        systemPrompt: String?,
        tools: [AgentToolDefinition],
        maxTokens: Int,
        thinkingLevel: ThinkingLevel = .off
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        let inputMessages = convertMessagesResponsesAPI(messages, continuation: ProviderTurnRun.continuationRequest)
        let responsesTools = convertToolsResponsesAPI(tools)

        let isCodexOAuth = !provider.forceResponsesAPI && provider.isOAuth && provider.customBaseURL == nil

        var body: [String: Any] = [
            "model": model.id,
            "stream": true,
            "store": false,
            "parallel_tool_calls": true,
            "input": inputMessages,
        ]
        // Stable per-conversation key so the Responses API can hit prompt cache
        // across turns. Codex CLI sets this to its conversation_id; we don't have
        // one at this layer, so we derive a stable hash from the first user
        // message's text, which is prepended every turn of the same chat.
        // Required for custom/third-party endpoints (e.g. sub2api) that do not
        // synthesize a fallback key server-side — see Wei-Shaw/sub2api#1134.
        //
        // [T-ios-prompt-cache-key-400] Now gated. Unlike the chat path this one
        // deliberately KEEPS the key for `forceResponsesAPI` relays: that flag
        // is an explicit "this base speaks the Responses API" opt-in, sub2api is
        // the documented reason the field was added here, and those relays need
        // it because they synthesize no server-side fallback. What is excluded
        // is the un-opted-in custom base — the case that produced the 400.
        if Self.shouldSendPromptCacheKey(for: provider) {
            body["prompt_cache_key"] = Self.derivePromptCacheKey(from: messages)
        }
        // Thinking level → Responses API `reasoning.effort`.
        // Applies to every Responses flavor (Codex OAuth + forceResponsesAPI +
        // custom-base). Previously only Codex honored the user's level, so
        // Responses-API provider types silently ignored thinking settings.
        var reasoningRequested = false
        // [T-ios-mistral-reasoning-422] Mistral rejects the reasoning request
        // parameter outright (`422 extra_forbidden body.reasoning`, OpenMinis#87),
        // and its ChatCompletionRequest-era guard only ever covered the Chat
        // Completions path (the `if !provider.isMistral` around
        // injectThinkingParams). This builder is a SECOND, independent injection
        // site: a Mistral instance with useResponsesAPI enabled reached it
        // ungated and put `reasoning` back on the wire. Suppress the whole block
        // — for Mistral the answer to "should any thinking field be sent" is
        // NEVER, on every request path.
        if provider.isMistral {
            // No reasoning key, and reasoningRequested stays false so the
            // encrypted-reasoning include below is skipped too.
        } else if thinkingLevel.isEnabled, let effort = Self.reasoningEffort(for: model, level: thinkingLevel) {
            // `summary: "auto"` opts in to streaming the human-readable
            // reasoning summary (delivered as `response.reasoning_summary_text.delta`
            // SSE events). Without it the Responses API only returns
            // `encrypted_content`, so the UI has nothing to show except a
            // token count. Safe to send to every Responses-flavor endpoint:
            // OpenAI ignores unknown variants and falls back to "auto"-equiv.
            body["reasoning"] = ["effort": effort, "summary": "auto"]
            reasoningRequested = true
        } else if isCodexOAuth {
            // Codex requires a `reasoning` object on every request — fall back
            // to "low" when the user has thinking off.
            body["reasoning"] = ["effort": "low", "summary": "auto"]
            reasoningRequested = true
        } else if model.supportsReasoning ?? false,
                  let offEffort = Self.explicitOffEffort(for: provider, model: model, level: thinkingLevel) {
            // [T-thinking-off-explicit] Thinking OFF on a reasoning-capable
            // model: send the explicit off tier instead of omitting the
            // `reasoning` key — omission lets the vendor default kick in.
            // Same ALLOWLIST as the Chat path (official OpenAI → "none",
            // Volcano Ark → "minimal"); vendors with undocumented off
            // semantics keep the historical omission. No summary/include:
            // nothing should stream back.
            body["reasoning"] = ["effort": offEffort]
        }
        // Request the encrypted reasoning payload whenever reasoning is
        // requested. The `encrypted_content` is opaque + model-specific; we
        // capture it on each turn and echo back to the SAME model id on
        // subsequent requests (see ReasoningEcho + convertMessagesResponsesAPI
        // for the model-id-gated round-trip). Applies to every Responses-API
        // model that supports reasoning — Codex OAuth, gpt-5.x, o-series,
        // and any future model the server recognizes. Not model-name-gated.
        if reasoningRequested {
            body["include"] = ["reasoning.encrypted_content"]
        }
        // [T-responses-max-output-tokens] The function always RECEIVED
        // maxTokens (dynamicMaxTokens result: model override + context-window
        // aware) but never wrote it into the body — so Responses-API vendors
        // fell back to their own tiny defaults (Ark 4096, some relays 1000)
        // and long outputs were truncated. Official field name for the
        // Responses API is max_output_tokens (NOT max_completion_tokens).
        // Codex OAuth is EXCLUDED: its body shape is part of the codex_cli
        // client fingerprint (same discipline as the extra-body skip in
        // OpenAIProvider) and the ChatGPT backend applies its own generous
        // output limit — the truncation complaint only concerns third-party
        // Responses vendors.
        if maxTokens > 0, !isCodexOAuth {
            body["max_output_tokens"] = maxTokens
        }
        if let sys = systemPrompt, !sys.isEmpty {
            body["instructions"] = sys
        }
        if !responsesTools.isEmpty {
            body["tools"] = responsesTools
            body["tool_choice"] = "auto"
        }
        // [T-codex-fast-mode] Fast Mode toggle ("..." menu). This is the CHAT
        // agent-loop body builder — the injection in
        // OpenAIProvider.buildResponsesAPIRequest covers only the offload /
        // non-agent paths, which is why the first device trace showed Codex
        // requests without the field. Wire value: codex_cli_rs sends
        // service_tier="priority" for its Fast mode. Broadened
        // from Codex-OAuth-only to every Responses-API flavor (this
        // function IS the Responses path — incl. forceResponsesAPI relays
        // like sub2api, which pass service_tier through) gated on a
        // gpt-family model id, mirroring the official fast catalog.
        // [T-codex-speed-tier] Keep the official three-state behavior in the
        // Agent Responses path as well as the offload path.
        if let tier = SpeedTierSettings.responsesServiceTier(
            stored: SpeedTierSettings.storedTier(), modelId: model.id) {
            body["service_tier"] = tier
        }
        if let note = SpeedTierSettings.ultrafastUnsupportedNote(
            stored: SpeedTierSettings.storedTier(), modelId: model.id) {
            logger.info("[SpeedTier] \(note)")
        }
        // [T-xai-priority-processing] xAI Priority Processing, agent Responses
        // path. Reads the same global Fast Mode toggle as the block above; the
        // two are mutually exclusive in practice (that one requires a gpt-family
        // model id, this one an xAI host) and would write the identical value
        // anyway, so they cannot conflict.
        if provider.sendsPriorityServiceTier {
            body["service_tier"] = "priority"
        }

        let (original, status) = try await provider.streamRaw(body: body, isResponsesAPI: true)
        let lineStream: LocalCallPrefix.Lines
        let partialAttempt = ProviderTurnRun.summaryRequest
        if status == 200, let run = ProviderTurnRun.current, run.hasSummaryRecovery(),
           !ProviderTurnRun.isRecoverySummary, let partialAttempt, !run.usesReducedMarker(),
           !run.hasStreamEvents(), !run.usesContinuation, !isCodexOAuth, !provider.isOAuth, !provider.isAzure,
           !provider.codexClientMask, provider.perRequestHeaders == nil, provider.overrideExtraBody.isEmpty,
           let context = provider.turnCompactionContext, !responsesTools.isEmpty,
           responsesTools.allSatisfy({ $0["type"] as? String == "function" }),
           let snapshot = try? JSONSerialization.data(withJSONObject: body) {
            let functions = Set(responsesTools.compactMap { $0["name"] as? String })
            lineStream = LocalCallPrefix.protect(original, functions: functions) { [self] in
                try Task.checkCancellation()
                guard partialAttempt.closePartialInput(), ProviderTurnRun.summaryRequest === partialAttempt,
                      !run.hasStreamEvents(), await run.enabled(), await run.ownsTurn(),
                      await context.validate(), run.taskBudget.takePartialInputRepair() else { return nil }
                try await Task.sleep(nanoseconds: 1_000_000_000)
                try Task.checkCancellation()
                guard await run.enabled(), await context.validate(), await run.ownsTurn(),
                      !run.hasStreamEvents(), !Task.isCancelled,
                      let unchanged = try JSONSerialization.jsonObject(with: snapshot) as? [String:Any] else {
                    throw ProviderChatAPIError.requestScopeChanged
                }
                logger.info("[PartialInput] session=\(CompactLifecycleTrace.fingerprint(run.sessionForTrace ?? "unknown")) reason=upstream_http2 policy=same_key_once")
                do {
                    let (fresh, _) = try await self.provider.streamRaw(body: unchanged, isResponsesAPI: true,
                        partialRepair: (run, context))
                    return fresh
                } catch is CancellationError { throw CancellationError() }
                catch { throw ProviderChatAPINoReplayFailure(underlying: error) }
            }
        } else { lineStream = original }

        return AsyncThrowingStream { continuation in
            let task = Task {
                var emittedTextStart = false
                var hasToolCalls = false
                // Track current function call items: [item_id: (call_id, name, accumulatedJSON)]
                var functionCallAccum: [String: (callId: String, name: String, json: String)] = [:]

                // Per-item streamed summary text. Keyed by reasoning item id.
                // OpenAI Responses API can emit multiple reasoning items in a
                // single response (think → tool → think → tool …). Each item is
                // its own thinking block on the UI side; merging them into one
                // accumulator was the source of the "block 2 overwrites block 1"
                // and stale-prefix bugs.
                var reasoningTextPerItem: [String: String] = [:]
                // Insertion order so we can stitch items back together for the
                // legacy aggregated `reasoningContent` carry-back below.
                var reasoningItemOrder: [String] = []
                // Id of the most recently `output_item.added`-announced reasoning
                // item — deltas reference items by `item_id` on the event payload,
                // but a defensive fallback in case the field is absent.
                var currentReasoningItemId: String? = nil
                var pendingEcho = ResponsesReasoningBuffer()

                do {
                    for try await line in lineStream {
                        guard let payload = Self.ssePayload(from: line) else { continue }
                        if payload == "[DONE]" { break }

                        guard let data = payload.data(using: .utf8),
                              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }

                        let type = event["type"] as? String ?? ""
                        if let failure = self.provider.streamLimitRejection(in: event, payloadBytes: payload.utf8.count, responses: true) {
                            throw failure
                        }
                        if let error = ProviderServiceError.streamError(in: event) {
                            if case .providerError(let msg) = error { throw LLMError.providerError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)) }
                            if case .transientError(let msg, let code) = error { throw LLMError.transientError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048), statusCode: code) }
                            throw error
                        }

                        switch type {
                        // Reasoning text deltas (Responses API)
                        case "response.reasoning_text.delta",
                             "response.reasoning_summary_text.delta":
                            if let delta = event["delta"] as? String, !delta.isEmpty {
                                let itemId = (event["item_id"] as? String) ?? currentReasoningItemId
                                if let itemId {
                                    if reasoningTextPerItem[itemId] == nil {
                                        reasoningTextPerItem[itemId] = ""
                                        if !reasoningItemOrder.contains(itemId) {
                                            reasoningItemOrder.append(itemId)
                                        }
                                    }
                                    reasoningTextPerItem[itemId, default: ""] += delta
                                }
                                if thinkingLevel.isEnabled {
                                    continuation.yield(.thinkingDelta(delta))
                                }
                            }

                        case "response.output_text.delta":
                            if !emittedTextStart {
                                continuation.yield(.contentBlockStart(.text))
                                emittedTextStart = true
                            }
                            if let delta = event["delta"] as? String {
                                continuation.yield(.textDelta(delta))
                            }

                        case "response.function_call_arguments.delta":
                            if let itemId = event["item_id"] as? String,
                               let delta = event["delta"] as? String,
                               var entry = functionCallAccum[itemId] {
                                entry.json += delta
                                functionCallAccum[itemId] = entry
                                continuation.yield(.toolInputDelta(name: entry.name, accumulated: entry.json))
                            }

                        case "response.output_item.done":
                            if let item = event["item"] as? [String: Any],
                               let itemType = item["type"] as? String,
                               itemType == "reasoning" {
                                // Some relays omit this item or its payload from the final snapshot.
                                pendingEcho.record(item, index: event["output_index"] as? Int)
                                let itemId = item["id"] as? String ?? ""
                                if currentReasoningItemId == itemId {
                                    currentReasoningItemId = nil
                                }
                            } else if let item = event["item"] as? [String: Any],
                               let itemType = item["type"] as? String,
                               itemType == "function_call",
                               let itemId = item["id"] as? String,
                               let entry = functionCallAccum[itemId] {
                                let combinedId = Self.combineResponsesAPIIds(callId: entry.callId, fcId: itemId)
                                let args = Self.parseJsonToDict(entry.json)
                                if args.isEmpty {
                                    Self.diagEmptyToolArgs(rawJson: entry.json, toolName: entry.name, toolId: combinedId, model: self.model.id, source: "responsesAPI.outputItemDone")
                                }
                                continuation.yield(.toolCallComplete(
                                    id: combinedId, name: entry.name, args: args, metadata: nil
                                ))
                                functionCallAccum.removeValue(forKey: itemId)
                            }

                        case "response.output_item.added":
                            if let item = event["item"] as? [String: Any],
                               let itemType = item["type"] as? String,
                               itemType == "reasoning" {
                                let itemId = item["id"] as? String ?? ""
                                currentReasoningItemId = itemId
                                if !itemId.isEmpty {
                                    reasoningTextPerItem[itemId] = ""
                                    if !reasoningItemOrder.contains(itemId) {
                                        reasoningItemOrder.append(itemId)
                                    }
                                }
                                logger.info("Reasoning item detected (id: \(itemId.isEmpty ? "?" : itemId))")
                            } else if let item = event["item"] as? [String: Any],
                               let itemType = item["type"] as? String,
                               itemType == "function_call",
                               let itemId = item["id"] as? String,
                               let callId = item["call_id"] as? String,
                               let name = item["name"] as? String {
                                emittedTextStart = false
                                hasToolCalls = true
                                let combinedId = Self.combineResponsesAPIIds(callId: callId, fcId: itemId)
                                functionCallAccum[itemId] = (callId: callId, name: name, json: "")
                                continuation.yield(.contentBlockStart(.toolUse(id: combinedId, name: name)))
                            }

                        case "response.incomplete":
                            // [T-responses-terminal-events] The server ended
                            // the response early; incomplete_details.reason is
                            // "max_output_tokens" or "content_filter". Partial
                            // output has already been streamed — surface WHY it
                            // stopped instead of silently ending the stream.
                            let response = event["response"] as? [String: Any]
                            let reason = ((response?["incomplete_details"] as? [String: Any])?["reason"] as? String) ?? "unknown"
                            logger.error("response.incomplete — reason: \(reason)")
                            throw LLMError.providerError(
                                message: "Response ended incomplete (reason: \(reason))"
                                    + (reason == "max_output_tokens"
                                       ? " — output hit max_output_tokens; raise the model's Max Output Tokens or shorten the request."
                                       : ""))

                        case "response.created":
                            // [T-agent-model-identity] The served model, named by
                            // the API as soon as the response object exists.
                            if let m = (event["response"] as? [String: Any])?["model"] as? String, !m.isEmpty {
                                continuation.yield(.responseModel(m))
                            }

                        case "response.completed":
                            let response = event["response"] as? [String: Any]
                            if let m = response?["model"] as? String, !m.isEmpty {
                                continuation.yield(.responseModel(m))
                            }
                            let apiStatus = response?["status"] as? String
                            let apiStopReason = response?["stop_reason"] as? String
                                ?? (response?["incomplete_details"] as? [String: Any])?["reason"] as? String

                            // Check for reasoning items in output and log reasoning token usage
                            let outputItems = (response?["output"] as? [[String: Any]]) ?? []
                            let finalItems = outputItems.filter { ($0["type"] as? String) == "reasoning" }
                            try Task.checkCancellation()
                            let reasoningItems = pendingEcho.finish(response, output: outputItems)
                            if !finalItems.isEmpty || !reasoningItems.isEmpty {
                                let withPayload = reasoningItems.filter { !(($0["encrypted_content"] as? String) ?? "").isEmpty }.count
                                logger.info("[ResponsesEcho] final=\(finalItems.count) merged=\(reasoningItems.count) encrypted=\(withPayload)")
                            }
                            let usage = response?["usage"] as? [String: Any]
                            let reasoningTokens = (usage?["output_tokens_details"] as? [String: Any])?["reasoning_tokens"] as? Int ?? 0

                            // [T-codex-fast-mode] Server-side receipt: the
                            // response object echoes the EFFECTIVE tier —
                            // "priority" here is the definitive proof Fast
                            // Mode was honored (vs merely requested); the
                            // server silently downgrades to default when the
                            // account/model isn't eligible.
                            let effectiveTier = response?["service_tier"] as? String
                            logger.info("response.completed — status: \(apiStatus ?? "nil"), stop_reason: \(apiStopReason ?? "nil"), service_tier: \(effectiveTier ?? "nil"), hasToolCalls: \(hasToolCalls), reasoningItems: \(reasoningItems.count), reasoningTokens: \(reasoningTokens)")

                            // Aggregate per-item streamed summary text into a
                            // single `reasoningContent` field on the assistant
                            // message. This carries:
                            //   - real summary text (preserved verbatim, no marker)
                            //   - per-item encrypted placeholders (with marker)
                            // through the existing chat-completions converter so
                            // cross-family switches (gpt-5.x → deepseek) strip
                            // appropriately. The UI's thinking blocks are NOT
                            // updated from this string — they were already filled
                            // incrementally by `.thinkingDelta` events at the
                            // correct stream positions.
                            let allText = reasoningItemOrder
                                .compactMap { reasoningTextPerItem[$0] }
                                .filter { !$0.isEmpty }
                                .joined(separator: "\n\n")
                            if !allText.isEmpty {
                                continuation.yield(.reasoningContent(allText))
                            }
                            // No text — leave reasoningContent nil. The
                            // chat-completions converter's
                            // `injectReasoningPlaceholder` branch handles
                            // cross-family carry-back with an empty string.
                            // No UI block was created so nothing to fill.

                            // Capture native reasoning items (id + encrypted_content
                            // + summary[]) for in-memory multi-turn replay. These
                            // are echoed back to the SAME upstream only — a hop to a
                            // different relay degrades to an id-only item in
                            // convertMessagesResponsesAPI rather than replaying a
                            // blob that endpoint cannot decrypt.
                            // See ReasoningEcho for the isolation contract.
                            if !reasoningItems.isEmpty {
                                let captured: [ReasoningEcho.Item] = reasoningItems.compactMap { item in
                                    guard let id = item["id"] as? String else { return nil }
                                    let encrypted = item["encrypted_content"] as? String
                                    let summary: [String] = ((item["summary"] as? [[String: Any]]) ?? []).compactMap { part in
                                        part["text"] as? String
                                    }
                                    // [T-responses-keep-id-only-echo] An item with
                                    // neither encrypted content nor summary text used
                                    // to be dropped here as "nothing useful to echo".
                                    // That was backwards: what it carries is the
                                    // server-minted `id`, and a real id is the ONLY
                                    // thing that may legally appear as `reasoning.id`
                                    // in a later request. Dropping it emptied the echo,
                                    // which sent the turn down the placeholder path —
                                    // the path that used to fabricate an id and 404.
                                    //
                                    // Measured on the live endpoint (store:false):
                                    // replaying a real id with no `encrypted_content`
                                    // returns 200, so keeping these is safe as well as
                                    // useful. Reasoning summaries are off by default,
                                    // and relays commonly strip `encrypted_content`,
                                    // so this is a frequent shape, not a rare one.
                                    return .openaiReasoning(id: id, encryptedContent: encrypted, summary: summary)
                                }
                                if !captured.isEmpty {
                                    let echo = ReasoningEcho(
                                        providerKind: Self.responsesAPIProviderKind,
                                        modelId: self.model.id,
                                        // [T-responses-reasoning-inherit issue #368]
                                        // Stamp the minting upstream so a fallback
                                        // hop between two entries on the SAME relay
                                        // can still replay this.
                                        upstreamIdentity: self.reasoningUpstreamIdentity,
                                        resourceIdentity: self.responsesResourceIdentity,
                                        items: captured
                                    )
                                    continuation.yield(.reasoningEcho(echo))
                                }
                            }
                            // Usage
                            if let usage {
                                let inputDetails = usage["input_tokens_details"] as? [String: Any]
                                let cacheRead = inputDetails?["cached_tokens"] as? Int
                                // `input_tokens` is the FULL input and ALREADY INCLUDES the
                                // cached portion, so subtract it to keep `inputTokens`
                                // fresh-only — the convention every other consumer assumes
                                // (UsageStatsView's hit rate divides by
                                // input + cacheRead + cacheCreate, and latestContextTokens
                                // sums the same way). This parser used to pass `input_tokens`
                                // through raw, double-counting the cached tokens: measured on
                                // device at 9817 input / 7680 cached, the UI showed 43.9%
                                // when the true rate was 78.2%, and latestContextTokens read
                                // 17497 for a context that was really 9817.
                                // Matches OpenAIProvider.parseResponsesAPIUsageDict and
                                // parseChatCompletionsUsage, which both already subtract.
                                let totalInput = usage["input_tokens"] as? Int ?? 0
                                let freshInput = (cacheRead.map { totalInput - $0 }).flatMap { $0 >= 0 ? $0 : nil } ?? totalInput
                                let u = LLMUsage(
                                    inputTokens: freshInput,
                                    outputTokens: usage["output_tokens"] as? Int ?? 0,
                                    cacheCreationInputTokens: nil,
                                    cacheReadInputTokens: cacheRead
                                )
                                continuation.yield(.usage(u))
                            }
                            // Use the API's actual stop reason to decide loop continuation.
                            // Codex models may emit text + function_calls in the same response;
                            // relying on hasToolCalls alone could miss edge cases.
                            // A tool callback is not proof of a complete response.
                            // Keep existing chat behavior, but never verify a rewritten
                            // request from a terminal response explicitly marked incomplete.
                            if ProviderTurnRun.continuationRequest?.snapshot()?.rewritten == true,
                               ((apiStatus != nil && apiStatus != "completed") || apiStopReason != nil) {
                                throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.retryIncomplete)
                            }
                            let reason: AgentStopReason
                            if hasToolCalls {
                                reason = .toolUse
                            } else if apiStatus == "incomplete" && apiStopReason == "content_filter" {
                                logger.warning("[OpenAIStream] response.completed status=incomplete reason=content_filter — OpenAI safety system blocked this response")
                                reason = .refusal
                            } else if apiStatus == "incomplete" {
                                reason = .maxTokens
                            } else {
                                reason = .endTurn
                            }
                            continuation.yield(.done(stopReason: reason))

                        default:
                            break
                        }
                    }
                    continuation.finish()
                } catch let failure as ProviderChatAPINoReplayFailure {
                    // Preserve the cause and the no-replay boundary across the parser.
                    continuation.finish(throwing: failure)
                } catch {
                    let failure: Error = (error as? ProviderTurnLimitRejection).map { $0 as Error }
                        ?? (error as? ProviderContextCapacityRejection).map { $0 as Error }
                        ?? self.provider.mapError(error)
                    continuation.finish(throwing: failure)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Prompt Cache Key

    /// [T-ios-prompt-cache-key-400] Whether this provider may receive the
    /// `prompt_cache_key` request field.
    ///
    /// ALLOWLIST, not blanket — same shape as `explicitOffEffort`. The field is
    /// a pure cache-locality hint with no behavioural meaning, so the cost of
    /// omitting it is a weaker cache hit rate, while the cost of sending it to a
    /// vendor that doesn't know it can be total request failure: strict-schema
    /// gateways answer `400 UNKNOWN_FIELD: 未知请求字段：prompt_cache_key`
    /// (reported against self-hosted deepseek-v4 endpoints) instead of ignoring
    /// the extra key. That asymmetry is why the default must be "don't send".
    ///
    /// Allowed:
    ///   • official OpenAI base (`customBaseURL == nil`, non-Azure) — the vendor
    ///     that defines the field; required on GPT-5.6+ for reliable prefix
    ///     matching.
    ///   • `forceResponsesAPI` relays — an explicit user opt-in declaring the
    ///     base speaks the Responses API (sub2api and friends). These need the
    ///     key because they synthesize no server-side fallback
    ///     (Wei-Shaw/sub2api#1134), and opting in is the user asserting
    ///     Responses-API compatibility.
    ///
    /// Everyone else — plain custom-base OpenAI-compatible endpoints, Azure —
    /// gets the field omitted, which is the pre-regression behaviour.
    ///
    /// TODO: if a specific non-`forceResponsesAPI` gateway is later confirmed to
    /// handle the field correctly, add it here by base-URL match rather than
    /// widening the default.
    static func shouldSendPromptCacheKey(for provider: OpenAIProvider) -> Bool {
        // Automatic discovery is not the user's explicit opt-in to optional
        // relay-specific body fields; neither setup nor correction adds them.
        if let context = provider.chatAPIContext {
            return context.instance.chatAPIFormatMode == .responses
        }
        if provider.customBaseURL == nil && !provider.isAzure { return true }
        return provider.forceResponsesAPI
    }

    /// Derives a stable per-conversation `prompt_cache_key` for the Responses API.
    ///
    /// The Responses API hits prompt cache by matching stable prefixes keyed on
    /// `prompt_cache_key`. Codex CLI sets this to its `conversation_id`; at this
    /// layer we don't have one, so we hash the first user message's text, which
    /// is re-sent verbatim on every turn of the same chat and therefore stable
    /// across turns while differing between chats.
    ///
    /// When there is no user text yet (first turn with an empty placeholder,
    /// tool-only input, etc.) it falls back to hashing the FIRST message's
    /// structural shape instead. That shape is re-sent verbatim on later turns,
    /// so the key stays stable for the conversation.
    ///
    /// It used to return a fresh `UUID()` in that case, which guaranteed a
    /// different key on every request of such a conversation and therefore a
    /// permanent 100% cache miss — the exact failure mode this key exists to
    /// prevent. A constant is not an option either: distinct conversations must
    /// not collide onto one key.
    private static func derivePromptCacheKey(from messages: [AgentMessage]) -> String {
        for msg in messages where msg.role == .user {
            for part in msg.parts {
                if case .text(let t) = part, !t.isEmpty {
                    return cacheKey(hashing: t)
                }
            }
        }
        // No user text anywhere — derive from the first message's shape so the
        // key is still deterministic across turns.
        if let first = messages.first {
            let shape = first.parts.map { part -> String in
                switch part {
                case .text(let t): return "t:\(t.count)"
                case .toolUse(let id, let name, _, _): return "tu:\(name):\(id)"
                case .toolResult(let id, let name, _, _, _, _, _, _, _): return "tr:\(name):\(id)"
                case .imageData(_, let mime, _): return "img:\(mime)"
                }
            }.joined(separator: "|")
            if !shape.isEmpty {
                return cacheKey(hashing: "\(first.role)|\(shape)")
            }
        }
        // Truly nothing to key on (empty message list). Constant rather than a
        // random UUID: with no content there is no prefix to collide over, and a
        // fixed value at least lets consecutive such requests share a cache
        // entry instead of guaranteeing a miss.
        return cacheKey(hashing: "minis-empty-conversation")
    }

    /// `minis-<first 32 hex of SHA256>` — the shared shape for every cache key
    /// this type derives.
    private static func cacheKey(hashing input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "minis-\(hex.prefix(32))"
    }

    // MARK: - Thinking Config

    /// [T-thinking-off-explicit] The wire value for "thinking OFF", or nil to
    /// keep the historical omit-the-field behavior. ALLOWLIST, not blanket:
    /// the first pass sent "minimal" to every custom-base vendor and the
    /// on-device sweep showed why that's wrong — MiMo's strict enum rejects
    /// it outright, and generic-branch vendors with unknown semantics (xAI
    /// grok, NVIDIA NIM-hosted models) can't be assumed to accept it either.
    /// Only vendors whose off tier is DOCUMENTED get an explicit value:
    ///   • official OpenAI base → "none" (their documented off tier);
    ///   • Volcano Ark (volces/ark bases, seed/doubao families) → "minimal"
    ///     (their smallest tier — the vendor whose non-off default motivated
    ///     this fix in the first place).
    /// Everyone else keeps field omission = the vendor's own default, which
    /// is exactly the pre-fix behavior.
    static func explicitOffEffort(for provider: OpenAIProvider, model: LLMModel, level: ThinkingLevel) -> String? {
        guard !level.isEnabled else { return nil }
        if provider.customBaseURL == nil && !provider.isAzure { return "none" }
        let base = provider.customBaseURL?.lowercased() ?? ""
        let lid = model.id.lowercased()
        if base.contains("volces") || base.contains("ark.")
            || lid.contains("seed-") || lid.contains("doubao") {
            return "minimal"
        }
        return nil
    }

    /// Returns the reasoning effort level string for the model, or nil if not supported.
    /// [T-xhigh-effort-clamp] Model families whose backends only accept
    /// low/medium/high for reasoning_effort and reject "xhigh" outright
    /// (MiMo-2.5/Pro → 400 literal_error; Agnes → 422 unknown variant).
    static func reasoningEffort(for model: LLMModel, level: ThinkingLevel = .medium) -> String? {
        guard model.supportsReasoning ?? false else { return nil }
        return switch level {
        case .off: nil
        case .low: "low"
        case .medium: "medium"
        case .high: "high"
        case .xhigh: "xhigh"
        // [T-ios-ultra-effort-clamp] Ultra is a CLIENT-SIDE "Max + multi-agent
        // orchestration" toggle, not a server reasoning-effort tier. The wire
        // `reasoning.effort` field tops out at "max": ChatGPT/Codex compact
        // endpoints reject a literal "ultra" (400 invalid effort / silently
        // ignored), and CLIProxyAPI / sub2api both send "max" for Ultra (their
        // forwarding registries list levels only up to "max"; the "ultra" entry
        // is display-manifest-only and never enters the request body). So clamp
        // ultra → "max" here. If/when we implement the orchestration layer it
        // stays a local behavior; the effort string never becomes "ultra".
        case .max, .ultra: "max"
        }
    }

    /// Inject provider-specific thinking parameters into the Chat Completions request body.
    /// Different OpenAI-compatible providers use different mechanisms:
    ///   - OpenAI native: `reasoning_effort` (low/medium/high)
    ///   - Qwen3: `enable_thinking: true` + `thinking_budget` in extra body
    ///   - DeepSeek/GLM/Kimi/MiniMax: no params needed (model always reasons)
    /// [T-thinking-off-explicit] `offEffort` is the provider-appropriate wire
    /// value for "thinking OFF" ("none" for official OpenAI, "minimal" for
    /// custom-base providers like Volcano Ark whose smallest tier is minimal).
    /// nil = keep the historical omit-the-field behavior. Only the branches
    /// where an explicit off value is known-safe consume it; forced-reasoning
    /// families (DeepSeek pre-V4 / GLM / Kimi / MiniMax) and OpenRouter keep
    /// omitting, because those backends reject or misinterpret an off tier
    /// ("Reasoning is mandatory for this endpoint").
    /// - Parameter unifiedReasoningEffort: [T-unified-reasoning-effort] true when
    ///   the endpoint (Volcengine Ark / Azure) exposes EVERY model through a single
    ///   OpenAI `reasoning_effort` surface. When set, the vendor-native id branches
    ///   (`deepseek-v4` → `thinking:{}`, and the `deepseek/glm/kimi/minimax`
    ///   self-reasoning skip) are bypassed so those models fall through to the
    ///   generic `reasoning_effort` path instead. Only Ark/Azure set this, so
    ///   official direct DeepSeek/GLM/Kimi endpoints keep their native behavior.
    /// Inject the provider-specific thinking parameters for one request.
    ///
    /// [T-thinking-rules-phase1] The body of this function used to be a six-branch
    /// if-return chain keyed on model-id substrings. That logic now lives in
    /// `ThinkingRuleResolver` as a data-driven rule registry (see design §4/§5); this
    /// remains as the call-site-compatible entry point so every caller — and the golden
    /// snapshot that pins this exact signature — is unchanged.
    ///
    /// Behaviour is byte-for-byte identical to the pre-refactor chain, enforced by
    /// ThinkingWireGoldenSnapshotTests (105 rows generated against the old code and
    /// committed before the refactor, fdc28e2b).
    ///
    /// PHASE 1 SCOPE: OpenAI-compatible endpoints only. Gemini and Anthropic keep their
    /// own emitters and are not routed through the resolver yet.
    static func injectThinkingParams(into body: inout [String: Any], model: LLMModel, level: ThinkingLevel, isOpenRouter: Bool = false, maxTokens: Int = 0, offEffort: String? = nil, unifiedReasoningEffort: Bool = false, isMistral: Bool = false, isXAI: Bool = false, isDashScope: Bool = false, isCerebras: Bool = false, providerInstanceId: String? = nil) {
        // [T-thinking-rules-phase2] Load this instance's user-authored rules. Absent an
        // instance id (title-gen references, tests) or with no rules stored, this is []
        // and resolution is byte-for-byte the Phase 1 behaviour.
        let userRules = providerInstanceId.map { ThinkingRuleCache.shared.rules(for: $0) } ?? []
        let ctx = ThinkingResolveContext(
            modelId: model.id,
            supportsReasoning: model.supportsReasoning,
            declaredEffortValues: model.reasoningEffortValues,
            declaresNoEffortTiers: model.declaresNoEffortTiers ?? false,
            effortDeclarationIsAuthoritative: model.effortDeclarationIsAuthoritative ?? false,
            isXAI: isXAI,
            level: level,
            maxTokens: maxTokens,
            isOpenRouter: isOpenRouter,
            usesUnifiedReasoningEffort: unifiedReasoningEffort,
            isMistral: isMistral,
            isDashScope: isDashScope,
            isCerebras: isCerebras,
            offEffort: offEffort,
            userRules: userRules
        )
        // [T-thinking-vision-diag] The INPUTS the decision turned on, logged before the
        // decision itself. Every one of these was reconstructed by hand at least once
        // during the thinking-off 400 investigation — `authoritative` in particular is
        // invisible from the request body, from the model id, and from the endpoint URL,
        // so without it a log reader cannot tell a vendor's own declaration from a guess
        // about somebody else's relay.
        //
        // Debug-level: this is one extra line per request and, unlike the `[resolve]`
        // line below, it is only of interest once something already looks wrong.
        // Metadata only — no prompt, no key, no image.
        thinkingLogger.debug(
            "[resolve.in] model=\(model.id) level=\(level.rawValue)"
            + " supportsReasoning=\(model.supportsReasoning.map(String.init(describing:)) ?? "nil")"
            + " declaredTiers=\(model.reasoningEffortValues.map { "[\($0.joined(separator: ","))]" } ?? "nil")"
            + " authoritative=\(model.effortDeclarationIsAuthoritative.map(String.init(describing:)) ?? "nil")"
            + " noEffortTiers=\(model.declaresNoEffortTiers.map(String.init(describing:)) ?? "nil")"
            + " offEffort=\(offEffort ?? "nil")"
            + " endpoint=[openrouter=\(isOpenRouter) unified=\(unifiedReasoningEffort)"
            + " mistral=\(isMistral) xai=\(isXAI) dashscope=\(isDashScope)]"
            + " userRules=\(userRules.count)"
        )
        let trace = ThinkingRuleResolver.apply(to: &body, ctx: ctx)
        // [T-thinking-rules-observability] Design §8 / OpenMinis#100: which rule actually
        // won must be inspectable, or a rule layer just replaces one hidden variable with
        // a more complicated one. minis-config exposure is Phase 2.
        //
        // [T-thinking-vision-diag] `trace.logLine` now also carries `gates=[…]` whenever a
        // gate intervened, so this single INFO line answers both "which rule won" and
        // "did anything override it, on what evidence" — the two questions the original
        // "Provider error: 400" report could not answer at all.
        thinkingLogger.info("[resolve] model=\(model.id) level=\(level.rawValue) \(trace.logLine)")
    }

    /// [T-thinking-levels-data-driven] The wire effort string for a UI level,
    /// before any per-model clamp. Single source for the mapping that was
    /// previously re-spelled in each branch.
    ///
    /// `.off` maps to "low" so callers can use this unconditionally — every
    /// caller guards on `level.isEnabled` first, and the OFF wire value is
    /// chosen separately by `explicitOffEffort`.
    /// [T-ios-ultra-effort-clamp] `.ultra` is a client-side orchestration
    /// concept; on the wire it tops out at "max".
    static func wireEffort(for level: ThinkingLevel) -> String {
        switch level {
        case .off, .low: "low"
        case .medium: "medium"
        case .high: "high"
        case .xhigh: "xhigh"
        case .max, .ultra: "max"
        }
    }

    /// [T-reasoning-effort-data-driven] Snap an effort string onto the tiers the
    /// model actually declares.
    ///
    /// Necessary because the catalog's effort sets are far from uniform —
    /// `["low","medium","high"]`, `["high","max"]`, `["high","xhigh"]`,
    /// `["none","high","max"]` all occur. Sending an undeclared tier is the same
    /// class of failure the MiMo/Agnes xhigh clamp already exists for ("Invalid
    /// reasoning_effort: xhigh" 400s), so honoring the declaration is what makes
    /// enabling these families safe.
    ///
    /// Nearest-tier semantics: walk down to the closest declared tier at or below
    /// the request, and only if none exists walk up to the lowest declared one.
    /// Downgrading is preferred because overshooting costs the user money and
    /// latency they did not ask for. `values == nil` (no declaration) passes the
    /// string through untouched, preserving the pre-existing behavior.
    static func clampEffort(_ effort: String, to values: [String]?) -> String {
        guard let values, !values.isEmpty else { return effort }
        if values.contains(effort) { return effort }
        // Canonical weakest → strongest ladder. Anything the catalog lists that
        // isn't on this ladder (unknown future tier) is ignored for ordering
        // purposes but still honored by the exact-match check above.
        let ladder = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]
        guard let want = ladder.firstIndex(of: effort) else { return effort }
        let declared = values.compactMap { v in ladder.firstIndex(of: v).map { ($0, v) } }
            .sorted { $0.0 < $1.0 }
        guard !declared.isEmpty else { return effort }
        if let below = declared.last(where: { $0.0 <= want }) { return below.1 }
        return declared[0].1
    }

    // MARK: - DashScope Cache Control

    /// Inject `cache_control: {"type": "ephemeral"}` breakpoints for DashScope Qwen models.
    /// Breakpoints (up to 4 total per DashScope API):
    ///   1. system prompt — handled at call site (content-block array format)
    ///   2. tools[last]
    ///   3. messages[N-2 user] — penultimate user message
    ///   4. messages[N-1 user] — last user message
    static func injectDashScopeCacheControl(
        messages: inout [[String: Any]],
        tools: inout [[String: Any]]
    ) {
        let cacheControl: [String: String] = ["type": "ephemeral"]

        // Inject on last tool definition
        if !tools.isEmpty {
            var lastTool = tools[tools.count - 1]
            if var fn = lastTool["function"] as? [String: Any] {
                fn["cache_control"] = cacheControl
                lastTool["function"] = fn
            }
            tools[tools.count - 1] = lastTool
        }

        // Inject on last 2 user messages (scanning backwards)
        var injected = 0
        for i in stride(from: messages.count - 1, through: 0, by: -1) {
            guard injected < 2 else { break }
            guard let role = messages[i]["role"] as? String, role == "user" else { continue }

            // Convert content to array format if it's a plain string
            if let text = messages[i]["content"] as? String {
                messages[i]["content"] = [
                    ["type": "text", "text": text, "cache_control": cacheControl],
                ] as [[String: Any]]
            } else if var parts = messages[i]["content"] as? [[String: Any]], !parts.isEmpty {
                // Attach cache_control to the last content block
                parts[parts.count - 1]["cache_control"] = cacheControl
                messages[i]["content"] = parts
            }
            injected += 1
        }
    }

    // MARK: - Chat Completions Message Conversion

    private func convertMessagesChatCompletions(_ messages: [AgentMessage]) -> [[String: Any]] {
        messages.map { msg in
            let role = msg.role == .user ? "user" : "assistant"
            var result: [String: Any] = ["role": role]

            // Check if this is a tool_result message
            let toolResults = msg.parts.compactMap { part -> (String, String, Bool)? in
                if case .toolResult(let id, _, let content, let isError, _, _, _, _, _) = part {
                    return (id, content, isError)
                }
                return nil
            }

            if !toolResults.isEmpty {
                // Tool result messages use role "tool" in Chat Completions
                var toolMessages: [[String: Any]] = []
                for (id, content, _) in toolResults {
                    toolMessages.append([
                        "role": "tool",
                        "tool_call_id": Self.capChatId(id),
                        "content": content,
                    ])
                }
                // Return first tool message; remaining will need separate entries
                // For simplicity, concatenate results into one
                // Actually for Chat Completions, each tool result is a separate message
                // We'll handle this in the flattening below
                return toolMessages.first ?? ["role": "tool", "content": ""]
            }

            // Check for tool_use parts (assistant message with function calls)
            let toolUses = msg.parts.compactMap { part -> (String, String, [String: Any])? in
                if case .toolUse(let id, let name, let input, _) = part { return (id, name, input) }
                return nil
            }

            if !toolUses.isEmpty {
                var toolCalls: [[String: Any]] = []
                for (id, name, input) in toolUses {
                    let argsJSON = (try? JSONSerialization.data(withJSONObject: input)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                    toolCalls.append([
                        "id": Self.capChatId(id),
                        "type": "function",
                        "function": ["name": name, "arguments": argsJSON],
                    ])
                }
                result["tool_calls"] = toolCalls

                // Also include any text parts
                let textParts = msg.parts.compactMap { part -> String? in
                    if case .text(let t) = part { return t }
                    return nil
                }
                if !textParts.isEmpty {
                    result["content"] = textParts.joined()
                }
            } else {
                // Pure text or mixed content
                let supportsImages = model.capabilities.supportedModalities.contains(.imageInput)
                var contentParts: [[String: Any]] = []
                for part in msg.parts {
                    switch part {
                    case .text(let text):
                        contentParts.append(["type": "text", "text": text])
                    case .imageData(let data, let mimeType, let linuxPath):
                        if supportsImages {
                            let base64 = data.base64EncodedString()
                            contentParts.append([
                                "type": "image_url",
                                "image_url": ["url": "data:\(mimeType);base64,\(base64)"],
                            ])
                            // [T-ios-image-path-metadata] Where the visible
                            // image lives, so file-level follow-ups are
                            // possible. The note says it is the SAME image
                            // shown above, not another one.
                            if let note = VisionGroupResolver.visionImagePathNote(linuxPath: linuxPath) {
                                contentParts.append(["type": "text", "text": note])
                            }
                        } else {
                            // [T-ios-vision-group-t264 #182] Points the model at
                            // read_image (with the real path) when a Vision Group
                            // is configured; unchanged wording otherwise.
                            contentParts.append(["type": "text", "text": VisionGroupResolver.attachmentPlaceholder(linuxPath: linuxPath)])
                        }
                    default:
                        break
                    }
                }
                if contentParts.count == 1, let text = contentParts.first?["text"] as? String {
                    result["content"] = text
                } else if !contentParts.isEmpty {
                    result["content"] = contentParts
                }
            }

            return result
        }
    }

    /// Flatten messages for Chat Completions: tool results need to be separate "tool" role messages.
    ///
    /// Gate for echoing captured `reasoning_content`:
    ///
    ///   echo = (thinkingLevel on  OR  model always reasons)  AND  model may reason
    ///
    /// - `thinkingLevel.isEnabled` — user intent for *this* request. When the
    ///   user has thinking off, we never echo. This is the cross-provider /
    ///   cross-session guard (commit 37b2bdd): `AgentMessage.reasoningContent`
    ///   persists in the DB and can come from a prior Claude thinking turn, a
    ///   Codex Responses turn, or DeepSeek-when-thinking-was-on. Leaking it
    ///   into a later non-reasoning request gets rejected by strict
    ///   OpenAI-compatible servers ("Extra inputs are not permitted") and by
    ///   DeepSeek when thinking is explicitly disabled.
    /// - `modelAlwaysReasons` — forced-reasoning models (OpenRouter DeepSeek
    ///   R1, Kimi K2.5, etc.) always produce reasoning and require the field
    ///   echoed even when the UI shows the toggle off.
    /// - `modelMayReason` — a veto: only clamp to `false` when we actively
    ///   know the model rejects reasoning (catalog says `false`). `nil` =
    ///   unknown stays permissive so DeepSeek V4 fetched from `/v1/models`
    ///   (no capability metadata) still works.
    func flattenChatCompletionsMessages(_ messages: [AgentMessage], thinkingLevel: ThinkingLevel = .off) -> [[String: Any]] {
        let modelAlwaysReasons = model.supportsReasoning == true
        let modelMayReason     = model.supportsReasoning ?? true
        let includeReasoning   = (thinkingLevel.isEnabled || modelAlwaysReasons) && modelMayReason
        // [T-ios-mistral-reasoning-422] Mistral message-level validation is
        // strict (AssistantMessage additionalProperties:false) — the
        // reasoning_content field may NEVER be sent there, regardless of
        // thinking level or where the history came from. Same detection the
        // thinking-param skip already uses (provider.isMistral, base URL
        // contains mistral.ai).
        // [T-ios-cerebras-reasoning-400] Cerebras (OpenMinis#361) has the same
        // closed assistant schema: echoing a captured reasoning_content answers
        // `400 … property 'messages.N.assistant.reasoning_content' is
        // unsupported`, so turn 1 works and turn 2 onwards always fails.
        //
        // Deliberately gated on the ENDPOINT, not on thinking level or model:
        // the injection below is intentionally independent of `includeReasoning`
        // (Mimo V2.5 400s when the field is ABSENT — see the note there), so
        // this suppression is the only correct lever, and it must stay narrow
        // enough that Mimo / DeepSeek keep receiving the field.
        let forbidReasoningField = provider.isMistral || provider.isCerebras
        // Placeholder is a subset of the echo path. Two triggers:
        //  1. forced-reasoning model with thinking enabled (legacy: tool-call turns
        //     where reasoning wasn't captured),
        //  2. model uses an interleaved reasoning field (DeepSeek V4, Kimi, GLM…)
        //     and current request includes reasoning — the server rejects history
        //     where any assistant turn lacks reasoning_content.
        // Note: OpenAI o-series satisfies (1) but its API ignores unknown
        // message-level `reasoning_content` fields, so injection is harmless there.
        let placeholderAllowed = includeReasoning &&
            (modelAlwaysReasons || model.interleavedReasoningField != nil)

        let supportsImages = model.capabilities.supportedModalities.contains(.imageInput)
        var result: [[String: Any]] = []
        for msg in messages {
            // Destructure WITH imageData so vision-capable models can see images
            // produced by read_image / browser_use. OpenAI Chat Completions
            // protocol does NOT allow image_url inside role:"tool" messages, so
            // we emit the tool result as a text-only "tool" message and then
            // append a synthetic role:"user" message carrying the image_url
            // right after it. The synthetic user is transient — it only lives
            // in the outbound HTTP body; agentHistory / ChatStore / UI still
            // see the original .toolResult(.., imageData) untouched.
            // [T-openai-tool-result-image]
            let toolResults = msg.parts.compactMap { part -> (id: String, name: String, content: String, isError: Bool, imageData: Data?, imageMime: String?)? in
                if case .toolResult(let id, let name, let content, let isError, let imageData, let imageMime, _, _, _) = part {
                    return (id, name, content, isError, imageData, imageMime)
                }
                return nil
            }

            if !toolResults.isEmpty {
                for tr in toolResults {
                    result.append([
                        "role": "tool",
                        "tool_call_id": Self.capChatId(tr.id),
                        "content": tr.content,
                    ])
                    // Attach the image (if any) as a synthetic user message
                    // right after the tool reply. Skipped for non-vision
                    // models so we don't 400 on text-only endpoints.
                    if let data = tr.imageData, supportsImages {
                        let mime = tr.imageMime ?? "image/jpeg"
                        let base64 = data.base64EncodedString()
                        result.append([
                            "role": "user",
                            "content": [[
                                "type": "image_url",
                                "image_url": ["url": "data:\(mime);base64,\(base64)"],
                            ]] as [[String: Any]],
                        ])
                    }
                }
            } else {
                // Defensive: drop assistant messages that carry no echoable
                // content (no text, no tool_use). Such rows can land in DB if a
                // stream was aborted mid-flight; sending them as-is triggers
                // `400 content or tool_calls must be set` on DeepSeek/OpenAI-compat.
                if msg.role == .assistant {
                    let hasEcho = msg.parts.contains { part in
                        switch part {
                        case .text(let s): return !s.isEmpty
                        case .toolUse, .imageData: return true
                        case .toolResult: return false
                        }
                    }
                    if !hasEcho { continue }
                }
                result.append(convertSingleMessageChatCompletions(
                    msg,
                    includeReasoning: includeReasoning,
                    injectReasoningPlaceholder: placeholderAllowed,
                    forbidReasoningField: forbidReasoningField
                ))
            }
        }
        return Self.sanitizeToolCallAdjacency(Self.globallyDedupeToolCallIds(result))
    }

    /// Cross-message defense-in-depth: rename any `tool_call_id` that
    /// collides with one already seen elsewhere in this request. The
    /// stream-time dedupe (9421990) handles same-turn collisions, but
    /// historical messages reloaded from the DB — or messages produced by
    /// a different provider before the user switched — bypass that pass.
    /// DeepSeek (and several OpenAI-compat gateways) reject the assembled
    /// request with `Duplicate value for tool_call_id ... in message[N]`
    /// whenever any id repeats across the full `messages` array, not just
    /// within a single assistant turn.
    ///
    /// We walk messages in order, collect every id used (in assistant
    /// `tool_calls.id` *and* in role:"tool" `tool_call_id`), and on
    /// collision rename to `{id}-{N}` with N starting at 2. Both ends of
    /// each tool_use ↔ tool_result pair are rewritten in lockstep so the
    /// adjacency invariant downstream still holds — collisions across
    /// pair-boundaries map to a fresh unique id for the *second* pair,
    /// keeping the first pair's id intact.
    ///
    /// Identity stays stable: we never drop tool_calls or tool replies,
    /// only rename ids. The model never sees these renamed ids — they're
    /// pure client→server transport tokens.
    private static func globallyDedupeToolCallIds(_ messages: [[String: Any]]) -> [[String: Any]] {
        // Two-pass: first walk to build a per-id rename plan that
        // matches each role:"tool" reply to its preceding assistant
        // `tool_calls` entry. Single linear scan works because OpenAI
        // Chat Completions requires every role:"tool" to follow its
        // claiming assistant tool_calls (sanitizeToolCallAdjacency
        // already enforces this just below).
        var seen: [String: Int] = [:]                 // raw id → max suffix issued
        var renameForPendingResults: [String: String] = [:] // raw id → renamed id, queued for the next role:"tool" with that id
        var out: [[String: Any]] = []
        out.reserveCapacity(messages.count)
        var renamedCount = 0

        // Build a `{trimmedBase}-{N}` id that still fits within the Chat
        // Completions id length cap. capChatId() has already trimmed raw
        // ids to 40 chars upstream, so a naive `"\(raw)-\(n)"` could
        // overflow. Trim the base just enough to leave room for the
        // suffix.
        func renamedId(rawId: String, n: Int) -> String {
            let suffix = "-\(n)"
            let cap = maxChatCompletionsIdLength
            let baseRoom = max(0, cap - suffix.count)
            let base = rawId.count <= baseRoom ? rawId : String(rawId.prefix(baseRoom))
            return base + suffix
        }

        for msg in messages {
            let role = msg["role"] as? String
            if role == "assistant", var toolCalls = msg["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                var newToolCalls: [[String: Any]] = []
                newToolCalls.reserveCapacity(toolCalls.count)
                for var call in toolCalls {
                    guard let rawId = call["id"] as? String else {
                        newToolCalls.append(call)
                        continue
                    }
                    let used = seen[rawId] ?? 0
                    let renamed: String
                    if used == 0 {
                        renamed = rawId
                        seen[rawId] = 1
                    } else {
                        let n = used + 1
                        renamed = renamedId(rawId: rawId, n: n)
                        seen[rawId] = n
                        renamedCount += 1
                    }
                    // Queue the rename so the *next* role:"tool" entry
                    // that claims this rawId picks up the same renamed
                    // id. Stash the latest rename for each raw id so
                    // pairs across tool loop iterations stay paired.
                    renameForPendingResults[rawId] = renamed
                    call["id"] = renamed
                    newToolCalls.append(call)
                }
                toolCalls = newToolCalls
                var newMsg = msg
                newMsg["tool_calls"] = toolCalls
                out.append(newMsg)
            } else if role == "tool", let rawId = msg["tool_call_id"] as? String {
                // Pick up the most recently issued rename for this raw id
                // (the matching assistant tool_calls came before us in
                // the array thanks to sanitizeToolCallAdjacency ordering;
                // here we only get called pre-sanitize, but downstream
                // adjacency repair will still pair on the renamed id
                // because both sides are now consistent).
                if let renamedId = renameForPendingResults[rawId], renamedId != rawId {
                    var newMsg = msg
                    newMsg["tool_call_id"] = renamedId
                    out.append(newMsg)
                } else {
                    out.append(msg)
                }
            } else {
                out.append(msg)
            }
        }

        if renamedCount > 0 {
            logger.warning("[dedupe-tool-call-id] renamed \(renamedCount) duplicate tool_call_id(s) across messages — likely DB-loaded history or cross-provider switch")
        }
        return out
    }

    /// OpenAI Chat Completions requires every `tool_calls` entry on an assistant
    /// message to be immediately followed by a matching `role:"tool"` reply for
    /// each `tool_call_id`. The agent layer pairs tool_use/tool_result by id but
    /// doesn't enforce ordering, so cross-provider history (Anthropic/Gemini →
    /// OpenAI-compat fallback) or queued user prompts inserted mid-turn can leave
    /// the flattened array with a tool_calls block whose tool replies appear
    /// later — DeepSeek/OpenAI reject it with 400 "insufficient tool messages
    /// following tool_calls message".
    ///
    /// Two-pass repair: (1) collect every role:tool entry by id (skipping it
    /// from the body), (2) re-emit, splicing the matching tool replies right
    /// after each assistant.tool_calls and injecting error placeholders for any
    /// still missing. Replies that no assistant turn claims are dropped.
    private static func sanitizeToolCallAdjacency(_ messages: [[String: Any]]) -> [[String: Any]] {
        var pendingToolReplies: [String: [String: Any]] = [:]
        var body: [[String: Any]] = []
        body.reserveCapacity(messages.count)

        for msg in messages {
            if (msg["role"] as? String) == "tool", let id = msg["tool_call_id"] as? String {
                if pendingToolReplies[id] != nil {
                    logger.warning("[sanitize] duplicate role:tool entry for id=\(id) — keeping first")
                } else {
                    pendingToolReplies[id] = msg
                }
            } else {
                body.append(msg)
            }
        }

        var out: [[String: Any]] = []
        out.reserveCapacity(messages.count)
        for msg in body {
            out.append(msg)
            guard (msg["role"] as? String) == "assistant",
                  let toolCalls = msg["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty else {
                continue
            }
            for call in toolCalls {
                guard let id = call["id"] as? String else { continue }
                if let reply = pendingToolReplies.removeValue(forKey: id) {
                    out.append(reply)
                } else {
                    let toolName = (call["function"] as? [String: Any])?["name"] as? String ?? "unknown"
                    logger.warning("[sanitize] injecting placeholder tool reply for orphan tool_call id=\(id) name=\(toolName)")
                    out.append([
                        "role": "tool",
                        "tool_call_id": id,
                        "content": "Tool execution result is unavailable (history was truncated or interrupted).",
                    ])
                }
            }
        }

        if !pendingToolReplies.isEmpty {
            logger.warning("[sanitize] dropped \(pendingToolReplies.count) orphan role:tool entr(ies) with no matching assistant.tool_calls: \(pendingToolReplies.keys.sorted().joined(separator: ","))")
        }

        return out
    }

    private func convertSingleMessageChatCompletions(
        _ msg: AgentMessage,
        includeReasoning: Bool = false,
        injectReasoningPlaceholder: Bool = false,
        forbidReasoningField: Bool = false
    ) -> [String: Any] {
        let role = msg.role == .user ? "user" : "assistant"
        var result: [String: Any] = ["role": role]

        // Reasoning-content echo. Split into two independent paths so a
        // captured value always round-trips even when the *current*
        // request has thinking turned off (matches 9d957faa's stated
        // intent: "presence is the trigger"). The placeholder-injection
        // path remains gated by includeReasoning because that one synth-
        // esizes a field that didn't actually exist on the original
        // streaming turn (T-mimo-reasoning-echo-34671).
        //
        // Why this matters for Mimo V2.5: Mimo's API rejects multi-turn
        // requests with 400 "Param Incorrect" when an assistant turn
        // carries tool_calls but no reasoning_content. For users who
        // configure Mimo via the generic OpenAI-compat provider:
        //   - model.supportsReasoning == nil → modelAlwaysReasons=false
        //   - UI default thinkingLevel == .off
        //   - → includeReasoning = false
        //   - → previously the gate dropped the captured rc → 400
        //
        // [T-ios-mistral-reasoning-422] …and why the OPPOSITE holds for
        // Mistral (issue OpenMinis#87): Mistral's OpenAPI declares
        // AssistantMessage with `additionalProperties: false` (only
        // role/content/tool_calls/prefix) — `reasoning_content` is
        // categorically forbidden and 422s the whole request the moment a
        // history turn carries one (e.g. after switching a conversation
        // from a reasoning model to a Mistral model). Their native
        // reasoning representation is content ThinkChunks, not this field,
        // so `forbidReasoningField` suppresses BOTH echo paths entirely.
        if msg.role == .assistant, !forbidReasoningField {
            if let rc = msg.reasoningContent {
                // The Responses-API encrypted-reasoning summary ("Reasoning: N
                // tokens (encrypted)") is a UI-only string that has no value as
                // history input — Codex ignores it and non-Codex providers
                // (DeepSeek / Kimi / GLM / QwQ) will in-context-learn it and
                // start echoing it back as their own reasoning. Strip it down
                // to "" for those providers; the empty value still satisfies
                // the field-presence requirement.
                if rc.hasPrefix(Self.encryptedReasoningMarker) {
                    result["reasoning_content"] = ""
                } else {
                    // Round-trip exactly what the model emitted — including empty
                    // strings. DeepSeek V4 emits `reasoning_content: ""` for non-
                    // thinking turns and accepts the same shape on input. A real
                    // empty value is preferable to a fabricated marker, which the
                    // model would otherwise learn to imitate across turns.
                    result["reasoning_content"] = rc
                }
            } else if includeReasoning, injectReasoningPlaceholder {
                // No reasoning was captured for this turn (e.g. a prior assistant
                // turn produced before thinking was enabled, or a fallback to a
                // non-thinking model). Servers like DeepSeek V4 still require the
                // field to be present once thinking is on — send an empty string
                // rather than a synthetic marker, since fabricated text trains
                // the model to mimic that style. Gated on includeReasoning so we
                // only synthesize a field the user actually opted into.
                result["reasoning_content"] = ""
            }
        }

        let toolUses = msg.parts.compactMap { part -> (String, String, [String: Any])? in
            if case .toolUse(let id, let name, let input, _) = part { return (id, name, input) }
            return nil
        }

        if !toolUses.isEmpty {
            var toolCalls: [[String: Any]] = []
            for (id, name, input) in toolUses {
                let argsJSON = (try? JSONSerialization.data(withJSONObject: input)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                toolCalls.append([
                    "id": Self.capChatId(id),
                    "type": "function",
                    "function": ["name": name, "arguments": argsJSON],
                ])
            }
            result["tool_calls"] = toolCalls
            let textParts = msg.parts.compactMap { part -> String? in
                if case .text(let t) = part { return t }
                return nil
            }
            if !textParts.isEmpty {
                result["content"] = textParts.joined()
            }
        } else {
            let supportsImages = model.capabilities.supportedModalities.contains(.imageInput)
            var contentParts: [[String: Any]] = []
            for part in msg.parts {
                switch part {
                case .text(let text):
                    contentParts.append(["type": "text", "text": text])
                case .imageData(let data, let mimeType, let linuxPath):
                    if supportsImages {
                        let base64 = data.base64EncodedString()
                        contentParts.append([
                            "type": "image_url",
                            "image_url": ["url": "data:\(mimeType);base64,\(base64)"],
                        ])
                        // [T-ios-image-path-metadata] Where the visible
                        // image lives, so file-level follow-ups are
                        // possible. The note says it is the SAME image
                        // shown above, not another one.
                        if let note = VisionGroupResolver.visionImagePathNote(linuxPath: linuxPath) {
                            contentParts.append(["type": "text", "text": note])
                        }
                    } else {
                        // [T-ios-vision-group-t264 #182] See the sibling site in
                        // convertMessagesChatCompletions.
                        contentParts.append(["type": "text", "text": VisionGroupResolver.attachmentPlaceholder(linuxPath: linuxPath)])
                    }
                default:
                    break
                }
            }
            if contentParts.count == 1, let text = contentParts.first?["text"] as? String {
                result["content"] = text
            } else if !contentParts.isEmpty {
                result["content"] = contentParts
            }
        }

        return result
    }

    // MARK: - Responses API Message Conversion

    // Internal rather than private ONLY so ToolResultImageWireTests can pin the
    // tool-result image contract directly. See [T-openai-tool-result-image].
    func convertMessagesResponsesAPI(_ messages: [AgentMessage], continuation: ProviderTurnContinuationRequest? = nil) -> [[String: Any]] {
        var result: [[String: Any]] = []
        var latestUserPositions: [Int] = []
        var syntheticOwners: [String:String] = [:]

        // [T-openai-tool-result-image] Tool-result images are carried by a
        // synthetic role:"user" input_image item, because function_call_output
        // items cannot hold pixels. Those carriers must NOT be emitted inline,
        // immediately after the output they belong to: with PARALLEL tool calls
        // (three results, an image on the second) that splits the run of
        // function_call_output items —
        //   output(call_01), output(call_02), user(input_image), output(call_03)
        // — and a strict Responses-compatible relay rejects the split run the
        // same way DeepSeek rejects it on Chat Completions ("No tool output
        // found for tool call call_…", Android 030d059cb). Chat Completions only
        // survives the identical inline emission because
        // `sanitizeToolCallAdjacency` runs afterwards and pulls every tool reply
        // back next to its tool_calls; the Responses path has no such pass.
        //
        // So carriers are BUFFERED while a run of function_call_output items is
        // being emitted and flushed once the run closes — at the first non-output
        // item, at the end of the message, and at the end of the conversion.
        // Buffer order is emission order, so two images among three results
        // still arrive in tool-result order. With a single tool result (or none)
        // the flush happens immediately after the one output, i.e. the wire bytes
        // are unchanged from the inline form.
        var pendingImageCarriers: [[String: Any]] = []
        func flushImageCarriers() {
            guard !pendingImageCarriers.isEmpty else { return }
            result.append(contentsOf: pendingImageCarriers)
            pendingImageCarriers.removeAll()
        }

        for msg in messages {
            let realUser = msg.role == .user && msg.parts.contains { part in
                switch part {
                case .text(let value):
                    let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                    return !text.isEmpty && !text.hasPrefix("<system-reminder>") && !text.hasPrefix("[Browser takeover]")
                case .imageData: return true
                default: return false
                }
            }
            if realUser { latestUserPositions.removeAll(keepingCapacity: true) }
            /// [T-responses-reasoning-inherit issue #368] Whether this assistant
            /// turn already put a reasoning item on the wire. Drives the
            /// placeholder below, which only fires for a turn that carries tool
            /// calls and has nothing to replay.
            var emittedReasoningForTurn = false
            // Replay native reasoning items at the head of this assistant turn.
            // Order matters: Responses API rejects reasoning items that appear
            // after function_call items belonging to the same turn. Cross-model
            // and cross-family payloads are stripped — encrypted_content is
            // model-specific and meaningless (often 400-inducing) elsewhere.
            if msg.role == .assistant,
               let echo = msg.reasoningEcho,
               echo.providerKind == Self.responsesAPIProviderKind {
                // [T-responses-reasoning-inherit issue #368] Replay the blob only
                // to the upstream that minted it; otherwise keep the item but drop
                // the payload. Dropping the whole HEAD was the bug: the turn's
                // `function_call` items are emitted regardless, and a validating
                // relay answers
                //   400 The `reasoning_text` in the thinking mode must be passed
                //       back to the API.
                // when it sees a function_call with no reasoning ahead of it.
                //
                // `upstreamIdentity == nil` is history from before this field
                // existed: fall back to the old model-id test so behaviour is
                // unchanged for it rather than newly permissive.
                let sameUpstream: Bool = {
                    if let recorded = echo.upstreamIdentity {
                        return recorded == self.reasoningUpstreamIdentity
                    }
                    return echo.modelId == self.model.id
                }()
                // A real `reasoning.id` is server-owned. It survives a switch
                // only when BOTH the endpoint and the credential resource are
                // unchanged. History from before resourceIdentity existed is
                // treated as unsafe: an id-less placeholder is always accepted,
                // a foreign id is a 400.
                let sameResource = echo.resourceIdentity != nil
                    && echo.resourceIdentity == self.responsesResourceIdentity
                if sameResource, sameUpstream {
                    for item in echo.items {
                        if case .openaiReasoning(let id, let encrypted, let summary) = item {
                            // `summary` is a required field on input reasoning items
                            // even when empty (server returns
                            //   400 Missing required parameter: 'input[N].summary'
                            // otherwise). Always emit an array — populated when we
                            // captured summary text, empty otherwise.
                            var entry: [String: Any] = [
                                "type": "reasoning",
                                "id": id,
                                "summary": summary.map { ["type": "summary_text", "text": $0] },
                            ]
                            if sameUpstream, let encrypted, !encrypted.isEmpty {
                                entry["encrypted_content"] = encrypted
                            }
                            flushImageCarriers()
                            result.append(entry)
                            emittedReasoningForTurn = true
                        }
                    }
                }
            }

            // [T-responses-reasoning-fallback issue #368,
            //  T-responses-no-synthetic-item-id] Placeholder head for a
            // tool-calling assistant turn we have no reasoning for at all.
            //
            // The echo does not always survive (see ReasoningEcho): a turn can
            // reach here with `reasoningEcho == nil` while its `function_call`
            // items survive, and a relay that validates passback answers
            //   400 The `reasoning_text` in the thinking mode must be passed
            //       back to the API.
            // to a `function_call` with no reasoning ahead of it.
            //
            // CRITICAL — this item carries NO `id`. It used to synthesize one
            // (`rs_syn_<call_id>`), which made every request from an affected
            // session fail with
            //   404 Item with id 'rs_syn_…' not found. Items are not persisted
            //       when `store` is set to false.
            // because `rs_…` is not a local label: it is a SERVER-OWNED resource
            // key, and we send `store: false`, so an id the server never minted
            // can only be a dangling reference. (`function_call.id` tolerates the
            // same trick — `fc_syn_` below — only because it is a per-request
            // label whose real pairing key is `call_id`.)
            //
            // Measured against the live endpoint (gpt-5.6-sol, store:false),
            // replaying this exact history shape:
            //   • synthetic `rs_syn_…` id      → 404   (the reported failure)
            //   • well-formed but foreign id   → 404   (so no id is "safe")
            //   • NO id, `summary: []`         → 200   ← what we send
            //   • no reasoning item at all     → 200
            // An id-less item asserts "here is reasoning submitted with this
            // request", not "look up this stored item", which is exactly true
            // and is what keeps both the strict relay and the official endpoint
            // happy without either side having to be identified.
            //
            // `summary` stays required even with no id (omitting it measured
            // 400 Missing required parameter: 'input[N].summary'), and
            // `encrypted_content` is still never fabricated — there is nothing
            // to decrypt and a made-up blob is what a strict endpoint rejects.
            if msg.role == .assistant, !emittedReasoningForTurn,
               msg.parts.contains(where: { if case .toolUse = $0 { return true }; return false }) {
                flushImageCarriers()
                result.append([
                    "type": "reasoning",
                    "summary": [] as [[String: Any]],
                ])
                logger.info("emitted id-less reasoning head for tool turn (no echo available)")
            }
            for part in msg.parts {
                switch part {
                case .text(let text):
                    let role = msg.role == .user ? "user" : "assistant"
                    flushImageCarriers()
                    let item: [String: Any] = ["role": role, "content": text]
                    result.append(item)
                    if realUser { latestUserPositions.append(result.count - 1) }

                case .toolUse(let id, let name, let input, _):
                    let argsStr = (try? JSONSerialization.data(withJSONObject: input)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
                    let (callId, fcId) = Self.splitResponsesAPIIds(id)
                    let safeCallId = Self.capResponsesId(callId)
                    var entry: [String: Any] = [
                        "type": "function_call",
                        "call_id": safeCallId,
                        "name": name,
                        "arguments": argsStr,
                    ]
                    // Responses API requires `function_call.id` to begin with
                    // `fc_`; gpt-5.5 rejects any other prefix. A captured `fc_…`
                    // id is still server-owned and can belong to another
                    // key/model resource, so always use a deterministic
                    // synthetic id. `call_id` is the real pairing key, making the
                    // label safe to regenerate on every replay.
                    let safeFcId = fcId.map { Self.capResponsesId($0) }
                    if safeFcId != nil {
                        logger.info("using synthetic function_call id on replay (source id was resource-scoped)")
                    }
                    entry["id"] = Self.syntheticItemID(safeCallId, owners: &syntheticOwners)
                    flushImageCarriers()
                    result.append(entry)
                case .toolResult(let id, _, let content, _, let imageData, let imageMime, _, _, _):
                    let (callId, _) = Self.splitResponsesAPIIds(id)
                    result.append([
                        "type": "function_call_output",
                        "call_id": Self.capResponsesId(callId),
                        "output": content,
                    ])
                    // Same trick as Chat Completions: Responses API's
                    // function_call_output items don't carry images either,
                    // so attach any tool-emitted image as a synthetic
                    // role:"user" item with input_image. Gated on vision
                    // support so we don't poison text-only o-mini variants.
                    // [T-openai-tool-result-image]
                    //
                    // BUFFERED rather than appended here: see
                    // `pendingImageCarriers` at the top of this function —
                    // emitting it inline would split the function_call_output run
                    // whenever several tool calls ran in parallel.
                    if let data = imageData,
                       model.capabilities.supportedModalities.contains(.imageInput) {
                        let mime = imageMime ?? "image/jpeg"
                        let base64 = data.base64EncodedString()
                        pendingImageCarriers.append([
                            "role": "user",
                            "content": [
                                ["type": "input_image", "image_url": "data:\(mime);base64,\(base64)"],
                            ],
                        ])
                    }

                case .imageData(let data, let mimeType, let linuxPath):
                    flushImageCarriers()
                    if model.capabilities.supportedModalities.contains(.imageInput) {
                        let base64 = data.base64EncodedString()
                        // [T-ios-image-path-metadata] Pixels plus the path they
                        // came from, in ONE item so the note cannot be read as a
                        // separate image. Responses uses input_text/input_image
                        // rather than text/image_url.
                        var content: [[String: Any]] = [
                            ["type": "input_image", "image_url": "data:\(mimeType);base64,\(base64)"],
                        ]
                        if let note = VisionGroupResolver.visionImagePathNote(linuxPath: linuxPath) {
                            content.append(["type": "input_text", "text": note])
                        }
                        let item: [String: Any] = [
                            "role": msg.role == .user ? "user" : "assistant",
                            "content": content,
                        ]
                        result.append(item)
                        if realUser { latestUserPositions.append(result.count - 1) }
                    }
                }
            }
            // The run closes at the message boundary too: a tool-result message
            // whose LAST part carried the image has nothing following it inside
            // the loop, and the next message starts a new turn.
            flushImageCarriers()
        }
        // Belt and braces — a trailing tool-result message is the common case, so
        // its carriers are flushed by the loop above; this covers any future
        // early-exit path that skips it.
        flushImageCarriers()
        let sanitized = Self.sanitizeResponsesToolPairing(result, logger: logger)
        if let continuation {
            // Pair sanitization only edits function-call/output items. User
            // ordinal positions preserve provenance even if a tool image has
            // identical bytes to the user's own image.
            let originalUsers = result.indices.filter { result[$0]["role"] as? String == "user" }
            let sanitizedUsers = sanitized.indices.filter { sanitized[$0]["role"] as? String == "user" }
            if originalUsers.count == sanitizedUsers.count {
                let indices = latestUserPositions.compactMap { position -> Int? in
                    guard let ordinal = originalUsers.firstIndex(of: position) else { return nil }
                    return sanitizedUsers[ordinal]
                }
                continuation.recordTaskIndices(indices)
            }
        }
        return sanitized
    }

    /// [T-responses-orphan-tool-output] Last gate before a Responses request
    /// goes out: every `function_call_output` must have a `function_call` with
    /// the same `call_id` EARLIER in the array, and vice versa.
    ///
    /// Field report (2026-09): the upstream answered
    ///     No tool call found for function call output with call_id call_… .
    ///     (invalid_request_error)
    /// and, because the request array is rebuilt deterministically, it repeated
    /// on every retry and every fallback model until the session was cleared.
    ///
    /// Chat Completions has had `sanitizeToolCallAdjacency` for exactly this
    /// since forever; the Responses builder had NO pairing pass at all — a gap
    /// this file's own comment noted ("the Responses path has no such pass")
    /// without closing it. `function_call_output` was emitted unconditionally,
    /// so every upstream mechanism that can strand a tool result reached the
    /// wire unchecked.
    ///
    /// `AIChatViewModel.dropOrphanedToolParts` repairs the history one layer up
    /// and catches most of this, but it cannot be the only defence:
    ///
    ///   * it compares `AgentMessage` ids, while the wire ids are those ids
    ///     split on "|" and capped — a different equality (now aligned, see
    ///     [T-responses-tool-id-normalize], but the layers can drift again);
    ///   * several orphan sources bypass it entirely — `ChatStore.pruneOldMessages`
    ///     deletes rows with no pairing awareness, and iCloud merges message
    ///     records one at a time, so an assistant row can be skipped while its
    ///     tool-result sibling lands.
    ///
    /// Repair mirrors the Chat Completions pass:
    ///   * orphaned `function_call_output` → DROP. Its call is gone and nothing
    ///     can reconstruct it.
    ///   * orphaned `function_call` → synthesize an error output rather than
    ///     deleting the call, which would silently discard the assistant's own
    ///     turn. The trailing run is EXEMPT: a request ending on a
    ///     `function_call` is exactly what the API expects mid-round, and
    ///     fabricating a failure there would tell the model a tool it is about
    ///     to run has already failed.
    ///
    /// Ordering is preserved. This deliberately does NOT re-splice items the
    /// way the Chat Completions pass does: the Responses builder already emits
    /// reasoning → function_call → function_call_output in the required order,
    /// and the buffered image carriers ([T-openai-tool-result-image]) depend on
    /// the output run staying contiguous. Moving items here would break that
    /// invariant to fix a problem this path does not have.
    static func sanitizeResponsesToolPairing(_ items: [[String: Any]],
                                             logger: AppLogger) -> [[String: Any]] {
        func callId(_ item: [String: Any], _ type: String) -> String? {
            guard (item["type"] as? String) == type else { return nil }
            return item["call_id"] as? String
        }

        var callIds: Set<String> = []
        var answeredIds: Set<String> = []
        // [T-responses-dedupe-tool-output] A call_id answered more than once
        // (a duplicate tool-result row left by a retry / resume / sync merge)
        // is sent with every copy, which the API can reject as a whole. Keep
        // the FIRST output, like the Chat Completions sanitizer does.
        var duplicateOutputs = 0
        for item in items {
            if let id = callId(item, "function_call") { callIds.insert(id) }
            if let id = callId(item, "function_call_output") {
                if !answeredIds.insert(id).inserted { duplicateOutputs += 1 }
            }
        }

        // Trailing calls are legitimately unanswered — the loop is between
        // "model asked" and "results appended". Walk back over the final run of
        // function_call items (plus the reasoning head that precedes them) and
        // exempt those ids.
        var trailingCallIds: Set<String> = []
        for item in items.reversed() {
            let type = item["type"] as? String
            if type == "function_call" {
                if let id = item["call_id"] as? String { trailingCallIds.insert(id) }
                continue
            }
            if type == "reasoning" { continue }
            break
        }

        let orphanedOutputs = answeredIds.subtracting(callIds)
        let unansweredCalls = callIds.subtracting(answeredIds).subtracting(trailingCallIds)
        guard !orphanedOutputs.isEmpty || !unansweredCalls.isEmpty || duplicateOutputs > 0 else { return items }

        logger.warning("[sanitize-responses] orphan tool items in OUTGOING request — repairing. duplicateOutputs=\(duplicateOutputs) orphanedOutputs=\(orphanedOutputs.count) [\(orphanedOutputs.sorted().prefix(3).joined(separator: ","))] unansweredCalls=\(unansweredCalls.count) [\(unansweredCalls.sorted().prefix(3).joined(separator: ","))] itemCount=\(items.count)")

        var out: [[String: Any]] = []
        out.reserveCapacity(items.count)
        // Placeholders are emitted once the RUN of function_call items closes,
        // never inline after the individual call. With parallel tool calls the
        // API expects
        //     function_call ×N, function_call_output ×N
        // and splitting that with an output in the middle is the same wire
        // defect [T-openai-tool-result-image] buffers image carriers to avoid.
        var pendingPlaceholders: [[String: Any]] = []
        func flushPlaceholders() {
            guard !pendingPlaceholders.isEmpty else { return }
            out.append(contentsOf: pendingPlaceholders)
            pendingPlaceholders.removeAll()
        }

        var emittedOutputIds: Set<String> = []
        for item in items {
            if let id = callId(item, "function_call_output"), orphanedOutputs.contains(id) {
                continue
            }
            if let id = callId(item, "function_call_output"), !emittedOutputIds.insert(id).inserted {
                logger.warning("[sanitize-responses] dropping duplicate function_call_output call_id=\(id)")
                continue
            }
            // A real output for this turn closes the call run just as well as a
            // placeholder does, so the placeholders must land BEFORE it to keep
            // every output for the turn in one contiguous block.
            if (item["type"] as? String) != "function_call" { flushPlaceholders() }
            out.append(item)
            if let id = callId(item, "function_call"), unansweredCalls.contains(id) {
                let name = (item["name"] as? String) ?? "unknown"
                logger.warning("[sanitize-responses] injecting placeholder output for orphan function_call id=\(id) name=\(name)")
                pendingPlaceholders.append([
                    "type": "function_call_output",
                    "call_id": id,
                    "output": "Tool execution result is unavailable (history was truncated or interrupted).",
                ])
            }
        }
        flushPlaceholders()
        return out
    }

    // MARK: - Tool Conversion

    private func convertToolsChatCompletions(_ tools: [AgentToolDefinition]) -> [[String: Any]] {
        tools.map { tool in
            var properties: [String: [String: Any]] = [:]
            for (name, param) in tool.parameters {
                var prop: [String: Any] = [
                    "type": param.type.rawValue,
                    "description": param.description,
                ]
                if let enumValues = param.enumValues {
                    prop["enum"] = enumValues
                }
                properties[name] = prop
            }

            return [
                "type": "function",
                "function": [
                    "name": tool.name,
                    "description": tool.description,
                    "parameters": [
                        "type": "object",
                        "properties": properties,
                        "required": tool.required,
                    ] as [String: Any],
                ] as [String: Any],
            ]
        }
    }

    private func convertToolsResponsesAPI(_ tools: [AgentToolDefinition]) -> [[String: Any]] {
        tools.map { tool in
            var properties: [String: [String: Any]] = [:]
            for (name, param) in tool.parameters {
                var prop: [String: Any] = [
                    "type": param.type.rawValue,
                    "description": param.description,
                ]
                if let enumValues = param.enumValues {
                    prop["enum"] = enumValues
                }
                properties[name] = prop
            }

            return [
                "type": "function",
                "name": tool.name,
                "description": tool.description,
                "parameters": [
                    "type": "object",
                    "properties": properties,
                    "required": tool.required,
                ] as [String: Any],
            ]
        }
    }

    // MARK: - <think> Tag Extraction

    /// [T-ios-think-prefix-live-stream] Streaming parser for models that embed
    /// reasoning as a `<think>…</think>` PREFIX of the `content` field
    /// (MiniMax M-series, Qwen, some DeepSeek proxies) instead of using the
    /// `reasoning_content` field. Rules:
    ///
    ///  - Only a `<think>` at the very START of the turn's content (leading
    ///    whitespace tolerated and dropped) enters thinking mode. A `<think>`
    ///    appearing mid-text stays in the visible body verbatim — the old
    ///    extractor stripped it anywhere, which could eat legitimate body
    ///    text that merely quotes the tag.
    ///  - Thinking text is returned incrementally so the caller can yield
    ///    live `.thinkingDelta`s (the old extractor withheld ALL reasoning
    ///    until end-of-turn, so think-prefix models never showed a live
    ///    thinking bubble).
    ///  - After `</think>` the remainder is the reply body with whitespace
    ///    trimmed at both ends: leading (MiniMax always emits "\n\n" after
    ///    the closing tag — the source of every stored MiniMax message
    ///    starting with "\n") and trailing (a think-only turn's body
    ///    collapses to nothing instead of persisting as a whitespace-only
    ///    text block — the "blank gap between tool cards" bug). Interior
    ///    whitespace is untouched; a trailing-whitespace run is withheld
    ///    until the next non-whitespace chunk proves it interior.
    ///  - Turns that do NOT start with `<think>` pass through verbatim —
    ///    no trimming, matching the previous behavior for plain models.
    struct ThinkPrefixStreamParser {
        private enum Mode { case undecided, thinking, body }
        private var mode: Mode = .undecided
        private var buf = ""
        /// True when this turn opened with a think prefix — enables body trim.
        private var hadThinkPrefix = false
        /// Leading-body trim armed from `</think>` until the first
        /// non-whitespace body character.
        private var trimLeadingBody = false

        private static let openTag = "<think>"
        private static let closeTag = "</think>"

        /// Feed one streamed content chunk. Returns text to emit now.
        mutating func consume(_ chunk: String) -> (thinking: String, visible: String) {
            buf += chunk
            var thinking = ""
            var visible = ""

            loop: while !buf.isEmpty {
                switch mode {
                case .undecided:
                    // Decide against the buffer with leading whitespace skipped.
                    let t = buf.drop(while: { $0.isWhitespace })
                    if t.isEmpty { break loop }          // whitespace so far — wait
                    if t.count < Self.openTag.count {
                        if Self.openTag.hasPrefix(String(t)) { break loop }  // may still become <think>
                    } else if t.hasPrefix(Self.openTag) {
                        // Think turn: drop the pre-tag whitespace + the tag itself.
                        hadThinkPrefix = true
                        trimLeadingBody = true
                        mode = .thinking
                        buf = String(t.dropFirst(Self.openTag.count))
                        continue loop
                    }
                    // Plain turn: everything buffered (incl. leading
                    // whitespace) is body, verbatim from here on.
                    mode = .body
                    visible += buf
                    buf = ""

                case .thinking:
                    if let close = buf.range(of: Self.closeTag) {
                        thinking += String(buf[..<close.lowerBound])
                        buf = String(buf[close.upperBound...])
                        mode = .body
                        continue loop
                    }
                    // No close tag yet — emit all but the last 8 chars, which
                    // could be a partial "</think>" spanning chunks.
                    if buf.count > 8 {
                        thinking += String(buf.dropLast(8))
                        buf = String(buf.suffix(8))
                    }
                    break loop

                case .body:
                    if !hadThinkPrefix {
                        visible += buf
                        buf = ""
                        break loop
                    }
                    if trimLeadingBody {
                        buf = String(buf.drop(while: { $0.isWhitespace }))
                        if buf.isEmpty { break loop }
                        trimLeadingBody = false
                    }
                    // Withhold any trailing-whitespace run: emitted next chunk
                    // if interior, dropped at end-of-turn if truly trailing.
                    if let lastNonWS = buf.lastIndex(where: { !$0.isWhitespace }) {
                        let emitEnd = buf.index(after: lastNonWS)
                        visible += String(buf[..<emitEnd])
                        buf = String(buf[emitEnd...])
                    }
                    break loop
                }
            }
            return (thinking, visible)
        }

        /// Flush at a hard end-of-content boundary ([DONE] / finish_reason).
        /// Idempotent — a second call returns empty strings.
        mutating func finishTurn() -> (thinking: String, visible: String) {
            defer { buf = "" }
            switch mode {
            case .undecided:
                // Never resolved (short turn, possibly a partial "<thin"):
                // it's plain body text, verbatim.
                mode = .body
                return ("", buf)
            case .thinking:
                // Unclosed think — remainder is reasoning, not body.
                return (buf, "")
            case .body:
                // hadThinkPrefix: buf holds a withheld trailing-whitespace
                // run → drop it (trailing trim). Plain turns never hold.
                return ("", hadThinkPrefix ? "" : buf)
            }
        }

        /// Resolve a still-undecided buffer when a tool_call delta arrives —
        /// content preceding a tool call can no longer become a think prefix
        /// mid-way, and the ViewModel's pre-tool flush must see it now, not
        /// at finish_reason (seconds later, after tool args stream in).
        /// Thinking/body modes need no action here: `consume` already emitted
        /// everything except cross-chunk tag tails / withheld whitespace,
        /// both of which must stay buffered until `finishTurn`.
        mutating func resolveAtToolBoundary() -> (thinking: String, visible: String) {
            guard mode == .undecided, !buf.isEmpty else { return ("", "") }
            mode = .body
            defer { buf = "" }
            return ("", buf)
        }
    }

    // MARK: - Helpers

    /// Extract the JSON payload from an SSE `data:` line. Returns `nil` for
    /// non-data lines (comments, `event:`, blank). Tolerates the optional
    /// space after the colon — the HTML5 SSE spec only treats one leading
    /// space as ignorable, but some OpenAI-compatible servers (e.g. China
    /// Telecom's `eaichat.ctyun.cn` deepseek-v4-oc endpoint) ship `data:{...}`
    /// with no space and our previous strict `data: ` check dropped every
    /// chunk on that provider, surfacing as "empty stream" failures.
    private static func ssePayload(from line: String) -> String? {
        guard line.hasPrefix("data:") else { return nil }
        let after = line.dropFirst(5)
        if after.first == " " {
            return String(after.dropFirst())
        }
        return String(after)
    }

    private static func parseJsonToDict(_ json: String) -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return dict
    }

    /// [ToolArgsProbe] Diagnose empty-args problem: log enough to tell apart
    /// "stream never received any arg delta" (raw == "") vs "model truly sent
    /// empty `{}`" (raw == "{}") vs "stream truncated mid-JSON" (raw == `{"path"…`
    /// not closed). Called from both Chat Completions and Responses paths
    /// when the resolved dict is empty so we never print noise on the happy
    /// path. Output goes through AppLogger so it lands in the daily log file.
    fileprivate static func diagEmptyToolArgs(rawJson: String, toolName: String, toolId: String, model: String, source: String) {
        let utf8Bytes = rawJson.utf8.count
        let trimmedEmpty = rawJson.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let isLiteralEmptyObj = rawJson.trimmingCharacters(in: .whitespacesAndNewlines) == "{}"
        let parseOk = (try? JSONSerialization.jsonObject(with: Data(rawJson.utf8), options: [])) != nil
        // Hex of the first 80 bytes is enough to spot BOMs / hidden chars
        // when the raw text "looks" like "{}". The full raw payload below
        // is intentionally UNTRUNCATED — empty-args bugs are rare so log
        // volume is not a concern, and seeing the entire stream content is
        // the only way to tell apart "no delta ever arrived" / "literal
        // `{}`" / "truncated mid-stream" / "schema mismatch (other keys
        // present, just no `command`)".
        let hexPreview = rawJson.utf8.prefix(80).map { String(format: "%02x", $0) }.joined()
        AppLogger(category: "ToolArgsProbe").warning("[ToolArgsProbe] EMPTY ARGS source=\(source) model=\(model) tool=\(toolName) id=\(toolId) bytes=\(utf8Bytes) trimmedEmpty=\(trimmedEmpty ? 1 : 0) literalEmptyObj=\(isLiteralEmptyObj ? 1 : 0) parseOk=\(parseOk ? 1 : 0) hex80=\(hexPreview) raw=<<<\(rawJson)>>>")
    }

    // MARK: - Responses API Dual ID Helpers

    /// Maximum tool call ID lengths enforced by OpenAI's APIs.
    private static let maxChatCompletionsIdLength = 40
    private static let maxResponsesAPIIdLength = 64

    /// Combine call_id and fc_id (item id) into a single string for transport through the agent loop.
    /// Format: "call_id|fc_id"
    private static func combineResponsesAPIIds(callId: String, fcId: String) -> String {
        "\(callId)|\(fcId)"
    }

    /// Split a combined ID back into (call_id, fc_id).
    /// If the ID doesn't contain "|", treats it as call_id only (backward compatible).
    private static func splitResponsesAPIIds(_ combined: String) -> (callId: String, fcId: String?) {
        if let pipe = combined.firstIndex(of: "|") {
            let callId = String(combined[combined.startIndex..<pipe])
            let fcId = String(combined[combined.index(after: pipe)...])
            return (callId, fcId)
        }
        return (combined, nil)
    }

    /// Cap a tool ID to the Chat Completions limit (40 chars).
    private static func capChatId(_ id: String) -> String {
        id.count <= maxChatCompletionsIdLength ? id : String(id.prefix(maxChatCompletionsIdLength))
    }

    /// Cap a tool ID to the Responses API limit (64 chars).
    static func syntheticItemID(_ safeCallId: String, owners: inout [String:String]) -> String {
        let preferred = "fc_syn_\(safeCallId.suffix(24))"
        if let owner = owners[preferred], owner != safeCallId {
            // Separate namespace. A real repeated call_id still fails pairing.
            let digest = SHA256.hash(data: Data(safeCallId.utf8))
            return "fc_alt_" + digest.prefix(24).map { String(format: "%02x", $0) }.joined()
        }
        owners[preferred] = safeCallId
        return preferred
    }

    private static func capResponsesId(_ id: String) -> String {
        id.count <= maxResponsesAPIIdLength ? id : String(id.prefix(maxResponsesAPIIdLength))
    }
}

/// Converts DeepSeek's DSML pseudo-XML tool calls into real tool calls.
///
/// Observed 2026-11-08 on a relay in front of DeepSeek V4.1 Flash: the model
/// streamed its native tool syntax as plain `content` instead of filling the
/// OpenAI `tool_calls` array, so the agent parsed nothing, the message just
/// stopped, and the raw tags were rendered to the user:
///
///     <｜｜DSML｜｜ calls>
///       <｜｜DSML｜｜ invoke name="shell_execute">
///         <｜｜DSML｜｜ parameter name="command" string="true">ls</｜｜DSML｜｜ parameter>
///       </｜｜DSML｜｜ invoke>
///     </｜｜DSML｜｜ calls>
///
/// The filter streams prose through, holds back the block (and a possible
/// partial opening tag), and hands the parsed calls to the provider at the end
/// of the turn. It never invents calls: a malformed block is re-emitted as
/// text so nothing is lost. Only the first block of a turn is treated as a
/// call; prose after it passes through untouched.
struct DSMLStreamFilter {
    static let open = "<｜｜DSML｜｜ calls>"
    static let close = "</｜｜DSML｜｜ calls>"

    private var head = ""
    private var block = ""
    private var capturing = false
    private var finished = false

    /// Feed a content delta. Returns the prose that is safe to display now.
    mutating func consume(_ text: String) -> String {
        if finished { return text }
        if capturing {
            block += text
            if let end = block.range(of: Self.close) {
                block = String(block[..<end.upperBound])
                capturing = false
                finished = true
            }
            return ""
        }
        head += text
        if let start = head.range(of: Self.open) {
            let before = String(head[..<start.lowerBound])
            let rest = String(head[start.upperBound...])
            head = ""
            block = rest
            capturing = true
            if let end = block.range(of: Self.close) {
                block = String(block[..<end.upperBound])
                capturing = false
                finished = true
            }
            return before
        }
        // Hold back a suffix that may be the beginning of the open tag, so a
        // marker split across two deltas is never shown as text.
        let maxKeep = min(Self.open.count - 1, head.count)
        var keep = 0
        if maxKeep > 0 {
            for k in stride(from: maxKeep, through: 1, by: -1) {
                if head.hasSuffix(String(Self.open.prefix(k))) { keep = k; break }
            }
        }
        if keep == 0 {
            let out = head
            head = ""
            return out
        }
        let cut = head.index(head.endIndex, offsetBy: -keep)
        let out = String(head[..<cut])
        head = String(head[cut...])
        return out
    }

    /// End of turn. Returns prose still held back (including an unterminated
    /// block, verbatim) and any complete calls. Idempotent.
    mutating func finish() -> (visible: String, calls: [(String, [String: Any])]) {
        var visible = head
        head = ""
        if capturing {
            visible += Self.open + block
            capturing = false
            block = ""
            return (visible, [])
        }
        guard !block.isEmpty else { return (visible, []) }
        let calls = Self.parse(block)
        block = ""
        return (visible, calls)
    }

    /// Extract `invoke`/`parameter` pairs. Tolerant: unknown junk between
    /// parameters is skipped, an unterminated pair ends the scan.
    static func parse(_ text: String) -> [(String, [String: Any])] {
        var calls: [(String, [String: Any])] = []
        var cursor = text.startIndex
        while let invoke = text.range(of: "<｜｜DSML｜｜ invoke name=\"", range: cursor..<text.endIndex),
              let nameEnd = text[invoke.upperBound...].firstIndex(of: "\""),
              let bodyOpen = text.range(of: ">", range: nameEnd..<text.endIndex),
              let invokeEnd = text.range(of: "</｜｜DSML｜｜ invoke>", range: bodyOpen.upperBound..<text.endIndex) {
            let name = String(text[invoke.upperBound..<nameEnd])
            var args: [String: Any] = [:]
            var p = bodyOpen.upperBound
            while let param = text.range(of: "<｜｜DSML｜｜ parameter name=\"", range: p..<invokeEnd.lowerBound),
                  let paramEnd = text[param.upperBound...].firstIndex(of: "\""),
                  let valueOpen = text.range(of: ">", range: paramEnd..<invokeEnd.lowerBound),
                  let valueEnd = text.range(of: "</｜｜DSML｜｜ parameter>", range: valueOpen.upperBound..<invokeEnd.lowerBound) {
                let key = String(text[param.upperBound..<paramEnd])
                args[key] = Self.decode(String(text[valueOpen.upperBound..<valueEnd.lowerBound]))
                p = valueEnd.upperBound
            }
            if !name.isEmpty { calls.append((name, args)) }
            cursor = invokeEnd.upperBound
        }
        return calls
    }

    /// `string="true"` values stay literal; anything else is tried as JSON so
    /// numbers, booleans, arrays and objects reach the tool as their real type.
    /// HTML entities are undone because some relays escape the payload.
    private static func decode(_ raw: String) -> Any {
        let text = raw
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let first = trimmed.first else { return text }
        if "{[tfn-0123456789".contains(first),
           let data = trimmed.data(using: .utf8),
           let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            return value
        }
        return text
    }
}


// BEGIN PARTIAL_LOCAL_CALL_439
// The only replayable prefix is an *unpublished*, incomplete local function call.
// Text, reasoning, server tools, usage, parallel calls, completed arguments, any
// unfamiliar shape or excess buffering permanently close the window. No logging
// of response IDs, arguments, names, errors or request data here.
private struct LocalCallPrefix {
    enum Decision { case hold, forward, upstreamBreak }
    private var itemID: String?
    private var arguments = ""
    private var lines = 0
    private var bytes = 0
    private var closed = false
    private var eventName: String?
    let functions: Set<String>
    init(functions: Set<String>) { self.functions = functions }
    mutating func inspect(_ line: String) -> Decision {
        guard !closed else { return .forward }
        lines += 1; bytes += line.utf8.count
        let verdict: Decision
        if lines > 4096 || bytes > 512 * 1024 { verdict = .forward }
        else if line.isEmpty || line.hasPrefix(":") { verdict = .hold }
        else if line.hasPrefix("event: "), eventName == nil {
            eventName = String(line.dropFirst(7)); verdict = .hold
        } else { verdict = parse(line); eventName = nil }
        if verdict != .hold { closed = true }
        return verdict
    }
    // An accepted tool call uses an object. Only a *strictly unfinished*
    // object prefix is eligible, never merely a JSON decoding failure. Check
    // once, at the break, not after every fragment of a long file write.
    private static func incompleteObject(_ text: String) -> Bool {
        var ends = [UInt8]()
        var quoted = false, escaped = false
        var last: UInt8 = 0
        for b in text.utf8 {
            if quoted {
                guard b >= 32 else { return false }
                if escaped { escaped = false }
                else if b == 92 { escaped = true }
                else if b == 34 { quoted = false; last = b }
                continue
            }
            if b == 32 || b == 9 || b == 10 || b == 13 { continue }
            if ends.isEmpty && b != 123 { return false }
            switch b {
            case 123: ends.append(125)
            case 91: ends.append(93)
            case 34: quoted = true
            case 125, 93:
                // A closed root is final, even if followed by more bytes.
                guard last != 44, ends.popLast() == b, !ends.isEmpty else { return false }
            default: break
            }
            guard ends.count <= 64 else { return false }
            last = b
        }
        guard !ends.isEmpty, !escaped else { return false }
        // Require evidence that appending a suffix, without changing a single
        // received byte, can produce a valid object. Never send this test data.
        var probe = text
        if quoted { probe += "\"" }
        if !quoted && last == 58 { probe += "null" }
        if !quoted && last == 44 { probe += ends.last == 125 ? "\"_\":null" : "null" }
        probe += String(decoding: ends.reversed(), as: UTF8.self)
        return (try? JSONSerialization.jsonObject(with: Data(probe.utf8))) is [String: Any]
    }
    private mutating func parse(_ line: String) -> Decision {
        guard line.hasPrefix("data:"),
              let event = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String:Any],
              let type = event["type"] as? String,
              eventName == nil || eventName == type else { return .forward }
        if type == "error" {
            // Neither envelope may carry usage, a second cause, completed
            // output or any other unrecognised evidence. Never infer success
            // or retryability from a generic decoding error.
            let allowed: Set<String> = ["type", "code", "message", "param", "sequence_number", "event_id"]
            let error: [String:Any]
            if let nested = event["error"] {
                guard Set(event.keys).isSubset(of: ["type", "error", "sequence_number", "event_id"]),
                      let inner = nested as? [String:Any] else { return .forward }
                error = inner
            } else { error = event }
            guard itemID != nil, Set(error.keys).isSubset(of: allowed),
                  error["code"] as? String == "upstream_http2_stream_error",
                  error["message"] as? String == "Upstream HTTP/2 stream failed",
                  error["type"] as? String == "error",
                  error["param"] == nil || error["param"] is NSNull,
                  Self.incompleteObject(arguments) else { return .forward }
            return .upstreamBreak
        }
        guard event["error"] == nil || event["error"] is NSNull,
              event["usage"] == nil, event["status"] == nil else { return .forward }
        let envelope: Set<String> = ["type", "sequence_number", "event_id"]
        switch type {
        case "response.created", "response.in_progress":
            guard Set(event.keys).isSubset(of: envelope.union(["response"])),
                  itemID == nil, let header = event["response"] as? [String:Any],
                  (header["output"] as? [Any])?.isEmpty == true,
                  header["error"] == nil || header["error"] is NSNull,
                  header["usage"] == nil || header["usage"] is NSNull,
                  header["incomplete_details"] == nil || header["incomplete_details"] is NSNull,
                  header["status"] as? String == "in_progress" else { return .forward }
        case "response.output_item.added":
            guard Set(event.keys).isSubset(of: envelope.union(["output_index", "item"])),
                  itemID == nil, let item = event["item"] as? [String:Any],
                  Set(item.keys).isSubset(of: ["type", "id", "name", "call_id", "arguments", "status"]),
                  item["type"] as? String == "function_call", item["arguments"] as? String == "",
                  let id = item["id"] as? String, !id.isEmpty,
                  let call = item["call_id"] as? String, !call.isEmpty,
                  let name = item["name"] as? String, functions.contains(name),
                  item["status"] == nil || item["status"] as? String == "in_progress" else { return .forward }
            itemID = id
        case "response.function_call_arguments.delta":
            guard Set(event.keys).isSubset(of: envelope.union(["item_id", "output_index", "delta", "obfuscation"])),
                  let itemID, event["item_id"] as? String == itemID,
                  let delta = event["delta"] as? String else { return .forward }
            arguments += delta
        default: return .forward
        }
        return .hold
    }

    typealias Lines = AsyncThrowingStream<String,Error>
    static func protect(_ first: Lines, functions: Set<String>,
                        replacement: @escaping @Sendable () async throws -> Lines?) -> Lines {
        Lines { out in
            let pump = Task {
                var prefix = LocalCallPrefix(functions: functions)
                var held = [String]()
                do {
                    for try await line in first {
                        try Task.checkCancellation()
                        switch prefix.inspect(line) {
                        case .hold: held.append(line); continue
                        case .upstreamBreak:
                            // Replace the whole unpublished prefix atomically.
                            held.removeAll()
                            let fresh = try await replacement()
                            try Task.checkCancellation()
                            if let fresh {
                                // The second stream never re-enters this gate.
                                for try await next in fresh {
                                    try Task.checkCancellation(); out.yield(next)
                                }
                                out.finish(); return
                            }
                            // A veto is terminal: expose just the original error,
                            // never the old prefix or stray frames after the error.
                            out.yield(line); out.finish(); return
                        case .forward: break
                        }
                        if !held.isEmpty {
                            for value in held { out.yield(value) }; held.removeAll()
                        }
                        out.yield(line)
                    }
                    try Task.checkCancellation()
                    for value in held { out.yield(value) }
                    out.finish()
                } catch {
                    if !Task.isCancelled { for value in held { out.yield(value) } }
                    out.finish(throwing: error)
                }
            }
            out.onTermination = { _ in pump.cancel() }
        }
    }
}
// END PARTIAL_LOCAL_CALL_439
