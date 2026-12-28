#!/usr/bin/env python3
"""Static guard for the source-verified Face ID picker localization gap."""
from pathlib import Path
import json
R=Path(__file__).resolve().parents[1]; I=R/'src/ios'
view=(I/'Views/Settings/FaceIDProtectionSettingsView.swift').read_text()
store=(I/'Agent/Session/SessionLockStore.swift').read_text()
locales=json.loads((I/'Localizable.xcstrings').read_text())['strings']
keys=['Lock on exit','30 seconds','1 minute','5 minutes','10 minutes','15 minutes','1 hour','Never auto-lock']
checks={
 'both app-lock and session-lock Pickers localize the same option key':view.count('Text(AppLocalized(opt.labelKey)).tag(opt.seconds)')==2 and 'Text(opt.labelKey).tag(opt.seconds)' not in view,
 'all eight existing timeout labels have zh-Hans and zh-Hant catalog entries':all(k in locales and all(lang in locales[k].get('localizations',{}) for lang in ('zh-Hans','zh-Hant')) for k in keys),
 'picker tags and stored timeout keys/defaults remain unchanged':all(x in view for x in ['selection: $appLockIdleSeconds','selection: $idleSeconds','@AppStorage(SessionLockDefaultsKey.appLockIdleSeconds) private var appLockIdleSeconds: Int = -1','@AppStorage(SessionLockDefaultsKey.idleSeconds) private var idleSeconds: Int = 300']) and 'static let appLockIdleSeconds = "faceIDAppLockIdleSeconds"' in store and 'static let idleSeconds = "faceIDProtectionIdleSeconds"' in store,
 'only presentation changes; Face ID checks and cancel reset stay wired': view.count('BiometricAuth.authenticate(reason: reason)')==3 and 'appLockEnabled = false' in view and 'enabled = false' in view,
}
for label,ok in checks.items():print(('PASS ' if ok else 'FAIL ')+label)
if not all(checks.values()):raise SystemExit(1)
print(f'checks={len(checks)} passed={sum(checks.values())} failed=0; localized options={len(keys)}')
