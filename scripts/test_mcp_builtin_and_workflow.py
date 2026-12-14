#!/usr/bin/env python3
"""Contracts for moving built-in device tools to MCP and adding the
per-session plugin-engineer workflow. Source only; no Xcode on iSH."""
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
MCP = (ROOT / "src/ios/Views/MCP/MCPIntegrationsView.swift").read_text()
DEV = (ROOT / "src/ios/Views/Settings/PluginDevView.swift").read_text()
SETTINGS = (ROOT / "src/ios/Views/ContentView.swift").read_text()
CAPS = (ROOT / "src/ios/Views/Chat/SessionSkillsView.swift").read_text()
CHAT = (ROOT / "src/ios/Agent/Chat/AIChatViewModel.swift").read_text()
TOOLS = (ROOT / "src/ios/Agent/Chat/AIChatViewModel+ConcurrentTools.swift").read_text()
gate_path = ROOT / "src/ios/Agent/Chat/SessionWorkflowGate.swift"
GATE = gate_path.read_text() if gate_path.exists() else ""
VIEW = (ROOT / "src/ios/Views/Chat/AIChatView.swift").read_text()
APPROVAL = (ROOT / "src/ios/Views/Chat/MCPApprovalDialog.swift").read_text()
SIGNAL = (ROOT / "src/ios/MiniSightSignal.swift").read_text()

checks = []
def ok(cond, name):
    checks.append((name, bool(cond)))

ok("Minis 内置工具" in MCP, "MCP 页有内置工具分组")
ok('Toggle("允许 AI 操作手机（主机命令）"' in MCP
   and 'get: { hostAccessEnabled }' in MCP
   and 'hostAccessEnabled = HostAccessPermission.isEnabled' in MCP
   and 'disabled(!hostAccessEnabled)' in MCP,
   "主权限状态更新即时联动子开关")
ok('Toggle("终端命令始终允许（免逐次确认）"' in MCP and "showRunCommandWarning" in MCP,
   "MCP页提供独立的终端命令免确认开关和首次风险提示")
ok('permissions.mcpRunCommandAlwaysAllow' in DEV
   and 'UserDefaults.standard.bool(forKey: commandExecutionAlwaysAllowKey)' in DEV,
   "命令免确认持久化且缺省关闭")
ok('commandExecutionWarningAcknowledgedKey' in DEV
   and 'confirmCommandExecutionAlwaysAllowed()' in MCP
   and 'Button("取消", role: .cancel)' in MCP,
   "首次开启要明确确认且支持取消")
ok('if !on {' in DEV and 'set(false, forKey: commandExecutionAlwaysAllowKey)' in DEV,
   "关闭主机总权限同步撤销命令免确认")
ok('static func isStandaloneMCPRunCommand' in SIGNAL
   and 'isLiteralMCPCommandLine(command)' in SIGNAL
   and 'statements.count == 1' in SIGNAL
   and 'words[3] == "run_command"' in SIGNAL
   and 'words[2] == "run_command"' in SIGNAL
   and 'let bytes = Array(command.utf8)' in SIGNAL
   and 'literalBannedBytes.contains(b)' in SIGNAL
   and 'statementSeparatorBytes.contains(b)' in SIGNAL
   and 'guard quote == nil else { return [] }' in SIGNAL
   and 'return quote == nil' in SIGNAL
   and 'guard MiniSightSignal.isStandaloneMCPRunCommand(raw)' in DEV,
   "旧只读入口保留单条literal约束与UTF-8字节识别")
ok('static func isMCPRunCommandOnly' in SIGNAL
   and 'guard isSupportedMCPCommandChain(command)' in SIGNAL
   and 'statements.allSatisfy({ isSupportedMCPChainStatement($0) })' in SIGNAL
   and 'calls.contains("run_command") && calls.allSatisfy { $0 == "run_command" }' in SIGNAL
   and 'MiniSightSignal.isMCPRunCommandOnly(command)' in DEV,
   "新免确认入口先约束可见语法再复用实际调用分类")
ok('if b == 0x24 || b == 0x60 { return false }' in SIGNAL
   and '(b == 0x3C && next == 0x3C) || next == 0x26' in SIGNAL,
   "复杂替换与heredoc不会落入活动解析器的漏扫路径")
ok('if Task.isCancelled || self.userDidCancel' in TOOLS
   and 'try Task.checkCancellation()' in TOOLS
   and 'if commandCancelledByUser || Task.isCancelled' in TOOLS,
   "共同执行入口仍有Stop与任务取消保护（静态检查）")
