import Foundation
/* CAPACITY_TYPE */
/* TASK_BUDGET */
struct TestEntry: Equatable, Sendable { let id: String; let providerInstanceId: String }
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
    var owned = true
    func ownsTurn() async -> Bool { owned }
}
@MainActor final class CapacityVM {
    var autoCompactEnabled = true, userDidCancel = false, pendingModelSwitch = false
    var sessionId: String? = "session"; var compactionContinuationEpoch = 0
    var activeTurnRecoveryRun: ProviderTurnRun?
    var safePrefix = true, shrink = true, size = 350000, calls = 0, tickets = 0
    var outcome = CompactionOutcome.success
    var hook: (() -> Void)?; var anchors: [String] = []
    let tools = ["completed-tool": "stored-result"]
    enum CompactionOutcome { case success, failed, cancelled, skipped }
    func resolveCurrentEntry() -> TestEntry? { ProviderConfigStore.shared.e }
    func budgetCompactionTarget(before id: String?) -> (uiId: UUID, rawId: String)? {
        safePrefix && id == "first-user" ? (UUID(), "completed-prefix") : nil
    }
    func measureOutboundContextTokens() -> Int { size }
    private func armCompactionResume() { tickets += 1 }
/* CAPACITY_TICKET_BRIDGE */
    func compactBefore(_ id: UUID, allowDuringProcessing: Bool,
                       explicitRawAnchor: String?, validity: (() -> Bool)?) async -> CompactionOutcome {
        precondition(allowDuringProcessing && explicitRawAnchor == "completed-prefix")
        calls += 1; anchors.append(explicitRawAnchor!)
        await Task.yield(); hook?()
        guard validity?() == true else { return .cancelled }
        if outcome == .success && shrink { size = 90000 }
        return outcome
    }
/* RECOVER_HELPER */
}
@MainActor @main struct CapacityTests {
    static var assertions = 0; static var labels = Set<String>()
    static func check(_ value: Bool, _ label: String) { precondition(value,label); assertions += 1 }
    static func body(_ message: String, code: String = "context_length_exceeded") -> String {
        let data = try! JSONSerialization.data(withJSONObject:["error":["code":code,"type":"invalid_request_error","message":message]])
        return String(data:data,encoding:.utf8)!
    }
    static func reject(_ vm: CapacityVM, _ run: ProviderTurnRun, _ budget: ProviderTurnTaskBudget,
                       _ error: ProviderContextCapacityRejection) async -> Error? {
        do { try await vm.recoverContextCapacity(error,before:"first-user",taskBudget:budget,run:run); return nil }
        catch { return error }
    }
    static func main() async {
        let specimens = [
          "服务商报错：HTTP 400: code=context_length_exceeded: type=invalid_request_error: 这个会话已经超过 27 万 token 的上限。输入 /compact 让 Codex 浓缩前文后继续，或 /new 换个新会话。想让它自动浓缩：config.toml 开头加 model_auto_compact_token_limit = 250000 再重启 Codex。说明 https://jarvisai.to/guide/#ctx | This conversation exceeds the context window (270k tokens per conversation). Type /compact or /new. https://jarvisai.to/guide/#ctx",
          "服务商报错：HTTP 400: code=context_length_exceeded: type=invalid_request_error: 本会话上下文已超过 32 万 token（单个会话上限），请输入 /compact 压缩后继续，或 /new 新开会话。想自动压缩：在 ~/.codex/config.toml 最上面加一行 model_auto_compact_token_limit = 300000，重启 Codex。教程：https://openminds.one/guide/ | Your input exceeds the context window of this model (320k-token limit per conversation): run /compact, or /new to start a new one. Guide: https://openminds.one/guide/"
        ]
        for (index,message) in specimens.enumerated() {
            check(ProviderContextCapacityRejection.matches(status:400,body:body(message)),"recognized explicit capacity")
            let vm=CapacityVM(), run=ProviderTurnRun(), budget=ProviderTurnTaskBudget(); vm.activeTurnRecoveryRun=run
            budget.recordTurns(197)
            let error=ProviderContextCapacityRejection(message:message)
            let first=await reject(vm,run,budget,error)
            check(first == nil && vm.calls==1 && vm.size==90000,"one persisted shortening")
            check(vm.tools["completed-tool"]=="stored-result" && vm.anchors==["completed-prefix"],"current task/tool results kept")
            let second=await reject(vm,run,budget,error)
            check(second is ProviderContextCapacityRejection && vm.calls==1,"no second attempt")
            check(budget.turns==197 && budget.takeHandoff() && !budget.takeHandoff(),"no extra turns or handoffs")
            precondition(labels.insert("station-"+String(index)).inserted)
        }
        for status in [401,403,409,429,500] {
            check(!ProviderContextCapacityRejection.matches(status:status,body:body(specimens[0])),"non-capacity status")
        }
        check(!ProviderContextCapacityRejection.matches(status:400,body:body("/compact",code:"rate_limit_exceeded")),"no phrase-only trigger")
        check(!ProviderContextCapacityRejection.matches(status:400,body:specimens[0]),"no unstructured trigger")
        check(!ProviderContextCapacityRejection.matches(status:400,body:body(String(repeating:"x",count:20000))),"oversized error rejected")
        labels.insert("classification")
        let original=ProviderContextCapacityRejection(message:specimens[0])
        for name in ["disabled","no-prefix","already-output","wrong-owner"] {
            let vm=CapacityVM(),run=ProviderTurnRun(),b=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            var e=original
            if name=="disabled" { vm.autoCompactEnabled=false }
            if name=="no-prefix" { vm.safePrefix=false }
            if name=="already-output" { e.exposedOutput=true }
            if name=="wrong-owner" { run.owned=false }
            let failure=await reject(vm,run,b,e)
            check(failure is ProviderContextCapacityRejection && vm.calls==0,"unsafe recovery blocked")
            labels.insert(name)
        }
        for name in ["failed","unchanged"] {
            let vm=CapacityVM(),run=ProviderTurnRun(),b=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            if name=="failed" {vm.outcome = .failed} else {vm.shrink=false}
            let failure=await reject(vm,run,b,original)
            check(failure is ProviderContextCapacityRejection && vm.calls==1,"failure never resends")
            check((failure as? ProviderContextCapacityRejection)?.message.contains("未再次发送")==true,"truthful failure")
            check(vm.tickets==(name=="failed" ? 1:0),"manual recovery only on failed summary")
            labels.insert(name)
        }
        for name in ["stop","model","session","binding","credential","configuration","epoch"] {
            let vm=CapacityVM(),run=ProviderTurnRun(),b=ProviderTurnTaskBudget();vm.activeTurnRecoveryRun=run
            vm.hook={
                switch name {
                case "stop": vm.userDidCancel=true
                case "model": vm.pendingModelSwitch=true
                case "session": vm.sessionId="different"
                case "binding": ProviderConfigStore.shared.bind += 1
                case "credential": ProviderConfigStore.shared.authRevision += 1
                case "configuration": ProviderConfigStore.shared.i.revision += 1
                default: vm.compactionContinuationEpoch += 1
                }
            }
            let failure=await reject(vm,run,b,original)
            check(failure is CancellationError && vm.calls==1 && vm.size==350000,"post-await scope change veto")
            labels.insert(name)
        }
        precondition(labels.count==16 && assertions==35)
        print("CAPACITY_HELPER_NATIVE_PASS cases=16 assertions="+String(assertions))
    }
}
