#!/usr/bin/env python3
"""Exact fixed inverse of the authorized error-preservation delta on 20a25126.
Frozen 432/428/427/425/389 fixtures remain byte-identical. Not runtime proof.
"""
from pathlib import Path
from functools import lru_cache
import hashlib, json, subprocess

if not __debug__:
    raise RuntimeError('The exact projection checks require Python assertions')

API = 'src/ios/Providers/ProviderChatAPI.swift'
VM = 'src/ios/Agent/Chat/AIChatViewModel.swift'
VM_FIXTURE_SHA = '65d7b074044a3326e045de71e31e6d21ba32edb440fbd402ca29a75cfabcde7a'
VM_BUILD23_FIXTURE_SHA = '00a7b6609e04838a93b0d4b4fc4f764f8db6079e7a100daba7e5e77fbca053ad'
VM_AUTOCOMPACT_FIXTURE_SHA = 'c4cac0b60631010ea04153ab311b10a94801cdac8a8ae6b334308c892462efaa'
VM_PRE_BUILD23_SHA = '697fe52be57afa9a7eae90fe3027c122703179292abaec976bef802d8b0db6a5'
VM_PRE_AUTOCOMPACT_SHA = '2f56d36fb137aa37fb438e55e32a623c91dc15c6a3139ce5ce50b96c368579e1'
LIVE_SHA = {
    API: '7385c1c371b0e739dfe55089d42cc2c1688d65cb201684843e0325e0b7756c97',
    VM: '630184dc44db4ed7bf499205a2d2b3033c5d430e0bcab35f598e2eb6ac036b31',
}

ROOT = Path(__file__).resolve().parents[1]
FIXTURE = ROOT / 'scripts/fixtures/error_preservation432.projection.json'
SHA = '11cc5a2059cd82136346adeeede7f0e26e6b1ff6e6039f83cbbcbf1dce768c6f'
BASE = '20a25126d8ccea2140486d7c97193d0d1036add2'
PRIOR_SHA = '68ae46ac3a177cdea3911826447f261c9b3b4401eee9e60d13861bb420bf5da3'
PATHS = {
    'src/ios/Providers/ProviderChatAPI.swift',
    'src/ios/Providers/ProviderTurnCompaction.swift',
    'src/ios/Providers/OpenAI/OpenAIAgentProvider.swift',
    'src/ios/Providers/OpenAI/OpenAIProvider.swift',
    'src/ios/Agent/Chat/AIChatViewModel.swift',
}


def digest(value):
    return hashlib.sha256(value.encode('utf-8') if isinstance(value, str) else value).hexdigest()


def fixture():
    raw = FIXTURE.read_bytes()
    assert digest(raw) == SHA, 'Unreviewed error_preservation432 frozen fixture'
    data = json.loads(raw)
    assert data['parent'] == BASE and data['prior_fixture_sha256'] == PRIOR_SHA
    assert set(data['files']) == PATHS
    return data


