#!/usr/bin/env python3
"""Local Swift replay of real turn callback/marker slicing. No model, UI or network."""
import hashlib,subprocess as sp,tempfile,sys
from pathlib import Path
from test_compact_resume_20261212 import function
R=Path(__file__).resolve().parents[1]; root=R/'src/ios'; C=root/'Agent/Chat';P=root/'Providers'
if not __debug__: raise RuntimeError('source assertions required')
vm=(C/'AIChatViewModel.swift').read_text();p=(C/'AIChatViewModel+Persistence.swift').read_text(); c=(C/'AIChatViewModel+Compaction.swift').read_text()
r=(P/'ProviderTurnCompaction.swift').read_text(); a=(P/'AgentProvider.swift').read_text();w=(P/'OpenAI/OpenAIAgentProvider.swift').read_text()
def section(x,b,e):
 i=x.index(b); return x[i:x.index(e,i)]
def decl(x,b):return section(x,b,'\n}')+'\n}\n'
cb=section(vm,'        let learnedRun = ProviderTurnRun(', '        activeTurnRecoveryRun = learnedRun')
cb=cb[cb.index('compact: { [weak self] entryId in'):].rstrip()
assert cb.endswith('})')
source='import Foundation\n'+decl(a,'enum AgentContentPart:')+decl(a,'struct AgentMessage:')+decl(r,'struct ProviderTurnLimitRejection:')+decl(r,'final class ProviderTurnTaskBudget:')+decl(r,'final class ProviderTurnRun:')
body=[function(vm,'    static func isUserBubbleEntry('),function(vm,'    func compactionResumeToolsArePaired(')]
body += [function(p,'    '+s+'(') for s in ['static func pairingKey','static func dropOrphanedToolParts','static func reusableTurnAnchor','func effectiveAgentHistory']]
body += [section(p,'    func effectiveAgentHistoryUncounted(', '        // ─── v1 (legacy) markers')+'        fatalError("no legacy marker in this fixture")\n    }',section(c,'    struct WalkBackResult {','    /// Wrap a compact summary'),section(c,'    static func compactSummaryWrappedText(', '    /// UI counterpart')]
for name in ('budgetCompactionTarget','withinTurnCompactionTarget'):
 body.append(function(c,'    func '+name+'('))
assert w.count('refusal: rejection)')==1
branch=section(w,'// Only an actual pre-event HTTP rejection','history = reduced\n')
order=['guard !exposed else', 'guard rejection.confirmedServerRejection', 'if retried { throw rejection.stopped(.retryRejected) }', 'run.takeRecovery()', 'refusal: rejection)', 'ProviderTurnRun.count(reduced) < ProviderTurnRun.count(history) && run.historyTokens(reduced) < run.historyTokens(history)', 'guard await context.validate(), await run.enabled()']
assert [branch.index(t) for t in order]==sorted(branch.index(t) for t in order)
assert '!run.usesReducedMarker() || !retried' in w and 'let partialAttempt, !run.usesReducedMarker()' in w
assert 'let partialAttempt = ProviderTurnRun.summaryRequest' in w and 'ProviderTurnRun.summaryRequest === partialAttempt' in w
assert 'if !exposed, run.mayRetryTransient(error), !attempt.blocksPartialReplay(),' in w
assert 'if error is ProviderTurnLimitRejection { continuation.finish(throwing: error); return }' in a
assert 'activeTurnRecoveryRun === learnedRun { activeTurnRecoveryRun = nil }' in vm
assert 'await ChatStore.shared.latestCompactMarker(sessionId: session)' in cb
assert 'ProviderTaskHistoryFingerprint.make(self.agentHistory[historyStart...]) == historyFingerprint' in cb
fixture=(R/'scripts/fixtures/turn_warmup439.swift').read_text()
source+=fixture.replace('// ACTUAL_METHODS','\n'.join(body)).replace('// ACTUAL_CALLBACK',cb)
print('Source checks PASS; extracted harness sha256='+hashlib.sha256(source.encode()).hexdigest(),flush=True)
with tempfile.TemporaryDirectory() as d:
 f=Path(d)/'Probe.swift';f.write_text(source)
 for mode in (sys.argv[1:] or ['5','6']):
  assert mode in ('5','6');out=Path(d)/('run'+mode)
  sp.run(['swiftc','-swift-version',mode,'-parse-as-library',str(f),'-o',str(out)],check=True,timeout=220,cwd=d)
  print('Swift',mode,flush=True);sp.run([str(out)],check=True,timeout=40,cwd=d)
