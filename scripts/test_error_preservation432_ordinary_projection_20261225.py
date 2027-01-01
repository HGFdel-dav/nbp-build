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


# Only the approved 405ce526 recovery overlay is inverted, in memory.
# Fixed full-file locks and exact hunks; old fixtures and counts stay unchanged.
RECOVERY438_PARENT = '8b33a09a5e2a3240dd10bc9c3452bb8ce8849c9c'
RECOVERY438_CANDIDATE = '405ce5267979c232310f5fb458d9d858ee3b51d2'
RECOVERY438_ROWS_SHA = '0bd8feac35bf7c50420f2a2d45a72a3fda2147e86eb29c8402f727d46aa2c559'
RECOVERY438_ROWS = json.loads(r'''{
  "src/ios/Agent/Chat/AIChatViewModel.swift": {
    "from_sha256": "ab55b12e535fcc2e916f6be983a96f64a8209799037d059840121b0191138d56",
    "hunks": [
      [
        "                // thing that was wrong. Only real progress earns another pass.\n                if (budgetOnly || (compactionsThisLoop < Self.maxInLoopCompactions && !lastInLoopCompactionMadeNoProgress)),\n                   let anchorId = compactAnchorId {\n                    if budgetOnly { budgetCompactionsThisLoop += 1 } else { compactionsThisLoop += 1 }\n                    let sizeBefore = measureOutboundContextTokens()\n                    logger.info(\"[Context] In-loop near capacity — auto-compacting (\\(compactionsThisLoop)/\\(Self.maxInLoopCompactions)) turnCount=\\(turnCount) measured=\\(sizeBefore) budgetOnly=\\(budgetOnly)\")\n                    let compactOutcome = await ProviderTurnRun.$isRecoverySummary.withValue(true) {\n                        await ProviderTurnRun.$current.withValue(nil) {\n                            await compactBefore(anchorId, allowDuringProcessing: true, explicitRawAnchor: safeTarget?.rawId)\n                        }\n                    }\n                    logger.info(\"[CompactDiag] in-loop outcome=\\(compactOutcome.rawValue) budgetOnly=\\(budgetOnly)\")\n                    // Failure is not evidence that a successful summary cannot shrink\n                    // context. Stop resumably, retaining history/queue for same-session retry.\n                    if Task.isCancelled || compactOutcome == .cancelled {\n                        compactionQueueBlockedSessionId = sessionId\n                        canResume = true\n",
        "                // thing that was wrong. Only real progress earns another pass.\n                if (budgetOnly || (compactionsThisLoop < Self.maxInLoopCompactions && !lastInLoopCompactionMadeNoProgress)),\n                   let anchorId = compactAnchorId {\n                    if budgetOnly { budgetCompactionsThisLoop += 1 } else { compactionsThisLoop += 1 }\n                    let sizeBefore = measureOutboundContextTokens()\n                    logger.info(\"[Context] In-loop near capacity — auto-compacting (\\(compactionsThisLoop)/\\(Self.maxInLoopCompactions)) turnCount=\\(turnCount) measured=\\(sizeBefore) budgetOnly=\\(budgetOnly)\")\n                    let compactOutcome = await compactBefore(anchorId, allowDuringProcessing: true, explicitRawAnchor: safeTarget?.rawId)\n                    logger.info(\"[CompactDiag] in-loop outcome=\\(compactOutcome.rawValue) budgetOnly=\\(budgetOnly)\")\n                    // Failure is not evidence that a successful summary cannot shrink\n                    // context. Stop resumably, retaining history/queue for same-session retry.\n                    if Task.isCancelled || compactOutcome == .cancelled {\n                        compactionQueueBlockedSessionId = sessionId\n                        canResume = true\n"
      ]
    ],
    "to_sha256": "390d78845e767ee520c71ee3d9e01d6f2aaac1a655088a67fe932b54e690dc87"
  },
  "src/ios/Providers/OpenAI/OpenAIAgentProvider.swift": {
    "from_sha256": "9229000515988de46a0e41975c441597eca713eafb326e8a24c3862863f5a6c3",
    "hunks": [
      [
        "                        default:\n                            break\n                        }\n                    }\n                    continuation.finish()\n                } catch {\n                    let failure: Error = (error as? ProviderTurnLimitRejection).map { $0 as Error }\n                        ?? (error as? ProviderContextCapacityRejection).map { $0 as Error }\n                        ?? self.provider.mapError(error)\n                    continuation.finish(throwing: failure)\n                }\n            }\n            continuation.onTermination = { _ in task.cancel() }\n        }\n    }\n",
        "                        default:\n                            break\n                        }\n                    }\n                    continuation.finish()\n                } catch {\n                    let failure = (error as? ProviderTurnLimitRejection).map { $0 as Error } ?? self.provider.mapError(error)\n                    continuation.finish(throwing: failure)\n                }\n            }\n            continuation.onTermination = { _ in task.cancel() }\n        }\n    }\n"
      ],
      [
        "                        if payload == \"[DONE]\" { break }\n\n                        guard let data = payload.data(using: .utf8),\n                              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }\n\n                        let type = event[\"type\"] as? String ?? \"\"\n                        if let failure = self.provider.streamLimitRejection(in: event, payloadBytes: payload.utf8.count, responses: true) {\n                            throw failure\n                        }\n                        if let error = ProviderServiceError.streamError(in: event) {\n                            if case .providerError(let msg) = error { throw LLMError.providerError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)) }\n                            if case .transientError(let msg, let code) = error { throw LLMError.transientError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048), statusCode: code) }\n                            throw error\n                        }\n\n",
        "                        if payload == \"[DONE]\" { break }\n\n                        guard let data = payload.data(using: .utf8),\n                              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }\n\n                        let type = event[\"type\"] as? String ?? \"\"\n                        if let error = ProviderServiceError.streamError(in: event) {\n                            if case .providerError(let msg) = error { throw LLMError.providerError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)) }\n                            if case .transientError(let msg, let code) = error { throw LLMError.transientError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048), statusCode: code) }\n                            throw error\n                        }\n\n"
      ],
      [
        "                    if !diagYieldedAnyContent && !sawReasoningFieldEver {\n                        let preview = diagFirstLines.joined(separator: \" | \")\n                        logger.warning(\"[OpenAIStream] empty stream diagnostic — totalLines=\\(diagLineCount) dataLines=\\(diagDataLineCount) firstLines=\\(preview)\")\n                    }\n                    continuation.finish()\n                } catch {\n                    let failure: Error = (error as? ProviderTurnLimitRejection).map { $0 as Error }\n                        ?? (error as? ProviderContextCapacityRejection).map { $0 as Error }\n                        ?? self.provider.mapError(error)\n                    continuation.finish(throwing: failure)\n                }\n            }\n            continuation.onTermination = { _ in task.cancel() }\n        }\n    }\n\n",
        "                    if !diagYieldedAnyContent && !sawReasoningFieldEver {\n                        let preview = diagFirstLines.joined(separator: \" | \")\n                        logger.warning(\"[OpenAIStream] empty stream diagnostic — totalLines=\\(diagLineCount) dataLines=\\(diagDataLineCount) firstLines=\\(preview)\")\n                    }\n                    continuation.finish()\n                } catch {\n                    continuation.finish(throwing: self.provider.mapError(error))\n                }\n            }\n            continuation.onTermination = { _ in task.cancel() }\n        }\n    }\n\n"
      ],
      [
        "                        guard let data = payload.data(using: .utf8),\n                              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }\n\n                        // HTTP 200 can still carry a structured service error.\n                        // Preserve string codes/types; never synthesize an HTTP\n                        // status from an arbitrary numeric JSON error code.\n                        if let failure = self.provider.streamLimitRejection(in: event, payloadBytes: payload.utf8.count, responses: false) {\n                            throw failure\n                        }\n                        if let error = ProviderServiceError.streamError(in: event) {\n                            if case .providerError(let msg) = error { throw LLMError.providerError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)) }\n                            if case .transientError(let msg, let code) = error { throw LLMError.transientError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048), statusCode: code) }\n                            throw error\n                        }\n\n",
        "                        guard let data = payload.data(using: .utf8),\n                              let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }\n\n                        // HTTP 200 can still carry a structured service error.\n                        // Preserve string codes/types; never synthesize an HTTP\n                        // status from an arbitrary numeric JSON error code.\n                        if let error = ProviderServiceError.streamError(in: event) {\n                            if case .providerError(let msg) = error { throw LLMError.providerError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)) }\n                            if case .transientError(let msg, let code) = error { throw LLMError.transientError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048), statusCode: code) }\n                            throw error\n                        }\n\n"
      ],
      [
        "                } catch {\n                    // Failed recovery is terminal for this run, not a key/network/group retry.\n                    if Task.isCancelled || Self.isTurnCancellation(error) {\n                        lifecycle.cancel(\"parent_cancel\"); terminal = \"cancelled\"\n                        continuation.finish(throwing: CancellationError())\n                    }\n                    else if var capacity = error as? ProviderContextCapacityRejection {\n                        capacity.exposedOutput = capacity.exposedOutput || emitted\n                        continuation.finish(throwing: capacity)\n                    }\n                    else if error is ProviderClientAdmissionRejection || error is ProviderChatAPINoReplayFailure { continuation.finish(throwing: error) }\n                    else if let rejection = error as? ProviderTurnLimitRejection {\n                        lifecycle.event(\"verification\", [\"recorded\":\"0\", \"reason\":rejection.traceStop, \"error_code\":String(rejection.causeCode ?? 0)])\n                        logger.info(\"[TurnCompact] stopped stage=\\(String(describing: rejection.stop)) serverRejection=\\(rejection.confirmedServerRejection) causeCode=\\(rejection.causeCode ?? 0)\")\n                        continuation.finish(throwing: rejection.afterOutput(emitted))\n                    }\n                    else if failure != nil || run.hasSummaryRecovery() {\n",
        "                } catch {\n                    // Failed recovery is terminal for this run, not a key/network/group retry.\n                    if Task.isCancelled || Self.isTurnCancellation(error) {\n                        lifecycle.cancel(\"parent_cancel\"); terminal = \"cancelled\"\n                        continuation.finish(throwing: CancellationError())\n                    }\n                    else if error is ProviderClientAdmissionRejection || error is ProviderChatAPINoReplayFailure || error is ProviderContextCapacityRejection { continuation.finish(throwing: error) }\n                    else if let rejection = error as? ProviderTurnLimitRejection {\n                        lifecycle.event(\"verification\", [\"recorded\":\"0\", \"reason\":rejection.traceStop, \"error_code\":String(rejection.causeCode ?? 0)])\n                        logger.info(\"[TurnCompact] stopped stage=\\(String(describing: rejection.stop)) serverRejection=\\(rejection.confirmedServerRejection) causeCode=\\(rejection.causeCode ?? 0)\")\n                        continuation.finish(throwing: rejection.afterOutput(emitted))\n                    }\n                    else if failure != nil || run.hasSummaryRecovery() {\n"
      ]
    ],
    "to_sha256": "cb27576a3256097a159df32229310b3a8a464e7d0e71e87ffca091ed2b8a12cd"
  },
  "src/ios/Providers/OpenAI/OpenAIProvider.swift": {
    "from_sha256": "85d1b2c665444d95a22ce91e4e7154b890f412cc814617955f888d6bb8a3331b",
    "hunks": [
      [
        "        let after = line.dropFirst(5)\n        return after.first == \" \" ? String(after.dropFirst()) : String(after)\n    }\n\n    // MARK: - Error Handling\n\n    func streamLimitRejection(in event: [String: Any], payloadBytes: Int, responses: Bool) -> Error? {\n        guard let failure = ProviderStreamLimitRejection.parse(event: event,\n            payloadBytes: payloadBytes, responses: responses,\n            allowCapacity: ProviderTurnRun.current != nil) else { return nil }\n        if var capacity = failure as? ProviderContextCapacityRejection {\n            if let context = turnCompactionContext {\n                capacity.originIsCurrent = { await context.validate() }\n            }\n            return capacity\n        }\n        return failure\n    }\n\n    func mapError(_ error: Error) -> LLMError {\n        if error is CancellationError { return .cancelled }\n        let nsError = error as NSError\n        if nsError.domain == NSURLErrorDomain {\n            if nsError.code == NSURLErrorCancelled { return .cancelled }\n            return .networkError(underlying: error)\n",
        "        let after = line.dropFirst(5)\n        return after.first == \" \" ? String(after.dropFirst()) : String(after)\n    }\n\n    // MARK: - Error Handling\n\n    func mapError(_ error: Error) -> LLMError {\n        if error is CancellationError { return .cancelled }\n        let nsError = error as NSError\n        if nsError.domain == NSURLErrorDomain {\n            if nsError.code == NSURLErrorCancelled { return .cancelled }\n            return .networkError(underlying: error)\n"
      ],
      [
        "                        let stored = codexRequest.remember(complete: true, allowed: allowed && !Task.isCancelled)\n                        logger.info(\"[CodexCompatibility] complete=1 remembered=\\(stored ? 1 : 0) profile=\\(codexRequest.profile.rawValue)\")\n                    }\n                    network?.end(cancelled: Task.isCancelled)\n                    continuation.finish()\n                } catch {\n                    let outputError: Error = (error as? CompactSummaryFailure).map { $0 as Error }\n                        ?? (error as? ProviderTurnLimitRejection).map { $0 as Error }\n                        ?? (error as? ProviderContextCapacityRejection).map { $0 as Error }\n                        ?? self.mapError(error)\n                    network?.end(error: error, cancelled: Task.isCancelled)\n                    continuation.finish(throwing: outputError)\n                }\n            }\n            // Normal finish is already terminal; only consumer cancellation\n            // cancels the pump. The locked state arbitrates cancel/EOF/error.\n",
        "                        let stored = codexRequest.remember(complete: true, allowed: allowed && !Task.isCancelled)\n                        logger.info(\"[CodexCompatibility] complete=1 remembered=\\(stored ? 1 : 0) profile=\\(codexRequest.profile.rawValue)\")\n                    }\n                    network?.end(cancelled: Task.isCancelled)\n                    continuation.finish()\n                } catch {\n                    let outputError: Error = (error as? CompactSummaryFailure).map { $0 as Error } ?? self.mapError(error)\n                    network?.end(error: error, cancelled: Task.isCancelled)\n                    continuation.finish(throwing: outputError)\n                }\n            }\n            // Normal finish is already terminal; only consumer cancellation\n            // cancels the pump. The locked state arbitrates cancel/EOF/error.\n"
      ],
      [
        "                              let event = try? JSONSerialization.jsonObject(with: eventData) as? [String: Any] else {\n                            network?.malformed()\n                            continue\n                        }\n                        try Task.checkCancellation()\n                        if let progressTouch { await progressTouch() }\n                        if let failure = self.streamLimitRejection(in: event, payloadBytes: payload.utf8.count, responses: !useChat) {\n                            throw failure\n                        }\n                        if let error = ProviderServiceError.streamError(in: event) {\n                            network?.event(event, text: nil, usage: false, useChat: useChat)\n                            if case .providerError(let msg) = error { throw LLMError.providerError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)) }\n                            if case .transientError(let msg, let code) = error { throw LLMError.transientError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048), statusCode: code) }\n                            throw error\n                        }\n",
        "                              let event = try? JSONSerialization.jsonObject(with: eventData) as? [String: Any] else {\n                            network?.malformed()\n                            continue\n                        }\n                        try Task.checkCancellation()\n                        if let progressTouch { await progressTouch() }\n                        if let error = ProviderServiceError.streamError(in: event) {\n                            network?.event(event, text: nil, usage: false, useChat: useChat)\n                            if case .providerError(let msg) = error { throw LLMError.providerError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048)) }\n                            if case .transientError(let msg, let code) = error { throw LLMError.transientError(message: ProviderChatAPINoReplayFailure.safeRecoveryReason(msg, limit: 2048), statusCode: code) }\n                            throw error\n                        }\n"
      ]
    ],
    "to_sha256": "aaafb829cb9de508aeb50f1dce0ad94aac9560de2092e072a00eed5c1ce366ab"
  },
  "src/ios/Providers/ProviderChatAPI.swift": {
    "from_sha256": "d3b8bf1025c6ea159f257e519446292ba4ad2ae62d46beb084a7e3100a17288b",
    "hunks": [
      [
        "              ProviderCapacityNumbers.limit(error: error) != nil else { return false }\n        let lowerMessage = message.lowercased()\n        return lowerMessage.contains(\"input exceeds the context window\")\n            || lowerMessage.contains(\"input exceeded the context window\")\n            || lowerMessage.contains(\"本会话上下文已超过\")\n            || lowerMessage.contains(\"会话上下文已超过\")\n    }\n}\n\n// HTTP 200 may carry a terminal SSE error, not a completed answer. Accept\n// only the same explicit limit evidence as HTTP, before generic LLM mapping.\n// payloadBytes is measured from the actual SSE payload, not re-serialized JSON.\nenum ProviderStreamLimitRejection {\n    static func parse(event: [String: Any], payloadBytes: Int, responses: Bool,\n                      allowCapacity: Bool) -> Error? {\n        guard (1...16_384).contains(payloadBytes) else { return nil }\n        let type = event[\"type\"] as? String ?? \"\"\n        let error: [String: Any]\n        if let value = event[\"error\"] as? [String: Any],\n           type.isEmpty || type == \"error\" || type == \"response.failed\" {\n            error = value\n        } else if let response = event[\"response\"] as? [String: Any],\n                  type == \"response.failed\" || response[\"status\"] as? String == \"failed\",\n                  let value = response[\"error\"] as? [String: Any] {\n            error = value\n        } else if type == \"error\" {\n            error = event\n        } else {\n            return nil\n        }\n        if var rejection = ProviderTurnLimitRejection.parseError(error) {\n            rejection.responses = responses\n            rejection.httpStatus = 200\n            return rejection\n        }\n        if allowCapacity, ProviderContextCapacityRejection.matchesError(error) {\n            return ProviderContextCapacityRejection(\n                message: \"服务商在流中明确拒绝：本会话上下文已超过上限（本次 HTTP 200，不代表回复成功）。\",\n                limitTokens: ProviderCapacityNumbers.limit(error: error))\n        }\n        return nil\n    }\n}\n\nenum ProviderChatAPIError: LocalizedError {\n    case unavailable, unverified, correctionFailed, requestScopeChanged, scopeChanged\n    var errorDescription: String? {\n",
        "              ProviderCapacityNumbers.limit(error: error) != nil else { return false }\n        let lowerMessage = message.lowercased()\n        return lowerMessage.contains(\"input exceeds the context window\")\n            || lowerMessage.contains(\"input exceeded the context window\")\n            || lowerMessage.contains(\"本会话上下文已超过\")\n            || lowerMessage.contains(\"会话上下文已超过\")\n    }\n}\n\nenum ProviderChatAPIError: LocalizedError {\n    case unavailable, unverified, correctionFailed, requestScopeChanged, scopeChanged\n    var errorDescription: String? {\n"
      ],
      [
        "    }\n    static func matches(status: Int, body: String) -> Bool {\n        guard [400, 413].contains(status), body.utf8.count <= 16_384,\n              let data = body.data(using: .utf8),\n              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],\n              let error = root[\"error\"] as? [String: Any] else { return false }\n        return matchesError(error)\n    }\n    static func matchesError(_ error: [String: Any]) -> Bool {\n        let code = (error[\"code\"] as? String)?.lowercased()\n        let type = (error[\"type\"] as? String)?.lowercased()\n        let codes = [code, type].compactMap { $0 }\n        if codes.contains(where: { $0 == \"context_length_exceeded\" || $0 == \"context_window_exceeded\" }) {\n            return true\n        }\n",
        "    }\n    static func matches(status: Int, body: String) -> Bool {\n        guard [400, 413].contains(status), body.utf8.count <= 16_384,\n              let data = body.data(using: .utf8),\n              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],\n              let error = root[\"error\"] as? [String: Any] else { return false }\n        let code = (error[\"code\"] as? String)?.lowercased()\n        let type = (error[\"type\"] as? String)?.lowercased()\n        let codes = [code, type].compactMap { $0 }\n        if codes.contains(where: { $0 == \"context_length_exceeded\" || $0 == \"context_window_exceeded\" }) {\n            return true\n        }\n"
      ]
    ],
    "to_sha256": "787d027494c97c3749b9613a5808bf1260fcf92b9943b8fa53d0eef14e8993cb"
  },
  "src/ios/Providers/ProviderTurnCompaction.swift": {
    "from_sha256": "ad5e0685908882e3e8fc7f8ae99119879dfc8301e72546516e4b294807e40856",
    "hunks": [
      [
        "    private static func hasExplicitTurnLimitMessage(_ message: String) -> Bool {\n        let normalized = message\n            .replacingOccurrences(of: \"\\u{00A0}\", with: \" \")\n            .replacingOccurrences(of: \"\\u{3000}\", with: \" \")\n            .split(whereSeparator: { $0.isWhitespace })\n            .joined(separator: \" \")\n        // Generic error fields authorize recovery only for a complete, explicit\n        // refusal. An arbitrary trailing clause can change the meaning (quota,\n        // login or an uncertain diagnosis), so do not accept `.*` suffixes.\n        let patterns = [\n            #\"(?i)^(?:当前\\s*)?(?:会话|对话|线程)\\s*(?:已达|已达到|超过)\\s*(\\d{1,6})\\s*(?:轮|回合|次)\\s*(?:上限|限制)(?:[，。.!！]\\s*请(?:新开会话|新建会话|开启新会话)继续(?:[（(]前面已完成对话不受影响[）)])?)?[。.!！]?$\"#,\n            #\"(?i)^(?:(?:the\\s+)?current\\s+|this\\s+|the\\s+)?(?:session|conversation|thread)\\s+(?:has\\s+)?(?:reached|hit|exceeded)\\s+(?:(?:the|its)\\s+)?(?:maximum|limit|cap)\\s*(?:of|is|:)?\\s*(\\d{1,6})\\s*-?\\s*(?:turns?|rounds?)[.!]?$\"#,\n            #\"(?i)^(?:(?:the\\s+)?current\\s+|this\\s+|the\\s+)?(?:session|conversation|thread)\\s+(?:has\\s+)?(?:reached|hit|exceeded)\\s+(?:(?:the|its)\\s+)?(\\d{1,6})\\s*-?\\s*(?:turns?|rounds?)\\s*(?:limit|maximum|cap)[.!]?$\"#\n        ]\n        return patterns.contains { pattern in\n            guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }\n            let range = NSRange(normalized.startIndex..., in: normalized)\n            guard let match = regex.firstMatch(in: normalized, range: range),\n                  let digits = Range(match.range(at: 1), in: normalized),\n                  let limit = Int(normalized[digits]) else { return false }\n            return (2...1_000_000).contains(limit)\n        }\n    }\n}\n\n// MARK: - Bounded, metadata-only compaction lifecycle\n// The same attempt follows recovery -> summary -> HTTP -> marker -> retry.\n",
        "    private static func hasExplicitTurnLimitMessage(_ message: String) -> Bool {\n        let normalized = message\n            .replacingOccurrences(of: \"\\u{00A0}\", with: \" \")\n            .replacingOccurrences(of: \"\\u{3000}\", with: \" \")\n            .split(whereSeparator: { $0.isWhitespace })\n            .joined(separator: \" \")\n        let patterns = [\n            #\"(?i)^(?:当前\\s*)?(?:会话|对话|线程)\\s*(?:已达|已达到|超过)\\s*\\d{1,6}\\s*(?:轮|回合|次)\\s*(?:上限|限制)(?:[，。.!！].*)?$\"#,\n            #\"(?i)^(?:(?:the\\s+)?current\\s+|this\\s+|the\\s+)?(?:session|conversation|thread)\\s+(?:has\\s+)?(?:reached|hit|exceeded)\\s+(?:(?:the|its)\\s+)?(?:maximum|limit|cap)\\s*(?:of|is|:)?\\s*\\d{1,6}\\s*-?\\s*(?:turns?|rounds?)(?:[.!].*)?$\"#,\n            #\"(?i)^(?:(?:the\\s+)?current\\s+|this\\s+|the\\s+)?(?:session|conversation|thread)\\s+(?:has\\s+)?(?:reached|hit|exceeded)\\s+(?:(?:the|its)\\s+)?\\d{1,6}\\s*-?\\s*(?:turns?|rounds?)\\s*(?:limit|maximum|cap)(?:[.!].*)?$\"#\n        ]\n        return patterns.contains { pattern in\n            guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }\n            let range = NSRange(normalized.startIndex..., in: normalized)\n            return regex.firstMatch(in: normalized, range: range) != nil\n        }\n    }\n}\n\n// MARK: - Bounded, metadata-only compaction lifecycle\n// The same attempt follows recovery -> summary -> HTTP -> marker -> retry.\n"
      ],
      [
        "    }\n    static func parse(status: Int, body: String) -> Self? {\n        guard [400,409,422].contains(status), body.utf8.count <= 16_384,\n              let data = body.data(using: .utf8),\n              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any],\n              let error = root[\"error\"] as? [String:Any] else { return nil }\n        return parseError(error)\n    }\n\n    /// Shared structured evidence for HTTP and bounded SSE error envelopes.\n    /// The transport gate belongs to each caller; never invent an HTTP 400.\n    static func parseError(_ error: [String: Any]) -> Self? {\n        let code = error[\"code\"] as? String\n        let type = error[\"type\"] as? String\n        let message = error[\"message\"] as? String ?? \"\"\n        let symbolic = [code, type].contains(\"session_turn_limit_exceeded\")\n        // Some compatible gateways preserve the turn-limit meaning but\n        // downgrade both fields to invalid_request_error. Accept that only\n        // with a strict message shape; never widen this to generic 400s.\n        let genericFields = [code, type].compactMap { $0 }.filter { !$0.isEmpty }\n        let compatibleInvalidRequest = genericFields.contains(\"invalid_request_error\")\n            && genericFields.allSatisfy { $0 == \"invalid_request_error\" }\n            && Self.hasExplicitTurnLimitMessage(message)\n        guard symbolic || compatibleInvalidRequest else { return nil }\n        // The symbolic code permits recovery; the compatibility path also\n        // stores a numeric limit when the message exposes one, but never\n        // invents a universal default such as 100 when the server omitted it.\n        var limit: Int?\n",
        "    }\n    static func parse(status: Int, body: String) -> Self? {\n        guard [400,409,422].contains(status), body.utf8.count <= 16_384,\n              let data = body.data(using: .utf8),\n              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any],\n              let error = root[\"error\"] as? [String:Any] else { return nil }\n        let code = error[\"code\"] as? String\n        let type = error[\"type\"] as? String\n        let message = error[\"message\"] as? String ?? \"\"\n        let symbolic = [code, type].contains(\"session_turn_limit_exceeded\")\n        // Some compatible gateways preserve the turn-limit meaning but\n        // downgrade both fields to invalid_request_error. Accept that only\n        // with a strict message shape; never widen this to generic 400s.\n        let compatibleInvalidRequest = [code, type].contains(\"invalid_request_error\")\n            && Self.hasExplicitTurnLimitMessage(message)\n        guard symbolic || compatibleInvalidRequest else { return nil }\n        // The symbolic code permits recovery; the compatibility path also\n        // stores a numeric limit when the message exposes one, but never\n        // invents a universal default such as 100 when the server omitted it.\n        var limit: Int?\n"
      ]
    ],
    "to_sha256": "fb688d3e4657067b413344415242515c231563d4da27b7dd27cfa4d12fff703c"
  }
}''')