def reviewed433(path, row):
    # Use the already pinned 433 capacity declaration, without undoing 428.
    if path == API:
        from test_batch428_projection import capacity_recovery_fixture
        data = capacity_recovery_fixture()
        changes = [(data['after'], data['before'])]
        assert data['path'] == path
        parent, child = data['parent_commit'], data['candidate_commit']
        lineage = subprocess.check_output(['git', 'rev-list', '--parents', '-1', child], cwd=ROOT)
        assert lineage.decode().split() == [child, parent], path
        for commit, expected in ((parent, row['current_sha256']), (child, LIVE_SHA[path])):
            blob = subprocess.check_output(['git', 'show', commit + ':' + path], cwd=ROOT)
            assert digest(blob) == expected, (path, commit)
        return changes
    assert path == VM
    raw = (FIXTURE.parent / 'error_preservation433.projection.json').read_bytes()
    assert digest(raw) == VM_FIXTURE_SHA, 'Unreviewed 433 chat fixture'
    data = json.loads(raw)
    assert data['schema'] == 1 and data['prior_fixture_sha256'] == SHA
    assert data['parent_commit'] == '22e404f4cbbee76cffa3ba8b3df5aa87e2b8ab96'
    assert data['candidate_commit'] == '661a40471aa8b534a51dd108fe7735e5d79b5973'
    assert data['prior_sha256'] == row['current_sha256']
    assert data['current_sha256'] == VM_PRE_BUILD23_SHA
    assert data['path'] == path and len(data['hunks']) == 4
    parent, child = data['parent_commit'], data['candidate_commit']
    lineage = subprocess.check_output(['git', 'rev-list', '--parents', '-1', child], cwd=ROOT)
    assert lineage.decode().split() == [child, parent], path
    for commit, expected in ((parent, row['current_sha256']), (child, VM_PRE_BUILD23_SHA)):
        blob = subprocess.check_output(['git', 'show', commit + ':' + path], cwd=ROOT)
        assert digest(blob) == expected, (path, commit)
    b23_raw = (FIXTURE.parent / 'error_preservation433_build23.projection.json').read_bytes()
    assert digest(b23_raw) == VM_BUILD23_FIXTURE_SHA, 'Unreviewed 433 build23 chat fixture'
    b23 = json.loads(b23_raw)
    assert b23['schema'] == 1 and b23['path'] == path
    assert b23['parent_commit'] == 'edc6e66d6815b9a9acf65894f838765b73b2e801'
    assert b23['prior_fixture_sha256'] == VM_FIXTURE_SHA
    assert b23['prior_sha256'] == VM_PRE_BUILD23_SHA and b23['current_sha256'] == VM_PRE_AUTOCOMPACT_SHA
    assert len(b23['hunks']) == 1
    prior_blob = subprocess.check_output(['git', 'show', b23['parent_commit'] + ':' + path], cwd=ROOT)
    assert digest(prior_blob) == VM_PRE_BUILD23_SHA, (path, b23['parent_commit'])
    ac_raw = (FIXTURE.parent / 'error_preservation433_autocompact.projection.json').read_bytes()
    assert digest(ac_raw) == VM_AUTOCOMPACT_FIXTURE_SHA, 'Unreviewed 433 autocompact chat fixture'
    ac = json.loads(ac_raw)
    assert ac['schema'] == 1 and ac['path'] == path
    assert ac['parent_commit'] == '5f74dca86480ab6bf7c840d7ea10b6beb92ce544'
    assert ac['prior_fixture_sha256'] == VM_BUILD23_FIXTURE_SHA
    assert ac['prior_sha256'] == VM_PRE_AUTOCOMPACT_SHA and ac['current_sha256'] == LIVE_SHA[path]
    assert len(ac['hunks']) == 18
    ac_prior_blob = subprocess.check_output(['git', 'show', ac['parent_commit'] + ':' + path], cwd=ROOT)
    assert digest(ac_prior_blob) == VM_PRE_AUTOCOMPACT_SHA, (path, ac['parent_commit'])
    return ac['hunks'] + b23['hunks'] + data['hunks']


def restore_live433(path, text, row, changes):
    # A complete rollback is a legitimate intermediate, never an acceptable live file.
    assert digest(text) == LIVE_SHA[path], 'Unreviewed 433 source: ' + path
    for after, before in changes:
        assert after and before and after != before and text.count(after) == 1, path
        text = text.replace(after, before, 1)
    assert digest(text) == row['current_sha256'], 'Failed to restore exact 432 source: ' + path
    return text


# Only the two scheduled-task descriptions above the previously frozen VM.
# All earlier hashes, transformations, and bad-input counts stay unchanged.
SCHEDULE_COPY_SHA = 'f962eacc2ab4c12deb70caf1c031ad89f5f6c8c59fd20c3959374baf61e1c7cf'
SCHEDULE_COPY = [('Best effort: timers live only while the app process is alive', 'Best effort: tasks are saved and restored at launch; timers only fire when the app is running, and at most one missed run is caught up on reopening'), ('that only need to fire while Minis stays open (it is best effort and dies with the app process).', 'that can tolerate delayed delivery. Tasks are saved and recovered on launch, not executed while terminated. A missed timer fires at most once on reopening; calendar tasks more than 30 minutes late wait for their next slot.')]

