#!/usr/bin/env python3
"""Source contracts + native production-extracted summary tests. No model/device.
Python never reports runtime PASS; --require-native fails if swiftc is missing.
"""
from pathlib import Path
import argparse, json, os, shutil, subprocess, tempfile
ROOT = Path(__file__).resolve().parents[1]
C = ROOT / 'src/ios/Agent/Chat/AIChatViewModel+Compaction.swift'
E = ROOT / 'src/ios/Providers/ProviderTurnCompaction.swift'
F = ROOT / 'scripts/fixtures/compact_summary_task_safety_20261212.swift'

def section(s, start, end):
    return s.split(start, 1)[1].split(end, 1)[0]

def checks(c):
    helper = section(c, '// BEGIN COMPACT SUMMARY TASK SAFETY', '// END COMPACT SUMMARY TASK SAFETY')
    consumer = section(c, '        let consumeTask = Task', '        let watchdog = Task')
    once = section(c, '    private func generateCompactSummaryOnce(', '    /// Create an AgentMessage')
    split = section(c, '    private func generateCompactSummaryWithSplitting(', '    /// [T-compact-segment-retry-any-error] Should')
    candidates = section(c, '    private func generateCompactSummary(', '    /// One compact attempt')
    return {
        'invocation_owns_state_no_static_reset': 'let summaryRun = CompactSummaryRunState()' in c and 'compactFailedEntryIds' not in c and 'run: summaryRun' in c,
        'same_run_all_segments': split.count('run: run') == 3 and 'depth < 3' in split and 'previousSummary: summary1' in split,
        'real_provider_failures_recorded_only_for_run': 'run.recordFailure(entry.id)' in candidates and 'error.isFallbackable || error.isServerCapacityTransient' in candidates,
        'router_filters_using_invocation': 'return run.usableCandidates(ordered, startingAt: first)' in c and 'appendGroupMembers(store.defaultPrimaryGroupId)' in c,
        'size_error_not_provider_error': 'try CompactSummaryInputSizeError.validate(outputCeiling: outputCeiling)' in once and 'throw LLMError.providerError(message: "compact input too large' not in once,
        'consumer_checks_cancel_after_normal_iteration': 'try Task.checkCancellation()\n            try termination.finish()\n            return text' in consumer,
        'consumer_requires_terminal': 'try termination.observe(stopReason)' in consumer and 'try termination.finish()' in consumer,
        'success_and_error_sealed_before_return': 'result = .success(try await withTaskCancellationHandler' in helper and 'result = .failure(error)' in helper and helper.index('let breach = await progress.finish()') < helper.index('return try result.get()'),
        'stop_checked_after_actor_hop': 'let breach = await progress.finish()\n    try Task.checkCancellation()' in helper and 'consumeTask.cancel()\n            watchdog.cancel()' in helper,
        'watchdog_records_before_cancel_and_respects_seal': c.index('guard await progress.recordBreach(breach)') < c.index('await MainActor.run { consumeTask.cancel() }') and 'guard !finished else { return false }' in c,
        'final_check_detects_unpolled_deadline': 'if recorded == nil { recorded = breach() }' in c and 'finished = true' in c,
        'no_summary_commit_before_validation': once.index('compactSummaryConsumerResult(') < once.index('"outcome":"success"') and 'saveCompactMarker' not in once,
        'network_policy_unchanged': 'case .cancelled, .networkError:' in c and 'case .transientError:' in c and 'if error is CompactSummaryFailure { return false }' in c,
    }

def recovery_scope(engine):
    # The candidate chooser needs the real task-local flag only, not the full
    # chat VM or run budget. Reuse its exact owner header, property and default.
    from test_turn_retry_entry_20261212 import declaration
    owner = declaration(engine, 'final class ProviderTurnRun:')
    header = owner.splitlines()[0]
    flag = '    @TaskLocal static var isRecoverySummary = false'
    if header != 'final class ProviderTurnRun: @unchecked Sendable {' or owner.splitlines().count(flag) != 1:
        raise AssertionError('review the changed production recovery scope')
    return header + '\n' + next(line for line in owner.splitlines() if line == flag) + '\n}'


