#!/usr/bin/env python3
"""Inline API format: source gates locally; actual Swift action execution + UI typecheck on Apple.
No real credentials, model requests, device actions or production storage.
"""
from pathlib import Path
import argparse,hashlib,json,os,platform,re,shutil,subprocess,tempfile,textwrap
ROOT=Path(__file__).resolve().parents[1]
DETAIL='src/ios/Views/Providers/ProviderInstanceDetailView.swift'
SOURCE=(ROOT/DETAIL).read_text()
ENGINE=(ROOT/'src/ios/Providers/ProviderChatAPI.swift').read_text()
FIX=ROOT/'scripts/fixtures'

def between(s,a,b): return s.split(a,1)[1].split(b,1)[0]
def declaration(s,marker):
 start=s.index(marker);begin=s.index('{',start);end=begin+1;depth=1
 while depth:
  if s[end]=='{':depth+=1
  if s[end]=='}':depth-=1
  end+=1
 return s[start:end]
def method(name,s=SOURCE):return declaration(s,'private func '+name).replace('private func ','func ',1)
def source_checks(s):
 pure=between(s,'// BEGIN INLINE_CHAT_FORMAT_SELECTION','// END INLINE_CHAT_FORMAT_SELECTION')
 ui=between(s,'// BEGIN INLINE_CHAT_FORMAT_UI','// END INLINE_CHAT_FORMAT_UI')
 section=declaration(ui,'private func chatFormatSection(')
 toggle=declaration(ui,'private func toggleChatFormatOptions(')
 close=declaration(ui,'private func closeChatFormatOptions(')
 select=declaration(ui,'private func selectChatFormat(')
 take=declaration(pure,'mutating func takeSelection(')
 checks={
 'original implicit Picker removed':'Picker("API 格式"' not in s,
 'same section entry with original eligibility':'&& instance.credentialType == .apiKey {\n                chatFormatSection(instance)\n            }' in s,
 'no nested presentation':all(t not in section for t in ['NavigationLink','NavigationStack','NavigationView','.sheet(','.fullScreenCover(','.menu','Picker(']),
 'three choices from production enum':'ForEach(ProviderChatAPIMode.allCases, id: \\.self)' in section and 'case automatic, chatCompletions, responses' in ENGINE,
 'plain buttons avoid List shared activation':section.count('.buttonStyle(.plain)')==3 and section.count('.contentShape(Rectangle())')==2,
 'explicit cancel only closes':'Button("取消") { closeChatFormatOptions(reason: "cancel") }' in section,
 'open and cancel never persist':all(x not in toggle+close for x in ['updateInstance','save(','Task {','dispatch','URLSession','ProviderKeychainHelper']),
 'selection validates view and current identity':'guard self.instanceId == instanceID else' in select and 'updated.id == instanceID' in take,
 'single-use ticket':all(x in take for x in ['guard expandedInstanceID == instanceID','expandedInstanceID = nil','updated.chatAPIFormatMode = mode']) and take.index('guard expandedInstanceID == instanceID')<take.index('expandedInstanceID = nil')<take.index('updated.chatAPIFormatMode = mode'),
 'same effective value never writes':'Self.mode(for: updated) != mode' in take,
 'latest merge':'let current = store.instance(for: instanceID)' in select and 'current: current)' in select and 'guard var updated = current' in take,
 'only format fields assigned':re.findall(r'updated\.(\w+)\s*=(?!=)',take)==['chatAPIFormatMode','providerType'],
 'one synchronous update':select.count('store.updateInstance(updated)')==1 and all(x not in select for x in ['await ', 'DispatchQueue', 'Task {']),
 'cancel paths':all('closeChatFormatOptions(reason: "'+x+'")' in s for x in ['disappear','instance_changed','instance_removed','scope_changed']),
 'verified status preserved and stale result refused':'ProviderChatAPI.status(for: instance)' in section and 'guard !Task.isCancelled,' in section and 'store.instance(for: instance.id) == instance' in section and 'ProviderChatAPIHistory.didChange' in s,
 'new actions never request network or credentials':all(x not in pure+ui for x in ['URLSession','SecItem','loadAPIKey','refreshModels(','refreshQuota(','ProviderKeychainHelper','UIApplication.shared']),
 'readback explicit in-memory only':'let readback = store.instance(for: instanceID)' in select and 'memory_match=' in select,
 'accessible current value and selections':all(x in section for x in ['.accessibilityValue(','.accessibilityAddTraits(','.isSelected','provider.api-format.option.','provider.api-format.cancel']),
 }
 assert all(checks.values()),[n for n,v in checks.items() if not v]
 return checks

def generate():
 pure=between(SOURCE,'// BEGIN INLINE_CHAT_FORMAT_SELECTION','// END INLINE_CHAT_FORMAT_SELECTION')
 enum=declaration(ENGINE,'enum ProviderChatAPIMode:')
 support=(FIX/'chat_format_inline_support_20261201.swift').read_text()
 actions='\n'.join(method(n) for n in ['toggleChatFormatOptions(','closeChatFormatOptions(','selectChatFormat('])
 harness='''@MainActor final class FormatActionHarness {
 var instanceId: String
 let store: FormatFixtureStore
 var chatFormatSelection = ProviderChatFormatSelection()
 init(instanceId: String, store: FormatFixtureStore) { self.instanceId=instanceId;self.store=store }
'''+actions+'\n}\n'
 native=support+'\n'+enum+pure+harness+(FIX/'chat_format_inline_cases_20261201.swift').read_text()
 ui=between(SOURCE,'// BEGIN INLINE_CHAT_FORMAT_UI','// END INLINE_CHAT_FORMAT_UI')
 # Compile the real SwiftUI controls, not a re-written UI. All unrelated services are seams.
 uimock='''
enum ProviderChatAPIHistory { static let didChange=Notification.Name("fixture") }
enum ProviderChatAPI { static func status(for instance: ProviderInstance) async -> String { "自动" } }
@MainActor struct InlineFormatUIFixture: View {
 let instanceId="fixture-A"
 @ObservedObject var store = FormatFixtureStore()
 @State private var chatFormatSelection=ProviderChatFormatSelection()
 @State private var detectedChatFormat="自动"
 var body: some View { List { if let current=store.instance(for:instanceId) { chatFormatSection(current) } } }
'''+method('chatFormatUpdates()')+ui+'\n}\n'
 ui_text='import SwiftUI\n'+support.replace('final class FormatFixtureStore {','final class FormatFixtureStore: ObservableObject {')+'\n'+enum+pure+uimock
 return native,ui_text

