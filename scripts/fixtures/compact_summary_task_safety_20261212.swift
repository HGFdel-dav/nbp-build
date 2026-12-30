import Foundation

// These stubs provide only app boundaries. Algorithms below are extracted
// verbatim from production; no URLSession, settings, database or model calls.
func AppLocalized(_ text: String) -> String { text }
/* ACTUAL_LLM_ERROR */
/* ACTUAL_FAILURE */
/* ACTUAL_ADMISSION */
/* ACTUAL_BUDGET */
/* ACTUAL_RECOVERY_SCOPE */
struct ProviderTurnLimitRejection: Error {}
struct ModelInfo: Sendable { let id: String; var displayName: String { id } }
struct ModelEntry: Sendable {
    let id: String
    var model: ModelInfo { ModelInfo(id: id) }
    var providerInstanceId: String { "fixture-provider" }
}
struct AgentMessage { let text: String }
struct LLMMessage: Sendable {
    enum Role: Sendable { case user }
    let role: Role; let content: String
}
enum LLMStreamChunk: Sendable {
    case text(String), started, usage
    case finished(stopReason: String?)
}
struct FixtureLogger {
    func info(_ value: String) {}
    func warning(_ value: String) {}
    func error(_ value: String) {}
}
@MainActor final class ChatMessage { var content = "" }
final class CompactLifecycleTrace: @unchecked Sendable {
    func event(_ stage: String, _ fields: [String: String] = [:]) {}
    func cancel(_ origin: String) {}
    func nextSegment() -> Int { 0 }
    static func fingerprint(_ text: String) -> String { "fixture" }
}
enum CompactLifecycle {
    @TaskLocal static var current: CompactLifecycleTrace?
    @TaskLocal static var streamProgress: (@Sendable () async -> Void)?
}
/* ACTUAL_SAFETY */
/* ACTUAL_PROGRESS */

actor Signal {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        isOpen = true
        let pending = waiters; waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }
}
final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    func set() { lock.lock(); value = true; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}
@MainActor final class MockProvider {
    let text: String; let hang: Bool
    let stopReason: String?
    let emitTerminal: Bool
    let terminated = LockedFlag()
    private var continuation: AsyncThrowingStream<LLMStreamChunk, Error>.Continuation?
    init(_ text: String, hang: Bool = false, stopReason: String? = "stop", emitTerminal: Bool = true) {
        self.text = text; self.hang = hang; self.stopReason = stopReason; self.emitTerminal = emitTerminal
    }
    func streamMessage(messages: [LLMMessage], systemPrompt: String,
                       maxTokens: Int, temperature: Double?) async throws -> AsyncThrowingStream<LLMStreamChunk, Error> {
        AsyncThrowingStream { continuation in
            self.continuation = continuation
            let terminated = self.terminated
            continuation.onTermination = { _ in terminated.set() }
            continuation.yield(.started)
            if !text.isEmpty { continuation.yield(.text(text)) }
            if !hang {
                if emitTerminal { continuation.yield(.finished(stopReason: stopReason)) }
                continuation.finish()
            }
        }
    }
}

@MainActor final class StreamHarness {
    var saved: [String] = []
    func consumer(provider: MockProvider, progress: CompactStreamProgress,
                  statusMsg: ChatMessage? = nil) -> Task<String, Error> {
        let compactUserMessage = "fixture-input", systemPrompt = "fixture-system", maxOutputTokens = 8192
/* ACTUAL_CONSUMER_TASK */
        return consumeTask
    }
    func completed(_ consumeTask: Task<String, Error>, progress: CompactStreamProgress,
                   watchdog: Task<Void, Never>) async throws -> String {
        let lifecycle: CompactLifecycleTrace? = nil
/* ACTUAL_SUMMARY_FINAL */
    }
    func commit(_ consumeTask: Task<String, Error>, progress: CompactStreamProgress,
                watchdog: Task<Void, Never>) async throws {
        let text = try await completed(consumeTask, progress: progress, watchdog: watchdog)
        // Persistence boundary spy: only a validated summary reaches here.
        saved.append(text)
    }
}