ok('result.append(words[2])' in SIGNAL,
   "mcp call <tool> 以真实工具名进入同一危险分类")
ok('let bytes = Array(inner.utf8)' in DEV
   and 'if bytes.contains(0x0D) { return false }' in DEV
   and 'String(decoding: scanBytes, as: UTF8.self)' in DEV,
   "只读判定同样按UTF-8字节切分并拒绝CR")
mcp_on_appear = MCP.split(".onAppear {", 1)[1].split(".toolbar", 1)[0]
ok('hostAccessEnabled = HostAccessPermission.isEnabled' in mcp_on_appear
   and 'HostAccessPermission.setCommandExecutionAlwaysAllowed(false)' in mcp_on_appear
   and 'alwaysAllowRunCommand = false' in mcp_on_appear,
   "页面读回总权限并清理主权限关闭后的陈旧偏好")
ok('static func shouldSkipCommandExecutionConfirmation(for command: String)' in DEV
   and 'isEnabled && isCommandExecutionAlwaysAllowed' in DEV,
   "总权限仍是免确认运行的前置条件")
ok('if needsHostApproval && !HostAccessPermission.isEnabled' in TOOLS
   and 'if needsHostApproval && !autoApproveMCPRunCommand' in TOOLS,
   "命令执行入口保留主权限并仅绕过精确MCP命令弹窗")
ok('static func confirm(_ command: String) async -> Bool' in APPROVAL
   and 'shouldSkipCommandExecutionConfirmation(for: command)' in APPROVAL,
   "App审批入口接入相同免确认策略")
ok('"write_file", "uninstall_app"' in DEV
   and '"mcp-root", "mcp-appinst", "mcp-ldid"' in SIGNAL,
   "写文件卸载和原生越狱操作仍在独立危险分类")
ok('明确识别的 MCP run_command' in MCP
   and '多行、管道、文件重定向和本地结果处理组合' in MCP
   and '仅识别外层调用；命令替换、脚本文件等未支持写法仍会询问' in MCP,
   "页面说明组合命令范围、保留询问边界和行为风险")
ok("MiniSightSettingsView()" in MCP and "操作指示器" in MCP,
   "操作指示器已移到 MCP")
ok("允许 AI 操作手机" not in DEV and "MiniSightSettingsView()" not in DEV,
   "旧插件页不再重复两段")
ok('Label("新建插件项目"' not in DEV, "旧插件页不再有新建项目")
ok('Section("插件开发")' not in SETTINGS, "设置首页移除插件开发入口")
ok("PluginDevView()" not in SETTINGS, "设置首页不再跳旧页")
ok("settings/plugin" not in SETTINGS, "旧深链未残留")

ok("会话能力" in VIEW and 'AppLocalized("Skills in Session")' not in VIEW, "菜单改名为会话能力")
ok("MCP 集成 → Minis 内置工具" in TOOLS, "权限错误提示走新路径")
ok("allowsFullSwipe" in MCP or "ForEach(store.servers)" in MCP,
   "外部 MCP 列表仍在")

FLOW = (ROOT / ".github/workflows/openminis-app.yml").read_text()
ok("CURRENT_PROJECT_VERSION=160652" in FLOW and "github.ref == 'refs/heads/main'" in FLOW
   and "github.repository == 'HGFdel-dav/nbp-build'" in FLOW,
   "dedicated build uses 160652 on the public build repository main branch")

