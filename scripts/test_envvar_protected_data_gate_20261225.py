#!/usr/bin/env python3
"""Environment-variable storage must wait for first unlock and re-read both files."""
from pathlib import Path
R=Path(__file__).resolve().parents[1]
s=(R/'src/ios/Shared/EnvVarStore.swift').read_text()
init=s[s.index('    init() {'):s.index('    /// Class-C sentinel')]
probe=s[s.index('func protectedDataAvailable()'):s.index('    private func reloadAfterUnlock()')]
reload=s[s.index('    private func reloadAfterUnlock()'):s.index('    // MARK: - Legacy whole-file record cleanup')]
external=s[s.index('    func reloadFromDisk()'):s.index('    private func saveEntries()')]
checks={
 'launch before first unlock does not load files or start one-time sync cleanup': 'if Self.protectedDataAvailable()' in init and 'self.entries = Self.loadEntries(from: fileURL)' in init and 'scheduleLegacyRecordCleanupIfNeeded()' in init and 'else {\n            waitingForProtectedData = true' in init,
 'first unlock observer is installed and re-probes after subscription to close the race': 'protectedDataDidBecomeAvailableNotification' in init and 'if Self.protectedDataAvailable() { reloadAfterUnlock() }' in init,
 'class-C sentinel remains readable while the screen locks after first unlock': 'completeFileProtectionUntilFirstUserAuthentication' in probe and 'UIApplication.shared.isProtectedDataAvailable' not in probe,
 'unlock reloads variable metadata and disabled-entry state before clearing the wait': 'entries = Self.loadEntries(from: fileURL)' in reload and 'disabledEntryIDs = Self.loadDisabledEntryIDs()' in reload and 'waitingForProtectedData = false' in reload,
 'legacy record migration only begins after protected metadata is loaded': 'scheduleLegacyRecordCleanupIfNeeded()' in reload and init.index('scheduleLegacyRecordCleanupIfNeeded()') < init.index('else {'),
 'iCloud reload cannot replace the protected wait state with a false empty list': 'guard !waitingForProtectedData else { return }' in external,
}
for name, ok in checks.items(): print(('PASS ' if ok else 'FAIL ') + name)
print('checks=%d passed=%d failed=%d'%(len(checks),sum(checks.values()),len(checks)-sum(checks.values())))
raise SystemExit(0 if all(checks.values()) else 1)
