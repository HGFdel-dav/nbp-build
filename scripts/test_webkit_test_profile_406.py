#!/usr/bin/env python3
"""Local wiring/fixture checks. Native mode also executes the actual window policy. No websites/accounts."""
import argparse,json,plistlib,shutil,subprocess,tempfile
from pathlib import Path
from webkit_ipa_profile_406 import check_layout
from gecko_compat_ipa_profile import enabled as gecko_enabled
ROOT=Path(__file__).resolve().parents[1]; JS=ROOT/'src/ios/Agent/BrowserUse'

def need(check,description):
    if not check: raise ValueError(description)

def part(s,a,b):return s[s.index(a):s.index(b,s.index(a))]

def verify_browser_workflow(wf,gecko):
    if not gecko:
        # Retain the RE recipe for later, but never execute it in a WK release.
        start = wf.find('      - name: Prepare pinned Gecko engine and register project')
        active = wf
        if start >= 0:
            end = wf.find('      - name:', start + 1)
            end = len(wf) if end < 0 else end
            retained = wf[start:end]
            need("if: env.APP_MODE == 'build' && env.MINIS_GECKO_COMPAT_BUILD == '1'" in retained,
                 'retained Gecko preparation must be flavor-gated')
            need("MINIS_GECKO_COMPAT_BUILD: '0'" in wf, 'WK workflow flavor is not disabled')
            active = wf[:start] + wf[end:]
        for forbidden in ('prepare_gecko_engine','verify_gecko_engine','integrate_gecko_project','MINIS_GECKO_CI_BUILD_APPROVED','test_gecko_browser'):
            need(forbidden not in active,forbidden+' in active WK-only build steps')
        return
    # Gecko needs real engine preparation, not just framework/header declarations.
    for command in ('python3 scripts/prepare_gecko_engine.py --build',
                    'python3 scripts/prepare_gecko_browser.py --project-only',
                    'python3 scripts/verify_gecko_engine.py'):
        need(wf.count(command)==1,'missing/duplicate compatible build stage: '+command)
    ordered=('name: Build native libraries','name: Prepare pinned Gecko engine and register project',
             'python3 scripts/prepare_gecko_engine.py --build',
             'python3 scripts/prepare_gecko_browser.py --project-only',
             'python3 scripts/verify_gecko_engine.py','name: Build fixed v64 repair source')
    need(all(wf.find(a)>=0 and wf.find(a)<wf.find(b) for a,b in zip(ordered,ordered[1:])),
         'Gecko engine/project must be prepared before App compilation')
    need("MINIS_GECKO_CI_BUILD_APPROVED: '1'" in wf and 'MINIS_GECKO_COMPAT_APPROVAL: build:${{ github.sha }}' in wf,
         'compatible engine lacks explicit build approval')

