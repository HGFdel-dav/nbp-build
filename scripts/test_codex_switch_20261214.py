#!/usr/bin/env python3
"""Original-switch Codex compatibility: source guards + exact native excerpt.
Offline PASS never means Apple/Keyruo accepted it. No keys/device/network calls.
"""
from pathlib import Path
import argparse,hashlib,json,os,shutil,subprocess,tempfile,unittest
from test_turn_retry_entry_20261212 import declaration
ROOT=Path(__file__).resolve().parents[1]; I=ROOT/'src/ios'; B='93e7c6200f93e4b0685221ea7b0218eff19aab13'
P='src/ios/Providers/OpenAI/OpenAIProvider.swift'
def sha(b):return hashlib.sha256(b.encode() if isinstance(b,str) else b).hexdigest()
def texts():
 return {k:(I/p).read_text() for k,p in {'wire':'Providers/CodexClientCompatibility.swift','raw':'Providers/OpenAI/OpenAIProvider.swift','ui':'Views/Providers/ProviderInstanceDetailView.swift','budget':'Providers/ProviderTurnCompaction.swift','generic':'Providers/ProviderChatAPI.swift','factory':'Providers/LLMProviderFactory.swift','project':'Minis.xcodeproj/project.pbxproj'}.items()}
def guards(s):
 w,r,u,b,g,f,p=(s[k] for k in ['wire','raw','ui','budget','generic','factory','project'])
 state=declaration(r,'    private func codexCompatibilityIsCurrent(')
 sw=declaration(r,'    private func shouldApplyCodexClientMask(')
 standard=declaration(r,'    private func shouldApplyStandardResponses(')
 apply=declaration(r,'    private func applyCodexClientMask(')
 branch=declaration(r,'    func streamRaw(')
 plain=declaration(r,'    private func streamMessageWithCodexCompatibility(')
 send=declaration(r,'    func sendMessage(')
 v=declaration(u,'    private func codexClientMaskSection(')
 return {
 'original_toggle_only': 'Toggle(AppLocalized("伪装 Codex 端")' in v and 'Picker("Responses 兼容"' not in u and 'standardResponsesCompatibilitySection' not in u,
 'save_current_instance_not_stale': 'guard var updated = store.instance(for: instance.id)' in v and 'updated.responsesCompatibilityMode = CodexClientCompatibility.modeAfterToggle(' in v and 'let matched = current?.codexClientMask == on' in v,
 'original_switch_controls_actual_wire': sw=='    private func shouldApplyCodexClientMask(isResponsesAPI: Bool, isCodexOAuth: Bool) -> Bool {\n        codexClientMask && isResponsesAPI && !isCodexOAuth\n    }' and '!codexClientMask' in standard and 'body = context.apply(to: body)' in apply,
 'closed_switch_keeps_custom_ua': 'if shouldApplyCodexClientMask(isResponsesAPI:' in r and 'provider.extraHeaders["User-Agent"] = ua' in f and 'for (key, value) in extraHeaders' in r,
 'old_clients_default_unchanged': 'if preserveExistingLegacy, mode == nil || mode == "legacy" { return .legacy }' in w and 'body = context.capture.apply(to: body)' in apply,
 'new_enables_latest_default': 'return .interactive' in w and 'preserveExistingLegacy: responsesCompatibilityMode == nil' in r,
 'verified_profiles_survive_toggle': 'codexCompatibilityConfiguration' in r and 'codex-original-switch-v1' in r and 'scoped.codexClientMask = false' in g and 'scoped.responsesCompatibilityMode = nil' in g,
 'released_interactive_shape': 'static let clientVersion = "0.177.4"' in w and 'static let originator = "codex_cli_rs"' in w and '"sandbox":' not in w and '"turn_trigger": "exec"' not in w,
 'body_headers_same_context': '"x-codex-turn-metadata": metadataJSON' in w and w.count('"turn_id": turnId, "root_turn_id": turnId,')==2,
 'session_and_cache_stable': 'sessionId = session.lowercased()' in w and 'cacheKey = existing ?? sessionId' in w and 'body["prompt_cache_key"] = cacheKey' in w and 'taskBudget.codexCompatibilityTurnId' in r,
 'single_request_ids_not_regenerated': 'let value = context ?? Context(' in w and 'corrections += 1' in w,
 'no_blind_403_or_identity_retry': 'attempts == 0' in w and 'ProviderClientAdmissionRejection.matches(status: status, body: body)' in w and 'required == CodexClientMask.originator, profile != .legacy' in w and '(codexRequest?.attempts ?? 0) == 0' in r,
 'current_key_and_switch_after_wait': 'credentials.keys.contains(key.trimmingCharacters(in: .whitespacesAndNewlines))' in state and 'current.isEnabled, current.codexClientMask' in state and 'manager.isCurrentCredentialSnapshot(credentials, for: id)' in state,
 'before_output_no_replay': 'await codexCompatibilityIsCurrent(codexRequest, beforeOutput: true)' in branch and '!beforeOutput || !run.hasStreamEvents()' in state and branch.index('codexRequest.correct(')<branch.index('let lineStream = AsyncThrowingStream'),
 'plain_text_actual_same_mode': 'isCodexOAuthBackend || codexRequest.map({ $0.profile != .legacy }) == true' in send and 'codexRequest: codexRequest' in send and 'codexRequest.correct(' in plain,
 'only_complete_reply_remembered': 'response["status"] as? String == "completed"' in w and 'callIDs.insert(id).inserted' in w and 'proof?.isComplete == true' in branch and 'try Task.checkCancellation()' in branch and 'compatibilityProof?.isComplete == true' in plain,
 'remember_only_exact_scope': 'guard complete, !cancelled, validScope(scope)' in w and 'return defaults.data(forKey: key) == data' in w,
 'existing_other_auth_paths_not_forced': 'guard codexCompatibilityEligible,' in r and 'p.codexCompatibilityEligible = instance.credentialType == .apiKey' in f and 'if updated.credentialType == .apiKey' in v,
 'successful_versions_preserved': 'selected = saved.profile; selectedVersion = saved.version' in w and 'version: state.version' in apply,
 'update_only_after_version_rejection': 'if allowed, corrections == 0, selected != .legacy,' in w and 'CodexClientCompatibility.isOlder(selectedVersion' in w and 'ProviderClientAdmissionRejection.matches(status: status, body: body)' in w,
 'tui_follows_explicit_notice': 'message.contains("codex desktop/tui")' in w and 'if allowsTUI, profile != .tui { return .tui }' in w and 'profile: profile' in apply and 'CodexClientCompatibility.originator(for: profile)' in w,
 'old_toggle_before_first_request_preserved': 'if wasEnabled, mode == nil { return "legacy" }' in w and 'CodexClientCompatibility.modeAfterToggle(' in v and 'wasEnabled: wasEnabled, mode: updated.responsesCompatibilityMode, enabled: on' in v,
 'ordinary_chat_has_live_session': 'p.codexCompatibilitySessionResolver = resolveSessionId' in f and 'sessionForTrace ?? codexCompatibilitySessionResolver?()' in apply,
 'new_source_registered': p.count('/* CodexClientCompatibility.swift in Sources */')==2,
 }
