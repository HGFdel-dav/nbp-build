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
    private var correctedScopes = Set<String>()
    private var toolCorrection = false
    let permitsFormatCorrection: @MainActor (Bool) -> Bool
    let ownsTurn: @MainActor () -> Bool
    private let streamEvents: Bool
    init(canContinue: Bool = false, owns: Bool = true, priorOutput: Bool = false) {
        permitsFormatCorrection = { !($0) || canContinue }
        ownsTurn = { owns }; streamEvents = priorOutput
    }
/* API_RUN_STATE */
}
struct AgentToolDefinition: Sendable {}
enum ThinkingLevel: Sendable { case off }
struct LLMUsage: Sendable {}
/* API_STREAM_EVENTS */
struct FakeError: Error {}
final class TestProvider: @unchecked Sendable {
    let chatAPIContext: ProviderChatAPIContext?
    init(_ context: ProviderChatAPIContext) { chatAPIContext=context }
}
enum Plan: Sendable {
    case reject, tools, mixed, text, capacity, partial, thinking, startOnly
    case truncated, refusal, empty, unfinished, lateFailure, streamFailure, admission, turnLimit, cancelled
}
final class FormatEngine: @unchecked Sendable {
    let provider: TestProvider
    private let lock=NSLock(); private var plans: [Plan]; private var attempts: [ProviderChatAPIFormat] = []
    init(_ context: ProviderChatAPIContext, _ plans: [Plan]) { provider=TestProvider(context);self.plans=plans }
    var sent: [ProviderChatAPIFormat] { lock.lock();defer{lock.unlock()};return attempts }
    private func next(_ format: ProviderChatAPIFormat) throws -> Plan {
        lock.lock();defer{lock.unlock()};attempts.append(format)
        guard !plans.isEmpty else { throw FakeError() };return plans.removeFirst()
    }
    private func raw(_ format: ProviderChatAPIFormat, _ messages: [AgentMessage]) throws -> AsyncThrowingStream<AgentStreamEvent,Error> {
        let plan=try next(format)
        switch plan {
        case .reject:
            let chat = format == .chatCompletions
            let body = chat ? #"{"error":{"code":"responses_api_required"}}"# : #"{"error":{"code":"chat_completions_required"}}"#
            guard let target=ProviderChatEndpointRejection.target(status:400,body:body,fromChat:chat) else { preconditionFailure("explicit endpoint") }
            throw ProviderChatEndpointRejection(target:target)
        case .capacity:
            let body = #"{"error":{"code":"context_length_exceeded","context_window":320000}}"#
            guard var failure=ProviderContextCapacityRejection.parse(status:400,body:body,safeMessage:"safe capacity") else { preconditionFailure("capacity") }
            failure.originIsCurrent = { false }
            throw failure
        case .turnLimit: throw ProviderTurnLimitRejection(limit:197)
        case .admission: throw ProviderClientAdmissionRejection(message:"denied")
        case .cancelled:
            withUnsafeCurrentTask { $0?.cancel() }
            throw CancellationError()
        default: break
        }
        return AsyncThrowingStream { output in
            switch plan {
            case .tools, .mixed, .partial, .startOnly:
                if case .partial = plan { output.yield(.textDelta("starting work")) }
                if case .mixed = plan { output.yield(.textDelta("starting work")) }
                output.yield(.contentBlockStart(.toolUse(id:"tool-1",name:"echo")))
                if case .partial = plan {output.finish(throwing:FakeError());return}
                if case .startOnly = plan {output.finish();return}
                output.yield(.toolCallComplete(id:"tool-1",name:"echo",args:["text":"ok"],metadata:nil))
                if case .mixed = plan { output.yield(.done(stopReason:.endTurn)) }
                else { output.yield(.done(stopReason:.toolUse)) }
            case .text: output.yield(.textDelta("done"));output.yield(.done(stopReason:.endTurn))
            case .thinking: output.yield(.thinkingDelta("hidden"));output.yield(.done(stopReason:.endTurn))
            case .truncated: output.yield(.textDelta("short"));output.yield(.done(stopReason:.maxTokens))
            case .refusal: output.yield(.textDelta("no"));output.yield(.done(stopReason:.refusal))
            case .empty: output.yield(.textDelta(" \n"));output.yield(.done(stopReason:.endTurn))
            case .unfinished: output.yield(.textDelta("partial"))
            case .lateFailure:
                output.yield(.textDelta("reply"));output.yield(.done(stopReason:.endTurn))
                output.finish(throwing:FakeError());return
            case .streamFailure: output.finish(throwing:FakeError());return
            default: preconditionFailure("raw plan")
            }
            output.finish()
        }
    }
    private func streamResponsesAPI(messages:[AgentMessage],systemPrompt:String?,tools:[AgentToolDefinition],maxTokens:Int,thinkingLevel:ThinkingLevel = .off) async throws -> AsyncThrowingStream<AgentStreamEvent,Error> { try raw(.responses,messages) }
    private func streamChatCompletions(messages:[AgentMessage],systemPrompt:String?,tools:[AgentToolDefinition],maxTokens:Int,thinkingLevel:ThinkingLevel = .off) async throws -> AsyncThrowingStream<AgentStreamEvent,Error> { try raw(.chatCompletions,messages) }
/* FORMAT_PAIR_HELPERS */
    static func completedForTest(_ messages: [AgentMessage], responses: Bool = true) -> Set<String>? {
        completedToolHistory(messages, responses: responses)
    }
/* NEGOTIATED_METHOD */
}
@MainActor final class ScopeGate {
    var current=true
    var calls=0
    func firstOnly() -> Bool { calls += 1; return calls==1 }
}
@MainActor @main struct FormatTests {
    static var assertions=0; static var labels=Set<String>()
    static func check(_ value: Bool,_ label: String) { precondition(value,label);assertions+=1 }
    static func context(_ name: String,_ initial: ProviderChatAPIFormat,valid:@escaping @MainActor () async -> Bool = {true}) -> ProviderChatAPIContext {
        ProviderChatAPIContext(instance:ProviderInstance(id:name),scope:name,configuration:name,
            credentialFingerprint:"synthetic",modelId:"model",initial:initial,validate:valid)
    }
    static var observed: [String] = []
    static func run(_ engine: FormatEngine,_ toolResult: Bool = false, last: AgentMessage? = nil) async -> Error? {
        observed = []
        let task=AgentMessage(role:.user,parts:[.text("task")])
        let call=AgentMessage(role:.assistant,parts:[.toolUse(id:"tool-1",name:"echo",input:["text":"ok"])])
        let result=AgentMessage(role:.user,parts:[.toolResult(id:"tool-1",name:"echo",content:"ok",isError:false)])
        let input = toolResult ? [task,call,result] : [last ?? task]
        do {
            let stream=try await engine.streamChatAPINegotiated(messages:input,systemPrompt:nil,tools:[],maxTokens:32,thinkingLevel:.off)
            for try await event in stream {
                switch event {
                case .textDelta(let text): observed.append(text)
                case .contentBlockStart(.toolUse(let id,_)): observed.append("start:"+id)
                case .toolCallComplete(let id,let name,let args,_):
                    precondition(name=="echo" && args["text"] as? String == "ok")
                    observed.append("complete:"+id)
                case .done(let reason): observed.append("done:\(reason)")
                case .thinkingDelta(let text): observed.append(text)
                default: preconditionFailure("unexpected event")
                }
            }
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
            check(first == nil && c.workingFormat == accepted && observed==["start:tool-1","complete:tool-1","done:toolUse"],"parsed tool response keeps request-local format")
            check(store.saves==before && store.cached(name)==nil,"tool-only not persisted")
            let second=await run(engine,true)
            check(second == nil && engine.sent==[initial,accepted,accepted] && observed==["done","done:endTurn"],"tool result does not go back to wrong format")
            check(store.cached(name)==accepted && store.saves==before+1,"text finish persisted once")
            labels.insert(name)
        }
        let cap=FormatEngine(context("capacity",.chatCompletions),[.capacity])
        let capacity=await run(cap)
        check((capacity as? ProviderContextCapacityRejection)?.limitTokens==320000 && cap.sent==[.chatCompletions] && store.cached("capacity")==nil,"capacity is not a format switch");labels.insert("capacity")
        let after=FormatEngine(context("capacity-correction",.chatCompletions),[.reject,.capacity])
        let failure=await run(after)
        guard let rejection=failure as? ProviderContextCapacityRejection, let validate=rejection.originIsCurrent else { preconditionFailure("lost capacity or scope") }
        let stillCurrent=await validate()
        check(!stillCurrent && rejection.message=="safe capacity" && rejection.limitTokens==320000 && !rejection.exposedOutput && after.sent==[.chatCompletions,.responses],"capacity cause survives correction")
        check(store.cached("capacity-correction")==nil,"capacity never persisted as success");labels.insert("capacity-correction")
        let partial=FormatEngine(context("partial",.responses),[.partial]);let partialError=await run(partial)
        check((partialError as? ProviderChatAPINoReplayFailure)?.underlying is FakeError && observed==["starting work","start:tool-1"] && partial.sent == [.responses] && store.cached("partial")==nil,"partial output forbids replay and preserves cause");labels.insert("partial")
        let validity=ScopeGate()
        let c=context("changed",.chatCompletions,valid:{validity.current});let changed=FormatEngine(c,[.tools,.text])
        check(await run(changed)==nil,"initial valid tool response")
        validity.current=false;let changedError=await run(changed,true)
        guard case .requestScopeChanged? = changedError as? ProviderChatAPIError else { preconditionFailure("lost scope error") }
        check(changed.sent==[.chatCompletions] && store.cached("changed")==nil,"changed scope cannot send again");labels.insert("changed")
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
        await exerciseBoundaries()
        precondition(labels.count==28 && assertions==49)
        // Keep the old 28/49 gate intact, then open the new, explicitly
        // authorised UI ownership window. Every engine uses real negotiation.
        print("FORMAT_TASK_NATIVE_PASS cases=28 assertions="+String(assertions))
        await toolTailCases()
        precondition(labels.count==37 && assertions==58)
        print("FORMAT_TOOL_TAIL_PASS cases=9 assertions=9")
    }
    static func toolTailCases() async {
        let ids = [String(repeating:"a",count:40)+"1", String(repeating:"a",count:40)+"2"]
        let parallel = [AgentMessage(role:.assistant,parts:ids.map { .toolUse(id:$0,name:"echo",input:[:]) }),
                        AgentMessage(role:.user,parts:ids.map { .toolResult(id:$0,name:"echo",content:"ok",isError:false) })]
        precondition(FormatEngine.completedForTest(parallel,responses:false) == nil)
        precondition(FormatEngine.completedForTest(parallel,responses:true)?.count == 2)
        for label in ["paired-chat", "paired-responses", "stopped", "sent", "old-id", "orphan", "placeholder", "loop", "aborted"] {
            let runOwner = ProviderTurnRun(canContinue:true, owns:label != "stopped", priorOutput:label == "sent")
            await ProviderTurnRun.$current.withValue(runOwner) {
                let initial: ProviderChatAPIFormat = label == "paired-responses" ? .responses : .chatCompletions
                let next: ProviderChatAPIFormat = initial == .responses ? .chatCompletions : .responses
                let c = context(label,initial)
                let plan: Plan = label == "old-id" ? .tools : (label == "aborted" ? .cancelled : .text)
                let engine = FormatEngine(c,[.reject,plan])
                let invalid = label == "orphan" || label == "placeholder"
                let part = AgentContentPart.toolResult(id:"tool-1",name:"echo",content:"not complete",isError:true)
                let tail = AgentMessage(role:.user,parts:[part])
                let error: Error?
                if label == "placeholder" {
                    let call = AgentMessage(role:.assistant,parts:[.toolUse(id:"tool-1",name:"echo",input:[:])])
                    let pairs = FormatEngine.completedForTest([call,tail])
                    check(pairs == nil && engine.sent.isEmpty, label)
                } else {
                    error = await run(engine,!invalid,last:tail)
                    switch label {
                    case "paired-chat", "paired-responses":
                        check(error == nil && engine.sent == [initial,next] && ProviderChatAPIHistory.shared.cached(label) == next && runOwner.hasCorrectedToolTail(), label)
                    case "loop":
                        let repeatRequest = FormatEngine(context(label,initial),[.reject,.text])
                        let second = await run(repeatRequest,true)
                        check(error == nil && second != nil && repeatRequest.sent == [next], label)
                    case "old-id", "aborted":
                        check(error != nil && observed.isEmpty && engine.sent == [initial,next] && ProviderChatAPIHistory.shared.cached(label) == nil, label)
                    default:
                        check(error != nil && engine.sent == [initial] && observed.isEmpty && !runOwner.hasCorrectedToolTail(), label)
                    }
                }
                labels.insert(label)
            }
        }
    }
    static func exerciseBoundaries() async {
        let store=ProviderChatAPIHistory.shared
        let incomplete: [(String,Plan,[String],ProviderChatAPIFormat?)] = [
            ("mixed",.mixed,["starting work","start:tool-1","complete:tool-1","done:endTurn"],.chatCompletions),
            ("start",.startOnly,["start:tool-1"],nil),
            ("blank",.empty,[" \n","done:endTurn"],nil),
            ("truncated",.truncated,["short","done:maxTokens"],.chatCompletions),
            ("refused",.refusal,["no","done:refusal"],.chatCompletions),
            ("unfinished",.unfinished,["partial"],.chatCompletions)
        ]
        for (name,plan,expected,working) in incomplete {
            let c=context(name,.chatCompletions), before=store.saves
            let engine=FormatEngine(c,[plan]);let error=await run(engine)
            check(error==nil && engine.sent==[.chatCompletions] && store.saves==before && store.cached(name)==nil,"not a verified finish: "+name)
            check(observed==expected && c.workingFormat==working,"provisional evidence: "+name)
            labels.insert(name)
        }
        let late=FormatEngine(context("late",.responses),[.lateFailure]);let lateError=await run(late)
        check((lateError as? ProviderChatAPINoReplayFailure)?.underlying is FakeError && late.sent==[.responses],"late stream failure forbids replay")
        check(observed==["reply"] && store.cached("late")==nil,"done withheld until clean upstream finish"); labels.insert("late")
        let early=FormatEngine(context("early",.responses),[.streamFailure]);let earlyError=await run(early)
        check(earlyError is FakeError && early.sent==[.responses] && observed.isEmpty && store.cached("early")==nil,"ordinary pre-event error unchanged"); labels.insert("early")
        let corrected=FormatEngine(context("corrected",.responses),[.reject,.streamFailure]);let correctedError=await run(corrected)
        check((correctedError as? ProviderChatAPINoReplayFailure)?.underlying is FakeError && corrected.sent==[.responses,.chatCompletions] && observed.isEmpty && store.cached("corrected")==nil,"corrected stream cannot replay"); labels.insert("corrected")
        for (name,plan) in [("admission",Plan.admission),("turn",.turnLimit),("cancel",.cancelled)] {
            let engine=FormatEngine(context(name,.responses),[.reject,plan]);let error=await run(engine)
            let preserved: Bool
            switch plan {
            case .admission: preserved=(error as? ProviderClientAdmissionRejection)?.message=="denied"
            case .turnLimit: preserved=(error as? ProviderTurnLimitRejection)?.limit==197
            case .cancelled: preserved=error is CancellationError
            default: preconditionFailure(name)
            }
            check(preserved && engine.sent==[.responses,.chatCompletions] && observed.isEmpty && store.cached(name)==nil,"typed failure: "+name)
            labels.insert(name)
        }
        for name in ["tool-result","tool-call","assistant"] {
            let engine=FormatEngine(context(name,.chatCompletions),[.reject,.text])
            let last=AgentMessage(role:name=="assistant" ? .assistant:.user,parts:name=="assistant" ? [.text("reply")] : [.toolUse(id:"call",name:"echo",input:[:])])
            let error=await run(engine,name=="tool-result",last:last)
            guard case .unverified? = error as? ProviderChatAPIError else { preconditionFailure("must not replay "+name) }
            check(engine.sent==[.chatCompletions] && observed.isEmpty && store.cached(name)==nil,"no correction for "+name)
            labels.insert(name)
        }
        let beforeSwitch=ScopeGate()
        let stale=FormatEngine(context("stale",.responses,valid:{beforeSwitch.firstOnly()}),[.reject,.text])
        let staleError=await run(stale)
        guard case .requestScopeChanged? = staleError as? ProviderChatAPIError else { preconditionFailure("scope before correction") }
        check(beforeSwitch.calls==2 && stale.sent==[.responses] && store.cached("stale")==nil,"revalidate before corrected open");labels.insert("stale")
        let beforeSave=ScopeGate()
        let invalidated=FormatEngine(context("invalidated",.responses,valid:{beforeSave.firstOnly()}),[.text])
        let reply=await run(invalidated)
        check(reply==nil && beforeSave.calls==2 && observed==["done","done:endTurn"] && store.cached("invalidated")==nil,"invalidating record must not discard reply");labels.insert("invalidated")
        await ProviderChatAPIBudget.$current.withValue(ProviderChatAPIBudget()) {
            let first=FormatEngine(context("shared",.responses),[.reject,.tools])
            let error=await run(first)
            check(error==nil && first.sent==[.responses,.chatCompletions] && store.cached("shared")==nil,"one real correction")
            let next=FormatEngine(context("shared",.responses),[.reject,.text])
            let repeated=await run(next)
            guard case .correctionFailed? = repeated as? ProviderChatAPIError else { preconditionFailure("second correction") }
            check(next.sent==[.chatCompletions] && store.cached("shared")==nil,"rebuild cannot replenish budget")
            check(ProviderChatAPIBudget.current?.workingFormat("shared") == .chatCompletions && ProviderChatAPIBudget.current?.workingFormat("other") == nil, "working choice is scoped")
            labels.insert("shared")
        }
    }
}
