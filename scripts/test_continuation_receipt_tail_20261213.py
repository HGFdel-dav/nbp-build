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
  assert not any(x in s for x in ['.error =', 'agentHistory.', 'blocks.insert', 'Task {']),name+' cannot change failure/history/task state'
 show=b['showTurnContinuationReceipt']; restore=b['restoreTurnContinuationReceipts']
 assert 'records(for: sessionId).last' in restore and 'showTurnContinuationReceipt(latest, restoring: true)' in restore
 assert 'CompactLifecycleTrace.fingerprint(sessionId)' in show and 'receipt.id' not in show
 assert '最近一次自动整理' in show and '任务已续接' not in show
 assert 'toolUseId == identity' in show and '$0.kind == .info' in show
 assert 'messages.reversed()' in show and 'if !restoring && existing.content != label { existing.content = label }' in show
 assert show.count('row.blocks.append(')==1 and 'showTurnContinuationReceipt(nil, restoring: false)' in b['recordTurnContinuation']
 identity='let identity = "turn-continuation.latest." + CompactLifecycleTrace.fingerprint(sessionId)'
 assert identity in restore and identity in show
 assert 'guard let sessionId, !isProcessing, !isCompacting else { return }' in restore
 assert 'guard block.kind == .info' in restore and 'UUID(uuidString: String(blockId.dropFirst(prefix.count))) != nil' in restore
 assert 'if blockId == identity' in restore and 'if keptLatestSlot { obsolete.insert(index) }' in restore
 assert 'if !obsolete.isEmpty' in restore and 'message.blocks = remaining' in restore
 assert all('blocks.remove' not in s and 'messages.remove' not in s for s in b.values())

