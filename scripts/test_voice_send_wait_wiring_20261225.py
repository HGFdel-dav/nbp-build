#!/usr/bin/env python3
"""Static wiring guards for deferred send while voice ASR is pending."""
from pathlib import Path
import hashlib

R=Path(__file__).resolve().parents[1]
I=R/'src/ios'
vm=(I/'Views/Chat/Voice/VoiceInputPanel.swift').read_text()
chat=(I/'Views/Chat/AIChatView.swift').read_text()
panel=(I/'Views/Chat/Voice/InlineVoiceInputView.swift').read_text()
pbx=(I/'Minis.xcodeproj/project.pbxproj').read_text()
workflow=(R/'.github/workflows/openminis-app.yml').read_text()

def block(text, marker, next_marker):
    a=text.index(marker); b=text.index(next_marker,a)
    return text[a:b]

finish=block(vm,'    func finishCaptureForSend(', '    private func concludeFinishForSend(')
conclude=block(vm,'    private func concludeFinishForSend(', '    func abandonFinishForSend(')
prepare=block(chat,'    private func deferSendUntilVoiceFinished()', '    private func performEnqueue(')
after=block(chat,'    private func submitAfterVoice()', '    private func performEnqueue(')
button=block(chat,'private struct ChatSendButton: View {', '\n}\n\n/// [T-ios-crash-objectdestroy-composer-uaf]')
# Exact official 1.16 waiting display (57175b9857, ChatSendButton.swift),
# normalized only for indentation and the merged child-state name. Not a UI render.
OFFICIAL_WAIT_SHA256='a85fc269a9e91e677123448c57f7ee099627818e52129a02aaab9e3eaa506f48'
def balanced(text, marker):
    if text.count(marker)!=1:return ''
    a=text.index(marker);depth=0;opened=False
    for i in range(a,len(text)):
        if text[i]=='{':depth+=1;opened=True
        elif text[i]=='}':
            depth-=1
            if opened and depth==0:return text[a:i+1]
    return ''

def official_waiting_presentation(candidate):
    body=balanced(candidate,'    var body: some View {')
    rows=[row.strip() for row in body.splitlines() if row.strip() and not row.lstrip().startswith('//')]
    if len(rows)<2 or rows[1]!='if voiceSendWaiting {':return False
    busy=balanced(body,'if voiceSendWaiting {')
    normalized='\n'.join(row.strip() for row in busy.splitlines() if row.strip() and not row.lstrip().startswith('//'))
    queue=body.find('} else if vm.isProcessing && canEnqueue {')
    return queue>body.find('if voiceSendWaiting {')>=0 and hashlib.sha256(normalized.encode()).hexdigest()==OFFICIAL_WAIT_SHA256

checks={
 'voice spoken-but-not-segmented blocks immediate send': 'var hasUntranscribedAudio: Bool' in vm and 'vad.isCapturing && speechAwaitingSegment' in vm and 'speechAwaitingSegment = true' in vm and 'speechAwaitingSegment = false' in vm,
 'a repeated tap cannot create another finish attempt': finish.index('guard !sendGate.isWaiting else') < finish.index('sendGate.begin()'),
 'stop capture flushes the tail without cancelling recognition work': 'private func stopCaptureForSend()' in vm and 'vad.flush()' in vm and 'flushPendingSegments()' in vm and 'finishCaptureForSend(completion:' in vm,
 'failure during this attempt prevents sending stale prior text': 'let failuresBefore = transcriptionFailureCount' in finish and 'transcriptionFailureCount > failuresBefore' in finish and 'transcriptionFailureCount &+= 1' in vm,
 'poll uses shared tested gate with settle and timeout': 'VoiceSendGate.verdict(' in finish and 'finishForSendTimeout: TimeInterval = 60' in vm and 'RunLoop.main.add(timer, forMode: .common)' in finish,
 'completion releases one gate before callback': 'guard sendGate.conclude(attempt) else { return }' in conclude and 'completion?(end == .send)' in conclude,
 'voice path defers send and uses post-ASR non-recursive continuation': 'finishCaptureForSend' in prepare and 'performSend(afterVoice: true)' in after and 'performEnqueue(afterVoice: true)' in after,
 'empty recognition cannot dispatch existing draft via the deferred path': 'let hasText = !vm.inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty' in after and 'hasText || hasReadyAttachment' in after,
 'send button keeps the exact official non-interactive waiting display': official_waiting_presentation(button),
 'cancel/edit/restart/leave fences revoke pending send': all(x in vm for x in ['abandonFinishForSend(.cancelled)','abandonFinishForSend(.textEdited)','abandonFinishForSend(.recordingRestarted)','abandonFinishForSend(.voiceDismissed)']) and 'voiceVM.abandonFinishForSend(.chatLeft)' in chat,
 'gate is compiled once and its native test runs in full CI': pbx.count('A43800000000000000000001 /* VoiceSendGate.swift in Sources */ =')==1 and pbx.count('A43800000000000000000002 /* VoiceSendGate.swift */ =')==1 and pbx.count('A43800000000000000000001 /* VoiceSendGate.swift in Sources */,')==1 and 'swift src/ios/MinisTests/Standalone/VoiceSendGateTests.swift' in workflow,
 'voice UI tells the user why sending is pending': 'Transcribing, then sending…' in panel,
}
for label,ok in checks.items(): print(('PASS' if ok else 'FAIL')+' '+label)
print('checks=%d passed=%d failed=%d'%(len(checks),sum(checks.values()),len(checks)-sum(checks.values())))
raise SystemExit(0 if all(checks.values()) else 1)
