#!/usr/bin/env python3
"""Integrated build438 source-wiring contract. Static only; not an Apple build."""
from pathlib import Path
import json
import re
import subprocess
import sys

R = Path(__file__).resolve().parents[1]
I = R / 'src/ios'
def read(p): return (R / p).read_text()
def has(p, *needles):
    s = read(p)
    return all(n in s for n in needles)

def project_paths(text):
    # OpenStep accepts '+' in comments and quoted strings, not bare path values.
    # Keep strings intact so examples in shell scripts cannot look like fields.
    token = r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\])*"|[A-Za-z0-9_$/:.-]+|\S'
    parts = [m for m in re.finditer(token, text, re.S) if not m[0].startswith(('//', '/*'))]
    paths = []
    for i, key in enumerate(parts[:-1]):
        if key[0] not in ('path', '"path"') or parts[i + 1][0] != '=':
            continue
        if (i + 3 >= len(parts) or parts[i + 3][0] != ';' or
                not re.fullmatch(r'"(?:\\.|[^"\\])*"|[A-Za-z0-9_$/:.-]+', parts[i + 2][0], re.S)):
            line = text.count('\n', 0, key.start()) + 1
            raise ValueError(f'project.pbxproj:{line}: invalid path; quote special characters')
        paths.append(parts[i + 2][0])
    return paths

pbx_file = I / 'Minis.xcodeproj/project.pbxproj'
pbx = pbx_file.read_text()
paths = project_paths(pbx)
if paths.count('"SpeedTier+Display.swift"') != 1:
    raise ValueError('Expected one quoted SpeedTier+Display.swift path')
if sys.platform == 'darwin':
    subprocess.run(['/usr/bin/plutil', '-lint', str(pbx_file)], check=True)
print(f'PASS OpenStep project path preflight ({len(paths)} paths)')
workflow = read('.github/workflows/openminis-app.yml')
APP_FEATURE_SWIFT = [
    'src/ios/Agent/Chat/BackgroundTaskNotificationOutcome.swift',
    'src/ios/Agent/Chat/StopConfirmPolicy.swift',
    'src/ios/Agent/Chat/UserActivityMonitor.swift',
    'src/ios/Providers/OpenAI/SpeedTier.swift',
    'src/ios/Providers/Voice/VoiceProvider+FishZhipu.swift',
    'src/ios/Shared/Platform/AppLifecycle.swift',
    'src/ios/Shared/Platform/MinisManual.swift',
    'src/ios/Shared/Platform/MinisManualPayload.swift',
    'src/ios/Shared/UnreadPartition.swift',
    'src/ios/Views/Chat/AlwaysOnOverlay.swift',
    'src/ios/Views/Chat/ChatExportRenderer.swift',
    'src/ios/Views/Chat/ChatShareModel.swift',
    'src/ios/Views/Chat/ChatShareSelectionView.swift',
    'src/ios/Views/Chat/SpeedTier+Display.swift',
    'src/ios/Views/ContentView/UnreadSectionModel.swift',
]
manifest = json.loads((R / 'scripts/app-build-inputs-438.json').read_text())
vm_source = read('src/ios/Agent/Chat/AIChatViewModel.swift')
fallback_source = read('src/ios/Agent/Chat/AIChatViewModel+Fallback.swift')
footer_source = read('src/ios/Agent/MessageList/CollectionViewMessageListV3.swift')
def between(source, start, end):
    a = source.find(start)
    b = source.find(end, a + len(start)) if a >= 0 else -1
    return source[a:b] if a >= 0 and b > a else ''
