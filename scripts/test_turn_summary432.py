#!/usr/bin/env python3
"""Offline source contracts + production-extracted Swift fixture for 432 turn summary recovery.
No device, network, credentials or real model requests.
Default runs source checks + mutant rejection; --require-native fails if swiftc is absent.
"""
import argparse, hashlib, json, os, re, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'src/ios'
FIXTURE = ROOT / 'scripts/fixtures/turn_summary432.swift'


def read(rel):
    return (IOS / rel).read_text()


def pre_open_recovery_gate(wrapper):
    # Only this loop's pre-open fence counts. Checks after the first event or
    # inside the transient retry path are too late to prevent a stale send.
    start = 'if retried || proactiveCompacted || run.hasSummaryRecovery() {'
    end = 'let stream: AsyncThrowingStream<AgentStreamEvent, Error>'
    expected = [
        'try Task.checkCancellation()',
        'guard await context.validate() else { throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.scopeChanged) }',
        start,
        'guard await run.enabled(), await run.ownsTurn() else {',
        'lifecycle.cancel("scope_invalidated")',
        'throw (failure ?? ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false)).stopped(.scopeChanged)',
        '}', '}',
    ]
    loop = wrapper.partition('while true {')[2]
    before, found, after = loop.partition(end)
    lines = [line.strip() for line in before.splitlines() if line.strip()]
    return (bool(found) and wrapper.count(start) == 1 and before.count('await run.ownsTurn()') == 1
            and lines[-len(expected):] == expected and 'stream = try await' not in before
            and 'stream = try await streamResponsesAPI(' in after)


def summary_fallback_is_task_local(summary):
    branch = re.search(r'if ProviderTurnRun\.isRecoverySummary \{([^{}]*)\} else \{([^{}]*)\}', summary)
    return (
        summary.count('let candidates = compactFallbackCandidates(startingAt: primary, run: run)') == 1
        and summary.count('noteEffectiveEntry(') == 1
        and branch is not None
        and 'noteEffectiveEntry(' not in branch.group(1)
        and 'active task provider unchanged' in branch.group(1)
        and 'noteEffectiveEntry(entry.id)' in branch.group(2)
        and 'catch let error as ProviderClientAdmissionRejection' in summary
        and 'catch let error as CompactSummaryFailure where ProviderTurnRun.isRecoverySummary && error != .refused' in summary
    )


