#!/usr/bin/env python3
"""Source contracts + deliberately broken source variants; NOT Swift runtime proof."""
from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parents[1]
PATHS = {
    'signal': 'src/ios/MiniSightSignal.swift',
    'permission': 'src/ios/Views/Settings/PluginDevView.swift',
    'approval': 'src/ios/Views/Chat/MCPApprovalDialog.swift',
    'tools': 'src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift',
    'page': 'src/ios/Views/MCP/MCPIntegrationsView.swift',
    'old': 'scripts/test_mcp_builtin_and_workflow.py',
}

# Build 430 intentionally retires the custom control. Keep this gate in
# both CI modes and verify the shared execution path, including regressions.
PATHS.update(bridge='src/ios/Views/Settings/MiniSightConfirm.swift',
             adapter='src/ios/MiniSightHostAdapter.swift')
BANNED=('HostAccessPermission', 'MiniSightConfirmBridge', 'MCPApprovalDialog',
        'mcpApprovalGateAllows', 'MiniSightHostAdapter.confirm', 'hostCommandAnalysis',
        'needsHostApproval', 'permissions.hostAccess', 'permissions.mcpRunCommand',
        'showRunCommandWarning', '终端命令始终允许', '允许 AI 操作手机',
        'isMCPRunCommandOnly', 'confirm-result.txt', 'com.openminis.minisight.confirm',
        'pendingApproval)', 'autoApproveMCPRunCommand', 'individuallyApprovedHostCommand')
ORDER=('try Task.checkCancellation()', 'if self.userDidCancel { throw CancellationError() }',
       'MiniSightSignal.shouldSignal(tool: tu.name, args: argsJson)',
       'MiniSightSignal.shared.begin(phase: .waiting',
       'defer { if let sightToken { MiniSightSignal.shared.end(sightToken) } }',
       'OffloadPermissionManager.extractOffloadCommand(from: command)',
       'await OffloadPermissionManager.shared.checkPermission(',
       'for: offloadCmd, sessionId: self.sessionId, fullCommand: command',
       'if case .denied(let msg) = permResult {', 'toolOutput = msg', 'toolSuccess = false', 'break',
       'if delay > 0 {', 'if commandCancelledByUser || Task.isCancelled {',
       'throw CancellationError()', 'try await Task.sleep(',
       'if commandCancelledByUser || Task.isCancelled {', 'throw CancellationError()',
       'await Self.snapshotMinisFilesAsync(', 'try Task.checkCancellation()',
       'if self.userDidCancel || self.commandCancelledByUser || markerBatch.wasCancelled || fsSessionId != openerSession {',
       'throw CancellationError()',
       'MiniSightSignal.shared.update(sightToken, phase: .executing)',
       'result = try await withTaskCancellationHandler(operation: {',
       'try await executeCommand(command, timeout: timeout) { [weak self] line in')

def positions(body):
    last=0
    for anchor in ORDER:
        i=body.index(anchor,last)
        yield i,anchor
        last=i+len(anchor)

def contracts():
    s={k:(ROOT/v).read_text() for k,v in PATHS.items()}
    t=s['tools'];page=s['page'];signal=s['signal']
    assert 'func executeSingleToolUse(' in t and 'if let cfg = helperConfig' in t
    assert 'if Task.isCancelled || self.userDidCancel' in t
    assert 'store.load()' in page and 'ForEach(store.servers)' in page
    assert 'MiniSightSettingsView()' in page and '操作指示器' in page
    assert 'SessionLockStore.shared' in s['adapter']
    assert 'pendingApprovalCount: 0,' in signal and 'pendingApproval: false,' in signal
    assert 'case waiting, executing' in signal and '.pendingApproval' not in signal
    body=t.split('case "shell_execute":',1)[1].split('case "file_read":',1)[0]
    assert body.count('await executeCommand(')==1
    assert 'if let sightToken' in body and 'if let sightToken { MiniSightSignal.shared.update' in body
    source=''.join(v for k,v in s.items() if k!='old')
    def valid(text): return not any(x in text for x in BANNED)
    assert valid(source), [x for x in BANNED if x in source]
    for x in BANNED: assert not valid(source+x)
    loc=list(positions(body))
    for i,token in loc:
        # Remove every occurrence of a required operation to exercise rejection.
        try: list(positions(body.replace(token,'')))
        except ValueError: continue
        raise AssertionError(token)
    assert 'NATIVE_NOTRUN' in s['old'] and 'return 1  # NOTRUN' in s['old']
    return {'ordered_operations':len(loc),'negative_cases':len(loc)+len(BANNED)}

if __name__=='__main__':
    if not __debug__: raise RuntimeError('assertions required')
    print('MCP430 SOURCE ONLY',contracts())
