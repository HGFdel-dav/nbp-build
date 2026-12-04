"""Explicit Gecko compatibility flavor. Never weakens the default WK verifier.
Called before signing and after unzip. These are layout/declaration checks, not
proof that iOS enforces the desired live sandbox or that a page can load.
"""
from pathlib import Path
import os,plistlib,json
HELPER_ID='com.openminis.app.GeckoHelper'
POLICY='explicit legacy-extension-v1; restricted not applied; actual boundary unverified'
EXPECTED_HELPER={'application-identifier':HELPER_ID,'com.apple.private.security.container-required':HELPER_ID}
def enabled():
 value=os.environ.get('MINIS_GECKO_COMPAT_BUILD','0')
 if value not in ['0','1']:raise ValueError('unknown browser flavor flag')
 return value=='1'
def need(ok,message):
 if not ok:raise ValueError(message)
def helper_path(app):return Path(app)/'PlugIns/Reynard Helper.appex'
def check_layout(app):
 app=Path(app);share=app/'PlugIns/MinisShare.appex';helper=helper_path(app)
 extensions={p.relative_to(app).as_posix() for p in app.rglob('*.appex')}
 need(extensions=={'PlugIns/MinisShare.appex','PlugIns/Reynard Helper.appex'},'unexpected/missing extension set in Gecko flavor')
 for p in [share,helper]:need(p.is_dir() and not p.is_symlink(),'unsafe extension path')
 need(plistlib.loads((share/'Info.plist').read_bytes()).get('CFBundleIdentifier')=='com.openminis.app.ShareExtension','wrong share extension')
 info=plistlib.loads((helper/'Info.plist').read_bytes());need(info.get('CFBundleIdentifier')==HELPER_ID,'wrong helper identity')
 need(info.get('MinimumOSVersion')=='15.5' and info.get('MGBContentIsolationPolicy')=='legacy-extension-v1','wrong helper deployment/policy')
 ext=info.get('NSExtension',{})
 for k,v in {'NSExtensionPointIdentifier':'com.apple.ar.viewer','NSExtensionContextClass':'MGBChildContext','NSExtensionContextHostClass':'MGBHostContext','NSExtensionPrincipalClass':'MGBGeckoHelperMain'}.items():need(ext.get(k)==v,'wrong helper '+k)
 required=['Frameworks/GeckoView.framework/GeckoView','Frameworks/XUL','Frameworks/libmozglue.dylib','Frameworks/GeckoView.framework/Frameworks/omni.ja','Frameworks/GeckoView.framework/Frameworks/application.ini','Frameworks/GeckoView.framework/Frameworks/default-theme/manifest.json','BrowserAutomation/manifest.json']
 for n in required:need((app/n).is_file() and not (app/n).is_symlink(),'missing engine resource '+n)
 manifest=json.loads((app/'BrowserAutomation/manifest.json').read_text());need(manifest.get('manifest_version')==2,'unsupported automation manifest')
 # No copied user profiles/logins/cookies in product payload.
 for p in app.rglob('*'):
  need(p.name not in ['cookies.sqlite','logins.json','key4.db','Profile'],'user data in browser package')
 return share

def validate_helper_entitlements(actual,source):
 need(actual==source==EXPECTED_HELPER,'helper signature must be exact independent-container declaration; no group/platform/no-sandbox')

def verify_engine_receipt():
 p=Path('deps/GeckoBrowser/Engine/PROVENANCE.json');r=json.loads(p.read_text());a=r['source_receipt']['adaptations']
 need(r['SDK']=='26.0' and r['build_executed'] is True,'engine not genuinely built with reviewed SDK')
 need(a['sandbox_policy']==POLICY and a['configured_sdk_floor_port']=='none','engine policy/SDK receipt differs')
 return {'isolation_policy':'legacy-extension-v1','extra_restricted_applied':False,'effective_boundary_device_validated':False}
