"""Local candidate checks: source contracts + real package-validator fixtures.
NOT Swift/native/website validation. Native36 runs only inside full approved CI.
"""
from pathlib import Path
import argparse,ast,json,plistlib,tempfile,shutil,subprocess,sys,os
ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'scripts'))
import gecko_compat_ipa_profile as profile

def contracts(root=ROOT):
 root=Path(root);s=root/'deps/GeckoBrowser/Transport/Sources';g=root/'src/ios/Agent/BrowserUse/Gecko';read=lambda p:p.read_text()
 gpu=read(s/'MGBGPUActivity.m');owner=read(s/'MGBSystemContext.m');bridge=read(s/'MGBGeckoBridge.mm');policy=read(s/'MGBIsolationPolicy.m');adapter=read(root/'deps/GeckoBrowser/Transport/Engine/adapt_gecko_transport.py');helper=read(root/'deps/GeckoBrowser/Transport/Helper/Helper.swift');manager=read(g.parent/'BrowserUseManager.swift');pool=read(g.parent/'BrowserTabPool.swift');session=read(g/'GeckoBrowserSession.swift');prompt=read(g/'GeckoPromptCoordinator.swift');document=read(g/'GeckoDocumentPrompt.swift')
 checks={
 'legacy_explicit_no_fake_restricted':all(t in adapter for t in ['LegacyExtension','return IPC_OK();','Unknown or invalid iOS content isolation policy']) and 'bool LockdownNSExtensionProcess' not in adapter,
 'helper_signature_and_config_before_start':helper.index('MGBSelectedContentIsolationPolicy() == 1')<helper.index('bound.startReceiver'),
 'legacy_enum_not_true': 'return valid?MGBContentIsolationLegacyExtension:MGBContentIsolationUnavailable;' in policy,
 'forbid_broad_helper_declarations':all(x in policy for x in ['no-sandbox','platform-application','application-groups','AppDataContainers','MobileDocuments']),
 'private_runtime_not_claimed': 'effective boundary not measured' in policy,
 'real_gpu_wired': 'foreground:foreground' in bridge and 'MGBGPUActivity alloc' in bridge and '(void)foreground' not in bridge,
 'gpu_scene_in_parent':all(x in read(g/'MinisGeckoLifecycle.m') for x in ['UISceneActivationStateForegroundActive','UISceneActivationStateForegroundInactive','MinisGeckoHasForegroundScene']),
 'gpu_returns_checked': 'BOOL acquired=[assertion acquireWithError:&error]' in gpu and 'if(!acquired || error)' in gpu,
 'gpu_late_generation_checked':'![s currentGeneration:generation]' in gpu and 'generation!=v->_generation' in gpu,
 'gpu_close_invalidates':'_closed=YES' in gpu and '[self releaseAssertion]' in gpu,
 'gpu_revocation_and_release':all(x in gpu for x in ['assertionWillInvalidate:','didInvalidateWithError:','removeObserver:observer','revoked-ordinary-role']),
 'gpu_no_busy_poll': 'dispatch_after' not in gpu and 'sleep(' not in gpu,
 'gpu_no_retry_same_foreground':'if(_attempted)return;_attempted=YES;' in gpu,
 'request_termination_observer':'dispatch_block_t observer=self->_terminationObserver' in owner and 'setTerminationObserver:^{[weak invalidate];}' in bridge,
 'request_data_identity':'self->_engineDataConnection==connection' in owner,
 'visible_manual_only':'tab.id == self.selectedTabId && !tab.inUse' in pool and '!self.humanPresentations.isEmpty' in pool,
 'automation_does_not_approve':'self.geckoAutomationDepth == 0' in manager and 'promptObserved?("confirm"' in session,
 'old_dialog_reporting_preserved':'self.recordInterceptedDialog(kind: value' in manager,
 'cancel_prompt_with_document': 'promptCoordinator.cancel(); automation.invalidate("Page document replaced.")' in session,
 'prompt_single_delivery':'pending = nil; permitted = nil' in prompt and 'value.token == token' in prompt,
 'file_user_selection_only':'UIDocumentPickerViewController' in document and 'startAccessingSecurityScopedResource' in document and 'stopAccessingSecurityScopedResource' in document,
 'file_cancel_identity_and_limit':'self.generation == token' in document and '64 * 1024 * 1024' in document and 'urls.count <= (multiple ? 16 : 1)' in document,
 'no_page_action_replay': 'input.action != .navigate, geckoPage?.canReuse == false' in manager,
 'navigate_after_await_recheck':'guard canReuse, navigationID == id else' in session,
 'status_reaches_ui': 'GeckoCompatibilityBanner(manager: manager)' in read(g.parent/'BrowserSheetView.swift') and 'MGBGPUActivitySummary()' in session,
 'real_engine_export_list':'MinisGeckoInstallChildReceiver\\n' in adapter and "toolkit/library/libxul.symbols" in adapter,
 'jit_wasm_remain_off': all('"javascript.options.'+n+'": false' in read(g/'MinisGeckoEntry.swift') for n in ['baselinejit','ion','wasm']),
 'original_cookies_not_imported':'MOZ_DOCUMENTS_SANDBOX_EXTENSION' not in read(g/'MinisGeckoEntry.swift'),
 'full_build_separate_approval':all(x in read(root/'scripts/cm406_driver.py') for x in ['MINIS_GECKO_COMPAT_APPROVAL','gecko-real-engine-and-project','static-only:']),
 'original_codepage_gate_retained':'tampered code page survived' in read(root/'scripts/ci_verify_lyrics_ipa.py'),
 }
 failed=[n for n,v in checks.items() if not v]
 if failed:raise AssertionError('source contracts failed: '+','.join(failed))
 ent=plistlib.loads((g/'GeckoHelper.entitlements').read_bytes());profile.validate_helper_entitlements(ent,ent)
 for p in (root/'scripts').glob('*.py'):ast.parse(p.read_text(),filename=str(p))
 return checks

