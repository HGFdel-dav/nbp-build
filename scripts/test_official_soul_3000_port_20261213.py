#!/usr/bin/env python3
"""Source contracts for the official Soul 1.16 cap port, no Swift runtime claim."""
from pathlib import Path
import re
ROOT=Path(__file__).resolve().parents[1]
IOS=ROOT/'src/ios'
soul=(IOS/'Agent/Session/SoulStore.swift').read_text()
config=(IOS/'Shared/Config/ConfigRegistry+Builtins.swift').read_text()
ui=(IOS/'Views/Settings/SoulSettingsView.swift').read_text()
chat=(IOS/'Agent/Chat/ChatStore.swift').read_text()
def check(label,ok):
 print(('PASS ' if ok else 'FAIL ')+label)
 if not ok: raise SystemExit(1)
check('single shared body limit is 3000', len(re.findall(r'bodyTokenLimit\s*=\s*3000',soul))==1)
check('2000 cap constant removed', not re.search(r'bodyTokenLimit\s*=\s*2000',soul))
check('single token counter remains', len(re.findall(r'static func tokenCount\(',soul))==1)
check('all Soul writes still call the centralized over-limit check', 'SoulStore.isOverLimit(s)' in config and 'SoulStore.isOverLimit(bodyText)' in ui)
check('folder Soul write guard still uses central cap', 'SoulStore.isOverLimit(body)' in chat)
check('settings counter reads the central cap', 'SoulStore.bodyTokenLimit' in ui)
check('create-persona warning displays the current count and central cap', 'SoulStore.tokenCount(bodyText)' in ui and 'SoulStore.bodyTokenLimit' in ui and 'Over limit:' in ui)
check('config schema describes official 3000 budget', 'Length cap: 3000 tokens total.' in config)
check('iOS 15 PHPicker fallback preserved', 'presentIconPhotoPicker()' in ui and 'PHPickerViewController' in ui)
check('existing persona save guard preserved', 'disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isOverLimit)' in ui)
