#!/usr/bin/env python3
"""First six fixes: source contracts/mutations and optional REAL Apple Swift policy tests.
Source checks are not runtime proof. No network, device or publication operations.
"""
import argparse, hashlib, json, platform, shutil, subprocess, tempfile
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
PREFIX = 'src/ios/'
PATHS = {
 'export': 'Agent/Backup/BackupExporter.swift',
 'secrets': 'Agent/Backup/BackupSecrets.swift',
 'secretsImport': 'Agent/Backup/BackupSecretsImporter.swift',
 'import': 'Agent/Backup/BackupImporter+Categories.swift',
 'env': 'Shared/EnvVarStore.swift',
 'storage': 'Views/Settings/StorageManagementView.swift',
 'result': 'Views/Settings/BackupSettingsView.swift',
 'remote': 'Views/Settings/BackupDestinationDetailView.swift',
 'ask': 'Views/ContentView.swift',
 'browser': 'Views/Chat/AIChatView.swift',
 'sheet': 'Agent/BrowserUse/BrowserSheetView.swift',
 'mcp': 'Views/MCP/MCPFormSheet.swift',
 'mcpStore': 'Agent/Session/MCPStore.swift',
 'oauth': 'Agent/Session/MCPOAuthController.swift',
 'sched': 'Agent/Jobs/ScheduledJobRunner.swift',
 'registry': 'Agent/Jobs/AgentJobRegistry.swift',
 'app': 'MinisApp.swift',
}
# Each token is an exact production boundary; deleting it must fail this check.
CONTRACTS = [
 ('category-scoped-export', 'export', ['categories.intersection([.providers, .environmentVariables, .mcpServers])', 'credentialCategories: options.credentialCategories', 'if !credentialCategories.contains(.providers) { secrets.providers.removeAll() }', 'if !credentialCategories.contains(.environmentVariables) { secrets.envVars.removeAll() }', 'if !credentialCategories.contains(.mcpServers) { secrets.mcpOAuth.removeAll() }']),
 ('empty-secret-sections', 'secrets', ['decodeIfPresent(Int.self, forKey: .v) ?? 1', 'decodeIfPresent([ProviderSecret].self, forKey: .providers) ?? []', 'decodeIfPresent([EnvVarSecret].self, forKey: .envVars) ?? []', 'decodeIfPresent([MCPOAuthSecret].self, forKey: .mcpOAuth) ?? []']),
 ('env-selected-only', 'secretsImport', ['includeEnvironment: false', 'for e in secrets.envVars where includeEnvironment']),
 ('env-ambiguity-and-cancel', 'import', ['names[key]?.count == 1', '(byName[key]?.count ?? 0) <= 1', 'try Task.checkCancellation()', 'EnvVarStore.shared.restoreMissingVariable']),
 ('env-keeps-existing', 'env', ['if entries.contains(where: { $0.key.uppercased() == key }) { return .kept }', 'let value = old ?? incoming ?? ""', 'try persistImportedEntries(proposed)', 'try Self.transferValue(forKey: key) == value']),
 ('provider-id-endpoint', 'import', ['p.providerType == existing.providerType', 'p.credentialType == existing.credentialType', '(p.customBaseURL ?? "") == (existing.customBaseURL ?? "")', 'try validate(outcome.config)']),
 ('provider-write-readback', 'import', ['let priorRevision = store.configRevision', 'Data(contentsOf: ProviderConfigStore.configFileURLForBackup)', 'object.isEqual(try JSONSerialization.jsonObject(with: expected))', 'store.applyConfig(local)']),
 ('provider-group-rewrites', 'import', ['BackupProviderMerge.rewriteSubAgents', 'merged.groupIdRewrites', 'outcome.instancesChanged.union(credentialsWritten)']),
 ('index-errors-visible', 'import', ['warnings: inout [String]', 'if samples.count < 5', 'warnings.append("文件索引有']),
 ('tmp-lock-and-live-work', 'storage', ['BackupRunController.shared.isRunning', 'withLock(.temporaryCleanup)', '"server-restore-"', 'name != "rclone-ephemeral.conf"', 'name.hasSuffix("." + BackupFormat.fileExtension)']),
 ('upload-before-ready', 'result', ['if let result, !runController.isRunning']),
 ('remote-stale-result-rejected', 'remote', ['syncToRcloneAndWait()', 'activeRemote == r', 'packageGeneration == generation']),
 ('ask-visible-session', 'ask', ['WaitingAskBanner(visible: visibleAskSession)', 'if mountedStackChatId == draft { askDraftMapping = (draft, real) }']),
 ('ask-row-and-hidden-group', 'ask', ['WaitingAskBadge(members: [session.id])', 'WaitingAskBadge(members: group.askMemberIds)', 'WaitingAskBadge(members: group.collapsedIds)']),
 ('ask-no-outside-approval', 'ask', ['live.state == .pending', '!live.isExpired(at: Date())', 'open(live.sessionId)', 'hidden.insert(ask.requestId)']),
 ('browser-owner-dismiss', 'browser', ['guard menuOwnsTakeover else { return }', 'menuOwnsTakeover = false', 'vm.resumeFromBrowserTakeover()', 'menuOwnsTakeover = true']),
 ('browser-live-busy', 'sheet', ['followsAgentActivity && pool.isAgentBrowsing']),
 ('mcp-discovery-binding', 'mcp', ['discoveryEndpoint == endpointIdentity', 'pendingDiscovery?.config == outcome.config', 'store.matchesSavedAuthorization(config)', 'identity == endpointIdentity']),
 ('mcp-disk-authorization', 'mcpStore', ['Data(contentsOf: serversFileURL)', 'entry.url == config.url && entry.oauth == oauth']),
 ('mcp-public-no-old-secret', 'oauth', ['oauth.mode != "dynamic", let secret = clientSecret', 'oauth.mode != "dynamic", let secret = Self.clientSecret', 'saved.accessToken == stored.accessToken', 'saved.refreshToken == stored.refreshToken']),
 ('schedule-save-and-release', 'sched', ['guard eligible(), persistence.begin(job, manual: manual)', 'defer { persistence.end(job) }', 'firing.removeValue(forKey: job.id)\n        saveNow()', 'guard saveNow() else']),
 ('schedule-protected-file', 'sched', ['UIApplication.shared.isProtectedDataAvailable', 'file.version == 1', 'Set(file.jobs.map(\\.id)).count == file.jobs.count', '[.atomic, .completeFileProtectionUntilFirstUserAuthentication]']),
 ('schedule-catchup-once', 'sched', ['static let cronLateWindow: TimeInterval = 30 * 60', 'if interrupted != nil { return .drop', 'now.addingTimeInterval(Self.catchUpDelay)']),
 ('schedule-disable-delete-save', 'registry', ['defer { ScheduledJobStore.shared.saveNow() }', 'jobs[jobId] = nil\n        ScheduledJobStore.shared.saveNow()']),
 ('schedule-launch-hook', 'app', ['ScheduledJobStore.shared.restoreAtLaunch()']),
 ('schedule-valid-upstream-chain', 'sched', ['ScheduledJobRecovery.plans(file.jobs, now: now)', 'seen.insert(cursor).inserted', 'if case .drop = ancestorPlan', 'guard let plan = plans[r.id] else { continue }']),
]

