"""App policy: verified stock SDK 26.0 + iOS 15.5 deployment (R14 build baseline).
The separate 15.5 SDK remains for old-system/native regression checks only.
"""
from pathlib import Path
import json,sys,os,plistlib,subprocess

APP_SDK='26.0'
APP_SDK_NAME='iphoneos26.0'

def stock_overrides(env):
    # Absolute xcrun bypasses the 15.5 regression shim in PATH.
    def read(args):return subprocess.check_output(args,env=env,text=True).strip()
    if read(['/usr/bin/xcodebuild','-version']).splitlines()!=['Xcode 26.0.1','Build version 17A400']:
        raise ValueError('unexpected App Xcode; no SDK fallback')
    sdk=Path(read(['/usr/bin/xcrun','--sdk','iphoneos','--show-sdk-path']))
    plat=Path(read(['/usr/bin/xcrun','--sdk','iphoneos','--show-sdk-platform-path']))
    if not sdk.is_absolute() or not plat.is_absolute():raise ValueError('stock SDK paths must be absolute')
    sdk=sdk.resolve(strict=True);plat=plat.resolve(strict=True)
    if read(['/usr/bin/xcrun','--sdk','iphoneos','--show-sdk-version'])!=APP_SDK:
        raise ValueError('unexpected stock App SDK version')
    if sdk.parent!=plat/'Developer/SDKs' or plat.name!='iPhoneOS.platform' or plat.parent.name!='Platforms':
        raise ValueError('App SDK outside the selected device platform')
    with (sdk/'SDKSettings.plist').open('rb') as f:meta=plistlib.load(f)
    if meta.get('Version')!=APP_SDK or meta.get('CanonicalName')!=APP_SDK_NAME:
        raise ValueError('stock App SDK metadata mismatch')
    print('APP_BUILD_POLICY: stock iPhoneOS26.0 SDK; minimum iOS15.5; native regression SDK separate')
    return {'DEVELOPER_DIR':str(plat.parent.parent),'MINIS_IOS_SDK':str(sdk)}

def verify_main_build(build):
    if build.get('platform')!=2 or build.get('minOS')!='15.5.0' or build.get('SDK')!='26.0.0':
        raise ValueError('main binary differs from approved SDK26.0/minOS15.5 policy')


def commands(body):
    flag='-sdk "$MINIS_IOS_SDK"'; tail=' build 2>&1 | tee build-v64r.log'
    if body.count(flag)!=1 or body.count('xcodebuild ')!=1 or not body.rstrip().endswith(tail):
        raise ValueError('unrecognized formal Release recipe')
    common=body.rstrip()[:-len(tail)].replace(flag,flag+' SDKROOT="$MINIS_IOS_SDK"')
    return common+' -showBuildSettings -json | python3 scripts/cm406_effective_sdk.py',common+tail


def verify(rows, sdk):
    targets=[r['buildSettings'] for r in rows if r.get('target')=='Minis'];
    if len(targets)!=1:raise ValueError('missing or ambiguous Minis target')
    s=targets[0]; root=Path(sdk).resolve(strict=True); actual=Path(s.get('SDKROOT',''))
    if not (root.is_dir() and actual.is_absolute() and actual.resolve(strict=True)==root and s.get('SDK_NAME')==APP_SDK_NAME and s.get('SDK_VERSION') in (APP_SDK,APP_SDK+'.0') and s.get('PLATFORM_NAME')=='iphoneos' and s.get('CONFIGURATION')=='Release' and s.get('IPHONEOS_DEPLOYMENT_TARGET')=='15.5'):
        raise ValueError('Minis effective SDK mismatch: name=%s version=%s root=%s'%(s.get('SDK_NAME'),s.get('SDK_VERSION'),actual.name))
    print('PASS Minis Release effective stock SDK26.0 and minOS15.5; final linked binary checked separately')

if __name__=='__main__':verify(json.load(sys.stdin),os.environ['MINIS_IOS_SDK'])
