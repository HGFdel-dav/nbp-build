#!/usr/bin/env python3
"""Offline mount regression: CURRENT product Swift, never a Python behavior clone.

macOS native command:
  python3 scripts/test_mount_writability_20261219.py --require-native
Compiles/runs extracted production scheduling + scoped worker in Swift 5 AND 6,
with complete strict concurrency and warnings-as-errors. OS scope/blocking IPC
are controlled Swift boundaries; a second binary runs the unchanged production
NSFileCoordinator probe against a fresh Foundation temporary directory.
No network/model/device, iOS build, source manifest or actual mount operations.
Without macOS Swift, only source contracts run; strict mode rejects that result.
"""
from pathlib import Path
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'src/ios/Views/Settings/MountedFoldersManager.swift'
FIXTURE = ROOT / 'scripts/fixtures/mount_writability_20261219.swift'


def block(text, signature):
    """Extract one balanced Swift declaration, without rewriting its body."""
    if text.count(signature) != 1:
        raise AssertionError(f'non-unique product declaration: {signature}')
    start = text.index(signature)
    opening = text.index('{', start)
    depth, index, quote, line_comment, comment_depth = 0, opening, False, False, 0
    while index < len(text):
        ch, pair = text[index], text[index:index + 2]
        if line_comment:
            line_comment = ch != '\n'
        elif comment_depth:
            if pair == '/*':
                comment_depth += 1; index += 1
            elif pair == '*/':
                comment_depth -= 1; index += 1
        elif quote:
            if ch == '\\':
                index += 1
            elif ch == '"':
                quote = False
        elif pair == '//':
            line_comment = True; index += 1
        elif pair == '/*':
            comment_depth = 1; index += 1
        elif ch == '"':
            quote = True
        elif ch == '{':
            depth += 1
        elif ch == '}':
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
        index += 1
    raise AssertionError(f'unbalanced product declaration: {signature}')


def pieces(source):
    refresh_start = source.index('    // MARK: - Writability refresh\n')
    refresh_end = source.index('    /// Rename a mount.', refresh_start)
    return {
        'ACTUAL_ENTRY': block(source, 'struct MountedFolderEntry:'),
        'ACTUAL_ACTIVATION_STATE': block(source, 'enum MountActivationState:'),
        'ACTUAL_TARGET': block(source, 'private struct WritabilityRefreshTarget:'),
        'ACTUAL_ADD_ERROR': block(source, '    enum AddError:'),
        'ACTUAL_NAME_AVAILABLE': block(source, '    func isNameAvailable('),
        'ACTUAL_SET_ALLOW_WRITE': block(source, '    func setUserAllowWrite('),
        'ACTUAL_REFRESH': source[refresh_start:refresh_end],
        'ACTUAL_RENAME': block(source, '    func rename('),
        'ACTUAL_REMOVE': block(source, '    func remove(id:'),
        'ACTUAL_COMMIT_RESOLVED': block(source, '    private func commitResolved('),
        'ACTUAL_PROBE': block(source, '    nonisolated static func probeWritable('),
    }