def validate(texts, contract):
    name, key, tokens = contract
    for token in tokens:
        if token not in texts[key]:
            raise ValueError(name + ': missing boundary')

def source_checks():
    texts = {k: (ROOT/PREFIX/p).read_text() for k,p in PATHS.items()}
    rejected = 0
    for c in CONTRACTS:
        validate(texts,c)
        for token in c[2]:
            changed = dict(texts); changed[c[1]] = texts[c[1]].replace(token, '', 1)
            # For repeated use sites, remove all occurrences to test loss of the gate.
            changed[c[1]] = changed[c[1]].replace(token, '')
            try: validate(changed,c)
            except ValueError: rejected += 1
            else: raise ValueError(c[0] + ': accepted removal')
    return texts, {'source_contracts':len(CONTRACTS), 'source_mutations_rejected':rejected,
                   'files':{PREFIX+PATHS[k]:hashlib.sha256(v.encode()).hexdigest() for k,v in texts.items()}}

def harness(texts):
    sched = texts['sched'].split('struct ScheduledJobRecord: Codable, Equatable {',1)[1].split('// END ScheduledJobPersistence',1)[0]
    secret = texts['secrets'].split('struct BackupSecrets: Codable, Sendable {',1)[1].split('/// Shared export/restore ownership check.',1)[0]
    fixture = ROOT/'scripts/fixtures/priority_six_local_native_20261220.swift'
    # Include the production preset model: it is a Codable field of the record.
    preset = (ROOT / PREFIX / 'Agent/Jobs/ScheduledPresetToolCall.swift').read_text()
    assert preset.count('struct ScheduledPresetToolCall: Codable, Equatable, Sendable {') == 1
    assert 'var presetToolCall: ScheduledPresetToolCall?' in sched
    return (preset + '\nstruct ScheduledJobRecord: Codable, Equatable {' + sched +
            '\nstruct BackupSecrets: Codable, Sendable {' + secret + '\n' + fixture.read_text())

def execute_native(unit):
    rows=[]
    with tempfile.TemporaryDirectory(prefix='priority-six-native-') as folder:
        folder=Path(folder); src=folder/'main.swift'; src.write_text(unit)
        for version in ('5','6'):
            exe=folder/('policy'+version)
            subprocess.run(['xcrun','swiftc','-swift-version',version,'-parse-as-library',
                            '-strict-concurrency=complete','-warnings-as-errors',str(src),'-o',str(exe)],
                           check=True,timeout=180)
            run=subprocess.run([str(exe)],check=True,text=True,capture_output=True,timeout=30)
            if run.stdout.strip() != 'PRIORITY_SIX_POLICY_PASS checks=25':
                raise ValueError('missing or unexpected native receipt')
            rows.append({'swift':version,'receipt':run.stdout.strip()})
    return rows

def main():
    p=argparse.ArgumentParser(description=__doc__)
    p.add_argument('--require-native', action='store_true'); p.add_argument('--emit-native', type=Path)
    p.add_argument('--result', type=Path); a=p.parse_args()
    texts, result = source_checks(); unit = harness(texts)
    result.update(native='NOTRUN', scope='source only; no Swift/UI/Keychain/runtime proof', harness_sha256=hashlib.sha256(unit.encode()).hexdigest())
    if a.emit_native:
        a.emit_native.parent.mkdir(parents=True,exist_ok=True); a.emit_native.write_text(unit)
    rc=0
    if a.require_native:
        if platform.system() != 'Darwin' or not shutil.which('xcrun'):
            rc=77; result['native']='NOTRUN_APPLE_SWIFT_UNAVAILABLE'
        else:
            try:
                result['native_rows']=execute_native(unit)
                result['native']='APPLE_SWIFT_PURE_POLICY_PASS_NOT_APP'
            except (subprocess.SubprocessError, ValueError, OSError) as error:
                result['native']='FAIL'; result['failure_type']=type(error).__name__; rc=1
    if a.result:
        a.result.parent.mkdir(parents=True,exist_ok=True);a.result.write_text(json.dumps(result,indent=2)+'\n')
    print(json.dumps(result,indent=2));return rc
if __name__=='__main__': raise SystemExit(main())
