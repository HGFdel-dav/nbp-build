#!/usr/bin/env python3
"""Production-extracted native tests. Portable assertions are SOURCE ONLY.
V64R_REQUIRE_SWIFT=1 or --require-native refuses to pass without Swift/CryptoKit.
No device, credentials or real provider requests.
"""
import argparse, json, os, shutil, subprocess, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
P = ROOT/'src/ios'
ENGINE = (P/'Providers/ProviderTurnCompaction.swift').read_text()
AGENT = (P/'Providers/OpenAI/OpenAIAgentProvider.swift').read_text()
RAW = (P/'Providers/OpenAI/OpenAIProvider.swift').read_text()
VM = (P/'Agent/Chat/AIChatViewModel.swift').read_text()
COMPACT = (P/'Agent/Chat/AIChatViewModel+Compaction.swift').read_text()
WRAPPER = AGENT.split('    func streamAgentMessageClamped(',1)[1].split('    /// Request-only history continuation.',1)[0]
checks = {
 'structured symbolic code, bounded body, no substring retry': all(t in ENGINE for t in ['[400,409,422].contains(status)','body.utf8.count <= 16_384','root["error"] as? [String:Any]','contains("session_turn_limit_exceeded")','hasExplicitTurnLimitMessage(message)']),
 'reject before identity retry or parser stream': RAW.index('ProviderTurnLimitRejection.parse') < RAW.index('if identityRetry < CodexClientMask.identityRetryLimit'),
 'fixed + auto configured without enabling format detection': 'defer { ProviderTurnCompaction.configure(provider' in (P/'Providers/ProviderChatAPI.swift').read_text(),
 'no key rotation or key failure penalty': (P/'Providers/AgentProvider.swift').read_text().index('if error is ProviderTurnLimitRejection') < (P/'Providers/AgentProvider.swift').read_text().index('let kind = MultiKeyFailureKind.classify(error)'),
 'always fallback stops': 'if error is ProviderTurnLimitRejection { throw error }' in (P/'Agent/Chat/AIChatViewModel+Fallback.swift').read_text(),
 'every event forbids replay': WRAPPER.index('exposed = true') < WRAPPER.index('guard !exposed, !retried, run.takeRecovery()'),
 'actual rejected endpoint used on recovery': all(t in WRAPPER for t in ['if let failure {','if failure.responses {','stream = try await streamResponsesAPI','stream = try await streamChatCompletions']),
 'verified only normal nonempty completed reduced history': all(t in WRAPPER+ENGINE for t in ['content && completed','completed = reason == .endTurn','reducedCount < observation.rejectedCount','pendingObservations.removeValue(forKey: observation.observationId)']),
 'observed alone never anticipates': 'guard verified, rejectedCount >= 6' in ENGINE,
 'request budget once per run not per key': 'let learnedRun = ProviderTurnRun(' in VM and 'taskBudget: taskBudget' in VM and 'OrdinaryModelAttempt.open(ordinary, run: learnedRun)' in VM and 'ProviderTurnRun.$current.withValue(run)' in (P/'Agent/Chat/AIChatViewModel+Fallback.swift').read_text() and 'takeRecovery()' in ENGINE and 'hasSpentRecovery()' in (P/'Agent/Chat/AIChatViewModel+Fallback.swift').read_text(),
 'original tool results/current task retained': all(t in VM for t in ['budgetCompactionTarget(before: budgetProtectedRawId)','explicitRawAnchor: target.rawId','Self.limitedMessages(self.applyRequestImageBudget(history), entryId: entryId)']),
 'recursive summary disabled': 'ProviderTurnRun.$current.withValue(nil)' in VM,
 'cancel binding run fences': all(t in VM for t in ['self.sessionId == learnedSession','self.learnedTurnRunToken == learnedRunToken','!self.pendingModelSwitch','== self.turnExpectedBinding']),
 'late marker rollback exact id': 'deleteCompactMarker(id: marker.id)' in COMPACT and 'guard removed else' in COMPACT,
 'original token budget/switch files not edited': '100_000_000' in (P/'Agent/Chat/ContextPolicy.swift').read_text(),
 'project registration': all((P/'Minis.xcodeproj/project.pbxproj').read_text().count(t)==1 for t in ['CB83F001 /* ProviderTurnCompaction.swift in Sources */ =','CB83F002 /* ProviderTurnCompaction.swift */ =','CB83F002 /* ProviderTurnCompaction.swift */,','CB83F001 /* ProviderTurnCompaction.swift in Sources */,']),
 'UI fixed index only after full wrapper prime': 'ProviderTurnOpenGate.prime(upstream)' in VM and VM.index('msgIdx = recoveredMsgIndex') < VM.index('let result = try await processStreamEvents(', VM.index('msgIdx = recoveredMsgIndex')),
 'summary rejection terminal not split': 'ProviderTurnRun.$isRecoverySummary.withValue(true)' in VM and 'ProviderTurnRun.isRecoverySummary' in RAW and 'error is CancellationError || error is ProviderTurnLimitRejection' in COMPACT,
 'partial recovered reply cannot invoke old empty retry': 'if let failure, !sawTool, (!content || !completed) { throw failure.stopped(.retryIncomplete) }' in WRAPPER,
 'observations applied on MainActor with final validity': '@MainActor\n    func observe(' in ENGINE and '@MainActor\n    func verify(' in ENGINE and 'confirm(), run.enabled(), !Task.isCancelled' in ENGINE,
 'workflow requires native test': 'V64R_REQUIRE_SWIFT=1 python3 scripts/test_turn_compaction_20261127.py' in (ROOT/'.github/workflows/openminis-app.yml').read_text(),
 'summary time has separate finite allowance': 'summaryTimeout: TimeInterval = 900' in ENGINE and 'elapsed - summary' in ENGINE and 'summary >= summaryTimeout' in ENGINE,
 'all compactions use stage tracking': WRAPPER.count('await run.performCompaction(context.entryId, route: context.summaryRoute(') == 2 and 'route: context.summaryRoute(rejection.responses)' in WRAPPER and 'await run.compact(context.entryId)' not in WRAPPER,
 'stage errors survive outer catch': 'else if let rejection = error as? ProviderTurnLimitRejection' in WRAPPER and 'failure.map { $0 as Error } ?? error' not in WRAPPER,
 'reduced and repeat refusal distinguished': 'rejection.stopped(.notReduced)' in WRAPPER and 'rejection.stopped(.retryRejected)' in WRAPPER,
 'summary cause delivered without raw response': 'noteCompactionFailure(.summaryFailed, error: error)' in COMPACT and 'causeCode' in ENGINE,
 'no incomplete summary mislabeled as retry success': 'recoveryRun?.noteCompactionFailure(.commitFailed)' in COMPACT and 'recoveryRun?.noteCompactionFailure(.skipped)' in VM,
 'synthetic timeout is not new server refusal': 'confirmedServerRejection: false' in ENGINE and 'guard rejection.confirmedServerRejection' in WRAPPER and WRAPPER.index('guard rejection.confirmedServerRejection') < WRAPPER.index('guard let recorded = await context.observe'),
 'summary watchdog records cause before waking waiter': COMPACT.index('await progress.recordBreach(breach)') < COMPACT.index('await MainActor.run { consumeTask.cancel() }'),
 # The summary fix can move the same cancellation join into an extracted helper.
 'parent stop wins concurrent summary deadline': (
     'watchdog.cancel()\n            // An explicit parent cancellation' in COMPACT and
     'try Task.checkCancellation()\n            // A cancellation raised BY the watchdog' in COMPACT
 ) or all(t in COMPACT for t in [
     'private func compactSummaryConsumerResult(',
     'watchdog.cancel()\n    // An explicit parent cancellation wins even if a deadline fired.\n    try Task.checkCancellation()',
     'let breach = await progress.finish()\n    try Task.checkCancellation()',
     'return try result.get()',
 ]),
 'summary consumer cancelled with parent': (
     'responseText = try await withTaskCancellationHandler' in COMPACT and
     'consumeTask.cancel()\n                watchdog.cancel()' in COMPACT
 ) or all(t in COMPACT for t in [
     'let responseText = try await compactSummaryConsumerResult(\n            consumeTask, watchdog: watchdog, progress: progress, lifecycle: lifecycle)',
     'result = .success(try await withTaskCancellationHandler(operation:',
     'consumeTask.cancel()\n            watchdog.cancel()',
 ]),
}