def native_source():
    """Extract the actual policy functions; no shell/MCP commands are executed."""
    import base64
    import re
    signal = SIGNAL[SIGNAL.index('    struct HostCommandAnalysis {'):SIGNAL.index('    @discardableResult\n    func begin(')]
    permission = DEV[DEV.index('enum HostAccessPermission {'):DEV.index('\nenum PluginProjectStatus:')]
    # Only the UserDefaults storage dependency is injected. Bodies remain exact.
    assert 'UserDefaults.standard' in permission
    permission = permission.replace('UserDefaults.standard', 'fixtureDefaults')
    code = ['import Foundation', 'enum MiniSightSignal {\n' + signal + '\n}',
            'let suite = "MCPApprovalFixture." + UUID().uuidString',
            'let fixtureDefaults = UserDefaults(suiteName: suite)!', permission,
            'func runFixture() {',
            'defer { fixtureDefaults.removePersistentDomain(forName: suite) }',
            'var assertions = 0',
            'func check(_ value: Bool, _ expected: Bool, _ id: String) { precondition(value == expected, id); assertions += 1 }']
    def string(text):
        encoded = base64.b64encode(text.encode()).decode()
        return 'String(data: Data(base64Encoded: "' + encoded + '")!, encoding: .utf8)!'
    def test(function, text, expected, label):
        labeled = function.endswith('for:')
        opener = function + (' ' if labeled else '(')
        code.append('check(' + opener + string(text) + '), ' + str(expected).lower() + ', "' + label + '")')
    direct = "minis-mcp-cli call S run_command '{\"command\":\"sh -c true\"}'"
    allowed = [direct, "mcp call run_command '{\"command\":\"echo 中文\"}'",
               "minis-mcp-cli call S run_'command' '{\"command\":\"true\"}'",
               "/usr/local/bin/minis-mcp-cli call '越狱mcp' run_command '{\"command\":\"printf \\\"中文\\\"\"}'"]
    rejected = [direct + suffix for suffix in [
        '\r\nmcp call write_file x', '; mcp call write_file x', '\nmcp call write_file x',
        ' && mcp call write_file x', ' | cat', ' >\u0301probe', ' >> probe',
        ' "`\u0301; : > probe; :`\u0301"', ' $(true)', ' \\\ntrue', ' \\', '\x00', ' # comment']]
    rejected += ["/tmp/minis-mcp-cli call S run_command '{}'", "*/minis-mcp-cli call S run_command '{}'",
                 "{echo,minis-mcp-cli} call S run_command '{}'",
                 'env ' + direct, 'sh -c ' + direct, "mcp call write_file '{}'",
                 "mcp call uninstall_app '{}'", 'mcp-root true',
                 'mcp call "run_\\command" x', direct + " '\"", 'x' * 65537]
    for i, text in enumerate(allowed):
        test('MiniSightSignal.isStandaloneMCPRunCommand', text, True, 'literal-good-' + str(i))
    for i, text in enumerate(rejected):
        test('MiniSightSignal.isStandaloneMCPRunCommand', text, False, 'literal-bad-' + str(i))
    # These expectations run ONLY in the extracted production Swift fixture.
    # Python emits them; it does not emulate the policy or prove their results.
    screenshot = ("minis-mcp-cli call 越狱mcp run_command --input "
                  "'{\"command\":\"uname -a\"}' > /tmp/mcp-result.json ; "
                  "python3 -c 'import json; print(json.load(open(\"/tmp/mcp-result.json\")))'")
    chain_allowed = allowed + [
        screenshot, direct + '\ncat /tmp/result', direct + ' | cat',
        direct + ' > /tmp/result', direct + ' >> /tmp/result',
        direct + '>/tmp/result', direct + ' < /tmp/input',
        direct + ' && mcp call run_command \'{}\' || echo failed',
        direct + '\n' + direct, direct + ' & cat /tmp/result',
        direct + ' | tee /tmp/result | wc -c',
        direct + ' "\\$(write_file)"', direct + ' "\\`mcp-root\\`"',
        'env LANG=C timeout 10 ' + direct,
        'command ' + direct, 'exec ' + direct, 'nohup ' + direct,
        direct + ' \\\n > /tmp/result', direct + ' >\u0301probe',
        direct + ' # mcp call write_file x\ncat /tmp/result',
        direct + '; echo \"write_file uninstall_app mcp-root\"',
        direct + "; printf '%s' 'minis-mcp-cli call S write_file x'",
        direct + "; python3 -c 'print(\"mcp-root write_file uninstall_app\")'",
        "minis-mcp-cli call S run_command --input '{\"command\":\"echo $(mcp-root) ; write_file\"}'",
        'mcp call run_command \'{"command":"echo <<EOF"}\'',
        direct + '; echo \'$(mcp-root true)\'',
    ]
    chain_rejected = [
        '', 'echo run_command', "echo 'minis-mcp-cli call S run_command x'",
        "python3 -c 'print(\"minis-mcp-cli call S run_command x\")'",
        direct + '; mcp call write_file x', direct + '\nmcp call uninstall_app x',
        direct + ' | minis-mcp-cli call S write_file x',
        direct + ' && minis-mcp-cli call S uninstall_app x',
        direct + '; mcp call write_\'file\' x',
        direct + '; env mcp-root true', direct + '; /usr/local/bin/mcp-appinst x',
        direct + '; mcp-ldid x', direct + '; mcp-root --help',
        direct + '; mcp call get_app_info x',
        direct + '; cat <<EOF\ndata\nEOF\nmcp call write_file x',
        direct + '; python3 <<\'PY\'\nprint(1)\nPY\nmcp-root true',
        direct + ' "$(mcp call write_file x)"',
        direct + '; echo "`mcp-root true`"',
        direct + '; echo `\u0301; mcp-root true; :`',
        direct + '; cat <(mcp-root true)', direct + '; echo $TOOL',
        direct + '; sh -c \'mcp call write_file x\'',
        direct + '; sh -lc \'mcp-root true\'',
        direct + '; env -i mcp-root true', direct + '; timeout --signal=KILL 2 mcp-root true',
        direct + '; command -- mcp-root true',
        direct + '; eval \'mcp-root true\'', direct + '; . /tmp/opaque.sh',
        direct + '; /tmp/opaque.sh', direct + '; python3 /tmp/opaque.py',
        direct + '; python3 -m opaque', direct + '; xargs mcp-root',
        direct + '; rg --pre mcp-root needle /tmp/result',
        direct + '; rg --pre=mcp-root needle /tmp/result',
        direct + '; sort --compress-program mcp-root /tmp/result',
        direct + '; sort --compress-program=mcp-root /tmp/result',
        direct + '; find /tmp -exec mcp-root {} \\;',
        direct + '; { mcp-root true; }', direct + '; (mcp-root true)',
        direct + ' 2>&1', direct + '; echo *', direct + '; echo \'unterminated',
        direct + '\r\nmcp call write_file x', direct + '\x00', direct + ' \\',
        direct + ';\u0301; mcp-root true',
        '/tmp/' + direct, '*/' + direct, 'x' * 65537,
    ]
    for i, text in enumerate(chain_allowed):
        test('MiniSightSignal.isMCPRunCommandOnly', text, True, 'chain-good-' + str(i))
    for i, text in enumerate(chain_rejected):
        test('MiniSightSignal.isMCPRunCommandOnly', text, False, 'chain-bad-' + str(i))
    for i, text in enumerate([direct, "mcp call run_command '{}'", "mcp call write_'file' '{}'",
                             "minis-mcp-cli call S write_'file' '{}'", "mcp call uninstall_app '{}'",
                             "minis-mcp-cli call S run_'command' '{}'", 'mcp-root true',
                             "echo ok\r\nmcp call write_file '{}'", "echo ok;\u0301; mcp call write_file '{}'", "mcp call get_app_info '{}'" ]):
        test('MiniSightSignal.requiresHostApproval', text, i != 9, 'master-classification-' + str(i))
    for i, text in enumerate([direct + ' >\u0301probe', direct + '\r\nmcp call write_file x',
                             direct + ' && mcp-root true', 'mcp call write_file x']):
        test('HostAccessPermission.isReadOnlyShell', text, False, 'outer-readonly-refused-' + str(i))
    code += ['check(HostAccessPermission.isEnabled, false, "default-master-off")',
             'check(HostAccessPermission.isCommandExecutionAlwaysAllowed, false, "default-opt-in-off")',
             'check(HostAccessPermission.hasAcknowledgedCommandExecutionWarning, false, "default-warning-unacknowledged")',
             'HostAccessPermission.setCommandExecutionAlwaysAllowed(true)']
    test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', direct, False, 'master-off-even-with-stale-opt-in')
    test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', screenshot, False, 'master-off-chain')
    # The same 219 legacy assertions remain. Their opt-in-positive setup now
    # performs the first warning acknowledgement required by the shared gate.
    # New fixtures separately verify stale/unacknowledged preferences deny.
    code += ['HostAccessPermission.setEnabled(true)',
             'HostAccessPermission.confirmCommandExecutionAlwaysAllowed()']
    test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', direct, True, 'opt-in-matches')
    for i, text in enumerate(chain_allowed):
        test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', text, True, 'opt-in-chain-good-' + str(i))
    for i, text in enumerate(chain_rejected):
        test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', text, False, 'opt-in-chain-bad-' + str(i))
    test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', rejected[0], False, 'opt-in-refuses-mixed')
    test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', "mcp call write_file '{}'", False, 'opt-in-refuses-write-file')
    code += ['HostAccessPermission.setEnabled(false)',
             'check(HostAccessPermission.isCommandExecutionAlwaysAllowed, false, "disable-master-clears-opt-in")',
             'HostAccessPermission.setEnabled(true)']
    test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', direct, False, 'reenable-does-not-restore-opt-in')
    code += ['HostAccessPermission.confirmCommandExecutionAlwaysAllowed()',
             'check(HostAccessPermission.hasAcknowledgedCommandExecutionWarning, true, "confirmed-warning-persisted")',
             'check(HostAccessPermission.isCommandExecutionAlwaysAllowed, true, "confirmed-opt-in-persisted")',
             'HostAccessPermission.setCommandExecutionAlwaysAllowed(false)']
    test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', direct, False, 'explicit-disable')
    test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', screenshot, False, 'explicit-disable-chain')
    reader = 'mcp call run_command \'{"command":"uname -a"}\''
    test('MiniSightSignal.isStandaloneMCPRunCommand', reader, True, 'legacy-reader-outer-gate')
    test('HostAccessPermission.shouldSkipCommandExecutionConfirmation(for:', reader, False, 'legacy-reader-no-new-shortcut-opt-in-off')
    test('HostAccessPermission.isReadOnlyShell', reader + ' > /tmp/result', False, 'legacy-chain-opt-in-off')
    test('HostAccessPermission.isReadOnlyShell', screenshot, False, 'legacy-parser-combination-opt-in-off')
    test('HostAccessPermission.isReadOnlyShell', 'mcp call run_command \'{"command":"rm /tmp/result"}\'', False, 'legacy-writer-opt-in-off')
    code += ['print("MCP_APPROVAL_NATIVE_PASS assertions=\\(assertions)")', '}', 'runFixture()']
    return '\n'.join(code) + '\n'