def harness(b):
 return '''import Foundation
enum CompactLifecycleTrace { static func fingerprint(_ session: String) -> String { session } }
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
 enum Kind { case info, text }
 let kind: Kind
 var content: String; let toolUseId: String?
 init(kind: Kind, content: String, toolUseId: String? = nil) { self.kind=kind;self.content=content;self.toolUseId=toolUseId }
}
final class ChatMessage {
 let id=UUID(); var error: String?; let role: Role; var blocks: [AssistantBlock] = []
 init(_ role: Role) { self.role=role }
}
@MainActor final class ReceiptVM {
 var sessionId: String? = "synthetic"
 var messages: [ChatMessage] = []; var canResume=true
 var isProcessing=false; var isCompacting=false
'''+'\n'.join(b.values())+'''
}
@main struct Tests {
 @MainActor static func main() {
  var assertions=0; var cases=0
  func check(_ value: Bool,_ label: String) { precondition(value,label);assertions+=1 }
  let store=ProviderTurnContinuationReceipts.shared
  let stamps = ["06:13", "06:48", "06:55", "06:57", "07:03", "12:11", "16:46"]
  let formatter = DateFormatter(); formatter.locale=Locale(identifier: "en_US_POSIX"); formatter.dateFormat="yyyy-MM-dd HH:mm"
  store.rows = stamps.map { ProviderTurnContinuationReceipt(id: UUID(), date: formatter.date(from: "2026-12-13 " + $0)!) }
  let latest = DateFormatter.localizedString(from: store.rows.last!.date, dateStyle:.short,timeStyle:.short)
  let vm=ReceiptVM();let a=ChatMessage(.assistant);vm.messages=[a]
  vm.restoreTurnContinuationReceipts()
  check(vm.messages.count==1 && vm.messages.last?.id==a.id,"assistant tail preserved")
  check(a.blocks.count==1 && a.blocks[0].content == "最近一次自动整理 · " + latest,"seven records, only last displayed")
  let original=a.blocks[0]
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
  check(a.blocks.count==1 && a.blocks.first === original && original.content == "最近一次自动整理 · " + DateFormatter.localizedString(from:store.rows.last!.date,dateStyle:.short,timeStyle:.short),"live updates in place")
  check(vm.canResume,"live receipt not completion");cases+=1
  store.fail=true;vm.recordTurnContinuation(scope:"fixture",before:10,after:2)
  check(vm.messages.count==1 && vm.messages.last?.id==a.id,"failed metadata save tail preserved")
  check(a.blocks.count==1 && a.blocks.last!.content.contains("记录保存失败"),"metadata failure truthful")
  check(vm.canResume,"failure not completion");cases+=1
  precondition(cases==6 && assertions==13)
  let b=ChatMessage(.assistant);b.error="retry failed";vm.messages=[a,u,b]
  let other=AssistantBlock(kind:.info,content:"other")
  let tool=AssistantBlock(kind:.text,content:"unchanged",toolUseId:original.toolUseId)
  b.blocks=[other,tool]
  vm.restoreTurnContinuationReceipts()
  check(original.content.contains("记录保存失败"),"cached state preserves warning")
  store.fail=false
  for _ in 0..<7 { vm.recordTurnContinuation(scope:"fixture",before:10,after:2) }
  check(a.blocks.count==1 && a.blocks.first === original && b.blocks.count==2,"no duplicate on another reply")
  check(b.error=="retry failed" && vm.canResume && vm.messages.last === b,"error and retry preserved")
  check(tool.content=="unchanged" && other.content=="other","unrelated blocks untouched"); cases+=1
  let fresh=ReceiptVM();let freshRow=ChatMessage(.assistant);fresh.messages=[freshRow]
  fresh.restoreTurnContinuationReceipts();fresh.restoreTurnContinuationReceipts()
  check(freshRow.blocks.count==1 && freshRow.blocks.first?.content==original.content,"cold load shows newest once")
  check(store.rows.count==15,"full metadata preserved");cases+=1
  let migrated=ReceiptVM();let early=ChatMessage(.assistant);let late=ChatMessage(.assistant)
  let visible=AssistantBlock(kind:.info,content:"retry failed",toolUseId:"turn-continuation.error")
  let legacy=store.rows.prefix(7).map { AssistantBlock(kind:.info,content:"old",toolUseId:"turn-continuation." + $0.id.uuidString) }
  let text=AssistantBlock(kind:.text,content:"keep",toolUseId:legacy[0].toolUseId)
  early.blocks=[text]+Array(legacy.prefix(3));late.blocks=Array(legacy.suffix(4))+[visible]
  late.error="retry failed";migrated.messages=[early,u,late]
  migrated.isProcessing=true;migrated.restoreTurnContinuationReceipts()
  check(early.blocks.count==4 && late.blocks.count==5,"no cleanup while streaming")
  migrated.isProcessing=false;migrated.isCompacting=true;migrated.restoreTurnContinuationReceipts()
  check(early.blocks.count==4 && late.blocks.count==5,"no cleanup while compacting");cases+=1
  migrated.isCompacting=false;migrated.restoreTurnContinuationReceipts()
  check(early.blocks.count==1 && early.blocks.first === text,"non-info retained")
  check(late.blocks.count==2 && late.blocks.first === visible && late.blocks.last?.content==original.content,"only legacy UUID notices replaced")
  check(late.error=="retry failed" && migrated.messages.last === late && migrated.canResume,"real error retained");cases+=1
  let newest=late.blocks[1]
  early.blocks.append(AssistantBlock(kind:.info,content:"duplicate",toolUseId:newest.toolUseId))
  migrated.restoreTurnContinuationReceipts();migrated.restoreTurnContinuationReceipts()
  check(early.blocks.count==1 && late.blocks.count==2 && late.blocks.last === newest,"newest slot retained once")
  migrated.isProcessing=true;newest.content="stale"
  migrated.recordTurnContinuation(scope:"fixture",before:10,after:2)
  check(late.blocks.last === newest && newest.content != "stale" && late.blocks.count==2,"live update reuses slot")
  check(store.rows.count==16,"cleanup did not change receipt history");cases+=1
  let none=ReceiptVM();none.messages=[ChatMessage(.assistant)];store.rows=[];none.restoreTurnContinuationReceipts()
  check(none.messages[0].blocks.isEmpty,"no history no notice");cases+=1
  precondition(cases==12 && assertions==28)
  print("RECEIPT_TAIL_NATIVE_PASS cases=12 assertions=28")
 }
}
'''
def main():
 p=argparse.ArgumentParser();p.add_argument('--source-only',action='store_true');p.add_argument('--require-native',action='store_true');p.add_argument('--result',type=Path);a=p.parse_args()
 b=code();guard(b);rejected=0
 for name,old,new in [
  ('showTurnContinuationReceipt','row.blocks.append(','messages.append('),
  ('recordTurnContinuation','showTurnContinuationReceipt(nil, restoring: false)','appendSystemInfo("failure")'),
  ('showTurnContinuationReceipt','toolUseId == identity','false'),
  ('restoreTurnContinuationReceipts','sessionId).last','sessionId).first'),
  ('showTurnContinuationReceipt','existing.content = label','existing.content = ""'),
  ('showTurnContinuationReceipt','CompactLifecycleTrace.fingerprint(sessionId)','UUID().uuidString'),
  ('restoreTurnContinuationReceipts','guard let sessionId, !isProcessing, !isCompacting else { return }','guard let sessionId else { return }'),
  ('restoreTurnContinuationReceipts','guard block.kind == .info, let blockId = block.toolUseId,','guard let blockId = block.toolUseId,'),
  ('restoreTurnContinuationReceipts','UUID(uuidString: String(blockId.dropFirst(prefix.count))) != nil','UUID(uuidString: String(blockId.dropFirst(prefix.count))) == nil'),
  ('restoreTurnContinuationReceipts','if keptLatestSlot { obsolete.insert(index) }','if false { obsolete.insert(index) }')]:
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
      if label=='run':assert r.stdout.splitlines().count('RECEIPT_TAIL_NATIVE_PASS cases=12 assertions=28')==1
   result['native']='PASS_SWIFT5_SWIFT6';rc=0
 if a.result:a.result.parent.mkdir(parents=True,exist_ok=True);a.result.write_text(json.dumps(result,ensure_ascii=False,indent=2)+'\n')
 print(json.dumps(result,ensure_ascii=False,indent=2));return rc
if __name__=='__main__':raise SystemExit(main())
