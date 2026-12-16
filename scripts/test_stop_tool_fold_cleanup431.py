from pathlib import Path
import re
R=Path(__file__).resolve().parents[1]/'src/ios'
VM=(R/'Agent/Chat/AIChatViewModel.swift').read_text()
LIST=(R/'Agent/MessageList/CollectionViewMessageListV3.swift').read_text()
# Stop sets idle before the cancellation cleanup finishes; cleanup must publish only
# after the candidate's terminal tool states are written.
assert 'let toolFoldCleanupSignal = PassthroughSubject<(String?, UUID), Never>()' in VM
clean=VM.split('private func handleUserCancelledCleanup() {',1)[1].split('\n    ///',1)[0]
assert 'let stoppedSession = sessionId' in clean
assert 'defer {' in clean and 'toolFoldCleanupSignal.send((stoppedSession, last.id))' in clean
send = 'toolFoldCleanupSignal.send((stoppedSession, last.id))'
def validate(body, ui):
    # Swift registers defer before either branch, then runs it on scope exit.
    code = re.sub(r'//[^\n]*', '', body)
    guard = code.index('messages.lastIndex(where: { $0.role == .assistant })')
    scheduled = re.search(r'let stoppedSession = sessionId\s+defer\s*\{\s*' + re.escape(send) + r'\s*\}', code)
    assert scheduled and code.count(send) == 1
    branch = code.index('if lastHistoryIsToolResult {')
    split = code.index('last.blocks.removeAll { block in', branch)
    assert guard < scheduled.start() < scheduled.end() < branch < split
    assert 'block.toolStatus = .cancelled' in code[branch:split]
    assert 'block.toolStatus = .cancelled' in code[split:]
    sink = ui.split('vm.toolFoldCleanupSignal',1)[1].split('.store(in:',1)[0]
    action = sink.index('self.resnapshotIfToolFoldsChanged(')
    for check in ['.receive(on: DispatchQueue.main)', 'self.vm === vm', 'vm.sessionId == stopped.0', 'vm.messages.contains(where: { $0.id == stopped.1 })', 'else { return }']:
        assert check in sink[:action]
validate(clean, LIST)
for a,b in [(clean.replace('defer {','do {'), LIST), (clean.replace('block.toolStatus = .cancelled','break',1), LIST), (clean,LIST.replace('self.vm === vm','true')), (clean,LIST.replace('vm.sessionId == stopped.0','true')), (clean,LIST.replace('$0.id == stopped.1','true'))]:
    try: validate(a,b)
    except AssertionError: continue
    raise AssertionError('accepted unsafe cleanup')
# The loop cancellation fallback covers cancellation before normal request-end signalling.
assert 'if Task.isCancelled {' in VM
assert 'toolFoldCleanupSignal.send((foldLoopSession, runMsgId))' in VM
# Consumer checks both VM identity and session/message identity before rebuilding.
assert 'self.vm === vm' in LIST and 'vm.sessionId == stopped.0' in LIST
assert 'vm.messages.contains(where: { $0.id == stopped.1 })' in LIST
assert 'resnapshotIfToolFoldsChanged(caller: "toolFold-cancelCleanup")' in LIST
print('STOP_FOLD_CLEANUP_SOURCE_PASS terminal-after-cancel and identity-gated resnapshot')
