#!/usr/bin/env python3
"""Offline picker-quota source checks and real Swift 5/6 callback/loader fixtures.

No UI rendering, credentials, Defaults writes or transport. Called by the
existing test_session_picker_display_20261127.py CI entry; independently runnable.
V64R_REQUIRE_SWIFT=1 / --require-native fail closed without Apple Swift/Combine.
"""
from pathlib import Path
import argparse
import hashlib
import json
import os
import platform
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
FIX = ROOT / 'scripts/fixtures'
PICKER_PATH = 'src/ios/Views/Providers/UnifiedModelPicker.swift'
SOURCE = (ROOT / PICKER_PATH).read_text()
PROVIDERS = (ROOT / 'src/ios/Views/Providers/ProviderInstancesView.swift').read_text()
SERVICE = (ROOT / 'src/ios/Providers/ProviderQuotaService.swift').read_text()
PROJECTION_SHA = 'c3bd29de55285cb59c3095c10a788ddc2ac1285667309db9004d5f9775e06e61'
BEFORE_SHA = '86d1255602cfb80aa9ee14d91b8b8d5aa77d2d1e5b1a27b38193eedf3ed53820'
if not __debug__:
    raise RuntimeError('picker-quota exact source checks require Python without -O')


def declaration(source, marker):
    start = source.index(marker)
    end = source.index('{', start) + 1
    depth = 1
    while depth:
        if source[end] == '{':
            depth += 1
        elif source[end] == '}':
            depth -= 1
        end += 1
    return source[start:end]


def contents(source, marker):
    text = declaration(source, marker)
    return text[text.index('{') + 1:-1]


def mask_toolbar(source):
    start = '    @ToolbarContentBuilder\n    private var toolbarContent: some ToolbarContent {'
    end = '    /// A stable "which System row" key'
    block = start + source.split(start, 1)[1].split(end, 1)[0]
    assert source.count(block) == 1, 'ambiguous toolbar'
    return source.replace(block, '<TOOLBAR>', 1)


def digest(text):
    return hashlib.sha256(text.encode()).hexdigest()


def project_picker_quota(source):
    """Invert five fixed, unique hunks and retain the entire old masked digest.

    The JSON itself is pinned. No delta is learned from the current worktree,
    no marker allowance, and no digest-only bypass for a changed unrelated line.
    """
    raw = (FIX / 'picker_quota_projection_20261219.json').read_bytes()
    assert hashlib.sha256(raw).hexdigest() == PROJECTION_SHA, 'unreviewed picker-quota projection JSON'
    spec = json.loads(raw)
    assert spec['schema'] == 1 and spec['path'] == PICKER_PATH
    assert spec['masked_before_sha256'] == BEFORE_SHA
    current = mask_toolbar(source)
    # Only this exact fully reviewed current source may be inverse-projected.
    # Restore nine locale-safe interpolation edits and three quota hint rows,
    # then retain the original digest and every historical hunk check below.
    if digest(current) == '114e850ac510ff8e9d9530ef40ac80161f84b945ed3abbabe3b3328acab20934':
        formats = (
            ('AppLocalizedFormat("Copied: %@", group.name)', 'AppLocalized("Copied: \\(group.name)")', 1),
            ('AppLocalizedFormat("%lld models", Int64(total))', 'AppLocalized("\\(total) models")', 2),
            ('AppLocalizedFormat("%lld models · all unavailable", Int64(total))', 'AppLocalized("\\(total) models · all unavailable")', 1),
            ('AppLocalizedFormat("%lld/%lld available", Int64(available), Int64(total))', 'AppLocalized("\\(available)/\\(total) available")', 1),
            ('strategy == .fallback ? AppLocalized("FB") : AppLocalized("LB")', 'strategy == .fallback ? "FB" : "LB"', 1),
            ('AppLocalizedFormat("Copied: %@", entry.model.displayName)', 'AppLocalized("Copied: \\(entry.model.displayName)")', 2),
            ('AppLocalizedFormat("Show %lld models", Int64(item.entries.count))', 'AppLocalized("Show \\(item.entries.count) models")', 1),
        )
        for after, before, count in formats:
            assert current.count(after) == count, 'missing/duplicated reviewed localization interpolation'
            current = current.replace(after, before)
        for row in ('                    if let instance = store.instance(for: entry.providerInstanceId),\n                       let route = SubscriptionQuotaRoute(instance) {\n                        SubscriptionQuotaHint(route: route, model: entry.model.id)\n                    }\n', '                if let route = SubscriptionQuotaRoute(item.instance) {\n                    SubscriptionQuotaHint(route: route, model: nil)\n                }\n', '                if let instance = store.instance(for: entry.providerInstanceId),\n                   let route = SubscriptionQuotaRoute(instance) {\n                    SubscriptionQuotaHint(route: route, model: entry.model.id)\n                }\n'):
            assert current.count(row) == 1, 'missing or duplicated subscription hint'
            current = current.replace(row, '', 1)
    assert digest(current) == spec['masked_after_sha256'], 'Unexpected non-toolbar drift in picker-quota source'
    assert len(spec['hunks']) == 5
    for hunk in spec['hunks']:
        before, after = hunk['before'], hunk['after']
        assert digest(before) == hunk['before_sha256'] and digest(after) == hunk['after_sha256']
        assert current.count(after) == 1, ('missing/duplicate picker-quota hunk', hunk['name'])
        current = current.replace(after, before, 1)
    assert digest(current) == BEFORE_SHA, 'Unexpected non-toolbar drift outside picker-quota hunks'
    return current