def contracts(vm=None, comp=None, agent=None, raw=None, engine=None, cap=None):
    vm = vm if vm is not None else read('Agent/Chat/AIChatViewModel.swift')
    comp = comp if comp is not None else read('Agent/Chat/AIChatViewModel+Compaction.swift')
    agent = agent if agent is not None else read('Providers/OpenAI/OpenAIAgentProvider.swift')
    raw = raw if raw is not None else read('Providers/OpenAI/OpenAIProvider.swift')
    engine = engine if engine is not None else read('Providers/ProviderTurnCompaction.swift')
    cap = cap if cap is not None else read('Providers/ProviderCapacityRecovery.swift')

    vm_run = vm.split('        let learnedRun = ProviderTurnRun(', 1)[1].split('        activeTurnRecoveryRun = learnedRun', 1)[0]
    wrapper = agent.split('    func streamAgentMessageClamped(', 1)[1].split('    /// Request-only history continuation.', 1)[0]
    raw_parse = raw.split('ProviderContextCapacityRejection.parse(', 1)[1].split('ProviderChatEndpointRejection.target(', 1)[0]
    gen_summary = comp.split('    private func generateCompactSummary(', 1)[1].split('    /// One compact attempt', 1)[0]

    return {
        'main_loop_uses_summary_not_json_repacking': (
            'usesContinuation: false' in vm_run
            and 'historyTokens: { ContextSizeMeter.estimateTokens($0) }' in vm_run
            and 'mayRetryTransient: { ProviderRequestFailure.mayRetryBeforeFirstEvent($0) }' in vm_run
        ),
        'independent_turn_limit_switch_only': (
            'ProviderTurnLimitPreferences().enabled' in vm_run
            and 'self.autoCompactEnabled' not in vm_run
        ),
        'summary_checks_safe_cut_tools_fingerprint_epoch_readback_tokens': all(tok in vm_run for tok in [
            'self.compactionResumeToolsArePaired()',
            'anchorIndex < taskIndex',
            'ProviderTaskHistoryFingerprint.make(self.agentHistory[historyStart...])',
            'ProviderMultiKeyManager.shared.primaryKeyEpoch(for: summaryInstanceId) == primaryEpoch',
            'ChatStore.shared.getCompactMarker(id: marker.id)',
            'persisted.sessionId == learnedSession',
            'afterTokens < beforeTokens, measuredAfter < beforeMeasurement.measured',
            'ProviderTurnRun.count(history) < before',
        ]),
        'summary_recovery_fallback_never_adopts': summary_fallback_is_task_local(gen_summary),
        'raw_classifies_turn_limit_even_when_switch_off': (
            'if var rejection = ProviderTurnLimitRejection.parse(status: statusCode, body: body)' in raw_parse
            and 'rejection.httpStatus = statusCode' in raw_parse
            and 'turnRun.enabled()' not in raw_parse
        ),
        'pre_open_recovery_gate_order_and_scope': pre_open_recovery_gate(wrapper),
        'wrapper_guards_spent_recovery_and_token_reduction': (
            'if run.hasSpentRecovery() {' in wrapper
            and 'ProviderTurnRun.count(reduced) < ProviderTurnRun.count(history) && run.historyTokens(reduced) < run.historyTokens(history)' in wrapper
            and wrapper.count('ProviderTurnRun.count(reduced) < ProviderTurnRun.count(history) && run.historyTokens(reduced) < run.historyTokens(history)') == 2
        ),
        'wrapper_enforces_complete_reply_or_paired_tools_and_owns_turn': all(tok in wrapper for tok in [
            'exposed = true; emitted = true',
            'run.noteStreamEvent()',
            'let completeTools = toolEnd && !completed && !abnormalStop && toolStarts > 0 && toolStarts == toolCompletions',
            'guard !abnormalStop, (completed && content) || completeTools else {',
        ]),
        'wrapper_bounded_same_provider_transient_retry_and_no_replay_envelope': all(tok in wrapper for tok in [
            'if !exposed, run.mayRetryTransient(error),',
            'let attempt = run.taskBudget.takeTransientRetry()',
            'let noReplay = ProviderChatAPINoReplayFailure(underlying: error, exposedOutput: emitted)',
            'throw recovering ? noReplay.recovering(afterTurnRejection: failure != nil, exposedOutput: emitted,',
            'continuation.finish(throwing: ProviderChatAPINoReplayFailure(underlying: error)\n                            .recovering(afterTurnRejection: failure != nil, exposedOutput: emitted, httpStatus: status))',
        ]),
        'summary_recovery_keeps_tool_ledger_active_across_streams': all(tok in engine for tok in [
            'private var summaryRecoveryActive = false',
            'rewritingStream = summaryRecoveryActive',
            'if reduced != nil { markSummaryRecovery() }',
        ]),
        'capacity_diagnoses_429_and_unwraps_no_replay_without_unlocking_retry': (
            'if let failure = error as? ProviderChatAPINoReplayFailure { return kind(failure.underlying) }' in cap
            and 'case .rateLimited: return "rate_limit"' in cap
            and 'error is ProviderChatAPINoReplayFailure { return false }' in cap
            and 'if let failure = error as? ProviderChatAPINoReplayFailure { return underlying(failure.underlying) }' in cap
        ),
    }


