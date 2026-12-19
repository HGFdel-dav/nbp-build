#!/usr/bin/env python3
"""Model-group picker commit-button regression; source + optional real iOS SwiftUI typecheck.

No provider config is created or changed. V64R_REQUIRE_SWIFT=1 fails closed
without a macOS Xcode/iPhoneOS toolchain. Typecheck is not a device UI test.
"""
from pathlib import Path
import difflib
import os
import platform
import re
import shutil
import subprocess
import tempfile
import unittest

from ios15_swiftui_probe import ios15_compat_args

ROOT = Path(__file__).resolve().parents[1]
PICKER = ROOT / 'src/ios/Views/Providers/UnifiedModelPicker.swift'
SOURCE = PICKER.read_text()
START = '    @ToolbarContentBuilder\n    private var toolbarContent: some ToolbarContent {'
END = '    /// A stable "which System row" key'


def toolbar(source):
    return START + source.split(START, 1)[1].split(END, 1)[0]


def item_bodies(source):
    # Toolbar items contain balanced action/label closures; avoid fragile line counts.
    items = []
    for match in re.finditer(r'ToolbarItem\(placement: (\.\w+)\)\s*\{', source):
        opening = match.end() - 1
        level = 1
        cursor = opening + 1
        while cursor < len(source) and level:
            if source[cursor] == '{':
                level += 1
            elif source[cursor] == '}':
                level -= 1
            cursor += 1
        if level:
            raise AssertionError('Unbalanced ToolbarItem body')
        items.append((match[1], source[opening + 1:cursor - 1]))
    return items


def baseline_gate(orig_stripped: str, stripped: str, accepted) -> str | None:
    """Shared accepted-diff gate. Returns None when every non-equal diff block
    adds at least one line carrying an accepted marker, else a failure reason.
    """
    sm = difflib.SequenceMatcher(None, orig_stripped.splitlines(), stripped.splitlines())
    for tag, i1, i2, j1, j2 in sm.get_opcodes():
        if tag == 'equal':
            continue
        added_lines = stripped.splitlines()[j1:j2]
        if not any(any(frag in line for frag in accepted) for line in added_lines):
            return (f'removed {orig_stripped.splitlines()[i1:i2]!r} '
                    f'added {added_lines!r}')
    return None


def accepted_performance_baseline(source: str) -> str:
    """Recognize ONLY the exact, separately approved provider-performance delta.

    The old b113f88 toolbar guard predates the bounded worker. Pin its new
    non-toolbar bytes to the first approved 388 commit, then apply the original
    legacy gate to the released 387 source. This is not a marker-based allowance
    for arbitrary worker/code/comment changes; any byte drift fails closed.
    """
    path = 'src/ios/Views/Providers/UnifiedModelPicker.swift'
    def historical(commit):
        return subprocess.run(['git', 'show', commit + ':' + path], cwd=ROOT,
                              text=True, capture_output=True, check=True).stdout
    approved = historical('ecddbef45c77041ea5f70e6a7ea0aa7728580289')
    previous = historical('6d32564fd545538864e6e63b9b57dde634390d44')
    current_masked = source.replace(toolbar(source), '<TOOLBAR>')
    approved_masked = approved.replace(toolbar(approved), '<TOOLBAR>')
    # Session-only display delta is pinned byte-for-byte, not marker-whitelisted.
    # Its separate suite also compares routing/toolbar/selection to released389.
    import hashlib
    session_digest = '86d1255602cfb80aa9ee14d91b8b8d5aa77d2d1e5b1a27b38193eedf3ed53820'
    from test_picker_quota_20261219 import project_picker_quota
    projected_masked = current_masked
    if current_masked != approved_masked and hashlib.sha256(current_masked.encode()).hexdigest() != session_digest:
        projected_masked = project_picker_quota(source)
    if current_masked != approved_masked and hashlib.sha256(projected_masked.encode()).hexdigest() != session_digest:
        raise AssertionError('Unexpected non-toolbar drift outside the exact approved 388/389 performance source')
    return previous.replace(toolbar(previous), '<TOOLBAR>')


