#!/usr/bin/env python3
"""Public single-repository updater: portable contracts + extracted native fixtures.
No live GitHub, environment/Keychain lookup, installer or device access.
--emit-native emits standalone production-body harness to stdout (no build).
--require-native exits 2 without Apple, never passes a source-only run as native.
"""
from pathlib import Path
import argparse
import hashlib
import json
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'src/ios/Views/Settings/AboutView.swift'
FIXTURES = Path(__file__).with_name('single_repo_update_fixtures')
BINDING = 'public:HGFdel-dav/nbp-build:1485508175:beta-latest:v1'


def block(s, anchor):
    """Extract a production declaration/function by balanced braces."""
    start = s.index(anchor)
    opening = s.index('{', start)
    depth = 0
    for end in range(opening, len(s)):
        if s[end] == '{':
            depth += 1
        elif s[end] == '}':
            depth -= 1
            if depth == 0:
                return s[start:end + 1]
    raise AssertionError('unclosed production body: ' + anchor)


def contracts(s):
    """Intentional review locks, not a Swift parser or runtime proof."""
    def has(*parts):
        return all(p in s for p in parts)
    def absent(*parts):
        return all(p not in s for p in parts)
    return {
        'public_identity': has('static let owner = "HGFdel-dav"', 'repositoryID: Int64 = 1_485_508_175',
                               'static let repo = "nbp-build"', BINDING),
        'public_metadata': has('repo.id == PrivateUpdateURLPolicy.repositoryID, !repo.private',
                               'repo.name == PrivateUpdateURLPolicy.repo',
                               'repo.full_name == PrivateUpdateURLPolicy.repository',
                               'repo.owner.login == PrivateUpdateURLPolicy.owner'),
        'no_credential_dependency': absent('EnvVarStore', 'GITHUB_TOKEN', 'SecItem', 'import Security',
                                          'ProcessInfo.processInfo.environment', '.token', 'Bearer ',
                                          'authorizationObservation', 'onInvalidated', 'userAPI',
                                          'PublicUpdateChannel.refresh', 'privateAuthorizationChanged'),
        'no_secret_headers': not re.search(r'setValue\([^\n]*forHTTPHeaderField: "(?:Authorization|Cookie)"', s),
        'only_new_repo': absent('Niubiprass', '1_392_495_730', '1392495730', 'https://api.github.com/user'),
        'exact_api': has('c.port == nil, c.query == nil, c.fragment == nil',
                         'return url.absoluteString == expected.absoluteString', 'if case .asset(let id) = self, id <= 0'),
        'exact_source': has('PublicUpdateChannel.isSourceURL(url, asset: manifest.ipa)',
                            'https://github.com/HGFdel-dav/nbp-build/releases/download/beta-latest/\\(asset)',
                            'guard let asset else { return false }'),
        'migration_once': has('if defaults.string(forKey: Self.cachedAuthorizationKey) != PublicUpdateChannel.binding',
                              'Self.attemptBuildKey, Self.failureCountKey, Self.retryNotBeforeKey,',
                              'defaults.set(PublicUpdateChannel.binding, forKey: Self.cachedAuthorizationKey)'),
        'persist_channel': has('guard authorizationBinding == PublicUpdateChannel.binding,',
                               'relativePath == "MinisUpdates/\\(transferID)/\\(manifest.ipa)"',
                               'sourceURL: record.sourceURL', 'sourceURL: url.absoluteString')
                               and absent('sourceURL: signedURL'),
        'release_unique': has('r.tag_name == "beta-latest", !r.draft, r.assets.count <= 1000',
                              'rows.count == 1', 'a.id > 0, a.state == "uploaded", a.size > 0',
                              'ipa.id != list.id, ipa.size == m.size')
                              and absent('r.assets.filter({ $0.name.lowercased().hasSuffix(".ipa") }).count == 1'),
        'manifest_bounded': has('list.size <= 65536', 'Int64(b.count) == list.size',
                                'm.isValid', 'size <= 1024 * 1024 * 1024', 'sha256.utf8.count == 64'),
        'fresh_asset_id': has('let (fresh,asset) = try await self.manifest(channel)',
                              'guard fresh == manifest', 'PrivateUpdateURLPolicy.assetURL(id: asset.id)'),
        'browser_fallback_scoped': has('[200, 405, 501].contains(head.statusCode)',
                                       'browserAsset.map { PublicUpdateChannel.isSourceURL(url, asset: $0) } == true',
                                       'browserAsset: asset.name'),
        'cdn_repository': has('c.host == "release-assets.githubusercontent.com"',
                              'c.percentEncodedPath.hasPrefix("/github-production-release-asset/\\(repositoryID)/")',
                              'url.absoluteString.utf8.count <= 16384', '!c.percentEncodedPath.contains("%")'),
        'cdn_query': has('items.count <= 32', 'Set(items.map(\\.name)).count != items.count',
                         'signedFields.contains($0.name)', 'sig.utf8.count <= 1024', 'fields["spr"] == "https"',
                         'expires > now', 'name != assetName', 'Set(filenames).count <= 1', 'Set(types).count <= 1'),
        'cdn_length': has('cdn.expectedContentLength == manifest.size',
                          'assetName: record.manifest.ipa, requireUnexpired: false',
                          'guard (attributes[.size] as? NSNumber)?.int64Value == record.manifest.size'),
        'isolated_sessions': s.count('configuration.urlCredentialStorage = nil; configuration.urlCache = nil') >= 2
                              and has('c.urlCredentialStorage = nil; c.urlCache = nil', 'httpShouldHandleCookies = false'),
        'bounded_http': has('h.expectedContentLength <= Int64(limit)', 'data.count <= limit - body.count',
                            'withTaskCancellationHandler', 't?.cancel(); finish(.failure(CancellationError()))'),
        'redirect_refusal': s.count('completionHandler(nil)') >= 2 and has('guard result.1.url == url'),
        'cancel_ownership': has('preparationID = UUID(); preparationTask?.cancel(); preparationTask = nil',
                                'restoreVerificationTask?.cancel(); restoreVerificationTask = nil',
                                'tasks.filter { $0.taskDescription == transferID }.forEach { $0.cancel() }',
                                'verificationTask?.cancel()', 'UpdateDownloadCoordinator.shared.cancel()'),
        'restore_reject_legacy': has('let record = saved?.isValid == true ? saved : nil',
                                     'tasks.filter { fileExists || $0 !== matching }.forEach { $0.cancel() }',
                                     'guard let record else { self.state = .idle; return }'),
        'restore_ownership': has('tasks.first { $0.taskDescription == saved.transferID }',
                                 'self.restorationID == restoreID', 'self.currentTransferID == record.transferID',
                                 'if let matching { matching.suspend() }', 'matching.state == .suspended { matching.resume() }'),
        'fallback_zero_only': has('task.countOfBytesReceived == 0, !fallbackAttempted',
                                  'fallbackAttempted = true', 'launchPublicTransfer(record, foreground: true)'),
        'size_sha_cancellation': has('var hasher = SHA256()', 'written <= manifest.size',
                                     'written == manifest.size', 'digest.caseInsensitiveCompare(manifest.sha256) == .orderedSame',
                                     'try Task.checkCancellation()', 'onCancel: { worker.cancel() }'),
        'install_separate': has('.alert("安装更新？", isPresented: $confirmUpdateInstall)',
                                'Button("安装更新") { confirmUpdateInstall = true }',
                                'Button("交给 TrollStore") { updater.installDownloaded() }',
                                'record.manifest == download, record.authorizationBinding == channel.binding',
                                'guard UIApplication.shared.applicationState == .active else',
                                'phase = .downloadReady(download.version)'),
        'schedule_manual': has('guard enabled else { return }', 'if !manual,', 'check(manual: true)',
                                'min(3600, retryInterval * pow', 'UpdateHTTPPolicy.requireOK',
                                'retryAfter: retryAfter(http, now: now)'),
        'public_ui': has('Text("测试版（新仓）")', '公开提供，无需 GitHub 凭据。')
                      and absent('私有测试版', '无法使用更新凭据', '不会匿名下载'),
    }


