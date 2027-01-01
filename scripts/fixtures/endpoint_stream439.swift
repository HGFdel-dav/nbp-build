private actor Counter {
    var n=0
    func hit(){n+=1}
}
// Inputs only. The whole last send guard comes from streamRaw, with a
// boolean receipt in place of session.bytes. No credentials or transport.
private final class ProviderTurnRun: Sendable {
    @TaskLocal static var current: ProviderTurnRun?
    @TaskLocal static var summaryRequest: ProviderTurnContinuationRequest?
    static let isRecoverySummary=false
    let fault: String
    init(_ fault:String) { self.fault=fault }
    var usesContinuation: Bool { fault == "continuation" }
    func usesReducedMarker() -> Bool { fault == "reduced" }
    func hasSummaryRecovery() -> Bool { fault != "ordinary" }
    func hasStreamEvents() -> Bool { fault == "output" }
    @MainActor func ownsTurn() -> Bool { fault != "owner" }
    @MainActor func enabled() -> Bool { fault != "disabled" }
}
private final class TestContext: Sendable {
    let fault:String
    init(_ fault:String) { self.fault=fault }
    @MainActor func validate() async -> Bool { await Task.yield(); return fault != "key" }
    @MainActor func confirm() -> Bool { fault != "late-edit" }
}
private func sendReceipt(_ fault:String) async throws -> Bool {
    let run=ProviderTurnRun(fault), context=TestContext(fault)
    let attempt=ProviderTurnContinuationRequest(rewrite:false)
    attempt.beginTransport(); attempt.step("receive",http:200)
    if fault != "unreserved" { precondition(attempt.closePartialInput()) }
    attempt.beginTransport()
    let original = fault == "run" ? ProviderTurnRun("") : run
    return try await ProviderTurnRun.$current.withValue(original) {
        try await ProviderTurnRun.$summaryRequest.withValue(attempt) {
            let partialRepair:(ProviderTurnRun,TestContext)?=(run,context)
            let turnCompactionContext=fault == "context" ? TestContext("") : context
            let isResponsesAPI=true, codexRequest:String?=nil, identityRetry=0
            let isOAuth=false, isCodexOAuth=false, isAzure=false, codexClientMask=false
            let perRequestHeaders:String?=nil, overrideExtraBody=[String:String]()
            let extraHeaders=fault == "auth" ? ["AUTHORIZATION":"synthetic"] : [:]
            // ACTUAL_SEND_GUARD
            return true
        }
    }
}
@main struct Offline439 {
    static func stream(_ lines:[String])->AsyncThrowingStream<String,Error> {
        AsyncThrowingStream { c in for l in lines {c.yield(l)};c.finish() }
    }
    static func main() async throws {
        var n=0
        func check(_ value:Bool, _ name:String){precondition(value,name); n+=1}
        let authorized = try await sendReceipt("normal")
        check(authorized,"valid same-run replacement")
        for fault in ["run","owner","disabled","key","late-edit","context","ordinary","continuation","reduced","auth","unreserved","output"] {
            do {
                _ = try await sendReceipt(fault)
                check(false,"unexpected send: " + fault)
            } catch ProviderChatAPIError.requestScopeChanged { check(true, fault) }
        }
        let stopped = Task { () throws -> Bool in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await sendReceipt("normal")
        }
        do { _ = try await stopped.value; check(false,"sent after stop") }
        catch is CancellationError { check(true,"stop veto before network") }
        let msg="cannot preserve Chat reasoning or refusal history on this route"
        func classify(_ text:String, _ status:Int = 400, _ chat:Bool = true, _ code:String = "invalid_request_error") -> ProviderChatAPIFormat? {
            let body=#"{"error":{"type":"invalid_request_error","message":"\#(text)","code":"\#(code)"}}"#
            return ProviderChatEndpointRejection.target(status:status,body:body,fromChat:chat)
        }
        check(classify(msg) == .responses,"observed")
        for bad in ["Bad request", "invalid api key", msg+" extra", "rate limit", "insufficient quota", "context length exceeded"] {check(classify(bad)==nil,bad)}
        for status in [401,403,404,422,429,500] {check(classify(msg,status)==nil,"status")}
        check(classify(msg,400,false)==nil,"no reverse")
        check(classify(msg,400,true,"insufficient_quota")==nil,"billing dominates")
        typealias C = ChatEndpointCatalog
        let rows:[[String:Any]] = [["id":"r","supported_endpoints":["/v1/responses"]],["id":"both","supported_endpoint_types":["openai","openai-response"]],["id":"c","supported_apis":"chat_completions"],["id":"gpt-6.3-astra"],["id":"bad","supported_api":"responses","supported_endpoint":"chat/completions"],["id":"dup","supported_api":"responses"],["id":"dup","supported_api":"chat_completions"],["id":"dup","supported_api":"responses"],["id":"bogus","supported_endpoint":"https://host.invalid/v1/responses"]]
        check(C.declarations(rows)==["r":"responses","c":"chatCompletions","both":"both"],"capabilities/conflict")
        let base="https://example.invalid/v1/responses/"
        check(C.endpoint(base) == .responses && C.listSource(base,appendV1:true).base=="https://example.invalid/v1","responses")
        check(C.endpoint("https://example.invalid/responses?x=1") == .responses,"path")
        for suffix in ["myresponses","prefixchat/completions","?route=/responses","#responses"] {check(C.endpoint("https://example.invalid/"+suffix)==nil,"suffix")}
        let ids=[C.catalogID(base:base,appendV1:true,key:"test"),C.catalogID(base:base,appendV1:false,key:"test"),C.catalogID(base:base,appendV1:true,key:"second"),C.catalogID(base:nil,appendV1:true,key:"test"),C.catalogID(base:base,appendV1:true,key:"test",userAgent:"sdk")]
        check(Set(ids).count==5,"cache isolation")
        check(C.initial(verified:nil,url:nil,declaration:"responses",preference:.automatic) == .responses,"auto")
        check(C.initial(verified:nil,url:nil,declaration:"responses",preference:.chatCompletions) == .chatCompletions,"manual")
        check(C.initial(verified:.responses,url:nil,declaration:"chatCompletions",preference:.chatCompletions) == .responses,"learned for this preference")
        let old=ProviderChatAPINoReplayFailure(underlying:NSError(domain:"unit",code:2))
        let follow=old.afterSummaryToolStep(exposed:true,status:200)
        check(!follow.localizedDescription.contains("轮数") && follow.localizedDescription.contains("HTTP 200") && follow.exposedOutput,"status not leaked")
        let attempt=ProviderTurnContinuationRequest(rewrite:false)
        check(!attempt.blocksPartialReplay(), "ordinary request is unaffected")
        attempt.beginTransport(); attempt.step("receive",http:200)
        check(attempt.closePartialInput() && !attempt.closePartialInput(),"exactly one first transport")
        attempt.beginTransport()
        check(attempt.blocksPartialReplay() && attempt.diagnostic().http == nil,"new connection cannot reset a partial failure")
        for (opens,status,rewrite) in [(2,200,false),(1,204,false),(0,200,false),(1,200,true)] {
            let other=ProviderTurnContinuationRequest(rewrite:rewrite)
            for _ in 0..<opens { other.beginTransport() }
            other.step("receive",http:status)
            check(!other.closePartialInput() && other.blocksPartialReplay(),"no stacking / veto is terminal")
        }
        let budget=ProviderTurnTaskBudget()
        check(budget.takePartialInputRepair() && !budget.takePartialInputRepair(),"only one")
        check(budget.takeTransientRetry()==2 && budget.takeTransientRetry()==nil,"shared slots")
        let start=#"data: {"type":"response.output_item.added","item":{"id":"id","call_id":"abc","type":"function_call","name":"file_write","arguments":""}}"#
        let delta=#"data: {"type":"response.function_call_arguments.delta","item_id":"id","delta":"{"}"#
        let bad=#"data: {"type":"error","code":"upstream_http2_stream_error","message":"Upstream HTTP/2 stream failed"}"#
        let done=#"data: {"type":"response.output_item.done"}"#
        let cut=[start,delta,bad]
        let fresh=["fresh",done]
        func run(_ input:[String],_ want:Bool, _ allow:Bool=true) async throws {
            let count=Counter();var values=[String]()
            for try await line in LocalCallPrefix.protect(stream(input),functions:["file_write"],replacement:{await count.hit();return allow ? stream(fresh) : nil}){values.append(line)}
            let hits=await count.n
            let expected=want && allow ? fresh : (want ? Array(input.suffix(1)) : input)
            check(hits==(want ? 1:0) && values==expected,"SSE prefix \(input.count)")
        }
        // Unpublished tool-call prefixes are intentionally discarded if repair
        // is unavailable. Yield only the authenticated upstream failure event.
        try await run(cut,true)
        try await run(cut,true,false)
        func fragment(_ text: String) throws -> String {
            let event = ["type":"response.function_call_arguments.delta", "item_id":"id", "delta": text]
            return "data: " + String(decoding: try JSONSerialization.data(withJSONObject:event), as:UTF8.self)
        }
        for prefix in [#"{"name":"abc"#, #"{"items":[1,"#, #"{"a":{"b":"#, #"{"a":"escaped \" quote"#] {
            try await run([start,try fragment(prefix),bad],true)
        }
        for invalid in ["{}?", "{} {", "null", "[]", "{not_json", #"{"a":1,}"#, #"{"a":],"#, #"{"a":"\z"#] {
            try await run([start,try fragment(invalid),bad],false)
        }
        try await run([start,delta,"event: response.completed",bad],false)
        try await run([start,delta,"event: error",bad],true)
        try await run([start.replacingOccurrences(of:"\"call_id\":",with:"\"usage\":{},\"call_id\":"),delta,bad],false)
        try await run([start,delta.replacingOccurrences(of:"\"item_id\":",with:"\"response\":{\"usage\":{}},\"item_id\":"),bad],false)
        let nestedBreak = #"data: {"type":"error","error":{"type":"error","message":"Upstream HTTP/2 stream failed","code":"upstream_http2_stream_error"}}"#
        try await run([start,delta,nestedBreak],true)
        enum Broken: Error { case failed }
        for stage in ["open", "receive"] {
            var delivered=[String](), failed=false
            let calls=Counter()
            do {
                let result=LocalCallPrefix.protect(stream(cut),functions:["file_write"],replacement:{
                    await calls.hit()
                    if stage == "open" { throw Broken.failed }
                    return AsyncThrowingStream { $0.finish(throwing: Broken.failed) }
                })
                for try await line in result { delivered.append(line) }
            } catch Broken.failed { failed=true }
            let replacements=await calls.n
            check(failed && delivered.isEmpty && replacements==1, "failed replacement \(stage)")
        }
        var vetoed=[String]()
        for try await line in LocalCallPrefix.protect(stream(cut+[done]),functions:["file_write"],replacement:{nil}) {vetoed.append(line)}
        check(vetoed==[bad],"nothing after the veto")
        var cancelledLines=[String](), cancellationObserved=false
        do {
            for try await line in LocalCallPrefix.protect(stream(cut),functions:["file_write"],replacement:{ throw CancellationError() }) {
                cancelledLines.append(line)
            }
        } catch is CancellationError { cancellationObserved=true }
        check(cancellationObserved && cancelledLines.isEmpty,"cancelled replacement never publishes old arguments")
        for event in [done,start,"data: [DONE]","data: not JSON",#"data: {"type":"response.output_text.delta","delta":"ok"}"#,#"data: {"type":"response.reasoning_text.delta"}"#,#"data: {"type":"response.function_call_arguments.done"}"#,#"data: {"type":"response.completed"}"#,delta.replacingOccurrences(of:"\"{\"",with:"\"}\"")] {try await run([start,delta,event,bad],false)}
        let complete=#"data: {"type":"response.function_call_arguments.delta","item_id":"id","delta":"{\"x\":1}"}"#
        try await run([start,complete,bad],false)
        try await run([start,complete,delta.replacingOccurrences(of:"\"{\"",with:"\"junk\"") ,bad],false)
        try await run([start,delta.replacingOccurrences(of:"\"{\"",with:"\"no\"") ,bad],false)
        try await run([start,delta,bad.replacingOccurrences(of:"\"message\":",with:"\"usage\":{},\"message\":")],false)
        let nested=#"data: {"type":"error","error":{"code":"upstream_http2_stream_error","message":"Upstream HTTP/2 stream failed","type":"error","usage":{}}}"#
        try await run([start,delta,nested],false)
        try await run([start,delta,done],false);try await run([start,bad],false)
        try await run([start,delta,bad.replacingOccurrences(of:"upstream_http2_stream_error",with:"insufficient_quota")],false)
        try await run([start.replacingOccurrences(of:"file_write",with:"server_tool"),delta,bad],false)
        try await run(Array(repeating:":",count:4097)+cut,false)
        print("PASS endpoint/stream checks=\(n) real_requests=0")
    }
}
