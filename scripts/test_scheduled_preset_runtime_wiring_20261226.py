#!/usr/bin/env python3
"""Scheduled preset must execute only via its own envelope and normal tool stream."""
from pathlib import Path
R=Path(__file__).resolve().parents[1]
I=R/'src/ios'

def text(rel): return (R/rel).read_text()
def block(s, a, b):
    i=s.index(a); j=s.index(b,i+len(a)); return s[i:j]

vm=text('src/ios/Agent/Chat/AIChatViewModel.swift')
prompt=text('src/ios/Agent/Chat/AIChatViewModel+ProgrammaticPrompt.swift')
loop=block(vm,'stream = try await OrdinaryModelAttempt.open(ordinary, run: learnedRun) {','} catch let rejection as ProviderContextCapacityRejection')
pbx = text('src/ios/Minis.xcodeproj/project.pbxproj')
workflow = text('.github/workflows/openminis-app.yml')
checks={
 'submission requires same scheduled envelope job id before arming preset': 'callback.kind == .scheduled, callback.jobId == presetToolCall.jobId' in prompt,
 'queued preset is keyed by job id only after queue accepts its envelope': prompt.index('guard promptQueue.count == before + 1 else') < prompt.index('pendingPresetToolCalls[presetToolCall.jobId] = presetToolCall'),
 'failed queue envelope cleanup removes only its own prompt and bookkeeping': 'promptQueue.removeAll { $0.id == queuedId }' in prompt and 'silentQueuedPromptIds.remove(queuedId)' in prompt,
 'rejected idle send restores displaced preset rather than leaving ghost work': 'let displacedPreset = presetToolCall.flatMap { pendingPresetToolCalls[$0.jobId] }' in prompt and 'pendingPresetToolCalls[presetToolCall.jobId] = displacedPreset' in prompt,
 'preset is selected only at model request boundary and only on first attempt': 'ordinaryResends == 0, let preset = self.takePresetToolStream(tools: tools)' in loop,
 'envelope matcher consumes only pending ids appearing in trailing user text': 'ScheduledPresetToolCall.jobIdsToRun(' in prompt and 'pending: Set(pendingPresetToolCalls.keys)' in prompt and 'pendingPresetToolCalls.removeValue(forKey: jobId)' in prompt,
 'unsupported tool offered this turn does not synthesize a malformed call': 'tools.contains(where: { $0.name == name })' in prompt and 'guard !calls.isEmpty else { return nil }' in prompt,
 'synthetic call enters normal contentBlockStart/toolCallComplete stream': '.contentBlockStart(.toolUse(id: call.id, name: call.name))' in prompt and '.toolCallComplete(id: call.id, name: call.name, args: call.args, metadata: nil)' in prompt and '.done(stopReason: .toolUse)' in prompt,
 'normal stream event processor remains the consumer, with following iteration model-owned': 'processStreamEvents(' in vm and 'case .toolUse(let rawTuId, let name):' in text('src/ios/Agent/Chat/AIChatViewModel+SSEStream.swift'),
 'Stop removes only presets without a matching still-queued scheduled envelope': 'dropPresetsOfStoppedTurn()' in vm and 'queuedJobIds.contains($0)' in prompt and 'callback.kind == .scheduled' in prompt,
 'cancel/withdraw queued prompt reaps preset so it cannot leak into a later typed turn': 'dropPresetsOfStoppedTurn()' in text('src/ios/Agent/Chat/AIChatViewModel+Misc.swift') and 'pendingPresetToolCalls' in prompt,
 'scheduled new/follow-up/child fire pass preset request': text('src/ios/Agent/Jobs/ScheduledJobRunner.swift').count('presetToolCall: presetFor(job)') >= 3,
 'preset type is registered in the app target and scheduled regression runs in CI': 'ScheduledPresetToolCall.swift in Sources' in pbx and 'checks/test_scheduled_preset_contract.py' in workflow and 'scripts/test_scheduled_preset_runtime_wiring_20261226.py' in workflow and 'swift src/ios/MinisTests/Standalone/ScheduledJobPersistTests.swift' in workflow,
 'scheduled rerun explicitly does not attach a shell preset': 'a preset tool cannot be used with --target rerun' in text('src/ios/NativeOffloads/ScheduledOffloadBridge.swift'),
 'no direct process shell execution added to scheduled or chat preset path': 'Process()' not in prompt and 'executeCommand(' not in prompt,
}
for name, ok in checks.items(): print(('PASS ' if ok else 'FAIL ')+name)
print('checks=%d passed=%d failed=%d'%(len(checks),sum(checks.values()),len(checks)-sum(checks.values())))
raise SystemExit(0 if all(checks.values()) else 1)