def verify_summary_input(h, engine, candidate):
    import re
    definitions = re.findall(r'(?m)^(?:(?:public|private|internal|fileprivate|final)\s+)*(?:class|struct|enum|actor|typealias)\s+ProviderTurnRun\b', h)
    if len(definitions) != 1 or h.count('\n' + recovery_scope(engine) + '\n') != 1:
        raise AssertionError('missing/duplicate/changed ProviderTurnRun recovery scope')
    if h.count('@TaskLocal static var isRecoverySummary') != 1 or h.count(candidate) != 1:
        raise AssertionError('ambiguous task flag or altered production candidate selection')
    # Check the actual extracted function, not a fixture reimplementation.
    chooser = 'let candidates = compactFallbackCandidates(startingAt: primary, run: run)'
    if candidate.count(chooser) != 1 or candidate.count('compactFallbackCandidates(') != 1:
        raise AssertionError('all summary candidates must use the one bounded run-aware chooser')
    # There must be exactly one adoption site, exclusively in the non-recovery
    # else branch; reject a second/aliased adoption route, including nested loops.
    adoption = re.findall(r'\bnoteEffectiveEntry\b', candidate)
    branch = re.search(r'if\s+ProviderTurnRun\.isRecoverySummary\s*\{([^{}]*)\}\s*else\s*\{([^{}]*)\}', candidate)
    if len(adoption) != 1 or not branch or 'noteEffectiveEntry(entry.id)' not in branch.group(2):
        raise AssertionError('only ordinary/manual fallback may adopt the effective entry')
    if 'noteEffectiveEntry' in branch.group(1) or 'active task provider unchanged' not in branch.group(1):
        raise AssertionError('recovery fallback must explicitly preserve the active task provider')
    code = re.sub(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"', '', candidate, flags=re.S)
    if re.search(r'\b(?:adopt\w*|setEffective\w*|rebind\w*)\s*\(|\b(?:session|effectiveEntry|activeEntry)\w*(?:\.[A-Za-z_]\w*)*\s*=(?!=)', code):
        raise AssertionError('unexpected alternate adoption route in summary selection')
    if len(re.findall(r'\bfor\b', code)) != 1:
        raise AssertionError('summary selection must have one bounded candidate loop, no admission sub-loop')
    if not re.search(r'for \(idx, entry\) in candidates\.enumerated\(\) \{\s*try Task\.checkCancellation\(\)', code):
        raise AssertionError('candidate loop must check cancellation before trying an entry')
    success = candidate.split('let summary = try await generateCompactSummaryOnce(', 1)[1].split('return summary', 1)[0]
    if not re.search(r'\)\s*try Task\.checkCancellation\(\)\s*if idx > 0', success):
        raise AssertionError('cancelled success must not adopt or return a summary')
    if not re.search(r'catch let error as CompactSummaryFailure where ProviderTurnRun\.isRecoverySummary && error != \.refused\s*\{\s*(?://[^\n]*\n\s*)*try Task\.checkCancellation\(\)', candidate):
        raise AssertionError('typed non-refusal fallback is recovery-only and cancellation-aware')


def harness(c):
    e = E.read_text()
    failure = e[e.index('enum CompactSummaryFailure:'):e.index('// BEGIN COMPACT SUMMARY BUDGET')]
    budget = section(e, '// BEGIN COMPACT SUMMARY BUDGET', '// END COMPACT SUMMARY BUDGET')
    safety = section(c, '// BEGIN COMPACT SUMMARY TASK SAFETY', '// END COMPACT SUMMARY TASK SAFETY')
    progress = 'actor CompactStreamProgress' + c.split('actor CompactStreamProgress', 1)[1]
    consumer = '        let consumeTask = Task' + section(c, '        let consumeTask = Task', '        let watchdog = Task')
    final = '        let responseText = try await compactSummaryConsumerResult(' + section(c, '        let responseText = try await compactSummaryConsumerResult(', '        } catch {\n            try Task.checkCancellation()\n            guard !outputRetryUsed,')
    splitting = '    private func generateCompactSummaryWithSplitting(' + section(c, '    private func generateCompactSummaryWithSplitting(', '    /// [T-compact-segment-retry-any-error] Should')
    predicate = '    static func isSegmentRetryableError(' + section(c, '    static func isSegmentRetryableError(', '    // MARK: - [T-ios-compact-model-fallback]')
    candidate = '    private func generateCompactSummary(' + section(c, '    private func generateCompactSummary(', '    /// One compact attempt')
    admission = 'struct ProviderClientAdmissionRejection: Error { let message: String }'
    replacements = {'FAILURE': failure, 'ADMISSION': admission, 'BUDGET': budget, 'SAFETY': safety, 'PROGRESS': progress, 'CONSUMER_TASK': consumer, 'SUMMARY_FINAL': final, 'SPLITTING': splitting, 'PREDICATE': predicate, 'CANDIDATE': candidate, 'LLM_ERROR': (ROOT/'src/ios/Providers/LLMError.swift').read_text()}
    replacements['RECOVERY_SCOPE'] = recovery_scope(e)
    h = F.read_text()
    for key, value in replacements.items():
        marker = '/* ACTUAL_' + key + ' */'
        if h.count(marker) != 1:
            raise AssertionError('missing/duplicate summary insertion point: ' + key)
        h = h.replace(marker, value, 1)
    assert '/* ACTUAL_' not in h
    verify_summary_input(h, e, candidate)
    return h

def main():
    p = argparse.ArgumentParser(); p.add_argument('--require-native', action='store_true'); p.add_argument('--emit-harness', type=Path); p.add_argument('--source-only', action='store_true')
    args = p.parse_args(); c = C.read_text(); contracts = checks(c)
    print(json.dumps({'source_contracts_only': contracts}, indent=2)); assert all(contracts.values())
    for name, old, new in [
        ('drop_eof_cancel', '            try Task.checkCancellation()\n            try termination.finish()\n            return text', '            try termination.finish()\n            return text'),
        ('size_burns_candidate', 'try CompactSummaryInputSizeError.validate(outputCeiling: outputCeiling)', 'throw LLMError.providerError(message: "compact input too large")'),
        ('seal_ignores_deadline', 'if recorded == nil { recorded = breach() }', '/* ignore deadline */'),
        ('cross_run_burn', 'run.recordFailure(entry.id)', '/* no per-run record */'),
    ]:
        assert c.count(old) >= 1, name
        mutated = c.replace(old, new)
        assert not all(checks(mutated).values()), name
        print('SOURCE MUTANT REJECTED:', name)
    h = harness(c)
    if args.emit_harness: args.emit_harness.write_text(h)
    if args.source_only:
        if args.require_native:
            raise AssertionError('--source-only cannot satisfy --require-native')
        print('SOURCE ONLY: contracts/extraction checked; NO Swift compile or runtime proof')
        return 0
    cc = shutil.which('swiftc')
    if not cc:
        print('NATIVE SKIP: missing swiftc; NO runtime proof; no network/model/device requests')
        return 1 if args.require_native or os.environ.get('V64R_REQUIRE_SWIFT') == '1' else 0
    with tempfile.TemporaryDirectory(prefix='compact-summary-safety-') as directory:
        d = Path(directory); source = d/'main.swift'; binary = d/'run'
        for version in ['5', '6']:
            source.write_text(h)
            subprocess.run([cc, '-swift-version', version, '-parse-as-library', str(source), '-o', str(binary)], check=True, timeout=120)
            subprocess.run([str(binary)], check=True, timeout=45)
        for name, old, new in [
            ('drop_eof_cancel', '            try Task.checkCancellation()\n            try termination.finish()\n            return text', '            try termination.finish()\n            return text'),
            ('ignore_success_breach', '    if let breach {\n        lifecycle?.event', '    if let breach, case .failure = result {\n        lifecycle?.event'),
            ('ignore_final_deadline', 'if recorded == nil { recorded = breach() }', '/* ignore final deadline */'),
            ('shared_burn', 'private var failedEntryIds: Set<String> = []', 'private static var failedEntryIds: Set<String> = []'),
            ('size_burn', 'throw CompactSummaryInputSizeError()', 'throw LLMError.providerError(message: "size")'),
        ]:
            assert h.count(old) == 1, name
            mutated = h.replace(old, new)
            if name == 'shared_burn':
                mutated = mutated.replace('{ failedEntryIds.insert(id) }', '{ Self.failedEntryIds.insert(id) }').replace('!failedEntryIds.contains($0.id)', '!Self.failedEntryIds.contains($0.id)')
            source.write_text(mutated)
            # Compiler rejection is not runtime mutation coverage.
            subprocess.run([cc, '-swift-version', '6', '-parse-as-library', str(source), '-o', str(binary)], check=True, timeout=120)
            result = subprocess.run([str(binary)], capture_output=True, timeout=45)
            assert result.returncode != 0, name + ' runtime mutant survived'
            print('NATIVE MUTANT REJECTED:', name)
    return 0

if __name__ == '__main__': raise SystemExit(main())
