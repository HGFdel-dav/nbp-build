#!/usr/bin/env python3
"""Exact fixed inverse of the authorized error-preservation delta on 20a25126.
Frozen 432/428/427/425/389 fixtures remain byte-identical. Not runtime proof.
"""
from pathlib import Path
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


# Inverse for this candidate only. Always check both complete files in addition
# to each hunk. No source discovery, generation or Git fallback during validation.
from functools import lru_cache

@lru_cache(maxsize=1)
def api437_rows():
    data = (FIXTURE.parent/'auto_api437.projection.json').read_bytes()
    assert digest(data) == '955054b5ef3da48f53a3a916618af3d14f735394fc39159109b9c25a76e3a17e'
    obj = json.loads(data)
    assert obj['parent'] == '5acdcf801bcd2485042601dd50242898aa864f9a'
    assert set(obj['files']) == (PATHS - {'src/ios/Providers/OpenAI/OpenAIProvider.swift'}) | {'src/ios/Agent/Chat/AIChatViewModel+ProviderFactory.swift'}
    return obj['files']


BUILD438_API_LAYER = FIXTURE.parent / 'build438_api_layer.projection.json'
BUILD438_API_LAYER_SHA = '03338602c21cbb03881a22451f24145751fa40d10bdfee4a3cb7b5e779e039d6'

def project_build438_to_api_layer(path, text):
    """Remove exact official/ordinary overlays before checking the auto-API layer."""
    raw = BUILD438_API_LAYER.read_bytes()
    assert digest(raw) == BUILD438_API_LAYER_SHA, 'Unreviewed build438 API-layer projection'
    layer = json.loads(raw)
    assert layer['schema'] == 1 and layer['layer'] == 'api'
    row = layer['files'].get(path)
    if row is None or digest(text) != row['from_sha256']:
        return text
    lines = text.splitlines(keepends=True)
    for edit in sorted(row['edits'], key=lambda x: x['start'], reverse=True):
        start, end = edit['start'], edit['end']
        assert lines[start:end] == edit['expected'], 'Merged API-layer hunk mismatch: ' + path
        lines[start:end] = edit['replacement']
    result = ''.join(lines)
    assert digest(result) == row['to_sha256'], 'Failed exact build438 API-layer inverse: ' + path
    return result


def before_api437(path, text):
    text = project_build438_to_api_layer(path, text)
    row = api437_rows()[path]
    assert digest(text) == row['after'], 'unauthorized auto-API candidate: ' + path
    for after, before in row['hunks']:
        assert after and before and after != before and text.count(after) == 1, path
        text = text.replace(after, before, 1)
    assert digest(text) == row['before'], 'not the exact 437 input: ' + path
    return text


def check_api437():
    count = rejected = 0
    for path, row in api437_rows().items():
        live = (ROOT/path).read_bytes().decode('utf-8')
        api_live = project_build438_to_api_layer(path, live)
        base = before_api437(path, api_live)
        assert api_live != base
        samples = [base, api_live+'\n// other delta\n', api_live.replace('\n','\r\n')]
        for after, before in row['hunks']:
            count += 1
            samples += [api_live.replace(after, alt, 1) for alt in ('', after+after, before, after+' ')]
        for sample in samples:
            assert sample != live
            try:
                before_api437(path, sample)
            except AssertionError:
                rejected += 1
            else:
                raise AssertionError('unapproved auto-API delta accepted: '+path)
    print('AUTO_API437_INVERSE_PASS files=5 hunks=%d rejected=%d' % (count, rejected))


def project_error_preservation432(path, text):
    text = project_build438_to_api_layer(path, text)
    if path in api437_rows() and digest(text) == api437_rows()[path]['after']:
        text = before_api437(path, text)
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
    check_api437()
    rejected = 0
    hunks = 0
    new_rejected = 0
    for path, row in fixture()['files'].items():
        candidate = (ROOT / path).read_bytes().decode('utf-8')
        live = candidate
        if path in api437_rows():
            live = before_api437(path, candidate)
        else:
            live = project_build438_to_api_layer(path, candidate)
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
            try:
                project_error_preservation432(path, raw)
            except AssertionError:
                pass
            else:
                raise AssertionError('unprojected concurrency source accepted')
        current = live
        if path in LIVE_SHA:
            changes = reviewed433(path, row)
            current = restore_live433(path, live, row, changes)
        assert digest(current) == row['current_sha256'], path
        restored = project_error_preservation432(path, current)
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