def mutants():
    vm = read('Agent/Chat/AIChatViewModel.swift')
    comp = read('Agent/Chat/AIChatViewModel+Compaction.swift')
    agent = read('Providers/OpenAI/OpenAIAgentProvider.swift')
    raw = read('Providers/OpenAI/OpenAIProvider.swift')
    engine = read('Providers/ProviderTurnCompaction.swift')
    cap = read('Providers/ProviderCapacityRecovery.swift')
    gate = 'guard await run.enabled(), await run.ownsTurn() else {'
    active = 'if retried || proactiveCompacted || run.hasSummaryRecovery() {'
    cases = [
        ('sync-autoclosure-await', 'agent', gate, 'if !(await run.enabled()) || !(await run.ownsTurn()) {'),
        ('skip-enable', 'agent', gate, 'guard await run.ownsTurn() else {'),
        ('skip-owner', 'agent', gate, 'guard await run.enabled() else {'),
        ('check-owner-first', 'agent', gate, 'guard await run.ownsTurn(), await run.enabled() else {'),
        ('gate-ordinary-request', 'agent', active, 'if true {'),
        ('skip-tool-followup', 'agent', active, 'if retried || proactiveCompacted {'),
        ('skip-proactive', 'agent', active, 'if retried || run.hasSummaryRecovery() {'),
        ('skip-reactive', 'agent', active, 'if proactiveCompacted || run.hasSummaryRecovery() {'),
        ('drop-cancel-origin', 'agent', 'lifecycle.cancel("scope_invalidated")', 'lifecycle.cancel("unknown")'),
        ('discard-original-rejection', 'agent', 'throw (failure ?? ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false)).stopped(.scopeChanged)', 'throw ProviderTurnLimitRejection(limit: nil, confirmedServerRejection: false).stopped(.scopeChanged)'),
        ('re-enable-json-repack', 'vm', 'usesContinuation: false', 'usesContinuation: true'),
        ('couple-to-autoCompactEnabled', 'vm', 'ProviderTurnLimitPreferences().enabled,\n                  self.sessionId == learnedSession', 'self.autoCompactEnabled,\n                  self.sessionId == learnedSession'),
        ('drop-token-reduction-in-vm', 'vm', 'afterTokens < beforeTokens, measuredAfter < beforeMeasurement.measured', 'true'),
        ('allow-recovery-model-adoption', 'comp', 'if ProviderTurnRun.isRecoverySummary {\n                        logger.info', 'if false {\n                        logger.info'),
        ('hide-turn-limit-when-switch-off', 'raw', 'if var rejection = ProviderTurnLimitRejection.parse(status: statusCode, body: body) {', 'if let turnRun = ProviderTurnRun.current, await turnRun.enabled(), var rejection = ProviderTurnLimitRejection.parse(status: statusCode, body: body) {'),
        ('drop-preflight-token-guard', 'agent', 'guard ProviderTurnRun.count(reduced) < ProviderTurnRun.count(history) && run.historyTokens(reduced) < run.historyTokens(history) else { throw preflight.stopped(.notReduced) }', 'guard ProviderTurnRun.count(reduced) < ProviderTurnRun.count(history) else { throw preflight.stopped(.notReduced) }'),
        ('allow-outer-replay-after-summary', 'agent', '                            let noReplay = ProviderChatAPINoReplayFailure(underlying: error, exposedOutput: emitted)\n                            if followingTool { throw noReplay.afterSummaryToolStep(exposed: emitted, status: httpStatus(error)) }\n                            throw recovering ? noReplay.recovering(afterTurnRejection: failure != nil, exposedOutput: emitted,\n                                stage: stage, httpStatus: httpStatus(error)) : noReplay', '                            throw error'),
        ('drop-tool-ledger-across-streams', 'engine', 'rewritingStream = summaryRecoveryActive', 'rewritingStream = false'),
        ('unlock-no-replay-retry', 'cap', 'if error is CancellationError || error is ProviderContextCapacityRejection || error is ProviderChatAPINoReplayFailure { return false }', 'if error is CancellationError || error is ProviderContextCapacityRejection { return false }'),
    ]
    base = dict(vm=vm, comp=comp, agent=agent, raw=raw, engine=engine, cap=cap)
    rejected = {}
    for name, key, old, new in cases:
        assert base[key].count(old) == 1, f'unique anchor required: {name}'
        mod = dict(base)
        mod[key] = base[key].replace(old, new, 1)
        rejected[name] = not all(contracts(**mod).values())
    assert all(rejected.values()), rejected
    return rejected


