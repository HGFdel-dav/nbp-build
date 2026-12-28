#!/usr/bin/env python3
"""Existing record families stay under the same user-facing switches."""
from pathlib import Path
R=Path(__file__).resolve().parents[1]
s=(R/'src/ios/Agent/Sync/V2/UploadPolicy.swift').read_text()
checks={
 'EnvVarItem remains under Environments toggle':'case .envVars:' in s and '"EnvVarItem", "EnvVarStateItem"' in s,
 'SoulV2 remains under Memory Files toggle':'case .memory:' in s and '"MemoryGlobalV2", "MemoryDailyV2", "SoulV2"' in s,
 'record filtering uses category setting':'for cat in Category.allCases where cat.recordTypes.contains(recordType)' in s and 'return isEnabled(cat)' in s,
}
for k,v in checks.items():print(('PASS' if v else 'FAIL'),k)
raise SystemExit(0 if all(checks.values()) else 1)
