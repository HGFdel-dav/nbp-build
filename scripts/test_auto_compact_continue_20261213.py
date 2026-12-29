#!/usr/bin/env python3
"""Offline production-extract bridge. Never substitutes Python for Swift.
--require-native --result PATH is the CI contract. Missing swiftc: NOTRUN/1.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import test_compact_resume_20261212 as resume
import test_turn_continuation_runtime_20261212 as runtime
import test_turn_retry_entry_20261212 as retry

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'src/ios'
FIXTURE = ROOT / 'scripts/fixtures/auto_compact_continue_20261213.swift'

def between(text, start, end):
    assert text.count(start) == 1, start
    tail = text[text.index(start):]
    assert end in tail, end
    return tail[:tail.index(end)]

def vm_fragments(vm, compact, persist, sse, fallback):
    return {
        'OWNER': resume.function(fallback, '    func ordinaryRunIsCurrent('),
        'ORDINARY_TYPES': between(fallback, '    final class ImageSubmission {', '    func ordinaryStep('),
        'ORDINARY_STEP': resume.function(fallback, '    func ordinaryStep('),
        'RETRY_LOCALS': (
            between(vm, '            let step = ordinaryStep(group: activeGroupId, entryID: activeEntryId, message: messages[msgIdx])',
                    '            var streamResult: StreamResult') +
            between(vm, '            var ordinaryResends = 0', '            var uncommittedDraft: [AssistantBlock] = []')
        ),
        'LOOP_BUDGET': between(vm, '        var turnCount = taskBudget.turns', '        // [T-chat-auto-compact-inloop]'),
        'LOOP_HEADER': between(vm, '        let turnCap = helperConfig?.maxTurns ?? Self.maxAgentTurns', '            // [T-ios-switch-model-next-request]'),
        'INLINE': between(vm, '            let safetyVerdict = checkContextBeforeSend(site: "in-loop")', '            CrashReporter.shared.setLastAPI'),
        'LEDGER': resume.function(vm, '            if (learnedRun.isRewritingStream() || learnedRun.hasCorrectedToolTail() || ordinaryResends > 0), !toolEntries.isEmpty {'),
        'NO_TOOLS': resume.function(vm, '            guard !toolEntries.isEmpty else {'),
        'TOOLS': between(vm, '            let deferredAssistantRaw = await buildRawMessage(assistantMessage, thoughtSignatures: sigMap)', '\n        // hitTurnLimit stays true only when the while-condition itself failed'),
        'TURN_LIMIT': resume.function(vm, '        if hitTurnLimit, msgIdx >= 0, msgIdx < messages.count {'),
        'PAIRING_KEY': resume.function(persist, '    static func pairingKey('),
        'DONE': between(sse, '                if let prior = result.stopReason, prior != .endTurn, reason == .endTurn {', '\n            }\n        }'),
        'TOOL_COLLECT': next(line for line in sse.splitlines() if line.startswith('                result.toolEntries.append(')),
        'RESUME_WRAPPER': resume.function(vm, '    private func runAgentLoop(resumingAt'),
        'RESUME_REGION': resume.section(vm, '    // BEGIN COMPACTION RESUME', '    // END COMPACTION RESUME'),
        'USER_BUBBLE': resume.function(vm, '    static func isUserBubbleEntry('),
        'TARGET': resume.function(compact, '    func budgetCompactionTarget(') + '\n\n' + resume.function(compact, '    func withinTurnCompactionTarget('),
    }

def build():
    # Even with no compiler, generate and validate the same Swift as the native gate.
    sources = runtime.routing_sources(IOS)
    vm, fallback, sse, agent, raw, engine, persist = sources
    compact = resume.COMPACT.read_text()
    codec = (IOS/'Providers/ProviderTurnContinuationCodec.swift').read_text()
    checks = resume.contracts(vm, compact, persist)
    checks.update(resume.safety_review(vm, compact, persist))
    checks.update(resume.manual_and_divider_checks(vm, compact, persist))
    checks.update(runtime.contracts(engine, agent, raw))
    # Complete output is owned by the live run; scope authorizes future requests
    # and learning, not destruction of an already-complete answer. Retain all
    # pairing/end/Stop gates, adapting only the historical learning veto.
    complete = agent.split('let completeText =', 1)[1].split('continuation.finish(); return', 1)[0]
    checks['all_complete_and_valid_before_notice'] = (all(x in complete for x in [
        'guard !abnormalEnd, completeText || completeTools', 'guard await run.ownsTurn()',
        'let scopeValid = await context.validate()', 'if scopeValid, await run.enabled(), let observation',
        'context.verify(observation, count: reduced.after, run: run, continuation: true)',
        'if scopeValid { recorded = await run.reportContinuation(', 'terminal = "restored"'])
        and complete.count('guard await run.ownsTurn()') == 2
        and complete.count('try Task.checkCancellation()') == 2
        and 'guard valid else' not in complete)
    checks.update(runtime.routing_checks(*sources))
    automatic = resume.function(vm, '    private func resume(afterCompaction: Bool,')
    wrapper = resume.function(vm, '    private func runAgentLoop(resumingAt')
    checks.update({
        'explicit_inherited_budget_not_slot': 'compactionHandoffBudget' not in vm and 'inheritedTaskBudget: ticket.taskBudget' in vm,
        'automatic_missing_budget_refused': 'guard !afterCompaction || inheritedTaskBudget != nil' in automatic,
        'budget_captured_before_waits': 'let automaticTaskBudget = afterCompaction ? inheritedTaskBudget : nil' in automatic,
        'token_owned_cleanup_after_catch': 'if activeCompactionTaskToken == taskToken' in wrapper and wrapper.index('defer {') < wrapper.index('        do {'),
        'arm_requires_current_task_token': 'activeCompactionTaskToken == learnedTurnRunToken' in vm,
        'reload_invalidates_before_read': persist.index('suspendCompactionResumeForReload()') < persist.index('let dbMessages = await ChatStore.shared.loadMessages') and '|| hadLiveCompactionTask' in persist and persist.count('restoreCompactionResumeAfterReload()') == 2 and 'ProviderTaskHistoryFingerprint.make(agentHistory[ticket.historyStart..<ticket.historyCount]) == ticket.historyFingerprint' in vm,
        'recovery_and_handoff_budget_shared': 'guard taskBudget.takeRecovery()' in engine and 'ticket.taskBudget.takeHandoff()' in vm,
        'old_receipt_display_only': not any(x in resume.function(vm, '    func restoreTurnContinuationReceipts()') for x in ['resume(', 'canResume =', 'runAgentLoop(', 'armCompactionResume(']),
    })
    actual_engine, branch = runtime.extract(engine, agent)
    support = runtime.FIXTURE.read_text().split('@MainActor\n@main struct TurnContinuationRuntime',1)[0]
    support = support.replace('/* ACTUAL_ENGINE */',actual_engine).replace('/* ACTUAL_BRANCH */',branch).replace('/* ACTUAL_CODEC */',codec)
    # Replace only the explicit synthetic DTO declarations: the product
    # branch/engine and native tests remain verbatim and use real message types.
    from capacity_native_extract_20261214 import product_types, history_fingerprint, scope_boundary
    before = support.index('enum TestRole: Sendable {')
    end = support.index('struct AgentToolDefinition:', before)
    support = support[:before] + product_types() + '\n' + support[end:]
    start = support.index('enum LLMError: Error, Sendable {')
    end = support.index('enum ProviderChatAPIFormat:', start)
    support = support[:start] + retry.declaration((IOS/'Providers/LLMError.swift').read_text(), 'enum LLMError:') + '\n' + support[end:]
    support += '\n' + history_fingerprint() + '\n' + scope_boundary() + '\n'
    support += retry.declaration((IOS/'Providers/ProviderCapacityRecovery.swift').read_text(), 'enum ProviderRequestFailure {') + '\n'
    assert support.count('struct AgentMessage:') == 1 and support.count('enum ProviderTaskHistoryFingerprint {') == 1
    support = support.replace('var rejection = ProviderTurnLimitRejection(limit: 100)', 'var rejection = ProviderTurnLimitRejection(limit: 105)')
    support = support.replace('func error(_ value: String) {}','func error(_ value: String) {}\n    func warning(_ value: String) {}')
    support = support.replace('case oldTool, brokenNetwork, serverBusy','case oldTool, brokenNetwork, serverBusy, toolsThenError')
    support = support.replace('try await fakeRaw(endpoint: "ordinary")','try await fakeRaw(endpoint: "ordinary", messages: messages)').replace('try await fakeRaw(endpoint: "responses")','try await fakeRaw(endpoint: "responses", messages: messages)')
    support = support.replace('private func fakeRaw(endpoint: String)', 'private func fakeRaw(endpoint: String, messages: [AgentMessage])')
    support = support.replace('    let wireBefore: Int\n', '    var onOpen: (@MainActor () -> Void)?\n    var sentResults: [[String]] = []\n    let wireBefore: Int\n')
    support = support.replace('        let after = rewrite ? 4 : wireBefore','''        let body = BridgeWire.body(messages)
        let counted = ProviderTurnContinuationCodec.count(body: body, responses: true)
        var after = counted
        if rewrite {
            after = try ProviderTurnContinuationCodec.rewrite(body, responses: true,
                taskIndices: BridgeWire.users(body)).after
        }
        sentResults.append(BridgeWire.results(messages))
        await onOpen?()''')
    support = support.replace('state.record(before: wireBefore, after: after, rewritten: rewrite)', 'state.record(before: counted, after: after, rewritten: rewrite)')
    support = support.replace('before: wireBefore, after: after))', 'before: counted, after: after))')
    support = support.replace('case .tools, .disableTools, .pendingSwitchTools:', 'case .tools, .disableTools, .pendingSwitchTools, .toolsThenError:')
    support = support.replace('complete("b"); complete("a"); output.yield(.done(.toolUse))','complete("b"); complete("a"); output.yield(.done(.toolUse))\n                if case .toolsThenError = plan { output.finish(throwing: FakeError()); return }')
    fixture = FIXTURE.read_text().replace('/* SUPPORT */',support)
    fragments = vm_fragments(vm,compact,persist,sse,fallback)
    for name, actual in fragments.items():
        marker = '/* ACTUAL_' + name + ' */'
        assert fixture.count(marker) == 1, marker
        fixture = fixture.replace(marker,actual)
    assert '/* ACTUAL_' not in fixture
    # A parse-only pass cannot catch undeclared or duplicate members in extracted Swift.
    for decl in ('func ordinaryRunIsCurrent(', 'func ordinaryStep(', 'func messageSessionId(',
                 'var compactionContinuationEpoch = UUID()', 'func compactionExecutionScope()'):
        assert fixture.count(decl) == 1, 'missing or duplicate bridge binding: ' + decl
    assert fixture.index(fragments['LOOP_HEADER']) < fixture.index(fragments['RETRY_LOCALS']) < fixture.index(fragments['LEDGER'])
    assert not __import__('re').search(r'(?m)^\s*(?:let \w+ = (?:await )?|await )?drain\(', FIXTURE.read_text()), 'bridge must not manually drain a second request'
    return checks, fixture, fragments

def mutation_checks(checks):
    # Source mutants exercise the real contract functions; NOT native proof.
    vm, fallback, sse, agent, raw, engine, persist = runtime.routing_sources(IOS)
    compact = resume.COMPACT.read_text()
    mutants = {
        'anchor_not_strictly_before_task': ('new_marker_before_task', vm.replace('anchorIndex < taskIndex','anchorIndex <= taskIndex')),
        'unbounded_marker': ('new_marker_before_task', vm.replace('marker.version >= 2','marker.version >= 1')),
        'drop_stop_gate': ('queue_and_idle_gate', vm.replace('!Task.isCancelled, !isProcessing, !isCompacting','!isProcessing, !isCompacting')),
        'drop_run_owner': ('ticket_scope_checked', vm.replace('learnedTurnRunToken == ticket.run','true')),
    }
    rejected = {}
    for name,(guard,bad) in mutants.items():
        assert bad != vm
        rejected[name] = not resume.contracts(bad,compact,persist)[guard]
    assert all(rejected.values()), rejected
    return rejected

EXPECTED_CASES = {'turn105_tools_store_auto_next', 'inline_compact_turn200_text',
    'turn200_tools_cap', 'reject_after_thinking', 'reject_after_usage',
    'reject_after_tool_start', 'reject_after_text', 'tools_done_then_stream_tail_error',
    'duplicate_tool', 'incomplete_tool', 'next_request_failure_keeps_tools_and_error',
    'stop_after_receipt_before_dispatch', 'stop_during_batch', 'stop_during_inline_compaction',
    'catch_ticket_then_token_destroyed', 'old_token_cannot_clear_new_task',
    'shared_resume_recovery_and_handoff_budget'}

def validate_receipt(stdout):
    labels = [line.removeprefix('CASE PASS: ') for line in stdout.splitlines() if line.startswith('CASE PASS: ')]
    assert len(labels) == len(set(labels)) == 17 and set(labels) == EXPECTED_CASES, 'missing/duplicate/unknown bridge case'
    assert stdout.splitlines().count('BRIDGE RECEIPT cases=17 assertions=39') == 1, 'missing/wrong assertion receipt'

def logged_run(command, label, logs, result, timeout, *, cwd):
    try:
        completed = subprocess.run(command, capture_output=True, text=True, timeout=timeout, cwd=cwd)
    except subprocess.TimeoutExpired as error:
        for stream in ('stdout', 'stderr'):
            value = getattr(error, stream) or ''
            if isinstance(value, bytes): value = value.decode(errors='replace')
            (logs / (label + '.' + stream + '.log')).write_text(value)
        result.setdefault('processes', {})[label] = {'status':'TIMEOUT'}
        raise
    for stream in ('stdout', 'stderr'):
        (logs / (label + '.' + stream + '.log')).write_text(getattr(completed, stream))
    result.setdefault('processes', {})[label] = {'exit_code': completed.returncode,
        'stdout': str(logs / (label + '.stdout.log')), 'stderr': str(logs / (label + '.stderr.log'))}
    assert completed.returncode == 0, label + ' failed; inspect persisted logs'
    return completed

def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-native',action='store_true')
    parser.add_argument('--source-only',action='store_true')
    parser.add_argument('--result',type=Path)
    parser.add_argument('--emit-harness',type=Path)
    args=parser.parse_args()
    result={'status':'BLOCKED','native':'NOTRUN','native_versions':{},'source_contracts':{},'swift_mutants':'NOTRUN','exit_code':1}
    try:
        if args.source_only and args.require_native:
            raise ValueError('conflicting source/native modes')
        checks, source, fragments = build()
        from test_compaction_progress_20261219 import verify_source
        verify_source()
        if not args.source_only:
            extra = [__import__('sys').executable, str(ROOT/'scripts/test_compaction_progress_20261219.py'), '--require-native']
            if args.result:
                extra += ['--emit-dir', str(args.result.parent/'compaction-progress-20261219')]
            subprocess.run(extra, check=True, timeout=660)
        result['source_contracts']=checks
        result['mutants_rejected']=mutation_checks(checks)
        result['fragments']={k:{'sha256':hashlib.sha256(v.encode()).hexdigest(),'lines':len(v.splitlines())} for k,v in fragments.items()}
        result['harness_sha256']=hashlib.sha256(source.encode()).hexdigest()
        assert all(checks.values()),[k for k,v in checks.items() if not v]
        if args.emit_harness:
            args.emit_harness.parent.mkdir(parents=True,exist_ok=True);args.emit_harness.write_text(source)
        compiler=shutil.which('swiftc')
        if args.source_only and not args.require_native:
            result.update(status='SOURCE_PASS',exit_code=0,reason='source extraction and mutation gates PASS; native explicitly NOTRUN')
        elif not compiler:
            result['reason']='swiftc unavailable; source extraction and mutation checks are not Swift runtime proof'
        else:
            result['native'] = 'FAIL'
            with tempfile.TemporaryDirectory(prefix='auto-compact-bridge-') as tmp:
                swift=Path(tmp)/'bridge.swift'; binary=Path(tmp)/'bridge';swift.write_text(source)
                logs = (args.result.parent / (args.result.stem + '-logs')) if args.result else ROOT / '.auto-compact-native-logs'
                logs.mkdir(parents=True, exist_ok=True)
                for version in ('5','6'):
                    logged_run([compiler,'-swift-version',version,'-parse-as-library',str(swift),'-o',str(binary)], 'swift'+version+'-build', logs, result, 180, cwd=tmp)
                    run = logged_run([str(binary)], 'swift'+version+'-run', logs, result, 90, cwd=tmp)
                    validate_receipt(run.stdout)
                    # Unified gate also executes the real entry/ticket budget
                    # and both resume preflight paths, not only bridge counters.
                    ticket = Path(tmp) / 'ticket.swift'; ticket_bin = Path(tmp) / 'ticket'
                    ticket.write_text(resume.harness(resume.VM.read_text(), resume.COMPACT.read_text(), resume.PERSIST.read_text()))
                    logged_run([compiler,'-swift-version',version,'-parse-as-library',str(ticket),'-o',str(ticket_bin)], 'swift'+version+'-ticket-build', logs, result, 180, cwd=tmp)
                    for ticket_mode in ('core','known-defects','preflight','entry-budget'):
                        probe = logged_run([str(ticket_bin),ticket_mode], 'swift'+version+'-ticket-'+ticket_mode, logs, result, 90, cwd=tmp)
                        assert probe.stdout.splitlines().count('PASS native '+ticket_mode) == 1, 'ticket mode did not finish'
                    result['native_versions'][version]={'status':'PASS','cases':17,'assertions':39,'ticket_modes':4}
                    bad_variants = {
                        'reset_task_turn_budget': source.replace('var turnCount = taskBudget.turns', 'var turnCount = 0'),
                        'break_instead_of_auto_next': source.replace('if stopReason != .toolUse {', 'if true {'),
                    }
                    for name, bad in bad_variants.items():
                        assert bad != source
                        swift.write_text(bad)
                        label = 'swift'+version+'-mutant-'+name
                        logged_run([compiler,'-swift-version',version,'-parse-as-library',str(swift),'-o',str(binary)], label+'-build', logs, result, 180, cwd=tmp)
                        failed = subprocess.run([str(binary)], capture_output=True, text=True, timeout=90,
                                                cwd=tmp)
                        (logs/(label+'.stdout.log')).write_text(failed.stdout)
                        (logs/(label+'.stderr.log')).write_text(failed.stderr)
                        assert failed.returncode != 0, 'native mutant incorrectly accepted: '+name
                        result.setdefault('swift_mutant_results',{})[version+'-'+name]={'status':'REJECTED','exit_code':failed.returncode}
                    swift.write_text(source)
            result.update(status='PASS',native='PASS',swift_mutants='PASS',exit_code=0)
    except Exception as error:
        result['reason']=str(error);result['status']='FAIL'
    if args.result:
        args.result.parent.mkdir(parents=True,exist_ok=True)
        args.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps(result,ensure_ascii=False,indent=2),flush=True)
    print('NATIVE '+result['native']+': '+result.get('reason','Swift 5/6 production bridge executed'),flush=True)
    return result['exit_code']
if __name__=='__main__': raise SystemExit(main())
