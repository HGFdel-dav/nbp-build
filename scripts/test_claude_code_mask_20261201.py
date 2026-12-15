#!/usr/bin/env python3
"""Claude Code opt-in: source checks here, actual Swift/SQLite/SDK-codec fixtures on Apple.
No account credentials, model requests, UI interaction, push or installation.
"""
from pathlib import Path
import argparse,hashlib,json,os,platform,re,shutil,sqlite3,subprocess,tempfile,textwrap,urllib.request
ROOT=Path(__file__).resolve().parents[1];IOS=ROOT/'src/ios';FIX=ROOT/'scripts/fixtures'
NAMES={'instance':'Providers/ProviderInstance.swift','db':'Providers/ProviderConfigDB.swift','store':'Providers/ProviderConfigStore.swift','wire':'Providers/Anthropic/AnthropicProvider.swift','agent':'Providers/Anthropic/AnthropicAgentProvider.swift','http':'Providers/Anthropic/OAuthHTTPClient.swift','factory':'Providers/LLMProviderFactory.swift','light':'Agent/Chat/AIChatViewModel+ProviderFactory.swift','ui':'Views/Providers/ProviderInstanceDetailView.swift','chat':'Providers/ProviderChatAPI.swift'}
T={k:(IOS/v).read_text() for k,v in NAMES.items()}
PREFIX="You are Claude Code, Anthropic's official CLI for Claude."
REFS={'Sources/Anthropic/Public/Parameters/Message/MessageParameter.swift':'775049d9b196f99cad01b708dd22ca2b45869cc6','Sources/Anthropic/Private/Network/Endpoint.swift':'85484539674f059cbd944e177817326f2dbba5c7'}
def between(s,a,b):return s.split(a,1)[1].split(b,1)[0]
def decl(s,m):
 a=s.index(m);i=s.index('{',a)+1;depth=1
 while depth:
  depth+=(s[i]=='{')-(s[i]=='}');i+=1
 return s[a:i]