class SourceContracts(unittest.TestCase):
    def test_commit_and_cancel_have_separate_items(self):
        items = item_bodies(toolbar(SOURCE))
        # [T-picker-refresh-all] A dedicated refresh item was added at
        # topBarTrailing; the commit/cancel contract below is unchanged and is
        # still asserted on the item that actually carries it.
        self.assertEqual([p for p, _ in items],
                         ['.topBarLeading', '.topBarTrailing', '.topBarTrailing'])
        leading = items[0][1]
        self.assertIn('Button("Cancel") { dismiss() }', leading)
        self.assertNotIn('onAddMulti', leading)
        self.assertNotIn('Button("Add', leading)

        commit = next(body for _, body in items if 'Button("Add (' in body)
        self.assertIn('Button("Add (\\(selectedEntryIds.count))")', commit)
        self.assertEqual(commit.count('config.onAddMulti?(selectedEntryIds)'), 1)
        self.assertLess(commit.index('config.onAddMulti?'), commit.index('dismiss()'))
        self.assertIn('.disabled(selectedEntryIds.isEmpty)', commit)
        self.assertIn('Button("Done") { dismiss() }', commit)
        self.assertIn('} else {', commit)

        # The added item is exactly the refresh action — no commit logic leaks
        # into it, and it is not a second way to dismiss the picker.
        refresh = next(body for _, body in items
                       if 'arrow.clockwise' in body or 'isRefreshingAll' in body)
        self.assertIn('refreshAllModels()', refresh)
        self.assertNotIn('onAddMulti', refresh)
        self.assertNotIn('selectedEntryIds', refresh)

    def test_toolbar_verbatim_from_original_project_history(self):
        history = subprocess.run(['git', 'show',
                                  '255a24feac02ab02ab24535bceee3207d0204112:src/ios/Views/Providers/UnifiedModelPicker.swift'],
                                 cwd=ROOT, text=True, capture_output=True, check=True).stdout
        # [T-picker-refresh-all] The original toolbar ITEMS must still appear
        # verbatim; the accepted addition is a separate ToolbarItem placed
        # before them. Compared item-by-item so the refresh item cannot
        # silently alter the commit/cancel bodies.
        current_items = [body for _, body in item_bodies(toolbar(SOURCE))]
        original_items = [body for _, body in item_bodies(toolbar(history))]
        for body in original_items:
            self.assertTrue(
                any(body.strip() in candidate for candidate in current_items),
                'original toolbar item missing or altered: {!r}'.format(body[:80])
            )

    def test_only_toolbar_changed_from_accepted_baseline(self):
        original = subprocess.run(['git', 'show', 'b113f88:src/ios/Views/Providers/UnifiedModelPicker.swift'],
                                  cwd=ROOT, text=True, capture_output=True, check=True).stdout
        # Baseline b113f88 accepted only the toolbar change (the original suite
        # asserted byte-equality after masking the toolbar). This round ALSO
        # adds the [T-115-picker-unlisted] entryRow fix — the session picker
        # must surface `isUnavailableFromProvider` ("Not listed by provider")
        # exactly like the provider-detail page does. Those accepted edits are
        # whitelisted by content; anything ELSE still fails the guard.
        # The new bounded sorting/catalog flow is an explicitly approved
        # change, not part of the older toolbar-only contract. Require its
        # complete non-toolbar bytes to match the immutable approved commit.
        stripped = accepted_performance_baseline(SOURCE)
        orig_stripped = original.replace(toolbar(original), '<TOOLBAR>')
        accepted = ('unlisted', 'Not listed by provider', 'no longer lists', 'T-115-quota', 'T-picker-refresh-all', 'isRefreshingAll', 'refreshNote', 'refreshAllModels', 'T-quota-header-balance', 'T-quota-threshold', 'quotaTint', 'quotaBackground', 'cachedQuota', 'HStack(spacing: 8)', 'T-quota-header-balance', 'T-picker-pin-selected', 'T-picker-select-section', 'T-picker-pin-scroll', 'scrollProxy', 'ScrollViewProxy', 'scrollTo', 'ScrollViewReader', 'T-picker-provider-recency', 'rememberProvider', 'orderedByLastUsedProvider', 'sessionId', 'T-provider-group-order', 'ProviderGroupOrder.types(in: store.instances)')
        # [T-115-picker-unlisted] Accept diff BLOCKS whose added lines carry an
        # accepted marker (the entryRow unlisted fix); the block's removed
        # lines are the pre-fix counterparts of those same edits and go with
        # them. Anything else still fails the guard.
        failure = baseline_gate(orig_stripped, stripped, accepted)
        if failure:
            self.fail(f'Unexpected picker edit vs baseline b113f88: {failure}')

    def test_whitelist_rejects_bare_comments_and_code(self):
        # Negative gate: a comment-only insertion or an arbitrary behavioral
        # edit NOT carrying an accepted marker must FAIL the baseline guard —
        # there is no comment-whitelist hole. Both fixtures are built on
        # orig_stripped (baseline b113f88, which contains NO accepted markers),
        # so any non-equal block is by construction unmarked and must fail.
        original = subprocess.run(['git', 'show', 'b113f88:src/ios/Views/Providers/UnifiedModelPicker.swift'],
                                  cwd=ROOT, text=True, capture_output=True, check=True).stdout
        stripped = SOURCE.replace(toolbar(SOURCE), '<TOOLBAR>')
        orig_stripped = original.replace(toolbar(original), '<TOOLBAR>')
        accepted = ('unlisted', 'Not listed by provider', 'no longer lists', 'T-115-quota', 'T-picker-refresh-all', 'isRefreshingAll', 'refreshNote', 'refreshAllModels', 'T-quota-header-balance', 'T-quota-threshold', 'quotaTint', 'quotaBackground', 'cachedQuota', 'HStack(spacing: 8)', 'T-quota-header-balance', 'T-picker-pin-selected', 'T-picker-select-section', 'T-picker-pin-scroll', 'scrollProxy', 'ScrollViewProxy', 'scrollTo', 'ScrollViewReader', 'T-picker-provider-recency', 'rememberProvider', 'orderedByLastUsedProvider', 'sessionId', 'T-provider-group-order', 'ProviderGroupOrder.types(in: store.instances)')

        # 1) Bare comment inserted into the baseline: must FAIL.
        lines = orig_stripped.splitlines()
        lines.insert(10, '            // anything goes?')
        comment_tampered = '\n'.join(lines)
        failure = baseline_gate(orig_stripped, comment_tampered, accepted)
        self.assertIsNotNone(
            failure,
            'a comment-only diff block must not whitelist itself')

        # 2) Sneaky behavioral edit on the baseline: must FAIL.
        behavior_tampered = orig_stripped.replace(
            'guard !disabled else { return }',
            'guard !disabled, false else { return } // disable rows always')
        failure = baseline_gate(orig_stripped, behavior_tampered, accepted)
        self.assertIsNotNone(
            failure,
            'an unmarked behavioral edit must not pass the gate')

    def test_exact_performance_gate_rejects_unknown_worker_or_comment_drift(self):
        # A broad accepted-marker whitelist would also accept this legitimate-
        # looking change. The exact pinned source must reject it instead.
        self.assertIsInstance(accepted_performance_baseline(SOURCE), str)
        changed = SOURCE.replace('guard !state.releasePreparing', 'guard false && !state.releasePreparing', 1)
        if changed == SOURCE:
            changed = SOURCE.replace('if running {', 'if false && running {', 1)
        self.assertNotEqual(changed, SOURCE)
        with self.assertRaisesRegex(AssertionError, 'non-toolbar drift'):
            accepted_performance_baseline(changed)
        with self.assertRaisesRegex(AssertionError, 'non-toolbar drift'):
            accepted_performance_baseline(SOURCE + '\n// T-picker-cold-sort is not permission for arbitrary edits\n')

    def test_session_picker_surfaces_provider_unlisted(self):
        # [T-115-picker-unlisted] The session picker row must show + block
        # models the provider no longer lists (absentSince set), instead of
        # rendering them as selectable like the provider-detail page's
        # "供应商未列出": red tag, dimmed row, no quick test, no selection.
        self.assertIn('let unlisted = entry.isUnavailableFromProvider', SOURCE)
        self.assertIn('Text("Not listed by provider")', SOURCE)
        self.assertIn('foregroundStyle(.red.opacity(0.8))', SOURCE)
        self.assertIn('if !unlisted {\n                    quickTestButton(entry)', SOURCE)
        self.assertIn('.opacity(disabled || unlisted ? 0.55 : 1)', SOURCE)
        self.assertIn('guard !disabled, !unlisted else { return }', SOURCE)

    def test_existing_commit_chains_are_retained(self):
        detail = (ROOT / 'src/ios/Views/Providers/ModelGroupDetailView.swift').read_text()
        slot = (ROOT / 'src/ios/Views/Providers/GroupSlotPicker.swift').read_text()
        store = (ROOT / 'src/ios/Providers/ProviderConfigStore.swift').read_text()
        self.assertIn('onAddMulti:', detail)
        self.assertIn('store.updateGroup(group)', detail)
        self.assertIn('onAddMulti:', slot)
        self.assertIn('ProviderConfigStore.shared.addGroup(group)', slot)
        self.assertIn('assign(group.id)', slot)
        self.assertIn('func addGroup(', store)
        self.assertIn('func updateGroup(', store)
        self.assertIn('options: .atomic', store)


