#!/usr/bin/env python3
"""Offline guards + exact Swift extraction. No model, network, Swift or build invocation."""
from pathlib import Path
import argparse
from test_turn_retry_entry_20261212 import declaration as decl
from test_ordinary_retry_hints_20261225 import harness as hints_fixture

IOS = Path(__file__).resolve().parents[1] / 'src/ios'
FILES = dict(vm='Agent/Chat/AIChatViewModel', fb='Agent/Chat/AIChatViewModel+Fallback',
             sse='Agent/Chat/AIChatViewModel+SSEStream', key='Providers/AgentProvider',
             db='Agent/Chat/ChatStore', svc='Providers/ProviderTurnCompaction',
             api='Providers/ProviderChatAPI', raw='Providers/ProviderCapacityRecovery',
             ui='Agent/MessageList/CollectionViewMessageListV3', classic='Views/Chat/ChatMessageViews')

def ordered(s,*parts):
    offset = 0
    for part in parts:
        pos = s.find(part, offset)
        if pos < 0: return False
        offset = pos + len(part)
    return True

def guards(vm, fb, sse, key, db, svc, api, raw, ui, classic):
    attempt = vm[vm.index('requestAttempts: while true'):vm.index('break requestAttempts')]
    head = vm[vm.index('loopLabel: while turnCount'):vm.index('requestAttempts: while true')]
    after = vm[vm.index('break requestAttempts'):]
    owner = decl(fb,'    private func ordinaryOwner(')
    boundary = decl(fb,'    private func ordinaryBoundary(')
    wait = decl(fb,'    func waitForOrdinaryStep(')
    receipt = decl(fb,'struct OrdinaryStreamReceipt:')
    cause = decl(fb,'enum OrdinaryRetryCause:')
    budget = decl(svc,'final class ProviderTurnTaskBudget:')
    return {
        'ordinary_only': 'group == nil, helperConfig == nil, remoteDeviceId == nil' in fb,
        'group_unchanged': 'if activeGroupId == nil, OrdinaryRetryHints.current != nil { throw error }' in fb,
        'step_not_send_or_tool': all(x not in attempt for x in ['retryLastMessage(', 'runAgentLoop(', 'executeTool(', 'executeConcurrentTools(', 'agentHistory.append(', 'persistAgentMessage(', 'toolResultMessage =']),
        'one_ladder_before_legacy': ordered(attempt,'let ordinary = step.map', 'OrdinaryModelAttempt.open', 'streamWithGroupFallback(', 'ProviderTurnOpenGate.prime', 'let buffered = ordinary?.snapshot()', 'recoverOrdinary(error: error)', 'guard !events', 'if ordinary != nil', 'recoverOrdinary(error: error)', 'throw error // no second chance', 'takeTransientRetry()'),
        'direct_consumer': ordered(attempt,'processStreamEvents(', 'ordinaryAttempt: ordinary','result.stopReason == nil', 'result.toolEntries.isEmpty', 'recoverOrdinary(incomplete: .interrupted)', 'recoverOrdinary(incomplete: .empty)', 'historyWithEmptyToolResultReminder()', 'continue requestAttempts','recoverOrdinary(error: failure)'),
        'image_limit': 'Self.noteImageLimitError(llm, entryId: activeEntryId)' in attempt,
        'switch_policy': ordered(head,'let switchedBinding', 'if newEntry.id != activeEntryId', 'currentCredentialSnapshotAsync','!pendingModelSwitch','== switchedBinding','activeCompactionCredentialSnapshot = switchedCredentials','activeGroupId = nil','binding.primarySource','turnExpectedBinding = switchedBinding'),
        'same_owner': all(x in owner for x in ['!Task.isCancelled','!userDidCancel','!pendingModelSwitch','!delegationResultsMuted','ordinaryRunIsCurrent(run)','!backgroundSuspended','step.session','step.epoch','step.marker','step.authRevision','turnExpectedBinding','!promptQueue.contains','=== step.message']),
        'cancel_switch': ordered(vm,'let retryLadderLive = autoRetryAttempt > 0 || autoRetryCountdown > 0','if hasLoop && !retryLadderLive','pendingModelSwitch = true','if hadLoop {','currentTask?.cancel()','autoRetryAttempt = 0','func cancel(scope: StopScope = .everything, userInitiated: Bool = true)','backgroundNotificationUserStopped = userInitiated','userDidCancel = true','currentTask?.cancel()','autoRetryAttempt = 0'),
        'last_check': ordered(attempt,'try Task.checkCancellation()', 'ordinaryRunIsCurrent(learnedRun)', 'activeEntryId == step.entryID','flushDeferredStreamingTextUpdateIfNeeded()', 'clearUncommittedStreamTail(', 'if ordinaryResends > 0', '!pendingModelSwitch','== turnExpectedBinding','streamWithGroupFallback('),
        'tail_not_history': all(x in boundary for x in ['isCurrentCredentialSnapshot','compactionExecutionScope()', 'entry.id == step.entryID','ProviderTaskHistoryFingerprint.make(agentHistory[start...]) == fingerprint','compactionResumeToolsArePaired()', 'committed == step.prefix.count','block.toolUseId == nil && block.toolStatus == nil']),
        'tool_and_billing_veto': all(x in receipt for x in ['usage.inputTokens > 0','usage.outputTokens > 0','cacheReadInputTokens','cacheCreationInputTokens','.toolCallComplete','.toolInputDelta','.contentBlockStart(.toolUse)', '.reasoningEcho', '.reasoningContent','case .done(.endTurn): ended = true']) and receipt.count('unsafe = true')==2,
        'model_name_can_retry': 'case .responseModel, .contentBlockStart(.text), .thinkingDelta, .textDelta:' in receipt and 'receipt.observe(event)' in sse,
        'pooled_pending': ordered(key,'noteStreamEvent()', 'if !exposed && prelude {','OrdinaryModelAttempt.current?.buffer(event)','pending.append(event)','OrdinaryModelAttempt.current?.releasePrelude()', 'pending.removeAll(); exposed = true', 'if exposed || !pending.isEmpty {') and 'prelude.unsafe || (released && !receipt.received)' in fb,
        'never_duplicate_speech': 'if result.hasStoppedPreviousTTS { receipt.unsafe = true }' in sse and 'if tailCouldSpeak { receipt.unsafe = true }' in sse,
        'task_scoped': 'func takeOrdinaryRetry' in budget and 'ordinaryFailures < min(5, limit)' in budget and 'static let retryDelays = [3, 5, 10, 15, 30]' in fb and vm.count('taskBudget.ordinaryStepCommitted()')==2 and 'ordinaryStepCommitted()' not in attempt,
        'timeout_class': 'stallTimeoutSeconds: TimeInterval = 120' in sse and 'throw LLMError.transientError(message: "No response' in sse and 'case .transientError' in cause,
        'rate_limit_no_shortcut': ordered(wait,'serverWait > 30 { return false }','takeOrdinaryRetry','cause.delay(', 'Task.sleep(', 'try checkTurnRetry(run)','if cause == .network','try checkTurnRetry(run)') and 'return max(floor, delay)' in cause,
        'scoped_hints': ordered(fb,'OrdinaryRetryHints.$current.withValue(attempt.hints)', 'ProviderChatAPIBudget.$current.withValue(attempt.endpoint)') and 'var didCorrectEndpoint: Bool' in api,
        'no_correction_or_rewrite_replay': wait.count('!attempt.endpoint.didCorrectEndpoint')==2 and all(x in wait for x in ['!receipt.unsafe','!run.isRewritingStream()', '!run.hasSpentRecovery()', '!finalReceipt.unsafe']) and 'protected.recoveryContext == nil' in cause,
        'double_boundary': wait.count('ordinaryBoundary(')==2 and ordered(wait, 'ordinaryBoundary(', 'autoRetryAttempt = number','message.error = notice','defer {','if activeTurnRecoveryRun === run','message.error = nil','autoRetryAttempt = 0','Task.sleep(', 'message.error == notice','ordinaryBoundary('),
        'both_renderers': all('Retry in %llds (%lld/%lld)' in s and 'if let error = message.error' in s and 'autoRetryAttempt > 0' in s for s in (ui,classic)) and 'return showTyping || showError || showResume || showUsageRow' in ui and 'bridge.autoRetryCountdown = isLatestAssistant ? vm.autoRetryCountdown : 0' in ui,
        'no_incomplete_or_old_tool': ordered(after, 'streamResult.stopReason != .toolUse', 'if (learnedRun.isRewritingStream() || learnedRun.hasCorrectedToolTail() || ordinaryResends > 0), !toolEntries.isEmpty', 'fresh.insert(key).inserted','if fresh.contains(String(Self.pairingKey(id).prefix(64)))', 'agentHistory.append(assistantMessage)', 'let deferredAssistantRaw'),
        'real_progress': ordered(after, 'if let persistedId = await persistAgentMessage', 'await ChatStore.shared.messageSessionId(id: persistedId) == step.session','taskBudget.ordinaryStepCommitted()', 'toolStatusStrings[$0.id] == "success"','toolEntries.allSatisfy', 'messageSessionId(id: requestId)', 'messageSessionId(id: resultId)', 'requestSession == step.session, resultSession == step.session, compactionResumeToolsArePaired()', 'taskBudget.ordinaryStepCommitted()') and 'SELECT session_id FROM messages WHERE id = ? LIMIT 1' in db,
        'no_charge_reset_on_connect': 'ordinaryFailures' not in decl(svc,'    func beginStream()') and 'ordinaryFailures' not in decl(svc,'    func noteStreamEvent()'),
        'guard_draft': ordered(head,'let step = ordinaryStep(', 'defer {','step.message.blocks.prefix(step.prefix.count)','step.message.blocks.append(contentsOf: uncommittedDraft)'),
    }