def open_access(s):return re.sub(r'\b(?:fileprivate|private)(?:\(set\))?\s+','',s)
def source_checks(t=T):
 p=t['wire'];i=t['instance'];db=t['db'];store=t['store'];ui=t['ui']
 resolve=decl(p,'    func resolveSystemPrompt(');ctor=decl(p,'    init(apiKey:');manual=decl(p,'    init(manualToken:');oauth=decl(p,'    init(\n        oauthTokenProvider:')
 extras=between(i,'// BEGIN CLAUDE_CODE_MASK_STORAGE','// END CLAUDE_CODE_MASK_STORAGE');inbound=decl(db,'    func upsertInstanceFromInbound(');action=decl(ui,'    private func setClaudeCodeClientMask(')
 checks={
  'instance defaults off':'claudeCodeClientMask: Bool = false' in i and 'self.claudeCodeClientMask = claudeCodeClientMask' in i,
  'legacy JSON missing or invalid is off':'(try? c.decodeIfPresent(Bool.self, forKey: .claudeCodeClientMask)) ?? false' in i,
  'JSON off encoding unchanged':'if claudeCodeClientMask { try c.encode(true, forKey: .claudeCodeClientMask) }' in i,
  'fixed separate API identity':'static let claudeCodeAPIKeySystemPrompt = "'+PREFIX+'"' in p,
  'API ctor opt in':all(x in ctor for x in ['claudeCodeClientMask: Bool = false','self.claudeCodeClientMask = claudeCodeClientMask','self.isClaudeCode = false','self.betaHeaders = nil','betaHeaders: nil','EagerStreamingHTTPClient(customUserAgent: customUserAgent)']),
  'no implicit OAuth path':all('self.claudeCodeClientMask = false' in x for x in [manual,oauth]) and 'self.isClaudeCode = true' in oauth,
  'API never evaluates empty OAuth constant':'isClaudeCode ? Self.claudeCodeSystemPrompt : Self.claudeCodeAPIKeySystemPrompt' in resolve,
  'first block exact list':all(x in resolve for x in ['if isClaudeCode || claudeCodeClientMask','MessageParameter.Cache(text: identifier, cacheControl: nil)','return .list([base])','return .list([base, userBlock])']),
  'original text and caching preserved':'MessageParameter.Cache(text: extra,' in resolve and 'cacheControl: .init(type: .ephemeral)' in resolve and 'return .list([block])' in resolve,
  'all send paths use one resolver':p.count('system: resolveSystemPrompt(systemPrompt)')==2 and t['agent'].count('system: provider.resolveSystemPrompt(systemPrompt)')==2,
  'primary factory carries flag':'claudeCodeClientMask: instance.providerType == .anthropic && instance.claudeCodeClientMask' in t['factory'],
  'light factory carries flag':'customUserAgent: ua, claudeCodeClientMask: instance.claudeCodeClientMask)' in t['light'],
  'bulk DB stores flag':'ProviderClaudeCodeMaskStorage.merging(inst, into: chatAPI)' in db and '(r["extras_json"] as? String) == subscriptionExtras' in db,
  'SQLite startup hydrates flag':'ProviderClaudeCodeMaskStorage.applying(row["extras_json"] as? String, to: chatAPI)' in db,
  'old peer absence preserves setting':'ProviderClaudeCodeMaskStorage.mergingInbound(extrasJson, preserving: localExtras)' in inbound and 'extrasJson: mergedExtras' in inbound,
  'LWW and SQL failures reject':'if localTs >= updatedAt { return false }' in inbound and 'guard localRead == SQLITE_DONE else { return false }' in inbound,
  'malformed inbound does not overwrite':'return false // keep the old record' in inbound,
  'off is explicit after first write':'guard instance.claudeCodeClientMask || previous != nil else { return old }' in extras and 'value[key] = instance.claudeCodeClientMask' in extras,
  'no-op preserves bytes':'if previous == instance.claudeCodeClientMask { return old }' in extras,
  'incoming false accepted':'if try flag(in: value) != nil { return incoming }' in extras,
  'strict Boolean JSON decode':'private struct Field: Decodable { let claudeCodeClientMask: Bool }' in extras and 'JSONDecoder().decode(Field.self' in extras,
  'provider export carries flag':'if instance.claudeCodeClientMask { dict["claudeCodeClientMask"] = true }' in decl(store,'    func exportInstanceJSON('),
  'import uses strict parser and parameter':'try? ProviderClaudeCodeMaskStorage.importedFlag(dict)' in decl(store,'    func importInstanceJSON(') and 'claudeCodeClientMask: claudeCodeClientMask' in decl(store,'    func importInstanceJSON('),
  'toggle only API-key Anthropic':'if instance.providerType == .anthropic && instance.credentialType == .apiKey {\n                claudeCodeClientMaskSection(instance)' in ui,
  'toggle merges latest identity':all(x in action for x in ['self.instanceId == instanceID','var updated = store.instance(for: instanceID)','updated.providerType == .anthropic','updated.credentialType == .apiKey','updated.claudeCodeClientMask != enabled']),
  'toggle only changes one field':re.findall(r'updated\.(\w+)\s*=(?!=)',action)==['claudeCodeClientMask'] and action.count('store.updateInstance(updated)')==1,
  'readback explicitly memory only':'memory_match=' in action and 'In-memory readback only' in action,
 }
 assert all(checks.values()),[n for n,v in checks.items() if not v]
 return checks

def reference(root,out,fetch):
 files={}
 for name,digest in REFS.items():
  path=root/name if root else out/'sdk-reference'/name
  if not path.exists():
   if not fetch:return None
   url='https://raw.githubusercontent.com/jamesrochabrun/SwiftAnthropic/v2.2.0/'+name
   with urllib.request.urlopen(url,timeout=30) as r:raw=r.read(100000)
   path.parent.mkdir(parents=True,exist_ok=True);path.write_bytes(raw)
  raw=path.read_bytes();actual=hashlib.sha1(('blob '+str(len(raw))+'\0').encode()+raw).hexdigest()
  assert actual==digest,(name,'pinned v2.2.0 SDK source mismatch')
  files[Path(name).name]=raw.decode()
 return files

def wire_fixture(ref):
 sdk=ref['MessageParameter.swift'];ep=ref['Endpoint.swift'];p=T['wire']
 codec='enum MessageParameter {\n'+'\n'.join(decl(sdk,m) for m in ['   public enum System:', '   public struct Cache:', '   public struct CacheControl:'])+'\n}\n'
 endpoint=decl(ep,'public enum HTTPMethod:')+'\n'+decl(ep,'protocol Endpoint {')+'\nextension Endpoint {\n'+decl(ep,'  func urlComponents(')+'\n'+decl(ep,'  func request(')+'\n}\n'
 support=(FIX/'claude_code_mask_wire_support_20261201.swift').read_text()
 cls='''final class AnthropicProvider {
 var model: LLMModel
 let service: AnthropicService
 let isClaudeCode: Bool
 let claudeCodeClientMask: Bool
 let betaHeaders: [String]?
 let isOfficialAnthropicEndpoint: Bool
'''
 cls+=next(l for l in p.splitlines() if l.strip().startswith('static let claudeCodeAPIKeySystemPrompt ='))+'\n'
 cls+=decl(p,'    static let claudeCodeSystemPrompt:')+'()\n'
 cls+='\n'.join(decl(p,m) for m in ['    static func isOfficialEndpoint(','    init(apiKey:','    init(manualToken:','    init(\n        oauthTokenProvider:','    func resolveSystemPrompt('])+'\n}\n'
 return 'import Foundation\n'+codec+endpoint+support+decl(p,'private func stripV1Suffix(')+'\n'+cls+(FIX/'claude_code_mask_wire_cases_20261201.swift').read_text()