def preflight_contracts(wrapper):
    preflight = wrapper.split('                    while true {', 1)[0]
    summary = 'let reduced = await run.performCompaction(context.entryId, route: context.summaryRoute(initialResponses))'
    valid = 'guard await context.validate(), await run.enabled() else { throw preflight.stopped(.scopeChanged) }'
    nil_stop = 'guard let reduced else { throw run.compactionFailure(preflight) }'
    reduced_stop = 'guard ProviderTurnRun.count(reduced) < ProviderTurnRun.count(history) && run.historyTokens(reduced) < run.historyTokens(history) else { throw preflight.stopped(.notReduced) }'
    def ordered(*tokens):
        return all(t in preflight for t in tokens) and [preflight.index(t) for t in tokens] == sorted(preflight.index(t) for t in tokens)
    return {
        'preflight reserves exactly one summary before await': preflight.count('run.takeRecovery()') == 1 and ordered('run.takeRecovery()', summary),
        'preflight failure is unconfirmed not a server refusal': 'let preflight = ProviderTurnLimitRejection(limit: nil, responses: initialResponses, confirmedServerRejection: false)' in preflight,
        'preflight nil preserves typed cause and is terminal': ordered(summary, nil_stop, 'history = reduced; proactiveCompacted = true'),
        'preflight equal or larger history is terminal': ordered(summary, reduced_stop, 'history = reduced; proactiveCompacted = true'),
        'preflight cancel and scope fences precede result use': ordered(summary, 'try Task.checkCancellation()\n                        ' + valid, nil_stop) and valid + '\n                        try Task.checkCancellation()' in preflight,
    }

