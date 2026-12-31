#!/usr/bin/env python3
"""Existing environment-variable deep links must open a safe editor, not write directly."""
from pathlib import Path
R=Path(__file__).resolve().parents[1]
s=(R/'src/ios/Views/Settings/EnvironmentVariablesView.swift').read_text()
start=s.index('        .onAppear {\n            if let pending = deepLink.pendingEnvVarCreate')
end=s.index('        .sheet(item: $editingEntry)', start)
deep=s[start:end]
form=s[s.index('private struct EnvVarFormSheet: View'):]
checks={
 "existing variable deep link opens its editor without a direct write": "editingEntry = existing" in deep and "store.update(id: existing.id" not in deep and "overwriteConfirm" not in s,
 "shortcut-provided nonempty value is only prefetched into the editor": "deepLinkValue = pending.value.isEmpty ? nil : pending.value" in deep and "initialValue: deepLinkValue ?? store.value(forKey: entry.key) ?? \"\"" in s,
 "disabled existing variable is explicitly highlighted": "highlightEnabledFor = store.isEnabled(id: existing.id) ? nil : existing.id" in deep and "highlightEnabled: highlightEnabledFor == entry.id" in s and "highlightEnabled && !enabled" in form,
 "user sees actual current Enabled state and can choose whether to change it": "initialEnabled: store.isEnabled(id: entry.id)" in s and "Toggle(AppLocalized(\"Enabled\"), isOn: $enabled)" in form,
 "save updates enabled only when the editor has a real existing-state value": "if let enabled { store.setEnabled(id: entry.id, enabled: enabled) }" in s and "initialEnabled == nil ? nil : enabled" in form,
 "Add flow stays enabled by default and does not receive an activation override": "mode: .add" in s and "{ key, value, note, _ in" in s and "enabled = initialEnabled ?? true" in form,
 "deep-link-only draft and highlight state are cleared when edit sheet closes": ".onDisappear {\n                deepLinkValue = nil\n                highlightEnabledFor = nil\n            }" in s,
}
for name,ok in checks.items(): print(('PASS ' if ok else 'FAIL ')+name)
print('checks=%d passed=%d failed=%d'%(len(checks),sum(checks.values()),len(checks)-sum(checks.values())))
raise SystemExit(0 if all(checks.values()) else 1)
