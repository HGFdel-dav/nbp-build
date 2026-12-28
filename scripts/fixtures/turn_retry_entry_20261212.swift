// Offline Swift 5/6. ACTUAL fragments are inserted verbatim by the runner.
// Fake provider records opens; it never implements ownership or retry logic.
// No URLSession, persistence, models, devices or real countdowns (delays: [0]).
import Foundation

struct AgentMessage: Sendable, Equatable {
    enum Role: Sendable { case user, assistant }
    var role: Role = .user
    var text = "fixture task"
}
struct AgentToolDefinition: Sendable {}
enum AgentStreamEvent: Sendable, Equatable { case textDelta(String) }
enum ThinkingLevel: Int, Comparable, Sendable {
    case off, low, high
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}
struct FixtureModel: Sendable { var id = "fixture-model" }
struct FixtureEntry: Sendable {
    let id: String
    let effectiveMaxThinkingLevel: ThinkingLevel
}
struct FixtureInference: Sendable { var thinkingLevel: ThinkingLevel = .high }
enum LLMError: Error, Sendable {
    case networkError, terminal
    var isRetryable: Bool { if case .networkError = self { return true }; return false }
    var isNetworkError: Bool { isRetryable }
    var httpStatusCode: Int? { nil }
}
func AppLocalized(_ text: String) -> String { text }
struct AppLogger: Sendable {
    func info(_ message: String) {}
}
let logger = AppLogger()
func AppLocalizedFormat(_ format: String, _ values: String...) -> String { format }

// Trace is an inert reporting sink only. Budget, stream state and TaskLocal
// storage below are the complete production declarations, never fake methods.
final class CompactLifecycleTrace: @unchecked Sendable {
    func event(_ stage: String, _ fields: [String: String] = [:]) {}
}
/* ACTUAL_REJECTION */
/* ACTUAL_REQUEST */
/* ACTUAL_TASK_BUDGET */
/* ACTUAL_RUN */

@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var bindings: [String: String] = [:]
    var entries: [String: FixtureEntry] = [:]
    func binding(for session: String) -> String? { bindings[session] }
    func entry(for id: String) -> FixtureEntry? { entries[id] }
    func inferenceConfig(for session: String) -> FixtureInference? { FixtureInference() }
    func reset() {
        bindings = ["session": "original-binding"]
        entries = ["resolved": FixtureEntry(id: "resolved", effectiveMaxThinkingLevel: .high),
                   "retry": FixtureEntry(id: "retry", effectiveMaxThinkingLevel: .low)]
    }
}
struct FixturePath: Sendable {
    let generation: UInt64 = 1
    let kind = "offline-fixture"
    let satisfied = true
}
@MainActor final class NetworkMonitor {
    static let shared = NetworkMonitor()
    func pathSnapshot() -> FixturePath { FixturePath() }
}
@MainActor enum NetworkLineHealth {
    static var failures = 0
    static func noteFailure(scope: String, network: String) { failures += 1 }
    static func alternativeNetwork(for scope: String, current: String) -> String? { nil }
}
@MainActor final class ChatMessage {
    var onClear: (() -> Void)?
    var error: String? {
        didSet { if error == nil, oldValue != nil { onClear?() } }
    }
}
@MainActor protocol AgentProvider: AnyObject {
    var name: String { get }
    var model: FixtureModel { get }
    func streamAgentMessage(messages: [AgentMessage], systemPrompt: String?,
        tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel)
        async throws -> AsyncThrowingStream<AgentStreamEvent, Error>
}
struct OpenRecord {
    let run: ProviderTurnRun
    let spent: Bool
    let rewriting: Bool
    let traceCleared: Bool
    let thinking: ThinkingLevel
    let messages: [AgentMessage]
    let prompt: String?
    let tokens: Int
    let tools: Int
}
enum Plan: Sendable {
    case success, network, typed(ProviderTurnLimitRejection.Stop), terminal
}
@MainActor final class FakeProvider: AgentProvider {
    let name = "fixture-provider"
    let model = FixtureModel()
    var plans: [Plan]
    var opens: [OpenRecord] = []
    var onOpen: ((ProviderTurnRun, Int) -> Void)?
    init(_ plans: [Plan]) { self.plans = plans }
    func streamAgentMessage(messages: [AgentMessage], systemPrompt: String?,
        tools: [AgentToolDefinition], maxTokens: Int, thinkingLevel: ThinkingLevel)
        async throws -> AsyncThrowingStream<AgentStreamEvent, Error> {
        guard let run = ProviderTurnRun.current else {
            preconditionFailure("real entry did not bind TaskLocal run at provider open")
        }
        opens.append(OpenRecord(run: run, spent: run.hasSpentRecovery(),
            rewriting: run.isRewritingStream(), traceCleared: run.lifecycle() == nil,
            thinking: thinkingLevel, messages: messages, prompt: systemPrompt,
            tokens: maxTokens, tools: tools.count))
        onOpen?(run, opens.count)
        precondition(!plans.isEmpty, "unexpected extra provider open")
        switch plans.removeFirst() {
        case .network: throw LLMError.networkError
        case .typed(let stop): throw ProviderTurnLimitRejection(limit: 100).stopped(stop)
        case .terminal: throw LLMError.terminal
        case .success:
            return AsyncThrowingStream { output in
                output.yield(.textDelta("offline answer")); output.finish()
            }
        }
    }
}

