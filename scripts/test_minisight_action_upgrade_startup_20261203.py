#!/usr/bin/env python3
"""Action-upgrade startup wiring + verbatim Swift coordinator execution.
No device access, networking, app build, or installation. Native tests use a
manual queue and declared generator fixtures, not a SwiftUI/PNG runtime claim.
"""
from pathlib import Path
import os, platform, shutil, subprocess, sys, tempfile, unittest

R = Path(__file__).resolve().parents[1]
CAT = R / 'src/ios/Agent/Chat/MiniSightCatalog.swift'
MODEL = R / 'src/ios/Agent/Chat/MSWebsiteModel.swift'
APP = R / 'src/ios/MinisApp.swift'
VIEW = R / 'src/ios/MiniSightInAppRuntime.swift'
FIX = R / 'scripts/fixtures/minisight_action_startup_20261203'
BEGIN = '// BEGIN MINISIGHT ACTION UPGRADE COORDINATOR'
END = '// END MINISIGHT ACTION UPGRADE COORDINATOR'
REQUIRE = '--require-native' in sys.argv
if REQUIRE: sys.argv.remove('--require-native')
NATIVE = platform.system() == 'Darwin' and shutil.which('xcrun') is not None


def coordinator(text):
    assert text.count(BEGIN) == text.count(END) == 1, 'coordinator boundaries missing/ambiguous'
    return text.split(BEGIN, 1)[1].split(END, 1)[0]


def wiring(app, view, catalog):
    start = 'MiniSightActionUpgradeCoordinator.shared.start()'
    assert app.count(start) == 1, 'one process bootstrap required'
    init = app.split('    var body: some Scene {', 1)[0]
    assert start in init, 'must start independently of conditional view lifecycle'
    assert init.index('MSDiagConfigure(') < init.index(start), 'diagnostics ready before scheduling'
    assert 'upgradeCurrentActionsIfNeeded' not in view, 'view still owns resource upgrades'
    assert 'if force { _ = try? MiniSightAssetCatalog.snapshot() }' in view, 'preserve presentation refresh'
    s = coordinator(catalog)
    for required in (
        'MiniSightAssetCatalog.io.async(execute: work)',
        'FileManager.default.fileExists(atPath: MiniSightAssetCatalog.metadataURL.path)',
        'MSWebsiteModel.upgradeCurrentActionsIfNeeded(operation: MiniSightAssetOperation())',
        'guard !started else { lock.unlock(); return }',
        'guard !scheduled else { lock.unlock(); return }',
        'forName: MiniSightAssetCatalog.didChange, object: nil, queue: nil',
        'pending = false', 'let again = pending',
        'if !again { scheduled = false }', 'if again { schedule { self.runNext() } }',
    ): assert required in s, required
    assert s.count('upgradeCurrentActionsIfNeeded(') == 1
    for forbidden in ('Timer(', 'asyncAfter(', 'snapshot()', 'ensureDefaultIfAbsent(',
                      'activateDefault(', 'UserDefaults.', 'setVisible(', 'publishChange()'):
        assert forbidden not in s, 'startup must not '+forbidden
    return s


class SourceTests(unittest.TestCase):
    def test_startup_not_conditional_on_pet(self):
        wiring(APP.read_text(), VIEW.read_text(), CAT.read_text())

    def test_original_transaction_guards_remain(self):
        m = MODEL.read_text()
        for token in ('guard stored.valid, stored == comparable else',
                      'if actionUpgradeComplete(installed, capability:',
                      'guard try Pack.read(root, update.path, limit: Pack.manifestLimit) == update.old',
                      'try operation.beginCommit()',
                      'for update in updates {',
                      'guard try Pack.read(root, update.path, limit: Pack.manifestLimit) == update.next',
                      'try Pack.save(update.old, root: root, path: update.path)',
                      'DispatchQueue.main.async { MiniSightAssetCatalog.publishChange() }'):
            self.assertIn(token, m)

    def test_existing_app_refresh_still_updates_selection(self):
        v = VIEW.read_text().split('private func refreshPetResources(force: Bool)', 1)[1].split('@State private var lastSettingsRevision', 1)[0]
        for token in ('guard !assetRefreshInFlight else { return }',
                      'let identity = MiniSightAppFiles.petIdentity',
                      'MiniSightAppFiles.renderSelection()', 'petImage = selection.image',
                      'actionManifestPath = selection.manifest', 'updateOwnershipMarker()'):
            self.assertIn(token, v)

    def test_notification_and_diagnostics_preserved(self):
        c = CAT.read_text(); s = coordinator(c)
        for code in ('8600', '8601', '8602', '8603'): self.assertIn(code, s)
        self.assertIn('NotificationCenter.default.post(name: didChange, object: nil)', c)
        self.assertIn('CFNotificationName(resourceNotification as CFString), nil, nil, true)', c)
        self.assertIn('center.removeObserver(observer)', s)

    def test_old_wiring_and_static_mutants_rejected(self):
        a, v, c = APP.read_text(), VIEW.read_text(), CAT.read_text()
        cases = [
            (a.replace('MiniSightActionUpgradeCoordinator.shared.start()', ''), v, c),
            (a, v+'\n// upgradeCurrentActionsIfNeeded remains view-owned', c),
            (a, v, c.replace('guard !started else', 'guard true else')),
            (a, v, c.replace('guard !scheduled else', 'guard true else')),
            (a, v, c.replace('let again = pending', 'let again = false')),
            (a, v, c.replace('MiniSightAssetCatalog.io.async(execute: work)', 'DispatchQueue.main.async(execute: work)')),
            (a, v, c.replace('if again { schedule { self.runNext() } }', 'schedule { self.runNext() }')),
        ]
        for index, values in enumerate(cases):
            with self.subTest(index=index), self.assertRaises(AssertionError): wiring(*values)

    def test_native_gate_is_wired_into_both_ci_routes(self):
        command = 'python3 scripts/test_minisight_action_upgrade_startup_20261203.py --require-native'
        self.assertIn(command, (R/'.github/workflows/openminis-app.yml').read_text())
        self.assertIn(command, (R/'scripts/ci_select_tests.py').read_text())
        self.assertIn("'scripts/test_minisight_action_upgrade_startup_20261203.py'", (R/'scripts/ci_select_tests.py').read_text())


