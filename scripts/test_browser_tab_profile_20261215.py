#!/usr/bin/env python3
"""Actual per-tab methods, synthetic preferences/manager boundary only.
Source guards are NOT WebKit execution, login success, or native compilation.
"""
from pathlib import Path
import argparse,hashlib,json,shutil,subprocess,unittest
from test_turn_retry_entry_20261212 import declaration
ROOT=Path(__file__).resolve().parents[1];P='src/ios/Agent/BrowserUse/BrowserTabPool.swift'
STARTS=['    func resolvedViewportSize(', '    func setGlobalViewport(', '    func setSessionViewport(',
'    func resetSessionViewport(', '    private func applyViewportToAllTabs(', '    func setUserAgentProfile(',
'    private func syncGlobalDefaultsFromStore(', '    private func setUserAgent(']
def sha(s):return hashlib.sha256(s.encode()).hexdigest()
def guards(s):
 h={x:declaration(s,x) for x in STARTS};one=h[STARTS[-1]];allv=h[STARTS[4]]
 return {
 'unknown_profile_no_tab_creation':s.index('input.action == .setUserAgent, input.userAgent == nil') < s.index('let explicitTabId ='),
 'per_tab_inside_serial_lease':s.index('return setUserAgent(profile, onTab: targetId, manager: manager)') > s.index('defer { releaseSerialSlot() }'),
 'cancel_before_profile_change':'if Task.isCancelled { return .error(' in s and 'guard !Task.isCancelled' in one,
 'tab_lifetime_checked_after_wait':s.index('let targetLife = tabs[idx].windowLife') < s.index('await acquireSerialSlot(tabId: targetId)') < s.index('guard let liveIdx = tabs.firstIndex(where: { $0.id == targetId && $0.windowLife == targetLife })') < s.index('let manager = tabs[liveIdx].manager'),
 'no_grace_for_reused_id':'if let i = tabs.firstIndex(where: { $0.id == targetId && $0.windowLife == targetLife })' in s and '$0.id == tabId && $0.windowLife == graceLife' in s,
 'active_profile_visible':'(manager?.currentProfile ?? pool.userAgentProfile).icon' in (ROOT/P).with_name('BrowserSheetView.swift').read_text(),
 'one_actual_rebuild':one.count('manager.setViewport(')==1 and 'manager.setUserAgent(' not in one,
 'only_live_manager':'for tab in tabs' not in one and 'UserDefaults.standard.set' not in one,
 'current_profile_dimensions':'resolvedViewportSize(for: profile)' in one and '(profile ?? userAgentProfile).viewportSize' in s,
 'custom_undefined_denied':'guard !customUserAgentString.isEmpty' in one,
 'alltabs_size_preserves_profiles':'let profile = tab.manager.currentProfile' in allv and 'tab.manager.webView.customUserAgent' in allv,
 'new_tab_defaults_read':'syncGlobalDefaultsFromStore()' in declaration(s,'    private func makeManager('),
 'global_setting_does_not_reload':'for tab in tabs' not in h[STARTS[5]] and 'applyViewportToAllTabs()' not in h[STARTS[1]],
 'window_before_real_action':'manager.ensureBrowserWindow()' in one and 'manager.ensureBrowserWindow()' in s,
 'close_releases_owner':'tabs[idx].manager.closeBrowser()' in declaration(s,'    func closeTab('),
 }
class Contracts(unittest.TestCase):
 def test_profile_fixture_uses_exact_production_enum(self):
  body,_=fixture((ROOT/P).read_text())
  actual=declaration((ROOT/'src/ios/Agent/BrowserUse/BrowserUseActions.swift').read_text(),'enum UserAgentProfile: String {')
  self.assertEqual(declaration(body,'enum UserAgentProfile: String {'),actual)
  self.assertNotIn('/* USER_AGENT_PROFILE */',body)
 def test_chain(self):self.assertTrue(all(guards((ROOT/P).read_text()).values()),guards((ROOT/P).read_text()))
 def test_actual_bad_variants(self):
  s=(ROOT/P).read_text()
  for old,new in [('resolvedViewportSize(for: profile)','resolvedViewportSize()'),('let profile = tab.manager.currentProfile','let profile = userAgentProfile'),('guard !Task.isCancelled','guard true'),('guard !customUserAgentString.isEmpty','guard true')]:
   self.assertIn(old,s);bad=s.replace(old,new);self.assertFalse(all(guards(bad).values()),old)

def fixture(s):
 parts=[declaration(s,x).replace('private func ','func ').replace('UserDefaults.standard','Self.defaults') for x in STARTS]
 raw=(ROOT/'scripts/fixtures/browser_tab_profile_20261215.swift').read_text();assert raw.count('/* METHODS */')==1 and raw.count('/* USER_AGENT_PROFILE */')==1
 profile=declaration((ROOT/'src/ios/Agent/BrowserUse/BrowserUseActions.swift').read_text(),'enum UserAgentProfile: String {')
 assembled=raw.replace('/* USER_AGENT_PROFILE */',profile).replace('/* METHODS */','\n'.join(parts))
 assert declaration(assembled,'enum UserAgentProfile: String {')==profile
 return assembled,[sha(x) for x in parts]
if __name__=='__main__':
 p=argparse.ArgumentParser();p.add_argument('--offline',action='store_true');p.add_argument('--require-native',action='store_true');p.add_argument('--result',type=Path);a=p.parse_args();assert not(a.offline and a.require_native)
 out=a.result.parent if a.result else ROOT.parent/'integration/browser-tab-final';out.mkdir(parents=True,exist_ok=True)
 r=unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(Contracts));s=(ROOT/P).read_text();text,pieces=fixture(s)
 (out/'TabProfileNative.swift').write_text(text);d={'source':r.wasSuccessful(),'guards':guards(s),'declarations_sha256':pieces,'native':'NOTRUN_OFFLINE_MODE','UIKit':'NOTRUN','login':'NOTRUN','network_requests':0};code=0 if r.wasSuccessful() else 1
 if not code and a.require_native:
  swift=shutil.which('swiftc')
  if not swift:d['native']='NOTRUN_NO_SWIFTC';code=2
  else:
   for v in ['5','6']:
    build=subprocess.run([swift,'-swift-version',v,'-parse-as-library',str(out/'TabProfileNative.swift'),'-o',str(out/'tab-fixture')],text=True,capture_output=True,timeout=180)
    (out/('swift'+v+'-build.log')).write_text(build.stdout+build.stderr)
    if build.returncode:code=1;break
    run=subprocess.run([str(out/'tab-fixture')],text=True,capture_output=True,timeout=90)
    (out/('swift'+v+'-run.log')).write_text(run.stdout+run.stderr)
    if run.returncode or run.stdout.splitlines().count('BROWSER_TAB_PROFILE_NATIVE_PASS single_tab,other_tabs,session,reset,defaults,custom,cancel')!=1 or run.stdout.splitlines().count('BROWSER_PROFILE_READBACK_PASS aliases=10 rejected=5 persisted=3 unchanged_live_tabs=2')!=1:code=1;break
   d['native']='PASS_SYNTHETIC_BOUNDARIES_ONLY' if not code else 'FAIL'
 d['exit']=code
 if a.result:a.result.write_text(json.dumps(d,indent=2)+'\n')
 print('BROWSER_TAB_LOCAL',len(d['guards']),'guards native',d['native'],'exit',code);raise SystemExit(code)
