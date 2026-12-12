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


def extract(engine, agent):
    # Exclude app configuration dependencies, retain every runtime type/helper.
    before, tail = engine.split('@MainActor\nenum ProviderTurnCompaction {', 1)
    _, helpers = tail.split('// Do not hand a stream to the fixed-index UI consumer', 1)
    actual_engine = before + '\n// Do not hand a stream to the fixed-index UI consumer' + helpers
    # Test storage boundary only; no engine algorithm is rewritten.
    old = 'static let shared = ProviderTurnHistory()'
    assert actual_engine.count(old) == 1
    actual_engine = actual_engine.replace(old, 'static let shared = ProviderTurnHistory(defaults: RuntimeStorage.defaults)')
    start = agent.index('    func streamAgentMessageClamped(')
    end = agent.index('    private func streamAgentMessageUncompacted(', start)
    return actual_engine, agent[start:end]


def contracts(engine, agent, raw):
    branch = agent.split('    private func streamWithTurnContinuation(', 1)[1].split('    private func streamAgentMessageUncompacted(', 1)[0]
    wire = raw.split('if let state = ProviderTurnRun.continuationRequest,', 1)[1].split('// Use .sortedKeys', 1)[0]
    def ordered(text, *tokens):
        return all(t in text for t in tokens) and [text.index(t) for t in tokens] == sorted(text.index(t) for t in tokens)
    return {
        'dispatch_uses_real_continuation_branch': 'if run.usesContinuation {' in agent and 'return streamWithTurnContinuation(' in agent,
        'raw_scoped_responses_not_summary': all(t in wire for t in ['run.usesContinuation, !ProviderTurnRun.isRecoverySummary', 'isResponsesAPI', 'await run.enabled(), await context.validate()']),
        'raw_uses_continuation_not_legacy_trigger': 'known?.continuationTrigger.map { before >= $0 }' in wire and 'known?.trigger' not in wire,
        'raw_force_active_and_learned_selection': 'state.forceRewrite || run.continuationActive(scope) || anticipates' in wire,
        'active_scope_is_propagated_to_force_request': ordered(branch, 'var rewriting = run.continuationActive(scope)', 'let request = ProviderTurnContinuationRequest(rewrite: rewriting)'),
        'raw_before_after_from_actual_codec': ordered(wire, 'ProviderTurnContinuationCodec.count(body: body, responses: true)', 'state.record(before: before, after: before, rewritten: false)', 'ProviderTurnContinuationCodec.rewrite(body, responses: true, taskIndices: state.originalTaskIndices())', 'body = result.body', 'guardRequestBodySize(body, context: "turnContinuation")', 'state.record(before: result.before, after: result.after, rewritten: true)', 'run.activateContinuation(scope)'),
        'real_user_task_indices_reach_request': all(t in agent for t in ['convertMessagesResponsesAPI(messages, continuation: ProviderTurnRun.continuationRequest)', 'let realUser = msg.role == .user && msg.parts.contains', 'if realUser { latestUserPositions.append(result.count - 1) }', 'let sanitized = Self.sanitizeResponsesToolPairing(result, logger: logger)', 'let originalUsers = result.indices.filter', 'let sanitizedUsers = sanitized.indices.filter', 'continuation.recordTaskIndices(indices)']) and 'func originalTaskIndices() -> [Int]' in engine,
        'raw_final_validity_precedes_encoding': wire.count('await run.enabled(), await context.validate()') == 2 and raw.index('state.record(before: result.before') < raw.index('request.httpBody = try JSONSerialization.data', raw.index('if let state = ProviderTurnRun.continuationRequest,')),
        'every_event_closes_retry_window': ordered(branch, 'exposed = true', 'guard !exposed, failure.confirmedServerRejection'),
        'actual_wire_count_used_for_rejection': 'let rejectedCount = wasRewritten ? (sent?.after ?? count) : (sent?.before ?? count)' in branch,
        'exactly_once_recovery_and_actual_responses_retry': 'if retried {' in branch and 'return try await streamResponsesAPI(' in branch and 'guard !wasRewritten, !rewriting, !retried, run.takeRecovery()' in branch,
        'continuation_never_summarizes': 'performCompaction(' not in branch and 'run.compact(' not in branch,
        'four_value_tool_complete_and_pair_gate': '.toolCallComplete(let id, _, _, _)' in branch and '!invalidTools && !calls.isEmpty && starts == calls' in branch,
        'all_complete_and_valid_before_notice': ordered(branch.split('let completeText =', 1)[1], 'guard !abnormalEnd, completeText || completeTools', 'guard await run.enabled(), await context.validate()', 'context.verify(observation, count: reduced.after, run: run, continuation: true)', 'guard valid else', 'await run.reportContinuation(scope, before: reduced.before, after: reduced.after)'),
        'summary_and_continuation_proofs_separate': 'if continuation { row.continuationVerified = true } else { row.verified = true }' in engine and 'guard continuationVerified == true, let limit, limit >= 6' in engine,
        'real_rejection_revokes_and_old_observation_cannot_verify': 'verified: false, date: Date()' in engine and 'rows[observation.scope]?.observationId == observation.observationId' in engine,
        'notice_once_and_cancellation_guarded': 'guard enabled(), !Task.isCancelled, takeContinuationNotice(scope) else { return }' in engine,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-native', action='store_true')
    parser.add_argument('--emit-harness', type=Path)
    args = parser.parse_args()
    paths = [IOS / 'Providers/ProviderTurnCompaction.swift', IOS / 'Providers/OpenAI/OpenAIAgentProvider.swift', IOS / 'Providers/OpenAI/OpenAIProvider.swift', IOS / 'Providers/ProviderTurnContinuationCodec.swift']
    engine, agent, raw, codec = [p.read_text() for p in paths]
    checks = contracts(engine, agent, raw)
    print(json.dumps({'source_guards_only': checks, 'source_sha256': {str(p.relative_to(ROOT)): hashlib.sha256(p.read_bytes()).hexdigest() for p in paths}}, indent=2), flush=True)
    if not all(checks.values()):
        return 1
    actual_engine, actual_branch = extract(engine, agent)
    fixture = FIXTURE.read_text()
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
