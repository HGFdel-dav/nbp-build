#!/usr/bin/env python3
"""Static source guards for backup restore parity; not a native roundtrip test."""
from pathlib import Path
import json

R = Path(__file__).resolve().parents[1]
I = R / "src/ios"
def read(rel): return (R / rel).read_text()
def between(text, start, end):
    a=text.find(start); b=text.find(end,a+len(start)) if a>=0 else -1
    return text[a:b] if a>=0 and b>a else ""

categories=read("src/ios/Agent/Backup/BackupImporter+Categories.swift")
backup_merge=between(categories,"enum BackupProviderMerge {","// END BackupProviderMerge")
providers=between(categories,"private func importProviders(root:","/// [T-subagent-own-store] Merge restored sub agents")
destination=read("src/ios/Views/Settings/BackupDestinationDetailView.swift")
backup_settings=read("src/ios/Views/Settings/BackupSettingsView.swift")
secrets=read("src/ios/Agent/Backup/BackupSecrets.swift")
secret_block=between(secrets,"struct BackupSecrets: Codable, Sendable {","/// Shared export/restore ownership check.")
env_import=read("src/ios/Agent/Backup/BackupImporter+Categories.swift")
env_store=read("src/ios/Shared/EnvVarStore.swift")
checks={
 "providers import is wired through the restore-specific merge, not wholesale replacement": "BackupProviderMerge.apply(config)" in providers and "store.applyConfig(outcome.config" in backup_merge,
 "same-ID provider model overrides and hidden state follow explicit backup content": "e.overrides = be.overrides" in backup_merge and "e.isHidden = be.isHidden" in backup_merge,
 "same-name groups merge to one local ID and their references are rewritten": "first(where: { $0.name == bg.name && !claimed.contains($0.id) })" in backup_merge and "groupIdRewrites" in backup_merge and "rewriteSubAgents" in providers,
 "local-only providers, entries and groups are preserved": "for li in local.instances where placed.insert(li.id).inserted" in backup_merge and "for lg in local.modelGroups where placedGroups.insert(lg.id).inserted" in backup_merge,
 "restore verifies provider configuration disk readback and rolls back on failure": "JSONSerialization.jsonObject(with: actual)" in backup_merge and "store.applyConfig(local)" in backup_merge,
 "destination editor re-tests saved revision and reloads its package list": "RcloneRemoteStore.verifiedEdit(current" in destination and "loadPackages(updated)" in destination and "Task { await loadPackages(latest) }" in destination,
 "destination test/list wait for config sync and fence stale async reads": destination.count("await RcloneRemoteStore.syncToRcloneAndWait()") >= 3 and "packageGeneration == generation" in destination and "activeRemote == r" in destination,
 "backup result/share UI stays hidden until export-and-delivery run completes": "if let result, !runController.isRunning" in backup_settings,
 "cross-platform omitted secret sections decode as empty instead of rejecting all credentials": all(x in secret_block for x in ["decodeIfPresent([ProviderSecret].self, forKey: .providers) ?? []","decodeIfPresent([EnvVarSecret].self, forKey: .envVars) ?? []","decodeIfPresent([MCPOAuthSecret].self, forKey: .mcpOAuth) ?? []"]),
 "environment-only restore reads the value section and preserves enabled/disabled state": "private struct EnvironmentSection" in env_import and "envVars: [BackupSecrets.EnvVarSecret]?" in env_import and "restoreMissingVariable(key: key, incoming: value" in env_import and "enabled: entry.enabled ?? true" in env_import and "if !enabled { setEnabled(id: entry.id, enabled: false) }" in env_store,
 "restore report carries file-index and per-category reasons to the visible result sheet": all(x in read("src/ios/Agent/Backup/BackupImporter.swift") for x in ["var warnings: [String] = []","var unsafePaths = 0","var failedWrites = 0","var sourceUnreadable = 0","var envWithoutValue = 0","var missingBlobs = 0"]) and "warnings.append(" in categories and "private func restoreReasons(" in read("src/ios/Views/Settings/BackupRestoreView.swift") and "ForEach(restoreReasons(c), id: \\.self)" in read("src/ios/Views/Settings/BackupRestoreView.swift"),
}
for name, ok in checks.items(): print(("PASS " if ok else "FAIL ") + name)
print(f"checks={len(checks)} passed={sum(checks.values())} failed={len(checks)-sum(checks.values())}")
raise SystemExit(0 if all(checks.values()) else 1)