def build_harness():
    from test_turn_compaction_20261127 import harness as base_harness
    # Extract verbatim production engine, wrapper and ProviderRequestFailure.
    engine = read('Providers/ProviderTurnCompaction.swift')
    agent = read('Providers/OpenAI/OpenAIAgentProvider.swift')
    cap = read('Providers/ProviderCapacityRecovery.swift')
    from test_turn_continuation_runtime_20261212 import wrapper_errors
    from test_turn_retry_entry_20261212 import declaration
    eng_part = engine.split('@MainActor\nenum ProviderTurnCompaction', 1)[0]
    eng_part = eng_part.replace('static let shared = ProviderTurnHistory()',
                                'static let shared = ProviderTurnHistory(defaults: UserDefaults(suiteName: "TurnSummary432.isolated")!)')
    eng_part += '\nfinal class ProviderTurnOpenGate' + engine.split('final class ProviderTurnOpenGate', 1)[1]
    eng_part += wrapper_errors(capacity=True)
    eng_part += '\n' + declaration(cap, 'enum ProviderRequestFailure {') + '\n'
    wrapper = '    func streamAgentMessageClamped(' + agent.split('    func streamAgentMessageClamped(', 1)[1].split('    /// Request-only history continuation.', 1)[0]
    fixture = FIXTURE.read_text()
    from test_turn_continuation_runtime_20261212 import with_cancellation_case
    fixture = with_cancellation_case(fixture)
    assert fixture.count('/* ACTUAL_ENGINE */') == 1 and fixture.count('/* ACTUAL_WRAPPER */') == 1
    out = fixture.replace('/* ACTUAL_ENGINE */', eng_part).replace('/* ACTUAL_WRAPPER */', wrapper)
    assert '/* ACTUAL_' not in out
    return out


def stream_limit_contracts():
    api = read('Providers/ProviderChatAPI.swift')
    raw = read('Providers/OpenAI/OpenAIProvider.swift')
    agent = read('Providers/OpenAI/OpenAIAgentProvider.swift')
    helper = api.split('enum ProviderStreamLimitRejection {', 1)[1].split('enum ProviderChatAPIError:', 1)[0]
    bridge = raw.split('    func streamLimitRejection(', 1)[1].split('    func mapError(', 1)[0]
    return {
        'sse_actual_payload_bound': '(1...16_384).contains(payloadBytes)' in helper,
        'sse_reuses_strict_error_evidence': 'ProviderTurnLimitRejection.parseError(error)' in helper and 'ProviderContextCapacityRejection.matchesError(error)' in helper,
        'sse_not_fake_http400': 'rejection.httpStatus = 200' in helper and 'status: 400' not in helper and 'status: 400' not in bridge,
        'sse_request_origin_and_active_run': 'allowCapacity: ProviderTurnRun.current != nil' in bridge and 'capacity.originIsCurrent = { await context.validate() }' in bridge,
        'sse_capacity_exposure_preserved_in_both_wrappers': 'capacity.exposedOutput = capacity.exposedOutput || emitted' in agent and 'failure.exposedOutput = failure.exposedOutput || emitted' in agent,
        'sse_three_real_consumers': raw.count('self.streamLimitRejection(in: event, payloadBytes: payload.utf8.count, responses: !useChat)') == 1 and all(agent.count('self.provider.streamLimitRejection(in: event, payloadBytes: payload.utf8.count, responses: '+route+')') == 1 for route in ('false','true')),
        'sse_types_survive_mapping': agent.count('?? (error as? ProviderContextCapacityRejection).map { $0 as Error }') == 2 and '?? (error as? ProviderContextCapacityRejection).map { $0 as Error }' in raw,
    }


