#!/usr/bin/env python3
"""Session-only navigation regression: source gates here, exact Swift driver on macOS.
No simulated test is reported as UIKit/device navigation acceptance.
"""
from pathlib import Path
import argparse,hashlib,json,os,platform,re,shutil,subprocess,tempfile
ROOT=Path(__file__).resolve().parents[1];F=ROOT/'scripts/fixtures'
N='src/ios/Views/SessionNavigationRecovery.swift';C='src/ios/Views/ContentView.swift'
source=(ROOT/N).read_text();content=(ROOT/C).read_text();compat=(ROOT/'src/ios/iOS15Compat.swift').read_text()

def section(s,name):return s.split('// BEGIN '+name,1)[1].split('// END '+name,1)[0]
def declaration(s,m):
 a=s.index(m);i=s.index('{',a)+1;depth=1
 while depth:
  depth+=(s[i]=='{')-(s[i]=='}');i+=1
 return s[a:i]
def unprivate(s):return re.sub(r'\bprivate(?:\(set\))?\s+','',s)

def check(s=source,c=content):
 intent=section(s,'SESSION_NAVIGATION_INTENT');driver=section(s,'SESSION_NAVIGATION_DRIVER');bridge=section(s,'SESSION_NAVIGATION_BRIDGE')
 pump=declaration(driver,'private func pump()');watch=declaration(driver,'private func watch(')
 finish=declaration(driver,'private func checkMount(');root=declaration(driver,'private func reachedRoot()')
 layout=declaration(c,'private var stackLayout:');split=declaration(c,'private var splitLayout:')
 checks={
 'single latest bounded intent':'private(set) var pending: Ticket?' in intent and 'expiresAt: now + 90' in intent,
 'serial and target both checked':all(x in intent for x in ['pending?.serial == ticket.serial','pending?.target == ticket.target','target == ticket.target']),
 'recovery consumed at most once':'pending?.recovered == false' in intent and 'pending?.recovered = true' in intent,
 'actual root readiness':'return rootAppearanceReady && navigation.topViewController === root && navigation.transitionCoordinator == nil' in driver,
 'observe root real appearance':'if appeared, nav.topViewController === controller' in driver and 'rootAppearanceReady = true' in driver,
 'wait for transition before any pop':pump.index('if let transition = nav.transitionCoordinator')<pump.index('nav.popToViewController'),
 'pending transition receipt still owns pump':'guard watchingTransition == nil else { return }' in pump and 'guard watchingTransition == nil else { return }' in finish,
 'use official completion': 'coordinator.animate(alongsideTransition: nil)' in watch and 'context.isCancelled' in watch,
 'stale transition rejected':all(x in watch for x in ['self.ownerID == watchedOwner','self.watchingTransition == key','ObjectIdentifier(watchedNavigation) == watchedNavigationID']),
 'cancellation scoped to original request':'self.intent.pending?.serial == watchedSerial' in watch,
 'no global delegate or key window':all(x not in driver+bridge for x in ['.delegate =','keyWindow','connectedScenes','UIApplication.shared.windows','method_exchangeImplementations']),
 'watchdog only checks': 'self?.checkMount(ticket)' in declaration(driver,'private func armWatchdog(') and 'Task.sleep(nanoseconds: 1_200_000_000)' in driver,
 'watchdog rejects stale or background':all(x in finish for x in ['intent.accepts(ticket, target: boundTarget','applicationState != .background','intent.claimRecovery(ticket)']),
 'budget does not resurrect on resume':'blockedTarget != target' in declaration(driver,'func resume()') and 'blockedTarget = ticket.target' in finish,
 'user pop ignores old link epoch':'guard link.epoch == epoch' in declaration(driver,'func linkDidDeactivate('),
 'newer pending not cleared by old pop':'if resetting || newerIntent' in driver,
 'newly top page waits for appear':'if !resetting, link.active, link.serial == ticket.serial { return }' in pump,
 'stale active link really resets':'if hasShownDestination' in root and 'setLinkActive(false)' in root,
 'owned nav only':'nav.viewControllers.contains(where: { $0 === root })' in pump,
 'no background push':'UIApplication.shared.applicationState != .background' in pump,
 'no push over modal':'guard !presentationBlocksOpening' in pump and 'value.presentedViewController != nil' in driver,
 'new identity scoped to hidden link':'.id(captured.epoch)' in bridge and 'link = Link(epoch: epoch' in driver and bridge.count('.id(')==2 and '.id(id)' in layout,
 'captured destination never follows empty path':'if let target = captured.target' in bridge and 'NavigationPathDestinationView(AnyHashable(target))' in bridge,
 'redraw cannot invent cancelled pop':'if systemPop, appearanceEvent' in driver and 'report(appeared: true, appearanceEvent: true)' in bridge,
 'probe ownership and lifecycle':all(x in bridge for x in ['viewDidAppear','viewWillDisappear','viewDidDisappear','private var retired = false','!self.retired','owner: ownerID']),
 'no state writes inside view update':'func updateUIViewController(_ vc: Probe, context: Context) { vc.schedule() }' in bridge,
 'only compact session container replaced':'CompactSessionNavigationStack(path: $navigationPath' in layout and 'NavigationSplitView' in split,
 'original background TTL preserved':all(x in c for x in ['pendingBackgroundNavigationTTL: TimeInterval = 90','pendingFlushRetryLimit = 10','if appState == .background','pendingBackgroundNavigation = (newPath, Date())']),
 'same driver for original and flushed requests':'sessionNavigation.request(newPath)' in c and 'sessionNavigation.request(pending.path)' in c,
 'quick action home is actual':'navigationPath.isEmpty && sessionNavigation.isAtRoot' in c and 'didReachRoot: Self.sessionNavigationReachedRoot' in c and 'if boundTarget == nil { didReachRoot?() }' in root,
 'wide switch cancels pending compact':'if newWide { sessionNavigation.deactivate() }' in c,
 'new recovery never cancels AI or data':all(x not in driver+bridge for x in ['ChatStore','ViewModelCache','removeSession','deleteSession','clearMessages','stopProcessing','terminate','exit(']),
 }
 assert all(checks.values()),[k for k,v in checks.items() if not v]
 return checks