@MainActor final class CandidateHarness {
    let entries = [ModelEntry(id: "a"), ModelEntry(id: "b"), ModelEntry(id: "c")]
    let logger = FixtureLogger()
    var adopted: [String] = []
    var attempts: [String] = []
    var preflights: [String] = []
    var inputLimit = Int.max
    var handler: @MainActor (String, ModelEntry) async throws -> String = { _, _ in "small-summary" }
    func resolveCurrentEntry() -> ModelEntry? {
        adopted.last.flatMap { id in entries.first(where: { $0.id == id }) } ?? entries.first
    }
    func compactFallbackCandidates(startingAt first: ModelEntry, run: CompactSummaryRunState) -> [ModelEntry] {
        run.usableCandidates(entries, startingAt: first)
    }
    func noteEffectiveEntry(_ id: String) { adopted.append(id) }
    func buildConversationTextForSummary(_ messages: [AgentMessage]) -> String { messages.map(\.text).joined() }
    func generateCompactSummaryOnce(conversationText: String, entry: ModelEntry,
                                    statusMsg: ChatMessage? = nil) async throws -> String {
        preflights.append(entry.id)
        // App context-meter boundary is deterministic. Actual production
        // budget and input validator run here; no mock error classification.
        let window = inputLimit == Int.max ? 128000 : inputLimit
        let ceiling = CompactSummaryBudget.ceiling(window: window, input: conversationText.count, declared: nil)
        try CompactSummaryInputSizeError.validate(outputCeiling: ceiling)
        attempts.append(entry.id)
        return try await handler(conversationText, entry)
    }
/* ACTUAL_CANDIDATE */
/* ACTUAL_SPLITTING */
/* ACTUAL_PREDICATE */
    func summarize(_ text: String, run: CompactSummaryRunState) async throws -> String {
        try await generateCompactSummary(conversationText: text, run: run)
    }
    func split(_ messages: [AgentMessage], run: CompactSummaryRunState) async throws -> String {
        try await generateCompactSummaryWithSplitting(messages: messages, statusMsg: ChatMessage(), run: run)
    }
}

