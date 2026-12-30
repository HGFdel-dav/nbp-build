#!/usr/bin/env python3
"""Static cross-layer audit of the existing minis-config permission master switch."""
from pathlib import Path
import hashlib
R=Path(__file__).resolve().parents[1];I=R/'src/ios'
store=I/'Shared/Config/MinisConfigPermissionStore.swift'
bridge=I/'NativeOffloads/ConfigOffloadBridge.swift'
objc=I/'NativeOffloads/ConfigOffload.m'
view=I/'Views/Settings/OffloadPermissionSettingsView.swift'
registry=I/'Shared/Config/ConfigRegistry+Builtins.swift'
s=store.read_text();b=bridge.read_text();m=objc.read_text();v=view.read_text();r=registry.read_text()
# Official OpenMinis iOS 1.16 commit 57175b9857124d18e942a7040641f81a3be67a12.
# Pin the independently verified source bytes; CI must not depend on a phone's review directory.
OFFICIAL_PERMISSION_SHA256='39a92638e63587be273eee63cfa0990804aa9dccb323e76da92892fa28a8fd1d'
checks={
 "permission store remains the exact 116 default-on persisted boolean":hashlib.sha256(store.read_bytes()).hexdigest()==OFFICIAL_PERMISSION_SHA256 and 'permissions.minisConfig.enabled' in s and 'didSet {' in s and 'UserDefaults.standard.set(enabled' in s and 'self.enabled = true' in s,
 "Settings toggle is the only visible user switch on the same store":'Toggle("Allow minis-config", isOn: $configGate.enabled)' in v and '@ObservedObject private var configGate = MinisConfigPermissionStore.shared' in v,
 "CLI disabled envelope is permission_denied with actionable user text":"\"error\": \"permission_denied\"" in b and "minis-config is disabled in Settings → Permissions." in b and 'You can enable it at [Settings → Permissions]' in b,
 "Objective-C list-topics and topic-help deny before bridge data calls":all(x in m for x in ['if (![ConfigOffloadBridge isEnabled])','[ConfigOffloadBridge disabledErrorEnvelope]','return EXIT_PERMISSION_DENIED;']) and m.count('[ConfigOffloadBridge isEnabled]')>=2,
 "read/write/audit bridge APIs fail closed when disabled":b.count('guard MinisConfigPermissionStore.shared.enabled else {') == 6 and all(x in b for x in ['private static func readFieldSync(path: String) -> NSDictionary','public static func writeFields(','public static func writeFieldsForDebug(','public static func auditList(','public static func auditGet(','public static func auditRevert(']),
 "the CLI maps permission_denied to exit 126":'if ([err isEqualToString:@\"permission_denied\"]) return EXIT_PERMISSION_DENIED;' in m and 'EXIT_PERMISSION_DENIED 126' in m,
 "the master switch is read-only via minis-config and cannot self-grant":'access: .readonly' in r and 'Master switch — toggle via Settings → Permissions only' in r and 'throw ConfigError.permissionDenied(' in r,
}
for name,ok in checks.items(): print(('PASS ' if ok else 'FAIL ')+name)
if not all(checks.values()):raise SystemExit(1)
print('checks=%d passed=%d failed=0'%(len(checks),sum(checks.values())))
