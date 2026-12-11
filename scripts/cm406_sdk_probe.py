"""Prove the externally selected Codemagic SDK with its metadata and actual Apple headers.

xcrun --show-sdk-version asks Xcode's installed SDK registry. Our verified
15.5 tree lives outside of Xcode. Do not infer its version from that registry,
from its pathname, from the deployment target alone, or from a simulated SDK.
"""
import os
from pathlib import Path
import platform
import plistlib
import subprocess

SOURCE = '''#include <Availability.h>
#include <TargetConditionals.h>
#if !defined(__APPLE__) || !defined(__arm64__) || !TARGET_OS_IOS || TARGET_OS_SIMULATOR || TARGET_OS_MACCATALYST
#error Expected an arm64 Apple iOS device target
#endif
#if !defined(__IPHONE_15_5) || __IPHONE_15_5 != 150500 || __IPHONE_OS_VERSION_MAX_ALLOWED != __IPHONE_15_5
#error Expected real iPhoneOS 15.5 availability headers
#endif
#if __ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__ != 150500
#error Unexpected deployment target
#endif
'''


def verify(value):
    if platform.system() != 'Darwin' or not value or not os.path.isabs(value):
        raise ValueError('A fixed Apple device SDK is required on the macOS builder')
    root = Path(value).resolve(strict=True)
    selected = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
    if not os.path.isabs(selected):
        raise ValueError('Xcode iPhoneOS SDK registry did not select an absolute SDK')
    selected_root = Path(selected).resolve(strict=True)
    with (selected_root / 'SDKSettings.plist').open('rb') as f:
        selected_meta = plistlib.load(f)
    if (not str(selected_meta.get('CanonicalName', '')).startswith('iphoneos')
            or selected_meta.get('DefaultProperties', {}).get('PLATFORM_NAME') != 'iphoneos'):
        raise ValueError('Xcode registry did not select a device iPhoneOS SDK')
    # The registry SDK and the separately pinned 15.5 sysroot are intentionally
    # different paths. The workflow pins the latter by immutable source revision;
    # this probe compiles its actual Apple headers explicitly below.
    with (root / 'SDKSettings.plist').open('rb') as f:
        meta = plistlib.load(f)
    if (meta.get('CanonicalName'), meta.get('Version'), meta.get('DefaultProperties', {}).get('PLATFORM_NAME')) != ('iphoneos15.5', '15.5', 'iphoneos'):
        raise ValueError('Unexpected fixed device SDK metadata')
    # Same shim, toolchain and sysroot as native clients. No linking or running device code.
    subprocess.run(['xcrun', '--sdk', 'iphoneos', 'clang', '-target', 'arm64-apple-ios15.5',
                    '-isysroot', str(root), '-x', 'c', '-fsyntax-only', '-'],
                   input=SOURCE, text=True, check=True)
    return meta['Version']


if __name__ == '__main__':
    print('Verified fixed device SDK (metadata, selected root and compiled headers):',
          verify(os.environ.get('MINIS_IOS_SDK')), flush=True)
