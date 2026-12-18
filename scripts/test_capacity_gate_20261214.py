#!/usr/bin/env python3
"""Offline contract/regex/state-model checks; native product fixture is separate.
Python execution is NOT Swift/App/ChatStore or device execution. No network.
"""
from pathlib import Path
import argparse, hashlib, json, re, shutil, subprocess, threading
from test_turn_retry_entry_20261212 import declaration
ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'src/ios'

def read(path): return (IOS/path).read_text()

def patterns(source, marker):
    section = source.split(marker, 1)[1].split('        ]', 1)[0]
    number = re.search(r'let number = #"(.*?)"#', source).group(1)
    result = []
    for line in section.splitlines():
        pieces = re.findall(r'#"(.*?)"#', line)
        if pieces: result.append(pieces[0]+number+pieces[1] if ' + number + ' in line else pieces[0])
    return result

def numbers(text, pats, limit=True):
    values = set()
    for pattern in pats:
        for match in re.finditer(pattern, text):
            # Portable mirror of the product's explicit-byte suffix veto.
            if re.match(r'\s*(?:k|万)?\s*bytes?\b', text[match.end(1):], re.I): continue
            raw = float(match.group(1).replace(',', ''))
            unit = (match.group(2) or '').lower() if limit else ''
            value = raw * {'k':1000, '万':10000}.get(unit, 1)
            if value.is_integer() and 1000 <= value <= 100_000_000: values.add(int(value))
    return next(iter(values)) if len(values) == 1 else None

class GateModel:
    """Explicit model, not a substitute for running the production Swift gate."""
    def __init__(self): self.lock=threading.Lock(); self.first='pending'; self.error=None; self.buffer=[]
    def emit(self, event):
        with self.lock:
            if self.first in ('failed','empty','cancelled'): return False
            self.buffer.append(event); self.first='event'; return True
    def finish(self, error=None):
        with self.lock:
            if self.first!='pending': return False
            self.error=error; self.first='failed' if error else 'empty'; return True

def verify_capacity_input(fixture, api, helper):
    # The compiler receives this one file, not the whole application target.
    # A placeholder type or a second declaration must not satisfy this check.
    required = ('ProviderContextCapacityRejection', 'ProviderChatAPINoReplayFailure')
    for name in required:
        exact = declaration(api, 'struct ' + name + ':')
        definitions = re.findall(r'(?m)^(?:(?:public|private|internal|fileprivate|final)\s+)*(?:class|struct|enum|actor|typealias)\s+' + name + r'\b', fixture)
        if len(definitions) != 1 or fixture.count('\n' + exact + '\n') != 1:
            raise AssertionError('capacity fixture missing/duplicate/changed declaration: ' + name)
    if fixture.count(helper) != 1 or '/* PRODUCT_DECLARATIONS */' in fixture:
        raise AssertionError('capacity fixture must include the exact production helper once')
    if any(fixture.count(token) != 1 for token in (
            'enum ProviderRequestFailure {', 'enum ProviderCapacityNumbers {',
            'struct ProviderTurnLimitRejection:', 'final class ProviderTurnOpenGate:',
            'final class ProviderTurnTaskBudget:', 'enum LLMError:')):
        raise AssertionError('incomplete or duplicate capacity fixture dependencies')


