"""The iOS 15.5 WebKit flavor is checked both before signing and after unzip."""
from pathlib import Path
import plistlib


def check_layout(app):
    app = Path(app)
    share = app / 'PlugIns' / 'MinisShare.appex'
    # Match the actual verified iOS 15.5 package, after its existing version-based strip.
    extensions = {p.relative_to(app).as_posix() for p in app.rglob('*.appex')}
    if extensions != {'PlugIns/MinisShare.appex'} or share.is_symlink():
        raise ValueError('test build must contain only the original compatible Share extension')
    info = plistlib.loads((share/'Info.plist').read_bytes())
    if info.get('CFBundleIdentifier') != 'com.openminis.app.ShareExtension':
        raise ValueError('wrong Share extension identity')
    forbidden = {'xul','geckoview.framework','browserautomation','omni.ja','libmozglue.dylib','geckohelper.appex'}
    for p in app.rglob('*'):
        if p.name.casefold() in forbidden:
            raise ValueError('alternative engine or automation extension in system-browser build')
    return share