MUTANTS = [
 ('fb','min(5, limit)','limit'),('fb','group == nil, helperConfig','true, helperConfig'),
 ('fb','!pendingModelSwitch &&','true &&'), ('fb','!userDidCancel &&','true &&'),
 ('fb','serverWait > 30','serverWait > 300'), ('fb','max(floor, delay)','min(floor, delay)'),
 ('fb','protected.recoveryContext == nil','true'), ('fb','!finalReceipt.unsafe','true'),
 ('fb','prelude.unsafe ||','false ||'),('fb','usage.outputTokens > 0','false'),
 ('fb','!attempt.endpoint.didCorrectEndpoint','true'),('fb','!run.isRewritingStream()','true'),
 ('fb','block.toolUseId == nil','true'),('fb','!promptQueue.contains','promptQueue.contains'),
 ('sse','if tailCouldSpeak','if false'),('sse','receipt.observe(event)','_ = event'),
 ('vm','ordinaryAttempt: ordinary','ordinaryAttempt: nil'),('vm','streamResult.stopReason != .toolUse','false'),
 ('vm','requestSession == step.session','true'),('vm','resultSession == step.session','true'),
 ('vm','fresh.insert(key).inserted','true'),('vm','ordinaryResends += 1','taskBudget.ordinaryStepCommitted()'),
 ('key','OrdinaryModelAttempt.current?.buffer(event)','_ = event'),
 ('ui','return showTyping || showError || showResume','return showTyping || showResume')]