def contracts(source, extracted):
    refresh = extracted['ACTUAL_REFRESH']
    enqueue = block(refresh, '    func refreshWritability(')
    all_refresh = block(refresh, '    func refreshAllWritability(')
    schedule = block(refresh, '    private func startNextWritabilityRefreshIfNeeded(')
    finish = block(refresh, '    private func finishWritabilityRefresh(')
    scope = block(refresh, '    nonisolated private static func probeWritabilityWithScope(')
    invalidate = block(refresh, '    private func invalidateWritabilityRefresh(')
    dropped = block(source, '    private func ensureContentsMaterialized(')
    activate = block(source, '    func activate(entry:')
    checks = {
        'target_explicit_sendable_and_immutable': 'Equatable, Sendable' in extracted['ACTUAL_TARGET']
            and 'var ' not in extracted['ACTUAL_TARGET']
            and all(f'let {name}:' in extracted['ACTUAL_TARGET']
                    for name in ['id', 'name', 'bookmark', 'userAllowWrite', 'url', 'revision']),
        'target_outside_main_actor_class': source.index('private struct WritabilityRefreshTarget:')
            < source.index('@MainActor\nfinal class MountedFoldersManager'),
        'main_actor_entrypoints_do_not_probe_or_detach':
            not any(word in enqueue + all_refresh for word in
                    ['probeWritable(', 'probeWritabilityWithScope(', 'Task.detached', '.cancel()']),
        'manual_and_foreground_share_queue': 'refreshWritability(id: entry.id)' in all_refresh
            and 'pendingWritabilityRefreshes[id] = target' in enqueue,
        'whole_pass_dedupes_completed_and_active_targets':
            'joinedWritabilityRefreshes[id] != target' in enqueue
            and 'joinedWritabilityRefreshes[id] = target' in enqueue
            and 'joinedWritabilityRefreshes.removeAll()' in schedule,
        'single_detached_worker_slot': refresh.count('Task.detached(') == 1
            and 'guard writabilityRefreshTask == nil else { return }' in schedule,
        'detached_explicit_void_weak_actor_and_immutable_target':
            '[weak self] () -> Void in' in schedule
            and 'Self.probeWritabilityWithScope(at: target.url)' in schedule
            and 'await self?.finishWritabilityRefresh(target: target, writable: writable)' in schedule,
        'cancel_keeps_slot_and_revises_configuration': 'writabilityRefreshTask?.cancel()' in invalidate
            and 'writabilityRevisions[id] = UUID()' in invalidate
            and 'writabilityRefreshTask = nil' not in invalidate
            and 'joinedWritabilityRefreshes.removeValue(forKey: id)' in invalidate,
        'completion_always_releases_and_advances': 'defer {' in finish
            and 'writabilityRefreshTask = nil' in finish
            and 'startNextWritabilityRefreshIfNeeded()' in finish,
        'cancelled_and_changed_snapshots_not_applied': 'guard !Task.isCancelled, let writable,' in finish
            and 'writabilityTarget(for: target.id) == target' in finish,
        'no_mutable_results_cross_isolation': 'MainActor.run' not in refresh
            and 'var results' not in refresh and '@unchecked' not in refresh,
        'scope_balanced_and_inconclusive_on_failure':
            'url.startAccessingSecurityScopedResource() else { return nil }' in scope
            and 'defer { url.stopAccessingSecurityScopedResource() }' in scope
            and 'return Task.isCancelled ? nil : writable' in scope,
        'no_timeout_readonly_or_user_data_path': not any(word in refresh for word in
            ['Task.sleep', 'withTimeout', 'resolvingSymlinks', 'Data().write', 'return false']),
        'only_real_permission_change_persists_and_rebinds':
            'entries[idx].isWritable != writable' in finish
            and 'save()' in finish and 'pushExternalMountSnapshot()' in finish,
        'rename_delete_intent_invalidate_before_mutation': all(
            'invalidateWritabilityRefresh(id: id)' in extracted[name]
            and extracted[name].index('invalidateWritabilityRefresh(id: id)') < extracted[name].index(mutation)
            for name, mutation in [('ACTUAL_RENAME', 'entries[idx].name = name'),
                                   ('ACTUAL_REMOVE', 'url.stopAccessingSecurityScopedResource()'),
                                   ('ACTUAL_SET_ALLOW_WRITE', 'entries[idx].userAllowWrite = allow')]),
        'activation_url_and_eviction_paths_invalidate':
            'invalidateWritabilityRefresh(id: entry.id)\n        activeURLs[entry.id] = url' in activate
            and 'invalidateWritabilityRefresh(id: entry.id)\n        activeURLs[entry.id] = url'
                in extracted['ACTUAL_COMMIT_RESOLVED']
            and 'manager.invalidateWritabilityRefresh(id: id)' in dropped,
        'native_probe_unchanged_strategy_and_cleanup': all(word in extracted['ACTUAL_PROBE'] for word in
            ['.minis-probe-', 'NSFileCoordinator().coordinate(', 'Data().write(to: target, options: .atomic)',
             'FileManager.default.removeItem(at: target)', 'if coordError != nil { return false }']),
        'effective_permission_still_os_and_user': 'isWritable && userAllowWrite' in extracted['ACTUAL_ENTRY'],
    }
    return checks


