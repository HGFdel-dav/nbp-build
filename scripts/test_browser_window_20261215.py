#!/usr/bin/env python3
"""Local static contracts + explicitly independent decision oracle; no network/device access.
--native requires real Apple Swift/UIKit, exits 77 (NOTRUN) without them.
--package writes the scoped patch/report/hash, never stages or commits files.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT.parent / 'window'
BASE = '93e7c6200f93e4b0685221ea7b0218eff19aab13'
MANAGER = 'src/ios/Agent/BrowserUse/BrowserUseManager.swift'
VIEW = 'src/ios/Agent/BrowserUse/BrowserWebView.swift'
PREVIEW = 'src/ios/Views/Chat/WebPreviewSheet.swift'
HELPER = 'src/ios/Agent/BrowserUse/BrowserWindowPlacement.swift'
SCRIPT = 'scripts/test_browser_window_20261215.py'
FIX = 'scripts/fixtures/browser_window_20261215'
PRODUCT = [MANAGER, VIEW, PREVIEW, HELPER]


def git(*args):
    return subprocess.check_output(['git', '-C', str(ROOT), *args], text=True)


def baseline(path):
    return git('show', BASE + ':' + path)


def static_contracts():
    m, v, p, h = [(ROOT / f).read_text() for f in PRODUCT]
    checks = []
    def check(name, condition):
        if not condition:
            raise AssertionError(name)
        checks.append(name)
    # A clean CI checkout is the new build, not the 427 parent. Keep the
    # immutable 427 comparison below and reject unrelated Git histories.
    check('baseline', git('merge-base', BASE, 'HEAD').strip() == BASE)
    check('internal_pool_hooks', all('    func ' + name + '()' in m for name in
          ('ensureBrowserWindow', 'releaseBrowserWindow')))
    check('helper_internal_visibility', 'final class BrowserWindowPlacement' in h and
          'private final class BrowserWindowPlacement' not in h)
    check('factory_and_popup_responder_gate', m.count('BrowserAgentWebView(frame: CGRect(') == 2)
    check('both_initializers_ensure', m.count('registerPrintHandler(on: webView)\n        ensureBrowserWindow()') == 2)
    rebuild = m.split('private func replaceBrowserWebView(with newView: WKWebView) {', 1)[1].split('\n    }', 1)[0]
    check('rebuild_not_recursive', 'replaceBrowserWebView(with:' not in rebuild)
    check('rebuild_release_before_assign', rebuild.index('releaseBrowserWindow()') < rebuild.index('webView = newView'))
    check('rebuild_prepare_before_load', 'registerPrintHandler(on: newView)' in rebuild and 'ensureBrowserWindow()' in rebuild)
    check('UA_and_viewport_use_rebuild', m.count('replaceBrowserWebView(with: newView)') == 2)
    close = m.split('func closeBrowser() {', 1)[1].split('\n    }', 1)[0]
    check('close_releases_window', 'releaseBrowserWindow()' in close and 'webView.stopLoading()' in close)
    check('closed_manager_rejects_rebuild', 'guard !browserWindowReleased else { return .error(' in m and
          'guard !browserWindowReleased, width > 0, height > 0 else { return }' in m)
    check('hidden_print_does_not_raise_UI', 'private func presentPrintDialog() {\n        guard browserWindowPlacement?.isHeadless == false else { return }' in m)
    check('new_document_reapplies_media', m.count('browserWindowPlacement?.documentChanged()') == 2)
    check('native_slot_callbacks', 'override func didMoveToWindow()' in h and 'override func layoutSubviews()' in h)
    check('dismantle_returns_to_owner', 'slot.dismantle()' in v and 'removeFromSuperview' not in v)
    check('no_visible_autolayout_constraints', 'NSLayoutConstraint' not in v)
    check('anchor_clips_not_shrinks', 'side: CGFloat = 1' in h and 'alpha = 0.01' in h and
          'CGRect(origin: .zero, size: viewport)' in h and 'isUserInteractionEnabled = false' in h)
    check('no_window_activation', all(t not in h for t in ('makeKeyAndVisible(', 'makeKey(', 'requestSceneSessionActivation(', 'UIWindow(')))
    check('terminal_close_rejects_claims', 'guard !closed else { return }' in h and 'closed = true; claims.removeAll()' in h)
    check('headless_media_and_input', all(t in h for t in ('setAllMediaPlaybackSuspended',
          'canBecomeFirstResponder', 'becomeFirstResponder()', 'isTextInteractionEnabled = false',
          "gate(Element.prototype, 'requestFullscreen')", 'event.source === window.parent')))
    check('media_script_all_frames', 'forMainFrameOnly: false' in h)
    check('preview_has_owner_not_anchor', 'BrowserWindowPlacement.preview(for: webView)' in p and 'keepsWindow: false' in h)
    pending = p.split('func startIfNeeded() {', 1)[1].split('private func performLoad', 1)[0]
    timeout = pending.split('if windowWaitRetries > 40', 1)[1].split('DispatchQueue.main.asyncAfter', 1)[0]
    check('no_timeout_detached_load', 'performLoad(' not in timeout and 'if webView.window != nil' in pending)
    check('preview_native_window_callback', 'onWindowAttached' in p and 'if window != nil { onWindowAttached?() }' in h)
    check('no_17_plus_or_assumeIsolated', all(t not in h + v for t in ('MainActor.assumeIsolated', 'iOS 17', 'WKDialogResult')))
    old_m = baseline(MANAGER)
    protected = '// MARK: - Execute Action'
    ending = '// MARK: - Set User Agent'
    check('cookie_cancel_error_screenshot_action_block_unchanged',
          old_m.split(protected, 1)[1].split(ending, 1)[0] == m.split(protected, 1)[1].split(ending, 1)[0])
    old_p = baseline(PREVIEW)
    protected = '// MARK: - Sheet dismiss arbitration'
    expected = old_p.split(protected, 1)[1]
    expected = expected.replace('ReusableWebView(webView: holder.webView)',
                                'ReusableWebView(webView: holder.webView, holder: holder)')
    expected = expected.replace(
        'init(url: URL, localFile: Bool, onCollapse: (() -> Void)? = nil) {',
        'init(url: URL, localFile: Bool, onCollapse: (() -> Void)? = nil, holder: WebViewHolder? = nil) {')
    expected = expected.replace(
        '_holder = StateObject(wrappedValue: WebViewHolder(url: url, localFile: localFile))',
        '_holder = StateObject(wrappedValue: holder ?? WebViewHolder(url: url, localFile: localFile))')
    expected = expected.replace(
        'init(url: URL, browserPool: BrowserTabPool?, onExpand: ((WebViewHolder) -> Void)? = nil) {',
        'init(url: URL, browserPool: BrowserTabPool?, onExpand: ((WebViewHolder) -> Void)? = nil, holder: WebViewHolder? = nil) {')
    expected = expected.replace(
        '_holder = StateObject(wrappedValue: WebViewHolder(url: url, localFile: false))',
        '_holder = StateObject(wrappedValue: holder ?? WebViewHolder(url: url, localFile: false))')
    check('old_gestures_chrome_print_confirm_preserved', p.split(protected, 1)[1] == expected)
    return checks


class Oracle:
    """Independent Python oracle, NOT execution of the production Swift policy."""
    def __init__(self, keeps_window=True):
        self.keeps_window = keeps_window
        self.closed = False
        self.claims = {}
        self.sequence = 0
    def event(self, event):
        op = event['op']
        if op == 'close':
            self.closed = True
            self.claims.clear()
        elif op == 'release':
            self.claims.pop(event['id'], None)
        elif op == 'claim' and not self.closed:
            key = event['id']
            if key not in self.claims:
                self.sequence += 1
                self.claims[key] = [event['window'], self.sequence]
            else:
                self.claims[key][0] = event['window']
        elif op != 'claim':
            raise AssertionError('unknown event ' + op)
    def target(self):
        if self.closed:
            return 'none'
        shown = [(value[1], key) for key, value in self.claims.items() if value[0]]
        if shown:
            return 'slot:' + str(max(shown)[1])
        if self.keeps_window:
            return 'anchor'
        return 'slot:' + str(max((v[1], k) for k, v in self.claims.items())[1]) if self.claims else 'none'


def decision_oracle():
    cases = json.loads((ROOT / FIX / 'cases.json').read_text())
    for case in cases:
        oracle = Oracle(case.get('agent', True))
        for event in case['events']:
            oracle.event(event)
            assert oracle.target() == event['target'], (case['name'], event, oracle.target())
    # Explicit negative rebuild: old claims cannot adopt the replacement viewport/instance.
    old = Oracle(); old.event({'op': 'claim', 'id': 1, 'window': True})
    old.event({'op': 'close'}); new = Oracle()
    old.event({'op': 'claim', 'id': 1, 'window': True})
    assert old.target() == 'none' and new.target() == 'anchor'
    return len(cases) + 1


def native():
    if sys.platform != 'darwin' or not shutil.which('xcrun') or not shutil.which('swiftc'):
        print(json.dumps({'native': 'NOTRUN', 'exit': 77,
                          'reason': 'Real Apple Swift compiler / UIKit SDK unavailable'}, ensure_ascii=False))
        return 77
    sdk_result = subprocess.run(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'], capture_output=True, text=True)
    if sdk_result.returncode:
        print(json.dumps({'native': 'NOTRUN', 'exit': 77, 'reason': 'iOS Simulator SDK unavailable'}))
        return 77
    sdk = sdk_result.stdout.strip()
    source = (ROOT / HELPER).read_text().split('#if canImport(UIKit)', 1)[0]
    modes = []
    with tempfile.TemporaryDirectory(prefix='.native-', dir=ROOT / FIX) as directory:
        directory = Path(directory)
        policy = directory / 'BrowserWindowPlan.swift'
        policy.write_text(source)
        for mode in ('5', '6'):
            binary = directory / ('policy-' + mode)
            subprocess.run(['swiftc', '-swift-version', mode, str(policy),
                            str(ROOT / FIX / 'PolicyFixture.swift'), '-o', str(binary)], check=True)
            subprocess.run([str(binary)], check=True)
            subprocess.run(['xcrun', '--sdk', 'iphonesimulator', 'swiftc', '-swift-version', mode,
                            '-typecheck', '-sdk', sdk, '-target', 'arm64-apple-ios15.5-simulator',
                            str(ROOT / HELPER), str(ROOT / FIX / 'UIKitFixture.swift')], check=True)
            modes.append(mode)
    print(json.dumps({'native': 'TYPECHECK_PASS', 'swift_modes': modes,
                      'production_pure_policy': 'PASS', 'UIKit_runtime': 'NOTRUN',
                      'full_app_build': 'NOTRUN'}))
    return 0


def package(result):
    OUT.mkdir(parents=True, exist_ok=True)
    names = PRODUCT + [SCRIPT] + sorted(str(p.relative_to(ROOT)) for p in (ROOT / FIX).glob('*') if p.is_file())
    patch = git('diff', '--binary', '--', *names)
    tracked = set(git('ls-files', '--', *names).splitlines())
    for name in names:
        if name not in tracked:
            diff = subprocess.run(['git', 'diff', '--no-index', '--binary', '--', '/dev/null', name],
                                  cwd=ROOT, capture_output=True, text=True)
            if diff.returncode not in (0, 1):
                raise RuntimeError(diff.stderr)
            patch += diff.stdout
    (OUT / 'window.patch').write_text(patch)
    digest = hashlib.sha256(patch.encode()).hexdigest()
    native_record = {'native': 'NOTRUN', 'exit': 77, 'reason': 'No Apple Swift/UIKit tools in this Linux environment'}
    native_log = OUT / 'native.json'
    if native_log.exists():
        native_record = json.loads(native_log.read_text())
    (OUT / 'STATUS').write_text(
        'LOCAL_CODE_READY\nBASE=93e7c620\nSTATIC=PASS\nINDEPENDENT_PYTHON_ORACLE=PASS\n'
        f"STATIC_CONTRACTS={len(result['checks'])}\nORACLE_CASES={result['oracle_cases']}\n"
        f"NATIVE={native_record['native']}\nNATIVE_EXIT={native_record.get('exit', 0)}\n"
        'FULL_APP_BUILD/CI/DEVICE/LOGIN/NETWORK/PUSH/INSTALL/REBOOT=NOTRUN\n'
        f'PATCH_SHA256={digest}\n')
    report = f'''# 窗口挂载窄修复交付

- 基线：93e7c620；未提交、推送、安装、访问真机或执行网络/登录测试。
- 参考固定官方 tag 91901db 的窗口 slot / hidden anchor 所有权机制，适配现 iOS 15.5。
- 仅修改 BrowserUseManager.swift、BrowserWebView.swift、WebPreviewSheet.swift，新增同目录 BrowserWindowPlacement.swift 与自己的测试/夹具；未修改 BrowserTabPool、工程、工作流或依赖。

## 代码行为

1. ensureBrowserWindow()、releaseBrowserWindow() 是 MainActor internal 池接口。普通及 window.open 初始化均准备 WK 窗口挂载；UA/viewport 重建先终止旧所有权、停载并解除旧委托/打印代理，再准备新实例，最后保持原有重建导航。
2. BrowserWebView 使用真实 didMoveToWindow / layoutSubviews 槽位。最新已入窗槽位优先；旧槽位 update 不抢页；消失/取消/dismantle 回隐藏锚点，不 reload，不无条件移除 WK。
3. 锚点放到现有前台 scene 的普通 UIWindow 底层，1×1、裁剪、alpha 0.01、无触摸/可访问性；WK 保持配置 viewport、恢复 inset；没有可用窗口时等待原生窗口通知，绝不创建或激活窗口。
4. 关闭是终态，旧 claim/update/dismantle 不得复活；释放观察者、锚点、槽位持有和 WK 引用。隐藏 WK 用官方式响应者门禁，DOM focus/值设置未重写；仅隐藏时关闭原生文本/链接交互及媒体，visible 恢复，脚本阻挡隐藏 play/fullscreen/PiP；新文档重新应用。
5. 手动 WebPreview 仍用原 holder、打印、confirm、旧手势和旧 UI；新增共享槽位所有权，只有 webView.window 到位才首次加载，移除 2 秒超时后脱窗加载；原生窗口回调接续迟到挂载。手动预览从不锚定或套用 agent 媒体门禁。
6. Cookie/session/action/cancel/error/screenshot 主块静态逐字保持；现有 MINIS_GECKO_BROWSER 编译分支保留，未启动 Gecko，未改构建开关。下载、代码过滤和其它 UI 无改动。

## 本地证据与边界

- 静态合同：PASS，{len(result['checks'])} 项。
- 独立 Python 决策 oracle：PASS，{result['oracle_cases']} 组（正向、旧 update 不抢页、cancel、close、stale claim、rebuild、preview 双槽位/无锚点）。这是独立预期模型，不是生产 Swift 执行或 UIKit 证据。
- 真实 Swift 5/6 纯策略执行、Apple UIKit 源码 typecheck 夹具已准备；本机缺 xcrun/swiftc/Apple SDK，--native 结果 {native_record['native']}、退出 {native_record.get('exit', 0)}，不得称通过原生编译。完整工程、CI、UIKit 实际运行与真机验收均 NOTRUN。
- 仍需在真实宿主验证：WebKit 对响应者门禁的实际键盘行为、隐藏/可见媒体、sheet/fullscreen/取消的真实 window 时序、close/rebuild 资源释放及源码发现/目标成员资格。没有前台 UIWindow 时无法保证 window != nil，保留等待而非强拉前台。
- 既有朋友 GitHub 1.16 失败→build16 成功记录不作否定；本次只提供源码与本地静态/独立策略结果，不能据此宣称我们的登录成功。

## 交付完整性

window.patch 是仅本代理允许路径的完整补丁，包含新增 helper、测试与原生夹具。
PATCH_SHA256={digest}
SHA256SUMS 对代码、夹具及 STATUS/RESULT/patch 校验。另一代理的 Pool 改动不混入本补丁。
'''
    (OUT / 'RESULT.md').write_text(report)
    hashes = []
    for name in names:
        hashes.append(hashlib.sha256((ROOT / name).read_bytes()).hexdigest() + '  source/' + name)
    for name in ('window.patch', 'STATUS', 'RESULT.md'):
        hashes.append(hashlib.sha256((OUT / name).read_bytes()).hexdigest() + '  window/' + name)
    (OUT / 'SHA256SUMS').write_text('\n'.join(hashes) + '\n')
    return digest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--native', action='store_true')
    parser.add_argument('--package', action='store_true')
    args = parser.parse_args()
    result = {'static': 'PASS', 'checks': static_contracts(),
              'oracle': 'INDEPENDENT_PYTHON_PASS', 'oracle_cases': decision_oracle(),
              'production_Swift_execution': 'NOTRUN', 'UIKit_runtime': 'NOTRUN'}
    if args.native:
        print('Browser window source checks:', len(result['checks']), 'reference cases:', result['oracle_cases'])
        return native()
    if args.package:
        result['patch_sha256'] = package(result)
    print(json.dumps(result, ensure_ascii=False, indent=2))
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (AssertionError, RuntimeError, subprocess.CalledProcessError) as error:
        print(json.dumps({'result': 'FAIL', 'error': str(error)}, ensure_ascii=False), file=sys.stderr)
        sys.exit(1)