ordinary_wait = between(fallback_source, 'func waitForOrdinaryStep(', '// MARK: - Auto-Retry on Network Errors')
stream_retry = between(fallback_source, 'func streamWithAutoRetry(', 'nonisolated static func networkObservedStream(')
run_core = between(vm_source, 'private func runAgentLoopCore(', 'private func runAgentLoopCore(') # non-empty only if duplicate; use source suffix below
core_start = vm_source.find('private func runAgentLoopCore(')
run_core = vm_source[core_start:] if core_start >= 0 else ''
footer_typing = between(footer_source, 'if showsTypingIndicator {', '// Inline error')
checks = {
    'build438 repair commit is a fresh overlay above the published candidate': manifest['build'] == 438 and manifest['parent'] == 'c206d29fd3389aab82955d56f57617433e7a52b4' and len(manifest['files']) == 4682 and 'scripts/swift438_compile_projection.py' in manifest['files'] and all(path in manifest['files'] and (R / path).is_file() for path in ('scripts/test_search_parity_20261227.py', 'scripts/test_provider_templates_20261227.py', 'scripts/test_subscription_quota_20261227.py', 'scripts/test_subagent_budget_clock_20261226.py')) and 'scripts/test_startup_parity_20261227.py' in manifest['files'] and (R / 'scripts/test_startup_parity_20261227.py').is_file(),
    'headless source, page tests and both config surfaces reach the source gate': all(
        path in manifest['files'] and (R / path).is_file() for path in (
            'scripts/test_browser_headless_ui_20261226.js', 'scripts/test_config_readable_summary_20261226.py',
            'src/ios/MinisTests/Standalone/ScheduledPresetToolTests.swift')) and
        workflow.count('node scripts/test_browser_headless_ui_20261226.js') == 1 and
        workflow.count('V64R_REQUIRE_SWIFT=1 python3 scripts/test_config_readable_summary_20261226.py') == 1 and
        has('src/ios/Views/Settings/ConfigAuditView.swift', 'ConfigReadable.auditSummary(') and
        has('src/ios/Shared/Config/Confirm/ConfigConfirmSheet.swift', 'item.readableSummary') and
        has('src/ios/Agent/BrowserUse/BrowserUseManager.swift', 'HeadlessUIReporter.shared', 'permissionDecision(for: webView'),
    'official added Swift files are in the app target': all((R / p).is_file() and Path(p).name in pbx and f'{Path(p).name} in Sources' in pbx for p in APP_FEATURE_SWIFT),
    'SpeedTier has UI controls and both Responses request paths': has('src/ios/Views/Chat/AIChatView.swift','SpeedTier.allCases','setSpeedTier: { tier in SpeedTierSettings.setTier(tier) }') and has('src/ios/Providers/OpenAI/OpenAIProvider.swift','SpeedTierSettings.responsesServiceTier') and has('src/ios/Providers/OpenAI/OpenAIAgentProvider.swift','SpeedTierSettings.responsesServiceTier'),
    'Fish and Zhipu have factory routes and protocol implementations': has('src/ios/Providers/Voice/VoiceProviderFactory.swift','FishAudioVoiceProvider','ZhipuVoiceProvider','normalizedBase.contains("fish.audio")') and has('src/ios/Providers/Voice/VoiceProvider+FishZhipu.swift','final class FishAudioVoiceProvider','final class ZhipuVoiceProvider','override func synthesize'),
    'Stop scope and confirmation reach the real stop action': has('src/ios/Views/Chat/AIChatView.swift','StopConfirmPolicy.onTap','Stop Current Turn Only','Stop Everything','chooseStopScope(turnOnly:') and has('src/ios/Agent/Chat/StopConfirmPolicy.swift','confirmStillApplies'),
    'AlwaysOn controller and black overlay are launched and observed': has('src/ios/MinisApp.swift','AlwaysOnController.shared.start()','AlwaysOnWindowPresenter.shared.start()') and has('src/ios/Views/Chat/AIChatView.swift','chatAppeared(key:','chatDisappeared(key:') and has('src/ios/Views/Chat/AlwaysOnOverlay.swift','AlwaysOnOverlayView'),
    'MinisManual is available to file tools and iSH execution': has('src/ios/Agent/Chat/AIChatViewModel+FileTools.swift','MinisManual.syncIfNeeded()','MinisManual.writeRefusal') and has('src/ios/Agent/ISH/ISHExecutionCoordinator.swift','MinisManual.syncIfNeeded()','MinisManual.linuxDir'),
    'Recent and Unread partition are used in the real sidebar': has('src/ios/Views/ContentView.swift','UnreadSectionModel.shared','UnreadPartition.partitionRecent(','recentMirrorSelection','markAllRead','reportAboveFold'),
    'multi-select share is presented from the chat view': has('src/ios/Views/Chat/AIChatView.swift','ChatShareSelectionView(request: request)') and 'ChatShareSelectionView.swift in Sources' in pbx,
    'runtime JIT is built, patched and shown separately from AOJIT': has('deps/build_ish.sh','patch_ish_runtime_jit.py" --apply "$ISH_DIR"','-Djit_emit=true') and has('src/ios/Views/Rootfs/RootfsManagementView.swift','RuntimeJITSettingsSection()','AOJITSettingsSection()') and has('src/ios/iSH/ISHKernel.m','ish_runtime_jit_active() != 0','"runtime-on"'),
    'Responses reasoning echo merges streamed and final items without crossing resource/upstream': has('src/ios/Providers/OpenAI/OpenAIAgentProvider.swift','private struct ResponsesReasoningBuffer','pendingEcho.record(item, index: event["output_index"] as? Int)','pendingEcho.finish(response, output: outputItems)','if sameResource, sameUpstream','if sameUpstream, let encrypted'),
    'API format correction remains request-local and tool-pair guarded': has('src/ios/Providers/OpenAI/OpenAIAgentProvider.swift','private static func completedToolHistory','reserveFormatCorrection(context.scope, toolTail: toolTail)','freshCalls == finishedCalls') and has('src/ios/Providers/ProviderChatAPI.swift','requiresOtherEndpoint','didCorrectEndpoint'),
    'ordinary recovery is wired around one model step, not whole turn replay': has('src/ios/Agent/Chat/AIChatViewModel.swift','OrdinaryModelAttempt.open','recoverOrdinary(error: error)','recoverOrdinary(incomplete: .interrupted)') and has('src/ios/Agent/Chat/AIChatViewModel+Fallback.swift','ordinaryOwner','!receipt.unsafe','!attempt.endpoint.didCorrectEndpoint'),
    'provider turn limit reads actual numbers and accepts 104/105 test cases': has('src/ios/Providers/ProviderTurnCompaction.swift','hasExplicitTurnLimitMessage','(2...1_000_000).contains(number)','invalid_request_error') and has('scripts/test_turn_limit_error_classification_20261225.py','reported limit 104','reported limit 105'),
    'yellow retry marker follows an in-flight retry and clears with its run': has('src/ios/Agent/Chat/AIChatViewModel.swift','@Published var retryMarkerVisible: Bool = false','retryMarkerVisible = false') and has('src/ios/Agent/Chat/AIChatViewModel+Fallback.swift','retryMarkerVisible = true') and has('src/ios/Agent/MessageList/MessageListInfrastructure.swift','@Published var retryMarkerVisible: Bool = false') and has('src/ios/Agent/MessageList/CollectionViewMessageListV3.swift','RetryMarkerBadgeV3','arrow.triangle.2.circlepath','Color.yellow','if bridge.retryMarkerVisible','vm.$retryMarkerVisible','hasRetryMarker = bridge.retryMarkerVisible','.accessibilityLabel(Text(AppLocalized("Retry details")))', 'Button { bridge.openRetryDetails?() } label:'),
    'retry marker covers both safe ordinary retries and network/stream ladder waits, then clears on cancellation/end': 'retryMarkerVisible = true' in ordinary_wait and 'self.retryMarkerVisible = true' in stream_retry and run_core.find('retryMarkerVisible = false') >= 0 and 'defer {\n            roundTrace.finish(cancelled:' in run_core and 'if retryTrace === roundTrace {\n                retryMarkerVisible = false\n                retryTrace = nil' in run_core and 'bridge.openRetryDetails?()' in footer_typing and 'roundTrace.resolve(.succeeded)' in run_core and 'retryDetailsRequested.send(trace)' in footer_source and has('src/ios/Views/Chat/AIChatView.swift','.sheet(item: $retryDetails)', 'RetryDetailsSheet(trace: item.trace, session: item.session, vm: vm)', 'privacy.isVisuallyLocked(session)', 'ForEach(trace.events) { event in', 'RetryDetailsRow(event: event)') and 'ForEach(trace.events.reversed())' not in read('src/ios/Views/Chat/AIChatView.swift') and footer_typing.find('if bridge.retryMarkerVisible') < footer_typing.find('TypingIndicator()'),
    'container DNS preserves Auto, validates Custom, and reaches UI/CLI/iSH kernel': has('src/ios/Shared/NetworkMonitor.swift','// BEGIN ContainerDnsSettings','inet_pton(AF_INET','inet_pton(AF_INET6','customResolvConfForKernel','case auto, custom') and has('src/ios/iSH/ISHKernel.m','#import "Minis-Swift.h" // MinisContainerDns','configureDnsSerialized','customResolvConfForKernel','[self writeResolvConf:custom]') and has('src/ios/Shared/Config/ConfigRegistry+Builtins.swift','registerContainerNetwork(into: r)','ContainerDnsSettings.modeKey','ContainerDnsSettings.serversKey') and has('src/ios/Views/Rootfs/RootfsManagementView.swift','ContainerNetworkSection()','MinisChat/dns/resolv.conf') and has('scripts/test_container_dns_20261225.py','V64R_REQUIRE_SWIFT','custom file contains only the validated numeric servers'),
    'backup secrets tolerates omitted cross-platform sections without losing multikey fields': has('src/ios/Agent/Backup/BackupSecrets.swift','decodeIfPresent([ProviderSecret].self, forKey: .providers) ?? []','decodeIfPresent([EnvVarSecret].self, forKey: .envVars) ?? []','decodeIfPresent([MCPOAuthSecret].self, forKey: .mcpOAuth) ?? []','var apiKeyRing: String?') and has('scripts/test_backup_secrets_tolerant_20261225.py','missing envVars and mcpOAuth decode as empty','missing mcpOAuth section decodes as empty'),
    'backup restore merge, destination refresh and completion UI contracts are covered': has('scripts/test_backup_restore_parity_20261225.py','BackupProviderMerge.apply(config)','loadPackages(updated)','!runController.isRunning') and has('src/ios/Agent/Backup/BackupImporter+Categories.swift','first(where: { $0.name == bg.name && !claimed.contains($0.id) })','store.applyConfig(local)'),
    'Soul and EnvVar sync records use existing category toggles': has('src/ios/Agent/Sync/V2/UploadPolicy.swift','"EnvVarItem", "EnvVarStateItem"','"MemoryGlobalV2", "MemoryDailyV2", "SoulV2"') and has('scripts/test_upload_policy_soul_envitems_20261225.py','EnvVarItem remains under Environments toggle','SoulV2 remains under Memory Files toggle'),
    'CloudSync reloads protected preferences/state before engine start and guards unreadable state': has('src/ios/Agent/Sync/CloudSyncEngine.swift','reloadSettingsAfterUnlock()','stateSerializationUnavailable','guard !stateSerializationUnavailable else','if !reloadingSettingsAfterUnlock { Task { await start() } }') and has('src/ios/Agent/Sync/V2/SyncV2Bootstrap.swift','if !EnvVarStore.protectedDataAvailable()','not persisting a default') and has('src/ios/Shared/EnvVarStore.swift','nonisolated static func protectedDataAvailable() -> Bool') and has('scripts/test_cloud_sync_unlock_reload_20261225.py','preserves unreadable state and refuses a fresh engine that could overwrite it','v2 isEnabled does not write provisional OFF before first unlock'),
    'EnvVarStore defers locked launch, re-reads list and disabled state at first unlock, and gates iCloud reloads': has('src/ios/Shared/EnvVarStore.swift','static func protectedDataAvailable()','completeFileProtectionUntilFirstUserAuthentication','private func reloadAfterUnlock()','guard !waitingForProtectedData else { return }') and has('scripts/test_envvar_protected_data_gate_20261225.py','first unlock observer is installed','iCloud reload cannot replace the protected wait state with a false empty list'),
    'Sync UI and CLI use the same live v1/v2 switch with start/stop side effects': has('src/ios/Shared/Config/ConfigRegistry+Builtins.swift','private static func syncV2Live()','if syncV2Live() {','SyncV2Bootstrap.setEnabled(on)','CloudSyncEngine.shared.isEnabled = on') and has('src/ios/Agent/Sync/V2/SyncV2Bootstrap.swift','Task { await SyncCore.shared.stop() }','await SyncV2Bootstrap.startIfEnabled()'),
    'F14 sync suppresses unchanged merges and scopes chat reload notifications': has('src/ios/Agent/Sync/V2/SyncCoreHydrators.swift','typealias ReportingMerger','return .unchanged','return await m(record)') and has('src/ios/Agent/Sync/V2/ChatStoreSyncHydrators.swift','reportingMerger: { record in await mergeSessionFile(record: record) }','reportingMerger: { record in await mergeProviderModelEntryV3(record: record) }','return applied ? .applied : .unchanged') and has('src/ios/Agent/Sync/V2/SyncCore.swift','guard await SyncCoreHydrators.shared.mergeRemote(record) == .applied else {','unchanged += 1','scope.noteApplied(type: record.id.type, sessionId: CloudSyncChangeScope.sessionId(of: record))','scope.noteDeleted(type: deleteId.type)','SyncMergeOutcome.shouldNotify(applied: applied)','userInfo: scope.userInfo') and has('src/ios/Agent/Chat/AIChatViewModel.swift','CloudSyncChangeScope.shouldReload(sessionId: sid, userInfo: note.userInfo)') and has('src/ios/MinisTests/Standalone/SyncApplyIdempotentTests.swift','replayed / tombstoned entries','only .applied counts') and has('src/ios/MinisTests/Standalone/CloudSyncReloadScopeTests.swift','messages of A reload A only') and has('.github/workflows/openminis-app.yml','swift src/ios/MinisTests/Standalone/SyncApplyIdempotentTests.swift','swift src/ios/MinisTests/Standalone/CloudSyncReloadScopeTests.swift'),
    'F12 envvar deep link opens safe editor and highlights disabled state without direct write': has('src/ios/Views/Settings/EnvironmentVariablesView.swift','editingEntry = existing','deepLinkValue = pending.value.isEmpty ? nil : pending.value','highlightEnabledFor = store.isEnabled(id: existing.id) ? nil : existing.id','initialEnabled: store.isEnabled(id: entry.id)','if let enabled { store.setEnabled(id: entry.id, enabled: enabled) }') and has('scripts/test_envvar_deeplink_edit_20261225.py','opens its editor without a direct write','disabled existing variable is explicitly highlighted'),
    'browser read actions explain loading/non-HTML pages instead of returning a bare JS failure': has('src/ios/Agent/BrowserUse/BrowserUseJavaScript.swift','static func guardedRead(','static func guardedAsyncBody(','static func unguardedGetText(','static func unguardedGetReadable(','static func unguardedGetBackbone(') and has('scripts/test_browser_read_guard_20261226.py','guard reports body missing during load','page info remains usable without a body'),
    'voice send waits for ASR and cancels on failure or user changes': has('src/ios/Views/Chat/VoiceSendGate.swift','static func verdict(','mutating func conclude(_ attempt: Int) -> Bool') and has('src/ios/Views/Chat/Voice/VoiceInputPanel.swift','finishCaptureForSend(','transcriptionFailureCount','abandonFinishForSend') and has('src/ios/Views/Chat/AIChatView.swift','deferSendUntilVoiceFinished()','voiceSendWaiting: isWaitingToSendVoice','voiceVM.abandonFinishForSend(.chatLeft)') and has('scripts/test_voice_send_wait_wiring_20261225.py','failure during this attempt prevents sending stale prior text','cancel/edit/restart/leave fences revoke pending send'),
    'voice send gate is registered and native regression is present': 'VoiceSendGate.swift in Sources' in pbx and (R/'src/ios/MinisTests/Standalone/VoiceSendGateTests.swift').is_file() and 'swift src/ios/MinisTests/Standalone/VoiceSendGateTests.swift' in workflow,
    'background task completion, failure, explicit Stop and interruption have a strict native gate': 'BackgroundTaskNotificationOutcome.swift in Sources' in pbx and has('src/ios/Agent/Chat/AIChatViewModel+BackgroundTask.swift','currentTurnAssistantMessage()?.error','BackgroundTaskNotificationOutcome.decide(','backgroundNotificationUserStopped = false','outcome: outcome, wasBackground: wasBackground','lastMessages: sid.isEmpty ? [:] : [sid: liveActivitySummary]','lastMessage: liveActivitySummary') and 'V64R_REQUIRE_SWIFT=1 python3 scripts/test_background_task_notification_outcome_20261226.py' in workflow and (R/'src/ios/MinisTests/Standalone/BackgroundTaskNotificationOutcomeTests.swift').is_file(),
    'scheduled preset source, model and CI native regression are wired': 'ScheduledPresetToolCall.swift in Sources' in pbx and 'checks/test_scheduled_preset_contract.py' in workflow and 'scripts/test_scheduled_preset_runtime_wiring_20261226.py' in workflow and 'V64R_REQUIRE_SWIFT=1 python3 scripts/test_scheduled_preset_native_20261226.py' in workflow and 'swift src/ios/MinisTests/Standalone/ScheduledJobPersistTests.swift' in workflow,
    'minis-config master permission gate persists, denies read/write/audit before access and is read-only in CLI': 'python3 scripts/test_minis_config_permission_gate_20261226.py' in workflow and has('src/ios/Shared/Config/MinisConfigPermissionStore.swift','permissions.minisConfig.enabled','UserDefaults.standard.set(enabled','self.enabled = true') and has('src/ios/NativeOffloads/ConfigOffloadBridge.swift','disabledErrorEnvelope()','guard MinisConfigPermissionStore.shared.enabled else {','readFieldSync(path: String)','public static func writeFields(','public static func auditList(','public static func auditRevert(') and has('src/ios/NativeOffloads/ConfigOffload.m','EXIT_PERMISSION_DENIED 126','ConfigOffloadBridge isEnabled','disabledErrorEnvelope') and has('src/ios/Shared/Config/ConfigRegistry+Builtins.swift','path: "permissions.minisConfig.enabled"','access: .readonly','Master switch — toggle via Settings → Permissions only'),
    'offload permission names, descriptions and levels localize existing catalog keys': has('src/ios/Views/Settings/OffloadPermissionSettingsView.swift','Text(AppLocalized(command.displayLabel))','Text(AppLocalized(command.description))','Text(AppLocalized(lvl.displayName)).tag(lvl)') and 'Text(AppLocalized(request.description))' in read('src/ios/Views/Chat/OffloadPermissionDialog.swift') and 'python3 scripts/test_offload_permission_labels_20261226.py' in workflow,
    'faceid timeout labels use existing zh-Hans/zh-Hant catalog keys without changing stored seconds': 'python3 scripts/test_faceid_timeout_localization_20261226.py' in workflow and has('src/ios/Views/Settings/FaceIDProtectionSettingsView.swift','Text(AppLocalized(opt.labelKey)).tag(opt.seconds)','@AppStorage(SessionLockDefaultsKey.appLockIdleSeconds) private var appLockIdleSeconds: Int = -1','@AppStorage(SessionLockDefaultsKey.idleSeconds) private var idleSeconds: Int = 300') and has('src/ios/Agent/Session/SessionLockStore.swift','faceIDAppLockIdleSeconds','faceIDProtectionIdleSeconds'),
    'font scales re-read the same persisted values after first protected-data unlock with a closed registration race': 'python3 scripts/test_font_settings_first_unlock_20261226.py' in workflow and has('src/ios/Shared/FontSettings.swift','if !AppLifecycle.isProtectedDataAvailable','AppLifecycle.protectedDataDidBecomeAvailable','reloadFontScalesAfterProtectedDataBecomesAvailable()','Task { @MainActor in self?.reloadFontScalesAfterProtectedDataBecomesAvailable() }','removeObserver(observer)') and has('src/ios/Shared/Platform/AppLifecycle.swift','static let protectedDataDidBecomeAvailable = UIApplication.protectedDataDidBecomeAvailableNotification','static var isProtectedDataAvailable: Bool'),
    'scheduled fire carries an envelope note and targets its own scheduled job only': has('src/ios/Agent/Jobs/ScheduledJobRunner.swift','job.presetToolCall?.envelopeNote ?? ""','presetToolCall: presetFor(job)') and has('src/ios/Agent/Jobs/ScheduledPresetToolCall.swift','var envelopeNote: String','static func jobIdsToRun','makeToolUseId'),
}

