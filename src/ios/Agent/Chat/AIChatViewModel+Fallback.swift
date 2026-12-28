import Foundation
import Combine

private let logger = AppLogger(category: "AIChatVM")

// MARK: - Ordinary chat: one attempt spanning open, prime and consumption

/// A consumer receipt, not permission to retry inside a provider. In particular,
/// leave ProviderTurnRun.hasStreamEvents() strict for negotiation, keys, summaries
/// and groups. We can retry a *failed model step* only before tool execution.
struct OrdinaryStreamReceipt: Sendable {
    var received = false
    var unsafe = false
    var ended = false
    mutating func observe(_ event: AgentStreamEvent) {
        received = true
        switch event {
        case .responseModel, .contentBlockStart(.text), .thinkingDelta, .textDelta:
            break // metadata or replaceable, uncommitted UI only
        case .usage(let usage):
            if usage.inputTokens > 0 || usage.outputTokens > 0 ||
                (usage.cacheReadInputTokens ?? 0) > 0 || (usage.cacheCreationInputTokens ?? 0) > 0 {
                unsafe = true // do not silently discard reported billing
            }
        case .done(.endTurn): ended = true
        case .done, .contentBlockStart(.toolUse), .toolCallComplete, .toolInputDelta,
             .reasoningEcho, .reasoningContent:
            unsafe = true
        }
    }
}

/// Scoped to one opening, never to a model or shared session cache. The SSE
/// worker publishes its final receipt just once, including on thrown exits.
final class OrdinaryModelAttempt: @unchecked Sendable {
    @TaskLocal static var current: OrdinaryModelAttempt?
    let hints = OrdinaryRetryHints()
    let endpoint = ProviderChatAPIBudget()
    private let lock = NSLock()
    private var receipt = OrdinaryStreamReceipt()
    private var prelude = OrdinaryStreamReceipt()
    private var released = false

    /// Preserve normal per-provider budgets on all non-ordinary routes. Only the
    /// children of this one opening inherit these receipts, never the next step.
    @MainActor static func open(_ attempt: OrdinaryModelAttempt?, run: ProviderTurnRun,
                                _ body: @MainActor () async throws -> AsyncThrowingStream<AgentStreamEvent, Error>)
        async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        guard let attempt else { return try await ProviderTurnRun.$current.withValue(run) { try await body() } }
        return try await $current.withValue(attempt) {
            try await OrdinaryRetryHints.$current.withValue(attempt.hints) {
                try await ProviderChatAPIBudget.$current.withValue(attempt.endpoint) {
                    try await ProviderTurnRun.$current.withValue(run) { try await body() }
                }
            }
        }
    }

    // MultiKey can withhold an entire prelude until real content arrives.
    // Observe its shape, not its data; no key rotation or redelivery here.
    func buffer(_ event: AgentStreamEvent) {
        lock.lock(); defer { lock.unlock() }; prelude.observe(event)
    }
    func releasePrelude() {
        lock.lock(); defer { lock.unlock() }; released = true
    }
    func finish(_ value: OrdinaryStreamReceipt) {
        lock.lock(); defer { lock.unlock() }; receipt = value
    }
    func snapshot() -> OrdinaryStreamReceipt {
        lock.lock(); defer { lock.unlock() }
        var value = receipt
        if !released && prelude.received { value.received = true }
        if prelude.unsafe || (released && !receipt.received) { value.unsafe = true }
        return value
    }
}

enum OrdinaryRetryCause: String {
    case network, service, throttled, interrupted, empty, imageSize

    static func failure(_ error: Error, observed: Bool) -> Self? {
        var cause = error
        if let protected = error as? ProviderChatAPINoReplayFailure {
            // Only the assistant consumer can attest to a safe draft. A failed
            // correction or a rejected/rewritten request is never an empty draft.
            guard observed, protected.recoveryContext == nil else { return nil }
            cause = protected.underlying
        }
        if let llm = cause as? LLMError {
            switch llm {
            case .rateLimited: return .throttled
            case .transientError(let message, let status):
                // Reject explicit account, configuration and policy failures even
                // inside a temporary service envelope. Never match UI copy.
                // The normal classifier gives 5xx priority over the body. Check
                // the detail separately so e.g. HTTP 503: insufficient_quota stops.
                let prefix = status.map { "HTTP \($0):" } ?? ""
                let detail = message.hasPrefix(prefix) ? String(message.dropFirst(prefix.count)) : message
                let kind = MultiKeyFailureKind.classify(LLMError.providerError(message: detail))
                switch kind {
                case .quota, .credential, .forbidden, .identityRejected, .clientAdmissionDenied, .requestTooLarge: return nil
                default: break
                }
                if let status, ![408, 500, 502, 503, 504, 520, 521, 522, 523, 524, 529].contains(status) { return nil }
                if kind == .rateLimit { return .throttled }
                if status == 408 { return .network }
                return observed && status == nil ? .interrupted : .service
            case .networkError:
                guard MultiKeyFailureKind.classify(llm) == .network else { return nil }
            default: return nil
            }
        }
        // Reuse the transport allowlist. No trust, permission, cancellation,
        // capacity, decode or arbitrary provider failure becomes retryable.
        return ProviderRequestFailure.mayRetryBeforeFirstEvent(cause) && !(cause is ProviderTurnLimitRejection) ? .network : nil
    }

    func delay(at attempt: Int, ladder: [Int], serverWait: Int?) -> Int? {
        guard attempt > 0, attempt <= ladder.count, attempt <= 5 else { return nil }
        let delay = ladder[attempt - 1]
        guard self == .throttled else { return delay }
        // Official 116: use Retry-After; fall back to 5s and do not send
        // early if the service requires a wait outside its 30-second window.
        let floor = serverWait ?? 5
        guard floor > 0, floor <= 30 else { return nil }
        return max(floor, delay)
    }

    func notice(status: Int?) -> String {
        switch self {
        case .network: return AppLocalized("Network line failed")
        case .service:
            let code = status.map { "HTTP \($0)" } ?? AppLocalized("Interrupted")
            return AppLocalizedFormat("Service temporarily unavailable: %@", code)
        case .throttled: return AppLocalized("Rate limited")
        case .empty: return AppLocalized("Empty response")
        case .imageSize: return AppLocalized("Request too large")
        case .interrupted: return AppLocalized("Interrupted")
        }
    }
}

// MARK: - Auto-Retry + Group-Level Fallback

extension AIChatViewModel {

    // MARK: - Boundaries for one ordinary model step

    /// Just one model step, never persisted, shared across its attempts only.
    final class ImageSubmission {
        var firstSent: [AgentMessage]?
        var refusedAttempt: OrdinaryModelAttempt?
    }

    struct OrdinaryStep {
        let images = ImageSubmission()
        let imageFocus: UInt64?
        let session: String
        let entryID: String
        let authRevision: UInt
        let epoch: UUID
        let marker: String?
        let scope: String?
        let message: ChatMessage
        let prefix: [UUID]
        let history: [AgentMessage] // copy-on-write; hash only on a failure
    }

