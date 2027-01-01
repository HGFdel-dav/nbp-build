#!/usr/bin/env python3
"""Two issues: actual Swift declarations/methods, offline fake boundaries only.
No model requests, device actions or iOS builds. Missing swiftc is NOTRUN/1.
"""
from pathlib import Path
import argparse, hashlib, json, re, shutil, subprocess, tempfile
from test_turn_retry_entry_20261212 import declaration
import test_compact_resume_20261212 as extract
ROOT=Path(__file__).resolve().parents[1]; IOS=ROOT/'src/ios'

def build():
    api=(IOS/'Providers/ProviderChatAPI.swift').read_text()
    agent=(IOS/'Providers/OpenAI/OpenAIAgentProvider.swift').read_text()
    raw=(IOS/'Providers/OpenAI/OpenAIProvider.swift').read_text()
    vm=(IOS/'Agent/Chat/AIChatViewModel.swift').read_text()
    comp=(IOS/'Agent/Chat/AIChatViewModel+Compaction.swift').read_text()
    fallback=(IOS/'Agent/Chat/AIChatViewModel+Fallback.swift').read_text()
    engine=(IOS/'Providers/ProviderTurnCompaction.swift').read_text()
    events=(IOS/'Providers/AgentProvider.swift').read_text()
    capacity=declaration(api,'struct ProviderContextCapacityRejection:')
    helper=extract.function(comp,'    func recoverContextCapacity(')
    negotiated=extract.function(agent,'    func streamChatAPINegotiated(')
    checks={
      'structured_capacity_status_and_code': all(x in capacity for x in ['[400, 413].contains(status)','body.utf8.count <= 16_384','root["error"]','context_length_exceeded','context_window_exceeded']),
      'generic_relay_capacity_requires_explicit_numeric_limit': all(x in capacity for x in ['code == nil || code == "invalid_request_error"','code == "invalid_request_error" || type == "invalid_request_error"','ProviderCapacityNumbers.limit(error: error) != nil','input exceeds the context window','input exceeded the context window']),
      'raw_capacity_before_format_and_sanitized': raw.index('ProviderContextCapacityRejection.matches') < raw.index('let target=ProviderChatEndpointRejection.target') and 'mapHTTPError(statusCode: statusCode, body: body).errorDescription' in raw,
      'format_correction_preserves_capacity': 'catch let error as ProviderContextCapacityRejection { throw error }' in negotiated and 'else if let rejection = error as? ProviderContextCapacityRejection' in negotiated,
      'working_format_before_long_term_cache': 'var format=context.workingFormat ?? ProviderChatAPIHistory.shared.cached(context.scope)' in negotiated and negotiated.count('context.acceptWorkingFormat(format)')==2,
      'no_tool_only_persist': 'case .refusal,.toolUse: completed=false' in negotiated and 'if completed && content' in negotiated,
      'manual_priority_and_safe_scope': all(token in api for token in ['guard let mode=instance.chatAPIFormatMode else{return provider}', 'if mode != .automatic {\n            provider.forceResponsesAPI = mode == .responses', '!instance.azureMode,!instance.isOpenCodeChannel', 'preference: mode)', 'provider.chatAPIContext=context']) and all(token in (IOS/'Providers/OpenAI/OpenAIModelsAPI.swift').read_text() for token in ['if preference == .responses { return .responses }', 'if preference == .chatCompletions { return .chatCompletions }']),
      'same_loop_not_new_send': 'try await recoverContextCapacity(rejection, before: budgetProtectedRawId,' in vm and 'turnCount -= 1\n                continue loopLabel' in vm,
      'safe_prefix_and_one_shared_budget': 'budgetCompactionTarget(before: protectedRawId)' in helper and helper.count('taskBudget.takeRecovery()')==1 and 'explicitRawAnchor: target.rawId, validity: valid' in helper,
      'cancellation_output_and_scope': all(x in helper for x in ['!rejection.exposedOutput','!userDidCancel','!pendingModelSwitch','sessionId == sid','compactionContinuationEpoch == epoch','authRevision == revision','binding(for: sid) == binding','instance(for: instance.id) == instance','await run.ownsTurn()']),
      'success_and_progress_before_retry': 'outcome == .success, measureOutboundContextTokens() < sizeBefore' in helper and 'try Task.checkCancellation()' in helper,
      'no_reexecute_or_new_run_in_helper': not any(x in helper for x in ['executeSingleToolUse','resume(', 'runAgentLoop(', 'send(', 'Task {']),
      'fallback_preserves_capacity': fallback.count('if error is ProviderContextCapacityRejection { throw error }')==2 and 'failure.exposedOutput = failure.exposedOutput || emitted' in agent,
    }
    assert all(checks.values()), checks
    decls='\n'.join(declaration(api,s) for s in ['enum ProviderChatAPIFormat:','enum ProviderChatAPIError:','struct ProviderChatEndpointRejection:','struct ProviderClientAdmissionRejection:','struct ProviderChatAPINoReplayFailure:','final class ProviderChatAPIBudget:'])
    context=declaration(api,'final class ProviderChatAPIContext:')
    budget=declaration(engine,'final class ProviderTurnTaskBudget:')
    task_scope = '\n'.join(next(line for line in engine.splitlines() if line.strip() == declaration_line) for declaration_line in (
        '@TaskLocal static var current: ProviderTurnRun?', '@TaskLocal static var isRecoverySummary = false'))
    checks['capacity_summary_scope_is_task_local'] = all(line in helper for line in (
        'ProviderTurnRun.$isRecoverySummary.withValue(true)', 'ProviderTurnRun.$current.withValue(nil)'))
    run_state='\n'.join(extract.function(engine,s) for s in ['    func workingChatFormat(', '    func acceptWorkingChatFormat(', '    func reserveFormatCorrection(', '    func hasCorrectedToolTail(', '    func hasStreamEvents('])
    pair_helpers='\n'.join(extract.function(agent,s) for s in ['    private static func replayKey(', '    private static func capChatId(', '    private static func completedToolHistory('])
    pair_helpers=next(x for x in agent.splitlines() if x.startswith('    private static let maxChatCompletionsIdLength = '))+'\n'+pair_helpers
    checks['key_rebuild_shares_provisional_only']=all(t in context for t in ['ProviderTurnRun.current?.workingChatFormat(scope)','ProviderTurnRun.current?.acceptWorkingChatFormat(format.rawValue, scope: scope)'])
    checks['key_capacity_never_parked']= 'if var capacity = error as? ProviderContextCapacityRejection' in events
    ticket_bridge=extract.function(vm,'    func armContextCapacityResume(')
    stream_events='\n'.join(declaration(events,s) for s in ['enum AgentStreamEvent:', 'enum AgentBlockStart:'])
    checks['real_private_ticket_bridge']='armContextCapacityResume()' in helper and 'private func armCompactionResume(' in vm and 'armCompactionResume()' in ticket_bridge
    numbers=declaration((IOS/'Providers/ProviderCapacityRecovery.swift').read_text(),'enum ProviderCapacityNumbers {')
    messages='\n'.join(declaration(events,s) for s in ['enum AgentContentPart:', 'struct ReasoningEcho:', 'struct AgentMessage:'])
    stream_events+='\n'+'\n'.join(declaration(events,s) for s in ['enum AgentStopReason:', 'struct ToolCallMetadata:'])
    decls+='\n'+declaration(engine,'struct ProviderTurnLimitRejection:')
    shared='import CoreFoundation\n'+'\n'.join([numbers,capacity,messages])
    checks['scope_before_budget_and_after_compaction']=(
        helper.count('await originIsCurrent()')==2 and
        helper.index('await originIsCurrent()') < helper.index('taskBudget.takeRecovery()') <
        helper.index('await compactBefore(') < helper.rindex('await originIsCurrent()') < helper.index('guard outcome == .success')
        and 'rejection.originIsCurrent = { await context.validate() }' in raw)
    checks['only_clean_finish_persists']=all(s in negotiated for s in (
        'case .endTurn: completed = !sawTool','case .maxTokens: completed=false',
        'case .toolCallComplete:', 'try? await context.record(format)'))
    checks['no_replay_after_exposure_or_correction']=(
        'else if exposedEvents || corrected {continuation.finish(throwing:ProviderChatAPINoReplayFailure(underlying: error))}' in negotiated
        and 'error is ProviderChatAPINoReplayFailure' in events and fallback.count('error is ProviderChatAPINoReplayFailure')==2)
    checks['owner_pairing_prior_output_and_full_id']=all(s in negotiated+pair_helpers for s in (
        'await run.permitsFormatCorrection(toolTail)', 'await run.ownsTurn()', '!run.hasStreamEvents()',
        'run?.reserveFormatCorrection(context.scope', 'Self.completedToolHistory(messages',
        'pending.isEmpty && !prior.isEmpty', '!priorCalls.contains(key)', 'finishedCalls.insert(key).inserted'))
    checks['one_pre_event_user_correction']=all(s in negotiated for s in (
        'last.role == .user', 'case .toolUse, .toolResult: return true', 'rejection.target != format,budget.take()',
        'throw ProviderChatAPIError.requestScopeChanged'))
    checks['real_tool_event_enum']='case .contentBlockStart(.toolUse):' in negotiated and 'case toolUse(id: String, name: String)' in stream_events and 'toolUseStart' not in negotiated
    persistence=(IOS/'Agent/Chat/AIChatViewModel+Persistence.swift').read_text()
    target=extract.function(comp,'    func budgetCompactionTarget(')
    pairing=extract.function(persistence,'    static func pairingKey(')
    outcome=declaration(comp,'    enum CompactionOutcome:')
    checks['real_prefix_and_tool_pairing']=all(s in target for s in (
        'agentHistory[..<start]', 'guard pending.isEmpty', 'Self.pairingKey(id)', 'start - 1'))
    assert all(checks.values()),checks
    sources={}
    for name,values in {
       'api_capacity_20261213.swift':{'CAPACITY_TYPE':shared,'CAPACITY_TASK_SCOPE':task_scope,'TASK_BUDGET':budget,'CAPACITY_TARGET':'\n'.join([outcome,pairing,target,extract.function(comp,'    func withinTurnCompactionTarget(')]),'CAPACITY_TICKET_BRIDGE':ticket_bridge,'CAPACITY_PAIRING':extract.function(vm,'    func compactionResumeToolsArePaired('),'RECOVER_HELPER':helper},
       'api_format_task_20261213.swift':{'API_DECLARATIONS':shared+'\n'+decls,'API_CONTEXT':context,'API_RUN_STATE':run_state,'API_STREAM_EVENTS':stream_events,'FORMAT_PAIR_HELPERS':pair_helpers,'NEGOTIATED_METHOD':negotiated},
    }.items():
        text=(ROOT/'scripts/fixtures'/name).read_text()
        for label,actual in values.items():
            token='/* '+label+' */';assert text.count(token)==1; text=text.replace(token,actual)
        assert not re.search(r'/\* (?:API_|RECOVER_|TASK_|CAPACITY_|NEGOTIATED_)',text)
        assert all(text.count(actual)==1 for actual in values.values()), 'production excerpt missing/duplicated: '+name
        sources[name]=text
    checks['strict_native_fixtures']=(
        'precondition(labels.count==28 && assertions==63)' in sources['api_capacity_20261213.swift'] and
        'precondition(labels.count==28 && assertions==49)' in sources['api_format_task_20261213.swift'] and
        'precondition(labels.count==37 && assertions==58)' in sources['api_format_task_20261213.swift'])
    assert all(checks.values()), checks
    return checks,sources,helper,negotiated