def instance_codec():
 s=T['instance'];a=s.index('struct ProviderInstance:');end=s.index('    /// Returns customUserAgent',a)
 body=s[a:end]+'\n'+decl(s,'    var subscriptionAccountSlots:')+'\n'+decl(s,'    func ownsSubscriptionSlot(')+'\n}\n'
 # Both the SQLite and the UI fixture compile the real ProviderInstance.
 # Its compatibility property now depends on the production enum and SHA256.
 compat=decl(T['chat'],'enum ProviderResponsesCompatibility:')
 return '\n'.join(['import CryptoKit',decl(s,'enum ImageEndpointMode:'),decl(T['chat'],'enum ProviderChatAPIMode:'),compat,body])

def storage_fixture():
 s=T['instance'];db=T['db'];store=T['store'];text=(FIX/'claude_code_mask_storage_support_20261201.swift').read_text()
 text=text.replace('// PRODUCTION_INSTANCE',instance_codec())
 extras=decl(s,'enum SubscriptionConfigurationStorage {')+'\n'+decl(T['chat'],'enum ProviderChatAPIConfiguration {')+'\n'+section_storage(s)
 text=text.replace('// PRODUCTION_EXTRAS',extras)
 schema=re.search(r'CREATE TABLE provider_instances \(.*?\n\s*\)',db,re.S).group(0)
 text=text.replace('// PRODUCTION_SCHEMA',textwrap.indent(textwrap.dedent(schema),'        '))
 text=text.replace('// PRODUCTION_BULK_INSTANCE_LOOP',decl(db,'        for (idx, inst) in config.instances.enumerated()'))
 text=text.replace('// PRODUCTION_HYDRATE_INSTANCE_LOOP',decl(db,'        for row in instanceRows {'))
 methods=['    func loadAllInstanceRows()', '    func upsertInstanceFromInbound(', '    private func upsertInstanceRow(', '    private static func text(', '    private static func optText(', '    private static func optDouble(', '    private static func bindOpt(', '    private static func bindOptDouble(']
 pieces='\n'.join(open_access(decl(db,m)) for m in methods)
 pieces+='\n'+next(l for l in db.splitlines() if l.strip().startswith('private static let SQLITE_TRANSIENT')).replace('private ','')+'\n'
 text=text.replace('// PRODUCTION_DB_METHODS',pieces)
 text=text.replace('// PRODUCTION_UI_ACTION',open_access(decl(T['ui'],'    private func setClaudeCodeClientMask(')))
 # Exact new export expression and exact import constructor segment; other
 # share/credential handling is not executed or replaced by this fixture.
 export=next(l for l in store.splitlines() if 'if instance.claudeCodeClientMask { dict[' in l)
 imp=decl(store,'    func importInstanceJSON(')
 begin=imp.index('        let codexClientMask =');end=imp.index('        var importedSubscriptionSlots:',begin)
 text+='''\nfunc shareFields(_ instance:ProviderInstance)->[String:Any]{
 var dict:[String:Any]=[:]
'''+export+'\n return dict\n}\n'
 text+='''func importFields(_ dict:[String:Any])->ProviderInstance?{
 let resolvedLabel="synthetic-import",providerType=ProviderType.anthropic,credentialType=ProviderCredential.apiKey
 let customBaseURL:String?=nil,appendV1=true,customUserAgent:String?=nil
'''+imp[begin:end]+'\n return instance\n}\n'
 return text+(FIX/'claude_code_mask_storage_cases_20261201.swift').read_text()

def section_storage(s):return between(s,'// BEGIN CLAUDE_CODE_MASK_STORAGE','// END CLAUDE_CODE_MASK_STORAGE')

