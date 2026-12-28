#!/usr/bin/env python3
"""Read-only check for reload-after-unlock behavior and its main-app trigger."""
from pathlib import Path
R=Path(__file__).resolve().parents[1]
s=(R/'src/ios/Agent/Sync/CloudSyncEngine.swift').read_text()
bootstrap=(R/'src/ios/Agent/Sync/V2/SyncV2Bootstrap.swift').read_text()
start=s.index('    private func reloadSettingsAfterUnlock(')
end=s.index('\n    // MARK: - Start / Stop', start)
reload=s[start:end]
ctor=s[s.index('    private init() {'):s.index('    // MARK: - Start / Stop')]
boot=s[s.index('    func start() async {'):s.index('    private func startForegroundSyncTimer()',s.index('    func start() async {'))]
enabled=bootstrap[bootstrap.index('    static var isEnabled: Bool {'):bootstrap.index('    static func setEnabled(_ enabled: Bool)')]
checks={
 'reads all persisted sync controls after unlock': all(k in s for k in ['cloudSync.syncSessions','cloudSync.syncFiles','cloudSync.syncSkills','cloudSync.syncProviders','cloudSync.syncEnvironments','cloudSync.maxSyncFileSize','cloudSync.enabled']),
 'refreshes CKSyncEngine serialization from the original file': 'JSONDecoder().decode(' in reload and 'stateURL' in reload,
 'preserves unreadable state and refuses a fresh engine that could overwrite it': 'stateSerializationUnavailable = true' in reload and 'guard !stateSerializationUnavailable else' in boot and 'syncStatus = .error(' in boot,
 'does not seed provisional values while data is locked': 'EnvVarStore.protectedDataAvailable()' in ctor and 'protectedDataWaitingForUnlock = true' in ctor,
 'does not create an engine while protected data is unavailable': 'guard EnvVarStore.protectedDataAvailable() else' in boot and 'protectedDataWaitingForUnlock = true' in boot,
 'v2 isEnabled does not write provisional OFF before first unlock': 'if !EnvVarStore.protectedDataAvailable()' in enabled and enabled.index('if !EnvVarStore.protectedDataAvailable()') < enabled.index('UserDefaults.standard.object(forKey: key)') and 'not persisting a default' in enabled,
 'shared class-C probe is nonisolated for early sync bootstrap': 'nonisolated static func protectedDataAvailable() -> Bool' in (R/'src/ios/Shared/EnvVarStore.swift').read_text(),
 'reload happens before enabled, identity and engine creation': 'reloadSettingsAfterUnlock()' in boot and boot.index('reloadSettingsAfterUnlock()') < boot.index('guard isEnabled') < boot.index('DeviceIdentity.isProvisional'),
 'reload does not spawn a duplicate start while updating isEnabled': 'if !reloadingSettingsAfterUnlock { Task { await start() } }' in s,
 'uses existing unlock notification and idempotent startup': 'UIApplication.protectedDataDidBecomeAvailableNotification' in (R/'src/ios/MinisApp.swift').read_text() and 'await Self.startSyncEngines()' in (R/'src/ios/MinisApp.swift').read_text(),
}
for k,v in checks.items(): print(('PASS' if v else 'FAIL'),k)
print('checks=%d passed=%d failed=%d'%(len(checks),sum(checks.values()),len(checks)-sum(checks.values())))
raise SystemExit(0 if all(checks.values()) else 1)