@lru_cache(maxsize=1)
def recovery438_rows():
    assert digest(json.dumps(RECOVERY438_ROWS, sort_keys=True, separators=(',', ':'))) == RECOVERY438_ROWS_SHA, 'unreviewed recovery438 fixed fixture'
    assert set(RECOVERY438_ROWS) == PATHS
    lineage = subprocess.check_output(['git', 'rev-list', '--parents', '-1', RECOVERY438_CANDIDATE], cwd=ROOT).decode().split()
    assert lineage == [RECOVERY438_CANDIDATE, RECOVERY438_PARENT]
    for path, row in RECOVERY438_ROWS.items():
        for rev, field in ((RECOVERY438_CANDIDATE, 'from_sha256'), (RECOVERY438_PARENT, 'to_sha256')):
            assert digest(subprocess.check_output(['git', 'show', rev + ':' + path], cwd=ROOT)) == row[field], (path, rev)
    return RECOVERY438_ROWS


from swift438_compile_projection import before_compile_fix

# Historical comparisons only. A new hash cannot be inferred during the test.
# Production extraction and current-behaviour tests must still read the live files.
PARENT439 = '97d5fac2b1e7f9c4a1198ea59c8e687125882967'
INPUT439 = {
    API: ('87e96f4c8f05475203ddac8c6ba9d7c004aa540730c54d3f19e3ec8e5772204b', 'd3b8bf1025c6ea159f257e519446292ba4ad2ae62d46beb084a7e3100a17288b'),
    'src/ios/Providers/ProviderTurnCompaction.swift': ('194afc4bf531747dd0c435def5bca09bf3b76b0ad250dd90759144bc13dbd697', 'ad5e0685908882e3e8fc7f8ae99119879dfc8301e72546516e4b294807e40856'),
    'src/ios/Providers/OpenAI/OpenAIAgentProvider.swift': ('a08382f0f3e35ce64a9b50ef312ff9d67ffd2b205ca08c8bf5e312f146a5641d', '9229000515988de46a0e41975c441597eca713eafb326e8a24c3862863f5a6c3'),
    'src/ios/Providers/OpenAI/OpenAIProvider.swift': ('332214d6fcddf6d348552484acf95efb02a4843238548410d9f704b2455f775e', '85d1b2c665444d95a22ce91e4e7154b890f412cc814617955f888d6bb8a3331b'),
}