def before_schedule_copy(text):
    if digest(text) != SCHEDULE_COPY_SHA:
        raise AssertionError('unreviewed scheduled task copy')
    for before, after in SCHEDULE_COPY:
        if text.count(after) != 1:
            raise AssertionError('missing or duplicate scheduled text')
        text = text.replace(after, before, 1)
    if digest(text) != LIVE_SHA[VM]:
        raise AssertionError('not the previous exact VM')
    return text

def before_concurrency_recovery_fix(text):
    """Strip only the reviewed concurrent-observation delta back to frozen 432 bytes."""
    expected = '812f08a36afd88a5f4575abca03778e6ea194f134dd4de311e431d9d2122de54'
    if digest(text) != expected:
        raise AssertionError('unreviewed concurrent observation source')
    additions = [
        ('''    private var rows: [String:ProviderTurnObservation] = [:]
    // A scope can have multiple live sessions at once. Keep the in-flight
    // observation by id so a rejection from another session does not revoke
    // this task's already-started recovery before it verifies its own reduced
    // request. `rows` remains the latest durable learning row used by future
    // turns; `pendingObservations` is process-local handoff state only.
    private var pendingObservations: [UUID: ProviderTurnObservation] = [:]
''', '''    private var rows: [String:ProviderTurnObservation] = [:]
'''),
        ('''        let row = ProviderTurnObservation(scope: scope, limit: limit, rejectedCount: min(max(0,count),1_000_000), observationId: UUID(), verified: false, date: Date())
        rows[scope] = row
        pendingObservations[row.observationId] = row
        if pendingObservations.count > 256 {
            for stale in pendingObservations.values.sorted(by: { $0.date > $1.date }).dropFirst(256) {
                pendingObservations[stale.observationId] = nil
            }
        }
        enqueueLocked(); return row''', '''        let row = ProviderTurnObservation(scope: scope, limit: limit, rejectedCount: min(max(0,count),1_000_000), observationId: UUID(), verified: false, date: Date())
        rows[scope] = row; enqueueLocked(); return row'''),
        ('''    func verify(_ observation: ProviderTurnObservation, reducedCount: Int, continuation: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !Task.isCancelled, reducedCount < observation.rejectedCount,
              let pending = pendingObservations.removeValue(forKey: observation.observationId),
              pending.scope == observation.scope,
              pending.rejectedCount == observation.rejectedCount else { return false }
        var row = observation
        if continuation { row.continuationVerified = true } else { row.verified = true }
        // Another live session may have recorded a newer rejection for the same
        // provider scope while this recovery was summarizing. That newer row
        // must remain the durable learning row, but it must not invalidate this
        // task's own verified recovery. Update only when this ticket is still
        // the current row; otherwise return success for the current task and
        // leave the newer learning evidence untouched.
        if rows[observation.scope]?.observationId == observation.observationId {
            rows[row.scope] = row
            enqueueLocked()
        } else {
            AppLogger(category: "TurnCompact").info("verification accepted from concurrent observation; durable row was newer")
        }
        return true
    }''', '''    func verify(_ observation: ProviderTurnObservation, reducedCount: Int, continuation: Bool = false) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !Task.isCancelled, reducedCount < observation.rejectedCount,
              rows[observation.scope]?.observationId == observation.observationId else { return false }
        var row = observation
        if continuation { row.continuationVerified = true } else { row.verified = true }
        rows[row.scope] = row; enqueueLocked()
        return true
    }''')]
    for after, before in additions:
        if text.count(after) != 1:
            raise AssertionError('concurrency hunk missing/duplicate')
        text = text.replace(after, before, 1)
    baseline = fixture()['files']['src/ios/Providers/ProviderTurnCompaction.swift']['current_sha256']
    if digest(text) != baseline:
        raise AssertionError('concurrency inverse differs from frozen 432 source')
    return text