    func ordinaryStep(group: String?, entryID: String?, message: ChatMessage) -> OrdinaryStep? {
        guard group == nil, helperConfig == nil, remoteDeviceId == nil,
              let sid = sessionId, let entryID else { return nil }
        return OrdinaryStep(imageFocus: Self.imageFocus(for: sid), session: sid, entryID: entryID,
                            authRevision: ProviderConfigStore.shared.authRevision,
                            epoch: compactionContinuationEpoch, marker: cachedLatestMarker?.id,
                            scope: compactionExecutionScope(), message: message,
                            prefix: message.blocks.map(\.id), history: agentHistory)
    }

    /// Shared by the pre-dispatch path and the two commit points. A healthy
    /// response still belongs to this task if the user queued a model change.
    func ordinaryRunIsCurrent(_ run: ProviderTurnRun) -> Bool {
        activeTurnRecoveryRun === run && activeCompactionTaskToken == learnedTurnRunToken &&
        activeCompactionTaskBudget === run.taskBudget && run.ownsTurn()
    }

    private func ordinaryOwner(_ step: OrdinaryStep, run: ProviderTurnRun) -> Bool {
        !Task.isCancelled && !userDidCancel && !pendingModelSwitch && !delegationResultsMuted &&
        ordinaryRunIsCurrent(run) && isProcessing &&
        !isCompacting && !isQueueBlockedByCompaction && !isSuspended && !backgroundSuspended &&
        helperConfig == nil && remoteDeviceId == nil && sessionId == step.session &&
        compactionContinuationEpoch == step.epoch && cachedLatestMarker?.id == step.marker &&
        !promptQueue.contains(where: { !$0.deferUntilIdle }) &&
        messages.last(where: { $0.role == .assistant }) === step.message &&
        !step.message.isCompactedHistory &&
        ProviderConfigStore.shared.authRevision == step.authRevision &&
        ProviderConfigStore.shared.binding(for: step.session) == turnExpectedBinding
    }

    /// The app's own reminder is appended synchronously, but receives its row ID
    /// on a later MainActor turn. Accept only that nil -> saved transition in a
    /// copy of the pre-open history; tool IDs and the live transcript stay exact.
    private func ordinaryFingerprint(_ step: OrdinaryStep, start: Int) -> String? {
        guard agentHistory.count == step.history.count, agentHistory.indices.contains(start) else { return nil }
        var saved = step.history[start...]
        let last = saved.endIndex - 1
        if saved[last].dbMessageId == nil, saved[last].role == .user,
           saved[last].parts.count == 1, case .text(let reminder) = saved[last].parts[0],
           reminder.hasPrefix("<system-reminder>" + Self.kPersonaReminderMarker),
           let row = agentHistory[last].dbMessageId {
            saved[last].dbMessageId = row
        }
        return ProviderTaskHistoryFingerprint.make(saved)
    }

    private func ordinaryBoundary(_ step: OrdinaryStep, run: ProviderTurnRun,
                                  committed: Int, start: Int, fingerprint: String) -> Bool {
        guard ordinaryOwner(step, run: run), !run.isRewritingStream(), !run.hasSpentRecovery(),
              let scope = step.scope, compactionExecutionScope() == scope,
              let entry = resolveCurrentEntry(), entry.id == step.entryID, !entry.isHidden,
              ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.isEnabled == true,
              let membership = activeCompactionCredentialSnapshot,
              ProviderMultiKeyManager.shared.isCurrentCredentialSnapshot(membership, for: entry.providerInstanceId),
              agentHistory.count == step.history.count, start < agentHistory.count,
              ProviderTaskHistoryFingerprint.make(agentHistory[start...]) == fingerprint,
              compactionResumeToolsArePaired(), committed == step.prefix.count,
              step.message.blocks.prefix(committed).map(\.id) == step.prefix else { return false }
        // Do not turn an interrupted or still-running tool into an unobserved retry.
        return step.message.blocks.dropFirst(committed).allSatisfy { block in
            block.toolUseId == nil && block.toolStatus == nil && (block.kind == .text || block.kind == .thinking)
        }
    }

    /// Unlike an interrupted text draft, a size refusal must precede EVERY
    /// event, including a model name or buffered, unexposed prelude.
    private func imageWindowOpen(_ step: OrdinaryStep, attempt: OrdinaryModelAttempt,
                                 run: ProviderTurnRun) -> Bool {
        let receipt = attempt.snapshot()
        return !receipt.received && !receipt.unsafe && !receipt.ended && !run.hasStreamEvents() &&
            !attempt.endpoint.didCorrectEndpoint && !run.hasCorrectedToolTail() &&
            !run.hasSpentRecovery() && !run.isRewritingStream() && !commandCancelledByUser &&
            step.imageFocus != nil && step.imageFocus == Self.imageFocus(for: step.session) &&
            ordinaryOwner(step, run: run)
    }

    func imageRetryCurrent(_ step: OrdinaryStep, attempt: OrdinaryModelAttempt,
                           run: ProviderTurnRun, committed: Int) -> Bool {
        guard imageWindowOpen(step, attempt: attempt, run: run), step.message.error == nil,
              let start = step.history.lastIndex(where: { Self.isUserBubbleEntry($0) }),
              let fingerprint = ordinaryFingerprint(step, start: start) else { return false }
        return ordinaryBoundary(step, run: run, committed: committed, start: start, fingerprint: fingerprint)
    }

    static func imageRefusal(_ error: Error?) -> ContextSizeMeter.RequestTooLargeKind? {
        // Never unwrap no-replay, delivery, capacity, or pooled transport failures.
        guard let llm = error as? LLMError, case .providerError(let text) = llm else { return nil }
        return ContextSizeMeter.requestTooLargeKind(text)
    }