# Batch 10. These are source contracts, not substitutes for an iOS UI run.
import hashlib
_float_folder = 'src/ios/Views/Chat/Floating/'
_archive = 'src/ios/Providers/Quota/SubscriptionQuotaArchive.swift'
_extra = [_archive] + [_float_folder + leaf + '.swift' for leaf in ('FloatingWindowRegistry', 'FloatingWindowLayout', 'ChatFloatingHost')]
_in_chat = read('src/ios/Views/Chat/AIChatView.swift')
_usage = read('src/ios/Providers/Quota/SubscriptionUsage.swift')
_host = read(_extra[-1])
_a = read(_archive)
_refresh = _usage.split('func refresh(_ route:',1)[1].split('enum SubscriptionDisplay',1)[0]
_scope = _in_chat.split('private var currentQuotaRoute:',1)[1].split('private func openFloatingPreview',1)[0]
checks.update({
    'four new sources in manifest and target': all(x in manifest['files'] and (R/x).is_file() and pbx.count(Path(x).name+' in Sources')==2 and 'path = '+x[8:]+';' in pbx for x in _extra),
    'official 116 layout and per-chat registry unmodified': [hashlib.sha256((R/x).read_bytes()).hexdigest() for x in _extra[1:3]]==['0b3e8fbc9ee8629d14ea2b974052ac992dac1e26a1c6c14c7b15d2aa2c4b43bd','24591c2a8ca4343b3c832a7486113108d1bb40d1139cebfd945d172f58c2d3cc'],
    'float is opt-out, off purges, compression is edited only on its detail page': has('src/ios/Views/ContentView.swift','@AppStorage("chat.floatingWindowsEnabled") private var floatingWindowsEnabled = true','if !enabled { ChatFloatingStore.shared.reset() }','NavigationLink(destination: AutoContextCompactionSettingsView())','Text("Auto Context Compression Settings")','@AppStorage(AutoCompactionPreferences.enabledKey) private var enabled = false','Toggle("Auto Context Compression", isOn: $enabled)','alwaysOnIdleSeconds > 0, ![30, 60, 120, 300]') and has('src/ios/Agent/Chat/AIChatViewModel.swift','get { AutoCompactionPreferences().enabled }','|| autoCompactEnabled {'),
    'float visibility checks active chat, lifecycle and privacy': all(k in _host for k in ['AIChatViewModel.activeSessionId == session','!lock.appIsLocked','!lock.showPrivacyScreen','!lock.isVisuallyLocked(session)','!lock.isLocked(session)','phase == .active','session == originalSession','registry.removeSession(session)']) and 'guard !isReadOnly, let sid = vm.sessionId' in _in_chat,
    'float selection, drag and close revalidate ownership': all('registry.sessionKey(of: id) == session' in _host.split('func '+method+'(',1)[1].split('\n    }',1)[0] for method in ('selected','move','close','owns')) and 'registry.add(id, to: session' in _host and 'release(evicted)' in _host and 'items.removeValue(forKey: id)' in _host and 'FloatingWindowLayout.bubbleFrames' in _host and 'composerHeight: inputBarHeight' in _in_chat and has('src/ios/Agent/Jobs/AgentJobRegistry.swift','ChatFloatingStore.shared.discard(id)'),
    'float preview callbacks preserve original routing': all('source: .'+v+'(' in _in_chat for v in ['picture','audio','text','markdown']) and 'source: page.local ? .html(page.url) : .web(page.url)' in _in_chat and _in_chat.count('floatSession: previewOwner')==3 and has('src/ios/Views/Chat/Media/MessageImageGallery.swift','source: .gallery(item)') and has('src/ios/Views/Chat/Media/VideoPlayer.swift','source: .video(fileURL)') and read('src/ios/Views/Chat/SelectableMarkdownView.swift').count('textView?.owningChatSearchLink?.sessionId == sid')==2,
    'quota does not choose another model on view updates': all(k in _scope for k in ['visibleLocalChat', 'configStore.binding(for: sid)', '.directEntry(', '.group(_, let resolved)']) and 'resolveCurrentEntry()' not in _scope and '.task(id: currentQuotaRoute)' in _in_chat,
    'quota archive stays protected and normalized': all(k in _a for k in ['.cachesDirectory','AES.GCM.seal(normalized','authenticating: context','AES.GCM.open(box','row.accepts(route','size <= Self.maxBytes','[.atomic, .completeFileProtection]','route.vendor.rawValue, route.endpoint','snapshot.subjectId == route.subject','pool.subjectId == route.subject']) and not any(k in _a.split('struct Row: Codable',1)[1].split('func accepts',1)[0] for k in ['owner','credential','request','headers','Data','String']),
    'quota restores before throttle, not at cost of passive windows': _refresh.index('tickets[id] = ticket') < _refresh.index('await restoreUsage(') < _refresh.index('QuotaRefreshGate.decide(') < _refresh.index('try await request(route)') and all(k in _usage for k in ['await Self.localOwner(route) == owner','if prior == local { return }','lastFullRefresh: row.lastFullRefresh','merge(observed, route: route, auth: auth, authoritative: false)','scopes[id]?.record = r','persistUsage(route, auth: source.auth)','guard AppLifecycle.isActive, current(route, auth: source.auth)']),
})
# Batch 11. Distinguish navigation, original media, and owner-scoped CLI routes.
_broker = read('src/ios/Agent/Chat/ChatURLBrokerage.swift')
_cmd = read('src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift')
_video = read('src/ios/Views/Chat/Media/VideoPlayer.swift')
_audio = read('src/ios/Views/Chat/Media/AudioPlayback.swift')
_cli = 'src/ios/default_mount/usr/local/bin/minis-open'
_switch = _in_chat.split('private func changePageForm',1)[1].split('private var interruptedNoticeParent:',1)[0]
checks.update({
    'official minis-open script and execution bit': hashlib.sha256((R/_cli).read_bytes()).hexdigest()=='316c9e1e4a382c96e806093630e0b67c2f8d25bc5321c72cd59a3b639c9e3ea6' and manifest['files'][_cli]['mode']=='100755' and (R/_cli).stat().st_mode & 0o111 != 0,
    'shell stream and completion forward captures to original owner': 'let openerSession = fsSessionId ?? sessionId' in _cmd and _cmd.count('MinisURLMarker.extractCaptures(')==2 and _cmd.count('offer(capture, owner: openerSession, batch: markerBatch)')==2 and 'MinisOpen(URL|Float)=' in _broker and 'MinisOpenFloat' in read('src/ios/iSH/Terminal/TerminalEmulator.swift'),
    'no double display on final output, cancellation rechecked': all(k in _cmd for k in ['markerBatch.record(captures)','!self.commandCancelledByUser','!markerBatch.wasCancelled','cancelRequests(from: markerBatch)','markerBatch.remaining(result.previewCaptures + captures)','!commandCancelledByUser, !userDidCancel, !Task.isCancelled']) and 'streamed[marker] = credit - 1' in _broker,
    'owner holds hidden requests, never forwards URLs through owner wakeup': all(k in _broker for k in ['ownerReady = PassthroughSubject<String, Never>()','deferred[owner] = MinisOpenRouting.enqueue','maxDeferredFloats = 3','deferredLifetime: TimeInterval = 5 * 60','ChatSearchLink.allowed(owner)','discarded.insert(owner)']) and 'request.ownerSessionId == session' in _in_chat and 'MinisOpenURLBroker.shared.discard(session)' in _host,
    'normal tool web previews and fallback remain available': has('src/ios/Views/Chat/ToolLiveSheet.swift','sessionId == owner','takeToolLink(owner: owner)','activeSheet = .linkPreview(url)') and 'handleMinisURLTap(fallback)' in _in_chat and 'resolveMinisFileURL(url: url, sessionId: session)' in _host and '.document(file)' in _host,
    'sheet full and bubble use the same page, not a reopen timer': 'DispatchQueue.main.asyncAfter' not in _switch and _switch.count('holder: page.holder')==3 and _in_chat.count('onDismiss: finishPageChange')==2 and 'item.page?.holder === page.holder' in _host and read('src/ios/Views/Chat/WebPreviewSheet.swift').count('holder ?? WebViewHolder(')==2 and has('src/ios/Views/Chat/MinisMediaViews.swift','holder ?? WebViewHolder(url: fileURL'),
    'eviction releases player, placement and only the selected audio': all(k in _host for k in ['holder.stopLoading()','BrowserWindowPlacement.preview(for: holder.webView).release()','item.player?.pause()','item.page?.release()','closeFloat(id, url: url)','for id in registry.removeSession(session) { release(id) }']),
    'video pinned in chat resumes the original player; no forced play on reentry': all(k in _video for k in ['source: .video(fileURL), video: player','if let externalPlayer','p = externalPlayer','retainVideo(p, id: floatID','if externalPlayer == nil { p.play() }']) and 'externalPlayer: item.player' in _in_chat and 'item.player = video' in _host,
    'stale audio, late timers and orphaned loads are rejected': all(k in _audio for k in ['floatingOwner == id','self.loadGeneration == ticket, self.loadingFile == loadURL','guard self.player === p','loadingFile = nil','seekWorkItem?.cancel()','floatingOwner = nil']) and has('src/ios/Views/Chat/Media/AudioPreview.swift','player.claimFloat(floatID, url: fileURL, session: owner)'),
})
_raw_command = read('src/ios/Agent/Chat/AIChatViewModel+ISHCommand.swift')
# Require the exact current wire and every previous locked byte after inverse.
# Fixed inverse for the reviewed 438 recovery-summary TaskLocal wrapper only.
# Live source contracts still inspect current production; historical batch19/18/11
# whole-file locks stay unchanged. Unknown inputs reach the original lock intact.
from swift438_compile_projection import before_compile_fix, check_live_repairs
check_live_repairs(R)