@lru_cache(maxsize=4)
def parent439(path):
    assert path in INPUT439
    raw = subprocess.check_output(['git','show',PARENT439 + ':' + path],cwd=ROOT)
    assert digest(raw) == INPUT439[path][1], path
    return raw.decode('utf-8')

def before_endpoint439(path, text, strict=False):
    if path not in INPUT439:
        return text
    if digest(text) != INPUT439[path][0]:
        if strict:
            raise AssertionError('unreviewed 439 recovery input: ' + path)
        return text
    return parent439(path)

def before_unified_recovery438(path, text):
    """Strict inverse: unknown, hybrid and already-reverted live files fail."""
    assert path in PATHS, 'unreviewed recovery438 path'
    row = recovery438_rows()[path]
    text = before_compile_fix(path, text)
    assert digest(text) == row['from_sha256'], 'unreviewed recovery438 source: ' + path
    for after, before in row['hunks']:
        assert after and before and after != before and text.count(after) == 1, 'recovery438 hunk must be unique: ' + path
        text = text.replace(after, before, 1)
    assert digest(text) == row['to_sha256'], 'recovery438 inverse is not the fixed parent: ' + path
    return text


def project_unified_recovery438(path, text):
    # Older exact intermediate snapshots must still reach the unchanged chain.
    row = recovery438_rows().get(path)
    if row is None:
        return text
    text = before_compile_fix(path, before_endpoint439(path, text))
    if digest(text) != row['from_sha256']:
        return text
    return before_unified_recovery438(path, text)


