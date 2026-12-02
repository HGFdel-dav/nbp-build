"""Job-private, disposable APFS copy of the selected Xcode; no host installs or sudo.
Use Xcode's *platform* SDK registry, then prove where xcodebuild resolves the SDK.
"""
import ctypes
import os
from pathlib import Path
import platform
import plistlib
import re
import subprocess
import sys
import tempfile
from cm406_tools import SDK_TREE, sdk_tree

REL = Path('Contents/Developer/Platforms/iPhoneOS.platform')
SDKDIR = REL/'Developer/SDKs'
NAME = 'iPhoneOS15.5.sdk'


def clone(src, dst):
    # APFS clone only. Never fall back to recursively copying gigabytes or touching /Applications.
    fn=ctypes.CDLL('/usr/lib/libSystem.B.dylib',use_errno=True).clonefile
    fn.argtypes=[ctypes.c_char_p,ctypes.c_char_p,ctypes.c_uint32];fn.restype=ctypes.c_int
    if fn(os.fsencode(src),os.fsencode(dst),0)!=0:
        n=ctypes.get_errno();raise OSError(n, 'private Xcode APFS clone unavailable')


def set_private_floor(original, private, stock_sdk_version):
    # R6 observed the 26.3/17C529 floor 26.2; that was not evidence for 17A400.
    # Caller verifies the exact stock compiler and its own SDK before cloning.
    # Accept only a blocking, well-formed stock floor no higher than that SDK.
    # Never change the host, SDKSettings, or remove the registry floor.
    for p in (original, private):
        if not p.is_file() or p.resolve(strict=True) != p:
            raise ValueError('unexpected iPhoneOS platform metadata path')
    before = original.read_bytes()
    if original.samefile(private) or private.read_bytes() != before:
        raise ValueError('platform metadata is not an independent clone')
    conf = plistlib.loads(before)
    floor = conf.get('MinimumSDKVersion') if isinstance(conf, dict) else None
    def version(value):
        if not isinstance(value, str) or not re.fullmatch(r'(?:0|[1-9][0-9]?)(?:\.(?:0|[1-9][0-9]?)){1,2}', value):
            raise ValueError('invalid stock iPhoneOS MinimumSDKVersion')
        parts = tuple(map(int, value.split('.')))
        return parts + (0,) * (3 - len(parts))
    if stock_sdk_version != '26.0' or not (version('15.5') < version(floor) <= version(stock_sdk_version)):
        raise ValueError('stock iPhoneOS MinimumSDKVersion is inconsistent with the verified toolchain')
    print('PRIVATE_REGISTRY_STOCK: Xcode=26.0.1/17A400 SDK=' + stock_sdk_version + ' MinimumSDKVersion=' + floor + ' -> private-only 15.5', flush=True)
    expected = dict(conf, MinimumSDKVersion='15.5')
    fmt = plistlib.FMT_BINARY if before.startswith(b'bplist00') else plistlib.FMT_XML
    with tempfile.NamedTemporaryFile(dir=private.parent, delete=False) as f:
        plistlib.dump(expected, f, fmt=fmt, sort_keys=False)
        os.fchmod(f.fileno(), private.stat().st_mode & 0o777)
    os.replace(f.name, private)
    if original.read_bytes() != before or plistlib.loads(private.read_bytes()) != expected:
        raise ValueError('unexpected platform metadata readback')


def setup(work, sdk, env):
    raw_work = Path(work); work = raw_work.resolve(strict=True)
    sdk = Path(sdk).resolve(strict=True)
    fixed = Path(env['HOME']).resolve(strict=True)/'Library/Caches/OpenMinisCI/sdk155'/SDK_TREE/NAME
    if (platform.system() != 'Darwin' or not raw_work.is_absolute() or raw_work.is_symlink()
            or work != Path(env['RUNNER_TEMP']).resolve(strict=True)
            or work.parent != Path(tempfile.gettempdir()).resolve(strict=True)
            or not work.name.startswith('openminis406-') or not work.is_dir()
            or work.stat().st_uid != os.getuid() or work.stat().st_mode & 0o077
            or sdk != fixed or not sdk.is_dir()):
        raise ValueError('unverified job root or fixed SDK')
    def read(args,e):return subprocess.check_output(args,env=e,text=True).strip()
    xc='/usr/bin/xcodebuild'
    if read([xc,'-version'],env).splitlines()!=['Xcode 26.0.1','Build version 17A400']:
        raise ValueError('wrong original Xcode toolchain')
    stock_sdk_version=read(['/usr/bin/xcrun','--sdk','iphoneos','--show-sdk-version'],env)
    if stock_sdk_version!='26.0':raise ValueError('wrong stock device SDK for Xcode 26.0.1')
    platform_path=Path(read(['/usr/bin/xcrun','--sdk','iphoneos','--show-sdk-platform-path'],env)).resolve(strict=True)
    app=platform_path.parents[3]; dest=work/'Xcode.app'
    if app/REL!=platform_path or app.suffix!='.app' or os.path.lexists(dest) or work.is_relative_to(app) or app.is_relative_to(work) or sdk.is_relative_to(work):raise ValueError('unexpected Xcode bundle or occupied destination')
    clone(app,dest)
    collection=dest/SDKDIR
    if not collection.is_dir() or collection.resolve(strict=True)!=collection:raise ValueError('SDK registry is not private to the clone')
    target=collection/NAME
    if os.path.lexists(target):raise FileExistsError('private SDK destination is occupied')
    clone(sdk,target)  # physical, not a symlink back into the user's cache
    if target.resolve(strict=True)!=target or target.samefile(sdk) or sdk_tree(target).hex()!=SDK_TREE:
        raise ValueError('private device SDK does not match the pinned tree')
    # Only this known Git tree (no symlinks), not an arbitrary SDK of the same name.
    set_private_floor(platform_path/'Info.plist',dest/REL/'Info.plist',stock_sdk_version)
    e=dict(env,DEVELOPER_DIR=str(dest/'Contents/Developer'),MINIS_IOS_SDK=str(target)); xc='/usr/bin/xcodebuild'
    if read([xc,'-version'],e).splitlines()!=['Xcode 26.0.1','Build version 17A400']:raise ValueError('wrong cloned Xcode toolchain')
    for selector in ('iphoneos15.5',str(target)):
        arg=[xc,'-version','-sdk',selector];path=Path(read([*arg,'Path'],e))
        if not path.is_absolute() or path.resolve(strict=True)!=target or read([*arg,'SDKVersion'],e)!='15.5':raise ValueError('xcodebuild did not select the verified 15.5 tree')
    subprocess.run([sys.executable, str(Path(__file__).with_name('cm406_sdk_probe.py'))],env=e,check=True)
    print('PRIVATE_XCODE_FIXED_SDK_OK: Xcode 26.0.1 resolves the pinned iPhoneOS 15.5 tree',flush=True)

if __name__=='__main__':setup(sys.argv[1],sys.argv[2],os.environ)