MUTANTS[0] = ('svc',*MUTANTS[0][1:])

def fixture(files):
    # Only boundary types are stand-ins. Policy, receipts, TaskLocal scopes,
    # HTTP and key classification, cancellation and budgets are real Swift.
    a=files['api']; f=files['fb']; k=files['key']; raw=files['raw']
    return '\n'.join([hints_fixture().split('@main enum TestHints')[0],
      'func AppLocalizedFormat(_ f:String,_ text:String)->String { String(format:f,text) }',
      'struct ToolCallMetadata: Sendable {}\nstruct ReasoningEcho: Sendable {}',
      'struct ProviderContextCapacityRejection: Error {}',
      'struct ProviderTurnLimitRejection: Error { let confirmedServerRejection:Bool; let exposedOutput:Bool; let httpStatus:Int? }',
      'final class ProviderTurnRun: Sendable { @TaskLocal static var current: ProviderTurnRun? }',
      decl((IOS/'Providers/LLMTypes.swift').read_text(),'struct LLMUsage:'),
      *(decl(k,s) for s in ['enum AgentBlockStart:', 'enum AgentStopReason:', 'enum AgentStreamEvent:']),
      decl(a,'enum ProviderChatAPIFormat:'),decl(a,'final class ProviderChatAPIBudget:'),
      'enum ProviderRequestFailure {',decl(raw,'    static func mayRetryBeforeFirstEvent('),decl(raw,'    private static func safeTransport('),'}',
      decl(files['svc'],'final class ProviderTurnTaskBudget:'),
      *(decl(f,s) for s in ['struct OrdinaryStreamReceipt:', 'final class OrdinaryModelAttempt:', 'enum OrdinaryRetryCause:']),CASES])

