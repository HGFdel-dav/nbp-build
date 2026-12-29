#!/usr/bin/env python3
"""Actual Swift task-ownership and outbound scanning tests; no model/device calls.
Source checks are not Swift runtime proof. --require-native fails without swiftc.
"""
import argparse, hashlib, json, re, shutil, subprocess, tempfile
from pathlib import Path
from test_compact_resume_20261212 import function
from test_turn_retry_entry_20261212 import declaration
if not __debug__: raise RuntimeError('assertions required')
ROOT=Path(__file__).resolve().parents[1]
IOS=ROOT/'src/ios'
def load():
 return {k:(IOS/p).read_text() for k,p in {
  'vm':'Agent/Chat/AIChatViewModel.swift','compact':'Agent/Chat/AIChatViewModel+Compaction.swift',
  'persist':'Agent/Chat/AIChatViewModel+Persistence.swift','offload':'Agent/Chat/AIChatViewModel+Offloading.swift',
  'types':'Providers/AgentProvider.swift'}.items()}
def between(s,a,b):
 assert s.count(a)==1 and b in s[s.index(a):],a
 return s[s.index(a):s.index(b,s.index(a))]
def contracts(s):
 c,v,p,o=(s[k] for k in ('compact','vm','persist','offload'))
 task=function(c,'    func startCompactTask(')
 operation=function(c,'    func compactBefore(')
 cut=function(c,'    func withinTurnCompactionTarget(')
 gate=function(v,'    func resumeAfterSuccessfulCompaction(')
 scan=between(o,'        // Use the exact outbound slice,','        // Sort by token count descending')
 return {
  'reserve_before_dispatch':'isCompacting = true' in task and task.index('isCompacting = true')<task.index('let task = Task'),
  'dedup_before_reserve':'if let compactTask { return compactTask }' in task,
  'cancel_and_session_before_body':task.index('guard !Task.isCancelled')<task.index('await CompactTaskReservation.$token.withValue'),
  'owner_scoped_cleanup':'if self.compactReservationToken == token' in task and 'self.compactTask = nil' in task,
  'operation_before_first_await':operation.index('compactOperationToken = operationToken')<operation.index('await ChatStore.shared.loadMessages'),
  'early_return_cleanup':'if compactOperationToken == operationToken' in operation and 'compactOperationToken = nil' in operation,
  'raw_anchor_no_ui_count_veto':'explicitRawAnchor != nil ? (boundaryIndex + 1) : boundaryIndex' in operation,
  'paired_completed_tail':all(x in cut for x in ('compactionResumeToolsArePaired()', 'for keepTail in [6, 4]', 'pending.isEmpty', 'Self.pairingKey(id)', 'prevMarkerIdx + 2')),
  'shared_pairing_visible':'    func compactionResumeToolsArePaired() -> Bool {' in v and '    private func compactionResumeToolsArePaired()' not in v,
  'ticket_midcut_exact_authority':all(x in gate for x in ('anchorIndex < taskIndex','anchor == compactionResumeExpectedAnchor','anchorIndex > taskIndex','anchorIndex < ticket.historyCount - 4')),
  'actual_current_task_retained':all(x in p for x in ('let userIndex = agentHistory.lastIndex(where: { Self.isUserBubbleEntry($0) })','task.parts.insert(.text(summaryText), at: 0)','return [task] + postAnchor')),
  'outbound_not_archive':all(x in scan for x in ('effectiveAgentHistoryUncounted()', 'sentToolParts.contains(rawId + ":use:"', 'sentToolParts.contains(rawId + ":result:"', '(sentImages[rawId] ?? []).contains')),
  'paired_reload_boundary':all(x in p for x in ('marker.lastCompactedMessageId == raw.id','Self.isPairedCompactToolBoundary(agentMsg, assistant: assistant)','compactToolBoundaryUIIndex','return (index, "paired_result_boundary")')),
  'actual_post_offload_measure':'currentTokens = measureOutboundContextTokens()' in o and 'currentTokens -= candidate.tokens' not in o,
  'retry_and_resume_exclude_compact':'guard !isProcessing, !isCompacting else { return }' in function(v,'    func retry()') and 'guard !isProcessing, !isCompacting, canResume else' in function(v,'    private func resume(afterCompaction:'),
 }
