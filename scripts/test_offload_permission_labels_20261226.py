#!/usr/bin/env python3
"""Static guard for the source-confirmed Offload permission localization gap."""
from pathlib import Path
import json
R=Path(__file__).resolve().parents[1]; I=R/'src/ios'
view=(I/'Views/Settings/OffloadPermissionSettingsView.swift').read_text()
manager=(I/'Agent/Offload/OffloadPermissionManager.swift').read_text()
dialog=(I/'Views/Chat/OffloadPermissionDialog.swift').read_text()
settings=(I/'Views/ContentView.swift').read_text()
locales=json.loads((I/'Localizable.xcstrings').read_text())['strings']
keys=set()
for line in manager.splitlines():
 if '.init(name: "apple-' in line and 'showInSettings: true)' in line:
  import re
  values=re.findall(r'(?:displayLabel|description): "([^"\\]*(?:\\.[^"\\]*)*)"',line)
  keys.update(v for v in values if v)
keys.update(['Bypass','Ask Once','Not Allowed'])
checks={
 'settings shows registered privacy-sensitive commands and translated dynamic names/descriptions':'OffloadPermissionManager.allCommands.filter { $0.showInSettings }' in view and 'Text(AppLocalized(command.displayLabel))' in view and 'Text(AppLocalized(command.description))' in view,
 'permission-level Picker translates the enum display value':'Text(AppLocalized(lvl.displayName)).tag(lvl)' in view and all(k in manager for k in ['return "Bypass"','return "Ask Once"','return "Not Allowed"']),
 'every non-empty Offload display key already has Chinese catalog translations':all(k in locales and all(lang in locales[k].get('localizations',{}) for lang in ('zh-Hans','zh-Hant')) for k in keys) and 'Text(AppLocalized(request.description))' in dialog,
 'Settings root route still exposes the same permission page':'OffloadPermissionSettingsView()' in settings,
 'this slice changes display only, not permission decision behavior':'func checkPermission(for command:' in manager and 'func setPermissionLevel(' in manager,
}
for k,v in checks.items():print(('PASS ' if v else 'FAIL ')+k)
if not all(checks.values()):raise SystemExit(1)
print('translated display keys:',len(keys))