class Contracts(unittest.TestCase):
 def test_wiring(self):self.assertTrue(all(guards(texts()).values()),guards(texts()))
 def test_legacy_template_exact(self):
  old=subprocess.check_output(['git','show',B+':'+P],cwd=ROOT,text=True)
  legacy=declaration(old,'enum CodexClientMask {')
  self.assertEqual(declaration(texts()['raw'],'enum CodexClientMask {'),legacy)
  self.assertEqual(sha(legacy.strip()),'88ebd2b0d970d6b28bf127b47686c57a706c69f3848518503ead8c573d3e3922')
 def test_required_failure_mutants(self):
  original=texts()
  variants=[('wire','attempts == 0','attempts >= 0'),('wire','guard complete, !cancelled, validScope(scope)','guard validScope(scope)'),('wire','return defaults.data(forKey: key) == data','return true'),('raw','current.isEnabled, current.codexClientMask','current.isEnabled'),('raw','!beforeOutput || !run.hasStreamEvents()','true'),('raw','body = context.apply(to: body)','body = body'),('ui','wasEnabled: wasEnabled, mode: updated.responsesCompatibilityMode, enabled: on','wasEnabled: false, mode: nil, enabled: true'),('raw','proof?.isComplete == true','codexRequest != nil')]
  for key,old,new in variants:
   with self.subTest(variant=old):
    self.assertIn(old,original[key]);s=dict(original);s[key]=s[key].replace(old,new);self.assertFalse(all(guards(s).values()))

def native_source(s):
 helpers=['    private func shouldApplyCodexClientMask(', '    private func standardResponsesScope(',
 '    private func codexCompatibilityScope(', '    private func makeCodexCompatibilityRequest(',
 '    private func codexCompatibilityIsCurrent(', '    private func applyCodexClientMask(']
 original=declaration(s['raw'],'enum CodexClientMask {')
 values={'LEGACY':original.replace('UserDefaults.standard','FixtureStorage.defaults'),
 'GENERIC':declaration(s['generic'],'enum ProviderResponsesCompatibility:'),
 'ADMISSION':declaration(s['generic'],'struct ProviderClientAdmissionRejection:'),
 'CODEX':s['wire'].replace('static let shared = History()','static let shared = History(defaults: FixtureStorage.defaults)'),
 'HELPERS':'\n'.join(declaration(s['raw'],h) for h in helpers)}
 fixture=(ROOT/'scripts/fixtures/codex_switch_20261214.swift').read_text()
 for name,value in values.items():
  marker='/* '+name+' */';assert fixture.count(marker)==1,name;fixture=fixture.replace(marker,value)
 assert not any('/* '+name+' */' in fixture for name in values)
 return fixture,{name:sha(value) for name,value in values.items()}