def stream_limit_harness():
    from test_turn_retry_entry_20261212 import declaration
    api = read('Providers/ProviderChatAPI.swift')
    engine = read('Providers/ProviderTurnCompaction.swift')
    capacity = read('Providers/ProviderCapacityRecovery.swift')
    actual = '\n'.join([declaration(engine, 'struct ProviderTurnLimitRejection:'),
        declaration(api, 'struct ProviderContextCapacityRejection:'),
        declaration(capacity, 'enum ProviderCapacityNumbers {'),
        declaration(api, 'enum ProviderStreamLimitRejection {')])
    return 'import Foundation\nimport CoreFoundation\n' + actual + r'''
@MainActor @main struct StreamLimitFixture {
    static var checks = 0
    static func check(_ value: Bool) { precondition(value); checks += 1 }
    static func envelopes(_ error: [String: Any]) -> [[String: Any]] {
        var top = error; top["type"] = "error"
        return [["error":error], ["type":"response.failed", "response":["status":"failed", "error":error]], top]
    }
    static func main() {
        let turn: [String: Any] = ["code":"session_turn_limit_exceeded", "message":"current conversation limit", "limit":100]
        let capacity: [String: Any] = ["code":"context_length_exceeded", "message":"maximum context length is 320000 tokens"]
        for responses in [false, true] {
            for event in envelopes(turn) {
                let error = ProviderStreamLimitRejection.parse(event:event, payloadBytes:256, responses:responses, allowCapacity:true)
                check(error is ProviderTurnLimitRejection)
                let parsed = error as! ProviderTurnLimitRejection
                check(parsed.limit == 100 && parsed.httpStatus == 200 && parsed.responses == responses && !parsed.exposedOutput)
            }
            for event in envelopes(capacity) {
                let error = ProviderStreamLimitRejection.parse(event:event, payloadBytes:256, responses:responses, allowCapacity:true)
                check((error as? ProviderContextCapacityRejection)?.limitTokens == 320000)
                check(ProviderStreamLimitRejection.parse(event:event, payloadBytes:256, responses:responses, allowCapacity:false) == nil)
            }
            let negatives: [[String: Any]] = [
                ["error":["code":"insufficient_quota", "message":"100 turns"]],
                ["error":["code":"rate_limit_exceeded", "message":"100 turns"]],
                ["error":["code":"output_limit", "message":"max_output_tokens"]],
                ["error":["type":"invalid_request_error", "message":"this output may reach 100 turns"]],
                ["error":["message":"100 turns"]],
                ["type":"response.incomplete", "response":["incomplete_details":["reason":"max_output_tokens"]]],
                ["type":"response.output_text.delta", "delta":"context_length_exceeded"],
                ["type":"response.output_text.delta", "error":turn],
                ["choices":[["delta":["content":"session_turn_limit_exceeded"]]]]
            ]
            for event in negatives { check(ProviderStreamLimitRejection.parse(event:event, payloadBytes:256, responses:responses, allowCapacity:true) == nil) }
        }
        let body = "{\"error\":{\"code\":\"session_turn_limit_exceeded\",\"limit\":100}}"
        check(ProviderTurnLimitRejection.parse(status:200, body:body) == nil)
        check(ProviderTurnLimitRejection.parse(status:400, body:body)?.limit == 100)
        let capBody = "{\"error\":{\"code\":\"context_length_exceeded\"}}"
        check(!ProviderContextCapacityRejection.matches(status:200, body:capBody))
        check(ProviderContextCapacityRejection.matches(status:400, body:capBody))
        for size in [0,16385,1000000] { check(ProviderStreamLimitRejection.parse(event:["error":turn],payloadBytes:size,responses:true,allowCapacity:true) == nil) }
        check(ProviderStreamLimitRejection.parse(event:["error":turn],payloadBytes:16384,responses:true,allowCapacity:true) is ProviderTurnLimitRejection)
        print("STREAM_LIMIT_RECOVERY_PASS checks=\(checks)")
    }
}
'''