def build(s):
 c,v,p,o=(s[k] for k in ('compact','vm','persist','offload'))
 reservation=declaration(c,'private enum CompactTaskReservation {')
 ownership=between(c,'        let ownsReservation =','        // Own the failure list in this invocation.')
 retry=function(v,'    func retry()').splitlines()[1]
 values={'compaction_task_20261219.swift':{'RESERVATION_TYPE':reservation,'START_TASK':function(c,'    func startCompactTask('),'OPERATION_OWNERSHIP':ownership,'RETRY_GUARD':retry},
 'compaction_outbound_20261219.swift':{
 'PRODUCT_TYPES':'\n'.join(declaration(s['types'],m) for m in ('enum AgentContentPart:','struct ReasoningEcho:','struct AgentMessage:')),
 'PAIRING_KEY':function(p,'    static func pairingKey('),'USER_BUBBLE':function(v,'    static func isUserBubbleEntry('),'RESULT_BOUNDARY':function(p,'    static func isPairedCompactToolBoundary('),
 'ACTUAL_SCAN':between(o,'        // Use the exact outbound slice,','        // Sort by token count descending'),
 'ACTUAL_TASK_RETAIN':between(p,'            if let first = postAnchor.first, !Self.isUserBubbleEntry(first),','            // Tool results use the user role too.')}}
 out={}
 for name,fragments in values.items():
  text=(ROOT/'scripts/fixtures'/name).read_text()
  for label,actual in fragments.items():
   marker='/* '+label+' */';assert text.count(marker)==1; text=text.replace(marker,actual,1)
  assert not re.search(r'/\* (?:RESERVATION|START_|OPERATION|RETRY_|PRODUCT|PAIRING|USER_|ACTUAL)',text)
  out[name]=text
 return out
def verify_source():
 s=load();checks=contracts(s);assert all(checks.values()),[k for k,v in checks.items() if not v]
 mutations=[('reserve_before_dispatch','compact','        isCompacting = true\n        let task = Task','        isCompacting = false\n        let task = Task'),
 ('ticket_midcut_exact_authority','vm','anchor == compactionResumeExpectedAnchor','true'),
 ('actual_post_offload_measure','offload','currentTokens = measureOutboundContextTokens()','currentTokens -= candidate.tokens'),
 ('paired_completed_tail','compact','for keepTail in [6, 4]','for keepTail in [0]'),
 ('actual_current_task_retained','persist','return [task] + postAnchor','return postAnchor')]
 for label,key,a,b in mutations:
  assert a in s[key];bad=dict(s);bad[key]=s[key].replace(a,b,1)
  assert not contracts(bad)[label],'accepted mutation '+label
 return checks,build(s),len(mutations)
def main():
 ap=argparse.ArgumentParser();ap.add_argument('--source-only',action='store_true');ap.add_argument('--require-native',action='store_true');ap.add_argument('--emit-dir',type=Path);ap.add_argument('--result',type=Path);args=ap.parse_args()
 assert not (args.source_only and args.require_native),'conflicting source/native modes'
 checks,sources,n=verify_source();result={'source':'PASS','checks':checks,'source_mutants_rejected':n,'native':'NOTRUN','device':'NOTRUN','requests':0,'sources':{k:hashlib.sha256(v.encode()).hexdigest() for k,v in sources.items()}}
 if args.emit_dir:
  args.emit_dir.mkdir(parents=True,exist_ok=True)
  for name,text in sources.items():(args.emit_dir/name).write_text(text)
 compiler=shutil.which('swiftc');rc=0 if args.source_only else 1
 if not args.source_only and compiler:
  with tempfile.TemporaryDirectory(prefix='compact-progress-') as td:
   d=Path(td)
   for version in ('5','6'):
    for name,source in sources.items():
     f=d/name;exe=d/'probe';f.write_text(source)
     for stage,cmd in [('compile',[compiler,'-swift-version',version,'-parse-as-library',str(f),'-o',str(exe)]),('run',[str(exe)])]:
      r=subprocess.run(cmd,capture_output=True,text=True,timeout=150,cwd=d)
      if args.emit_dir:(args.emit_dir/(name+'.swift'+version+'.'+stage+'.log')).write_text(r.stdout+r.stderr)
      assert r.returncode==0,(name,version,stage,r.stdout,r.stderr)
      if stage=='run':assert ('COMPACTION_TASK_20261219_PASS cases=6' if 'task' in name else 'COMPACTION_OUTBOUND_20261219_PASS cases=10') in r.stdout
   result['native']='PASS_SWIFT5_SWIFT6';rc=0
 elif not args.source_only:result['reason']='swiftc unavailable; not native proof'
 if args.result:args.result.write_text(json.dumps(result,indent=2)+'\n')
 print(json.dumps(result,ensure_ascii=False,indent=2));return rc
if __name__=='__main__':raise SystemExit(main())
