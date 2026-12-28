#!/usr/bin/env python3
"""Extract production resume logic into portable Swift 5/6 boundary stubs.

Python asserts source wiring only; it never simulates the resume algorithm.
Missing swiftc => NATIVE NOTRUN; --require-native exits nonzero. This script
never builds the iOS app, contacts models, uses devices or invokes CI.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
VM = ROOT / 'src/ios/Agent/Chat/AIChatViewModel.swift'
COMPACT = ROOT / 'src/ios/Agent/Chat/AIChatViewModel+Compaction.swift'
PERSIST = ROOT / 'src/ios/Agent/Chat/AIChatViewModel+Persistence.swift'
FIXTURE = ROOT / 'scripts/fixtures/compact_resume_20261212.swift'


def section(text, begin, end):
    assert text.count(begin) == 1, 'ambiguous begin: ' + begin
    tail = text.split(begin, 1)[1]
    assert end in tail, 'missing end: ' + end
    return tail.split(end, 1)[0]


def function(text, signature):
    """Swift brace matching ignoring comments and ordinary quoted strings."""
    assert text.count(signature) == 1, 'ambiguous function: ' + signature
    start = text.index(signature)
    opening = text.index('{', start)
    depth, i, state = 0, opening, 'code'
    while i < len(text):
        c, nxt = text[i], text[i:i+2]
        if state == 'line':
            if c == '\n': state = 'code'
        elif state == 'comment':
            if nxt == '*/': state = 'code'; i += 1
        elif state == 'string':
            if c == '\\': i += 1
            elif c == '"': state = 'code'
        elif nxt == '//': state = 'line'; i += 1
        elif nxt == '/*': state = 'comment'; i += 1
        elif c == '"': state = 'string'
        elif c == '{': depth += 1
        elif c == '}':
            depth -= 1
            if depth == 0: return text[start:i+1]
        i += 1
    raise AssertionError('unterminated function: ' + signature)


def fragments(v, c, p):
    assistant = function(v, '    private func resume(afterCompaction: Bool,')
    unanswered = function(v, '    private func resumeUnansweredUserTurn(')
    def preflight(body):
        task = body.split('        currentTask = Task { [weak self] in\n', 1)[1]
        return task.split('            do {\n                if afterCompaction { logger.info("[CompactResume] handoff=resumed") }', 1)[0]
    def scope(body):
        marker = '        let automaticTaskBudget = '
        assert marker in body, 'automatic handoff must capture budget'
        capture = marker + body.split(marker, 1)[1]
        ending = '        }\n'
        closure = capture.index('let automaticScopeValid:')
        return capture[:capture.index(ending, closure) + len(ending)]
    tail = '        if !wasProcessingOnEntry && !Task.isCancelled {'
    success = function(c, tail)
    # Queue-block reset is part of the real success tail, not duplicated logic.
    success = '        compactionQueueBlockedSessionId = nil\n' + success
    return {
        'TASK_BUDGET': function((ROOT / 'src/ios/Providers/ProviderTurnCompaction.swift').read_text(), 'final class ProviderTurnTaskBudget:'),
        'RESUME_REGION': section(v, '    // BEGIN COMPACTION RESUME', '    // END COMPACTION RESUME'),
        'USER_BUBBLE': function(v, '    static func isUserBubbleEntry('),
        'PAIRING_KEY': function(p, '    static func pairingKey('),
        'UI_RANGE': function(c, '    static func uiIndexForAnchorRaw('),
        'RESTORED_ANCHOR': function(p, '    static func restoredCompactAnchor('),
        'BUDGET_TARGET': function(c, '    func budgetCompactionTarget(') + '\n\n' + function(c, '    func withinTurnCompactionTarget('),
        'DRAIN': function(c, '    func schedulePostCompactDrain()'),
        'ENTRY': function(c, '    func autoCompactOnEntryIfNeeded()'),
        'COMPACT_ALL': function(c, '    func compactAll()'),
        'SUCCESS_TAIL': success,
        'ASSISTANT_SCOPE': scope(assistant),
        'ASSISTANT_PREFLIGHT': preflight(assistant),
        'UNANSWERED_SCOPE': scope(unanswered),
        'UNANSWERED_PREFLIGHT': preflight(unanswered),
    }


def contracts(v, c, p):
    f = fragments(v, c, p); r = f['RESUME_REGION']
    a = function(v, '    private func resume(afterCompaction: Bool,')
    arm = function(r, '    private func armCompactionResume(requiresRepair: Bool = true)')
    current = function(r, '    func currentCompactionResumeTicket()')
    gate = function(r, '    func resumeAfterSuccessfulCompaction()')
    schedule = function(r, '    func schedulePostCompactResume()')
    compact_all = function(c, '    func compactAll()')
    # A narrow cross-file capacity-failure bridge does not add another recovery
    # path. Require its exact body and failure-only caller before removing it
    # from the original three-call guard; all original gates remain unchanged.
    capacity_bridge = (function(v, '    func armContextCapacityResume(')
                       if '    func armContextCapacityResume(' in v else '')
    bridge_valid = (not capacity_bridge or
                    (capacity_bridge == '    func armContextCapacityResume() {\n        armCompactionResume()\n    }'
                     and c.count('if outcome == .failed { armContextCapacityResume() }') == 1))
    original_arm_source = v.replace(capacity_bridge, '', 1) if capacity_bridge else v
    return {
        'arm_only_on_failure': bridge_valid and original_arm_source.count('armCompactionResume()') == 1 and original_arm_source.count('armCompactionResume(requiresRepair: error is ProviderContextCapacityRejection)') == 1 and 'armCompactionResume(requiresRepair: rejection.stop == .invalidHistory)' in original_arm_source and '.summaryFailed, .commitFailed, .invalidHistory' in v and 'if compactOutcome == .failed {\n                        armCompactionResume()' in v,
        'arm_rejects_cancel_helper_remote': all(x in arm for x in ['!Task.isCancelled', '!userDidCancel', '!pendingModelSwitch', 'helperConfig == nil', 'remoteDeviceId == nil']),
        'ticket_scope_checked': all(x in current for x in ['sessionId == ticket.session', 'learnedTurnRunToken == ticket.run', '== ticket.binding', 'compactionExecutionScope() == ticket.executionScope', 'isCurrentCredentialSnapshot']),
        'history_carrier_only': all(x in current for x in ['ticket.historyStart >= 0', 'ProviderTaskHistoryFingerprint.make(agentHistory[ticket.historyStart..<ticket.historyCount]) == ticket.historyFingerprint', 'agentHistory.dropFirst(ticket.historyCount).allSatisfy', '$0.role == .assistant && $0.parts.isEmpty', '($0.reasoningContent ?? "").isEmpty', '$0.reasoningEcho == nil', '== ticket.tailRawId', '== ticket.userRawId']),
        'new_marker_before_task': all(x in gate for x in ['marker.version >= 2', 'marker.id != ticket.markerIdBefore', 'anchorIndex < taskIndex']),
        'queue_and_idle_gate': all(x in gate for x in ['!Task.isCancelled', '!isProcessing', '!isCompacting', '!isQueueBlockedByCompaction', 'promptQueue.isEmpty', '!postCompactDrainPending']),
        'consume_before_resume': gate.index('invalidateCompactionResume()') < gate.index('resume(afterCompaction: true,'),
        'handoff_task_cancelable': 'currentTask = Task { @MainActor' in schedule and '!Task.isCancelled' in schedule and 'self.postCompactDrainPending = false' in schedule,
        'inloop_does_not_handoff': 'if !wasProcessingOnEntry && !Task.isCancelled' in f['SUCCESS_TAIL'],
        'queue_preserves_drain_priority': 'if promptQueue.isEmpty' in f['SUCCESS_TAIL'] and f['SUCCESS_TAIL'].index('invalidateCompactionResume()') < f['SUCCESS_TAIL'].index('schedulePostCompactDrain()'),
        'compact_all_preserves_native_task': 'currentCompactionResumeTicket() != nil' in compact_all and 'compactionResumeTarget()' in compact_all and 'explicitRawAnchor: target.rawId' in compact_all,
        'target_before_user': 'agentHistory[start - 1].dbMessageId' in f['BUDGET_TARGET'] and 'start > 0' in f['BUDGET_TARGET'],
        'stop_invalidates': 'invalidateCompactionResume()' in function(v, '    func cancel(scope: StopScope = .everything, userInitiated: Bool = true)'),
        'model_invalidates': 'invalidateCompactionResume()' in function(v, '    func cancelWorkBoundToPreviousModel('),
        'accepted_send_invalidates': 'invalidateCompactionResume()' in function(v, '    func send(overrideText:'),
        'session_invalidates': 'if oldValue != sessionId {' in v and 'suspendCompactionResumeForReload()' in section(v, '    var sessionId: String? {', '    ///') and 'compactionResumeTicket = nil' in function(r, '    func suspendCompactionResumeForReload()'),
        'new_run_invalidates': 'invalidateCompactionResume()' in function(v, '    private func runAgentLoop(resumingAt'),
        'failed_compact_resume_keeps_ticket': a.index('if isQueueBlockedByCompaction') < a.index('invalidateCompactionResume()'),
    }


def safety_review(v, c, p):
    f = fragments(v, c, p)
    findings = {}
    for label in ['ASSISTANT', 'UNANSWERED']:
        pre = f[label + '_PREFLIGHT']
        scope = f[label + '_SCOPE']
        after_acquire = pre.split('try await concurrency.acquireSlot', 1)[1]
        before_acquire = pre.split('try await concurrency.acquireSlot', 1)[0]
        findings[label.lower() + '_scope_after_waits'] = (
            'automaticScopeValid' in scope and
            'automaticScopeValid()' in after_acquire and
            'automaticScopeValid()' in before_acquire)
    gate = function(f['RESUME_REGION'], '    func resumeAfterSuccessfulCompaction()')
    pairing = function(f['RESUME_REGION'], '    func compactionResumeToolsArePaired()')
    target = function(f['RESUME_REGION'], '    func compactionResumeTarget()')
    # Source wiring only: runtime pairing checks use the extracted helper.
    findings['tool_ids_tracked_after_completion'] = (
        bool(re.search(r'(seen|all|completed)\w*\.(insert|contains)\(', pairing, re.I))
        and 'compactionResumeToolsArePaired()' in gate
        and 'compactionResumeToolsArePaired()' in target)
    return findings


def manual_and_divider_checks(v, c, p):
    f = fragments(v, c, p)
    run = function(v, '    private func runAgentLoop(resumingAt')
    # A generic unavailable is not permission to repeat a stopped turn.
    arm_cases = section(run, 'switch rejection.stop {', 'armCompactionResume(requiresRepair: rejection.stop == .invalidHistory)')
    gate = function(f['RESUME_REGION'], '    func resumeAfterSuccessfulCompaction()')
    success = f['SUCCESS_TAIL']
    resolver = f['RESTORED_ANCHOR']
    restore = section(p, 'let lcmUI = lcmRaw.map {', 'let compactedUICount = insertIdx')
    v2 = section(restore, '// lcmRaw present but UI failed', '} else if boundaryMsgId == nil')
    legacy = section(restore, '} else if lcmRaw != nil {', '} else {')
    def no_gray(miss):
        return 'insertIdx = 0' in miss and 'uiMiss→noGray' in miss and not any(
            x in miss for x in ('anchorByCreatedAt', 'uiAnchorIndexForKeptTail',
                                'updateCompactMarker', 'deleteCompactMarker', '.remove'))
    return {
        'failure_never_authorizes_generic_unavailable': not any(
            x in arm_cases for x in ('.unavailable', '.scopeChanged', '.cancelled', 'default:')),
        'gate_checks_visible_session': 'AIChatViewModel.activeSessionId == ticket.session' in gate,
        'success_only_schedules': success.count('schedulePostCompactResume()') == 1
            and 'resume(afterCompaction:' not in success and 'armCompactionResume()' not in success,
        'handoff_bounded_log': all('"' + word + '"' in success for word in
            ('scheduled', 'pending', 'no_ticket', 'invalid_ticket', 'queue_priority'))
            and re.findall(r'\\\(([^)]+)\)', success) == ['markerHash', 'handoff'],
        'anchor_lookup_shared': 'Self.restoredCompactAnchor(' in restore
            and restore.count('let lcmUIIdx = lcmUI?.index') == 2
            and 'Self.restoredCompactAnchor(bmRaw, from: rawMessages, in: loadedUIMessages, allowMerged: false)' in restore,
        'hidden_or_ambiguous_not_merged': all(
            resolver.index(x) < resolver.index('uiIndexForAnchorRaw(')
            for x in ('raw.isInternalBridge', 'raw.isToolResultOnly', '"ambiguous_sort"',
                      'allowMerged && raw.role == .assistant')),
        'v2_ui_miss_no_gray_no_rewrite': no_gray(v2),
        'legacy_ui_miss_no_gray_no_rewrite': no_gray(legacy),
        'keep_true_orphan_heal': 'Self.anchorByCreatedAt(' in restore
            and 'ChatStore.shared.updateCompactMarker(healed)' in restore,
    }


def harness(v, c, p):
    generated = FIXTURE.read_text()
    for key, actual in fragments(v, c, p).items():
        token = '/* ACTUAL_' + key + ' */'
        assert generated.count(token) == 1, token
        generated = generated.replace(token, actual)
    assert '/* ACTUAL_' not in generated
    from capacity_native_extract_20261214 import augment_resume
    return augment_resume(generated)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--require-native', action='store_true')
    parser.add_argument('--source-only', action='store_true')
    parser.add_argument('--emit-harness', type=Path)
    args = parser.parse_args()
    v, c, p = VM.read_text(), COMPACT.read_text(), PERSIST.read_text()
    result = contracts(v, c, p)
    result.update(safety_review(v, c, p))
    extra = manual_and_divider_checks(v, c, p)
    result.update(extra)
    assert all(extra.values()), [k for k, ok in extra.items() if not ok]
    print(json.dumps({'source_contracts': result}, indent=2, ensure_ascii=False))
    required = [
        'arm_only_on_failure', 'arm_rejects_cancel_helper_remote',
        'ticket_scope_checked', 'history_carrier_only', 'new_marker_before_task',
        'queue_and_idle_gate', 'consume_before_resume', 'handoff_task_cancelable',
        'inloop_does_not_handoff', 'queue_preserves_drain_priority',
        'compact_all_preserves_native_task', 'target_before_user',
        'stop_invalidates', 'model_invalidates', 'accepted_send_invalidates',
        'session_invalidates', 'new_run_invalidates', 'failed_compact_resume_keeps_ticket',
        'assistant_scope_after_waits', 'unanswered_scope_after_waits',
        'tool_ids_tracked_after_completion'
    ]
    assert all(result.get(k) for k in required), [k for k in required if not result.get(k)]
    harness_text = harness(v, c, p)
    if args.emit_harness:
        args.emit_harness.write_text(harness_text)
    if args.source_only and not args.require_native:
        print('SOURCE PASS; NATIVE NOTRUN: explicit source-only mode')
        return 0
    compiler = shutil.which('swiftc')
    if not compiler:
        print('NATIVE NOTRUN: missing swiftc; source contracts only, no runtime proof')
        return 1
    with tempfile.TemporaryDirectory(prefix='compact-resume-') as directory:
        source = Path(directory) / 'main.swift'
        binary = Path(directory) / 'run'
        source.write_text(harness_text)
        for version in ('5', '6'):
            subprocess.run([compiler, '-swift-version', version, '-parse-as-library', str(source), '-o', str(binary)], check=True, timeout=120)
            for mode in ('core', 'known-defects', 'preflight', 'entry-budget'):
                run = subprocess.run([str(binary), mode], capture_output=True, text=True, timeout=45)
                if run.returncode:
                    raise SystemExit(run.stdout + run.stderr)
    print('NATIVE PASS: resume ticket, queue priority, scope and tool pairing')
    return 0

if __name__ == '__main__':
    raise SystemExit(main())
