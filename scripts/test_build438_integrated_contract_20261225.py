#!/usr/bin/env python3
"""Integrated build438 source-wiring contract. Static only; not an Apple build."""
from pathlib import Path
import json

R = Path(__file__).resolve().parents[1]
I = R / 'src/ios'
def read(p): return (R / p).read_text()
def has(p, *needles):
    s = read(p)
    return all(n in s for n in needles)

pbx = read('src/ios/Minis.xcodeproj/project.pbxproj')
APP_FEATURE_SWIFT = [
    'src/ios/Agent/Chat/AlwaysOnController.swift',
    'src/ios/Agent/Chat/IdleTimerLease.swift',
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
checks = {
    'build438 repair commit is a fresh overlay above the published candidate': manifest['build'] == 438 and manifest['parent'] == 'ed079f32af1dd6552a053ddd5c09cfa49898535e' and len(manifest['files']) == 4634,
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
}
for name, ok in checks.items():
    print(('PASS' if ok else 'FAIL') + ' ' + name)
print(f'checks={len(checks)} passed={sum(checks.values())} failed={len(checks)-sum(checks.values())}')
raise SystemExit(0 if all(checks.values()) else 1)