def fixture():
 path=declaration(compat,'public struct NavigationPath:')
 actual=section(source,'SESSION_NAVIGATION_INTENT')+section(source,'SESSION_NAVIGATION_DRIVER')
 return (F/'session_navigation_support_20261201.swift').read_text()+path+unprivate(actual)+(F/'session_navigation_cases_20261201.swift').read_text()
def ui_fixture():
 types='\n'.join(declaration(compat,m) for m in ['public struct NavigationPath:', 'public final class NavigationDestinationRegistry','public struct NavigationPathDestinationView:'])
 logger='struct AppLogger {let category:String;func info(_ s:String){};func warning(_ s:String){}}\n'
 return 'import SwiftUI\nimport UIKit\n'+logger+types+'\n'+source

def run(cmd,log,timeout=180):
 with log.open('w') as out:
  try:return subprocess.run(cmd,stdout=out,stderr=subprocess.STDOUT,timeout=timeout).returncode
  except subprocess.TimeoutExpired:return 124

def main():
 p=argparse.ArgumentParser();p.add_argument('--evidence',type=Path);p.add_argument('--require-native',action='store_true');a=p.parse_args()
 E=a.evidence or ((ROOT/'ci-evidence/session-navigation') if os.environ.get('CI')=='true' else Path(tempfile.mkdtemp(prefix='session-navigation-')));E.mkdir(parents=True,exist_ok=True)
 checks=check()
 pbx=(ROOT/'src/ios/Minis.xcodeproj/project.pbxproj').read_text()
 for x in ['DCA612010001AB1200000001 /* SessionNavigationRecovery.swift in Sources */ =','DCA612010001AB1200000002 /* SessionNavigationRecovery.swift */ =','DCA612010001AB1200000002 /* SessionNavigationRecovery.swift */,','DCA612010001AB1200000001 /* SessionNavigationRecovery.swift in Sources */,']:assert pbx.count(x)==1,x
 mutations=[('path-is-not-root','return rootAppearanceReady && navigation.topViewController === root && navigation.transitionCoordinator == nil','return navigation.topViewController === root'),('unlimited-recovery','pending?.recovered == false','true'),('stale-pop','guard link.epoch == epoch else','guard true else'),('background-push','UIApplication.shared.applicationState != .background','true'),('old-cancel-new','self.intent.pending?.serial == watchedSerial','true'),('fake-appearance','if systemPop, appearanceEvent','if systemPop')]
 negatives=[]
 for name,old,new in mutations:
  assert old in source;rejected=False
  try:check(source.replace(old,new))
  except AssertionError:rejected=True
  assert rejected,name;negatives.append({'name':name,'source_rejected':True,'native_executed':False})
 text=fixture();(E/'driver.swift').write_text(text);(E/'ui.swift').write_text(ui_fixture())
 r={'source_checks':checks,'source_mutants':negatives,'production_sha256':{n:hashlib.sha256((ROOT/n).read_bytes()).hexdigest() for n in [N,C,'src/ios/iOS15Compat.swift','src/ios/Minis.xcodeproj/project.pbxproj']},'native_runs':[],'UIKit_typecheck':'NOT_RUN','native_UI_runtime':False,'device':False}
 required=a.require_native or os.environ.get('V64R_REQUIRE_SWIFT')=='1';cc=shutil.which('swiftc')
 if not cc or platform.system()!='Darwin':
  r.update(native_status='NOT_RUN: Apple Swift/UIKit unavailable',exit=2 if required else 0)
  (E/'RESULT.json').write_text(json.dumps(r,indent=2));print(json.dumps(r));return r['exit']
 for name,body,valid in [('production',text,True),('skip-transition',text.replace('if let transition = nav.transitionCoordinator { watch(transition); return }','// transition wait removed'),False),('reuse-link-epoch',text.replace('let epoch = link.epoch &+ 1','let epoch = link.epoch'),False),('fake-appearance',text.replace('if systemPop, appearanceEvent','if systemPop'),False)]:
  path=E/(name+'.swift');path.write_text(body);exe=E/name
  compiled=run([cc,'-swift-version','5','-parse-as-library',str(path),'-o',str(exe)],E/(name+'-compile.log'))
  executed=run([str(exe)],E/(name+'-runtime.log'),40) if compiled==0 else None
  r['native_runs'].append({'name':name,'compile_exit':compiled,'runtime_exit':executed})
  (E/'RESULT.json').write_text(json.dumps(r,indent=2))
  if not (compiled==0 and (executed==0 if valid else executed not in (None,0,124))):
   for kind in ['compile','runtime']:
    log=E/(name+'-'+kind+'.log')
    if log.exists(): print('--- '+str(log)+' ---\n'+log.read_text()[-16000:],flush=True)
   raise AssertionError((name,compiled,executed))
  if valid:assert 'SESSION_NAVIGATION_NATIVE_PASS' in (E/(name+'-runtime.log')).read_text()
 xcrun=shutil.which('xcrun');assert xcrun
 sdk=subprocess.check_output([xcrun,'--sdk','iphoneos','--show-sdk-path'],text=True).strip()
 cmd=[cc,'-swift-version','5','-typecheck','-target','arm64-apple-ios15.5','-sdk',sdk,str(E/'ui.swift')]
 code=run(cmd,E/'ui-typecheck.log',240)
 r['UIKit_typecheck']={'exit':code,'sdk':sdk,'deployment':'iOS15.5','device_runtime':False};r['native_status']='PASS' if code==0 else 'FAIL';r['exit']=code
 (E/'RESULT.json').write_text(json.dumps(r,indent=2))
 if code != 0: print('--- UIKit typecheck ---\n'+(E/'ui-typecheck.log').read_text()[-16000:],flush=True)
 assert code==0
 print(json.dumps(r));return 0
if __name__=='__main__':raise SystemExit(main())