def package_fixtures():
 count=0
 with tempfile.TemporaryDirectory() as td:
  app=Path(td)/'Minis.app';share=app/'PlugIns/MinisShare.appex';helper=profile.helper_path(app)
  for p in [share,helper]:p.mkdir(parents=True)
  (share/'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':'com.openminis.app.ShareExtension'}))
  hi={'CFBundleIdentifier':profile.HELPER_ID,'MinimumOSVersion':'15.5','MGBContentIsolationPolicy':'legacy-extension-v1','NSExtension':{'NSExtensionPointIdentifier':'com.apple.ar.viewer','NSExtensionContextClass':'MGBChildContext','NSExtensionContextHostClass':'MGBHostContext','NSExtensionPrincipalClass':'MGBGeckoHelperMain'}}
  (helper/'Info.plist').write_bytes(plistlib.dumps(hi))
  names=['Frameworks/GeckoView.framework/GeckoView','Frameworks/XUL','Frameworks/libmozglue.dylib','Frameworks/GeckoView.framework/Frameworks/omni.ja','Frameworks/GeckoView.framework/Frameworks/application.ini','Frameworks/GeckoView.framework/Frameworks/default-theme/manifest.json','BrowserAutomation/manifest.json']
  for n in names:p=app/n;p.parent.mkdir(parents=True,exist_ok=True);p.write_text('{"manifest_version":2}')
  assert profile.check_layout(app)==share;count+=1
  for n in names:
   p=app/n;b=p.read_bytes();p.unlink()
   try:profile.check_layout(app)
   except ValueError:count+=1
   else:raise AssertionError('missing resource accepted '+n)
   p.write_bytes(b)
  for n in ['cookies.sqlite','logins.json','Profile']:
   p=app/n;p.write_text('fixture')
   try:profile.check_layout(app)
   except ValueError:count+=1
   else:raise AssertionError('user payload accepted')
   p.unlink()
  for k,v in [('MGBContentIsolationPolicy','restricted-fake'),('MinimumOSVersion','16.0'),('CFBundleIdentifier','wrong')]:
   bad=dict(hi);bad[k]=v;(helper/'Info.plist').write_bytes(plistlib.dumps(bad))
   try:profile.check_layout(app)
   except ValueError:count+=1
   else:raise AssertionError('invalid helper metadata accepted')
  (helper/'Info.plist').write_bytes(plistlib.dumps(hi))
  for key,value in [('platform-application',True),('com.apple.private.security.no-sandbox',True),('com.apple.security.application-groups',['group.com.openminis.app'])]:
   bad={**profile.EXPECTED_HELPER,key:value}
   try:profile.validate_helper_entitlements(bad,bad)
   except ValueError:count+=1
   else:raise AssertionError('extra helper privilege accepted')
  profile.validate_helper_entitlements(profile.EXPECTED_HELPER,dict(profile.EXPECTED_HELPER));count+=1
 return count

def main():
 p=argparse.ArgumentParser();p.add_argument('--require-native',action='store_true');a=p.parse_args()
 c=contracts();n=package_fixtures()
 from test_gecko_prompts_20261204 import source_contracts
 prompts=source_contracts()
 print(json.dumps({'source_contracts':len(c),'prompt_source_contracts':len(prompts),'synthetic_layout_cases':n,'real_ipa':False,'native_executed':False}),flush=True)
 if a.require_native:
  if sys.platform!='darwin':raise SystemExit('Apple native required; not run on this host')
  subprocess.run([sys.executable,str(ROOT/'scripts/test_gecko_prompts_20261204.py'),'--require-native'],check=True)
  subprocess.run(['bash',str(ROOT/'deps/GeckoBrowser/Transport/Tools/test_native.sh')],check=True)
  subprocess.run(['node',str(ROOT/'scripts/fixtures/gecko_bridge_tests_20261202.js')],check=True)
if __name__=='__main__':main()
