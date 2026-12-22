#!/usr/bin/env python3
"""Extract production Swift branch + engine; Python never simulates runtime.
Synthetic local raw boundary only: no HTTP, codec, AI summary or device changes.
Missing swiftc is always NOTRUN/exit 1 (including --require-native).
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
IOS = ROOT / 'src/ios'
FIXTURE = ROOT / 'scripts/fixtures/turn_continuation_runtime_20261212.swift'


def with_cancellation_case(fixture):
    # Only complete the fixture LLMError stub, never change the production wrapper.
    from test_turn_retry_entry_20261212 import declaration
    stub = declaration(fixture, 'enum LLMError:')
    assert 'case cancelled' not in stub
    assert 'case cancelled' in declaration((IOS / 'Providers/LLMError.swift').read_text(), 'enum LLMError:')
    return fixture.replace(stub, stub.replace('{', '{\n    case cancelled\n    ', 1), 1)


def wrapper_errors(*, capacity):
    """Verbatim dependencies of the two wrapper slices, not fixture errors."""
    from test_turn_retry_entry_20261212 import declaration
    api = (IOS / 'Providers/ProviderChatAPI.swift').read_text()
    pieces = [declaration(api, 'struct ProviderClientAdmissionRejection:'),
              declaration(api, 'struct ProviderChatAPINoReplayFailure:')]
    if capacity:
        numbers = (IOS / 'Providers/ProviderCapacityRecovery.swift').read_text()
        pieces += ['import CoreFoundation', declaration(numbers, 'enum ProviderCapacityNumbers {'),
                   declaration(api, 'struct ProviderContextCapacityRejection:')]
    return '\n' + '\n'.join(pieces) + '\n'


def extract(engine, agent):
    # Exclude app configuration dependencies, retain every runtime type/helper.
    before, tail = engine.split('@MainActor\nenum ProviderTurnCompaction {', 1)
    _, helpers = tail.split('// Do not hand a stream to the fixed-index UI consumer', 1)
    actual_engine = before + '\n// Do not hand a stream to the fixed-index UI consumer' + helpers
    # Test storage boundary only; no engine algorithm is rewritten.
    old = 'static let shared = ProviderTurnHistory()'
    assert actual_engine.count(old) == 1
    actual_engine = actual_engine.replace(old, 'static let shared = ProviderTurnHistory(defaults: RuntimeStorage.defaults)')
    # A partial engine slice must never leave the new run budget as a missing
    # fixture dependency. Compile the exact production declaration, not a stub.
    from test_turn_retry_entry_20261212 import declaration
    budget = declaration(engine, 'final class ProviderTurnTaskBudget:')
    assert actual_engine.count(budget) == 1, 'production task budget omitted from engine slice'
    start = agent.index('    func streamAgentMessageClamped(')
    end = agent.index('    private func streamAgentMessageUncompacted(', start)
    numbering = agent[agent.index('    static func syntheticItemID('):agent.index('    private static func capResponsesId(')]
    branch = agent[start:end]
    # The replay helpers moved beside this branch; retain them byte-for-byte.
    for signature in ('    private static func replayKey(', '    private static func pastCalls('):
        assert branch.count(signature) == 1, 'missing replay helper: ' + signature
    actual_engine += wrapper_errors(capacity=True)
    return actual_engine, branch + numbering


def contracts(engine, agent, raw):
    branch = agent.split('    private func streamWithTurnContinuation(', 1)[1].split('    private func streamAgentMessageUncompacted(', 1)[0]
    wire = raw.split('if let state = ProviderTurnRun.continuationRequest,', 1)[1].split('// Use .sortedKeys', 1)[0]
    def ordered(text, *tokens):
        return all(t in text for t in tokens) and [text.index(t) for t in tokens] == sorted(text.index(t) for t in tokens)
    # Only the reviewed complete-reply hunk may differ for the legacy ordering
    # check. Keep the other source gates and the native harness on live bytes.
    from test_batch428_projection import fixture as merged_fixture
    hunks = merged_fixture()['files']['src/ios/Providers/OpenAI/OpenAIAgentProvider.swift']['hunks']
    [(after, before)] = [(a, b) for a, b in hunks if 'let scopeValid = await context.validate()' in a]
    complete = branch.split('let completeText =', 1)[1]
    legacy = complete.replace(after, before, 1)
    live = complete.split('continuation.finish(); return', 1)[0]
    owns = 'guard await run.ownsTurn() else { throw CancellationError() }'
    cancel = 'try Task.checkCancellation()'
    return {
        'complete_reply_independent_of_learning': (
            agent.count(after) == complete.count(after) == 1 and before not in agent
            and live.count(owns) == live.count(cancel) == 2
            and ordered(live, 'normalEnd && !toolEnd && text && starts.isEmpty && calls.isEmpty',
                        'toolEnd && !normalEnd && !invalidTools && !calls.isEmpty && starts == calls',
                        'guard !abnormalEnd, completeText || completeTools', owns, cancel,
                        'let scopeValid = await context.validate()', 'var verified = false',
                        'if scopeValid, await run.enabled(), let observation',
                        'verified = await context.verify(observation, count: reduced.after, run: run, continuation: true)',
                        'if scopeValid { recorded = await run.reportContinuation(scope, before: reduced.before, after: reduced.after) }',
                        '"recorded":verified ? "1":"0"', 'terminal = "restored"')
            and 'guard valid else' not in live),
        'dispatch_uses_real_continuation_branch': 'if run.usesContinuation {' in agent and 'return streamWithTurnContinuation(' in agent,
        'raw_scoped_responses_not_summary': all(t in wire for t in ['run.usesContinuation, !ProviderTurnRun.isRecoverySummary', 'isResponsesAPI', 'await run.enabled(), await context.validate()']),
        'raw_uses_continuation_not_legacy_trigger': 'known?.continuationTrigger.map { before >= $0 }' in wire and 'known?.trigger' not in wire,
        'raw_force_active_and_learned_selection': 'state.forceRewrite || run.continuationActive(scope) || anticipates' in wire,
        'active_scope_is_propagated_to_force_request': ordered(branch, 'var rewriting = run.continuationActive(scope)', 'let request = ProviderTurnContinuationRequest(rewrite: rewriting, trace: trace)'),
        'raw_before_after_from_actual_codec': ordered(wire, 'ProviderTurnContinuationCodec.count(body: body, responses: true)', 'state.record(before: before, after: before, rewritten: false)', 'ProviderTurnContinuationCodec.rewrite(body, responses: true, taskIndices: state.originalTaskIndices())', 'body = result.body', 'guardRequestBodySize(body, context: "turnContinuation")', 'state.record(before: result.before, after: result.after, rewritten: true)', 'run.activateContinuation(scope)'),
        'real_user_task_indices_reach_request': all(t in agent for t in ['convertMessagesResponsesAPI(messages, continuation: ProviderTurnRun.continuationRequest)', 'let realUser = msg.role == .user && msg.parts.contains', 'if realUser { latestUserPositions.append(result.count - 1) }', 'let sanitized = Self.sanitizeResponsesToolPairing(result, logger: logger)', 'let originalUsers = result.indices.filter', 'let sanitizedUsers = sanitized.indices.filter', 'continuation.recordTaskIndices(indices)']) and 'func originalTaskIndices() -> [Int]' in engine,
        'raw_final_validity_precedes_encoding': wire.count('await run.enabled(), await context.validate()') == 2 and raw.index('state.record(before: result.before') < raw.index('request.httpBody = try JSONSerialization.data', raw.index('if let state = ProviderTurnRun.continuationRequest,')),
        'every_event_closes_retry_window': ordered(branch, 'exposed = true', 'guard !exposed, failure.confirmedServerRejection'),
        'actual_wire_count_used_for_rejection': 'let rejectedCount = wasRewritten ? (sent?.after ?? count) : (sent?.before ?? count)' in branch,
        'exactly_once_recovery_and_actual_responses_retry': 'if retried {' in branch and 'return try await streamResponsesAPI(' in branch and 'guard !wasRewritten, !rewriting, !retried, run.takeRecovery()' in branch,
        'continuation_never_summarizes': 'performCompaction(' not in branch and 'run.compact(' not in branch,
        'four_value_tool_complete_and_pair_gate': '.toolCallComplete(let id, _, _, _)' in branch and '!invalidTools && !calls.isEmpty && starts == calls' in branch,
        'all_complete_and_valid_before_notice': ordered(legacy, 'guard !abnormalEnd, completeText || completeTools', 'guard await run.ownsTurn()', 'await context.validate()', 'if await run.enabled(), let observation', 'context.verify(observation, count: reduced.after, run: run, continuation: true)', 'guard valid else', 'let recorded = await run.reportContinuation(scope, before: reduced.before, after: reduced.after)', 'terminal = recorded ? "restored" : "not_restored"'),
        'summary_and_continuation_proofs_separate': 'if continuation { row.continuationVerified = true } else { row.verified = true }' in engine and 'guard continuationVerified == true, let limit, limit >= 6' in engine,
        'concurrent_observations_do_not_revoke_active_recovery': 'pendingObservations[row.observationId] = row' in engine and 'pendingObservations.removeValue(forKey: observation.observationId)' in engine and 'if rows[observation.scope]?.observationId == observation.observationId' in engine and 'verification accepted from concurrent observation' in engine,
        'notice_once_and_cancellation_guarded': 'guard enabled(), !Task.isCancelled, takeContinuationNotice(scope) else { return false }' in engine,
    }


def routing_checks(vm, fallback, sse, agent, raw, engine, persist):
    """Full application source paths, not a substitute for running the VM."""
    import re
    import collections
    def routes(src, owner):
        names = re.findall(r'try await (streamWith\w+|processStreamEvents)\(\s*turnRun: '+owner+r',', src)
        return collections.Counter(names)
    opens = re.findall(r'turnRun.beginStream\(\)\s+let stream = try await ProviderTurnRun.\$current.withValue\(turnRun\) \{\s*try await currentProvider.streamAgentMessage\(', fallback)
    arm = vm.partition('switch rejection.stop {')[2].partition('armCompactionResume(requiresRepair: rejection.stop == .invalidHistory)')[0]
    codec = (IOS/'Providers/ProviderTurnContinuationCodec.swift').read_text()
    reasons = re.findall(r'case (\w+) = "(continuation_\w+)"',codec)
    region = agent.partition('private func streamWithTurnContinuation(')[2].partition('private func streamAgentMessageUncompacted(')[0]
    owns = vm.partition('}, ownsTurn: { [weak self] in')[2].partition('}, compact:')[0]
    enabled = vm.partition('}, enabled: { [weak self] in')[2].partition('}, ownsTurn:')[0]
    return {
        'all_five_vm_opens_and_three_consumers_share_run': routes(vm,'learnedRun') == dict(streamWithGroupFallback=1,streamWithAutoRetry=2,streamWithGroupFallbackUntilContent=2,processStreamEvents=3),
        'nested_retry_and_group_and_consumer_share_run': routes(fallback,'turnRun') == dict(streamWithAutoRetry=1,streamWithGroupFallback=1,processStreamEvents=1),
        'both_real_provider_calls_are_bound': len(opens)==fallback.count('currentProvider.streamAgentMessage(')==2 and 'ProviderTurnRun(' not in fallback,
        'single_agent_run_budget': vm.count('let learnedRun = ProviderTurnRun(')==1 and 'guard !recoverySpent else' in engine and 'recoverySpent =' not in engine.partition('func beginStream()')[2].partition('\n    }')[0],
        'retry_checks_ownership': all(x in fallback for x in ('activeTurnRecoveryRun === turnRun','sessionId == turnRun.sessionForTrace','!userDidCancel, isProcessing','guard !pendingModelSwitch','== turnExpectedBinding','try checkTurnRetry(turnRun)')),
        'no_fallback_on_turn_stop_or_cancel': fallback.count('if error is ProviderTurnLimitRejection { throw error }')==2 and fallback.count('if error is CancellationError || Task.isCancelled')==2,
        'watchdog_before_ordinary_retry': 'turnRun.lifecycle()?.cancel("stream_stall")' in sse and 0 <= sse.find('.stopped(.streamStalled)') < sse.find('throw LLMError.transientError(message: "No response'),
        'no_vm_replay_after_rewrite': vm.count('if learnedRun.isRewritingStream() {')>=3 and vm.count('.stopped(.retryIncomplete).afterOutput(true)')==2,
        'fallback_uses_new_provider': 'nextProvider = await makeAgentProvider(for: nextEntry)' in fallback and 'provider: nextProvider,' in fallback and 'guard emptyResponseEntries.insert(entryKey).inserted' in fallback,
        'same_task_resume_no_generic_unavailable': '!rejection.exposedOutput, resumeEpoch == compactionContinuationEpoch' in vm and '.historyBudget, .requestSize' in arm and all(k not in arm for k in ['.unavailable','.brokenTools','.cancelled','.scopeChanged','.streamStalled']),
        'preserve_paired_messages': 'if case .toolResult = part { return true }' in persist and 'message.role == .user && !message.parts.contains' in persist,
        'trace_maps_every_codec_failure': len(reasons)>=11 and all('case .'+name+': stop = .' in raw and '"'+reason+'"' in engine for name,reason in reasons),
        'redacted_error_stage_and_http': all(x in region for x in ['attempt?.diagnostic()', 'CompactLifecycleTrace.fingerprint(cause.domain)', 'String(status ?? -1)', 'failure.afterOutput(emitted)', 'ProviderChatAPINoReplayFailure(underlying: error)', 'exposedOutput: emitted,', 'stage: info?.stage, httpStatus: status']) and '.stopped(emitted ? .partialReply : .retryFailed' not in region and all(x not in region for x in ['localizedDescription','String(describing:']) and not re.search(r'\b(?:print|debugPrint|NSLog)\s*\(', region),
        'tool_id_guard_precedes_yield': 0<=region.find('priorCalls?.contains(key) == false')<region.find('continuation.yield(event)') and 'incoming.insert(key).inserted' in region,
        'historical_call_guard_precedes_commit': 0<=vm.find('if fresh.contains(String(Self.pairingKey(id).prefix(64)))')<vm.find('agentHistory.append(assistantMessage)',vm.find('let toolEntries = streamResult.toolEntries')),
        'queued_switch_and_toggle_do_not_cancel_healthy_answer': 'return !Task.isCancelled && !self.userDidCancel && self.isProcessing &&\n                self.sessionId == learnedSession && self.learnedTurnRunToken == learnedRunToken' in owns and vm.count('learnedRun.ownsTurn()') == 2 and all(t not in owns for t in ('pendingModelSwitch', 'ProviderTurnLimitPreferences', 'binding(for:')) and all(t in enabled for t in ('ProviderTurnLimitPreferences().enabled', '!self.pendingModelSwitch', '== self.turnExpectedBinding')),
        'no_shifted_real_ids': 'Self.syntheticItemID(safeCallId, owners: &syntheticOwners)' in agent and '"call_id": safeCallId' in agent and '"call_id": Self.capResponsesId(callId)' in agent,
    }


def routing_sources(root):
    return [(root/path).read_text() for path in ['Agent/Chat/AIChatViewModel.swift','Agent/Chat/AIChatViewModel+Fallback.swift','Agent/Chat/AIChatViewModel+SSEStream.swift','Providers/OpenAI/OpenAIAgentProvider.swift','Providers/OpenAI/OpenAIProvider.swift','Providers/ProviderTurnCompaction.swift','Agent/Chat/AIChatViewModel+Persistence.swift']]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-native', action='store_true')
    parser.add_argument('--emit-harness', type=Path)
    args = parser.parse_args()
    paths = [IOS / 'Providers/ProviderTurnCompaction.swift', IOS / 'Providers/OpenAI/OpenAIAgentProvider.swift', IOS / 'Providers/OpenAI/OpenAIProvider.swift', IOS / 'Providers/ProviderTurnContinuationCodec.swift']
    engine, agent, raw, codec = [p.read_text() for p in paths]
    checks = contracts(engine, agent, raw)
    checks.update(routing_checks(*routing_sources(IOS)))
    native_fixture = FIXTURE.read_text()
    checks['native_concurrency_fixture_matches_ticket_policy'] = all(x in native_fixture for x in [
        'check(stale && row(ctx)?.observationId == newer.observationId',
        'observation ticket is consumed after verification',
        'no reduction cannot verify'])
    print(json.dumps({'source_guards_only': checks, 'source_sha256': {str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}}, indent=2), flush=True)
    if not all(checks.values()):
        return 1
    actual_engine, actual_branch = extract(engine, agent)
    # Explicit new-contract overlay only; the dated fixture stays byte-frozen.
    from test_error_preservation432 import adapt_legacy_fixture
    fixture = adapt_legacy_fixture()
    assert fixture.count('/* ACTUAL_ENGINE */') == fixture.count('/* ACTUAL_BRANCH */') == fixture.count('/* ACTUAL_CODEC */') == 1
    source = fixture.replace('/* ACTUAL_ENGINE */', actual_engine).replace('/* ACTUAL_BRANCH */', actual_branch).replace('/* ACTUAL_CODEC */', codec)
    assert '/* ACTUAL_' not in source
    if args.emit_harness:
        args.emit_harness.parent.mkdir(parents=True, exist_ok=True)
        args.emit_harness.write_text(source)
    compiler = shutil.which('swiftc')
    if not compiler:
        print('NATIVE NOTRUN: swiftc unavailable; source guards/harness emission are NOT runtime proof. exit=1', flush=True)
        return 1
    with tempfile.TemporaryDirectory(prefix='turn-continuation-runtime-') as directory:
        work = Path(directory)
        swift, executable = work / 'main.swift', work / 'runtime'
        swift.write_text(source)
        for mode in ['5', '6']:
            print('NATIVE BUILD: Swift ' + mode, flush=True)
            subprocess.run([compiler, '-swift-version', mode, '-parse-as-library', str(swift), '-o', str(executable)], check=True, timeout=120)
            subprocess.run([str(executable)], check=True, timeout=60)
            print('NATIVE PASS: Swift ' + mode, flush=True)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