checks.update(preflight_contracts(WRAPPER))

def harness():
    engine = ENGINE.split('@MainActor\nenum ProviderTurnCompaction',1)[0]
    # Only the fixture's shared store is redirected; algorithms are verbatim.
    engine = engine.replace('static let shared = ProviderTurnHistory()', 'static let shared = ProviderTurnHistory(defaults: UserDefaults(suiteName: "TurnFixture.isolated")!)')
    engine += '\nfinal class ProviderTurnOpenGate' + ENGINE.split('final class ProviderTurnOpenGate',1)[1]
    from test_turn_continuation_runtime_20261212 import wrapper_errors
    engine += wrapper_errors(capacity=True)
    wrapper = '    func streamAgentMessageClamped(' + WRAPPER
    fixture = (ROOT/'scripts/fixtures/turn_compaction_20261127.swift').read_text()
    from test_turn_continuation_runtime_20261212 import with_cancellation_case
    fixture = with_cancellation_case(fixture)
    return engine + '\n' + fixture.replace('/* ACTUAL_WRAPPER */', wrapper)

def main():
    parser=argparse.ArgumentParser(); parser.add_argument('--require-native',action='store_true'); parser.add_argument('--emit-harness'); args=parser.parse_args()
    print(json.dumps({'source_contracts':checks},indent=2))
    if not all(checks.values()): return 1
    source=harness()
    assert '/* ACTUAL_' not in source, 'unexpanded production extraction'
    mutants = [
        ('preflight-nil-falls-through', 'throw run.compactionFailure(preflight)', 'return'),
        ('preflight-unreduced-falls-through', 'throw preflight.stopped(.notReduced)', 'return'),
        ('preflight-mislabeled-server-refusal', 'let preflight = ProviderTurnLimitRejection(limit: nil, responses: initialResponses, confirmedServerRejection: false)', 'let preflight = ProviderTurnLimitRejection(limit: 100)'),
        ('preflight-ignores-scope', 'throw preflight.stopped(.scopeChanged)', 'return'),
    ]
    for name, old, new in mutants:
        assert WRAPPER.count(old) == 1, (name, 'unique mutation anchor')
        assert not all(preflight_contracts(WRAPPER.replace(old, new)).values()), name + ' escaped source contracts'
        print('SOURCE MUTANT REJECTED:', name)
    if args.emit_harness: Path(args.emit_harness).write_text(source)
    compiler=shutil.which('swiftc')
    if not compiler:
        print('NATIVE SKIP: no Swift compiler; source contracts are NOT runtime proof')
        return 1 if args.require_native or os.environ.get('V64R_REQUIRE_SWIFT')=='1' else 0
    with tempfile.TemporaryDirectory(prefix='minis-turn-fixture-') as directory:
        p=Path(directory); (p/'main.swift').write_text(source)
        for mode in ['5','6']:
            built=subprocess.run([compiler,'-swift-version',mode,'-parse-as-library',str(p/'main.swift'),'-o',str(p/'run')],timeout=120)
            if built.returncode: return built.returncode
            run=subprocess.run([str(p/'run')],timeout=60)
            if run.returncode: return run.returncode
    # Existing native CI entry must also execute the new request-only branch.
    return subprocess.run([os.sys.executable, '-B', str(ROOT/'scripts/test_turn_continuation_runtime_20261212.py'), '--require-native'], timeout=900).returncode
if __name__=='__main__': raise SystemExit(main())
