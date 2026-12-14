#!/usr/bin/env python3
"""Follow-up source/negative gate. Native reuses exact production extractor.
No source PASS is a native, SwiftUI or device PASS.
"""
import argparse, hashlib, json, shutil, subprocess, sys
from pathlib import Path
import test_continuation_receipt_tail_20261213 as tail

def pieces():
    b = tail.code()
    b['clearChat'] = tail.extract.function((tail.IOS/'Agent/Chat/AIChatViewModel+BackgroundTask.swift').read_text(), '    func clearChat()')
    b['v3'] = (tail.IOS/'Agent/MessageList/CollectionViewMessageListV3.swift').read_text()
    b['card'] = (tail.IOS/'Views/Chat/AssistantBlockView.swift').read_text()
    return b

def guard(b):
    tail.guard(b)
    assert b['restoreLegacyEntry'].strip() == 'func restoreTurnContinuationReceipts() {\n        restoreTurnContinuationReceipts(rawMessages: [])\n    }'
    clear, store, latest, restore, bind = (b[n] for n in ['clearTurnContinuationReceipt','store','latestTurnContinuationSummary','restoreTurnContinuationReceipts','bindTurnContinuationAnchor'])
    assert 'pendingTurnContinuationAnchor = nil' in clear and '.remove(session: sessionId)' in clear
    assert 'clearTurnContinuationReceipt()' in b['clearChat']
    assert b['clearChat'].index('clearTurnContinuationReceipt()') < b['clearChat'].index('messages.removeAll()')
    assert 'clear_readback_failed' in b['clearChat']
    for n in ['anchorMessageHash','anchorSortOrder','pendingAnchor']:
        assert 'latest.'+n+' = first.'+n in store
    removal = tail.extract.function(store, '    func remove(session:')
    assert 'rows.filter { $0.sessionHash != hash }' in removal
    assert 'defaults.data(forKey: key) == data' in removal
    assert removal.index('defaults.data(forKey: key) == data') < removal.index('rows = next')
    assert 'marker.sessionId == sessionId' in latest and '!marker.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty' in latest
    assert 'notice.receipt.date <= latest.date' in restore and '!notice.persistenceFailed' in restore
    assert 'notice.receipt = latest' in restore and 'notice.rangeDescription = range' in restore and 'notice.summary = summary?' in restore
    assert 'let marker = latestTurnContinuationSummary()' in restore
    assert 'notice.persistenceFailed = true' in bind and 'notice.persistenceFailed = false' in bind
    assert b['turnContinuationRangeDescription'].count('CompactLifecycleTrace.fingerprint($0.sessionId) == receipt.sessionHash') == 2
    assert 'currentNoticeSummary: { [weak self] in self?.vm?.latestTurnContinuationSummary() }' in b['v3']
    assert 'latestSummary: currentNoticeSummary()' in b['v3']
    assert 'summaryToShow = marker.summary' in b['card'] and 'CompactSummarySheet(summary: summaryToShow, onRevert: nil)' in b['card']
    assert '不是本次重打包生成的结果' in b['card']
    for n in tail.NAMES + ['latestTurnContinuationSummary']:
        assert not any(t in b[n] for t in ['agentHistory.append','agentHistory.remove','resume(', 'runAgentLoop(', 'canResume =', 'await ', 'Task {'])

def main():
    p=argparse.ArgumentParser(); p.add_argument('--source-only',action='store_true'); p.add_argument('--require-native',action='store_true'); p.add_argument('--result',type=Path); a=p.parse_args()
    b=pieces(); guard(b); tail.ui_guard()
    variants=[
      ('store','latest.anchorMessageHash = first.anchorMessageHash','latest.anchorMessageHash = value.anchorMessageHash'),
      ('store','latest.anchorSortOrder = first.anchorSortOrder','latest.anchorSortOrder = value.anchorSortOrder'),
      ('store','latest.pendingAnchor = first.pendingAnchor','latest.pendingAnchor = value.pendingAnchor'),
      ('clearTurnContinuationReceipt','pendingTurnContinuationAnchor = nil','/* omitted */'),
      ('clearTurnContinuationReceipt','.remove(session: sessionId)','.records(for: sessionId).isEmpty'),
      ('clearChat','if !clearTurnContinuationReceipt()','if false'),
      ('store','defaults.data(forKey: key) == data','true'),
      ('latestTurnContinuationSummary','marker.sessionId == sessionId','true'),
      ('latestTurnContinuationSummary','!marker.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty','true'),
      ('restoreTurnContinuationReceipts','notice.receipt.date <= latest.date','true'),
      ('restoreTurnContinuationReceipts','notice.rangeDescription = range','notice.rangeDescription = "invented"'),
      ('restoreTurnContinuationReceipts','notice.summary = summary?','notice.summary = notice.summary?'),
      ('bindTurnContinuationAnchor','notice.persistenceFailed = true','notice.persistenceFailed = false'),
      ('turnContinuationRangeDescription','CompactLifecycleTrace.fingerprint($0.sessionId) == receipt.sessionHash','true'),
      ('v3','latestSummary: currentNoticeSummary()','latestSummary: nil'),
      ('card','summaryToShow = marker.summary','summaryToShow = "invented"'),
      ('card','不是本次重打包生成的结果','这是本次生成的摘要'),
    ]
    rejected=[]
    for n,old,new in variants:
        assert old in b[n],(n,old)
        m=dict(b); m[n]=m[n].replace(old,new)
        try: guard(m)
        except AssertionError: rejected.append(n+'/'+old)
        else: raise AssertionError('unsafe mutant survived: '+n+'/'+old)
    result={'source':'PASS','followup_mutants_rejected':len(rejected),'negative_cases':rejected,'native':'NOTRUN','native_exit':None,'UIKit_compiled':False,'iOS_UI_tested':False,'source_sha256':{n:hashlib.sha256(s.encode()).hexdigest() for n,s in b.items() if n not in ['card','v3']}}
    rc=0 if a.source_only and not a.require_native else 1
    if a.require_native or not a.source_only:
        out=a.result.with_suffix('.native.json') if a.result else None
        cmd=[sys.executable,str(tail.ROOT/'scripts/test_continuation_receipt_tail_20261213.py'),'--require-native']
        if out: cmd += ['--result',str(out),'--emit-harness',str(out.with_suffix('.swift'))]
        r=subprocess.run(cmd,capture_output=True,text=True,timeout=360)
        result['native_exit']=r.returncode
        if out and out.exists(): result['native']=json.loads(out.read_text()).get('native','FAIL')
        result['native_reason']='swiftc unavailable' if not shutil.which('swiftc') else 'inspect exact production native logs'
        if a.result: a.result.with_suffix('.native.log').write_text(r.stdout+r.stderr)
        rc=r.returncode
        assert result['native']!='NOTRUN' or rc!=0, 'native NOTRUN must fail closed'
    if a.result: a.result.parent.mkdir(parents=True,exist_ok=True); a.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
    print(json.dumps(result,ensure_ascii=False,indent=2)); return rc
if __name__=='__main__': raise SystemExit(main())