def project_recovery_summary438(text):
    text = before_compile_fix('src/ios/Agent/Chat/AIChatViewModel.swift', text)
    if hashlib.sha256(text.encode()).hexdigest() != 'ab55b12e535fcc2e916f6be983a96f64a8209799037d059840121b0191138d56':
        return text
    after = '                    let compactOutcome = await ProviderTurnRun.$isRecoverySummary.withValue(true) {\n                        await ProviderTurnRun.$current.withValue(nil) {\n                            await compactBefore(anchorId, allowDuringProcessing: true, explicitRawAnchor: safeTarget?.rawId)\n                        }\n                    }\n'
    before = '                    let compactOutcome = await compactBefore(anchorId, allowDuringProcessing: true, explicitRawAnchor: safeTarget?.rawId)\n'
    assert text.count(after) == 1
    result = text.replace(after, before, 1)
    assert hashlib.sha256(result.encode()).hexdigest() == '390d78845e767ee520c71ee3d9e01d6f2aaac1a655088a67fe932b54e690dc87'
    return result
_historical_vm438 = project_recovery_summary438(vm_source)
for _changed438 in (vm_source + '\n// unapproved\n', vm_source.replace('ProviderTurnRun.$isRecoverySummary.withValue(true)', 'ProviderTurnRun.$isRecoverySummary.withValue(false)', 1)):
    assert project_recovery_summary438(_changed438) == _changed438
    assert hashlib.sha256(_changed438.encode()).hexdigest() != '390d78845e767ee520c71ee3d9e01d6f2aaac1a655088a67fe932b54e690dc87'
assert hashlib.sha256(_historical_vm438.encode()).hexdigest() == '390d78845e767ee520c71ee3d9e01d6f2aaac1a655088a67fe932b54e690dc87'
_rows19 = _historical_vm438.splitlines(keepends=True)
for start, end, original in [(8321, 8322, []), (8281, 8282, []), (7981, 7983, []), (7941, 7942, []), (7918, 7919, []), (7878, 7890, []), (7858, 7872, ['                guard let step, let ordinary,\n', '                      try await waitForOrdinaryStep(step, attempt: ordinary, run: learnedRun,\n', '                                                    committed: committedBlockCount, error: error, incomplete: incomplete)\n']), (2848, 2870, ['    nonisolated(unsafe) static var activeSessionId: String?\n'])]:
    _rows19[start:end] = original