    /// The previous worker has already unwound. Only an uncommitted, reversible
    /// draft can be replaced. No synthetic button press or new agent task.
    func waitForOrdinaryStep(_ step: OrdinaryStep, attempt: OrdinaryModelAttempt,
                             run: ProviderTurnRun, committed: Int,
                             error: Error? = nil, incomplete: OrdinaryRetryCause? = nil) async throws -> Bool {
        try checkTurnOwner(run)
        let receipt = attempt.snapshot()
        guard !receipt.unsafe, !receipt.ended || incomplete == .empty,
              !run.hasStreamEvents() || receipt.received,
              !attempt.endpoint.didCorrectEndpoint, !run.isRewritingStream(), !run.hasSpentRecovery(),
              ordinaryOwner(step, run: run), step.message.error == nil,
              let cause = incomplete ?? error.flatMap({ OrdinaryRetryCause.failure($0, observed: receipt.received) }),
              let start = step.history.lastIndex(where: { Self.isUserBubbleEntry($0) }),
              let fingerprint = ordinaryFingerprint(step, start: start),
              ordinaryBoundary(step, run: run, committed: committed, start: start, fingerprint: fingerprint)
        else { return false }
        if cause == .imageSize {
            guard !run.taskBudget.hasOrdinaryRetries, step.images.refusedAttempt == nil,
                  imageWindowOpen(step, attempt: attempt, run: run) else { return false }
        }
        let serverWait = attempt.hints.waitSeconds
        if cause == .throttled, let serverWait, serverWait > 30 { return false }
        let limit = cause == .imageSize ? 1 : Self.retryDelays.count
        guard let number = run.taskBudget.takeOrdinaryRetry(limit: limit),
              let seconds = cause.delay(at: number, ladder: Self.retryDelays, serverWait: serverWait) else {
            logger.info("[OrdinaryRetry] exhausted sid=\(step.session.prefix(8)) kind=\(cause.rawValue)")
            return false
        }
        let message = step.message
        let source = (error as? ProviderChatAPINoReplayFailure)?.underlying ?? error
        let notice = cause.notice(status: (source as? LLMError)?.httpStatusCode)
        let originalPath = NetworkMonitor.shared.pathSnapshot()
        // These are the same fields both error renderers already observe. A Stop
        // or picker change also cancels the task that owns the countdown.
        autoRetryNetworkHint = ""
        autoRetryIsNetwork = cause == .network
        autoRetryCountdown = seconds
        autoRetryAttempt = number
        let logKind: RetryLogEvent.Kind = cause == .empty ? .emptyResponse
            : (cause == .interrupted ? .streamInterrupted : .autoRetry)
        noteRetry(run, kind: logKind, reason: notice, entry: resolveCurrentEntry()?.id,
                  attempt: number, limit: limit, delay: seconds)
        retryMarkerVisible = true
        message.error = notice
        logger.info("[OrdinaryRetry] wait sid=\(step.session.prefix(8)) attempt=\(number)/\(limit) seconds=\(seconds) kind=\(cause.rawValue)")
        defer {
            if activeTurnRecoveryRun === run {
                if message.error == notice { message.error = nil }
                autoRetryCountdown = 0
                autoRetryAttempt = 0
                autoRetryIsNetwork = false
                autoRetryNetworkHint = ""
            }
        }
        for remaining in stride(from: seconds, through: 1, by: -1) {
            autoRetryCountdown = remaining
            try await Task.sleep(nanoseconds: 1_000_000_000)
            try checkTurnRetry(run)
            guard ordinaryOwner(step, run: run), message.error == notice else { throw CancellationError() }
            if cause == .imageSize, !imageWindowOpen(step, attempt: attempt, run: run) {
                throw CancellationError()
            }
            // As in 437, a real network handover can skip a network backoff.
            // A provider's Retry-After cannot be short-circuited by a handover.
            if cause == .network {
                let path = NetworkMonitor.shared.pathSnapshot()
                if path.satisfied && path.generation != originalPath.generation { break }
            }
        }
        try checkTurnRetry(run)
        let finalReceipt = attempt.snapshot()
        guard !finalReceipt.unsafe, finalReceipt.received == receipt.received,
              finalReceipt.ended == receipt.ended, (!run.hasStreamEvents() || finalReceipt.received),
              !attempt.endpoint.didCorrectEndpoint,
              ordinaryBoundary(step, run: run, committed: committed, start: start, fingerprint: fingerprint) else { return false }
        logger.info("[OrdinaryRetry] ready sid=\(step.session.prefix(8)) attempt=\(number) kind=\(cause.rawValue)")
        return true
    }

    // MARK: - Auto-Retry on Network Errors

    static let retryDelays = [3, 5, 10, 15, 30]

    /// [T-fallback-503-budget] Budget for a transient the SERVER answered with
    /// a 5xx (`isServerCapacityTransient`). Waiting 63s across five attempts is
    /// the right shape for a flaky link, but the wrong one for "this deployment
    /// has no workers": another group member is likely free right now, so try
    /// twice, briefly, then let the caller fall back. Only reached in a group
    /// context — a session with no group keeps the full budget, since there is
    /// nothing to fall back to.
    static let serverCapacityRetryDelays = [2, 5]

    /// [T-fallback-503-budget] Which retry budget this error gets on the
    /// current model before the group falls back.
    ///
    /// The short budget applies ONLY to a transient the server answered with a
    /// 5xx status AND only inside a group. Deliberately not applied to every
    /// `transientError`: a dropped connection, a DNS failure, a TTFB stall or
    /// an empty response carries no status code, and switching models does not
    /// fix any of them — those keep the full 3/5/10/15/30s ladder. `always`
    /// never reaches here (it falls back before auto-retry), and `rateLimited`
    /// / `providerError` are `isFallbackable` and never reach here either.
    nonisolated static func retryDelaysFor(error: Error, hasGroup: Bool) -> [Int] {
        guard hasGroup, (error as? LLMError)?.isServerCapacityTransient == true else {
            return retryDelays
        }
        return serverCapacityRetryDelays
    }

    nonisolated func retryDelaysFor(error: Error, hasGroup: Bool) -> [Int] {
        Self.retryDelaysFor(error: error, hasGroup: hasGroup)
    }

    // The caller owns this run. Never borrow a later task's recovery budget.
    private func checkTurnOwner(_ turnRun: ProviderTurnRun) throws {
        try Task.checkCancellation()
        guard activeTurnRecoveryRun === turnRun, sessionId == turnRun.sessionForTrace,
              !userDidCancel, isProcessing else { throw CancellationError() }
    }

    private func checkTurnRetry(_ turnRun: ProviderTurnRun) throws {
        try checkTurnOwner(turnRun)
        guard !pendingModelSwitch,
              ProviderConfigStore.shared.binding(for: sessionId ?? "") == turnExpectedBinding else {
            throw CancellationError()
        }
    }

