import Foundation
/* CAPACITY_TYPE */
/* TASK_BUDGET */
struct AppLogger: Sendable { func info(_ text: String) {} }
let logger = AppLogger()
@MainActor enum ProviderRequestFailure {
    static var lastVeto: String?
    static func trace(_ error: Error, veto: String, events: Bool) {
        precondition((error as? ProviderContextCapacityRejection)?.exposedOutput == events)
        lastVeto = veto
    }
}
struct TestEntry: Equatable, Sendable { let id: String; let providerInstanceId: String; var revision = 0 }
struct TestInstance: Equatable, Sendable { let id: String; var revision = 0 }
@MainActor final class ProviderConfigStore {
    static let shared = ProviderConfigStore()
    var authRevision = 0; var bind = 1
    var e = TestEntry(id: "entry", providerInstanceId: "station")
    var i = TestInstance(id: "station")
    func instance(for id: String) -> TestInstance? { id == i.id ? i : nil }
    func entry(for id: String) -> TestEntry? { id == e.id ? e : nil }
    func binding(for id: String) -> Int? { bind }
}
@MainActor final class ProviderTurnRun {
/* CAPACITY_TASK_SCOPE */
    var owned = true
    var ownsTurn: @MainActor () -> Bool { { self.owned } }
}
@MainActor final class Origin {
    var current = true, validations = 0
    func validate() async -> Bool { validations += 1; await Task.yield(); return current }
}
@MainActor final class CapacityVM {
    var autoCompactEnabled = true, userDidCancel = false, pendingModelSwitch = false
    var sessionId: String? = "session"; var compactionContinuationEpoch = 0
    var activeTurnRecoveryRun: ProviderTurnRun?
    var shrink = true, size = 350000, calls = 0, tickets = 0
    var outcome = CompactionOutcome.success
    var hook: (() -> Void)?; var anchors: [String] = []
    struct Row {
        enum Role { case user, assistant, compactDivider, systemInfo }
        enum ToolStatus { case success, failed(message: String), running, streaming(bytes: Int), cancelled }
        struct Block { var toolUseId: String?; var toolStatus: ToolStatus? }
        let role: Role, id = UUID(), isQueued = false, isCompactedHistory = false
        var blocks: [Block] = []
    }
    var messages = [Row(role:.user), Row(role:.assistant), Row(role:.user)]
    var agentHistory: [AgentMessage] = [
        AgentMessage(role:.user,parts:[.text("prior task")],dbMessageId:"older"),
        AgentMessage(role:.assistant,parts:[.toolUse(id:"old|item",name:"echo",input:[:])],dbMessageId:"old-call"),
        AgentMessage(role:.user,parts:[.toolResult(id:"old",name:"echo",content:"ok",isError:false)],dbMessageId:"old-result"),
        AgentMessage(role:.assistant,parts:[.text("done")],dbMessageId:"completed-prefix"),
        AgentMessage(role:.user,parts:[.text("continue")],dbMessageId:"first-user"),
        AgentMessage(role:.assistant,parts:[.toolUse(id:"completed-tool",name:"echo",input:[:])],dbMessageId:"call"),
        AgentMessage(role:.user,parts:[.toolResult(id:"completed-tool",name:"echo",content:"stored-result",isError:false)],dbMessageId:"result")
    ]
    struct CompactMarker { var version = 2; var lastCompactedMessageId: String? = nil }
    var cachedLatestMarker: CompactMarker? = nil
    var expectedAnchor = "completed-prefix"
    var preserveRaw = false
/* CAPACITY_PAIRING */
    func resolveCurrentEntry() -> TestEntry? { ProviderConfigStore.shared.e }
/* CAPACITY_TARGET */
    func measureOutboundContextTokens(ratio: Double? = nil) -> Int { size }
    private func armCompactionResume(requiresRepair: Bool = true) { precondition(requiresRepair); tickets += 1 }
/* CAPACITY_TICKET_BRIDGE */
    func compactBefore(_ chatMessageId: UUID, includesBoundary: Bool = false,
                       allowDuringProcessing: Bool = false, explicitRawAnchor: String? = nil,
                       validity: (() -> Bool)? = nil, recoveryRun: ProviderTurnRun? = nil) async -> CompactionOutcome {
        precondition(ProviderTurnRun.isRecoverySummary && ProviderTurnRun.current == nil)
        precondition(!includesBoundary && recoveryRun == nil && allowDuringProcessing && explicitRawAnchor == expectedAnchor)
        precondition(chatMessageId == messages[1].id && validity?() == true)
        calls += 1; anchors.append(explicitRawAnchor!)
        await Task.yield(); hook?(); hook = nil
        guard validity?() == true else { return .cancelled }
        if outcome == .success && shrink {
            let end = agentHistory.firstIndex { $0.dbMessageId == explicitRawAnchor }!
            // Persisted summary replaces only the prefix, never the live tool pair.
            if preserveRaw {
                cachedLatestMarker = CompactMarker(lastCompactedMessageId: explicitRawAnchor)
            } else {
                agentHistory.replaceSubrange(...end, with: [AgentMessage(role:.assistant,parts:[.text("summary")],dbMessageId:"completed-prefix")])
            }
            size = 90000
        }
        return outcome
    }
/* RECOVER_HELPER */
}
@MainActor @main struct CapacityTests {
    static var assertions = 0; static var labels = Set<String>()
    static func check(_ value: Bool, _ label: String) { precondition(value,label); assertions += 1 }
    static func body(_ message: String, code: String? = "context_length_exceeded") -> String {
        var error: [String: String] = ["type": "invalid_request_error", "message": message]
        if let code { error["code"] = code }
        let data = try! JSONSerialization.data(withJSONObject: ["error": error])
        return String(data:data,encoding:.utf8)!
    }
    static func reject(_ vm: CapacityVM, _ run: ProviderTurnRun, _ budget: ProviderTurnTaskBudget,
                       _ error: ProviderContextCapacityRejection) async -> Error? {
        do {
            try await ProviderTurnRun.$current.withValue(run) {
                try await vm.recoverContextCapacity(error,before:"first-user",taskBudget:budget,run:run)
            }
            precondition(ProviderTurnRun.current == nil && !ProviderTurnRun.isRecoverySummary)
            return nil
        } catch {
            precondition(ProviderTurnRun.current == nil && !ProviderTurnRun.isRecoverySummary)
            return error
        }
    }
    static func singleTurnRecovery() async {
        func make() -> CapacityVM {
            let vm = CapacityVM()
            vm.messages = [CapacityVM.Row(role:.user),CapacityVM.Row(role:.assistant)]
            vm.agentHistory = [AgentMessage(role:.user,parts:[.text("current user instruction")],dbMessageId:"first-user")]
            for i in 0..<120 {
                vm.agentHistory.append(AgentMessage(role:.assistant,parts:[.toolUse(id:"s-\(i)|item",name:"echo",input:[:])],dbMessageId:"call-\(i)"))
                vm.agentHistory.append(AgentMessage(role:.user,parts:[.toolResult(id:"s-\(i)",name:"echo",content:"completed-\(i)",isError:false)],dbMessageId:"result-\(i)"))
            }
            vm.expectedAnchor = "result-116"; vm.preserveRaw = true
            return vm
        }
        let error = ProviderContextCapacityRejection(message:"safe",limitTokens:320000)
        do {
            let vm=make(),run=ProviderTurnRun(),budget=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            let before=vm.agentHistory.map(\.dbMessageId)
            let failure=await reject(vm,run,budget,error)
            precondition(failure == nil && vm.calls==1 && vm.size==90000)
            precondition(vm.cachedLatestMarker?.lastCompactedMessageId==vm.expectedAnchor && vm.agentHistory.map(\.dbMessageId)==before)
            precondition(vm.agentHistory.suffix(6).compactMap(\.dbMessageId)==["call-117","result-117","call-118","result-118","call-119","result-119"])
        }
        do {
            let vm=make(),run=ProviderTurnRun(),budget=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            vm.agentHistory.append(AgentMessage(role:.assistant,parts:[.toolUse(id:"pending",name:"echo",input:[:])],dbMessageId:"pending"))
            let failure=await reject(vm,run,budget,error)
            precondition(failure is ProviderContextCapacityRejection && vm.calls==0 && budget.takeRecovery())
        }
        do {
            let vm=make(),run=ProviderTurnRun(),budget=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            vm.hook={vm.userDidCancel=true}
            let failure=await reject(vm,run,budget,error)
            precondition(failure is CancellationError && vm.calls==1 && vm.size==350000 && vm.cachedLatestMarker == nil)
        }
        print("CAPACITY_SINGLE_TURN_PASS cases=3")
    }
    static func main() async {
        await singleTurnRecovery()
        let specimens = [
          "服务商报错：HTTP 400: code=context_length_exceeded: type=invalid_request_error: 这个会话已经超过 27 万 token 的上限。输入 /compact 让 Codex 浓缩前文后继续，或 /new 换个新会话。想让它自动浓缩：config.toml 开头加 model_auto_compact_token_limit = 250000 再重启 Codex。说明 https://jarvisai.to/guide/#ctx | This conversation exceeds the context window (270k tokens per conversation). Type /compact or /new. https://jarvisai.to/guide/#ctx",
          "服务商报错：HTTP 400: code=context_length_exceeded: type=invalid_request_error: 本会话上下文已超过 32 万 token（单个会话上限），请输入 /compact 压缩后继续，或 /new 新开会话。想自动压缩：在 ~/.codex/config.toml 最上面加一行 model_auto_compact_token_limit = 300000，重启 Codex。教程：https://openminds.one/guide/ | Your input exceeds the context window of this model (320k-token limit per conversation): run /compact, or /new to start a new one. Guide: https://openminds.one/guide/"
        ]
        for (index,message) in specimens.enumerated() {
            let code: String? = index == 1 ? nil : "context_length_exceeded"
            let responseBody = body(message, code: code)
            check(ProviderContextCapacityRejection.matches(status:400,body:responseBody), index == 1 ? "screenshot generic invalid_request_error recognized" : "recognized explicit capacity")
            let vm=CapacityVM(), run=ProviderTurnRun(), budget=ProviderTurnTaskBudget(); vm.activeTurnRecoveryRun=run
            budget.recordTurns(197)
            let origin = Origin()
            guard var error=ProviderContextCapacityRejection.parse(status:400,body:responseBody,safeMessage:"safe") else { preconditionFailure("missing rejection") }
            error.originIsCurrent = { await origin.validate() }
            check(error.message=="safe" && error.limitTokens == [270000,320000][index],"ignore tutorial limits; preserve sanitized cause")
            let first=await reject(vm,run,budget,error)
            check(first == nil && vm.calls==1 && vm.size==90000 && origin.validations==2 && vm.tickets==0,"one persisted shortening")
            guard let result=vm.agentHistory.last?.parts.first,
                  case .toolResult("completed-tool","echo","stored-result",false,_,_,_,_,_) = result else { preconditionFailure("missing live tool result") }
            check(vm.agentHistory.compactMap(\.dbMessageId)==["completed-prefix","first-user","call","result"] && vm.anchors==["completed-prefix"],"current task/tool results kept")
            let second=await reject(vm,run,budget,error)
            check(second is ProviderContextCapacityRejection && vm.calls==1 && ProviderRequestFailure.lastVeto=="recovery_budget","no second attempt")
            check(budget.turns==197 && budget.takeHandoff() && !budget.takeHandoff(),"no extra turns or handoffs")
            precondition(labels.insert("station-"+String(index)).inserted)
        }
        for status in [401,403,409,429,500] {
            check(!ProviderContextCapacityRejection.matches(status:status,body:body(specimens[0])),"non-capacity status")
        }
        check(!ProviderContextCapacityRejection.matches(status:400,body:body("/compact",code:"rate_limit_exceeded")),"no phrase-only trigger")
        check(!ProviderContextCapacityRejection.matches(status:400,body:specimens[0]),"no unstructured trigger")
        check(!ProviderContextCapacityRejection.matches(status:400,body:body(String(repeating:"x",count:20000))),"oversized error rejected")
        let typed = #"{"error":{"type":"context_window_exceeded","limit":128000,"unit":"tokens"}}"#
        check(ProviderContextCapacityRejection.parse(status:413,body:typed,safeMessage:"safe")?.limitTokens==128000,"typed 413")
        check(ProviderCapacityNumbers.limit(in:"input count 350000 tokens; model_auto_compact_token_limit = 250000")==nil,"not a ceiling")
        check(ProviderCapacityNumbers.limit(in:"context window 270k tokens; context limit 320k tokens")==nil,"conflicting limits")
        labels.insert("classification")
        let original=ProviderContextCapacityRejection(message:specimens[0])
        for (name,veto) in [("disabled","disabled"),("no-prefix","scope_or_safe_prefix"),("already-output","events_exposed"),
                            ("wrong-owner","run_owner"),("foreign-run","run_owner"),("unpaired","scope_or_safe_prefix"),
                            ("stale-origin","request_scope"),("pre-stop","user_stop"),("pre-model","model_switch")] {
            let vm=CapacityVM(),run=ProviderTurnRun(),b=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            var e=original
            switch name {
            case "disabled": vm.autoCompactEnabled=false
            case "no-prefix": vm.agentHistory.removeFirst(4)
            case "unpaired": vm.agentHistory.remove(at:2)
            case "already-output": e.exposedOutput=true
            case "wrong-owner": run.owned=false
            case "foreign-run": vm.activeTurnRecoveryRun=ProviderTurnRun()
            case "stale-origin": e.originIsCurrent = { false }
            case "pre-stop": vm.userDidCancel=true
            case "pre-model": vm.pendingModelSwitch=true
            default: preconditionFailure(name)
            }
            ProviderRequestFailure.lastVeto=nil
            let failure=await reject(vm,run,b,e)
            check((failure as? ProviderContextCapacityRejection)?.message==original.message && vm.calls==0 && vm.tickets==0,"unsafe recovery blocked: "+name)
            check(ProviderRequestFailure.lastVeto==veto && b.takeRecovery(),"specific veto before budget: "+name)
            labels.insert(name)
        }
        for name in ["failed","unchanged","skipped"] {
            let vm=CapacityVM(),run=ProviderTurnRun(),b=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            if name=="failed" {vm.outcome = .failed} else if name=="skipped" {vm.outcome = .skipped} else {vm.shrink=false}
            let failure=await reject(vm,run,b,original)
            check(failure is ProviderContextCapacityRejection && vm.calls==1 && !b.takeRecovery(),"failure never resends")
            check((failure as? ProviderContextCapacityRejection)?.message.contains("未再次发送")==true,"truthful failure")
            check(vm.tickets==(name=="failed" ? 1:0),"manual recovery only on failed summary")
            labels.insert(name)
        }
        for name in ["stop","model","session","binding","credential","configuration","epoch","entry","run","toggle"] {
            let vm=CapacityVM(),run=ProviderTurnRun(),b=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            vm.hook={
                switch name {
                case "stop": vm.userDidCancel=true
                case "model": vm.pendingModelSwitch=true
                case "session": vm.sessionId="different"
                case "binding": ProviderConfigStore.shared.bind += 1
                case "credential": ProviderConfigStore.shared.authRevision += 1
                case "configuration": ProviderConfigStore.shared.i.revision += 1
                case "entry": ProviderConfigStore.shared.e.revision += 1
                case "run": vm.activeTurnRecoveryRun=ProviderTurnRun()
                case "toggle": vm.autoCompactEnabled=false
                default: vm.compactionContinuationEpoch += 1
                }
            }
            let failure=await reject(vm,run,b,original)
            check(failure is CancellationError && vm.calls==1 && vm.size==350000 && vm.tickets==0 && !b.takeRecovery(),"post-await scope change veto: "+name)
            labels.insert(name)
        }
        do {
            let vm=CapacityVM(),run=ProviderTurnRun(),b=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            let origin=Origin();var e=original
            e.originIsCurrent = { await origin.validate() }
            vm.hook={ origin.current=false }
            let failure=await reject(vm,run,b,e)
            check((failure as? ProviderContextCapacityRejection)?.message==original.message && origin.validations==2 && vm.calls==1 && vm.tickets==0 && !b.takeRecovery() && ProviderRequestFailure.lastVeto=="credential_scope_changed","stale origin forbids resend even after shortening")
            labels.insert("late-origin")
        }
        for name in ["cancelled","task-cancel"] {
            let vm=CapacityVM(),run=ProviderTurnRun(),b=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            if name=="cancelled" { vm.outcome = .cancelled }
            else { vm.hook={ withUnsafeCurrentTask { $0?.cancel() } } }
            let task=Task { @MainActor in await reject(vm,run,b,original) }
            let failure=await task.value
            check(failure is CancellationError && vm.calls==1 && vm.size==350000 && vm.tickets==0 && !b.takeRecovery(),"cancelled summary cannot retry")
            labels.insert(name)
        }
        precondition(labels.count==28 && assertions==63)
        print("CAPACITY_HELPER_NATIVE_PASS cases=28 assertions="+String(assertions))
    }
}