class SourceContracts(unittest.TestCase):
    def test_production_contracts(self):
        for name, ok in contracts(SOURCE.read_text()).items():
            with self.subTest(contract=name):
                self.assertTrue(ok)

    def test_mutants_fail_closed(self):
        s = SOURCE.read_text()
        mutations = {
            'old_repository': ('static let owner = "HGFdel-dav"', 'static let owner = "Niubiprass"'),
            'old_id': ('1_485_508_175', '1_392_495_730'),
            'private_repository': ('!repo.private', 'repo.private'),
            'ignore_owner': ('repo.owner.login == PrivateUpdateURLPolicy.owner', 'true'),
            'ignore_full_name': ('repo.full_name == PrivateUpdateURLPolicy.repository', 'true'),
            'restore_old_binding': ('guard authorizationBinding == PublicUpdateChannel.binding,', 'guard true,'),
            'persist_signed_capability': ('sourceURL: url.absoluteString', 'sourceURL: signedURL.absoluteString'),
            'stale_manifest': ('guard fresh == manifest', 'guard true'),
            'duplicate_release': ('rows.count == 1', 'rows.count >= 1'),
            'ignore_ipa_size': ('ipa.id != list.id, ipa.size == m.size', 'ipa.id != list.id'),
            'unbounded_manifest': ('list.size <= 65536', 'list.size > 0'),
            'unbounded_body': ('data.count <= limit - body.count', 'true'),
            'follow_redirect': ('completionHandler(nil)', 'completionHandler(request)'),
            'cdn_wildcard': ('c.host == "release-assets.githubusercontent.com"', 'true'),
            'cdn_query_unknown': ('signedFields.contains($0.name)', 'true'),
            'cdn_no_expiry': ('expires > now', 'true'),
            'cdn_no_resource_binding': ('name != assetName', 'false'),
            'cdn_no_length': ('cdn.expectedContentLength == manifest.size', 'true'),
            'sha_bypass': ('digest.caseInsensitiveCompare(manifest.sha256) == .orderedSame', 'true'),
            'hash_size_bypass': ('written == manifest.size', 'true'),
            'hash_cancel_bypass': ('onCancel: { worker.cancel() }', 'onCancel: {}'),
            'any_source': ('return url.absoluteString == expected.absoluteString', 'return true'),
            'cancel_no_session_tasks': ('tasks.filter { $0.taskDescription == transferID }.forEach { $0.cancel() }', ''),
            'restore_foreign_task': ('tasks.first { $0.taskDescription == saved.transferID }', 'tasks.first'),
            'restore_no_old_task_cancel': ('tasks.filter { fileExists || $0 !== matching }.forEach { $0.cancel() }', ''),
            'fallback_loop': ('task.countOfBytesReceived == 0, !fallbackAttempted', 'true'),
            'silent_install': ('Button("安装更新") { confirmUpdateInstall = true }', 'Button("安装更新") { updater.installDownloaded() }'),
            'auto_optout_ignored': ('guard enabled else { return }', ''),
            'environment_dependency': ('import Combine', 'import Combine\n// EnvVarStore'),
            'secret_header': ('r.httpShouldHandleCookies = false', 'r.httpShouldHandleCookies = false\nr.setValue("x", forHTTPHeaderField: "Authorization")'),
        }
        for name, (old, new) in mutations.items():
            with self.subTest(mutant=name):
                self.assertIn(old, s)
                self.assertFalse(all(contracts(s.replace(old, new)).values()), name)

    def test_native_extracts_actual_bodies(self):
        harness = native_source(SOURCE.read_text())
        for anchor in ['enum PrivateUpdateURLPolicy', 'enum PublicUpdateChannel', 'private enum PrivateUpdateAPI',
                       'private final class PrivateUpdateHTTP', 'private struct PersistedUpdateDownload',
                       'nonisolated static func verifyFile']:
            self.assertIn(block(SOURCE.read_text(), anchor), harness)
        self.assertIn('override func startLoading()', harness)
        self.assertIn('SINGLE_REPO_NATIVE_PASS', harness)
        self.assertNotIn('EnvVarStore', harness)