NATIVE_FIXTURE = native_source()
fixture_lines = NATIVE_FIXTURE.splitlines()
defer_lines = [i for i, line in enumerate(fixture_lines) if line.startswith('defer {')]
ok(len(defer_lines) == 1
   and defer_lines[0] > 0 and fixture_lines[defer_lines[0] - 1] == 'func runFixture() {'
   and fixture_lines[-2:] == ['}', 'runFixture()'],
   "native fixture scopes cleanup inside executable function")


def main():
    import argparse
    import platform
    import shutil
    import subprocess
    import tempfile
    p = argparse.ArgumentParser()
    p.add_argument('--require-native', action='store_true')
    p.add_argument('--emit-native', type=pathlib.Path)
    args = p.parse_args()
    failed = [n for n, valid in checks if not valid]
    for n, valid in checks:
        print(('PASS ' if valid else 'FAIL ') + n)
    print(f'{len(checks)-len(failed)}/{len(checks)} passed', flush=True)
    if failed: return 1
    source = native_source()
    record_native_phase = None
    if __import__('os').environ.get('NBP_CONTEXT_FILE'):
        from nbp_diagnostic_runner import native_phase
        record_native_phase = native_phase
    if args.emit_native:
        args.emit_native.write_text(source)
        print('NATIVE_SOURCE_PREPARED_NOT_EXECUTED', flush=True)
    swift = shutil.which('swiftc')
    if platform.system() != 'Darwin' or not swift:
        print('NATIVE_NOTRUN: Apple Swift unavailable; source checks are not runtime proof', flush=True)
        return 1  # NOTRUN must never look like a successful native run, including on Linux.
    with tempfile.TemporaryDirectory(prefix='mcp-approval-') as directory:
        f = pathlib.Path(directory) / 'main.swift'; out = pathlib.Path(directory) / 'policy'
        f.write_text(source)
        try:
            subprocess.run([swift, '-swift-version', '5', str(f), '-o', str(out)], check=True, timeout=120)
        except subprocess.TimeoutExpired:
            if record_native_phase: record_native_phase('compile', 'good-5', -1, 'timeout')
            raise
        except subprocess.CalledProcessError as error:
            if record_native_phase: record_native_phase('compile', 'good-5', error.returncode, 'failed')
            raise
        else:
            if record_native_phase: record_native_phase('compile', 'good-5', 0, 'passed')
        try:
            subprocess.run([str(out)], check=True, timeout=30)
        except subprocess.TimeoutExpired:
            if record_native_phase: record_native_phase('execute', 'good-5', -1, 'timeout')
            raise
        except subprocess.CalledProcessError as error:
            if record_native_phase: record_native_phase('execute', 'good-5', error.returncode, 'failed')
            raise
        else:
            if record_native_phase: record_native_phase('execute', 'good-5', 0, 'passed')
    return 0

if __name__ == '__main__':
    sys.exit(main())