def build():
    engine=read('Providers/ProviderTurnCompaction.swift'); api=read('Providers/ProviderChatAPI.swift')
    helper=read('Providers/ProviderCapacityRecovery.swift'); vm=read('Agent/Chat/AIChatViewModel.swift')
    compact=read('Agent/Chat/AIChatViewModel+Compaction.swift'); persist=read('Agent/Chat/AIChatViewModel+Persistence.swift')
    misc=read('Agent/Chat/AIChatViewModel+Misc.swift'); agent=read('Providers/OpenAI/OpenAIAgentProvider.swift')
    gate=declaration(engine,'final class ProviderTurnOpenGate:')
    budget=declaration(engine,'final class ProviderTurnTaskBudget:')
    capacity=declaration(api,'struct ProviderContextCapacityRejection:')
    checks={
        'buffer_before_first_event_state': gate.index('output.yield(event)') < gate.index('first = .event'),
        'real_first_error_thrown_before_return': gate.index('if let error = gate.firstError() { throw error }') < gate.index('return result'),
        'one_atomic_first_terminal_result': 'guard case .pending = first' in gate and 'first = error.map { .failed($0) } ?? .empty' in gate,
        'timeout_only_before_first_event': 'guard gate.finishTimeout(error, trace: run?.lifecycle(), summaryExpired: summaryExpired) else { return }' in gate and 'guard !cancelled, case .pending = first' in gate,
        'timeout_origin_precedes_publication': gate.index('first = .recordingTimeout') < gate.index('trace?.cancel(summaryExpired') < gate.index('first = .failed(error)') < gate.index('continuation?.resume()', gate.index('func finishTimeout(')),
        'cancellation_bounded_no_wait_for_worker': 'onCancel: { gate.cancel() }' in gate and 'await worker.value' not in gate,
        'two_shared_transient_retries': 'transientRetries < 2' in budget and 'taskBudget.takeTransientRetry()' in vm,
        'one_summary_and_handoff_budget': 'ticket.taskBudget.takeHandoff()' in vm and 'taskBudget.takeRecovery()' in compact,
        'strict_task_prefix_in_loop': 'explicitRawAnchor: safeTarget?.rawId' in vm and 'anchorIndex < taskIndex' in vm,
        'no_global_model_window_write': 'model.contextWindowTokens =' not in vm+misc+compact,
        'capacity_scope_model_config_credentials': all(x in misc for x in ['entry == evidence.entry','entry.model == model','evidence.instance','authRevision == evidence.authRevision','isCurrentCredentialSnapshot']),
        'reload_not_stop_and_exact_readback': persist.count('suspendCompactionResumeForReload()')==2 and persist.count('restoreCompactionResumeAfterReload()')==2 and 'ticket.historyFingerprint' in vm,
        'live_registry_not_receipt_permission': 'Self.liveCompactionTasks[sid]' in vm and 'liveCompactionTasks' not in vm.split('    func restoreTurnContinuationReceipts()',1)[1].split('    func ',1)[0],
        'stop_clears_live_registry': 'if let sessionId { Self.liveCompactionTasks[sessionId] = nil }' in vm,
        'queue_priority_and_native_tools': 'promptQueue.isEmpty' in vm and 'compactionResumeToolsArePaired()' in vm and 'block.toolStatus == .success || block.toolStatus == .failed' in vm,
        'paired_failed_tool_allowed_but_running_cancelled_blocked': all(x in vm for x in ['guard block.toolStatus == .success || block.toolStatus == .failed else { return false }','case .toolUse(let id, _, _, _)','case .toolResult(let id, _, _, _, _, _, _, _, _)','return pending.isEmpty']),
        'all_events_stop_replay': vm.count('guard !learnedRun.hasStreamEvents(), compactionResumeToolsArePaired() else') == 3,
        'empty_group_no_event_before_switch': '!run.hasStreamEvents() && compactionResumeToolsArePaired()' in vm and 'guard canReplayEmptyGroupStream(turnRun) else' in read('Agent/Chat/AIChatViewModel+Fallback.swift'),
        'automatic_idle_repair_is_task_owned': 'self.scheduleIdleCapacityRepair()' in vm and 'self.compactAll() // symbolic capacity refusal' in vm,
        'complete_answer_not_erased_by_learning': 'terminal = "restored"' in agent and 'complete_reply=retained' in agent and 'guard valid else' not in agent.split('let completeText =',1)[1].split('continuation.finish(); return',1)[0],
        'new_model_preserves_budget_not_old_provider': 'rebindLiveCompactionTask(paused, epoch: epoch)' in vm and 'taskBudget: ticket.taskBudget' in vm,
        'capacity_keeps_symbolic_classification': 'context_length_exceeded' in capacity and 'context_window_exceeded' in capacity,
        'generic_capacity_requires_invalid_request_explicit_bound': all(x in capacity for x in ['code == nil || code == "invalid_request_error"','code == "invalid_request_error" || type == "invalid_request_error"','ProviderCapacityNumbers.limit(error: error) != nil','input exceeds the context window','input exceeded the context window','本会话上下文已超过','会话上下文已超过']),
        'underlying_error_metadata_only': 'NSUnderlyingErrorKey' in helper and 'error.localizedDescription' not in helper,
    }
    assert all(checks.values()), checks
    lp=patterns(helper,'        let patterns = [')
    requested_source=helper.split('    static func requested(in text: String) -> Int? {',1)[1].split('        ]',1)[0]
    rp=re.findall(r'#"(.*?)"#', requested_source)
    examples=[
        ('maximum context length is 320k tokens; model_auto_compact_token_limit=300000; requested 350001 tokens',320000),
        ('maximum context length is 270000 tokens',270000),('max context window: 400,000 tokens',400000),
        ('单会话token上限32万；教程model_auto_compact_token_limit=300000',320000),
        ('输入长度上限为27万token',None),('context limit is 384000 tokens',384000),
        ('maximum context length is 270000 tokens; maximum context length is 400000 tokens',None),
        ('model_auto_compact_token_limit=300000; requested 350001 tokens; request_id=800000',None),
        ('request id=320000; request is 1118668 bytes',None),('too long',None),
        ('input tokens: 350001; maximum 320000 tokens',None),
        ('这个会话已经超过 27 万 token 的上限。model_auto_compact_token_limit = 250000. This conversation exceeds the context window (270k tokens per conversation).',270000),
        ('本会话上下文已超过 32 万 token（单个会话上限）。model_auto_compact_token_limit = 300000. Your input exceeds the context window of this model (320k-token limit per conversation).',320000),
    ]
    examples += [(text, expected) for text, expected in [
        ('context limit is 131K tokens',131000), ('会话上限为13K tokens',13000),
        ('maximum context length is 123,456 tokens; requested 999999 tokens',123456),
        ('max output tokens: 320000; requested 400001 tokens',None),
        ('output maximum 131072 tokens',None), ('最大输出64000令牌',None),
        ('input limit is 65536 tokens',None), ('context limit is 131072M tokens',None),
        ('context limit is 131072bytes',None), ('context limit is 131072_requestID',None),
        ('context limit is 131k tokens; conversation limit is 137k tokens',None),
        ('context limit is 131K BYTES',None), ('model_auto_compact_token_limit=300000',None),
    ]]
    for value in [1001,8193,65539,131071,987653,1234567]:
        examples += [('maximum context length is '+str(value)+' tokens',value),
                     ('requested '+str(value)+' tokens; max_output_tokens='+str(value+99),None)]
    for text,expected in examples: assert numbers(text,lp)==expected, (text,numbers(text,lp),expected)
    requests=[('requested 350001 tokens; max 320000 tokens',350001),('input tokens: 350001',350001),
              ('model_auto_compact_token_limit=300000; request_id=900000; 1118668 bytes',None),
              ('maximum context length is 320000 tokens',None),('requested 350001 tokens; requested 400001 tokens',None)]
    for text,expected in requests: assert numbers(text,rp,False)==expected, (text,numbers(text,rp,False),expected)
    for _ in range(100):
        g=GateModel(); error=object(); a=threading.Thread(target=lambda:g.emit('usage')); b=threading.Thread(target=lambda:g.finish(error)); a.start(); b.start(); a.join(); b.join()
        assert (g.first=='event' and g.buffer==['usage'] and g.error is None) or (g.first=='failed' and not g.buffer and g.error is error)
    g=GateModel(); cause=object(); assert g.finish(cause) and not g.finish(object()) and g.error is cause
    g=GateModel(); assert g.emit('tool-start') and not g.finish(cause) and g.buffer==['tool-start']
    types=read('Providers/AgentProvider.swift')
    declarations='\n'.join([declaration(types,s) for s in ['enum AgentContentPart:','struct AgentMessage:','enum AgentStreamEvent:','enum AgentBlockStart:','enum AgentStopReason:','struct ToolCallMetadata:']])
    no_replay=declaration(api,'struct ProviderChatAPINoReplayFailure:')
    declarations+='\n'+'\n'.join([read('Providers/LLMError.swift'),declaration(engine,'struct ProviderTurnLimitRejection:'),capacity,no_replay,budget,gate,helper])
    template=(ROOT/'scripts/fixtures/capacity_gate_20261214.swift').read_text()
    if template.count('/* PRODUCT_DECLARATIONS */') != 1:
        raise AssertionError('expected a single capacity insertion point')
    fixture=template.replace('/* PRODUCT_DECLARATIONS */',declarations)
    verify_capacity_input(fixture,api,helper)
    checks['exact_capacity_fixture_dependencies']=True
    return checks,fixture,{'regex_cases':len(examples)+len(requests),'atomic_races':100,'first_result_negative_cases':2}