def verify():
    pool=(JS/'BrowserTabPool.swift').read_text();man=(JS/'BrowserUseManager.swift').read_text();ui=(JS/'BrowserSheetView.swift').read_text()
    proj=(ROOT/'src/ios/Minis.xcodeproj/project.pbxproj').read_text();wf=(ROOT/'.github/workflows/openminis-app.yml').read_text()
    if gecko_enabled():
        for present in ('GeckoView','Reynard Helper','MGBSystemContext.m','MGBGeckoBridge.mm','MGBGPUActivity.m','MGBIsolationPolicy.m','GeckoPromptCoordinator.swift'):
            need(present in proj,present+' missing from compatible project')
    else:
        for forbidden in ('Gecko','Reynard','Stage Gecko engine','BrowserAutomation','Frameworks/XUL'):need(forbidden not in proj,forbidden+' in active project')
    for present in ('BrowserUseManager.swift in Sources','BrowserSheetView.swift in Sources','BrowserTabPool.swift in Sources','SessionNavigationRecovery.swift in Sources','ProviderInstanceDetailView.swift in Sources','MiniSightInAppRuntime.swift in Sources'):need(present in proj,present)
    verify_browser_workflow(wf,gecko_enabled())
    if gecko_enabled():
        modulemap=(ROOT/'deps/GeckoBrowser/Generated/Config/GeckoView.modulemap').read_text()
        imports=(ROOT/'deps/GeckoBrowser/Generated/Config/GeckoEngineImports.h').read_text()
        browser_builder=(ROOT/'scripts/prepare_gecko_engine.py').read_text()
        project_builder=(ROOT/'scripts/integrate_gecko_project.rb').read_text()
        for header in ('GeckoViewSwiftSupport.h','IOSBootstrap.h'):
            need(f'header "{header}"' in modulemap, f'{header} missing from Gecko modulemap')
            need(f'#import "{header}"' in imports, f'{header} import must resolve through framework header search paths')
            need(f"'widget/uikit/{header}'" in browser_builder or f"'toolkit/xre/{header}'" in browser_builder,
                 f'{header} must be staged from the exact patched Gecko source')
            need(f"{header}" in project_builder, f'{header} must be registered in the GeckoView framework target')
        need('module * { export * }' not in modulemap, 'inferred Gecko submodules require an umbrella header')
        driver=(ROOT/'scripts/cm406_driver.py').read_text()
        need("'scripts/prepare_gecko_engine.py','--build'" in driver, 'approved Gecko engine build is missing from CM406 driver')
        need("'scripts/prepare_gecko_browser.py','--project-only'" in driver, 'Gecko Xcode framework registration is missing from CM406 driver')
    for present in ('Prepare fixed iOS 15.5 SDK for source gate','-sdk "$APP_IOS_SDK"','SDKROOT="$APP_IOS_SDK"','scripts/cm406_effective_sdk.py','xcode-version: \'26.0.1\'','test_webkit_test_profile_406.py --require-swift','ci_verify_lyrics_ipa.py','test_session_navigation_20261201.py','test_quota_detail_repair_20261117.py','test -f scripts/app-release-validation-only.json'):need(present in wf,present)
    a=json.loads((ROOT/'scripts/app-release.json').read_text());v=json.loads((ROOT/'scripts/app-release-validation-only.json').read_text());need(a['build']==v['build'] and a['build']>=406 and v['publication_allowed'] is False,'test version')
    op=part(pool,'private func openWithConfiguration','    #if MINIS_GECKO_BROWSER');dl=part(man,'createWebViewWith configuration:', 'nonisolated func webViewDidClose');cl=part(pool,'func closeWebView','/// List all open tabs');wire=part(pool,'manager.newWindowHandler =','manager.closeHandler =')
    for tag in ('=== opener','requestSlot(for: self)','tab.openerLife = source.windowLife','tabOwner[nextId] = owner','configuration: configuration','if selectedTabId == source.id','return manager.webView','Self.agentTabQuota','windowNotice ='):need(tag in op,tag)
    need('loadURL(' not in op and 'load(' not in dl and 'navigationAction.request' not in dl,'replay into another tab');need('webView === self.webView' in dl and 'newWindowHandler?(configuration)' in dl and 'from: manager' in wire,'entry and exact source')
    need('webView === webView && $0.openerLife != nil' in cl and 'selection(afterClosing: closedWindow' in cl,'close live child');need('where !protected.contains(tab.windowLife)' in pool and pool.count('!protected.contains(tab.windowLife)')==3,'registry, timer, memory pressure')
    need('scenePhase == .active && !isAgentBusy' in ui and 'visible: false' in ui and 'BrowserConnectLocationHint(manager: manager)' in ui,'foreground user only');need('didCommit navigation:' in man and 'Self.isConnectLocation(webView.url)' in man and man.count('failure.code != NSURLErrorCancelled')==2,'real page evidence and cancellation')
    need('tab.openerLife != nil { allURLs.removeValue' in pool and pool.count('tab.openerLife == nil && !url.isEmpty')==4,'no popup saved for replay')
    need('pool.newHumanTab()' in ui and 'createTab(url: url, owner: nil, forAutomation: false)' in pool and 'inUse: forAutomation' in pool and 'createTab(url: url, owner: owner, forAutomation: true)' in pool,'manual creation must not lock the sheet as an agent')
    return part(pool,'enum BrowserHumanWindowPolicy','private let logger ='),part(man,'    private static func isConnectLocation','    @Published var isLoading')

def package_cases():
    with tempfile.TemporaryDirectory() as tmp:
        r=Path(tmp)/'Minis.app'; share=r/'PlugIns/MinisShare.appex';share.mkdir(parents=True);(share/'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':'com.openminis.app.ShareExtension'}));need(check_layout(r)==share,'valid original share')
        for name in ('PlugIns/Unknown.appex','Frameworks/XUL','Frameworks/GeckoView.framework','BrowserAutomation','omni.ja'):
            p=r/name;p.parent.mkdir(parents=True,exist_ok=True);p.touch()
            try:check_layout(r)
            except ValueError:pass
            else:raise AssertionError('leak accepted: '+name)
            p.unlink()
        (share/'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier':'example.invalid'}))
        try:check_layout(r)
        except ValueError:pass
        else:raise AssertionError('wrong original identity accepted')

def main():
    ap=argparse.ArgumentParser();ap.add_argument('--require-swift',action='store_true');req=ap.parse_args().require_swift
    policy,location=verify();package_cases();print('PASS source wiring, validation-only profile, positive/negative synthetic package layouts; not an IPA',flush=True)
    cc=shutil.which('swiftc')
    if not cc:
        if req:raise SystemExit('native Swift required but unavailable')
        print('SKIP: no host Swift compiler (not iOS or live OAuth verification)');return
    with tempfile.TemporaryDirectory() as tmp:
        tmp=Path(tmp);file=tmp/'main.swift';cases=(ROOT/'scripts/fixtures/webkit_window_cases_406.swift').read_text();file.write_text('import Foundation\n'+policy+'\nenum Location {\n'+location.replace('private static','static',1)+'}\n'+cases)
        subprocess.run([cc,'-swift-version','5',str(file),'-o',str(tmp/'cases')],check=True);subprocess.run([str(tmp/'cases')],check=True)
if __name__=='__main__':main()