BADGE = declaration(SOURCE, '@MainActor private struct SessionPickerQuotaBadge: View')
QUOTA_EVENT = '.onReceive(NotificationCenter.default.publisher(for: ProviderQuotaService.displayDidChange)'
DEFAULTS_EVENT = '.onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)'
WARM = declaration(SOURCE[SOURCE.index('struct UnifiedModelPicker: View'):], '.task {')
LEGACY = declaration(SOURCE, '    private var legacyQuotaChanges:')


def callback_source():
    """Execute production handler/project bodies with a synthetic notification center.

    Only SwiftUI state storage is replaced by ordinary actor-isolated fields.
    The body and publisher wiring still have separate source/iOS typecheck gates.
    """
    fields = '''@MainActor final class PickerQuotaCallbackProbe {
    var scope: ProviderQuotaRowProjectionLoader.Scope
    let loader: ProviderQuotaRowProjectionLoader
    var visible = false
    var lastThreshold = ProviderQuotaService.lowThresholdUSD
    let quotaService = ProviderQuotaService.shared
    var quotaNotices = 0
    var defaultsNotices = 0
    var subscriptions = Set<AnyCancellable>()
    init(scope: ProviderQuotaRowProjectionLoader.Scope, loader: ProviderQuotaRowProjectionLoader) {
        self.scope = scope; self.loader = loader
    }
'''
    result = fields + declaration(BADGE, '    private func project()') + '\n'
    for name, marker in [('appear()', '.onAppear {'), ('disappear()', '.onDisappear {'),
                         ('scopeChanged()', '.onChange(of: scope)')]:
        body = contents(BADGE, marker)
        if name == 'scopeChanged()':
            body = body.split('_ in', 1)[1]
        result += '    func ' + name + ' {' + body + '}\n'
    for name, marker, prefix, arg in [
        ('quota(_ note: Notification)', QUOTA_EVENT, 'quotaNotices += 1;', 'note in'),
        ('defaults()', DEFAULTS_EVENT, 'defaultsNotices += 1;', '_ in')]:
        body = contents(BADGE, marker).split(arg, 1)[1]
        result += '    func ' + name + ' {' + prefix + body + '}\n'
    result += '''    func connect(_ center: NotificationCenter) {
        center.publisher(for: ProviderQuotaService.displayDidChange).receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.quota($0) }.store(in: &subscriptions)
        center.publisher(for: UserDefaults.didChangeNotification).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.defaults() }.store(in: &subscriptions)
    }
}
@MainActor final class PickerLegacyProbe {
    struct Config { var useSessionDisplaySnapshots: Bool }
    let config: Config
    let quotaService = ProviderQuotaService.shared
    init(session: Bool) { config = Config(useSessionDisplaySnapshots: session) }
''' + LEGACY + '''
    func listen(_ receive: @escaping (Int) -> Void) -> AnyCancellable {
        legacyQuotaChanges.sink(receiveValue: receive)
    }
}
@MainActor final class PickerWarmProbe {
    final class Recorder {
        var calls: [[String]] = []
        func refreshAllIfNeeded(instances: [ProviderInstance]) { calls.append(instances.map(\\.id)) }
    }
    let store = ProviderConfigStore.shared
    let quotaService = Recorder()
    func warm() async {
''' + contents(WARM, '.task {') + '\n    }\n}\n'
    return result


