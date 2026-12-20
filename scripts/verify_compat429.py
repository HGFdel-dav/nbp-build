#!/usr/bin/env python3
"""Pin the last working terminal and signed entitlements for the iOS 15 compatibility build.
The original deep signature, app source entitlement and IPA checks still run separately.
"""
import hashlib,json,plistlib,subprocess,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
ISH='e6521d9cfe9cd48f19917fc3b23aea622ba358b4'
PINS={
 'src/ios/Minis.entitlements':'ec4723667f44d8eb82b6942f2b8d001259ddceb0e40492de380916f5d23dcedd',
 'src/ios/Views/Rootfs/RootfsManagementView.swift':'7b31364aa7a41b880bdfa5832cd3ade5f1307d7b0614775eee97533350efcd96',
 'src/ios/iSH/ISHKernel.h':'e56a25708c76e9ea0dda1ab821ce78063c4d2ca3eaa2abb6483c90a05144bbf6',
 'src/ios/iSH/ISHKernel.m':'071cf04ac5e604e698ce7c469e00d795275dd362598d1dd189991f37686b0c0f',
 'deps/build_ish.sh':'87f5fbd2b20bd3dd766e3d98a4381ca999f0deef90c20a98193df84235bc93c1'}

def need(ok,reason):
    if not ok: raise ValueError(reason)

def check_permissions(actual):
    baseline=plistlib.loads((ROOT/'src/ios/Minis.entitlements').read_bytes())
    need('dynamic-codesigning' not in actual, 'unexpected runtime signing permission')
    need(actual==baseline,'signed application permissions differ from build 427')

def check_app_identity(info):
    # Current candidate only; historical engine/permissions pins stay intact.
    build = info.get('MinisBuildNumber')
    need(info.get('CFBundleIdentifier')=='com.openminis.app'
         and type(build) in (int,str) and str(build)=='436','wrong app or build')

def main():
    need(len(sys.argv) in (1,2),'usage: verify_compat429.py [signed app]')
    for name,expected in PINS.items():
        need(hashlib.sha256((ROOT/name).read_bytes()).hexdigest()==expected,name+' differs from 427')
    for name in ['src/ios/iSH/ISHAcceleration.inc','src/ios/iSH/ISHAccelerationPolicy.h',
                 'deps/acceleration-lock.json','deps/patches/ish-runtime-startup.patch']:
        need(not (ROOT/name).exists(),name+' must not be present')
    need(subprocess.check_output(['git','rev-parse','HEAD'],cwd=ROOT/'deps/ish',text=True).strip()==ISH,'unexpected iSH checkout')
    check_permissions(plistlib.loads((ROOT/'src/ios/Minis.entitlements').read_bytes()))
    evidence={'baseline':427,'engine':ISH,'source':'PASS','signed_app':'NOT_RUN','device':'NOT_RUN'}
    if len(sys.argv)==2:
        app=Path(sys.argv[1]);info=plistlib.loads((app/'Info.plist').read_bytes())
        check_app_identity(info)
        parsed=plistlib.loads(subprocess.check_output(['codesign','-d','--entitlements',':-',str(app)]))
        check_permissions(parsed);evidence['signed_app']='PASS_EXACT_427_PERMISSIONS'
    print(json.dumps(evidence,sort_keys=True))
if __name__=='__main__':main()