_vm18 = ''.join(_rows19)
del _rows19
assert hashlib.sha256(_vm18.encode()).hexdigest() == '20c2d342268adbff10fabf66ed8b50ee46afbbfef04b6b9069b002d6ff4a8a5d'
_vm18_rows = _vm18.splitlines(keepends=True)
for start, end, original in [(8531, 8532, []), (8004, 8008, []), (7973, 7976, []), (7789, 7790, ['            let dispatchInputTokens = recordContextDispatch(history: contextHistory, model: activeModel)\n']), (7493, 7495, []), (7287, 7289, []), (7223, 7224, ['            let afterTokens = ContextSizeMeter.estimateTokens(history)\n']), (7177, 7179, ['            let beforeTokens = ContextSizeMeter.estimateTokens(beforeHistory)\n']), (6858, 6860, []), (828, 830, [])]:
    _vm18_rows[start:end] = original
_vm11 = ''.join(_vm18_rows)
del _vm18_rows
_page11 = _in_chat.split('private func syncPageVisibility()',1)[1].split('private var interruptedNoticeParent:',1)[0]
_timer11 = _audio.split('private func startTimer()',1)[1].split('struct AudioPiPCapsule:',1)[0]
checks.update({
    'terminal binds at shell start, never guesses the foreground owner': has('src/ios/Views/Rootfs/ISHTerminalView.swift','emulator.previewSessionID = sessionId') and has('src/ios/iSH/Terminal/TerminalEmulator.swift','let owner = previewSessionID','let wantsFloat = payload[..<eq] == "MinisOpenFloat"','url: urlString, float: wantsFloat), owner: owner)','MinisOpenURLBroker.shared.offer(url)'),
    'capture raw output before control stripping, keep requests outside normal output': _raw_command.index('MinisURLMarker.extractCaptures(from: result.output)') < _raw_command.index('Self.sanitizeTerminalOutput(text)') and 'exitCode: result.exitCode, previewCaptures: captures' in _raw_command and 'previewCaptures: result.previewCaptures' in _raw_command,
    'stop even before PID and task cancellation both withdraw only their own requests': all(k in _cmd for k in ['begin(markerBatch, for: self)','finish(markerBatch, for: self)','withTaskCancellationHandler(operation:', 'markerBatch.cancel()']) and 'running[ObjectIdentifier(vm)]' in _broker and 'batch.cancel()' in _broker and 'removeAll { $0.batchID == batch.id }' in _broker and has('src/ios/Agent/Chat/AIChatViewModel+BackgroundTask.swift','hasRunningPreviews(for: self)','cancelRunningPreviews(for: self)') and hashlib.sha256(_vm11.encode()).hexdigest() == '89168c6b58971cea9e3e94089bb9d10e16b99d5a3d290f345d321397500366de',
    'unlock lifts suspension for mounted pages, not just pending transitions': all(k in _in_chat for k in ['.onChange(of: previewBlocked) { _ in syncPageVisibility() }','lockStore.showPrivacyScreen || titleIsVisuallyLocked','if let page = fullPage ?? webSheet','if canPresentPage(page) { page.resume() } else { page.suspend() }','if !waitingForPageDismissal','guard canPresentPage(next) else { return }']) and '.play()' not in _page11,
    'new page acknowledges transition; ignore a delayed old detach': 'guard shown?.id == page.id' in _page11 and 'pendingPage?.fullScreen == page.fullScreen' in _page11 and 'other?.id != page.id' in _page11 and '.task(id: commandPreviewOwner)' in _in_chat and 'guard commandPreviewOwner == session' in _in_chat,
    'bookmarks belong to a live audio bubble, session and file': all(k in _audio for k in ['bookmarks[id] = nil','bookmarks[id] = Bookmark','playbackSession == session','row.session == session && row.url == url','saved.seconds < dur','saved?.playing != false','self.loadGeneration == ticket','rememberFloat()']) and has('src/ios/Views/Chat/SelectableMarkdownView.swift','gp.playbackSession == self.audioSession','gp.isActive(url: url, session: audioSession)'),
    'audio hold is balanced on pause, failed play, natural end and stop': _audio.count('suspendSilentAudioForMedia()')==1 and _audio.count('resumeSilentAudioForMedia()')==1 and 'guard p.play() else { releaseMedia(); return }' in _audio and 'guard mediaHeld else { return }' in _audio and 'releaseMedia()' in _timer11 and 'releaseMedia()' in _audio.split('private func stopInternal()',1)[1].split('private func startTimer()',1)[0],
})
# 116 sidebar: page the visible rows only; never the underlying membership.
_side12 = read('src/ios/Views/ContentView.swift')
_mark12 = _side12.split('private func menuUnread(',1)[1].split('private func wireMenuActions',1)[0]
_group12 = _side12.split('private func computeGroupedSessionIDs(',1)[1].split('folderGroups.append(g)',1)[0]
with (R/'src/ios/Localizable.xcstrings').open('rb') as stream:
    _labels12 = stream.read(12000).decode('utf-8',errors='ignore')
checks.update({
    'sidebar mark actions in all menu snapshots': _side12.count('unread: menuUnread(for:') == 3 and all(x in _side12 for x in ['actions.send(unread ? .markRead(key.sid) : .markUnread(key.sid))','setMenuUnread(false, for: sid)','setMenuUnread(true, for: sid)','let unread: Bool?']),
    'manual marks write only unread; reject stale child, draft and locked row': all(x in _mark12 for x in ['!Self.isNewSessionId(sid)','!searchLocks.appIsLocked','!searchLocks.showPrivacyScreen','!searchLocks.isLocked(sid)','!searchLocks.isVisuallyLocked(sid)','previous != unread','await ChatStore.shared.sessionRow(sid)','menuUnread(for: sid) == previous','sidebarBadgeStore.pushFront(.unread','sidebarBadgeStore.remove(.unread']) and _mark12.count('!row.isChild')==2 and 'clearAll' not in _mark12,
    'both read states translated': all(x in _labels12 for x in ['"Mark as Read"','"Mark as Unread"','标为已读','标为未读']),
    'ordinary page count and search pages separate in cache and button': all(x in _side12 for x in ['folderPages: pagesNormalList ? folderPages : [:]','searchFolderPages: isSearching ? searchFolderPages : [:]','selecting: isSelecting','revealIds: revealIds','isSearching ? $searchFolderPages : $folderPages','max(showing, pages.wrappedValue[fid] ?? 1) + 1']),
    'both sidebar layouts show more, retain selected or draft page': _side12.count('folderPageButton(fid, showing: group.pagesShown, remaining: group.hiddenByPage)')==2 and 'selectedSessionId, currentStackSessionId, pendingFolderDraft?.draftId' in _side12 and 'g.ids.lastIndex { revealIds.contains($0) }' in _group12 and 'visiblePages * 20' in _group12,
    'folded and bulk rows do not distort page counts': 'if !g.isCollapsed, !isSelecting' in _group12 and _group12.index('g.totalCount = m.count') < _group12.index('g.hiddenByPage = g.ids.count - shown') < _group12.index('g.ids = g.collapsedIds + g.ids') and 'g.askMemberIds = m.map' in _group12,
})
# Batch 13: return from a result, matched lines and privacy of group summaries.
_search13 = _side12.split('private func scheduleSearch()',1)[1].split('private func dismissSearch()',1)[0]
_after13 = _side12.split('private func scheduleOutgoingPreviewRefresh()',1)[1].split('private func handleSessionDidUpdate',1)[0]
with (R/'src/ios/Localizable.xcstrings').open('rb') as stream:
    _headers13 = stream.read(24000).decode('utf-8', errors='ignore')