# Current 437 automatic-compaction VM delta is independently covered by
# test_compact_resume_20261212.py and test_auto_compact_continue_20261213.py.
# For this older cumulative 432/433 inverse only, accept the exact 437 VM blob
# and project it back to the reviewed 436 parent before applying its frozen
# historical hunks. Any other VM byte remains rejected.
CONCURRENCY_VM_SHA = '0a3fdb37d78345da887c29a95b050959ec30259706f1ab4cec077265311c04b3'
CONCURRENCY_VM_PARENT = 'da8929ac579888130dfa740f617c01bca4a10f9f'

def before_compaction_repair_vm(text):
    if digest(text) != CONCURRENCY_VM_SHA:
        raise AssertionError('unreviewed automatic-compaction VM')
    base = subprocess.check_output(['git', 'show', CONCURRENCY_VM_PARENT + ':' + VM], cwd=ROOT).decode('utf-8')
    if digest(base) != SCHEDULE_COPY_SHA:
        raise AssertionError('437 VM parent differs from the frozen scheduled-copy baseline')
    return base


# Exact ordinary-retry delta, on the *released* 437. Only the historical
# projection sees the old bytes. Live checks and native extractions still read
# the actual working tree. A different candidate (or partial revert) must fail.
RETRY_PARENT = '5acdcf801bcd2485042601dd50242898aa864f9a'
RETRY_LAYER = {
    VM: ('e6f11e97560c37aae30f4cb71f44cd726e42e5e051cb1ab664a7ba282914b00c', CONCURRENCY_VM_SHA),
    API: ('057e020f5734634f817a4bebe1065ce8c8a92f8cde4b0dfdaf97ef73ca8a4513', LIVE_SHA[API]),
    'src/ios/Providers/ProviderTurnCompaction.swift': (
        'd79a7d4ab3445bcf10b23171babf1f605b8a7051f8cd9e13d2538c3966a50197',
        '812f08a36afd88a5f4575abca03778e6ea194f134dd4de311e431d9d2122de54'),
    'src/ios/Providers/OpenAI/OpenAIProvider.swift': (
        'a0eba7b668edba4255b9bcf86ff7648b567639733d1d0b3ac78f0b4deb2054a0',
        '4700898cba6b54439bbc227f5a84296310c71ccf2f3c6c5c25653196086e0250'),
}


BUILD438_RESUME_LAYER = FIXTURE.parent / 'build438_resume_layer.projection.json'
BUILD438_RESUME_LAYER_SHA = '181191222be45d446f323c4a25efb2590d56d902723d2243430f9dd8c5571e77'

