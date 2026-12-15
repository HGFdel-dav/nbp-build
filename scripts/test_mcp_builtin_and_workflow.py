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
ok('HostAccessPermission' not in DEV + TOOLS and 'MCPApprovalDialog' not in APPROVAL + TOOLS,
   'No private host-command approval in the tool path')
ok('permissions.mcpRunCommand' not in DEV and 'showRunCommandWarning' not in MCP
   and '允许 AI 操作手机' not in MCP and '终端命令始终允许' not in MCP, 'Removed controls stay removed')
ok('if Task.isCancelled || self.userDidCancel' in TOOLS and 'try Task.checkCancellation()' in TOOLS
   and 'if commandCancelledByUser || Task.isCancelled' in TOOLS, 'Stop remains active')
ok("MiniSightSettingsView()" in MCP and "操作指示器" in MCP,
   "操作指示器已移到 MCP")
ok("允许 AI 操作手机" not in DEV and "MiniSightSettingsView()" not in DEV,
   "旧插件页不再重复两段")
ok('Label("新建插件项目"' not in DEV, "旧插件页不再有新建项目")
ok('Section("插件开发")' not in SETTINGS, "设置首页移除插件开发入口")
ok("PluginDevView()" not in SETTINGS, "设置首页不再跳旧页")
ok("settings/plugin" not in SETTINGS, "旧深链未残留")

ok("会话能力" in VIEW and 'AppLocalized("Skills in Session")' not in VIEW, "菜单改名为会话能力")
ok('await OffloadPermissionManager.shared.checkPermission(' in TOOLS
   and 'if case .denied(let msg) = permResult' in TOOLS, 'Offload checks remain active')
ok("allowsFullSwipe" in MCP or "ForEach(store.servers)" in MCP,
   "外部 MCP 列表仍在")

FLOW = (ROOT / ".github/workflows/openminis-app.yml").read_text()
ok("CURRENT_PROJECT_VERSION=160652" in FLOW and "github.ref == 'refs/heads/main'" in FLOW
   and "github.repository == 'HGFdel-dav/nbp-build'" in FLOW,
   "dedicated build uses 160652 on the public build repository main branch")

def native_source():
    # Execute the actual production activity classifier on data only.
    body=SIGNAL[SIGNAL.index('    static func shouldSignal('):SIGNAL.index('    @discardableResult\n    func begin(')]
    return ('import Foundation\nenum MiniSightSignal {\n'+body+'}\n'+"""
let examples: [(String,Bool)] = [
    ("mcp call screenshot {}",true), ("echo mcp call screenshot",false),
    ("minis-mcp-cli call S list_dir {}",true), ("minis-mcp-cli tools S",false),
    ("mcp call read_file {} | cat",true), ("echo ok # mcp call screenshot",false),
    ("mcp call",false), ("",false), ("sh -c 'mcp call get_device_info {}'",true)
]
for (cmd,expected) in examples {
    let data = try! JSONSerialization.data(withJSONObject: ["command":cmd,"tool_title":"mcp call tap_screen {}"])
    let args = String(decoding:data,as:UTF8.self)
    precondition(MiniSightSignal.shouldSignal(tool:"shell_execute",args:args) == expected)
    precondition(!MiniSightSignal.shouldSignal(tool:"file_read",args:args))
}
precondition(!MiniSightSignal.shouldSignal(tool:"shell_execute",args:"{"))
precondition(!MiniSightSignal.shouldSignal(tool:"shell_execute",args:"{}"))
print("MCP430_INDICATOR_NATIVE_PASS")
""")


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