    func streamWithAutoRetry(
        turnRun: ProviderTurnRun,
        provider initialProvider: any AgentProvider,
        messages: [AgentMessage],
        systemPrompt: String?,
        tools: [AgentToolDefinition],
        maxTokens: Int,
        chatMessage: ChatMessage?,
        delays: [Int]? = nil,
        networkEntryId: String? = nil
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        var lastError: Error?
        var currentProvider = initialProvider
        var retryEntryId = networkEntryId ?? resolveCurrentEntry()?.id
        var attemptPath = NetworkMonitor.shared.pathSnapshot()
        var pathGenerationBeforeAttempt = attemptPath.generation
        let retryDelays = delays ?? Self.retryDelays
        for attempt in 0...retryDelays.count {
            try checkTurnRetry(turnRun)
            if attempt > 0 {
                let delay = retryDelays[attempt - 1]
                let failure = lastError as? LLMError
                let category = failure?.isNetworkError == true ? AppLocalized("Network line failed")
                    : ((failure?.httpStatusCode).map { "HTTP \($0)" } ?? "暂时无法连接服务商")
                noteRetry(turnRun, kind: .autoRetry, reason: category, entry: retryEntryId,
                          attempt: attempt, limit: retryDelays.count, delay: delay)
                self.retryMarkerVisible = true
                self.autoRetryAttempt = attempt
                self.autoRetryIsNetwork = (lastError as? LLMError)?.isNetworkError == true
                if self.autoRetryIsNetwork {
                    let current = attemptPath.kind
                    let scope = (retryEntryId ?? currentProvider.name) + "|" + currentProvider.model.id
                    NetworkLineHealth.noteFailure(scope: scope, network: current)
                    if let alternative = NetworkLineHealth.alternativeNetwork(
                        for: scope, current: current) {
                        self.autoRetryNetworkHint = AppLocalizedFormat(
                            "当前 %@ 线路失败；%@ 最近可用。换网会立即重试", current, alternative)
                    } else {
                        self.autoRetryNetworkHint = AppLocalizedFormat(
                            "当前 %@ 线路失败，可切换 Wi‑Fi/4G 后重试", current)
                    }
                }
                // Show the network error on the message during countdown
                if let lastError {
                    let desc = (lastError as? LocalizedError)?.errorDescription ?? String(describing: lastError)
                    chatMessage?.error = desc
                }
                let isNetworkFailure = (lastError as? LLMError)?.isNetworkError == true
                let pathAtFailure = pathGenerationBeforeAttempt
                for remaining in stride(from: delay, through: 1, by: -1) {
                    self.autoRetryCountdown = remaining
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                    try Task.checkCancellation()
                    // The user changed network during the countdown. Waiting out
                    // the remaining backoff only delays a retry that can now work.
                    if isNetworkFailure {
                        let path = NetworkMonitor.shared.pathSnapshot()
                        if path.satisfied, path.generation != pathAtFailure {
                            logger.info("🌐 network path changed during retry countdown — retrying now")
                            break
                        }
                    }
                }
                self.autoRetryCountdown = 0
                chatMessage?.error = nil

                // A user switch invalidates this retry, including the window
                // between clearing the countdown and opening the next request.
                try checkTurnRetry(turnRun)
            }
            do {
                var thinkLvl = sessionId.flatMap { ProviderConfigStore.shared.inferenceConfig(for: $0)?.thinkingLevel } ?? .off
                // [T-fallback-thinking-preclamp] Clamp to the CURRENT entry's
                // effective max BEFORE building the request — the session's
                // persisted level may exceed what this (possibly re-resolved)
                // model accepts, and the protocol-extension clamp only knows
                // the catalog max, not the entry-level override.
                if let entry = retryEntryId.flatMap({ ProviderConfigStore.shared.entry(for: $0) }) {
                    thinkLvl = min(thinkLvl, entry.effectiveMaxThinkingLevel)
                }
                let requestMessages = Self.limitedMessages(messages, entryId: retryEntryId)
                attemptPath = NetworkMonitor.shared.pathSnapshot()
                pathGenerationBeforeAttempt = attemptPath.generation
                try checkTurnRetry(turnRun)
                turnRun.beginStream()
                let stream = try await ProviderTurnRun.$current.withValue(turnRun) {
                    try await currentProvider.streamAgentMessage(
                        messages: requestMessages,
                        systemPrompt: systemPrompt,
                        tools: tools,
                        maxTokens: maxTokens,
                        thinkingLevel: thinkLvl
                    )
                }
                self.autoRetryAttempt = 0
                self.autoRetryIsNetwork = false
                self.autoRetryNetworkHint = ""
                return Self.networkObservedStream(
                    stream, scope: (retryEntryId ?? currentProvider.name) + "|" + currentProvider.model.id,
                    generation: attemptPath.generation, network: attemptPath.kind)
            } catch let error as LLMError where error.isRetryable {
                lastError = error
                continue
            } catch {
                self.autoRetryAttempt = 0
                throw error
            }
        }
        self.autoRetryAttempt = 0
        self.autoRetryIsNetwork = false
        self.autoRetryNetworkHint = ""
        throw lastError!
    }