def ui_fixture():
 support=(FIX/'claude_code_mask_storage_support_20261201.swift').read_text().split('// PRODUCTION_INSTANCE')[0]
 support=support.replace('import SQLite3','')
 store=decl((FIX/'claude_code_mask_storage_support_20261201.swift').read_text(),'@MainActor final class MaskActionStore {').replace('class MaskActionStore {','class MaskActionStore: ObservableObject {')
 ui=between(T['ui'],'    // BEGIN CLAUDE_CODE_CLIENT_MASK_UI','    // END CLAUDE_CODE_CLIENT_MASK_UI')
 return 'import SwiftUI\n'+support+instance_codec()+store+'''\nfunc AppLocalized(_ s:String)->String{s}
@MainActor struct MaskUIFixture: View {
 let instanceId="fixture"
 @ObservedObject var store=MaskActionStore()
 var body:some View { List {
  if let instance=store.instance(for:instanceId),instance.providerType == .anthropic && instance.credentialType == .apiKey {
   claudeCodeClientMaskSection(instance)
  }
 } }
'''+ui+'\n}\n'

def sql_roundtrip(out):
 db=T['db']
 schema=re.search(r'CREATE TABLE provider_instances \(.*?\n\s*\)',db,re.S).group(0)
 upsert=decl(db,'    private func upsertInstanceRow(')
 sql=re.search(r'let sql = """(.*?)"""',upsert,re.S).group(1)
 select=re.search(r'let sql = """(.*?)"""',decl(db,'    func loadAllInstanceRows()'),re.S).group(1)
 path=out/'sql-only.sqlite';assert not path.exists(),'use a fresh evidence directory'
 conn=sqlite3.connect(path);conn.execute(schema)
 for enabled,stamp in [(True,1.0),(False,2.0),(True,3.0)]:
  extras=json.dumps({'future':{'keep':[1,2]},'claudeCodeClientMask':enabled})
  values=('A','fixture-A','anthropic','apiKey',None,1,'auto',None,1,0,None,None,None,100.0,stamp,extras,'fixture-UA',0,1)
  conn.execute(sql,values);conn.commit();conn.close();conn=sqlite3.connect(path)
  row=conn.execute(select).fetchone()
  assert row[0]=='A' and json.loads(row[15])['claudeCodeClientMask'] is enabled
  assert row[16:] == ('fixture-UA',0,1) and json.loads(row[15])['future']=={'keep':[1,2]}
 conn.close()
 return {'exact_production_SQL':True,'close_reopen_roundtrips':3,'exit':0,'Swift_executed':False,'real_accounts':False}

def run(cmd,log,timeout=180):
 with log.open('w') as f:
  try:return subprocess.run(cmd,stdout=f,stderr=subprocess.STDOUT,timeout=timeout).returncode
  except subprocess.TimeoutExpired:return 124

def compile_fixture(cmd, log, timeout):
 # Preserve first compiler errors without dumping source or runtime output.
 rc=run(cmd,log,timeout)
 if rc:
  print(f'{log.name}: compiler exit {rc}',flush=True)
  count=0
  with log.open(errors='replace') as lines:
   for line in lines:
    if 'error:' in line and not line.lstrip().startswith('|'):
     print(line.rstrip()[:500],flush=True);count+=1
     if count==12:break
 return rc