def native_source(s):
    parts = ['import Foundation\nimport CryptoKit\n']
    for anchor in ['struct UpdateManifest:', 'struct UpdateError:', 'enum UpdateHTTPPolicy',
                   'enum UpdateCheckSchedule', 'private struct PersistedUpdateDownload:',
                   'enum PrivateUpdateURLPolicy', 'enum PrivateUpdateDiagnostics', 'enum PublicUpdateError:',
                   'enum PublicUpdateChannel', 'private final class PrivateUpdateHTTP:',
                   '@MainActor\nprivate enum PrivateUpdateAPI']:
        parts.append(block(s, anchor))
    parts.append('typealias PublicUpdateSnapshot = PublicUpdateChannel.Snapshot')
    parts.append('enum UpdateChecker {\n' + block(s, 'nonisolated static func verifyFile') + '\n}')
    parts.append((FIXTURES / 'NativeFixture.swift').read_text())
    return '\n\n'.join(parts)


def main(argv=None):
    global SOURCE
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--require-native', action='store_true')
    parser.add_argument('--emit-native', action='store_true')
    parser.add_argument('--result', type=Path)
    parser.add_argument('--source', type=Path, default=SOURCE)
    args = parser.parse_args(argv)
    SOURCE = args.source.resolve()
    s = SOURCE.read_text()
    if args.emit_native:
        print(native_source(s))
        return 0
    suite = unittest.defaultTestLoader.loadTestsFromTestCase(SourceContracts)
    outcome = unittest.TextTestRunner(verbosity=2).run(suite)
    result = {'source_sha256': hashlib.sha256(s.encode()).hexdigest(),
              'source_contracts': contracts(s), 'tests_run': outcome.testsRun,
              'mutation_cases': 30, 'native': 'NOTRUN', 'whole_view_typecheck': 'NOTRUN',
              'network': False, 'device': False, 'install': False, 'commands': []}
    if not outcome.wasSuccessful():
        rc = 1
        result['status'] = 'FAIL_SOURCE_CONTRACTS'
    elif platform.system() != 'Darwin' or not shutil.which('xcrun'):
        rc = 2 if args.require_native else 0
        result['status'] = 'BLOCKED_NO_APPLE_TOOLCHAIN' if args.require_native else 'SOURCE_PASS_NATIVE_NOTRUN'
    else:
        try:
            with tempfile.TemporaryDirectory(prefix='public-update-native-') as tmp:
                tmp = Path(tmp)
                host = tmp / 'Host.swift'
                host.write_text(native_source(s))
                for version in ['5', '6']:
                    exe = tmp / ('fixture' + version)
                    commands = [
                        ['xcrun', 'swiftc', '-swift-version', version, '-strict-concurrency=complete',
                         '-warnings-as-errors', '-D', 'PRIVATE_UPDATE_TEST', '-parse-as-library', str(host), '-o', str(exe)],
                        [str(exe)],
                    ]
                    for cmd in commands:
                        p = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
                        result['commands'].append({'command': cmd, 'exit': p.returncode, 'output': p.stdout + p.stderr})
                        if p.returncode:
                            raise RuntimeError(p.stdout + p.stderr)
                    if 'SINGLE_REPO_NATIVE_PASS' not in p.stdout:
                        raise RuntimeError('native fixture did not complete')
                result['native'] = 'PASS_EXTRACTED_PRODUCTION_SWIFT5_SWIFT6'
                sdk = subprocess.check_output(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'], text=True).strip()
                arch = 'arm64' if platform.machine() == 'arm64' else 'x86_64'
                logger = tmp / 'Logger.swift'
                logger.write_text('import Foundation\n' + (FIXTURES / 'NativeFixture.swift').read_text().split('// BEGIN NATIVE TESTS')[0])
                for version in ['5', '6']:
                    cmd = ['xcrun', 'swiftc', '-typecheck', '-swift-version', version, '-sdk', sdk,
                           '-target', arch + '-apple-ios15.5-simulator', str(SOURCE), str(logger)]
                    p = subprocess.run(cmd, capture_output=True, text=True, timeout=180)
                    result['commands'].append({'command': cmd, 'exit': p.returncode, 'output': p.stdout + p.stderr})
                    if p.returncode:
                        raise RuntimeError(p.stdout + p.stderr)
                result['whole_view_typecheck'] = 'PASS_COMPILE_ONLY_NOT_APP_BUILD'
                result['status'] = 'PASS_NATIVE_AND_TYPECHECK_NOT_DEVICE'
                rc = 0
        except Exception as error:
            result['status'] = 'FAIL_NATIVE'
            result['error'] = str(error)
            rc = 1
    text = json.dumps(result, ensure_ascii=False, indent=2) + '\n'
    if args.result:
        args.result.write_text(text)
    print(text, end='')
    return rc


if __name__ == '__main__':
    sys.exit(main())