    nonisolated static func networkObservedStream(
        _ source: AsyncThrowingStream<AgentStreamEvent, Error>, scope: String,
        generation: UInt64, network: String
    ) -> AsyncThrowingStream<AgentStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let worker = Task {
                var observedProgress = false
                do {
                    for try await event in source {
                        try Task.checkCancellation()
                        let progress: Bool
                        switch event {
                        case .textDelta(let text), .thinkingDelta(let text):
                            progress = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        case .toolCallComplete: progress = true
                        default: progress = false
                        }
                        if progress, !observedProgress {
                            observedProgress = true
                            let path = NetworkMonitor.shared.pathSnapshot()
                            if path.satisfied, path.generation == generation {
                                NetworkLineHealth.noteSuccess(scope: scope, network: network)
                            }
                        }
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch {
                    if !Task.isCancelled, MultiKeyFailureKind.classify(error) == .network {
                        NetworkLineHealth.noteFailure(scope: scope, network: network)
                    }
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    // MARK: - Exhausted-group error

    /// The error the three exhaustion branches of `streamWithGroupFallback`
    /// throw: the "⚠️ model (instance): reason" trail plus the last model's own
    /// words, so the user sees why every candidate was passed over.
    ///
    /// [T-compact-last-resort-removed] This used to return a sentinel asking the
    /// agent loop for one forced compaction and another lap. That layer is
    /// gone by product decision: "every candidate failed" is equally true when
    /// the link drops, and a compaction triggered by a network blip threw away
    /// the user's history to fix a failure it could not fix. Exhaustion now
    /// surfaces the real errors and nothing else.
    func groupExhaustedError(fallbackTrail: [(model: String, instance: String, reason: String)],
                             finalError: Error) -> Error {
        guard !fallbackTrail.isEmpty else { return finalError }
        let trailLines = fallbackTrail.map { "⚠️ \($0.model) (\($0.instance)): \($0.reason)" }
        let finalDesc = (finalError as? LocalizedError)?.errorDescription ?? finalError.localizedDescription
        return LLMError.providerError(message: trailLines.joined(separator: "\n") + "\n" + finalDesc)
    }

    // MARK: - Group-Level Fallback

    // The selection can advance inside the retry loop, before the outer VM
    // sees it. Compute a candidate-only estimate; do not overwrite the last
    // accepted dispatch, touch the binding, or change the user's token limit.
    private func fallbackInputEstimate(provider: any AgentProvider, model: LLMModel,
                                       history: [AgentMessage], prompt: String?,
                                       tools: [AgentToolDefinition], level: ThinkingLevel) -> Int {
        let fixed = ContextSizeMeter.estimateFixedTokens(systemPrompt: prompt ?? "", tools: tools)
        let size = ContextSizeMeter.estimateTokens(history,
            includeReasoning: provider.echoesReasoningContent(thinkingLevel: level))
        return ContextSizeMeter.calibrated(size + fixed, ratio: contextCalibrationRatio(for: model.id))
    }

    /// Resolve the entry and open a stream. This is the entry point for EVERY
    /// LLM request in the agent loop — it tries the current entry first and
    /// returns its stream on success. The `🔀ROUTE start → success with original
    /// entry` log on every request is therefore the normal happy path, NOT error
    /// recovery; only the `advancing`/`fallbackable` branches below are actual
    /// fallback. [diag-0800 Q1]
    ///
    /// On provider-level errors (rate limit, invalid key, provider rejection)
    /// immediately fallback to the next model in the group. On retryable errors
    /// (network, 5xx), retry with countdown on the current entry via
    /// `streamWithAutoRetry`; if retries are exhausted, also fallback to the next
    /// model in the group.
    func streamWithGroupFallback(
        turnRun: ProviderTurnRun,
        imageStep: OrdinaryStep? = nil,
        provider initialProvider: any AgentProvider,
        messages: [AgentMessage],
        baseSystemPrompt: String,
        systemPrompt initialSystemPrompt: String?,
        tools: [AgentToolDefinition],
        model: LLMModel,
        lastContextTokens: Int = 0,
        chatMessage: ChatMessage?,
        activeGroupId: inout String?,
        activeEntryId: inout String?
    ) async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        var currentProvider = initialProvider
        var currentSystemPrompt = initialSystemPrompt
        var candidateInputTokens = lastContextTokens
        var currentEntryId = activeEntryId
        var triedEntries: Set<String> = []
        if let eid = currentEntryId { triedEntries.insert(eid) }

        do {
            let _aeid = activeEntryId; let _agid = activeGroupId
            logger.info("🔀ROUTE start: activeEntryId=\(_aeid ?? "nil") activeGroupId=\(_agid ?? "nil") provider=\(initialProvider.name)")
        }

        while true {
            try checkTurnOwner(turnRun)
            if currentEntryId != activeEntryId { try checkTurnRetry(turnRun) }
            do {
                logger.info("🔀ROUTE trying entry=\(currentEntryId ?? "nil") provider=\(currentProvider.name) tried=\(triedEntries)")
                // First attempt: call provider directly (no auto-retry) so we can
                // distinguish fallbackable errors from network errors.
                let currentModel = currentEntryId.flatMap { ProviderConfigStore.shared.entry(for: $0)?.model } ?? model
                var thinkLvl = sessionId.flatMap { ProviderConfigStore.shared.inferenceConfig(for: $0)?.thinkingLevel } ?? .off
                // [T-fallback-thinking-preclamp] When falling back (e.g. a
                // Responses-API primary at xhigh → a Chat-API seed model that
                // tops out at high), the session's persisted level was passed
                // through unclamped and 400'd ("Invalid reasoning_effort:
                // xhigh"): the existing effectiveMaxThinkingLevel clamp below
                // runs only AFTER a successful request, to update the
                // persisted config. Clamp for THIS request up front; the
                // post-success write-back stays so the next turn starts right.
                if let eid = currentEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                    thinkLvl = min(thinkLvl, entry.effectiveMaxThinkingLevel)
                }
                let requestMessages = Self.limitedMessages(messages, entryId: currentEntryId)
                if currentEntryId != activeEntryId {
                    candidateInputTokens = fallbackInputEstimate(provider: currentProvider, model: currentModel,
                        history: requestMessages, prompt: currentSystemPrompt, tools: tools, level: thinkLvl)
                }
                let maxTok = dynamicMaxTokens(provider: currentProvider, model: currentModel, lastContextTokens: candidateInputTokens)
                let requestPath = NetworkMonitor.shared.pathSnapshot()
                if let step = imageStep, let original = step.images.refusedAttempt {
                    // Check the OLD receipt just before beginStream resets the event flag.
                    guard activeGroupId == nil, currentEntryId == step.entryID, chatMessage === step.message,
                          imageRetryCurrent(step, attempt: original, run: turnRun, committed: step.prefix.count)
                    else { throw CancellationError() }
                } else if let step = imageStep, activeGroupId == nil, currentEntryId == step.entryID,
                          step.imageFocus != nil, step.imageFocus == Self.imageFocus(for: step.session),
                          !turnRun.taskBudget.hasOrdinaryRetries {
                    step.images.firstSent = requestMessages
                }
                try checkTurnOwner(turnRun)
                turnRun.beginStream()
                let stream = try await ProviderTurnRun.$current.withValue(turnRun) {
                    try await currentProvider.streamAgentMessage(
                        messages: requestMessages,
                        systemPrompt: currentSystemPrompt,
                        tools: tools,
                        maxTokens: maxTok,
                        thinkingLevel: thinkLvl
                    )
                }
                let observedStream = Self.networkObservedStream(
                    stream, scope: (currentEntryId ?? currentProvider.name) + "|" + currentProvider.model.id,
                    generation: requestPath.generation, network: requestPath.kind)
                // Success — update binding if we fell back to a different entry
                let prevEntryId = activeEntryId
                if currentEntryId != activeEntryId, let currentEntryId,
                   let groupId = activeGroupId, let sid = sessionId {
                    logger.info("🔀ROUTE success with different entry: \(prevEntryId ?? "nil") → \(currentEntryId)")
                    activeEntryId = currentEntryId
                    // [T-ios-switch-model-fallback-clobber] The user picked another model
                    // while this request was open: that pick is already in the binding
                    // and is applied at the next request. Writing the fallback member
                    // here would erase it (the loop head would then see no change and
                    // the header would revert), so only this request moves to it.
                    if pendingModelSwitch {
                        logger.info("🔀ROUTE binding NOT updated — user switch pending, keeping their pick")
                        return observedStream
                    }
                    let binding = SessionModelBinding(
                        sessionId: sid,
                        primarySource: .group(groupId: groupId, resolvedEntryId: currentEntryId),
                        subModelSource: ProviderConfigStore.shared.binding(for: sid)?.subModelSource
                    )
                    try checkTurnRetry(turnRun)
                    ProviderConfigStore.shared.setBinding(binding, for: sid)
                    turnExpectedBinding = binding
                    if let entry = ProviderConfigStore.shared.entry(for: currentEntryId) {
                        Task { await ChatStore.shared.updateSessionModelId(sid, modelId: entry.model.id) }
                    }
                    if let newEntry = ProviderConfigStore.shared.entry(for: currentEntryId) {
                        let maxLevel = newEntry.effectiveMaxThinkingLevel
                        if var cfg = ProviderConfigStore.shared.inferenceConfig(for: sid),
                           cfg.thinkingLevel > maxLevel {
                            cfg.thinkingLevel = maxLevel
                            ProviderConfigStore.shared.setInferenceConfig(cfg, for: sid)
                        }
                    }
                    logger.info("🔀ROUTE binding updated to entry \(currentEntryId)")
                } else {
                    logger.info("🔀ROUTE success with original entry=\(currentEntryId ?? "nil")")
                }
                return observedStream
            } catch let error as LLMError where error.isFallbackable {
                // Provider-level error (rate limit, invalid key, provider rejection):
                // immediately try next model in group without retry countdown.
                logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") fallbackable error: \(error.localizedDescription)")
                if let eid = currentEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                    let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                    fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: error.fallbackReason))
                }

                let gid = activeGroupId
                let eid = currentEntryId
                guard let groupId = gid,
                      let currentEid = eid,
                      let group = ProviderConfigStore.shared.group(for: groupId) else {
                    logger.error("🔀ROUTE no group context, re-throwing. groupId=\(gid ?? "nil") entryId=\(eid ?? "nil")")
                    throw error
                }

                let nextEntryId = ModelGroupRouter.nextFallback(
                    group: group, currentEntryId: currentEid, store: ProviderConfigStore.shared
                )
                logger.info("🔀ROUTE nextFallback returned: \(nextEntryId ?? "nil")")

                guard let nextEntryId,
                      !triedEntries.contains(nextEntryId),
                      let nextEntry = ProviderConfigStore.shared.entry(for: nextEntryId) else {
                    logger.error("🔀ROUTE exhausted: nextEntryId=\(nextEntryId ?? "nil") alreadyTried=\(nextEntryId.map { triedEntries.contains($0) } ?? false)")
                    let skipped = ModelGroupRouter.unavailableMembers(group: group, store: ProviderConfigStore.shared)
                    fallbackReasons.append(contentsOf: skipped)
                    throw groupExhaustedError(fallbackTrail: fallbackReasons, finalError: error)
                }

                logger.info("🔀ROUTE advancing: \(currentEid) → \(nextEntryId) (model=\(nextEntry.model.id) instance=\(nextEntry.providerInstanceId))")
                triedEntries.insert(nextEntryId)
                noteRetry(turnRun, kind: .modelSwitch, reason: "当前模型请求失败，按组规则切换",
                              entry: currentEid, to: nextEntryId)
                    currentEntryId = nextEntryId
                currentProvider = await makeAgentProvider(for: nextEntry)
                // Rebuild system prompt for the new model's capabilities
                var rebuiltPrompt = baseSystemPrompt
                if let capFragment = nextEntry.model.capabilityPromptFragment {
                    rebuiltPrompt += "\n\n" + capFragment
                }
                if let behaviorFragment = nextEntry.model.agentBehaviorPromptFragment {
                    rebuiltPrompt += "\n\n" + behaviorFragment
                }
                currentSystemPrompt = rebuiltPrompt
                // continue loop — will try next entry immediately
            } catch {
                if error is ProviderClientAdmissionRejection || error is ProviderChatAPINoReplayFailure || error is ProviderChatAPIError { throw error }
                if error is ProviderTurnLimitRejection { throw error }
                if error is ProviderContextCapacityRejection { throw error }
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                // Direct chats have one owner for opening AND reading the response.
                // Don't run the older eager resend/ladder inside its five retries.
                if activeGroupId == nil, OrdinaryRetryHints.current != nil { throw error }
                // Check if group uses "always" fallback strategy — if so, treat all
                // errors as immediately fallbackable (skip auto-retry on current model).
                let groupFallbackStrategy = activeGroupId
                    .flatMap { ProviderConfigStore.shared.group(for: $0) }?.fallbackStrategy ?? .limited
                if groupFallbackStrategy == .always {
                    logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") always-strategy, immediate fallback for: \(error.localizedDescription)")
                    if let eid = currentEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                        let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                        fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: (error as? LLMError)?.fallbackReason ?? AppLocalized("Error")))
                    }

                    let gid = activeGroupId
                    let eid = currentEntryId
                    guard let groupId = gid,
                          let currentEid = eid,
                          let group = ProviderConfigStore.shared.group(for: groupId) else {
                        logger.error("🔀ROUTE no group context (always), re-throwing. groupId=\(gid ?? "nil") entryId=\(eid ?? "nil")")
                        throw error
                    }

                    let nextEntryId = ModelGroupRouter.nextFallback(
                        group: group, currentEntryId: currentEid, store: ProviderConfigStore.shared
                    )
                    logger.info("🔀ROUTE always-strategy nextFallback returned: \(nextEntryId ?? "nil")")

                    guard let nextEntryId,
                          !triedEntries.contains(nextEntryId),
                          let nextEntry = ProviderConfigStore.shared.entry(for: nextEntryId) else {
                        logger.error("🔀ROUTE always-strategy exhausted: nextEntryId=\(nextEntryId ?? "nil") alreadyTried=\(nextEntryId.map { triedEntries.contains($0) } ?? false)")
                        let skipped = ModelGroupRouter.unavailableMembers(group: group, store: ProviderConfigStore.shared)
                        fallbackReasons.append(contentsOf: skipped)
                        throw groupExhaustedError(fallbackTrail: fallbackReasons, finalError: error)
                    }

                    logger.info("🔀ROUTE always-strategy advancing: \(currentEid) → \(nextEntryId) (model=\(nextEntry.model.id) instance=\(nextEntry.providerInstanceId))")
                    triedEntries.insert(nextEntryId)
                    noteRetry(turnRun, kind: .modelSwitch, reason: "当前模型请求失败，按组规则切换",
                              entry: currentEid, to: nextEntryId)
                    currentEntryId = nextEntryId
                    currentProvider = await makeAgentProvider(for: nextEntry)
                    var rebuiltPrompt = baseSystemPrompt
                    if let capFragment = nextEntry.model.capabilityPromptFragment {
                        rebuiltPrompt += "\n\n" + capFragment
                    }
                    if let behaviorFragment = nextEntry.model.agentBehaviorPromptFragment {
                        rebuiltPrompt += "\n\n" + behaviorFragment
                    }
                    currentSystemPrompt = rebuiltPrompt
                    continue
                }

                // Network error, unknown error, etc.: use auto-retry with countdown
                // on the *current* entry first. If retries are exhausted, fallback to
                // the next model in the group.
                logger.error("🔀ROUTE entry=\(currentEntryId ?? "nil") non-fallbackable error, using auto-retry: \(error.localizedDescription)")
                // [T-fallback-503-budget] The short ladder is only worth taking
                // when there is somewhere to fall back TO. Gating on "has a
                // group" alone cut a single-member group (or one whose other
                // members are disabled / uncredentialed / hidden) from 63s to
                // ~7s and then threw with nowhere to go — strictly worse than
                // the full ladder it used to get. Ask the router, which applies
                // the same availability filter the fallback branch will.
                let hasFallbackTarget: Bool = {
                    guard let gid = activeGroupId, let eid = currentEntryId,
                          let group = ProviderConfigStore.shared.group(for: gid) else { return false }
                    return ModelGroupRouter.nextFallback(group: group, currentEntryId: eid, store: ProviderConfigStore.shared) != nil
                }()
                if (error as? LLMError)?.isServerCapacityTransient == true, hasFallbackTarget {
                    let code = (error as? LLMError)?.httpStatusCode ?? 0
                    logger.info("🔀ROUTE HTTP \(code) from the server — short retry budget \(Self.serverCapacityRetryDelays)s before falling back")
                }
                let retryModel = currentEntryId.flatMap { ProviderConfigStore.shared.entry(for: $0)?.model } ?? model
                do {
                    let stream = try await streamWithAutoRetry(
                        turnRun: turnRun,
                        provider: currentProvider,
                        messages: messages,
                        systemPrompt: currentSystemPrompt,
                        tools: tools,
                        maxTokens: dynamicMaxTokens(provider: currentProvider, model: retryModel, lastContextTokens: candidateInputTokens),
                        chatMessage: chatMessage,
                        delays: retryDelaysFor(error: error, hasGroup: hasFallbackTarget),
                        networkEntryId: currentEntryId
                    )
                    // Auto-retry succeeded
                    let prevEntryId = activeEntryId
                    if currentEntryId != activeEntryId, let currentEntryId,
                       let groupId = activeGroupId, let sid = sessionId {
                        logger.info("🔀ROUTE auto-retry success with different entry: \(prevEntryId ?? "nil") → \(currentEntryId)")
                        activeEntryId = currentEntryId
                        // [T-ios-switch-model-fallback-clobber] See the first success
                        // path: a pending user switch owns the binding.
                        if !pendingModelSwitch {
                            let binding = SessionModelBinding(
                                sessionId: sid,
                                primarySource: .group(groupId: groupId, resolvedEntryId: currentEntryId),
                                subModelSource: ProviderConfigStore.shared.binding(for: sid)?.subModelSource
                            )
                            try checkTurnRetry(turnRun)
                            ProviderConfigStore.shared.setBinding(binding, for: sid)
                            turnExpectedBinding = binding
                            if let entry = ProviderConfigStore.shared.entry(for: currentEntryId) {
                                Task { await ChatStore.shared.updateSessionModelId(sid, modelId: entry.model.id) }
                            }
                        }
                    }
                    return stream
                } catch {
                    if error is ProviderClientAdmissionRejection || error is ProviderChatAPINoReplayFailure || error is ProviderChatAPIError { throw error }
                    if error is ProviderTurnLimitRejection { throw error }
                if error is ProviderContextCapacityRejection { throw error }
                    if error is CancellationError || Task.isCancelled { throw CancellationError() }
                    // Auto-retry exhausted — attempt group fallback
                    logger.error("🔀ROUTE auto-retry exhausted for entry=\(currentEntryId ?? "nil"), attempting group fallback")
                    if let eid = currentEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                        let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                        fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: AppLocalized("Retries exhausted")))
                    }

                    let gid = activeGroupId
                    let eid = currentEntryId
                    guard let groupId = gid,
                          let currentEid = eid,
                          let group = ProviderConfigStore.shared.group(for: groupId) else {
                        logger.error("🔀ROUTE no group context after retry exhaustion, re-throwing. groupId=\(gid ?? "nil") entryId=\(eid ?? "nil")")
                        throw error
                    }

                    let nextEntryId = ModelGroupRouter.nextFallback(
                        group: group, currentEntryId: currentEid, store: ProviderConfigStore.shared
                    )
                    logger.info("🔀ROUTE after retry exhaustion, nextFallback returned: \(nextEntryId ?? "nil")")

                    guard let nextEntryId,
                          !triedEntries.contains(nextEntryId),
                          let nextEntry = ProviderConfigStore.shared.entry(for: nextEntryId) else {
                        logger.error("🔀ROUTE exhausted all entries after retry: nextEntryId=\(nextEntryId ?? "nil") alreadyTried=\(nextEntryId.map { triedEntries.contains($0) } ?? false)")
                        let skipped = ModelGroupRouter.unavailableMembers(group: group, store: ProviderConfigStore.shared)
                        fallbackReasons.append(contentsOf: skipped)
                        throw groupExhaustedError(fallbackTrail: fallbackReasons, finalError: error)
                    }

                    logger.info("🔀ROUTE after retry exhaustion, advancing: \(currentEid) → \(nextEntryId) (model=\(nextEntry.model.id) instance=\(nextEntry.providerInstanceId))")
                    triedEntries.insert(nextEntryId)
                    noteRetry(turnRun, kind: .modelSwitch, reason: "当前模型请求失败，按组规则切换",
                              entry: currentEid, to: nextEntryId)
                    currentEntryId = nextEntryId
                    currentProvider = await makeAgentProvider(for: nextEntry)
                    var rebuiltPrompt = baseSystemPrompt
                    if let capFragment = nextEntry.model.capabilityPromptFragment {
                        rebuiltPrompt += "\n\n" + capFragment
                    }
                    if let behaviorFragment = nextEntry.model.agentBehaviorPromptFragment {
                        rebuiltPrompt += "\n\n" + behaviorFragment
                    }
                    currentSystemPrompt = rebuiltPrompt
                    // continue loop — will try next entry
                }
            }
        }
    }

    // MARK: - Group Fallback Until Content

    /// Wraps `streamWithGroupFallback` + `processStreamEvents` in a loop that
    /// keeps advancing through group entries when a model returns an empty response
    /// (HTTP 200 but no content blocks). This handles the case where one provider
    /// is silently failing (e.g. Anthropic overloaded returning empty SSE) and the
    /// group should advance to a different provider (e.g. OpenAI).
    func streamWithGroupFallbackUntilContent(
        turnRun: ProviderTurnRun,
        provider: any AgentProvider,
        messages: [AgentMessage],
        baseSystemPrompt: String,
        systemPrompt: String?,
        tools: [AgentToolDefinition],
        model: LLMModel,
        lastContextTokens: Int,
        chatMessage: ChatMessage?,
        msgIdx: Int,
        activeGroupId: inout String?,
        activeEntryId: inout String?
    ) async throws -> StreamResult {
        // Track entries we've gotten empty responses from to avoid infinite loops.
        var emptyResponseEntries: Set<String> = []
        var nextProvider = provider
        var nextPrompt = systemPrompt
        var nextModel = model
        var nextInputTokens = lastContextTokens

        while true {
            try checkTurnRetry(turnRun)
            let fbStream = try await streamWithGroupFallback(
                turnRun: turnRun,
                provider: nextProvider,
                messages: messages,
                baseSystemPrompt: baseSystemPrompt,
                systemPrompt: nextPrompt,
                tools: tools,
                model: nextModel,
                lastContextTokens: nextInputTokens,
                chatMessage: chatMessage,
                activeGroupId: &activeGroupId,
                activeEntryId: &activeEntryId
            )
            let result = try await processStreamEvents(
                turnRun: turnRun,
                stream: fbStream,
                msgIdx: msgIdx,
                provider: nextProvider
            )

            // Empty-response detection: HTTP 200 + stream finished, but no text,
            // no tool calls, no reasoning. Some providers (e.g. OpenAI gpt-5.5
            // on long contexts) emit `finish_reason=stop` with zero output, which
            // the provider maps to `.endTurn`. Treat any such "ghost" turn as
            // empty regardless of the reported stopReason — only `.maxTokens` is
            // excluded since it has its own surfaced error path. `.toolUse` is
            // implicitly excluded because toolEntries would be non-empty.
            let hasReasoning = !(result.reasoningContent ?? "").isEmpty
            let isEmpty = result.assistantText.isEmpty && result.toolEntries.isEmpty
                && !hasReasoning && !result.isStreamInterrupted
                && result.stopReason != .maxTokens && result.stopReason != .refusal

            guard isEmpty else { return result }
            try Task.checkCancellation()
            guard canReplayEmptyGroupStream(turnRun) else {
                throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false)
                    .stopped(.partialReply).afterOutput(true)
            }
            if turnRun.isRewritingStream() {
                throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.retryIncomplete)
            }

            // Empty response — record this entry and force-fail so the next
            // streamWithGroupFallback call advances to a different entry.
            let entryKey = activeEntryId ?? "unknown"
            logger.error("🔀ROUTE-CONTENT entry=\(entryKey) returned empty response, advancing")
            if let eid = activeEntryId, let entry = ProviderConfigStore.shared.entry(for: eid) {
                let inst = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
                fallbackReasons.append((model: entry.model.displayName, instance: inst, reason: AppLocalized("Empty response")))
            }

            guard emptyResponseEntries.insert(entryKey).inserted else {
                throw LLMError.providerError(message: "备用模型再次返回空回复，已停止重试。")
            }

            // Check if we've exhausted all entries
            if let gid = activeGroupId, let group = ProviderConfigStore.shared.group(for: gid) {
                let available = group.memberEntryIds.filter { !emptyResponseEntries.contains($0) }
                if available.isEmpty {
                    logger.error("🔀ROUTE-CONTENT all entries returned empty, giving up")
                    throw LLMError.providerError(message: "没有可继续尝试的模型，未收到有效回复。")
                }
            } else {
                throw LLMError.providerError(message: "没有可继续尝试的模型，未收到有效回复。")
            }

            // Clear the incomplete in-flight tail before trying the next entry.
            // [T-ios-stream-retry-text-disappear] Bound the clear to the
            // uncommitted tail (>= committedBlockCount) so text/tool blocks
            // already committed+persisted by earlier rounds of this loop stay on
            // screen — the old unbounded removeAll wiped them from the UI on a
            // mid-stream fallback even though they were still in the DB.
            await MainActor.run {
                guard msgIdx < self.messages.count else { return }
                AIChatViewModel.clearUncommittedStreamTail(self.messages[msgIdx], committedBlockCount: self.committedBlockCount)
            }

            // Throw a fallbackable error so streamWithGroupFallback skips the
            // current entry and picks the next one.
            // We catch it immediately in the next loop iteration.
            // But wait — streamWithGroupFallback creates its own triedEntries...
            // We need to make the current entry "fail" from streamWithGroupFallback's
            // perspective. The simplest way: temporarily disable the entry? No.
            // Better: just call streamWithGroupFallback again — it starts fresh with
            // triedEntries = {activeEntryId}. If the activeEntryId hasn't changed,
            // it will try the same entry again.
            //
            // Fix: update activeEntryId to force streamWithGroupFallback to start
            // from a different entry. We do this by finding the next available entry
            // ourselves and updating the binding.
            if let gid = activeGroupId, let currentEid = activeEntryId,
               let group = ProviderConfigStore.shared.group(for: gid) {
                let nextEid = ModelGroupRouter.nextFallback(
                    group: group, currentEntryId: currentEid, store: ProviderConfigStore.shared
                )
                if let nextEid, !emptyResponseEntries.contains(nextEid),
                   let nextEntry = ProviderConfigStore.shared.entry(for: nextEid) {
                    try checkTurnRetry(turnRun)
                    nextProvider = await makeAgentProvider(for: nextEntry)
                    try checkTurnRetry(turnRun)
                    let oldPrefix = baseSystemPrompt + Self.modelPromptFragments(nextModel)
                    nextModel = nextEntry.model
                    if let previous = nextPrompt, previous.hasPrefix(oldPrefix) {
                        nextPrompt = baseSystemPrompt + Self.modelPromptFragments(nextModel)
                            + String(previous.dropFirst(oldPrefix.count))
                    }
                    let retryLevel = sessionId.flatMap { ProviderConfigStore.shared.inferenceConfig(for: $0)?.thinkingLevel } ?? .off
                    nextInputTokens = fallbackInputEstimate(provider: nextProvider, model: nextModel,
                        history: Self.limitedMessages(messages, entryId: nextEid), prompt: nextPrompt,
                        tools: tools, level: min(retryLevel, nextEntry.effectiveMaxThinkingLevel))
                    logger.info("🔀ROUTE-CONTENT manually advancing: \(currentEid) → \(nextEid)")
                    noteRetry(turnRun, kind: .modelSwitch, reason: "模型未返回内容，尝试组内下一个模型",
                              entry: currentEid, to: nextEid)
                    activeEntryId = nextEid
                    // [T-ios-switch-model-fallback-clobber] A pending user switch owns
                    // the binding; this path has the widest window (the whole empty
                    // stream was consumed before it runs).
                    if let sid = sessionId, !pendingModelSwitch {
                        let binding = SessionModelBinding(
                            sessionId: sid,
                            primarySource: .group(groupId: gid, resolvedEntryId: nextEid),
                            subModelSource: ProviderConfigStore.shared.binding(for: sid)?.subModelSource
                        )
                        try checkTurnRetry(turnRun)
                        ProviderConfigStore.shared.setBinding(binding, for: sid)
                        turnExpectedBinding = binding
                    }
                } else {
                    logger.error("🔀ROUTE-CONTENT no more untried entries")
                    throw LLMError.providerError(message: "备用模型均未返回有效回复，已停止重试。")
                }
            } else {
                throw LLMError.providerError(message: "备用模型已不可用，未收到有效回复。")
            }
        }
    }

}