def validate_receipt(output):
    # 28 original checks + 2x3 capacity exposure/budget propagation checks.
    receipts = [line for line in output.splitlines() if line.startswith('TURN_SUMMARY432_PASS')]
    assert receipts == ['TURN_SUMMARY432_PASS checks=34'], receipts
    return receipts[0]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--require-native', action='store_true')
    p.add_argument('--result', type=Path)
    args = p.parse_args()
    c = contracts()
    c.update(stream_limit_contracts())
    assert all(c.values()), [k for k, v in c.items() if not v]
    m = mutants()
    src = build_harness()
    stream_src = stream_limit_harness()
    res = {
        'status': 'SOURCE_PASS',
        'native': 'NOTRUN',
        'source_contracts': c,
        'source_mutants_rejected': m,
        'harness_sha256': hashlib.sha256(src.encode()).hexdigest(),
        'harness_bytes': len(src.encode()),
    }
    compiler = shutil.which('swiftc')
    if compiler:
        with tempfile.TemporaryDirectory(prefix='turn-summary-432-') as td:
            sp = Path(td) / 'main.swift'; bp = Path(td) / 'run'
            sp.write_text(src)
            for ver in ('5', '6'):
                subprocess.run([compiler, '-swift-version', ver, '-parse-as-library', str(sp), '-o', str(bp)], check=True, timeout=180)
                run = subprocess.run([str(bp)], capture_output=True, text=True, check=True, timeout=120)
                res.setdefault('native_receipts', {})[ver] = validate_receipt(run.stdout)
                sp.write_text(stream_src)
                subprocess.run([compiler, '-swift-version', ver, '-parse-as-library', str(sp), '-o', str(bp)], check=True, timeout=120)
                stream_run = subprocess.run([str(bp)], capture_output=True, text=True, check=True, timeout=45)
                assert stream_run.stdout.strip() == 'STREAM_LIMIT_RECOVERY_PASS checks=50', stream_run.stdout
                res.setdefault('stream_limit_receipts', {})[ver] = stream_run.stdout.strip()
                sp.write_text(src)
        res['status'] = 'PASS'
        res['native'] = 'PASS'
        rc = 0
    else:
        res['reason'] = 'swiftc unavailable; source contracts only, not Swift runtime proof'
        rc = 77 if (args.require_native or os.environ.get('V64R_REQUIRE_SWIFT') == '1') else 0
    # Mandatory 432 error-preservation gate runs alongside summary recovery without
    # modifying frozen workflow commands.
    import test_error_preservation432 as err_gate
    err_result_path = (args.result.parent / 'error-preservation432.json') if args.result else None
    err_harness_path = (args.result.parent / 'error-preservation432.swift') if args.result else None
    err_res, err_rc = err_gate.run_suite(
        result_path=err_result_path,
        emit_harness=err_harness_path,
        require_native=args.require_native,
    )
    res['error_preservation432'] = {
        'status': err_res['status'],
        'native': err_res['native'],
        'contracts': len(err_res['contracts']),
        'mutants': len(err_res['mutants_rejected']),
        'harness_sha256': err_res['harness_sha256'],
    }
    if err_rc and not rc:
        rc = err_rc
    if args.result:
        args.result.parent.mkdir(parents=True, exist_ok=True)
        args.result.write_text(json.dumps(res, indent=2) + '\n')
    print(json.dumps({'status': res['status'], 'native': res['native'], 'contracts': len(c), 'mutants': len(m), 'error_preservation': res['error_preservation432']['status']}, sort_keys=True))
    return rc


if __name__ == '__main__':
    raise SystemExit(main())