# Source mutants demonstrate that the contracts reject loss of a safety gate.
# They are not runtime mutation coverage; both are reported separately.
MUTATIONS = [
    ('remove_worker_slot_guard', 'guard writabilityRefreshTask == nil else { return }',
     '/* mutant: allow another worker */'),
    ('remove_whole_pass_coalescing', 'joinedWritabilityRefreshes[id] != target',
     'inFlightWritabilityTarget != target'),
    ('remove_final_config_guard', 'writabilityTarget(for: target.id) == target,',
     '/* mutant: accept stale config */'),
    ('leak_worker_scope', 'defer { url.stopAccessingSecurityScopedResource() }',
     '/* mutant: scope not released */'),
    ('scope_failure_forces_readonly',
     'url.startAccessingSecurityScopedResource() else { return nil }',
     'url.startAccessingSecurityScopedResource() else { return false }'),
]


def expand(source, fixture):
    extracted = pieces(source)
    harness = fixture
    marker = '/* ACTUAL_FOUNDATION_PROBE */'
    if harness.count(marker) != 1:
        raise AssertionError('missing isolated Foundation probe fixture')
    harness = harness.replace(marker, extracted['ACTUAL_PROBE'])
    for name, code in extracted.items():
        marker = f'/* {name} */'
        if harness.count(marker) != 1:
            raise AssertionError(f'non-unique fixture marker: {marker}')
        harness = harness.replace(marker, code)
    if re.search(r'/\* ACTUAL_\w+ \*/', harness):
        raise AssertionError('unexpanded production Swift marker')
    return harness


def invoke(command, timeout=120):
    print('RUN:', ' '.join(map(str, command)), flush=True)
    subprocess.run(list(map(str, command)), check=True, timeout=timeout)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-native', action='store_true',
                        help='fail unless BOTH Swift 5 and 6 compile and run on macOS')
    args = parser.parse_args()
    source, fixture = SOURCE.read_text(), FIXTURE.read_text()
    extracted = pieces(source)
    checks = contracts(source, extracted)
    print(json.dumps({'source_contracts_only': checks}, indent=2), flush=True)
    if not all(checks.values()):
        return 1
    for name, old, new in MUTATIONS:
        assert source.count(old) == 1, name
        mutant = source.replace(old, new)
        assert not all(contracts(mutant, pieces(mutant)).values()), name
        print('SOURCE MUTANT REJECTED:', name, flush=True)
    harness = expand(source, fixture)
    print('EXTRACTION PASS: current product declarations copied verbatim; no Python scheduling model', flush=True)
    compiler = shutil.which('swiftc')
    required = args.require_native or os.environ.get('V64R_REQUIRE_SWIFT') == '1' or sys.platform == 'darwin'
    if not compiler or sys.platform != 'darwin':
        reason = 'swiftc unavailable' if not compiler else 'macOS Foundation runtime unavailable'
        print('NATIVE NOTRUN:', reason, '; source checks are not Swift compilation or runtime proof', flush=True)
        print('NATIVE MUTATIONS NOTRUN: no runtime mutation coverage claimed', flush=True)
        return 1 if required else 0
    try:
        with tempfile.TemporaryDirectory(prefix='mount-writability-native-') as directory:
            work = Path(directory)
            swift = work / 'MountWritability.swift'
            swift.write_text(harness)
            for version in ['5', '6']:
                for label, flags in [('scheduler', []), ('foundation', ['-D', 'MOUNT_FOUNDATION_PROBE'])]:
                    binary = work / f'{label}-swift{version}'
                    invoke([compiler, '-swift-version', version, '-strict-concurrency=complete',
                            '-warnings-as-errors', '-parse-as-library', *flags, swift, '-o', binary])
                    invoke([binary], timeout=35)
            print('NATIVE PASS: extracted product scheduler + scoped worker + Foundation probe in Swift 5 and 6')
            print('NATIVE MUTATIONS NOTRUN: source mutations only; no runtime mutation coverage claimed')
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        print('NATIVE FAIL:', error, file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