@MainActor final class AIChatViewModel {
    static let retryDelays = [0]
    var activeTurnRecoveryRun: ProviderTurnRun?
    var sessionId: String? = "session"
    var userDidCancel = false
    var isProcessing = true
    var pendingModelSwitch = false
    var turnExpectedBinding: String? = "original-binding"
    // Presentation sink for the unchanged, extracted production wait path.
    enum RetryKind { case autoRetry }
    var retryMarkerVisible = false
    var seenAttempts: [Int] = []
    func noteRetry(_ run: ProviderTurnRun, kind: RetryKind, reason: String,
                   entry: String?, attempt: Int, limit: Int, delay: Int) {
        seenAttempts.append(attempt)
    }
    var autoRetryAttempt = 0
    var autoRetryIsNetwork = false
    var autoRetryNetworkHint = ""
    var autoRetryCountdown = 0
    static var onLimit: (() -> Void)?
    static var limitedEntryIds: [String?] = []
    static var observedScopes: [String] = []
    func resolveCurrentEntry() -> FixtureEntry? { ProviderConfigStore.shared.entry(for: "resolved") }
    static func limitedMessages(_ messages: [AgentMessage], entryId: String?) -> [AgentMessage] {
        limitedEntryIds.append(entryId)
        let callback = onLimit; onLimit = nil; callback?()
        return messages
    }
    static func networkObservedStream(_ source: AsyncThrowingStream<AgentStreamEvent, Error>,
        scope: String, generation: UInt64, network: String)
        -> AsyncThrowingStream<AgentStreamEvent, Error> {
        observedScopes.append(scope)
        return source
    }
    /* ACTUAL_OWNER */
    /* ACTUAL_RETRY_CHECK */
    /* ACTUAL_ENTRY */
}