def native_source():
    support = (FIX / 'provider_quota_row_projection.swift').read_text().split('// PRODUCTION_LOADER', 1)[0]
    start = support.index('    @MainActor private var globalDisplayRevision = 0')
    end = support.index('    struct QuotaInfo {', start)
    # Reuse the real coalescing relay and revision getter, not the old global
    # revision stub. This fixture posts to its own synthetic service only.
    relay = declaration(SERVICE, '    @MainActor private lazy var displayRelay =')
    getter = declaration(SERVICE, '    @MainActor func displayRevision(for instanceId:')
    support = support[:start] + relay + '\n' + getter + '''
    @MainActor func advanceDisplayRevision(for id: String?) { displayRelay.enqueue(id) }
''' + support[end:]
    changes = SERVICE.split('// BEGIN PROVIDER_DISPLAY_CHANGES', 1)[1].split('// END PROVIDER_DISPLAY_CHANGES', 1)[0]
    loader = declaration(PROVIDERS, '@MainActor final class ProviderQuotaRowProjectionLoader:')
    gate_source = (FIX / 'provider_quota_row_projection.swift').read_text()
    gate = declaration(gate_source, 'final class RowReadGate:')
    return (support + changes + '\n' + loader + '\n' + gate + '\n' + callback_source() + '\n' +
            (FIX / 'picker_quota_events_20261219.swift').read_text())


class PickerQuotaSourceContracts(unittest.TestCase):
    def test_inverse_matches_entire_previous_source_and_old_digest(self):
        self.assertEqual(digest(project_picker_quota(SOURCE)), BEFORE_SHA)
        before = subprocess.check_output(['git', 'show',
            '5f74dca86480ab6bf7c840d7ea10b6beb92ce544:' + PICKER_PATH], cwd=ROOT, text=True)
        self.assertEqual(project_picker_quota(SOURCE), mask_toolbar(before))
        self.assertEqual(digest(mask_toolbar(before)), BEFORE_SHA)

    def test_inverse_rejects_missing_duplicate_moved_and_unrelated_bytes(self):
        spec = json.loads((FIX / 'picker_quota_projection_20261219.json').read_text())
        mutants = [SOURCE + '\n// T-115-quota unknown drift\n',
                   SOURCE.replace('if running {', 'if false && running {', 1)]
        for h in spec['hunks']:
            after = h['after']
            mutants.extend([SOURCE.replace(after, h['before'], 1),
                            SOURCE.replace(after, after + after, 1),
                            SOURCE.replace(after, '', 1) + '\n' + after,
                            SOURCE.replace(after, after + ' ', 1)])
        for index, mutant in enumerate(mutants):
            self.assertTrue(mutant != SOURCE, 'mutation did not change source: ' + str(index))
            with self.subTest(index=index), self.assertRaises(AssertionError):
                project_picker_quota(mutant)
        print('PASS picker-quota inverse: 22 missing/duplicate/moved/unrelated mutants rejected')

    def test_session_does_not_subscribe_to_legacy_global_stream(self):
        self.assertNotIn('@ObservedObject private var quotaService', SOURCE)
        branch = declaration(LEGACY, 'if config.useSessionDisplaySnapshots')
        self.assertIn('return Empty<Int, Never>().eraseToAnyPublisher()', branch)
        self.assertNotIn('$revision', branch)
        self.assertEqual(SOURCE.count('quotaService.$revision'), 1)
        self.assertIn('return quotaService.$revision.receive(on: DispatchQueue.main).eraseToAnyPublisher()', LEGACY)
        self.assertIn('.onReceive(legacyQuotaChanges)', SOURCE)
        self.assertIn('if !config.useSessionDisplaySnapshots { legacyQuotaRevision = revision }', SOURCE)

    def test_badge_filters_ids_thresholds_and_hidden_projection(self):
        self.assertNotIn('quotaService.$revision', BADGE)
        self.assertIn('quotaRevision: quotaService.displayRevision(for: scope.instanceId)', BADGE)
        self.assertIn('guard visible else { return }', declaration(BADGE, 'private func project()'))
        self.assertIn('note.object == nil || note.object as? String == scope.instanceId', contents(BADGE, QUOTA_EVENT))
        threshold = contents(BADGE, DEFAULTS_EVENT)
        self.assertLess(threshold.index('guard current != lastThreshold'), threshold.index('lastThreshold = current'))
        self.assertLess(threshold.index('lastThreshold = current'), threshold.index('project()'))
        self.assertIn('@State private var lastThreshold', BADGE)
        self.assertIn('visible = false; loader.cancel()', contents(BADGE, '.onDisappear {'))
        for forbidden in ['cachedQuota(', 'refreshQuota(', 'URLSession', 'KeychainHelper']:
            self.assertNotIn(forbidden, BADGE)
        self.assertEqual(SOURCE.count('SessionPickerQuotaBadge(scope: sessionQuotaScope('), 2)

    def test_warmup_cancels_before_refresh_and_retains_one_service_call(self):
        body = contents(WARM, '.task {')
        self.assertIn('Task.sleep(nanoseconds: 350_000_000)', body)
        self.assertLess(body.index('Task.sleep'), body.index('guard !Task.isCancelled'))
        self.assertLess(body.index('guard !Task.isCancelled'), body.index('quotaService.refreshAllIfNeeded'))
        self.assertEqual(SOURCE.count('quotaService.refreshAllIfNeeded(instances: store.instances)'), 1)
        self.assertNotIn('refreshAllIfNeeded', contents(SOURCE[SOURCE.index('struct UnifiedModelPicker: View'):], '.onAppear {'))

    def test_native_fixture_uses_production_bodies_relay_and_read_fences(self):
        text = native_source()
        self.assertIn(declaration(PROVIDERS, '@MainActor final class ProviderQuotaRowProjectionLoader:'), text)
        self.assertIn(declaration(SERVICE, '@MainActor final class ProviderDisplayChangeRelay'), text)
        self.assertIn(declaration(SERVICE, 'struct ProviderDisplayChangeSet'), text)
        self.assertIn(LEGACY, text)
        self.assertIn(declaration(BADGE, 'private func project()'), text)
        for marker, delimiter in [(QUOTA_EVENT, 'note in'), (DEFAULTS_EVENT, '_ in')]:
            self.assertIn(contents(BADGE, marker).split(delimiter, 1)[1], text)
        self.assertIn(contents(WARM, '.task {'), text)
        self.assertIn('ProviderQuotaService.shared.displayRevision(for: scope.instanceId) == revision', text)
        for forbidden in ['URLSession(', 'SecItemCopyMatching(', 'UserDefaults.standard', 'Data(contentsOf:']:
            self.assertNotIn(forbidden, text)
        for marker in ['notification count', 'unrelated Defaults', 'interleaved provider', 'hidden callback',
                       'late stale', 'wildcard', 'warm cancellation', 'PICKER_QUOTA_NATIVE_PASS']:
            self.assertIn(marker, text)