def main():
 p=argparse.ArgumentParser(description=__doc__);p.add_argument('--evidence',type=Path);p.add_argument('--require-native',action='store_true');p.add_argument('--sdk-reference',type=Path);a=p.parse_args()
 E=a.evidence or Path(tempfile.mkdtemp(prefix='claude-code-mask-'));E.mkdir(parents=True,exist_ok=True)
 checks=source_checks()
 sql_result=sql_roundtrip(E)
 # Mutation assertions here are source checks only; separately compiled native
 # mutants below must reach execution before a nonzero result can be a PASS.
 mutations=[('wrong-prefix','wire','static let claudeCodeAPIKeySystemPrompt = "'+PREFIX+'"','static let claudeCodeAPIKeySystemPrompt = "wrong"'),('no-opt-in','wire','if isClaudeCode || claudeCodeClientMask','if isClaudeCode'),('wrong-order','wire','return .list([base, userBlock])','return .list([userBlock, base])'),('lost-DB-hydration','db','ProviderClaudeCodeMaskStorage.applying(row["extras_json"] as? String, to: chatAPI)','ProviderChatAPIConfiguration.applying(row["extras_json"] as? String, to: chatAPI)'),('legacy-sync-clears','db','ProviderClaudeCodeMaskStorage.mergingInbound(extrasJson, preserving: localExtras)','Optional(extrasJson)'),('import-drops','store','claudeCodeClientMask: claudeCodeClientMask','claudeCodeClientMask: false'),('default-on','instance','claudeCodeClientMask: Bool = false','claudeCodeClientMask: Bool = true')]
 negatives=[]
 for name,key,old,new in mutations:
  assert old in T[key];bad=dict(T);bad[key]=bad[key].replace(old,new,1);rejected=False
  try:source_checks(bad)
  except AssertionError:rejected=True
  assert rejected,name;negatives.append({'name':name,'source_rejected':True,'native_executed':False})
 required=a.require_native or os.getenv('V64R_REQUIRE_SWIFT')=='1'
 cc=shutil.which('swiftc');can_native=bool(cc and platform.system()=='Darwin')
 ref=reference(a.sdk_reference,E,fetch=can_native)
 sources={'storage':storage_fixture(),'ui':ui_fixture()}
 for name,text in sources.items():
  assert 'import CryptoKit\n' in text and text.count('enum ProviderResponsesCompatibility:')==1,name
  assert decl(T['chat'],'enum ProviderResponsesCompatibility:') in text,name
  assert decl(T['instance'],'    var effectiveResponsesCompatibility:') in text,name
 if ref:sources['wire']=wire_fixture(ref)
 for name,text in sources.items():(E/(name+'.swift')).write_text(text)
 result={'source_checks':checks,'portable_sql':sql_result,'static_mutants':negatives,'source_sha256':{n:hashlib.sha256(T[k].encode()).hexdigest() for k,n in NAMES.items()},'native_runs':[],'native_UI_typecheck':'NOT_RUN','native_UI_runtime':False,'real_network':False,'device_mutation':False,'SDK_codecs_generated':ref is not None,'native_status':'NOT_RUN'}
 def save(): (E/'RESULT.json').write_text(json.dumps(result,ensure_ascii=False,indent=2))
 if not can_native:
  result.update(native_reason='No Apple Swift/SQLite/UIKit runtime available here',exit=2 if required else 0);save();print(json.dumps(result,ensure_ascii=False));return result['exit']
 # Fixtures run only on Apple's host, using real Foundation/SQLite and the
 # production constructors/resolver/SQL; no URLSession/model traffic occurs.
 for name in ['wire','storage']:
  path=E/(name+'.swift');exe=E/name
  compiled=compile_fixture([cc,'-swift-version','5','-parse-as-library',str(path),'-o',str(exe)],E/(name+'-compile.log'),240)
  row={'name':name,'compile_exit':compiled,'runtime_exits':[]};result['native_runs'].append(row);save()
  assert compiled==0,(name,'compile failed')
  arguments=[[],['--oauth-configured']] if name=='wire' else [[]]
  for index,args in enumerate(arguments):
   rc=run([str(exe)]+args,E/(name+'-run-'+str(index)+'.log'),60)
   row['runtime_exits'].append(rc);save();assert rc==0,(name,index,rc)
   marker='CLAUDE_CODE_MASK_'+('WIRE' if name=='wire' else 'STORAGE')+'_PASS'
   assert marker in (E/(name+'-run-'+str(index)+'.log')).read_text()
 for name,base,old,new in [
  ('prefix-disabled','wire','if isClaudeCode || claudeCodeClientMask','if isClaudeCode'),
  ('prefix-not-first','wire','return .list([base, userBlock])','return .list([userBlock, base])'),
  ('lost-restart-flag','storage','instance.claudeCodeClientMask = try flag(in: object(extras)) ?? false','instance.claudeCodeClientMask = false')]:
  text=sources[base];assert old in text
  path=E/(name+'.swift');path.write_text(text.replace(old,new,1));exe=E/name
  compiled=compile_fixture([cc,'-swift-version','5','-parse-as-library',str(path),'-o',str(exe)],E/(name+'-compile.log'),240)
  executed=run([str(exe)],E/(name+'-run.log'),60) if compiled==0 else None
  result['native_runs'].append({'name':name,'compile_exit':compiled,'runtime_exit':executed,'expected':'assertion_failure_after_successful_compile'});save()
  assert compiled==0 and executed in (-4,-5,-6,132,133,134),(name,compiled,executed)
 xcrun=shutil.which('xcrun');assert xcrun
 sdk=subprocess.check_output([xcrun,'--sdk','iphoneos','--show-sdk-path'],text=True).strip()
 rc=compile_fixture([cc,'-swift-version','5','-typecheck','-sdk',sdk,'-target','arm64-apple-ios15.5',str(E/'ui.swift')],E/'ui-typecheck.log',240)
 result['native_UI_typecheck']={'exit':rc,'sdk':sdk,'deployment':'iOS15.5','device_runtime':False};save();assert rc==0
 result.update(native_status='PASS: actual bodies, synthetic accounts; no device or live API evidence',exit=0);save();print(json.dumps(result,ensure_ascii=False));return 0

if __name__=='__main__':raise SystemExit(main())