def project_build438_to_resume_layer(path, text):
    """Remove only exact feature/API/turn-limit overlays above ordinary recovery."""
    # Exact image resend layer, inverted in memory before the earlier pins.
    if path == VM and digest(text) == '390d78845e767ee520c71ee3d9e01d6f2aaac1a655088a67fe932b54e690dc87':
        lines = text.splitlines(keepends=True)
        for start, end, original in [(8321, 8322, []), (8281, 8282, []), (7981, 7983, []), (7941, 7942, []), (7918, 7919, []), (7878, 7890, []), (7858, 7872, ['                guard let step, let ordinary,\n', '                      try await waitForOrdinaryStep(step, attempt: ordinary, run: learnedRun,\n', '                                                    committed: committedBlockCount, error: error, incomplete: incomplete)\n']), (2848, 2870, ['    nonisolated(unsafe) static var activeSessionId: String?\n'])]:
            lines[start:end] = original
        text = ''.join(lines)
        assert digest(text) == '20c2d342268adbff10fabf66ed8b50ee46afbbfef04b6b9069b002d6ff4a8a5d', 'image layer must restore the entire meter VM'
    # Strip only the reviewed 438 meter update before checking the original
    # resume/retry overlays. Any other byte change still fails the pins.
    if path == VM and digest(text) == '20c2d342268adbff10fabf66ed8b50ee46afbbfef04b6b9069b002d6ff4a8a5d':
        current = text.splitlines(keepends=True)
        for start, end, original in [(8531, 8532, []), (8004, 8008, []), (7973, 7976, []), (7789, 7790, ['            let dispatchInputTokens = recordContextDispatch(history: contextHistory, model: activeModel)\n']), (7493, 7495, []), (7287, 7289, []), (7223, 7224, ['            let afterTokens = ContextSizeMeter.estimateTokens(history)\n']), (7177, 7179, ['            let beforeTokens = ContextSizeMeter.estimateTokens(beforeHistory)\n']), (6858, 6860, []), (828, 830, [])]:
            current[start:end] = original
        text = ''.join(current)
        assert digest(text) == '89168c6b58971cea9e3e94089bb9d10e16b99d5a3d290f345d321397500366de', path
    raw = BUILD438_RESUME_LAYER.read_bytes()
    assert digest(raw) == BUILD438_RESUME_LAYER_SHA, 'Unreviewed build438 resume-layer projection'
    layer = json.loads(raw)
    assert layer['schema'] == 1 and layer['layer'] == 'resume'
    row = layer['files'].get(path)
    if row is None or digest(text) != row['from_sha256']:
        return text
    lines = text.splitlines(keepends=True)
    for edit in sorted(row['edits'], key=lambda x: x['start'], reverse=True):
        start, end = edit['start'], edit['end']
        assert lines[start:end] == edit['expected'], 'Merged retry-layer hunk mismatch: ' + path
        lines[start:end] = edit['replacement']
    result = ''.join(lines)
    assert digest(result) == row['to_sha256'], 'Failed exact build438 retry-layer inverse: ' + path
    return result


@lru_cache(maxsize=16)
def before_ordinary_retry(path, text):
    text = project_build438_to_resume_layer(path, text)
    candidate, prior = RETRY_LAYER[path]
    assert digest(text) == candidate, 'unreviewed retry source: ' + path
    old = subprocess.check_output(['git', 'show', RETRY_PARENT + ':' + path], cwd=ROOT)
    assert digest(old) == prior and prior != candidate, 'wrong 437 parent: ' + path
    return old.decode('utf-8')


def project_error_preservation432(path, text):
    text = project_build438_to_resume_layer(path, text)
    if path in RETRY_LAYER:
        if digest(text) == RETRY_LAYER[path][0]:
            text = before_ordinary_retry(path, text)
        if path == 'src/ios/Providers/ProviderTurnCompaction.swift' and digest(text) == '812f08a36afd88a5f4575abca03778e6ea194f134dd4de311e431d9d2122de54':
            text = before_concurrency_recovery_fix(text)
    if path == VM and digest(text) == CONCURRENCY_VM_SHA:
        text = before_compaction_repair_vm(text)
    if path == VM and digest(text) == SCHEDULE_COPY_SHA:
        text = before_schedule_copy(text)
    row = fixture()['files'][path]
    identity = digest(text)
    if identity == row['prior_sha256']:
        return text
    if path in LIVE_SHA and identity == LIVE_SHA[path]:
        text = restore_live433(path, text, row, reviewed433(path, row))
    original = text
    for after, before in row['hunks']:
        if not after or not before or after == before or text.count(after) != 1:
            raise AssertionError('Approved cumulative hunk must be exact and unique: ' + path + ' (error432)')
        text = text.replace(after, before, 1)
    if digest(original) != row['current_sha256'] or digest(text) != row['prior_sha256']:
        raise AssertionError('Approved cumulative hunk must be exact and unique: ' + path + ' (error432 full candidate)')
    return text