def check_unified_recovery438():
    rejected = hunks = 0
    for path, row in recovery438_rows().items():
        live = (ROOT / path).read_bytes().decode('utf-8')
        prior = subprocess.check_output(['git', 'show', RECOVERY438_PARENT + ':' + path], cwd=ROOT).decode('utf-8')
        before_compile_fix(path, live, require_live=True)
        assert project_unified_recovery438(path, live) == prior
        if path in INPUT439:
            for wrong in (parent439(path), live[:-1], live+' ', live.replace('\n','\r\n')):
                assert before_endpoint439(path, wrong) == wrong
                try:
                    before_endpoint439(path, wrong, strict=True)
                except AssertionError:
                    continue
                raise AssertionError('accepted partial, stale or foreign input: '+path)
            live = before_endpoint439(path, live, strict=True)
        assert before_unified_recovery438(path, live) == prior
        assert project_unified_recovery438(path, live) == prior
        assert project_unified_recovery438(path, prior) == prior
        assert project_build438_to_resume_layer(path, live) == project_build438_to_resume_layer(path, prior)
        # Keep all 76 original mutations against their original input. With the
        # two compiler fixes applied, reverting just the VM recovery hunk yields
        # a new hybrid (previously identical to `prior`); reject it separately.
        if path == VM:
            (after, before), = row['hunks']
            hybrid = live.replace(after, before, 1)
            assert hybrid not in (live, prior)
            try:
                before_unified_recovery438(path, hybrid)
            except AssertionError:
                pass
            else:
                raise AssertionError('accepted partial recovery revert')
            live = before_compile_fix(path, live, require_live=True)
        bads = [prior, '', live + '\n// unauthorized recovery delta\n', live.replace('\n', '\r\n'), live[:-1]]
        for after, before in row['hunks']:
            hunks += 1
            assert live.count(after) == 1
            bads += [live.replace(after, alt, 1) for alt in ('', after + after, after + '// altered recovery hunk\n', before)]
        for bad in dict.fromkeys(bads):
            assert bad != live, path
            try:
                before_unified_recovery438(path, bad)
            except AssertionError:
                rejected += 1
            else:
                raise AssertionError('unapproved recovery438 live source accepted: ' + path)
    assert hunks == 13 and rejected == 76, (hunks, rejected)
    print('RECOVERY438_FIXED_INVERSE_PASS files=5 hunks=%d rejected=%d; product sources unchanged' % (hunks, rejected))


BUILD438_RESUME_LAYER = FIXTURE.parent / 'build438_resume_layer.projection.json'
BUILD438_RESUME_LAYER_SHA = '181191222be45d446f323c4a25efb2590d56d902723d2243430f9dd8c5571e77'

def project_build438_to_resume_layer(path, text):
    """Remove only exact feature/API/turn-limit overlays above ordinary recovery."""
    text = project_unified_recovery438(path, text)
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
    check_unified_recovery438()
    rejected = 0
    hunks = 0
    new_rejected = 0
    for path, row in fixture()['files'].items():
        candidate = (ROOT / path).read_bytes().decode('utf-8')
        if path == VM:
            assert digest(project_unified_recovery438(path, candidate)) == '390d78845e767ee520c71ee3d9e01d6f2aaac1a655088a67fe932b54e690dc87', 'unexpected live VM'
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
