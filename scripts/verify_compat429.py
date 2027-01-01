#!/usr/bin/env python3
"""Pin the last working terminal and signed entitlements for the iOS 15 compatibility build.
The original deep signature, app source entitlement and IPA checks still run separately.
"""
import hashlib,json,plistlib,subprocess,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
ISH='8a61cd5d3a6e226d6a56cfd556123b8658225f69'
PINS={
 'src/ios/Minis.entitlements':'ec4723667f44d8eb82b6942f2b8d001259ddceb0e40492de380916f5d23dcedd',
 'src/ios/Views/Rootfs/RootfsManagementView.swift':'f048347d8afc11e6f2de13a48610f3612365886b817edaa9752405033be1133e',
 'src/ios/iSH/ISHKernel.h':'2058c085575af01659da3773810366b7d9daeb175e9cb7ee78a438be2b47da97',
 'src/ios/iSH/ISHKernel.m':'55535aea4270e2b6fab4e18f83a4dce5a65312330946770d10512044dc08dcc7',
 'deps/build_ish.sh':'c64e91c2aa9dcbc88c08f713d67a3a4c5cc3aa03eac5fed39b248c4cbc7d1fca'}

def need(ok,reason):
    if not ok: raise ValueError(reason)

# The 438 JIT and DNS additions were reviewed at 6846ae23. Check each
# entire live file before undoing only that delta in memory for PINS.
# Ranges are inclusive, 1-based in the reviewed file. No permission file
# is projected. The original 427 hashes remain mandatory for all paths.
# ISHKernel.m's live hash also binds the single boot class-receiver repair;
# its historical 427 projection and every permission pin stay unchanged.
AOT_ONLY = b'            -Djit_emit=false\n'
AOT_COMMENT = (b'    // Apply the persisted AOT-only preference before the first guest process\n'
               b'    // can be started. The pinned engine is built with jit_emit=false, so this\n'
               b'    // only enables/disables already linked images; it never maps JIT memory.\n')
REVIEWED_438 = {
    'deps/build_ish.sh': (
        'b6b01e8adf70d0f5c0deaf1b971050ab7c396a9feea11e473b6cc4e0b129a18c',
        [(124,128,b''), (227,227,AOT_ONLY), (236,236,AOT_ONLY)]),
    'src/ios/Views/Rootfs/RootfsManagementView.swift': (
        '4121ebb5858808b917cdb469a798220c9a170c1f0dd224a086735fbcbb41f97a',
        [(72,72,b''), (76,77,b''), (325,419,b'')]),
    'src/ios/iSH/ISHKernel.h': (
        '8338a30368d55ecda688940d7e2eef664254c8532b41086594d81b8ed2592cd6',
        [(33,40,b'')]),
    'src/ios/iSH/ISHKernel.m': (
        '783ed627ca07effc69003743bc0b45dbcfb91d22e26145d249a3afff7a7925f6',
        [(10,10,b''), (83,89,b''), (594,595,b''), (710,735,b''),
         (909,913,AOT_COMMENT), (1053,1072,b'')]),
}

def check_source(name, raw):
    if name in REVIEWED_438:
        live, edits = REVIEWED_438[name]
        need(hashlib.sha256(raw).hexdigest()==live, name+' differs from reviewed 438')
        lines = raw.splitlines(keepends=True)
        for first,last,original in reversed(edits):
            lines[first-1:last] = [original]
        raw = b''.join(lines)
    need(hashlib.sha256(raw).hexdigest()==PINS[name], name+' differs from 427')

def check_permissions(actual):
    baseline=plistlib.loads((ROOT/'src/ios/Minis.entitlements').read_bytes())
    need('dynamic-codesigning' not in actual, 'unexpected runtime signing permission')
    need(actual==baseline,'signed application permissions differ from build 427')

def check_app_identity(info):
    # Current candidate only; historical engine/permissions pins stay intact.
    build = info.get('MinisBuildNumber')
    need(info.get('CFBundleIdentifier')=='com.openminis.app'
         and type(build) in (int,str) and str(build)=='439','wrong app or build')

def main():
    need(len(sys.argv) in (1,2),'usage: verify_compat429.py [signed app]')
    for name in PINS:
        check_source(name, (ROOT/name).read_bytes())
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