struct RetryLogEvent: Identifiable, Equatable {
    enum Kind: Equatable {
        /// A countdown before re-sending a request that failed to open.
        case autoRetry
        /// The stream broke off mid-reply; the turn is re-requested.
        case streamInterrupted
        /// The model group switched to another member.
        case modelSwitch
        /// An empty reply after a tool result; re-asked once with a reminder.
        case emptyResponse
    }
    enum Outcome: Equatable {
        case pending, succeeded, failed
        /// The run ended (stopped, or failed elsewhere) before this resolved.
        case unfinished
    }

    let id = UUID()
    let time = Date()
    let kind: Kind
    var attempt: Int? = nil
    var maxAttempts: Int? = nil
    var delaySeconds: Int? = nil
    var reason: String
    var model: String
    var switchedTo: String? = nil
    var outcome: Outcome = .pending
}

/// The VM owns only the active run. An already-open sheet keeps its original
/// run alive, never another turn (or another chat using the same model).
@MainActor final class ChatRetryTrace: ObservableObject, Identifiable {
    let id = UUID()
    @Published private(set) var events: [RetryLogEvent] = []
    @Published private(set) var ended = false

    func append(_ event: RetryLogEvent) {
        guard !ended else { return }
        resolve(.failed)
        events.append(event)
    }
    func resolve(_ outcome: RetryLogEvent.Outcome) {
        guard !ended, let i = events.indices.last, events[i].outcome == .pending else { return }
        events[i].outcome = outcome
    }
    func finish(cancelled: Bool) {
        resolve(cancelled ? .unfinished : .failed)
        ended = true
    }
}

extension AIChatViewModel {
    private func retryDisplayName(_ entryId: String?) -> String {
        guard let entryId, let entry = ProviderConfigStore.shared.entry(for: entryId) else {
            return AppLocalized("Unknown model")
        }
        let name = ProviderConfigStore.shared.instance(for: entry.providerInstanceId)?.label ?? entry.model.provider
        return "\(entry.model.displayName) (\(name))"
    }
    // The reason is a local category or a numeric status only. In particular,
    // never copy a URL, raw error response, prompt or headers to this sheet.
    func noteRetry(_ run: ProviderTurnRun, kind: RetryLogEvent.Kind, reason: String,
                   entry: String?, to: String? = nil, attempt: Int? = nil,
                   limit: Int? = nil, delay: Int? = nil) {
        guard !Task.isCancelled, run.ownsTurn(), let trace = retryTrace, !trace.ended else { return }
        trace.append(RetryLogEvent(kind: kind, attempt: attempt, maxAttempts: limit,
                                   delaySeconds: delay, reason: reason, model: retryDisplayName(entry),
                                   switchedTo: to.map { retryDisplayName($0) }))
        retryMarkerVisible = true
    }
}