def native(text,out):
 swift=shutil.which('swiftc')
 if not swift:return {'status':'NOTRUN','reason':'swiftc unavailable; no Apple/runtime/Keyruo evidence'},2
 source=out/'CodexSwitchNative.swift';exe=out/'codex-switch-native';source.write_text(text)
 result={'status':'FAIL','runs':[]}
 for version in ['5','6']:
  c=subprocess.run([swift,'-swift-version',version,'-parse-as-library',str(source),'-o',str(exe)],capture_output=True,text=True,timeout=180)
  (out/('swift'+version+'-build.log')).write_text(c.stdout+c.stderr)
  if c.returncode:return dict(result,error='compile failure, see persisted log'),1
  r=subprocess.run([str(exe)],capture_output=True,text=True,timeout=90)
  (out/('swift'+version+'-run.log')).write_text(r.stdout+r.stderr)
  if r.returncode or 'CODEX_SWITCH_NATIVE_PASS assertions=65;' not in r.stdout:return dict(result,error='fixture failure, see persisted log'),1
  killed=[]
  variants={
   'ignore_original_switch':text.replace('codexClientMask && isResponsesAPI && !isCodexOAuth','isResponsesAPI && !isCodexOAuth'),
   'lose_verified_old_site':text.replace('if let saved = scope.flatMap({ CodexClientCompatibility.History.shared.receipt(for: $0) }) {','if false, let saved = scope.flatMap({ CodexClientCompatibility.History.shared.receipt(for: $0) }) {'),
   'retry_again':text.replace('attempts == 0','attempts < 2'),
   'persist_incomplete':text.replace('guard complete, !cancelled, validScope(scope)','guard !cancelled, validScope(scope)'),
   'ignore_removed_key':text.replace('credentials.keys.contains(key.trimmingCharacters(in: .whitespacesAndNewlines))','true'),
   'ignore_received_events':text.replace('!beforeOutput || !run.hasStreamEvents()','true'),
  }
  for name,bad in variants.items():
   assert bad!=text,name;f=out/(name+'.swift');f.write_text(bad)
   c=subprocess.run([swift,'-swift-version',version,'-parse-as-library',str(f),'-o',str(exe)],capture_output=True,text=True,timeout=180)
   (out/(version+'-'+name+'-build.log')).write_text(c.stdout+c.stderr)
   if c.returncode:return dict(result,error='mutant did not compile: '+name),1
   r=subprocess.run([str(exe)],capture_output=True,text=True,timeout=90)
   (out/(version+'-'+name+'-run.log')).write_text(r.stdout+r.stderr)
   if not r.returncode:return dict(result,error='unsafe mutant survived: '+name),1
   killed.append(name)
  result['runs'].append({'swift':version,'native_mutants_rejected':killed})
 result['status']='PASS_FOUNDATION_FIXTURES_ONLY';return result,0
if __name__=='__main__':
 p=argparse.ArgumentParser();p.add_argument('--offline',action='store_true');p.add_argument('--require-native',action='store_true');p.add_argument('--result',type=Path);a=p.parse_args()
 if a.offline and a.require_native:raise SystemExit('Choose offline OR native')
 out=a.result.parent if a.result else ROOT.parent/'integration/codex-switch';out.mkdir(parents=True,exist_ok=True)
 s=texts();r=unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(Contracts))
 text,pieces=native_source(s);(out/'CodexSwitchNative.swift').write_text(text)
 data={'source_suite':r.wasSuccessful(),'source_guards':guards(s),'source_guards_count':len(guards(s)),
 'native':{'status':'NOTRUN_OFFLINE_MODE'},'declarations_sha256':pieces,'whole_App_build':'NOTRUN',
 'live_Keyruo':'NOTRUN','new_model_requests':0,'phone_settings_changed':False}
 code=0 if r.wasSuccessful() else 1
 if not code and a.require_native:
  try:data['native'],code=native(text,out)
  except subprocess.TimeoutExpired:data['native']={'status':'TIMEOUT'};code=124
 data['exit_code']=code
 if a.result:a.result.write_text(json.dumps(data,ensure_ascii=False,indent=2)+'\n')
 print('CODEX_ORIGINAL_SWITCH_LOCAL',r.wasSuccessful(),'guards',len(data['source_guards']),'native',data['native']['status'],'exit',code)
 raise SystemExit(code)