def check_live433(path, live, current, restored, row, changes):
    bad_sources = [current, restored, live + '\n// extra\n', live.replace('\n', '\r\n')]
    # Walk changes incrementally so stacked hunks on the same region also produce distinct invalid states.
    for after, before in changes:
        if live.count(after) == 1:
            for alt in ('', before, after + after, after + '// altered\n'):
                bad_sources.append(live.replace(after, alt, 1))
    # Rolling back an older error hunk alone leaves a forbidden hybrid.
    for after, before in row['hunks']:
        assert live.count(after) == 1, path
        bad_sources.append(live.replace(after, before, 1))
    rejected = 0
    for bad in dict.fromkeys(bad_sources):
        assert bad != live, path
        try:
            restore_live433(path, bad, row, changes)
        except AssertionError:
            rejected += 1
        else:
            raise AssertionError('unapproved live 433 file accepted: ' + path)
    return rejected


def main():
    rejected = 0
    hunks = 0
    new_rejected = 0
    for path, row in fixture()['files'].items():
        candidate = (ROOT / path).read_bytes().decode('utf-8')
        if path == VM:
            assert digest(candidate) == '390d78845e767ee520c71ee3d9e01d6f2aaac1a655088a67fe932b54e690dc87', 'unexpected live VM' 
        if path in RETRY_LAYER:
            live = before_ordinary_retry(path, candidate)
            for bad in (live, candidate + ' ', candidate.replace('\n', '\r\n'), candidate[:-8]):
                try:
                    before_ordinary_retry(path, bad)
                except AssertionError:
                    continue
                raise AssertionError('unapproved ordinary retry change accepted: ' + path)
        else:
            live = project_build438_to_resume_layer(path, candidate)
        if path == VM and digest(live) == CONCURRENCY_VM_SHA:
            live = before_compaction_repair_vm(live)
        if path == VM:
            raw = live
            live = before_schedule_copy(raw)
            for bad in [live, raw+'\n// extraneous', *(raw.replace(a,b) for b,a in SCHEDULE_COPY)]:
                try:
                    before_schedule_copy(bad)
                except AssertionError:
                    continue
                raise AssertionError('partial schedule-copy revert accepted')
            assert project_error_preservation432(path, raw) == project_error_preservation432(path, live)
        if path == 'src/ios/Providers/ProviderTurnCompaction.swift':
            raw = live
            live = before_concurrency_recovery_fix(raw)
            for bad in (raw + '\n// unauthorized concurrent recovery delta\n', live.replace('pendingObservations', 'pendingObservation')):
                try:
                    before_concurrency_recovery_fix(bad)
                except AssertionError:
                    continue
                raise AssertionError('partial concurrency recovery inverse accepted')
            assert project_error_preservation432(path, raw) == project_error_preservation432(path, live)
        current = live
        if path in LIVE_SHA:
            changes = reviewed433(path, row)
            current = restore_live433(path, live, row, changes)
        assert digest(current) == row['current_sha256'], path
        restored = project_error_preservation432(path, current)
        assert project_error_preservation432(path, candidate) == restored, path
        if path in LIVE_SHA:
            assert project_error_preservation432(path, live) == restored, path
            new_rejected += check_live433(path, live, current, restored, row, changes)
        assert digest(restored) == row['prior_sha256'], path
        assert project_error_preservation432(path, restored) == restored
        for bad in (current + '\n// unauthorized delta\n', current.replace('\n', '\r\n')):
            try:
                project_error_preservation432(path, bad)
            except AssertionError:
                rejected += 1
            else:
                raise AssertionError('unapproved error source accepted: ' + path)
        for after, before in row['hunks']:
            hunks += 1
            for alt in (after + after, after + '\n// mutated error hunk\n', before):
                changed = current.replace(after, alt, 1)
                if changed == restored:
                    continue
                try:
                    project_error_preservation432(path, changed)
                except AssertionError:
                    rejected += 1
                else:
                    raise AssertionError('mutated error hunk accepted: ' + path)
    assert (hunks, rejected, new_rejected) == (27, 90, 104), (hunks, rejected, new_rejected)
    print(f'ERROR_PRESERVATION_433_INVERSE_PASS files={len(LIVE_SHA)} rejected={new_rejected}')
    print(f'ERROR_PRESERVATION_INVERSE_PASS files={len(PATHS)} hunks={hunks} rejected={rejected}; exact byte proof only')


if __name__ == '__main__':
    main()