@MainActor @main struct TurnRetryEntryFixture {
    static var assertions = 0
    static var scenarios = 0
    static func check(_ condition: @autoclosure () -> Bool, _ label: String) {
        precondition(condition(), label); assertions += 1
    }
    static func passed(_ label: String) {
        scenarios += 1; print("CASE PASS: " + label)
    }
    static func run() -> ProviderTurnRun {
        ProviderTurnRun(session: "session", usesContinuation: true,
            enabled: { true }, compact: { _ in
                preconditionFailure("entry fixture must never request a summary")
            })
    }
    static func setup(_ plans: [Plan]) -> (AIChatViewModel, ProviderTurnRun, FakeProvider, ChatMessage) {
        ProviderConfigStore.shared.reset()
        NetworkLineHealth.failures = 0
        AIChatViewModel.onLimit = nil
        AIChatViewModel.limitedEntryIds = []
        AIChatViewModel.observedScopes = []
        let vm = AIChatViewModel(), owner = run()
        vm.activeTurnRecoveryRun = owner
        return (vm, owner, FakeProvider(plans), ChatMessage())
    }
    static func open(_ vm: AIChatViewModel, _ owner: ProviderTurnRun,
        _ provider: FakeProvider, _ message: ChatMessage, entry: String? = "retry") async -> Error? {
        do {
            let stream = try await vm.streamWithAutoRetry(turnRun: owner, provider: provider,
                messages: [AgentMessage()], systemPrompt: "offline system", tools: [AgentToolDefinition()],
                maxTokens: 321, chatMessage: message, delays: [0], networkEntryId: entry)
            var events: [AgentStreamEvent] = []
            for try await event in stream { events.append(event) }
            check(events == [.textDelta("offline answer")], "returned stream drained unchanged")
            return nil
        } catch { return error }
    }
    enum Invalidation: String, CaseIterable {
        case stopped, idle, sessionChanged, ownerChanged, pendingSwitch, bindingChanged
        @MainActor func apply(_ vm: AIChatViewModel) {
            switch self {
            case .stopped: vm.userDidCancel = true
            case .idle: vm.isProcessing = false
            case .sessionChanged: vm.sessionId = "different-session"
            case .ownerChanged: vm.activeTurnRecoveryRun = TurnRetryEntryFixture.run()
            case .pendingSwitch: vm.pendingModelSwitch = true
            case .bindingChanged: ProviderConfigStore.shared.bindings["session"] = "new-model"
            }
        }
    }
    static func main() async {
        do {
            let (vm, owner, provider, message) = setup([.success])
            owner.markRewritingStream(); owner.installTrace(CompactLifecycleTrace())
            let ambient = run()
            let error = await ProviderTurnRun.$current.withValue(ambient) {
                let result = await open(vm, owner, provider, message)
                check(ProviderTurnRun.current === ambient, "outer TaskLocal restored")
                return result
            }
            check(error == nil && provider.opens.count == 1, "ordinary entry opens once")
            let record = provider.opens[0]
            check(record.run === owner && record.run !== ambient, "provider observes exact caller run")
            check(!record.spent && !record.rewriting && record.traceCleared, "real beginStream resets stream state only")
            check(record.thinking == .low, "clamp uses retry entry, not resolved entry")
            check(record.messages == [AgentMessage()] && record.prompt == "offline system"
                && record.tokens == 321 && record.tools == 1, "request inputs retained")
            check(AIChatViewModel.limitedEntryIds == ["retry"], "limit follows retry entry")
            check(AIChatViewModel.observedScopes == ["retry|fixture-model"], "observer receives retry scope")
            check(ProviderTurnRun.current == nil, "no TaskLocal leak")
            passed("ordinary open identity, arguments, thinking clamp and TaskLocal restoration")
        }
        do {
            let (vm, owner, provider, message) = setup([.success])
            let error = await open(vm, owner, provider, message, entry: nil)
            check(error == nil && provider.opens[0].thinking == .high, "nil override resolves current entry")
            check(AIChatViewModel.limitedEntryIds == ["resolved"], "resolved limit entry")
            passed("default entry resolution")
        }
        do {
            let (vm, owner, provider, message) = setup([.network, .success])
            provider.onOpen = { received, index in
                check(received === owner, "same exact run across retries")
                if index == 1 {
                    check(received.takeRecovery(), "first open spends real recovery budget")
                    check(received.takeProactive("scope"), "first proactive grant")
                    received.activateContinuation("scope")
                    received.markRewritingStream(); received.installTrace(CompactLifecycleTrace())
                } else {
                    check(received.hasSpentRecovery() && !received.takeRecovery(), "reopen cannot regain recovery")
                    check(!received.takeProactive("scope") && received.continuationActive("scope"), "other run state survives retry")
                }
            }
            let error = await open(vm, owner, provider, message)
            check(error == nil && provider.opens.count == 2 && provider.plans.isEmpty, "one network failure then success")
            check(!provider.opens[0].spent && provider.opens[1].spent, "budget changed once on same object")
            check(provider.opens.allSatisfy { !$0.rewriting && $0.traceCleared }, "beginStream runs before each real open")
            check(NetworkLineHealth.failures == 1 && message.error == nil, "network retry bookkeeping")
            check(vm.autoRetryAttempt == 0 && !vm.autoRetryIsNetwork && vm.autoRetryNetworkHint.isEmpty
                && vm.autoRetryCountdown == 0, "successful retry clears indicators")
            check(owner.hasSpentRecovery() && !owner.takeRecovery(), "budget remains spent after return")
            passed("network reopen shares spent recovery budget and continuation state")
        }
        for stop in [ProviderTurnLimitRejection.Stop.notAttempted, .recoveryUsed, .retryFailed, .partialReply] {
            let (vm, owner, provider, message) = setup([.typed(stop), .success])
            let error = await open(vm, owner, provider, message)
            let rejection = error as? ProviderTurnLimitRejection
            check(rejection?.stop == stop && rejection?.limit == 100, "typed turn rejection unchanged")
            check(provider.opens.count == 1 && provider.plans.count == 1, "typed rejection cannot ordinary retry")
            check(NetworkLineHealth.failures == 0 && vm.autoRetryAttempt == 0, "no retry accounting on turn stop")
            passed("typed turn stop: " + stop.rawValue)
        }
        do {
            let (vm, owner, provider, message) = setup([.network, .network, .success])
            let error = await open(vm, owner, provider, message)
            check((error as? LLMError)?.isNetworkError == true && provider.opens.count == 2,
                  "delays [0] permits exactly one retry")
            check(provider.plans.count == 1 && vm.autoRetryAttempt == 0, "no extra open after budget exhaustion")
            passed("network retry exhaustion")
        }
        do {
            let (vm, owner, provider, message) = setup([.terminal, .success])
            let error = await open(vm, owner, provider, message)
            check((error as? LLMError)?.isRetryable == false && provider.opens.count == 1,
                  "nonretryable ordinary error propagates")
            passed("nonretryable ordinary error")
        }
        for invalidation in Invalidation.allCases {
            // Entry guard must reject before the very first provider call.
            do {
                let (vm, owner, provider, message) = setup([.success])
                invalidation.apply(vm)
                let error = await open(vm, owner, provider, message)
                check(error is CancellationError && provider.opens.isEmpty, "pre-open invalidation: " + invalidation.rawValue)
                passed("before first open: " + invalidation.rawValue)
            }
            // Fake provider reports a network failure after state changes.
            do {
                let (vm, owner, provider, message) = setup([.network, .success])
                provider.onOpen = { _, _ in invalidation.apply(vm) }
                let error = await open(vm, owner, provider, message)
                check(error is CancellationError && provider.opens.count == 1 && provider.plans.count == 1,
                      "next iteration must not resend: " + invalidation.rawValue)
                passed("after network failure: " + invalidation.rawValue)
            }
            // Mutation on clearing error targets the post-countdown guard.
            do {
                let (vm, owner, provider, message) = setup([.network, .success])
                var cleared = false
                message.onClear = { cleared = true; invalidation.apply(vm) }
                let error = await open(vm, owner, provider, message)
                check(cleared && error is CancellationError && provider.opens.count == 1,
                      "post-countdown must not resend: " + invalidation.rawValue)
                passed("after countdown: " + invalidation.rawValue)
            }
            // Mutation at message preparation targets the last pre-open guard.
            do {
                let (vm, owner, provider, message) = setup([.success])
                AIChatViewModel.onLimit = { invalidation.apply(vm) }
                let error = await open(vm, owner, provider, message)
                check(error is CancellationError && provider.opens.isEmpty,
                      "last pre-open guard: " + invalidation.rawValue)
                passed("after request preparation: " + invalidation.rawValue)
            }
        }
        // Cancel a child task only; do not contaminate the remaining scenarios.
        await Task { @MainActor in
            let (vm, owner, provider, message) = setup([.success])
            withUnsafeCurrentTask { $0?.cancel() }
            let error = await open(vm, owner, provider, message)
            check(error is CancellationError && provider.opens.isEmpty, "cancelled task cannot first-open")
            passed("task cancellation before first open")
        }.value
        await Task { @MainActor in
            let (vm, owner, provider, message) = setup([.network, .success])
            provider.onOpen = { _, _ in withUnsafeCurrentTask { $0?.cancel() } }
            let error = await open(vm, owner, provider, message)
            check(error is CancellationError && provider.opens.count == 1, "cancelled task cannot reopen")
            passed("task cancellation after network failure")
        }.value
        check(scenarios == 35, "all intended scenarios executed")
        print("RETRY ENTRY PASS: \(scenarios) scenarios, \(assertions) assertions")
    }
}
