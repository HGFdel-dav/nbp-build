import Foundation
/* API_DECLARATIONS */
struct ProviderInstance: Sendable { let id: String }
final class ProviderChatAPIHistory: @unchecked Sendable {
    static let shared = ProviderChatAPIHistory()
    private let lock = NSLock(); private var rows: [String:ProviderChatAPIFormat] = [:]
    private var count = 0
    func epoch(_ id: String) -> UUID { UUID() }
    func cached(_ scope: String) -> ProviderChatAPIFormat? { lock.lock();defer{lock.unlock()};return rows[scope] }
    var saves: Int { lock.lock();defer{lock.unlock()};return count }
    func save(scope: String, instanceId: String, epoch: UUID, format: ProviderChatAPIFormat,
              configuration: String, credentialFingerprint: String, modelId: String) -> Bool {
        lock.lock();defer{lock.unlock()};rows[scope]=format;count+=1;return true
    }
}
/* API_CONTEXT */
final class ProviderTurnRun: @unchecked Sendable {
    @TaskLocal static var current: ProviderTurnRun?
    private let lock = NSLock()
    private var workingChatFormats: [String:String] = [:]
/* API_RUN_STATE */
}
enum Role: Sendable { case user, assistant }
enum Part: Sendable { case text(String), toolUse, toolResult }
struct AgentMessage: Sendable { let role: Role; let parts: [Part] }
struct AgentToolDefinition: Sendable {}
enum ThinkingLevel: Sendable { case off }
enum AgentStopReason: Sendable { case endTurn, maxTokens, refusal, toolUse }
struct LLMUsage: Sendable {}
struct ToolCallMetadata: Sendable {}
struct ReasoningEcho: Sendable {}
/* API_STREAM_EVENTS */
struct ProviderTurnLimitRejection: Error {}
struct FakeError: Error {}
final class TestProvider: @unchecked Sendable {
    let chatAPIContext: ProviderChatAPIContext?
    init(_ context: ProviderChatAPIContext) { chatAPIContext=context }
}
enum Plan: Sendable { case reject, tools, text, capacity, partial, thinking }
final class FormatEngine: @unchecked Sendable {
    let provider: TestProvider
    private let lock=NSLock(); private var plans: [Plan]; private var attempts: [ProviderChatAPIFormat] = []
    init(_ context: ProviderChatAPIContext, _ plans: [Plan]) { provider=TestProvider(context);self.plans=plans }
    var sent: [ProviderChatAPIFormat] { lock.lock();defer{lock.unlock()};return attempts }
    private func next(_ format: ProviderChatAPIFormat) throws -> Plan {
        lock.lock();defer{lock.unlock()};attempts.append(format)
        guard !plans.isEmpty else { throw FakeError() };return plans.removeFirst()
    }
    private func raw(_ format: ProviderChatAPIFormat) throws -> AsyncThrowingStream<AgentStreamEvent,Error> {
        let plan=try next(format)
        if case .reject = plan { throw ProviderChatEndpointRejection(target:format == .responses ? .chatCompletions:.responses) }
        if case .capacity = plan { throw ProviderContextCapacityRejection(message:"context_length_exceeded: 320k-token limit per conversation") }
        return AsyncThrowingStream { output in
            switch plan {
            case .tools, .partial:
                output.yield(.textDelta("starting work"));output.yield(.contentBlockStart(.toolUse(id:"tool-1",name:"echo")))
                if case .partial = plan {output.finish(throwing:FakeError());return}
                output.yield(.done(stopReason:.toolUse))
            case .text: output.yield(.textDelta("done"));output.yield(.done(stopReason:.endTurn))
            case .thinking: output.yield(.thinkingDelta("hidden"));output.yield(.done(stopReason:.endTurn))
            default: preconditionFailure("raw plan")
            }
            output.finish()
        }
    }
    func streamResponsesAPI(messages:[AgentMessage],systemPrompt:String?,tools:[AgentToolDefinition],maxTokens:Int,thinkingLevel:ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent,Error> { try raw(.responses) }
    func streamChatCompletions(messages:[AgentMessage],systemPrompt:String?,tools:[AgentToolDefinition],maxTokens:Int,thinkingLevel:ThinkingLevel) async throws -> AsyncThrowingStream<AgentStreamEvent,Error> { try raw(.chatCompletions) }
/* NEGOTIATED_METHOD */
}
@MainActor @main struct FormatTests {
    static var assertions=0; static var labels=Set<String>()
    static func check(_ value: Bool,_ label: String) { precondition(value,label);assertions+=1 }
    static func context(_ name: String,_ initial: ProviderChatAPIFormat,valid:@escaping @MainActor () async -> Bool = {true}) -> ProviderChatAPIContext {
        ProviderChatAPIContext(instance:ProviderInstance(id:name),scope:name,configuration:name,
            credentialFingerprint:"synthetic",modelId:"model",initial:initial,validate:valid)
    }
    static func run(_ engine: FormatEngine,_ toolResult: Bool = false) async -> Error? {
        do {
            let stream=try await engine.streamChatAPINegotiated(messages:[AgentMessage(role:.user,parts:toolResult ? [.toolResult]:[.text("task")])],systemPrompt:nil,tools:[],maxTokens:32,thinkingLevel:.off)
            for try await _ in stream {}
            return nil
        } catch {return error}
    }
    static func main() async {
        await ProviderTurnRun.$current.withValue(ProviderTurnRun()) { await exercise() }
    }
    static func exercise() async {
        let store=ProviderChatAPIHistory.shared
        for initial in [ProviderChatAPIFormat.chatCompletions,.responses] {
            let name="tool-next-"+initial.rawValue;let c=context(name,initial);let engine=FormatEngine(c,[.reject,.tools,.text])
            let before=store.saves;let first=await run(engine)
            let accepted:ProviderChatAPIFormat=initial == .responses ? .chatCompletions:.responses
            check(first == nil && c.workingFormat == accepted,"tool response keeps request-local format")
            check(store.saves==before && store.cached(name)==nil,"tool-only not persisted")
            let second=await run(engine,true)
            check(second == nil && engine.sent==[initial,accepted,accepted],"tool result does not go back to wrong format")
            check(store.cached(name)==accepted && store.saves==before+1,"text finish persisted once")
            labels.insert(name)
        }
        let cap=FormatEngine(context("capacity",.chatCompletions),[.capacity])
        let capacity=await run(cap)
        check(capacity is ProviderContextCapacityRejection && cap.sent==[.chatCompletions],"capacity is not a format switch");labels.insert("capacity")
        let after=FormatEngine(context("capacity-correction",.chatCompletions),[.reject,.capacity])
        let failure=await run(after)
        check(failure is ProviderContextCapacityRejection && after.sent==[.chatCompletions,.responses],"capacity cause survives correction")
        check(store.cached("capacity-correction")==nil,"capacity never persisted as success");labels.insert("capacity-correction")
        let partial=FormatEngine(context("partial",.responses),[.partial]);let partialError=await run(partial)
        check(partialError is FakeError && partial.sent.count==1 && store.cached("partial")==nil,"no retry after partial tool output");labels.insert("partial")
        var valid=true;let c=context("changed",.chatCompletions,valid:{valid});let changed=FormatEngine(c,[.tools,.text])
        check(await run(changed)==nil,"initial valid tool response")
        valid=false;let changedError=await run(changed,true)
        check(changedError is ProviderChatAPIError && changed.sent.count==1,"changed scope cannot send again");labels.insert("changed")
        let thinking=FormatEngine(context("thinking",.chatCompletions),[.thinking]);let thinkingError=await run(thinking)
        check(thinkingError==nil && store.cached("thinking")==nil,"thinking-only not persisted");labels.insert("thinking")
        let fresh=context("new-model",.chatCompletions)
        check(fresh.workingFormat==nil && store.cached("new-model")==nil,"new model/context gets no old provisional format");labels.insert("fresh")
        let firstContext=context("rebuilt-provider",.chatCompletions)
        let firstProvider=FormatEngine(firstContext,[.reject,.tools])
        let firstResult=await run(firstProvider)
        check(firstResult==nil && store.cached("rebuilt-provider")==nil,"tool result not long-term proof")
        let rebuiltContext=context("rebuilt-provider",.chatCompletions)
        let rebuiltProvider=FormatEngine(rebuiltContext,[.text])
        let rebuiltResult=await run(rebuiltProvider,true)
        check(rebuiltResult==nil && rebuiltProvider.sent==[.responses],"new concrete provider inherits same scoped format")
        check(store.cached("rebuilt-provider") == .responses,"rebuilt text finish is verified");labels.insert("rebuilt")
        let explicit="{\"error\":{\"message\":\"Only supports /v1/responses; /v1/chat/completions is disabled\"}}"
        check(ProviderChatEndpointRejection.target(status:400,body:explicit,fromChat:true) == .responses,"explicit pair allows correction")
        check(ProviderChatEndpointRejection.target(status:429,body:explicit,fromChat:true)==nil,"rate limit cannot switch")
        check(ProviderChatEndpointRejection.target(status:400,body:"{\"error\":{\"message\":\"context_length_exceeded 270k tokens per conversation /compact\"}}",fromChat:true)==nil,"capacity words cannot switch");labels.insert("shape")
        precondition(labels.count==10 && assertions==22)
        print("FORMAT_TASK_NATIVE_PASS cases=10 assertions="+String(assertions))
    }
}