def main():
    p=argparse.ArgumentParser();p.add_argument('--source-only',action='store_true');p.add_argument('--require-native',action='store_true');p.add_argument('--result',type=Path);a=p.parse_args()
    checks,sources,helper,negotiated=build()
    result={'source':'PASS','contracts':checks,'native':'NOTRUN','device_tested':False,'real_requests':0,
            'harness_sha256':{n:hashlib.sha256(s.encode()).hexdigest() for n,s in sources.items()}}
    rc=0 if a.source_only else 1
    if a.result:
        logs=a.result.parent/(a.result.stem+'-logs');logs.mkdir(parents=True,exist_ok=True)
        for name,s in sources.items():(logs/name).write_text(s)
    swift=shutil.which('swiftc')
    if not a.source_only or a.require_native:
        if not swift:result['reason']='NATIVE_NOTRUN: swiftc unavailable; source checks are not runtime proof'
        else:
            result['native']='FAIL'
            if a.result:a.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
            with tempfile.TemporaryDirectory(prefix='two-issues-') as tmp:
                tmp=Path(tmp); logs=logs if a.result else tmp
                for version in ('5','6'):
                    for name,source in sources.items():
                        label='swift'+version+'-'+name.removesuffix('.swift');f=tmp/'fixture.swift';exe=tmp/'run'
                        compile_files=[str(f)]
                        if 'capacity' in name:
                            # Match the App's file boundary: the private ticket method
                            # lives with its bridge; recovery is compiled in another file.
                            assert source.count(helper)==1
                            f.write_text(source.replace(helper,'',1))
                            extension=tmp/'CapacityRecovery.swift'
                            extension.write_text('import Foundation\nextension CapacityVM {\n'+helper+'\n}\n')
                            compile_files.append(str(extension))
                        else:f.write_text(source)
                        for stage,command in [('build',[swift,'-swift-version',version,'-parse-as-library',*compile_files,'-o',str(exe)]),('run',[str(exe)])]:
                            r=subprocess.run(command,capture_output=True,text=True,timeout=120)
                            (logs/(label+'-'+stage+'.log')).write_text(r.stdout+r.stderr)
                            assert r.returncode==0,'inspect '+label+'-'+stage
                            if stage=='run':
                                marker='CAPACITY_HELPER_NATIVE_PASS cases=28 assertions=63' if 'capacity' in name else 'FORMAT_TASK_NATIVE_PASS cases=28 assertions=49'
                                assert r.stdout.splitlines().count(marker)==1
                                if name.startswith('api_format_task_'):
                                    assert r.stdout.splitlines().count('FORMAT_TOOL_TAIL_PASS cases=9 assertions=9') == 1
                                if 'capacity' in name:
                                    assert r.stdout.splitlines().count('CAPACITY_SINGLE_TURN_PASS cases=3') == 1
                result['native']='PASS_SWIFT5_SWIFT6';rc=0
    if a.result:a.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps(result,ensure_ascii=False,indent=2));return rc
if __name__=='__main__':raise SystemExit(main())