@MainActor @main struct SummaryTaskSafetyFixture {
    static var checks = 0
    static func check(_ value: @autoclosure () -> Bool, _ note: String) {
        precondition(value(), note); checks += 1
    }
    static func idleWatchdog() -> Task<Void, Never> { Task {} }
    static func spinUntil(_ ready: @MainActor () -> Bool) async {
        for _ in 0..<10000 { if ready() { return }; await Task.yield() }
        preconditionFailure("fixture synchronization did not complete")
    }
    static func isTimeout(_ error: Error) -> Bool {
        if case .transientError(_, let status) = error as? LLMError { return status == nil }
        return false
    }
    static func main() async throws {
        // Prove native AsyncThrowingStream can end normally on cancellation.
        for text in ["", "partial"] {
            let ready = Signal()
            let rawStream = AsyncThrowingStream<String, Error> { continuation in
                continuation.yield(text)
            }
            let rawConsumer = Task { @MainActor () -> String in
                var result = ""
                for try await piece in rawStream { result += piece; await ready.open() }
                return result // Intentionally no check: exercise the risky Swift behavior.
            }
            await ready.wait(); rawConsumer.cancel()
            let rawText = try await rawConsumer.value
            check(rawText == text, "Swift cancellation returned normally, including partial text")
            let progress = CompactStreamProgress(overallLimit: 900, stallLimit: 120)
            await progress.recordBreach(.stalled(120))
            let vm = StreamHarness()
            do {
                try await vm.commit(rawConsumer, progress: progress, watchdog: idleWatchdog())
                preconditionFailure("recorded timeout accepted normal cancelled return")
            } catch { check(isTimeout(error), "normal cancellation return is timeout, never empty/success") }
            check(vm.saved.isEmpty, "timeout with zero/partial text never reaches persistence")
        }
        // Actual consumer checks cancellation after a nil end, independently
        // of parent cancellation or a recorded timeout.
        let vm = StreamHarness(), provider = MockProvider("partial", hang: true), status = ChatMessage()
        let progress = CompactStreamProgress(overallLimit: 900, stallLimit: 120)
        let task = vm.consumer(provider: provider, progress: progress, statusMsg: status)
        await spinUntil { status.content.contains("7 chars") }
        task.cancel()
        do { _ = try await task.value; preconditionFailure("actual consumer returned partial after cancel") }
        catch { check(error is CancellationError, "actual consumer throws after cancellation ends iteration") }
        check(provider.terminated.get(), "consumer cancellation forwarded to stream termination")

        // Success before the watchdog's next poll still checks actual time.
        for limits in [(900.0, -1.0), (-1.0, 120.0)] {
            let expired = CompactStreamProgress(overallLimit: limits.0, stallLimit: limits.1)
            let complete = Task<String, Error> { @MainActor () -> String in "partial-before-poll" }
            do { try await vm.commit(complete, progress: expired, watchdog: idleWatchdog()); preconditionFailure("unpolled deadline accepted") }
            catch { check(isTimeout(error), "both idle and overall deadlines checked on success") }
        }
        check(vm.saved.isEmpty, "late normal text never persisted")

        let goodProgress = CompactStreamProgress(overallLimit: 900, stallLimit: 120)
        let good = vm.consumer(provider: MockProvider(" complete "), progress: goodProgress)
        try await vm.commit(good, progress: goodProgress, watchdog: idleWatchdog())
        check(vm.saved == ["complete"], "ordinary complete text is trimmed and saved once")
        let lateRecorded = await goodProgress.recordBreach(.overall(901))
        check(!lateRecorded, "sealed success rejects a late watchdog")
        let finishedAgain = await goodProgress.finish()
        check(finishedAgain == nil, "terminal state stays successful")

        let emptyProgress = CompactStreamProgress(overallLimit: 900, stallLimit: 120)
        let empty = vm.consumer(provider: MockProvider(" \n "), progress: emptyProgress)
        do { try await vm.commit(empty, progress: emptyProgress, watchdog: idleWatchdog()); preconditionFailure("empty accepted") }
        catch { check((error as? CompactSummaryFailure) == .empty, "genuine empty result keeps typed failure") }
        check(vm.saved == ["complete"], "empty result not persisted")

        // Parent Stop wins over a recorded timeout, even if child cooperates
        // by a normal return rather than throwing.
        let parentReady = Signal(), childRelease = Signal()
        let stopProgress = CompactStreamProgress(overallLimit: 900, stallLimit: 120)
        await stopProgress.recordBreach(.overall(900))
        let child = Task<String, Error> { @MainActor () -> String in await childRelease.wait(); return "partial" }
        let parent = Task { @MainActor in
            await parentReady.open()
            try await vm.commit(child, progress: stopProgress, watchdog: idleWatchdog())
        }
        await parentReady.wait(); parent.cancel(); await childRelease.open()
        do { try await parent.value; preconditionFailure("Stop returned success") }
        catch { check(error is CancellationError, "parent Stop wins over timeout on normal child return") }
        check(child.isCancelled, "Stop forwarded to consumer")
        check(vm.saved == ["complete"], "Stop never persists child partial")

        // Actual consumer + parent handler forwards Stop all the way into
        // the hanging stream, with no deadline involved.
        let hangingProvider = MockProvider("partial", hang: true), hangingStatus = ChatMessage()
        let hangingProgress = CompactStreamProgress(overallLimit: 900, stallLimit: 120)
        let hanging = vm.consumer(provider: hangingProvider, progress: hangingProgress, statusMsg: hangingStatus)
        let stop = Task { @MainActor in try await vm.commit(hanging, progress: hangingProgress, watchdog: idleWatchdog()) }
        await spinUntil { hangingStatus.content.contains("7 chars") }; stop.cancel()
        do { try await stop.value; preconditionFailure("hanging Stop returned") }
        catch { check(error is CancellationError, "hanging Stop remains cancellation") }
        check(hangingProvider.terminated.get(), "parent Stop terminates actual stream consumer")

        // Recovery may use a summary-only candidate; manual compaction still
        // adopts its successful fallback. Both scopes must restore TaskLocal.
        do {
            let scope = CandidateHarness()
            scope.handler = { _, entry in
                if entry.id == "a" { throw LLMError.rateLimited }
                return "alternate"
            }
            check(!ProviderTurnRun.isRecoverySummary, "ordinary by default")
            let recovery = try await ProviderTurnRun.$isRecoverySummary.withValue(true) { @MainActor in
                try await scope.summarize("recovery", run: CompactSummaryRunState())
            }
            check(recovery == "alternate" && scope.attempts == ["a", "b"] && scope.adopted.isEmpty,
                  "quota recovery may use summary-only fallback without adoption")
            check(!ProviderTurnRun.isRecoverySummary, "recovery flag restored after fallback success")
            let normal = try await scope.summarize("ordinary", run: CompactSummaryRunState())
            check(normal == "alternate" && scope.attempts == ["a", "b", "a", "b"] && scope.adopted == ["b"],
                  "ordinary fallback remains available")
            let success = CandidateHarness()
            let primary = try await ProviderTurnRun.$isRecoverySummary.withValue(true) { @MainActor in
                try await success.summarize("recovery success", run: CompactSummaryRunState())
            }
            check(primary == "small-summary" && success.attempts == ["a"], "primary recovery succeeds once")
            check(!ProviderTurnRun.isRecoverySummary, "recovery flag restored after success")

            // A structured client admission rejection is not a size signal.
            // Ordinary compaction may try a different summary candidate.
            let admission = CandidateHarness()
            admission.handler = { _, entry in
                if entry.id == "a" { throw ProviderClientAdmissionRejection(message: "not an allowed client") }
                return "admission-fallback-summary"
            }
            let ordinaryAdmission = try await admission.summarize("ordinary admission", run: CompactSummaryRunState())
            check(ordinaryAdmission == "admission-fallback-summary" && admission.attempts == ["a", "b"],
                  "ordinary structured admission denial advances to the next summary candidate")
            check(!CandidateHarness.isSegmentRetryableError(ProviderClientAdmissionRejection(message: "denied")),
                  "structured client admission denial never triggers segment splitting")

            // During task recovery, only the summary may use an alternate
            // candidate; the caller's active task provider is not rebound.
            let recoveryAdmission = CandidateHarness()
            recoveryAdmission.handler = { _, entry in
                if entry.id == "a" { throw ProviderClientAdmissionRejection(message: "not an allowed client") }
                return "recovery-summary"
            }
            let recoveredSummary = try await ProviderTurnRun.$isRecoverySummary.withValue(true) { @MainActor in
                try await recoveryAdmission.summarize("recovery admission", run: CompactSummaryRunState())
            }
            check(recoveredSummary == "recovery-summary" && recoveryAdmission.attempts == ["a", "b"],
                  "recovery admission denial uses one alternate summary candidate")
            check(recoveryAdmission.adopted.isEmpty, "summary-only fallback does not rebind the active task provider")
        }
        try await recoveryCandidates()
        try await candidatesAndSplitting()
        let partials: [(String?, Bool, CompactSummaryFailure)] = [
            (nil, false, .incomplete), (nil, true, .incomplete),
            ("length", true, .outputLimit), ("max_tokens", true, .outputLimit),
            ("refusal", true, .refused), ("tool_calls", true, .incomplete)
        ]
        for (reason, emit, failure) in partials {
            let target = StreamHarness()
            let progress = CompactStreamProgress(overallLimit: 900, stallLimit: 120)
            let consumer = target.consumer(provider: MockProvider("partial", stopReason: reason, emitTerminal: emit), progress: progress)
            do { try await target.commit(consumer, progress: progress, watchdog: idleWatchdog()); preconditionFailure("partial accepted") }
            catch { check((error as? CompactSummaryFailure) == failure, "terminal failure precise") }
            check(target.saved.isEmpty, "partial/refused/truncated summary never persisted")
        }
        print("NATIVE PASS: \(checks) summary cancellation/deadline/isolation/splitting checks; no model/device/network")
    }
    static func recoveryCandidates() async throws {
        let failures: [Error] = [LLMError.providerError(message: "stream failed"),
            CompactSummaryFailure.empty, CompactSummaryFailure.incomplete,
            CompactSummaryFailure.outputLimit, CompactSummaryFailure.invalidResponse]
        for failure in failures {
            let vm = CandidateHarness()
            vm.handler = { _, entry in
                if entry.id == "a" { throw failure }
                return "complete-summary"
            }
            let summary = try await ProviderTurnRun.$isRecoverySummary.withValue(true) { @MainActor in
                try await vm.summarize("history", run: CompactSummaryRunState())
            }
            check(summary == "complete-summary" && vm.attempts == ["a", "b"], "failed summary uses next allowed candidate")
            check(vm.adopted.isEmpty && !ProviderTurnRun.isRecoverySummary, "fallback never adopts or leaks recovery scope")
        }
        let failed = CandidateHarness()
        failed.handler = { _, _ in throw CompactSummaryFailure.incomplete }
        do {
            _ = try await ProviderTurnRun.$isRecoverySummary.withValue(true) { @MainActor in
                try await failed.summarize("history", run: CompactSummaryRunState())
            }
            preconditionFailure("all failed candidates returned a summary")
        } catch { check((error as? CompactSummaryFailure) == .incomplete, "last real summary failure retained") }
        check(failed.attempts == ["a", "b", "c"] && failed.adopted.isEmpty, "all-failed summary has one bounded candidate pass")
        check(!ProviderTurnRun.isRecoverySummary, "TaskLocal restores after all candidates fail")
        let terminalFailures: [Error] = [CompactSummaryFailure.refused, LLMError.networkError(underlying: URLError(.notConnectedToInternet)), LLMError.cancelled]
        for failure in terminalFailures {
            let vm = CandidateHarness(); vm.handler = { _, _ in throw failure }
            do {
                _ = try await ProviderTurnRun.$isRecoverySummary.withValue(true) { @MainActor in
                    try await vm.summarize("history", run: CompactSummaryRunState())
                }
                preconditionFailure("terminal summary failure returned")
            } catch { check(vm.attempts == ["a"] && vm.adopted.isEmpty, "refusal/offline/stop never tries another summary") }
        }
        let cancelled = CandidateHarness(), started = Signal(), release = Signal()
        cancelled.handler = { _, _ in
            await started.open(); await release.wait()
            return "late-summary"
        }
        let task = Task { @MainActor in
            try await ProviderTurnRun.$isRecoverySummary.withValue(true) { @MainActor in
                try await cancelled.summarize("history", run: CompactSummaryRunState())
            }
        }
        await started.wait(); task.cancel(); await release.open()
        do { _ = try await task.value; preconditionFailure("late cancelled summary accepted") }
        catch { check(error is CancellationError, "cancel wins over a late completed summary") }
        check(cancelled.attempts == ["a"] && cancelled.adopted.isEmpty && !ProviderTurnRun.isRecoverySummary,
              "cancelled success neither switches, advances nor leaks scope")
    }