checks.update({
    'keep visible message hit for a title match too': 'if !result.titleMatched' not in _search13 and 'if let snippet = result.matchSnippet, !snippet.isEmpty' in _search13 and 'previews[result.session.id] = snippet' in _search13 and '!locks.isVisuallyLocked(result.session.id)' in _search13 and _search13.count('query == input.wrappedValue') == 2,
    'compact search snapshots before explicit resign, no unconditional keyboard on pop': _side12.count('rememberSearchFocusBeforePush()'+chr(10)+'        searchFocused = false') == 2 and 'guard !isWideLayout, isSearching, searchRefocusOnReturn == nil' in _side12 and '.onAppear { searchBarAppeared() }' in _side12 and 'guard restore, !searchLocks.appIsLocked, !searchLocks.showPrivacyScreen' in _side12,
    'defer post-pop only and flush on dismiss or empty query': _after13.count('outgoingRefreshDeferredForSearch = true')==2 and _side12.count('flushRefreshDeferredForSearch()')==3 and 'guard outgoingRefreshDeferredForSearch else { return }' in _side12 and 'refreshSessionList()' in _side12.split('private func handleSessionDidUpdate',1)[1].split('private func refreshSessionRow',1)[0],
    'group subtitle uses latest row identity and hides locked title': 'g.summarySessionId = m.first?.id' in _side12 and 'let sid = group.summarySessionId,' in _side12 and '!searchLocks.isVisuallyLocked(sid)' in _side12.split('let sid = group.summarySessionId,',1)[1][:175],
    'group count and group edit labels present in source and catalogue': all(t in _side12 and t in _headers13 for t in ['matches hidden','matching chats','Edit Group']) and 'if isSearching, group.isCollapsed, group.totalCount > 0' in _side12,
})
# 14: attribution, late commands and propagation. Actual statements are
# executed on an in-memory fixture in test_chat_folder_configuration_160651.
_store14 = read('src/ios/Agent/Chat/ChatStore.swift')
_menu14 = _side12.split('private func automaticMenuFolder(',1)[1].split('private func menuUnread(',1)[0]
_undo14 = _store14.split('func removeAutomaticFiling(', 1)[1].split('func setFolderIfUnfiled(', 1)[0]
_emit14 = read('src/ios/Agent/Sync/V2/SyncedTypes.swift')
_ingest14 = read('src/ios/Agent/Sync/V2/ChatStoreSyncHydrators.swift')
_offer14 = read('src/ios/Agent/Chat/AIChatViewModel+TitleGeneration.swift').split('let applied = await ChatStore.shared.setFolderIfUnfiled',1)[1][:380]
checks.update({
    'legacy rows have no assumed origin; list and detail decode at appended indexes': all(x in _store14 for x in ['column: "folder_source", definition: "TEXT"','var folderSource: String?', 'FolderSource.normalized(Self.colTextOpt(stmt, 19))','FolderSource.normalized(Self.colTextOpt(stmt, 11))','lhs.folderSource == rhs.folderSource','raw == manual || raw == auto ? raw : nil']),
    'only auto rows offer the shortcut, never child, draft or locked': all(x in _menu14 for x in ['!Self.isNewSessionId(sid)','!row.isChild','row.isAutoFiled','!searchLocks.appIsLocked','!searchLocks.showPrivacyScreen','!searchLocks.isLocked(sid)','!searchLocks.isVisuallyLocked(sid)']) and 'folderId != nil && folderSource == FolderSource.auto' in _store14,
    'three snapshots keep the exact folder and recheck it on dispatch': _side12.count('automaticFolder: automaticMenuFolder(for:')==3 and all(x in _side12 for x in ['lhs.session.folderSource == rhs.session.folderSource','if let folder = key.automaticFolder','actions.send(.removeAutoFiling(key.sid, folder))','automaticMenuFolder(for: sid) == folder','removeAutomaticFiling(sessionId: sid, expectedFolder: folder)','Text("Added by Auto-Grouping")']),
    'remove uses a conditional write before cache invalidation and dirty tracking': "WHERE id = ? AND folder_id = ? AND folder_source = 'auto' AND parent_session_id IS NULL" in _undo14 and _undo14.index('sqlite3_changes(db) == 1') < _undo14.index('invalidateSessionListCache()') < _undo14.index('markDirty('),
    'automatic grouping validates destination and refreshes only after success': 'EXISTS (SELECT 1 FROM folders WHERE id = ?1)' in _store14 and 'if applied {' in _offer14 and 'post(name: .sessionDidUpdate, object: sessionId)' in _offer14 and _store14.count('SET folder_id = NULL, folder_source = NULL WHERE folder_id = ?')==2,
    'optional origin round-trip preserves old V2 clients': all(x in _emit14 for x in ['var folderSource: String?', 'F.optionalString("folderSource"','folderSource: s.folderId == nil ? nil : FolderSource.normalized(s.folderSource)']) and all(x in _ingest14 for x in ['record.fields["folderSource"] != nil','remoteHasFolderSourceField: folderSourcePresent','remoteFolderSource: folderSource']),
    'source follows winning group; stale same-group auto cannot replace manual': all(x in _store14 for x in ['remoteFolderId == folderNow','if folderNow != folderBefore { return nil }','!remoteIsNewer, folderBefore == folderNow, sourceNow == FolderSource.manual','wanted == FolderSource.auto { return }','remoteUpdated > $0']),
    'restore validates origins on new and existing rows': _store14.count('session.folderId == nil ? nil : FolderSource.normalized(session.folderSource)')==2 and 'bindText(up, 11, session.folderId' in _store14 and 'bindText(ins, 13, session.folderId' in _store14,
})
_filing15 = read('src/ios/Agent/Chat/AIChatViewModel+TitleGeneration.swift')
_drag16 = _side12.split('private func sidebarMovable(',1)[1].split('private func automaticMenuFolder(',1)[0]
_ticket16 = _side12.split('private final class SidebarDragTickets:',1)[1]
checks.update({
    'titles are optional and sharing is off until enabled': '@AppStorage("grouping.shareTitleExamples") private var shareTitleExamples = false' in _side12 and 'bool(forKey: "grouping.shareTitleExamples")' in _filing15 and 'CASE WHEN ?1 THEN title ELSE' in _store14,
    'bounded official formatter is shared by manual and automatic paths': all(x in _filing15 for x in ['titlesPerFolder = 5','fetchPerFolder = 12','titleLimit = 40','maxFolders = 10','exampleCharBudget = 1000','FolderOfferFormat.lines(folders: candidates','buildFolderOfferContext(excluding: selected, automatic: false)']) and _filing15.count('automatic: true)')==2,
    'validate privacy at query and candidate send; accept only offered id': all(x in _filing15 for x in ['ids.union(SessionLockStore.shared.lockedSessionIds)','ids.isDisjoint(with: locks.lockedSessionIds)','includeExamples && useFilingExamples','EnvVarRedactor.redactIfEnabled','folder.id == expected','folder.id == offered','!offer.hasExamples || useFilingExamples']) and _filing15.count('filingOfferValid(offer)') >= 5,
    'three local row sources and two destinations keep old menu': _side12.count('.onDrag { sidebarDrag(')==3 and _side12.count('.onDrop(of: [SidebarDragTickets.typeIdentifier]')==2 and _side12.count('SessionContextMenu(')==3,
    'drag payload private, expiring, consumed once': all(x in _ticket16 for x in ['visibility: .ownProcess','completion(token, nil)','data.count == 16','data == ticket.token','lifetime = 30','invalidate()']) and 'completion(session' not in _ticket16,
    'inactive, locked, draft, child, stale moves not accepted': all(x in _drag16 for x in ['!isSelecting','AppLifecycle.isActive','!Self.isNewSessionId(id)','!searchLocks.isLocked(id)','!row.isChild','items.count == 1','dragTickets.consume(data)','row.folderId == move.sourceFolder']) and _side12.count('dragTickets.invalidate()') >= 5,
})
# 17: scoped file drops stay separate from both normal sharing and local moves.
_files17 = _side12.split('private enum SidebarDroppedFiles {',1)[1].split('final class SidebarFileInbox:',1)[0]
_inbox17 = _side12.split('final class SidebarFileInbox:',1)[1]
_route17 = _side12.split('private func mayReceiveFolderFiles(',1)[1].split('private func acceptSidebarMove(',1)[0]
_take17 = _in_chat.split('private func injectFolderDropIfNeeded()',1)[1].split('private func injectPendingShareIfNeeded()',1)[0]
_create17 = read('src/ios/Agent/Chat/AIChatViewModel+Persistence.swift').split('private func createDraftSession()',1)[1].split('mountMinis(for:',1)[0]
checks.update({
    'internal drag still wins, file drop applies to group headers and both row layouts': _route17.index('acceptSidebarMove(providers, to: folder)') < _route17.index('providers.filter(SidebarDroppedFiles.accepts)') and _side12.count('return acceptFolderDrop(providers, folder: fid)') == 3 and 'isTargeted: sidebarTarget("")' in _side12 and 'acceptSidebarMove(providers, to: nil)' in _side12,
    'files, scoped URLs and photo fallback never consume their source': all(x in _files17 for x in ['!t.conforms(to: .plainText)','loadFileRepresentation(forTypeIdentifier:', 'startAccessingSecurityScopedResource()', 'isRegularFile == true', 'isSymbolicLink != true', 'AttachmentBatchProcessor.copyUnique', 'loadObject(ofClass: UIImage.self)', 'gate.claimCallback()', 'if !gate.finish(.file(item))']) and 'removeItem(at: source' not in _files17 and 'progress = provider.loadItem(' not in _files17,
    'mixed drops prefer the file to an inline text preview': 'let type = preferredType(provider)' in _files17 and '|| preferredType(provider) != nil' in _files17 and 't.conforms(to: .pdf)' in _files17 and 'return ext.isEmpty ? nil : text' in _files17 and 'provider.registeredTypeIdentifiers.first' not in _files17,
    'batch timeout, stale callbacks and target deletion fail closed': all(x in _inbox17 for x in ['self.generation == ticket, self.loading != nil', 'DispatchTime.now() < deadline', 'loading?.cancel()', 'Self.discard(batch)', 'groups.contains(where: { $0.id == folder })', 'self.pending?.draft == draft', 'guard !batch.isEmpty']) and _side12.count('folderInbox.invalidate()') >= 6,
    'draft matches both ids, active and one-shot only': _side12.count('initialFolderId: initialFolderId(forDraft: id), folderInbox: folderInbox')==2 and 'delivery.draft == draft, delivery.folder == folder' in _inbox17 and 'pending = nil' in _inbox17.split('func take(',1)[1].split('return delivery',1)[0] and 'vm.sessionId == nil, !isReadOnly, remoteDeviceId == nil' in _take17,
    'appends to composer without sending, clearing attachments or retargeting shares': 'vm.attachments.append(contentsOf: ordinary)' in _take17 and all(x not in _take17+_route17 for x in ['.send(','.sendMessage(', 'consumeBuffer(', 'storeBuffer(', 'setBufferTarget(', 'vm.attachments =']) and 'shareCoordinator.pendingShareBuffer == nil' in _route17 and 'shareCoordinator.pendingShareBuffer == nil' in _take17,
    'provider exports require a choice and cache handoff': 'Self.providerExportJSON(at: file.cacheURL)' in _take17 and 'staged: file' in _take17 and 'vm.attachments.append(staged)' in _in_chat and 'interactiveDismissDisabled(item.staged != nil)' in _in_chat,
    'user-created folder drafts use manual origin before first mount': 'setInitialFolderIfUnfiled(folderId, forSession: session.id)' in _create17 and 'setInitialFolderIfUnfiled(pending.folderId, forSession: newId)' in _side12 and "folder_source = 'manual'" in _store14.split('func setInitialFolderIfUnfiled(',1)[1].split('return changed',1)[0],
})
# Batch 18: count the actual wire representation without changing what is sent.
_policy18 = read('src/ios/Agent/Chat/ContextPolicy.swift')
_part18 = _policy18[_policy18.index('    static func estimateTokens(_ text: String)'):_policy18.index('    static func estimateFixedTokens(')]
_prov18 = read('src/ios/Providers/AgentProvider.swift')
_comp18 = read('src/ios/Agent/Chat/AIChatViewModel+Compaction.swift')
_back18 = _vm18.split('func applyFallbackSwitch()',1)[1].split('await applyFallbackSwitch()',1)[0]
_replay18 = _policy18.split('static func replayCalibration(',1)[1].split('return state',1)[0]
_reader18 = _files17.split('static func startRead(',1)[1].split('static func collect(',1)[0]
checks.update({
    '1.16 text, escaping, tool IDs and message estimator match pinned reference': hashlib.sha256(_part18.encode()).hexdigest() == 'bdf223d6d8d2445c5726cc5ac286b8619258d73e811564c6173fde0181cd6de4',
    'reasoning field present vs absent is reflected in estimate and cache': all(x in _part18 for x in ['includeReasoning && msg.role == .assistant','msg.reasoningContent != nil','if includeReasoning { shape','echoesField ? reasoningFieldOverhead : 0','argumentFingerprint(input)']),
    'provider requirement, conservative default, multi-key delegate and exact exceptions': _prov18.count('func echoesReasoningContent(thinkingLevel: ThinkingLevel) -> Bool') == 5 and all(x in _prov18 for x in ['baseline.echoesReasoningContent(thinkingLevel: thinkingLevel)','provider.usesChatCompletionsAPI && !(provider.isMistral || provider.isCerebras)','model.interleavedReasoningField != nil','!provider.isOfficialAnthropicEndpoint']),
    're-evaluate on entry, switch, loop and fallback; refresh inner retry budget': _vm18.count('contextEchoesReasoning = provider.echoesReasoningContent(')==4 and _back18.index('activeModel = newEntry.model') < _back18.index('contextFixedTokens = ContextSizeMeter.estimateFixedTokens') < _back18.index('dispatchInputTokens = recordContextDispatch('),
    'same model gate at measurement and dispatch; consistent before and after': all(x in _comp18 for x in ['includeReasoning: model == contextMeterModelId && contextEchoesReasoning','includeReasoning: modelId == contextMeterModelId && contextEchoesReasoning','contextMeterModelId = nil']) and _vm18.count('includeReasoning: compareReasoning')==2,
    'warm-up uses the same route for the tail, total and individual sizes': all(x in _comp18.split('func trimWarmUpToFit(',1)[1].split('return (Array(warmUp.dropFirst(drop)), true)',1)[0] for x in ['let echo = entry.model.id == contextMeterModelId && contextEchoesReasoning','estimateTokens(rest, includeReasoning: echo)','estimateTokens(warmUp, includeReasoning: echo)','estimateTokens(message: $0, includeReasoning: echo)','if case .toolResult = $0 { return true }']),
    'calibration version saved on the paired measurement and decoded optionally': 'turnUsage.estimatorVersion = ContextSizeMeter.estimatorVersion' in _vm18 and 'estimatorVersion: usage.estimatorVersion' in _store14 and 'var estimatorVersion: Int? = nil' in _store14 and has('src/ios/Agent/Chat/AIChatViewModel+Persistence.swift', 'estimatorVersion: $0.estimatedRequestTokens > 0 ? $0.estimatorVersion : nil') and 'estimatorVersion: usage.estimatorVersion' in _comp18,
    'reject incompatible calibration before fixed or ratio is read': 'guard s.isCurrent else { continue }' in _replay18 and _replay18.index('guard s.isCurrent') < _replay18.index('calibrationRatio(') < _replay18.index('state.fixedTokens = s.fixedTokens') and '(estimatorVersion ?? 1) >= ContextSizeMeter.estimatorVersion' in _policy18,
    'file reads start on the drop stack, not in the waiting task': _inbox17.index('let reads = providers.map { SidebarDroppedFiles.startRead($0) }') < _inbox17.index('loading = Task') < _inbox17.index('await SidebarDroppedFiles.collect(reads)') and 'await ' not in _reader18 and all(x in _reader18 for x in ['loadFileRepresentation(', 'provider.loadItem(', 'loadObject(ofClass: UIImage.self)']),
    'cancel every pending read and drain completed files in source order': all(x in _files17 for x in ['for gate in reads {','await gate.wait() { files.append(item) }','for gate in reads { gate.finish(.failed, cancelling: true) }','gate.armTimeout(after: 55','if !gate.finish(.file(item))']) and 'failed: reads.count - batch.count' in _inbox17 and 'Self.discard(batch)' in _inbox17,
})
checks.update({
    'calibration upper bound matches 116 and compact reload avoids stale usage': 'calibrationRange: ClosedRange<Double> = 0.8...8.0' in _policy18 and has('src/ios/Agent/Chat/AIChatViewModel+Persistence.swift','if seedContextCalibration() || cachedLatestMarker != nil'),
    'inner retries budget against new transport and its actual prompt': all(x in fallback_source for x in ['if currentEntryId != activeEntryId {','candidateInputTokens = fallbackInputEstimate(provider: currentProvider','history: requestMessages, prompt: currentSystemPrompt','nextInputTokens = fallbackInputEstimate(provider: nextProvider','lastContextTokens: nextInputTokens,','contextCalibrationRatio(for: model.id)']) and fallback_source.count('lastContextTokens: candidateInputTokens)') == 2,
})
_img19 = read('src/ios/Agent/Chat/AIChatViewModel+RequestBudget.swift')
_copy19 = between(_img19, '    func applyRequestImageBudget(', '    static func sentImageStats(')
_retry19 = between(vm_source, 'func recoverOrdinary(', 'let stream: AsyncThrowingStream<AgentStreamEvent, Error>')
_window19 = between(fallback_source, 'func imageWindowOpen(', 'func imageRetryCurrent(')
_wire19 = between(fallback_source, 'func streamWithGroupFallback(', 'let stream = try await ProviderTurnRun.$current.withValue')
checks.update({
    'image limits use the 116 ladder and strictly smaller sent bytes': all(x in _policy18 for x in ['[8 * 1024 * 1024, 2 * 1024 * 1024, 0]', '[2 * 1024 * 1024, 512 * 1024]', '$0 < cap && $0 < sent.largestBytes', '$0 < current.totalBytes && $0 < sent.bytes']),
    'size refusals distinguish numeric byte evidence and context or rate limits': all(x in _policy18 for x in ['hasExplicitByteCount(lower)', 'isContextOverflow(text) ||', 'neverSizeStatuses.contains(status)', '401, 403, 404, 408, 429', 'too many requests', 'if status == 413 { return .payload }']),
    'wire charges base64 and drops by position, never bridged object identity': 'ObjectIdentifier' not in _img19 and all(x in _img19 for x in ['images.indices.reversed()', 'min(estimatedBase64Length(img.data.count), kPerImageMaxBytes)', 'effective <= imageCap', 'effective <= maxBytes - kept', 'refs.enumerated()', 'for (id, ref) in group']),
    'preserve history and tool-result metadata on elision': 'agentHistory' not in _copy19 and all(x in _copy19 for x in ['var mutated = messages', 'id: id, name: name, content: newContent', 'isError: isError, imageData: nil','pageURL: pageURL, imageLinuxPath: imgLinuxPath', 'isOffloadReadback: isReadback', 'mutated[mi].parts = newParts']),
    'direct request snapshot is after provider count filtering and before event reset': _wire19.index('Self.limitedMessages(messages') < _wire19.index('step.images.firstSent = requestMessages') < _wire19.index('turnRun.beginStream()') and 'activeGroupId == nil' in _wire19 and 'imageRetryCurrent(step, attempt: original' in _wire19,
    'size wait vetoes metadata, tool, cancellation and replay changes': all(x in _window19 for x in ['!receipt.received','!receipt.unsafe','!receipt.ended','!run.hasStreamEvents()', '!attempt.endpoint.didCorrectEndpoint', '!run.hasCorrectedToolTail()', '!run.hasSpentRecovery()', '!run.isRewritingStream()', '!commandCancelledByUser', 'ordinaryOwner(step, run: run)']),
    'focus changes invalidate even a quick switch back': 'if focusedSession != newValue' in vm_source and 'focusGeneration &+= 1' in vm_source and 'step.imageFocus == Self.imageFocus(for: step.session)' in _window19 and 'cause == .imageSize, !imageWindowOpen(' in ordinary_wait,
    'one retry, no stacked capacity or legacy retry': 'cause == .imageSize ? 1 : Self.retryDelays.count' in ordinary_wait and 'step.images.refusedAttempt == nil' in _retry19 and 'ordinaryResends == 0, !taskBudget.hasOrdinaryRetries' in _retry19 and vm_source.count('guard step?.images.refusedAttempt == nil else { throw rejection }')==2,
    'only a reduced copy may be retried': all(x in _retry19 for x in ['Self.imageRefusal(error)', 'let sent = step.images.firstSent', 'applyRequestImageBudget(sent, maxBytes: reduction.totalBytes', 'perImageMaxBytes: reduction.perImageBytes', 'Self.sentImageStats(smaller).bytes < Self.sentImageStats(sent).bytes', 'contextHistory = smaller','recordContextDispatch(history: smaller']) and not any(x in _retry19 for x in ['agentHistory =', 'sendMessage(', 'executeTool(', 'continue loopLabel']),
})
# Image format normalization is per position, before the wire budget and
# independent of the selected provider. Source checks, not execution of ImageIO.
def gate20_checks(images, codec, tools, takeover):
    plan = between(images, 'private static func planRequestBudget(', 'static func elidedImagePlaceholder(')
    gate = between(images, '// BEGIN ModelImageGate', '// END ModelImageGate')
    rewrite = between(images, 'func applyRequestImageBudget(', 'static func sentImageStats(')
    def ordered(src, *pieces):
        pos = 0
        for piece in pieces:
            i = src.find(piece, pos)
            if i == -1: return False
            pos = i + len(piece)
        return True
    return {
        'gate rejects unreadable and empty source before building any model input': ordered(gate, 'guard !data.isEmpty', 'CGImageSourceCreateWithData', 'conforms(to: .image)', 'CGImageSourceGetStatusAtIndex', '== .statusComplete', 'if reasons.isEmpty'),
        'gate supports only complete upright small JPEG/PNG unchanged': ordered(gate, 'format != .jpeg && format != .png', 'max(w, h) > maxLongEdge', 'data.count > maxBytes', 'orientation != 1', '!hasEndMarker(data, format)', 'if reasons.isEmpty', 'kind: .original, data: data') and 'static let maxLongEdge = 2000' in gate,
        'gate respects HEIC main frame, GIF first frame and EXIF during sampling': all(x in gate for x in ['format == .gif ? 0 : CGImageSourceGetPrimaryImageIndex(src)', 'kCGImageSourceSubsampleFactor', 'kCGImageSourceCreateThumbnailWithTransform: true','kCGImageSourceShouldCache: false', 'kCGImageSourceThumbnailMaxPixelSize: maxPixelSize']),
        'gate tries PNG with alpha first then flattened JPEG; both strictly bounded': ordered(gate,'if keepAlpha,','png.count <= maxBytes','flattenedOnWhite(thumb)','jpeg.count <= maxBytes','return failed("the image could not be compressed'),
        'gate cache includes limit, digest and version and retains no original bytes': all(x in gate for x in [r'v\(version)|\(maxBytes)|\(sha256Hex(data))', 'Result(kind: .original, data: nil', 'c.totalCostLimit = 24 * 1024 * 1024', 'lastThumb = nil']),
        'gate charges only prepared bytes, retains admitted replacements only': ordered(plan,'images.indices.reversed()', 'ModelImageGate.prepare(source.data, maxBytes: rawLimit)', 'guard let data = ready.data, let mime = ready.mimeType', 'failed[id] = ready.reason', 'let img = BudgetImage(data: data', 'estimatedBase64Length(img.data.count)', 'effective <= imageCap', 'kept += effective','source.mimeType != mime','replacements[id] = img'),
        'gate failures and MIME changes survive even when nothing was dropped': 'droppedCount > 0 || !replacements.isEmpty || !failed.isEmpty' in images and ordered(rewrite,'guard plan.mutated','if let image = plan.replacements[id]', 'imageData: image.data, imageMimeType: image.mimeType', 'if let reason = plan.failed[id]', 'ModelImageGate.failurePlaceholder', 'imageData: nil, imageMimeType: nil', 'guard plan.droppedCount > 0 else { return mutated }'),
        'gate keeps original path and tool pairing through conversions': all(x in rewrite for x in ['ensureSpillover(ref.image.data','id: call, name: name, content: content, isError: isError','pageURL: pageURL, imageLinuxPath: lp, isOffloadReadback: readback','linuxPath: image.linuxPath']),
        'gate leaves uploads intact, limits only actual images and checks cancellation': ordered(codec, 'guard attachment.kind == .image else { continue }', 'batch.inlinedImages < inlineLimit','Data(contentsOf: destination, options: .mappedIfSafe)','ModelImageGate.prepare(bytes, maxBytes: rawTarget)', 'try check()', 'inlineBase64 <= messageBase64Limit - cumulativeBase64'),
        'gate read_image uses real MIME for native and vision description': ordered(tools, 'await AttachmentImageCodec.analyzeForRead(', 'try Task.checkCancellation()', 'sessionId == imageOwner','toolImageMimeType = analysis.mimeType','VisionGroupResolver.describe(', 'mimeType: analysis.mimeType') and 'let image = ModelImageGate.prepare(data, maxBytes: maxBytes)' in codec,
        'gate browser keeps original but returns only checked bytes': ordered(tools, 'await AttachmentImageCodec.modelImage(data,','try Task.checkCancellation()', 'sessionId == imageOwner', 'toolImageData = prepared.data','toolImageMimeType = prepared.mimeType','data.write(to: persistPath)','ModelImageGate.failurePlaceholder'),
        'gate takeover rejects late completion before saving or appending': ordered(takeover,'owner: imageOwner', 'await AttachmentImageCodec.modelImage(data,', 'guard !Task.isCancelled, !userDidCancel, imageOwner == sessionId', 'data.write(to: persistPath)', 'if let image = prepared.data, let mime = prepared.mimeType', 'ModelImageGate.failurePlaceholder','agentHistory.append(msg)'),
    }
