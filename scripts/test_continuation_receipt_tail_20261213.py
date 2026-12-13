#!/usr/bin/env python3
"""Actual receipt display methods, portable boundary DTOs. Never run the App.
Source contracts are separate; --require-native fails nonzero without Swift.
"""
from pathlib import Path
import argparse,hashlib,json,shutil,subprocess,tempfile
import test_compact_resume_20261212 as extract
ROOT=Path(__file__).resolve().parents[1]
VM=ROOT/'src/ios/Agent/Chat/AIChatViewModel.swift'
NAMES=['recordTurnContinuation','showTurnContinuationReceipt','restoreTurnContinuationReceipts']
def code():
 text=VM.read_text()
 bodies={name:extract.function(text,('    private func ' if name=='showTurnContinuationReceipt' else '    func ')+name+'(') for name in NAMES}
 return bodies

def guard(b):
 for name,s in b.items():
  assert 'messages.append(' not in s and 'appendSystemInfo(' not in s,name+' cannot change real message tail'
  assert 'canResume =' not in s and 'resume(' not in s and 'runAgentLoop(' not in s,name+' cannot change task state'
 assert '历史记录' in b['restoreTurnContinuationReceipts']
 assert '不代表当前任务仍在运行' in b['restoreTurnContinuationReceipts']
 assert 'toolUseId == identity' in b['restoreTurnContinuationReceipts']
 assert 'row.blocks.append(' in b['recordTurnContinuation']

def harness(b):
 return '''import Foundation
struct ProviderTurnContinuationReceipt { let id: UUID; let date: Date }
@MainActor final class ProviderTurnContinuationReceipts {
 static let shared = ProviderTurnContinuationReceipts()
 var rows: [ProviderTurnContinuationReceipt] = []; var fail = false
 func records(for session: String) -> [ProviderTurnContinuationReceipt] { rows }
 func save(session: String, scope: String, before: Int, after: Int) -> ProviderTurnContinuationReceipt? {
  if fail { return nil }; let r=ProviderTurnContinuationReceipt(id: UUID(),date: Date()); rows.append(r); return r
 }
}
enum Role { case user, assistant, systemInfo }
final class AssistantBlock {
 enum Kind { case info }
 let content: String; let toolUseId: String?
 init(kind: Kind, content: String, toolUseId: String? = nil) { self.content=content;self.toolUseId=toolUseId }
}
final class ChatMessage {
 let id=UUID(); let role: Role; var blocks: [AssistantBlock] = []
 init(_ role: Role) { self.role=role }
}
@MainActor final class ReceiptVM {
 var sessionId: String? = "synthetic"
 var messages: [ChatMessage] = []; var canResume=true
'''+'\n'.join(b.values())+'''
}
@main struct Tests {
 @MainActor static func main() {
  var assertions=0; var cases=0
  func check(_ value: Bool,_ label: String) { precondition(value,label);assertions+=1 }
  let store=ProviderTurnContinuationReceipts.shared
  let receipt=ProviderTurnContinuationReceipt(id:UUID(),date:Date(timeIntervalSince1970:0));store.rows=[receipt]
  let vm=ReceiptVM();let a=ChatMessage(.assistant);vm.messages=[a]
  vm.restoreTurnContinuationReceipts()
  check(vm.messages.count==1 && vm.messages.last?.id==a.id,"assistant tail preserved")
  check(a.blocks.count==1 && a.blocks[0].content.contains("历史记录"),"explicit history")
  check(vm.canResume,"resume state unchanged");cases+=1
  vm.restoreTurnContinuationReceipts()
  check(a.blocks.count==1 && vm.messages.count==1,"restore idempotent");cases+=1
  let u=ChatMessage(.user);vm.messages=[a,u]
  vm.restoreTurnContinuationReceipts()
  check(vm.messages.count==2 && vm.messages.last?.id==u.id,"unanswered user tail preserved")
  check(a.blocks.count==1,"no repeated info");cases+=1
  vm.messages=[u];vm.restoreTurnContinuationReceipts()
  check(vm.messages.count==1 && u.blocks.isEmpty,"no fabricated assistant or metadata tail");cases+=1
  vm.messages=[a];store.fail=false
  vm.recordTurnContinuation(scope:"fixture",before:10,after:2)
  check(vm.messages.count==1 && vm.messages.last?.id==a.id,"live receipt tail preserved")
  check(a.blocks.count==2 && a.blocks.last!.content.contains("本轮回复已恢复"),"live info remains")
  check(vm.canResume,"live receipt not completion");cases+=1
  store.fail=true;vm.recordTurnContinuation(scope:"fixture",before:10,after:2)
  check(vm.messages.count==1 && vm.messages.last?.id==a.id,"failed metadata save tail preserved")
  check(a.blocks.count==3 && a.blocks.last!.content.contains("记录保存失败"),"metadata failure truthful")
  check(vm.canResume,"failure not completion");cases+=1
  precondition(cases==6 && assertions==13)
  print("RECEIPT_TAIL_NATIVE_PASS cases=6 assertions=13")
 }
}
'''
def main():
 p=argparse.ArgumentParser();p.add_argument('--source-only',action='store_true');p.add_argument('--require-native',action='store_true');p.add_argument('--result',type=Path);a=p.parse_args()
 b=code();guard(b);rejected=0
 for name,old,new in [('restoreTurnContinuationReceipts','row.blocks.append(','messages.append('),('recordTurnContinuation','row.blocks.append(','appendSystemInfo('),('restoreTurnContinuationReceipts','toolUseId == identity','false')]:
  mutant=dict(b);assert old in mutant[name];mutant[name]=mutant[name].replace(old,new)
  try:guard(mutant)
  except AssertionError:rejected+=1
  else:raise AssertionError('bad source variant survived')
 result={'source':'PASS','static_mutants_rejected':rejected,'native':'NOTRUN','production_methods_sha256':{n:hashlib.sha256(s.encode()).hexdigest() for n,s in b.items()},'device_tested':False};rc=0 if a.source_only else 1
 if a.require_native or not a.source_only:
  swift=shutil.which('swiftc')
  if not swift:result['reason']='NATIVE_NOTRUN: swiftc unavailable'
  else:
   result['native']='FAIL'
   with tempfile.TemporaryDirectory(prefix='receipt-tail-') as d:
    d=Path(d);s=d/'main.swift';s.write_text(harness(b));exe=d/'run'
    logs=a.result.parent/(a.result.stem+'-logs') if a.result else d/'logs';logs.mkdir(parents=True,exist_ok=True)
    for v in ('5','6'):
     for label,cmd in [('build',[swift,'-swift-version',v,'-parse-as-library',str(s),'-o',str(exe)]),('run',[str(exe)])]:
      r=subprocess.run(cmd,capture_output=True,text=True,timeout=120)
      (logs/('swift'+v+'-'+label+'.log')).write_text(r.stdout+r.stderr)
      assert r.returncode==0,'inspect persisted '+label+' log'
      if label=='run':assert r.stdout.splitlines().count('RECEIPT_TAIL_NATIVE_PASS cases=6 assertions=13')==1
   result['native']='PASS_SWIFT5_SWIFT6';rc=0
 if a.result:a.result.parent.mkdir(parents=True,exist_ok=True);a.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
 print(json.dumps(result,ensure_ascii=False,indent=2));return rc
if __name__=='__main__':raise SystemExit(main())