    static func candidatesAndSplitting() async throws {
        let a = CandidateHarness(), b = CandidateHarness()
        let runA = CompactSummaryRunState(), runB = CompactSummaryRunState()
        let waitingA = Signal(), releaseA = Signal()
        a.handler = { _, entry in
            if entry.id == "a" { throw LLMError.rateLimited }
            if entry.id == "b" {
                await waitingA.open(); await releaseA.wait()
                throw LLMError.rateLimited
            }
            return "A-summary"
        }
        let taskA = Task { @MainActor in try await a.summarize("a-input", run: runA) }
        await waitingA.wait() // A has burned a and is suspended inside b.
        let beforeB = runA.usableCandidates(a.entries, startingAt: a.entries[0]).map(\.id)
        check(beforeB == ["b", "c"], "A failure survives across its provider await")
        b.handler = { _, entry in
            if entry.id == "a" { throw LLMError.rateLimited }
            return "B-summary"
        }
        let freshB = runB.usableCandidates(b.entries, startingAt: b.entries[0]).map(\.id)
        check(freshB == ["a", "b", "c"], "starting B never inherits A failures")
        let summaryB = try await b.summarize("b-input", run: runB)
        check(summaryB == "B-summary" && b.attempts == ["a", "b"], "B walks its own original candidate order")
        let afterB = runA.usableCandidates(a.entries, startingAt: a.entries[0]).map(\.id)
        check(afterB == ["b", "c"], "starting B does not reset A's failure list")
        await releaseA.open()
        let summaryA = try await taskA.value
        check(summaryA == "A-summary" && a.attempts == ["a", "b", "c"], "A resumes in its original loop")
        let stillB = runB.usableCandidates(b.entries, startingAt: b.entries[0]).map(\.id)
        check(stillB == ["b", "c"], "A's later b failure cannot poison B")
        _ = try await b.summarize("b-next-segment", run: runB)
        check(b.attempts == ["a", "b", "b"], "B next segment keeps its still-available b")
        let fresh = CompactSummaryRunState()
        let freshIDs = fresh.usableCandidates(a.entries, startingAt: a.entries[0]).map(\.id)
        check(freshIDs == ["a", "b", "c"], "new invocation starts fresh without reset")

        let size = CandidateHarness(), sizeRun = CompactSummaryRunState()
        size.inputLimit = 2048
        size.handler = { _, entry in
            if entry.id == "a" { throw LLMError.rateLimited }
            return "rolling-summary"
        }
        let oversized = (0..<8).map { _ in AgentMessage(text: String(repeating: "x", count: 300)) }
        let summary = try await size.split(oversized, run: sizeRun)
        check(summary == "rolling-summary", "bounded splitting can succeed after local input-size failure")
        check(Array(size.preflights.prefix(4)) == ["a", "a", "a", "b"], "size does not walk/burn candidates before smaller leaf")
        check(size.attempts.first == "a" && size.attempts.dropFirst().allSatisfy { $0 == "b" }, "smaller segment still tries b after a quota failure")
        let sizeIDs = sizeRun.usableCandidates(size.entries, startingAt: size.entries[0]).map(\.id)
        check(sizeIDs == ["b", "c"], "only real a quota failure burns an entry")
        check(size.adopted == ["b"], "fallback success still adopts the effective entry")
        check(CandidateHarness.isSegmentRetryableError(CompactSummaryInputSizeError()), "local size error remains splittable")
        check(!CandidateHarness.isSegmentRetryableError(LLMError.transientError(message: "deadline")), "local timeout still never splits")

        let offline = CandidateHarness(), offlineRun = CompactSummaryRunState()
        offline.handler = { _, _ in throw LLMError.networkError(underlying: URLError(.networkConnectionLost)) }
        do { _ = try await offline.split(oversized, run: offlineRun); preconditionFailure("offline succeeded") }
        catch { check((error as? LLMError)?.isNetworkError == true, "network error preserved") }
        check(offline.attempts == ["a"], "ordinary network errors never switch candidates or split")
        let allFailed = CompactSummaryRunState()
        for entry in a.entries { allFailed.recordFailure(entry.id) }
        check(allFailed.usableCandidates(a.entries, startingAt: a.entries[0]).map(\.id) == ["a"], "all-failed primary error behavior preserved")
    }
}