checks.update(gate20_checks(_img19, read('src/ios/Agent/Chat/AttachmentProcessing.swift'),
                            read('src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift'),
                            read('src/ios/Agent/Chat/AIChatViewModel+BackgroundTask.swift')))
# Retry details are a presentation of one live trace, not a new history store.
def retry_details21(chat, fallback, footer):
    enter = between(chat, '.onReceive(vm.retryDetailsRequested)', '.sheet(item: $helperSheetTarget)')
    sheet = between(chat, 'private struct RetryDetailsSheet:', 'private struct RetryDetailsRow:')
    row = chat.split('private struct RetryDetailsRow:', 1)[1]
    trace = between(fallback, 'final class ChatRetryTrace:', 'private func retryDisplayName(')
    return {
        'retry details bound to the original run and session': all(t in enter for t in ['scenePhase == .active', 'isChatViewVisible', '!lockStore.isVisuallyLocked(sid)', '!lockStore.isLocked(sid)', 'vm.retryTrace === trace', '!trace.ended', 'RetryDetailsPresentation(session: sid, trace: trace)', 'trace: item.trace, session: item.session, vm: vm']) and 'retryDetails = nil' in chat,
        'retry details hide metadata with content': all(t in sheet for t in ['phase == .active', '!vm.isLoadingSession', 'vm.sessionId == session', 'activeSessionId == session', 'privacy.appIsLocked','privacy.showPrivacyScreen','privacy.isVisuallyLocked(session)','privacy.isLocked(session)']) and 0 <= sheet.find('if hidden') < sheet.find('trace.events.isEmpty') < sheet.find('Int64(trace.events.count)'),
        'retry details keep final outcome and reject late events': all(t in trace for t in ['@Published private(set) var ended = false', 'guard !ended else { return }', 'guard !ended, let i', 'events[i].outcome == .pending','resolve(cancelled ? .unfinished : .failed)', 'ended = true']) and 'if trace.ended' in sheet and 'This generation has ended.' in sheet and 'vm.retryTrace' not in sheet,
        'retry details show status, model switch, timestamp, and planned not elapsed seconds': all(t in row for t in ['Attempt %lld of %lld', 'Planned wait: %lld s','HH:mm:ss','Model: %@','Switched to: %@','Text(verbatim: event.reason)','case .autoRetry:', 'case .streamInterrupted:', 'case .modelSwitch:', 'case .emptyResponse:', 'case .pending:', 'case .failed:', 'case .succeeded:', 'case .unfinished:']) and 'Waited %lld' not in row,
        'retry details stay accessible and do not retry': 'accessibilityHint(Text(AppLocalized("Retry details")))' in footer and 'No retries so far in this run.' in sheet and 'NavigationView {' in sheet and '.textSelection(.enabled)' in row and not any(x in sheet+row for x in ['.sendMessage(', 'UserDefaults.', 'ChatStore.', 'retryDetailsRequested.send', 'Task {']),
    }
checks.update(retry_details21(read('src/ios/Views/Chat/AIChatView.swift'), fallback_source, footer_source))
# Keep the existing floating-window/compaction guards and test the replacement
# route itself; a navigation row must not become a second preference editor.
from test_compaction_settings_navigation_20261231 import navigation_checks
checks.update(navigation_checks(read('src/ios/Views/ContentView.swift')))
for name, ok in checks.items():
    print(('PASS' if ok else 'FAIL') + ' ' + name)
print(f'checks={len(checks)} passed={sum(checks.values())} failed={len(checks)-sum(checks.values())}')
raise SystemExit(0 if all(checks.values()) else 1)