CASES = r'''
@main enum OrdinaryChecks {
    @MainActor static func main() async throws {
        typealias Cause = OrdinaryRetryCause
        let ladder = [3,5,10,15,30]
        let task = ProviderTurnTaskBudget()
        let run = ProviderTurnRun()
        for n in 1...5 {
            let a = OrdinaryModelAttempt()
            let stream = try await OrdinaryModelAttempt.open(a, run: run) {
                precondition(OrdinaryModelAttempt.current === a && ProviderTurnRun.current === run)
                await ProviderChatAPIBudget.worker {
                    precondition(OrdinaryRetryHints.current === a.hints)
                    precondition(ProviderChatAPIBudget.current === a.endpoint)
                    OrdinaryModelAttempt.current?.buffer(.responseModel("only-metadata"))
                }.value
                return AsyncThrowingStream { $0.finish() }
            }
            for try await _ in stream { preconditionFailure() }
            precondition(OrdinaryModelAttempt.current == nil && OrdinaryRetryHints.current == nil)
            precondition(a.snapshot().received && !a.snapshot().unsafe)
            let stall = LLMError.transientError(message: "timeout")
            let wrapped = ProviderChatAPINoReplayFailure(underlying: stall, exposedOutput:true)
            precondition(Cause.failure(wrapped, observed: true) == .interrupted)
            precondition(Cause.failure(wrapped, observed: false) == nil)
            precondition(Cause.failure(wrapped.recovering(afterTurnRejection:true,exposedOutput:true),observed:true) == nil)
            precondition(task.takeOrdinaryRetry(limit: 90) == n)
            precondition(Cause.interrupted.delay(at:n,ladder:ladder,serverWait:nil) == ladder[n-1])
        }
        precondition(task.takeOrdinaryRetry(limit: 99) == nil && task.hasOrdinaryRetries)
        task.ordinaryStepCommitted()
        precondition(!task.hasOrdinaryRetries && task.takeOrdinaryRetry(limit:5) == 1)
        precondition(task.takeTransientRetry() != nil)
        let msg = OrdinaryModelAttempt()
        msg.buffer(.responseModel("early"));msg.releasePrelude();precondition(msg.snapshot().unsafe)
        var receipt = OrdinaryStreamReceipt()
        receipt.observe(.responseModel("m"));receipt.observe(.textDelta("partial"))
        msg.finish(receipt);precondition(!msg.snapshot().unsafe)
        for event in [AgentStreamEvent.toolInputDelta(name:"tool",accumulated:"{"),
                      .done(stopReason:.toolUse),.done(stopReason:.refusal),.done(stopReason:.maxTokens),
                      .contentBlockStart(.toolUse(id:"id",name:"test")),.reasoningContent("echo"),
                      .usage(LLMUsage(inputTokens:1,outputTokens:0,cacheCreationInputTokens:nil,cacheReadInputTokens:nil))] {
            var copy = receipt;copy.observe(event);precondition(copy.unsafe)
        }
        precondition(!msg.endpoint.didCorrectEndpoint && msg.endpoint.take() && msg.endpoint.didCorrectEndpoint)
        for status in [408,500,502,503,504,520,521,522,523,524,529] {
            let e = ProviderServiceError.httpError(statusCode:status,body:"busy")
            precondition(Cause.failure(e,observed:false) != nil)
        }
        for status in [400,401,402,403,404,413,422,501] {
            precondition(Cause.failure(ProviderServiceError.httpError(statusCode:status,body:"invalid"),observed:false) == nil)
        }
        for status in [429,503] {
            precondition(Cause.failure(ProviderServiceError.httpError(statusCode:status,body:"insufficient_quota"),observed:false) == nil)
        }
        precondition(Cause.failure(CancellationError(),observed:true) == nil)
        precondition(Cause.failure(URLError(.timedOut),observed:true) == .network)
        precondition(Cause.failure(URLError(.cancelled),observed:true) == nil)
        precondition(Cause.failure(LLMError.rateLimited,observed:false) == .throttled)
        for (raw,want) in [(nil,5 as Int?), (1,3), (17,17), (30,30), (31,nil), (Int.max,nil)] as [(Int?,Int?)] {
            precondition(Cause.throttled.delay(at:1,ladder:ladder,serverWait:raw) == want)
        }
        print("ORDINARY_RETRY_POLICY_NATIVE_PASS")
    }
}
'''

if __name__=='__main__':
    ap=argparse.ArgumentParser();ap.add_argument('--emit-harness',action='store_true');args=ap.parse_args()
    src={k:(IOS/(f+'.swift')).read_text() for k,f in FILES.items()}
    checks=guards(**src)
    assert all(checks.values()),[k for k,v in checks.items() if not v]
    for key,before,after in MUTANTS:
        assert before in src[key],before
        trial=dict(src);trial[key]=trial[key].replace(before,after)
        assert not all(guards(**trial).values()),('mutation survived',key,before)
    swift=fixture(src)
    if args.emit_harness:print(swift)
    else:print('SOURCE PASS;',len(checks),'guards;',len(MUTANTS),'mutants rejected;',len(swift),'Swift chars; NATIVE NOTRUN')
