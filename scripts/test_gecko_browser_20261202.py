#!/usr/bin/env python3
"""Current App Gecko wiring/JS checks; never compiles iOS or starts the engine."""
from pathlib import Path
import argparse,ast,json,re,subprocess,sys
ROOT=Path(__file__).resolve().parents[1]
p=argparse.ArgumentParser(description=__doc__);p.add_argument('--source-only',action='store_true');a=p.parse_args()
G=ROOT/'src/ios/Agent/BrowserUse/Gecko';B=G.parent
read=lambda p:p.read_text()
entry=read(G/'MinisGeckoEntry.swift');app=read(ROOT/'src/ios/MinisApp.swift')
assert '#if !MINIS_GECKO_BROWSER\n@main\n#endif' in app
assert '@main' in entry and 'GeckoRuntime.main(' in entry and 'MinisApp.main()' in entry
assert 'UIApplicationMain(' not in entry and 'MINIS_GECKO_SWIFTUI_MAIN_V1' in entry
assert 'ReportJITStatusForChild(pid.int32Value, false, info)' in entry
manager=read(B/'BrowserUseManager.swift');actions=read(G/'GeckoBrowserActions.swift')
assert 'GeckoBrowserActions.execute(input, page: page, sessionID: sessionIdProvider?())' in manager
assert 'geckoLocalPreviewActive' in manager and 'manager.browserSurface' in read(B/'BrowserWebView.swift')
assert 'geckoPage?.canReuse == false' in manager
assert 'input.action != .navigate' in manager and 'navigate explicitly before another operation' in manager
for n in ['navigate','screenshot','click','type','getText','scroll','scrollAndCollect','getPageInfo','executeJS',
          'findElements','hover','getReadable','getBackbone','fetch','getCookies','setCookies','waitForDomStable']:
 assert '.'+n in actions,'missing tool action '+n
bridge=read(G/'GeckoAutomationBridge.swift')
for s in ['sender.session === session','sender.isTopLevel','sender.extensionID == Self.extensionID',
          'payload["document_id"] as? String == item.document','item.generation == generation',
          'onCancel:', 'action": "cancel"']:
 assert s in bridge,s
assert 'mountedSessionIdSnapshot' not in read(ROOT/'src/ios/NativeOffloads/BrowserUseOffloadBridge.swift').split('let sid =')[-1]
assert 'callerSessionId:callerSid' in read(ROOT/'src/ios/NativeOffloads/BrowserUseOffload.m')
assert 'Refusing silent fallback to another tab' in read(B/'BrowserTabPool.swift')
assert 'minisOffloadsPersistentDir(for: sessionID)' in actions and '.posixPermissions: 0o600' in actions
assert 'Raw values are only in the private file' in actions
manifest=json.loads(read(G/'Resources/BrowserAutomation/manifest.json'))
assert manifest['browser_specific_settings']['gecko']['id']=='browser-automation@openminis.local'
for n in ['content.js','background.js']:assert (G/'Resources/BrowserAutomation'/n).is_file()
engine=read(ROOT/'scripts/prepare_gecko_engine.py')
assert '9c70d5d48c866afc2e581d6b7ff6de98a1371d99' in engine
assert '--with-ios-sdk=' in engine and '--disable-jemalloc' in engine
assert 'dlsym(RTLD_DEFAULT, "MinisGeckoUIKitMain")' in engine
wf=read(ROOT/'.github/workflows/openminis-app.yml')
driver=read(ROOT/'scripts/cm406_driver.py')
assert "'scripts/prepare_gecko_engine.py','--build','--sdk',stock_sdk" in driver
assert "'scripts/prepare_gecko_browser.py','--project-only'" in driver
assert "'MINIS_GECKO_COMPAT_APPROVAL'" in driver
assert 'prepare_gecko_engine.py --build' not in wf  # manual-only Codemagic branch, no automatic Actions
assert '-sdk "$MINIS_IOS_SDK"' in wf and 'CODE_SIGNING_ALLOWED=NO' in wf
for n in ['prepare_gecko_engine.py','prepare_gecko_browser.py','verify_gecko_engine.py']:
 ast.parse(read(ROOT/'scripts'/n),filename=n)
release=json.loads(read(ROOT/'scripts/app-release.json'))
validation=json.loads(read(ROOT/'scripts/app-release-validation-only.json'))
assert release['build'] >= 396 and release['build'] == validation['build']
assert validation['publication_allowed'] is False
if not a.source_only:
 subprocess.run(['node',str(ROOT/'scripts/fixtures/gecko_bridge_tests_20261202.js')],check=True)
print(json.dumps({'status':'LOCAL_WIRING_CHECKED','ios_compile':False,'gecko_runtime':False,
                  'network_or_accounts':False,'AI_actions_wired':17,'release_allowed':False}))