@unittest.skipUnless(NATIVE, 'native Swift not run: macOS/Xcode unavailable')
class NativeTests(unittest.TestCase):
    def test_verbatim_coordinator_and_compiled_mutants(self):
        s = coordinator(CAT.read_text())
        prelude = (FIX/'Support.swift').read_text()
        main = (FIX/'main.swift').read_text()
        mutations = [
            ('startup', 'guard !started else', 'guard !started || ProcessInfo.processInfo.processIdentifier > 0 else'),
            ('coalesce', 'guard !scheduled else', 'guard !scheduled || ProcessInfo.processInfo.processIdentifier > 0 else'),
            ('followup', 'let again = pending', 'let again = pending && ProcessInfo.processInfo.processIdentifier < 0'),
        ]
        sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
        arch = 'arm64' if platform.machine() == 'arm64' else 'x86_64'
        with tempfile.TemporaryDirectory(prefix='minisight-action-startup-') as td:
            p = Path(td); (p/'main.swift').write_text(main)
            for version in ('5', '6'):
                for name, code in [('production', s)]+[(name, s.replace(old, new, 1)) for name, old, new in mutations]:
                    (p/'Coordinator.swift').write_text(prelude+code)
                    binary = p/(name+'-'+version)
                    cmd = ['xcrun', 'swiftc', '-sdk', sdk, '-target', arch+'-apple-macosx13.0',
                           '-swift-version', version, '-warnings-as-errors', str(p/'Coordinator.swift'), str(p/'main.swift'), '-o', str(binary)]
                    compiled = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
                    self.assertEqual(compiled.returncode, 0, name+' must compile\n'+compiled.stdout+compiled.stderr)
                    result = subprocess.run([str(binary)], cwd=p, capture_output=True, text=True, timeout=20)
                    if name == 'production': self.assertEqual(result.returncode, 0, result.stdout+result.stderr)
                    else: self.assertNotEqual(result.returncode, 0, 'compiled mutant survived: '+name)
                    print('Swift', version, name, 'exit', result.returncode, result.stdout.strip(), result.stderr.strip())

    def test_ios_foundation_typecheck(self):
        sdk = os.environ.get('MINIS_IOS_SDK', '')
        # Codemagic supplies the fixed 15.5 regression SDK before this gate.
        # The legacy Actions route prepares that SDK later; there typecheck
        # against its installed App SDK with the same 15.5 deployment target.
        if not sdk:
            sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
        self.assertTrue(Path(sdk).is_dir(), 'declared iOS SDK missing')
        print('Foundation typecheck SDK:', sdk, '; target arm64-apple-ios15.5')
        with tempfile.TemporaryDirectory(prefix='minisight-action-sdk-') as td:
            p = Path(td)/'Coordinator.swift';p.write_text((FIX/'Support.swift').read_text()+coordinator(CAT.read_text()))
            result = subprocess.run(['xcrun','swiftc','-typecheck','-sdk',sdk,'-target','arm64-apple-ios15.5',
                                     '-swift-version','5','-warnings-as-errors',str(p)], capture_output=True,text=True,timeout=120)
            self.assertEqual(result.returncode, 0, result.stdout+result.stderr)


if __name__ == '__main__':
    if REQUIRE and not NATIVE:
        print('BLOCKED: --require-native needs macOS/Xcode; no native pass claimed', file=sys.stderr)
        sys.exit(2)
    unittest.main(verbosity=2)