def source_checks():
    if not __debug__:
        raise RuntimeError('picker-quota source assertions require Python without -O')
    result = unittest.TextTestRunner(verbosity=2).run(unittest.defaultTestLoader.loadTestsFromTestCase(PickerQuotaSourceContracts))
    if not result.wasSuccessful():
        raise AssertionError('picker-quota source checks failed')
    return result.testsRun


def run_native(directory, require_native=False):
    compiler = shutil.which('swiftc')
    if not compiler or platform.system() != 'Darwin':
        print('PICKER-QUOTA NATIVE NOTRUN: Apple Swift/Combine toolchain unavailable')
        if require_native or os.getenv('V64R_REQUIRE_SWIFT') == '1' or platform.system() == 'Darwin':
            raise RuntimeError('required picker-quota Swift 5/6 production fixture NOTRUN')
        return False
    directory = Path(directory)
    file = directory / 'picker-quota.swift'
    file.write_text(native_source())
    for mode in ['5', '6']:
        binary = directory / ('picker-quota-' + mode)
        subprocess.run([compiler, '-swift-version', mode, '-parse-as-library', str(file), '-o', str(binary)], check=True, timeout=120)
        result = subprocess.run([str(binary)], capture_output=True, text=True, check=True, timeout=45)
        assert 'PICKER_QUOTA_NATIVE_PASS' in result.stdout, result.stdout + result.stderr
        print('PASS actual Swift ' + mode + ' picker quota callbacks/relay/loader (synthetic memory, not UI)')
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-native', action='store_true')
    args = parser.parse_args()
    source_checks()
    with tempfile.TemporaryDirectory(prefix='picker-quota-') as directory:
        run_native(directory, args.require_native)
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