class IOSSwiftUITypecheck(unittest.TestCase):
    def test_exact_toolbar_compiles_for_ios15_5(self):
        if platform.system() != 'Darwin' or not shutil.which('xcrun'):
            if os.environ.get('V64R_REQUIRE_SWIFT') == '1':
                self.fail('Xcode/iPhoneOS SwiftUI typecheck required, but unavailable')
            self.skipTest('Xcode/iPhoneOS SDK unavailable; SwiftUI toolbar NOT compiled')
        sdk = os.environ.get('MINIS_IOS_SDK') or subprocess.run(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'],
                             text=True, capture_output=True, check=True).stdout.strip()
        wrapper = '''import SwiftUI
struct ProviderInstance { var id: String; var isEnabled: Bool }
struct ModelEntry { var isUnavailableFromProvider: Bool }
struct ModelRefreshOutcome { let label: String; let succeeded: Bool }
class ProviderConfigStore: ObservableObject {
    var instances: [ProviderInstance] = []
    var modelEntries: [ModelEntry] = []
    @discardableResult
    func refreshModels(for instance: ProviderInstance) async -> ModelRefreshOutcome {
        ModelRefreshOutcome(label: instance.id, succeeded: true)
    }
}
struct PickerToolbarConfig { var onAddMulti: ((Set<String>) -> Void)? }
struct PickerToolbarHarness: View {
    let isMulti: Bool
    @State private var selectedEntryIds: Set<String> = []
    @State private var isRefreshingAll = false
    @State private var refreshNote: String?
    @ObservedObject var store = ProviderConfigStore()
    let config: PickerToolbarConfig
    @Environment(\\.dismiss) private var dismiss
    func loadSections() {}
    var body: some View { Text("Harness").toolbar { toolbarContent } }
''' + toolbar(SOURCE) + '\n}\n'
        with tempfile.TemporaryDirectory(prefix='model-picker-toolbar-') as temporary:
            fixture = Path(temporary) / 'PickerToolbar.swift'
            fixture.write_text(wrapper)
            result = subprocess.run(['xcrun', '--sdk', 'iphoneos', 'swiftc', '-swift-version', '5',
                                     '-typecheck', '-sdk', sdk, '-target', 'arm64-apple-ios15.5',
                                     '-module-cache-path', str(Path(temporary) / 'ModuleCache'),
                                     *ios15_compat_args(ROOT / 'src/ios', temporary, sdk), str(fixture)],
                                    text=True, capture_output=True, timeout=180)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            print('iOS 15.5 SwiftUI exact toolbar typecheck: PASS (not a rendered UI test)')


if __name__ == '__main__':
    print('Source contracts + optional SwiftUI compile only; no device/config changes.', flush=True)
    unittest.main(verbosity=2)