def run(cmd,path,timeout=180):
 with path.open('w') as f:
  try:r=subprocess.run(cmd,stdout=f,stderr=subprocess.STDOUT,timeout=timeout);return r.returncode
  except subprocess.TimeoutExpired:return 124

def main():
 p=argparse.ArgumentParser(description=__doc__);p.add_argument('--evidence',type=Path);p.add_argument('--require-native',action='store_true');a=p.parse_args()
 out=a.evidence or Path(tempfile.mkdtemp(prefix='api-inline-'));out.mkdir(parents=True,exist_ok=True)
 checks=source_checks(SOURCE)
 changes=[('same-value','Self.mode(for: updated) != mode','true'),('ticket','expandedInstanceID = nil\n        guard var updated','// ticket not consumed\n        guard var updated'),('wrong-id','updated.id == instanceID','true'),('implicit-navigation','chatFormatSection(instance)','NavigationLink { chatFormatSection(instance) } label: { Text("API") }')]
 # The last mutation is checked directly at the authorized call site, not by name alone.
 mutations=[]
 for name,old,new in changes:
  assert old in SOURCE
  rejected=False
  try:source_checks(SOURCE.replace(old,new,1))
  except AssertionError:rejected=True
  assert rejected,name
  mutations.append({'name':name,'source_gate_rejected':True,'swift_execution':False})
 native,ui=generate();(out/'actions.swift').write_text(native);(out/'ui.swift').write_text(ui)
 result={'source_checks':checks,'source_mutations':mutations,'swift_action_runs':[],'swiftui_typecheck':'NOT_RUN','source_sha256':hashlib.sha256(SOURCE.encode()).hexdigest(),'live_config_changes':0,'native_UI_runtime':False,'device_verified':False}
 required=a.require_native or os.environ.get('V64R_REQUIRE_SWIFT')=='1'
 cc=shutil.which('swiftc')
 if cc is None or platform.system()!='Darwin':
  result['native_status']='NOT_RUN: Apple Swift/SwiftUI toolchain unavailable'
  result['required_exit']=2 if required else 0
  (out/'RESULT.json').write_text(json.dumps(result,indent=2,ensure_ascii=False))
  print(json.dumps(result,ensure_ascii=False));return result['required_exit']
 # Compile and execute the actual production state/actions in both supported Swift modes.
 for version in ['5','6']:
  exe=out/('actions-swift'+version)
  cmd=[cc,'-swift-version',version,'-parse-as-library',str(out/'actions.swift'),'-o',str(exe)]
  compiled=run(cmd,out/('compile-swift'+version+'.log'))
  executed=run([str(exe)],out/('run-swift'+version+'.log'),30) if compiled==0 else None
  result['swift_action_runs'].append({'version':version,'compile_exit':compiled,'runtime_exit':executed})
  (out/'RESULT.json').write_text(json.dumps(result,indent=2,ensure_ascii=False))
  assert compiled==0 and executed==0,(version,compiled,executed)
  assert 'CHAT_FORMAT_INLINE_NATIVE_PASS' in (out/('run-swift'+version+'.log')).read_text()
 native_mutants=[]
 for name,old,new in changes[:3]:
  text=native.replace(old,new,1);assert text!=native,name
  file=out/(name+'.swift');file.write_text(text);exe=out/name
  compiled=run([cc,'-swift-version','5','-parse-as-library',str(file),'-o',str(exe)],out/(name+'-compile.log'))
  executed=run([str(exe)],out/(name+'-run.log'),30) if compiled==0 else None
  native_mutants.append({'name':name,'compile_exit':compiled,'runtime_exit':executed})
  assert compiled==0 and executed not in (None,0,124),(name,compiled,executed)
 result['native_mutants']=native_mutants
 # Match the existing App CI SDK; explicitly enforce iOS 15.5 availability.
 # This is recorded with its actual SDK path, NOT described as a fixed-SDK15.5 build.
 xcrun=shutil.which('xcrun');assert xcrun, 'Apple UI typecheck requires xcrun'
 sdk=subprocess.check_output([xcrun,'--sdk','iphoneos','--show-sdk-path'],text=True).strip()
 ui_cmd=[cc,'-swift-version','5','-typecheck','-target','arm64-apple-ios15.5','-sdk',sdk,str(out/'ui.swift')]
 ui_exit=run(ui_cmd,out/'ui-typecheck.log',240)
 result['swiftui_typecheck']={'exit':ui_exit,'target':'arm64-apple-ios15.5','sdk':sdk,'native_UI_runtime':False}
 result['native_status']='PASS' if ui_exit==0 else 'FAILED'
 (out/'RESULT.json').write_text(json.dumps(result,indent=2,ensure_ascii=False))
 assert ui_exit==0, 'SwiftUI production controls did not typecheck'
 print(json.dumps(result,ensure_ascii=False));return 0

if __name__=='__main__':raise SystemExit(main())
