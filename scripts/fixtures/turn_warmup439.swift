// Offline only. Runner inserts production declarations, methods and compact callback.
struct ReasoningEcho: Sendable {}
struct ProviderTurnContinuationRequest: Sendable {}
struct CompactLifecycleTrace: Sendable {
    static func fingerprint(_ s:String)->String { "test" }
    func event(_ name:String,_ data:[String:String]) {}
}
struct AppLogger: Sendable {
    func info(_ t:String){}; func warning(_ t:String){}; func verbose(_ t:String){}
}
let logger=AppLogger()
func AppLocalized(_ s:String)->String{s}
struct CompactMarker {
    var id="mark",sessionId="chat",summary="verified summary",lastCompactedMessageId:String?="anchor",version=2
}
struct Row {
    enum Role {case assistant,user,compactDivider,systemInfo}
    struct Block {
        enum Status {case success,failed,running}
        var toolUseId:String?="t",toolStatus:Status = .running
    }
    var role:Role, id=UUID(),isQueued=false,isCompactedHistory=false,blocks=[Block]()
}
@MainActor final class ChatStore {
    static let shared=ChatStore()
    var marker:CompactMarker?,afterRead:(()->Void)?,superseded=false
    func getCompactMarker(id:String) async -> CompactMarker? {
        let m=marker;afterRead?();return m
    }
    func latestCompactMarker(sessionId:String) async -> CompactMarker? { superseded ? nil : marker }
}
struct ProviderTurnLimitPreferences { let enabled=true }
@MainActor final class ProviderMultiKeyManager {
    static let shared=ProviderMultiKeyManager();var epoch=0
    func primaryKeyEpoch(for id:String)->Int {epoch}
}
struct Entry { var providerInstanceId="instance",model="model" }
struct ProviderConfigStore: Sendable {
    static let shared=ProviderConfigStore()
    func binding(for s:String)->String {"binding"};func entry(for s:String)->Entry? {Entry()}
}
// No hash or token accuracy claims: test mutation sensitivity and shrink checks.
enum ProviderTaskHistoryFingerprint {
    static func make(_ x:ArraySlice<AgentMessage>)->String? {
        guard x.allSatisfy({$0.dbMessageId != nil}) else{return nil};return String(describing:Array(x))
    }
}
enum ContextSizeMeter {
    static func estimateTokens(_ x:[AgentMessage],includeReasoning:Bool=false)->Int{x.count*10}
    static func calibrated(_ x:Int,ratio:Double)->Int{x}
}
@MainActor final class OfflineVM {
    static let compactKeepRecentUserTurns=3
    var agentHistory=[AgentMessage](),messages=[Row](),cachedLatestMarker:CompactMarker?,sessionId:String?="chat"
    var isProcessing=true,userDidCancel=false,pendingModelSwitch=false,learnedTurnRunToken=7,turnExpectedBinding="binding"
    var warmUpDropByMarker=[String:Int](),activeTurnRecoveryRun:ProviderTurnRun?
    var contextMeterModelId="model",contextEchoesReasoning=false,summaries=0
    func currentContextModelId()->String{"model"}
    func contextMeasurement()->(fixed:Int,ratio:Double,measured:Int){(0,1,10*effectiveAgentHistory().count)}
    func resolveCurrentEntry()->Entry?{Entry()}
    func compactionExecutionScope()->String?{"scope"}
    func recordContextDispatch(history:[AgentMessage],model:String){}
    func trimWarmUpToFit(_ x:[AgentMessage],rest:[AgentMessage],summaryText:String)->(kept:[AgentMessage],decided:Bool){(x,true)}
    func applyRequestImageBudget(_ x:[AgentMessage])->[AgentMessage]{x}
    static func limitedMessages(_ x:[AgentMessage],entryId:String?)->[AgentMessage]{x}
    enum Outcome {case success,skipped,cancelled}
    func compactBefore(_ id:UUID,allowDuringProcessing:Bool,explicitRawAnchor:String,validity:()->Bool,recoveryRun:ProviderTurnRun?) async -> Outcome {
        guard validity(), ProviderTurnRun.isRecoverySummary,ProviderTurnRun.current == nil else{return .cancelled}
        summaries+=1;let m=CompactMarker(id:"new",lastCompactedMessageId:explicitRawAnchor)
        cachedLatestMarker=m;ChatStore.shared.marker=m;return .success
    }
    // ACTUAL_METHODS
    func makeRun()->ProviderTurnRun {
        let learnedSession=sessionId,learnedRunToken=learnedTurnRunToken
        let budgetProtectedRawId=agentHistory.last(where:{Self.isUserBubbleEntry($0)})?.dbMessageId
        let run=ProviderTurnRun(session:sessionId,enabled:{true},
        // ACTUAL_CALLBACK
        activeTurnRecoveryRun=run;return run
    }
}

@main struct Replay {
    @MainActor static func main() async {
        var checks=0
        func expect(_ yes:Bool,_ name:String){precondition(yes,name);checks+=1}
        let db=ChatStore.shared
        func user(_ id:String)->AgentMessage {AgentMessage(role:.user,parts:[.text(id)],dbMessageId:id)}
        func pair(_ id:String,_ large:Bool=false)->[AgentMessage]{
            [AgentMessage(role:.assistant,parts:[.toolUse(id:large ? id : id+"|fc",name:"test",input:[:])],dbMessageId:id+"-call"),
             AgentMessage(role:.user,parts:[.toolResult(id:id,name:"test",content:large ? String(repeating:"x",count:1001):"completed",isError:false)],dbMessageId:id+"-result")]
        }
        // 83 archived rows. Seventeen large tool pairs are pruned by production,
        // leaving the observed 49 optional rows (24 assistant, 25 user).
        func setup()->OfflineVM {
            let f=OfflineVM();db.marker=CompactMarker();db.afterRead=nil;db.superseded=false
            f.cachedLatestMarker=db.marker;f.agentHistory=[user("old")]
            for k in 0..<41 { f.agentHistory+=pair("old\(k)",k<17) }
            f.agentHistory[82].dbMessageId="anchor";f.agentHistory.append(user("task"))
            f.messages=[Row(role:.assistant,isCompactedHistory:true),Row(role:.user)]
            return f
        }
        let rejected=ProviderTurnLimitRejection(limit:nil,responses:true)
        func recover(_ r:ProviderTurnRun,_ refusal:ProviderTurnLimitRejection?) async ->[AgentMessage]? {
            guard r.takeRecovery() else{return nil}
            return await ProviderTurnRun.$current.withValue(r) {await r.performCompaction("primary",refusal:refusal)}
        }
        for i in 1...6 {
            let f=setup(),r=f.makeRun(), initial=f.effectiveAgentHistory()
            expect(initial.count==50 && ProviderTurnRun.count(initial)==24,"reproduced")
            let cache=f.warmUpDropByMarker
            let reduced=await recover(r,rejected) ?? []
            expect(f.summaries==0 && reduced.count==1 && reduced.first?.dbMessageId=="task","reuse \(i)")
            expect(ProviderTurnRun.count(reduced)==0 && f.agentHistory.count==84 && cache==f.warmUpDropByMarker,"no archive edits")
            let texts=reduced[0].parts.compactMap{part->String? in if case .text(let t)=part{return t};return nil}
            expect(texts.count==2 && texts[0].contains("verified summary") && texts[1]=="task","one summary and task")
            expect(!r.takeRecovery() && r.hasSummaryRecovery() && ProviderTurnRun.rejectedTurn==nil,"one only")
            f.agentHistory+=pair("later");r.beginStream()
            expect(f.effectiveAgentHistory().compactMap{$0.dbMessageId}==["task","later-call","later-result"],"next request")
            f.cachedLatestMarker?.id="new-id"
            expect(f.effectiveAgentHistory().count==52,"other marker")
            f.cachedLatestMarker=db.marker;f.activeTurnRecoveryRun=nil
            expect(f.effectiveAgentHistory().count==52,"ordinary restored")
        }
        do {
            let f=setup();f.agentHistory+=pair("live")
            let r=f.makeRun(),x=await recover(r,rejected) ?? []
            expect(x.count==3 && x.last?.dbMessageId=="live-result","keep pair")
            expect(String(describing:x.last!.parts)==String(describing:f.agentHistory.last!.parts),"preserve contents")
        }
        do {
            let f=setup()
            for i in 0..<12 { f.agentHistory+=pair("chain\(i)") }
            f.messages.append(Row(role:.assistant))
            let r=f.makeRun(),x=await recover(r,rejected) ?? []
            expect(x.count==25 && ProviderTurnRun.count(x)==12 && f.summaries==0,"long live chain not folded")
            expect(x.compactMap{$0.dbMessageId}==f.agentHistory.suffix(25).compactMap{$0.dbMessageId},"all current calls and results")
            expect(x.dropFirst().map{String(describing:$0.parts)}==f.agentHistory.suffix(24).map{String(describing:$0.parts)},"tool payloads unchanged")
        }
        do {
            let f=setup(); f.agentHistory.append(AgentMessage(role:.assistant,parts:[.text("partial")],dbMessageId:"answer"))
            let r=f.makeRun(),x=await recover(r,rejected) ?? []
            expect(x.count==2 && ProviderTurnRun.count(x)==1 && f.summaries==0,"two live rows after marker")
        }
        do {
            let f=setup();f.cachedLatestMarker=nil;db.marker=nil;f.messages[0].isCompactedHistory=false
            let r=f.makeRun(),x=await recover(r,rejected) ?? []
            expect(f.summaries==1 && x.count==1 && r.usesReducedMarker(),"fresh marker")
        }
        for mode in ["preflight","user_cancel","switch","stale","body_changed","wrong_session","empty","inflight","cross_cut","orphan","stale_key","readback","latest","edited","interrupted","superseded","after_event","not_confirmed","already_failed","exposed","not_smaller","known_bound"] {
            let f=setup();var error:ProviderTurnLimitRejection?=rejected
            switch mode {
            case "preflight": error=nil
            case "user_cancel": db.afterRead={f.userDidCancel=true}
            case "switch": db.afterRead={f.pendingModelSwitch=true}
            case "stale": db.afterRead={f.cachedLatestMarker?.id="stale"}
            case "body_changed": db.afterRead={f.cachedLatestMarker?.summary="edit"}
            case "wrong_session":f.cachedLatestMarker?.sessionId="other"
            case "empty":f.cachedLatestMarker?.summary=" "
            case "inflight":f.messages.append(Row(role:.assistant,blocks:[Row.Block()]))
            case "cross_cut": f.agentHistory[82].dbMessageId="new";f.agentHistory[81].dbMessageId="anchor"
            case "orphan":f.agentHistory.append(pair("missing")[1])
            case "stale_key":db.afterRead={ProviderMultiKeyManager.shared.epoch+=1}
            case "readback":db.marker?.summary="tampered"
            case "latest":db.superseded=true
            case "edited":db.afterRead={f.agentHistory[83].parts=[.text("edit")]}
            case "interrupted": f.agentHistory[83].isInterrupted=true
            case "superseded":db.afterRead={f.activeTurnRecoveryRun=nil}
            case "not_confirmed":error?.confirmedServerRejection=false
            case "already_failed":error?.stop = .retryRejected
            case "exposed":error?.exposedOutput=true
            case "not_smaller":f.warmUpDropByMarker["mark"]=49
            case "known_bound":f.agentHistory+=pair("one")+pair("two");error=ProviderTurnLimitRejection(limit:2)
            default:break
            }
            let r=f.makeRun();if mode=="after_event"{r.noteStreamEvent()}
            let x=await recover(r,error)
            expect(x==nil && f.summaries==0 && !r.usesReducedMarker(),mode)
        }
        print("PASS checks=\(checks) independent_replays=6 old_rows=49 old_assistant=24 kept_assistant=0 reuse_summary_calls=0 real_requests=0")
    }
}
