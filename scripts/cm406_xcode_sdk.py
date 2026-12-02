"""Job-private, disposable APFS copy of the selected Xcode; no host installs or sudo.
Use Xcode's *platform* SDK registry, then prove where xcodebuild resolves the SDK.
"""
import ctypes
import os
from pathlib import Path
import platform
import subprocess
import sys
from cm406_tools import SDK_TREE

REL = Path('Contents/Developer/Platforms/iPhoneOS.platform')
SDKDIR = REL/'Developer/SDKs'
NAME = 'iPhoneOS15.5.sdk'


def clone(src, dst):
    # APFS clone only. Never fall back to recursively copying gigabytes or touching /Applications.
    fn=ctypes.CDLL('/usr/lib/libSystem.B.dylib',use_errno=True).clonefile
    fn.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_uint32];fn.restype=ctypes.c_int
    if fn(os.fsencode(src),os.fsencode(dst),0)!=0:
        n=ctypes.get_errno();raise OSError(n, 'private Xcode APFS clone unavailable')


def setup(work, sdk, env):
    work=Path(work).resolve(strict=True);sdk=Path(sdk).resolve(strict=True)
    if platform.system()!='Darwin' or work!=Path(env['RUNNER_TEMP']).resolve(strict=True) or not work.is_dir() or sdk.name!=NAME or sdk.parent.name!=SDK_TREE:
        raise ValueError('unverified job root or fixed SDK')
    def read(args,e):return subprocess.check_output(args,env=e,text=True).strip()
    platform_path=Path(read(['/usr/bin/xcrun','--sdk','iphoneos','--show-sdk-platform-path'],env)).resolve(strict=True)
    app=platform_path.parents[3]; dest=work/'Xcode.app'
    if app/REL!=platform_path or app.suffix!='.app' or os.path.lexists(dest) or work.is_relative_to(app) or sdk.is_relative_to(dest):raise ValueError('unexpected Xcode bundle or occupied destination')
    clone(app,dest)
    collection=dest/SDKDIR
    if not collection.is_dir() or collection.resolve(strict=True)!=collection:raise ValueError('SDK registry is not private to the clone')
    link=collection/NAME;link.symlink_to(sdk,target_is_directory=True)  # atomic, never replace a registered SDK
    e=dict(env,DEVELOPER_DIR=str(dest/'Contents/Developer')); xc='/usr/bin/xcodebuild'
    if read([xc,'-version'],e).splitlines()!=['Xcode 26.3','Build version 17C529']:raise ValueError('wrong cloned Xcode toolchain')
    for selector in ('iphoneos15.5',str(link)):
        arg=[xc,'-version','-sdk',selector];path=Path(read([*arg,'Path'],e))
        if not path.is_absolute() or path.resolve(strict=True)!=sdk or read([*arg,'SDKVersion'],e)!='15.5':raise ValueError('xcodebuild did not select the verified 15.5 tree')
    print('PRIVATE_XCODE_FIXED_SDK_OK: Xcode 26.3 resolves the pinned iPhoneOS 15.5 tree',flush=True)

if __name__=='__main__':setup(sys.argv[1],sys.argv[2],os.environ)