def main():
    p=argparse.ArgumentParser();p.add_argument('--source-only',action='store_true');p.add_argument('--require-native',action='store_true');p.add_argument('--result',type=Path,required=True);a=p.parse_args()
    a.result.parent.mkdir(parents=True,exist_ok=True)
    checks,fixture,counts=build()
    native_path=a.result.parent/'capacity_gate_native.swift';native_path.write_text(fixture)
    result={'offline':'PASS','contracts':checks,'offline_models':counts,'native':'NOTRUN','native_fixture':str(native_path),
            'fixture_sha256':hashlib.sha256(fixture.encode()).hexdigest(),'device':'NOTRUN','real_requests':0}
    rc=0
    if not a.source_only or a.require_native:
        swift=shutil.which('swiftc')
        if not swift:
            result['native_reason']='swiftc unavailable; Python/regex/source checks are not native success';rc=1
        else:
            for version in ['5','6']:
                executable=a.result.parent/('capacity-native-swift'+version)
                commands=[[swift,'-swift-version',version,'-parse-as-library',str(native_path),'-o',str(executable)],[str(executable)]]
                for stage,command in zip(['build','run'],commands):
                    r=subprocess.run(command,capture_output=True,text=True,timeout=180)
                    (a.result.parent/('native-swift'+version+'-'+stage+'.log')).write_text(r.stdout+r.stderr)
                    if r.returncode:result['native']='FAIL';result['native_exit']=r.returncode;rc=1;break
                if rc:break
                # 431's verified 34 assertions plus six no-replay checks.
                markers=[line for line in r.stdout.splitlines() if line.startswith('CAPACITY_GATE_NATIVE_PASS')]
                if markers != ['CAPACITY_GATE_NATIVE_PASS assertions=48']:
                    result['native']='FAIL';result['native_reason']='missing or incomplete Swift '+version+' receipt';rc=1;break
                result.setdefault('native_receipts',{})[version]=markers[0]
            if not rc:result['native']='PASS_SWIFT5_SWIFT6'
    a.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps(result,ensure_ascii=False));return rc
if __name__=='__main__':raise SystemExit(main())
