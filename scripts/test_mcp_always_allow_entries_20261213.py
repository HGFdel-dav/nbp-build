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

def contracts(s):
    p, a, t, v, m, old = (s[k] for k in ('permission', 'approval', 'tools', 'page', 'signal', 'old'))
    gate = a.split('func mcpApprovalGateAllows(', 1)[1].split('// MARK: - 弹窗', 1)[0]
    confirm = a.split('static func confirm(', 1)[1].split('private let dim', 1)[0]
    shell = t.split('case "shell_execute":', 1)[1].split('// Offload permission check.', 1)[0]
    return {
        'outer-chain-not-legacy-single': 'MiniSightSignal.isMCPRunCommandOnly(command)' in p,
        'mixed-write-uninstall-refused': 'calls.contains("run_command") && calls.allSatisfy { $0 == "run_command" }' in m,
        'all-local-command-heads-checked': 'statements.allSatisfy({ isSupportedMCPChainStatement($0) })' in m,
        'heredoc-and-expansion-refused': '(b == 0x3C && next == 0x3C) || next == 0x26' in m and 'if b == 0x24 || b == 0x60 { return false }' in m,
        'main-helper-common-route': 'func executeSingleToolUse(' in t and 'if let cfg = helperConfig' in t and 'main:\\(sessionId?' in t and shell.count('shouldSkipCommandExecutionConfirmation(for: command)') == 1,
        'master-before-dialog': shell.index('if needsHostApproval && !HostAccessPermission.isEnabled') < shell.index('if needsHostApproval && !autoApproveMCPRunCommand'),
        'second-gate-outer-policy': 'shouldSkipCommandExecutionConfirmation(for: command)' in gate and 'guard HostAccessPermission.isEnabled else { return false }' in gate,
        'second-confirm-outer-policy': 'shouldSkipCommandExecutionConfirmation(for: command)' in confirm and 'guard HostAccessPermission.isEnabled else { return false }' in confirm,
        'cancel-denies-before-execution': 'if Task.isCancelled || self.userDidCancel' in t and 'try Task.checkCancellation()' in shell and 'if self.userDidCancel { throw CancellationError() }' in shell and 'if !approved {' in shell,
        'master-off-revokes': 'if !on {\n            UserDefaults.standard.set(false, forKey: commandExecutionAlwaysAllowKey)' in p,
        'storage-readback': 'UserDefaults.standard.bool(forKey: commandExecutionAlwaysAllowKey)' in p and 'hostAccessEnabled = HostAccessPermission.isEnabled' in v and 'alwaysAllowRunCommand = HostAccessPermission.isCommandExecutionAlwaysAllowed' in v,
        'warning-confirm-cancel': 'confirmCommandExecutionAlwaysAllowed()' in v and 'else if HostAccessPermission.hasAcknowledgedCommandExecutionWarning' in v and 'Button("取消", role: .cancel)' in v,
        'missing-compiler-nonzero': 'return 1  # NOTRUN must never look like a successful native run' in old,
    }

def main():
    s = {k: (ROOT / p).read_text() for k, p in PATHS.items()}
    checks = contracts(s)
    for name, passed in checks.items():
        print(('PASS_SOURCE ' if passed else 'FAIL_SOURCE ') + name)
    mutants = [
        ('mixed-tool', 'signal', 'calls.allSatisfy { $0 == "run_command" }', 'true', 'mixed-write-uninstall-refused'),
        ('helper-bypass', 'tools', 'let autoApproveMCPRunCommand = HostAccessPermission.shouldSkipCommandExecutionConfirmation(for: command)', 'let autoApproveMCPRunCommand = false', 'main-helper-common-route'),
        ('second-entry', 'approval', 'if HostAccessPermission.shouldSkipCommandExecutionConfirmation(for: command) { return true }', 'if false { return true }', 'second-confirm-outer-policy'),
        ('revocation', 'permission', 'if !on {', 'if false {', 'master-off-revokes'),
        ('cancellation', 'tools', 'if self.userDidCancel { throw CancellationError() }', 'if false { throw CancellationError() }', 'cancel-denies-before-execution'),
    ]
    for name, key, old, new, check in mutants:
        assert old in s[key], name
        variant = dict(s)
        variant[key] = variant[key].replace(old, new)
        rejected = not contracts(variant)[check]
        print(('PASS_MUTANT_REJECTED ' if rejected else 'FAIL_MUTANT_ACCEPTED ') + name)
        checks['mutant-' + name] = rejected
    print(f'SOURCE_RESULT {sum(checks.values())}/{len(checks)}; NATIVE_NOT_EXECUTED; LOOPBACK_NOTRUN')
    return 0 if all(checks.values()) else 1

if __name__ == '__main__':
    sys.exit(main())
