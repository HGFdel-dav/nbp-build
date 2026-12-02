"""Compile the actual, SDK-gated parts of Minis' iOS15Compat in isolated UI probes."""
from pathlib import Path
import plistlib


def ios15_compat_args(ios: Path, temporary, sdk: str, *, navigation=False):
    # Mirror Minis' [sdk=iphoneos15.5] build setting. A 15.5 deployment
    # target alone does not mean swiftc imported the 15.5 SwiftUI module.
    settings = plistlib.loads((Path(sdk) / 'SDKSettings.plist').read_bytes())
    if (settings.get('CanonicalName'), settings.get('Version')) != ('iphoneos15.5', '15.5'):
        raise ValueError(f'Expected the fixed iPhoneOS 15.5 SDK, got {sdk}')

    source = (ios / 'iOS15Compat.swift').read_text(encoding='utf-8')

    def section(first, after):
        start, end = '// MARK: - ' + first + '\n', '// MARK: - ' + after + '\n'
        if source.count(start) != 1 or source.count(end) != 1:
            raise ValueError(f'Missing/ambiguous iOS15Compat section: {first}')
        a = source.index(start)
        return source[a:source.index(end, a + len(start))]

    # Do not import the unrelated chat collection/hosting-cell dependencies.
    # Copy whole production sections including their conditional compilation.
    parts = ['import SwiftUI\n', section('iPhoneOS 15.5 SDK spellings', 'AnyShape (iOS 16)')]
    if navigation:
        parts.append(section('NavigationPath (iOS 16)', 'NavigationSplitView (iOS 16)'))
    compat = Path(temporary) / 'ProductionIOS15Compat.swift'
    compat.write_text(''.join(parts), encoding='utf-8')
    return ['-D', 'OPENMINIS_IPHONEOS_15_5_SDK', str(compat)]
