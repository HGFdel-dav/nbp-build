// Generated harness imports real product gate/number parser/budget/fingerprint.
// I/O, progress/run ownership and LLM DTOs below are portable boundaries only.
import Foundation
import CryptoKit
import CoreFoundation
struct LLMUsage: Sendable { }
struct ReasoningEcho: Sendable { }
func AppLocalized(_ text: String) -> String { text }
struct AppLogger { init(category: String) { }; func info(_ text: String) { } }
final class CompactLifecycleTrace: @unchecked Sendable {
    private let lock = NSLock()
    private var sources = [String]()
    func cancel(_ text: String) { lock.lock(); defer { lock.unlock() }; sources.append(text) }
    func cancellations() -> [String] { lock.lock(); defer { lock.unlock() }; return sources }
    static func fingerprint(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }
}
final class ProviderTurnRun: @unchecked Sendable {
    @TaskLocal static var current: ProviderTurnRun?
    let usesContinuation = true
    func compactionTime() -> TimeInterval { 0 }
    func isRewritingStream() -> Bool { false }
    func hasSpentRecovery() -> Bool { false }
    let trace = CompactLifecycleTrace()
    func lifecycle() -> CompactLifecycleTrace? { trace }
    func noteStreamEvent() { }
}
/* PRODUCT_DECLARATIONS */
final class NativeCause: Error, @unchecked Sendable { }
func deferred(_ source: AsyncThrowingStream<AgentStreamEvent, Error>) -> AsyncThrowingStream<AgentStreamEvent, Error> {
    AsyncThrowingStream { output in
        let worker = Task {
            do { for try await event in source { output.yield(event) }; output.finish() }
            catch { output.finish(throwing: error) }
        }
        output.onTermination = { _ in worker.cancel() }
    }
}
@MainActor @main struct CapacityGateNativeTests {
    static var assertions = 0
    static func check(_ value: Bool, _ label: String) {
        assertions += 1
        precondition(value, label)
    }
    static func main() async throws {
        let safe = "capacity refusal"
        let cap = ProviderContextCapacityRejection.parse(status: 400,
            body: #"{"error":{"code":"context_length_exceeded","message":"maximum context length is 320k tokens; model_auto_compact_token_limit=300000; requested 350001 tokens"}}"#,
            safeMessage: safe)
        check(cap?.limitTokens == 320000, "upper bound vs tutorial/request")
        let screenshotBody = #"{"error":{"type":"invalid_request_error","message":"本会话上下文已超过 32 万 token（单个会话上限），请输入 /compact 压缩后继续，或 /new 开新会话。想自动压缩：在 ~/.codex/config.toml 最上面加一行 model_auto_compact_token_limit = 300000，重启 Codex。教程：https://openminds.one/guide/ | Your input exceeds the context window of this model (320k-token limit per conversation): run /compact, or /new to start a new one. Guide: https://openminds.one/guide/"}}"#
        let screenshotCapacity = ProviderContextCapacityRejection.parse(status: 400, body: screenshotBody, safeMessage: safe)
        check(screenshotCapacity?.limitTokens == 320000 && screenshotCapacity?.message == safe, "screenshot generic 400 learns only the explicit context bound")
        check(ProviderContextCapacityRejection.matches(status: 400, body: screenshotBody), "generic invalid_request_error capacity wording recognized")
        let chineseOnly = #"{"error":{"type":"invalid_request_error","message":"本会话上下文已超过 32 万 token（单个会话上限）。"}}"#
        check(ProviderContextCapacityRejection.parse(status: 400, body: chineseOnly, safeMessage: safe)?.limitTokens == 320000, "Chinese context refusal with explicit bound")
        let noBound = #"{"error":{"type":"invalid_request_error","message":"Your input exceeds the context window of this model, but no numeric limit is stated."}}"#
        check(!ProviderContextCapacityRejection.matches(status: 400, body: noBound), "generic context phrase without explicit numeric limit stays terminal")
        let ordinary = #"{"error":{"type":"invalid_request_error","message":"Invalid parameter: temperature must be between 0 and 1."}}"#
        check(!ProviderContextCapacityRejection.matches(status: 400, body: ordinary), "ordinary invalid_request_error stays terminal")
        check(!ProviderContextCapacityRejection.matches(status: 429, body: screenshotBody), "capacity wording on rate limit stays terminal")
        let outputBound = #"{"error":{"type":"invalid_request_error","message":"Your input exceeds the context window; maximum output tokens is 320k."}}"#
        check(!ProviderContextCapacityRejection.matches(status: 400, body: outputBound), "output limit is not context capacity")
        let conflictingCode = #"{"error":{"code":"rate_limit_exceeded","type":"invalid_request_error","message":"Your input exceeds the context window of this model (320k-token limit per conversation)."}}"#
        check(!ProviderContextCapacityRejection.matches(status: 400, body: conflictingCode), "specific non-capacity code overrides generic type")
        check(ProviderCapacityNumbers.requested(in: "requested 350001 tokens; max 320000 tokens") == 350001, "own input phrase")
        check(ProviderCapacityNumbers.requested(in: "model_auto_compact_token_limit=300000; request_id=900000; 1118668 bytes") == nil, "no arbitrary numbers")
        check(ProviderCapacityNumbers.limit(in: "单会话token上限32万；教程model_auto_compact_token_limit=300000") == 320000, "Chinese bound")
        check(ProviderCapacityNumbers.limit(in: "maximum context length is 270000 tokens; maximum context length is 400000 tokens") == nil, "conflicting bounds")
        check(ProviderCapacityNumbers.limit(error: ["limit": 1118668, "unit": "bytes"]) == nil, "bytes")
        check(ProviderContextCapacityRejection.parse(status: 400, body: #"{"error":{"code":"context_window_exceeded","message":"too long"}}"#, safeMessage: safe)?.limitTokens == nil, "symbolic without number")
        check(ProviderContextCapacityRejection.parse(status: 502, body: #"{"error":{"code":"context_length_exceeded"}}"#, safeMessage: safe) == nil, "502 is not capacity")
        for depth in 0...3 {
            let original = NativeCause()
            var source = AsyncThrowingStream<AgentStreamEvent, Error> { $0.finish(throwing: original) }
            for _ in 0..<depth { source = deferred(source) }
            do { _ = try await ProviderTurnOpenGate.prime(source); check(false, "must throw before returning") }
            catch { check((error as? NativeCause) === original, "real cause identity through deferred wrappers") }
        }
        let events: [AgentStreamEvent] = [.textDelta("a"), .thinkingDelta("b"), .usage(LLMUsage()),
            .contentBlockStart(.toolUse(id: "new-call", name: "tool")), .responseModel("model")]
        for event in events {
            let original = NativeCause()
            let upstream = AsyncThrowingStream<AgentStreamEvent, Error> { output in
                output.yield(event); output.finish(throwing: original)
            }
            let opened = try await ProviderTurnOpenGate.prime(deferred(upstream))
            var received = 0
            do { for try await _ in opened { received += 1 }; check(false, "post-event error stays in stream") }
            catch { check((error as? NativeCause) === original && received == 1, "buffer first; never promote post-event error") }
        }
        let empty = try await ProviderTurnOpenGate.prime(AsyncThrowingStream { $0.finish() })
        var emptyCount = 0
        for try await _ in empty { emptyCount += 1 }
        check(emptyCount == 0, "empty EOF finite")
        let timeoutRun = ProviderTurnRun()
        do {
            _ = try await ProviderTurnRun.$current.withValue(timeoutRun) {
                try await ProviderTurnOpenGate.prime(AsyncThrowingStream { _ in }, firstOutputTimeout: 0.03, summaryTimeout: 1)
            }
            check(false, "silent upstream must not hang")
        } catch {
            check(error is LLMError, "timeout is not capacity")
            check(timeoutRun.trace.cancellations() == ["first_output_timeout"], "timeout recorded before waiter resumes")
        }
        let finished = ProviderTurnOpenGate(), untouched = CompactLifecycleTrace()
        check(finished.finish(), "upstream finished first")
        check(!finished.finishTimeout(NativeCause(), trace: untouched, summaryExpired: true) && untouched.cancellations().isEmpty, "losing timeout never writes attribution")
        let cancelled = Task { try await ProviderTurnOpenGate.prime(AsyncThrowingStream { _ in }, firstOutputTimeout: 2) }
        cancelled.cancel()
        do { _ = try await cancelled.value; check(false, "Stop before open") }
        catch { check(error is CancellationError, "Stop wins") }
        let budget = ProviderTurnTaskBudget()
        budget.recordTurns(199); budget.recordTurns(4)
        check(budget.turns == 199, "handoff preserves cumulative turns")
        check(budget.takeRecovery() && !budget.takeRecovery(), "one shared recovery")
        check(budget.takeHandoff() && !budget.takeHandoff(), "one shared handoff")
        check(budget.takeTransientRetry() == 1 && budget.takeTransientRetry() == 2 && budget.takeTransientRetry() == nil, "two task-wide transient retries")
        check(budget.takeEntryRepair() && !budget.takeEntryRepair(), "one automatic summary repair")
        check(ProviderRequestFailure.mayRetryBeforeFirstEvent(NSError(domain: NSURLErrorDomain, code: -1017)), "pre-event transport -1017")
        check(ProviderRequestFailure.mayRetryBeforeFirstEvent(LLMError.transientError(message: "busy", statusCode: 502)), "pre-event 502")
        check(!ProviderRequestFailure.mayRetryBeforeFirstEvent(LLMError.providerError(message: "code 2")), "unknown provider code 2 is not retry authorization")
        // A diagnostic may see the underlying cause. A sender must still see
        // the envelope and may not retry even an otherwise retryable error.
        let wrappedBusy = ProviderChatAPINoReplayFailure(underlying: LLMError.transientError(message: "busy", statusCode: 502))
        check(ProviderRequestFailure.kind(wrappedBusy) == "http_5xx", "wrapped 502 keeps classification")
        check(!ProviderRequestFailure.mayRetryBeforeFirstEvent(wrappedBusy), "wrapped 502 cannot replay")
        let wrappedRate = ProviderChatAPINoReplayFailure(underlying: LLMError.rateLimited)
        check(ProviderRequestFailure.kind(wrappedRate) == "rate_limit", "wrapped 429 keeps classification")
        check(!ProviderRequestFailure.mayRetryBeforeFirstEvent(wrappedRate), "wrapped 429 cannot replay")
        let cause = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        let transport = ProviderChatAPINoReplayFailure(underlying: LLMError.networkError(underlying: cause))
        check(ProviderRequestFailure.underlying(transport) === cause, "preserve original transport error")
        check(!ProviderRequestFailure.mayRetryBeforeFirstEvent(transport), "wrapped timeout cannot replay")
        let first = AgentMessage(role: .user, parts: [.text("task")], dbMessageId: "u")
        let second = AgentMessage(role: .assistant, parts: [.toolUse(id: "c", name: "shell", input: ["a": 1, "b": 2])], dbMessageId: "a")
        let result = AgentMessage(role: .user, parts: [.toolResult(id: "c", name: "shell", content: "done", isError: false)], dbMessageId: "r")
        let history = [first, second, result]
        let fingerprint = ProviderTaskHistoryFingerprint.make(history[...])
        var changed = history; changed[2].parts = [.toolResult(id: "c", name: "shell", content: "CHANGED", isError: false)]
        check(fingerprint != nil && fingerprint != ProviderTaskHistoryFingerprint.make(changed[...]), "IDs alone do not verify tool results")
        changed = history; changed[1].parts = [.toolUse(id: "c", name: "shell", input: ["b": 2, "a": 1])]
        check(fingerprint == ProviderTaskHistoryFingerprint.make(changed[...]), "canonical tool argument JSON")
        changed[0].dbMessageId = nil
        check(ProviderTaskHistoryFingerprint.make(changed[...]) == nil, "unpersisted task fails closed")
        print("CAPACITY_GATE_NATIVE_PASS assertions=\(assertions)")
    }
}
