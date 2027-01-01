#!/usr/bin/env python3
"""Offline fixture, extracts the actual decision code and stream pump. No network, App or device."""
from pathlib import Path
import subprocess as sp,hashlib,tempfile,sys,json
R=Path(__file__).resolve().parents[1];P=R/'src/ios/Providers';V=R/'src/ios/Views/Providers'
api=(P/'ProviderChatAPI.swift').read_text();cat=(P/'OpenAI/OpenAIModelsAPI.swift').read_text();engine=(P/'ProviderTurnCompaction.swift').read_text();agent=(P/'OpenAI/OpenAIAgentProvider.swift').read_text();key=(P/'ProviderMultiKeys.swift').read_text();wrap=(P/'AgentProvider.swift').read_text()
def part(s,a,b):
 i=s.index(a);return s[i:s.index(b,i)]
if not __debug__: raise RuntimeError('This test requires source assertions')
wire=(P/'OpenAI/OpenAIProvider.swift').read_text()
raw=wire[wire.index('    func streamRaw('):]
send=part(raw, 'if let (run, context) = partialRepair {','(byteStream, response) = try await session.bytes(for: request)')
assert raw.index('turnAttempt?.beginTransport()') < raw.index('if let (run, context) = partialRepair {') < raw.index('session.bytes(for: request)')
assert send.rstrip().endswith('}') and 'await ' not in send.split('!run.hasStreamEvents(), !Task.isCancelled else {')[1]
repair=part(agent,'let partialAttempt = ProviderTurnRun.summaryRequest','} else { lineStream = original }')
steps=['partialAttempt.closePartialInput()', 'ProviderTurnRun.summaryRequest === partialAttempt', 'await context.validate()', 'run.taskBudget.takePartialInputRepair()', 'Task.sleep(', 'await run.enabled(), await context.validate(), await run.ownsTurn()', 'partialRepair: (run, context)']
assert [repair.index(x) for x in steps] == sorted(repair.index(x) for x in steps)
checks={
 'final_gate':all(x in send for x in ['identityRetry == 0','codexRequest == nil','!isOAuth','!isAzure','!codexClientMask','overrideExtraBody.isEmpty','"authorization", "api-key", "x-api-key"','ProviderTurnRun.current === run','attempt.blocksPartialReplay()', 'await context.validate()', 'context.confirm() && run.ownsTurn() && run.enabled()', 'turnCompactionContext === context, !run.hasStreamEvents(), !Task.isCancelled']) and 'rejectRedirects: partialRepair != nil || chatAPIContext != nil' in raw,
 'stop_generic_retry':'if !exposed, run.mayRetryTransient(error), !attempt.blocksPartialReplay(),' in agent and 'catch let failure as ProviderChatAPINoReplayFailure' in agent,
 'gate_before_parser':agent.index('LocalCallPrefix.protect(original') < agent.index('for try await line in lineStream',agent.index('LocalCallPrefix.protect(original')),
 'same_local_tool':all(x in agent for x in ['run.hasSummaryRecovery()', 'provider.overrideExtraBody.isEmpty','!run.hasStreamEvents()', 'await run.enabled(), await context.validate(), await run.ownsTurn()', 'run.taskBudget.takePartialInputRepair()', 'partialRepair: (run, context)', 'let partialAttempt = ProviderTurnRun.summaryRequest', 'let partialAttempt, !run.usesReducedMarker()']) and all(x in send for x in ['turnCompactionContext === context','!run.hasStreamEvents(), !Task.isCancelled']),
 'no_automatic_replay': all(x in agent for x in ['let recovering = retried || proactiveCompacted','let followingTool = run.hasSummaryRecovery() && !recovering','if followingTool { throw noReplay.afterSummaryToolStep','guard recovering || followingTool || exposed else','if !exposed, run.mayRetryTransient(error),','guard !exposed else { throw rejection }']),
 'no_raw_lease': 'row=\\(lease.id)' not in key and all(x not in key.split('// BEGIN KEY_TRACE_439')[1].split('log.info(')[1] for x in ['lease.key','lease.id','sessionForTrace','error.']),
 'trace':all(x in wrap for x in ['trace(.selected, traceReason)','trace(.completed,','trace(.failed, category)','trace(.cancelled,','trace(.blocked, "no_replay")','"priority_same"','"gateway_same"','"rotate_" + category']),
 'three_model_views':(V/'ProviderInstanceDetailView.swift').read_text().count('formatEvidence.label(')==3,
 'add': 'ChatEndpointCatalog.endpoint(customBaseURLInput' in (V/'AddProviderView.swift').read_text(),
 'same_configuration':all(x in api for x in ['ChatEndpointCatalog.hint(model: provider.model.id','userAgent: instance.supportsCustomUserAgent','ChatEndpointCatalog.initial(verified:', 'ProviderChatAPIHistory.shared.cached(scope)']),
 'directory_only':'URLSession' not in cat.split('enum ChatEndpointCatalog {')[1] and 'ChatEndpointCatalog.declarations(modelsArray)' in cat,
}
assert all(checks.values()),checks
s='import Foundation\n'+part(api,'enum ProviderChatAPIFormat:', '// A structured capacity')+part(api,'struct ProviderChatAPINoReplayFailure:', '// This reference travels')+part(engine,'final class ProviderTurnTaskBudget:', 'final class ProviderTurnRun:').split('/// A single run')[0]+part(agent,'private struct LocalCallPrefix {','// END PARTIAL_LOCAL_CALL_439')+part(cat,'enum ChatEndpointCatalog {','    // Cache a small index')+'}\n'
# Shape-only stand-in at the hash boundary; tests compare isolation, not cryptography.
s+='''enum ProviderResponsesCompatibility { static func scope(_ v:[String])->String { v.map { "\\($0.utf8.count):\\($0)" }.joined() } }
'''
s+=part(api,'enum ProviderChatAPIError:', '// Keeps the original non-format cause')
s+='\nstruct CompactLifecycleTrace: Sendable {}\n'
s+=part(engine,'final class ProviderTurnContinuationRequest:', '// END TURN CONTINUATION REQUEST')
fixture=(R/'scripts/fixtures/endpoint_stream439.swift').read_text()
assert fixture.count('// ACTUAL_SEND_GUARD')==1
s+=fixture.replace('// ACTUAL_SEND_GUARD',send)
with tempfile.TemporaryDirectory() as tmp:
 d=Path(sys.argv[1]) if len(sys.argv)>1 else Path(tmp);d.mkdir(parents=True,exist_ok=True)
 f=d/'Fixture.swift';f.write_text(s);print(json.dumps(checks));print('Swift fixture SHA',hashlib.sha256(s.encode()).hexdigest(),flush=True)
 v=sys.argv[2] if len(sys.argv)>2 else '5'
 sp.run(['swiftc','-swift-version',v,'-parse-as-library',str(f),'-o',str(d/'run')],check=True,timeout=140)
 sp.run([str(d/'run')],check=True,timeout=40)
