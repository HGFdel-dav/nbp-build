"""Bind the effective Minis Release settings to the registered device SDK."""
from pathlib import Path
import json,sys,os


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
    if not (root.is_dir() and actual.is_absolute() and actual.resolve(strict=True)==root and s.get('SDK_NAME')=='iphoneos15.5' and s.get('SDK_VERSION') in ('15.5','15.5.0') and s.get('PLATFORM_NAME')=='iphoneos' and s.get('CONFIGURATION')=='Release' and s.get('IPHONEOS_DEPLOYMENT_TARGET')=='15.5'):
        raise ValueError('Minis effective SDK mismatch: name=%s version=%s root=%s'%(s.get('SDK_NAME'),s.get('SDK_VERSION'),actual.name))
    print('PASS Minis Release effective device SDK 15.5; final linked binary checked separately')

if __name__=='__main__':verify(json.load(sys.stdin),os.environ['MINIS_IOS_SDK'])
