#!/usr/bin/env python3
"""Offline fake-HTTP orchestration tests. Synthetic pins only inside test scope.
No claim to have downloaded/verified the real 91MB IPA or executed CI.
"""
from pathlib import Path
import copy
import hashlib
import io
import json
import os
import plistlib
import socket
import tempfile
import unittest
from unittest.mock import patch
import zipfile
import app_release as p
import publish_existing_394 as entry
from test_app_release import Host


def zipped(files):
    out = io.BytesIO()
    with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as z:
        for k, v in files.items():
            z.writestr(k, v)
    return out.getvalue()


class FakeHTTP:
    """Read-only route table stands in for authenticated GitHub GET responses."""
    def __init__(self, pins, blobs):
        self.requests = []
        self.blobs = blobs
        self.routes = {'': {'id': entry.REPO_ID, 'full_name': p.REPOSITORY, 'private': True},
            f'actions/runs/{entry.RUN}': {'id': entry.RUN, 'head_sha': entry.COMMIT,
                'head_branch': p.BRANCH.removeprefix('refs/heads/'), 'status': 'completed',
                'conclusion': 'success', 'repository': {'id': entry.REPO_ID},
                'head_repository': {'id': entry.REPO_ID}, 'path': '.github/workflows/openminis-app.yml'}}
        for ident, (name, size, digest) in pins.items():
            self.routes[f'actions/artifacts/{ident}'] = {'id': ident, 'name': name,
                'expired': False, 'size_in_bytes': size, 'digest': 'sha256:' + digest,
                'workflow_run': {'id': entry.RUN, 'repository_id': entry.REPO_ID,
                    'head_repository_id': entry.REPO_ID, 'head_sha': entry.COMMIT,
                    'head_branch': p.BRANCH.removeprefix('refs/heads/')}}

    def json(self, path):
        self.requests.append(('GET', path))
        return copy.deepcopy(self.routes[path])

    def download(self, ident, target):
        self.requests.append(('GET_ZIP', ident))
        target.write_bytes(self.blobs[ident])


class EntryTests(unittest.TestCase):
    def test_real_transport_repository_root_has_no_trailing_slash(self):
        reply = __import__('subprocess').CompletedProcess([], 0, b'{"private":true}', b'')
        with patch.object(entry.subprocess, 'run', return_value=reply) as run:
            self.assertEqual(entry.HTTP().json(''), {'private': True})
            self.assertEqual(run.call_args.args[0], ['gh', 'api', 'repos/Niubiprass/OpenMinis'])
        with patch.object(p.GitHub, 'command', return_value=b'{"private":true}') as command:
            self.assertEqual(p.GitHub().api(''), {'private': True})
            self.assertEqual(command.call_args.args[0][1], 'repos/Niubiprass/OpenMinis')

    def setUp(self):
        self.stack = __import__('contextlib').ExitStack()
        self.addCleanup(self.stack.close)
        self.stack.enter_context(patch.object(socket, 'socket', side_effect=AssertionError('network forbidden')))
        tmp = self.stack.enter_context(tempfile.TemporaryDirectory())
        self.root = Path(tmp)
        self.c = entry.source_gate()
        self.info = {'CFBundleIdentifier': 'com.openminis.app', 'CFBundleExecutable': 'Minis',
            'CFBundleShortVersionString': '1.16', 'CFBundleVersion': '160652',
            'MinisBuildNumber': '394', 'MinimumOSVersion': '15.5'}
        self.ipa = zipped({'Payload/Minis.app/Info.plist': plistlib.dumps(self.info),
                           'Payload/Minis.app/Minis': b'synthetic executable only'})
        self.evidence = {'ipa': entry.IPA, 'commit': entry.COMMIT,
            'bytes': len(self.ipa), 'sha256': hashlib.sha256(self.ipa).hexdigest(),
            'info': self.info, 'CRC': 'PASS', 'codesign_deep_strict': 'PASS',
            'entitlements_exact_source': True,
            'images': [{'path': 'Minis', 'slices': [{'codeDirectories': [{'codePagesVerified': True}]}]}],
            'tampered_codepages_rejected': [{'image': 'Minis', 'rejected': 'code page synthetic rejection'}]}
        self.install_fixture()
        self.old = dict(self.c, build=392, ipa='old392.ipa', sha256='f' * 64, size=50)
        self.host = Host(self.old)
        self.host.access_scope = 'private_authenticated'
        self.env = PolicyTests().env()
        self.event = {'inputs': {'confirmation': entry.CONFIRM}}
        self.host.require_private = lambda: None

    def install_fixture(self):
        sums = (self.evidence['sha256'] + '  ' + entry.IPA + '\n').encode()
        blobs = {15307821911: zipped({entry.IPA: self.ipa, 'SHA256SUMS': sums, 'minos-v64r.txt': b'fixture'}),
                 15307318028: zipped({'ipa-verification.json': json.dumps(self.evidence).encode(), 'SHA256SUMS': sums})}
        pins = {i: (entry.ARTIFACTS[i][0], len(raw), hashlib.sha256(raw).hexdigest()) for i, raw in blobs.items()}
        self.stack.enter_context(patch.object(entry, 'ARTIFACTS', pins))
        self.stack.enter_context(patch.object(entry, 'IPA_SIZE', len(self.ipa)))
        self.stack.enter_context(patch.object(entry, 'IPA_SHA', hashlib.sha256(self.ipa).hexdigest()))
        self.http = FakeHTTP(pins, blobs)

    def run_entry(self):
        return entry.execute(self.http, self.host, self.root, self.c, self.root / 'result',
                             env=self.env, event=self.event)

    def assert_rejected_without_mutations(self):
        with self.assertRaises((ValueError, RuntimeError, KeyError)):
            self.run_entry()
        self.assertEqual(self.host.events, [])
        self.assertEqual(json.loads(self.host.public_manifest()), self.old)

    def test_success_reads_all_pinned_routes_then_original_transaction(self):
        original = dict(self.host.bytes)
        self.assertEqual(self.run_entry()['phase'], 'PUBLISHED_PRIVATE_FEED_VERIFIED')
        self.assertEqual(len(self.http.requests), 6)
        self.assertEqual(json.loads(self.host.public_manifest())['build'], 394)
        self.assertTrue(all(self.host.bytes[i] == raw for i, raw in original.items()))
        self.assertIn(('public_head', entry.IPA), self.host.events)

    def test_cancel_restores_old_and_retry_reuses_durable_transaction(self):
        self.host.cancel_activate = True
        with self.assertRaises(KeyboardInterrupt):
            self.run_entry()
        self.assertEqual(json.loads(self.host.public_manifest()), self.old)
        self.host.cancel_activate = False
        self.host.events.clear()
        self.assertEqual(self.run_entry()['phase'], 'PUBLISHED_PRIVATE_FEED_VERIFIED')
        self.assertFalse(any(e[0] == 'upload' for e in self.host.events))

    def test_conflicting_newer_feed_has_no_mutations(self):
        self.host.rename(p.named(self.host.release(), 'latest.json'), 'old-feed.json')
        self.old = dict(self.old, build=395)
        self.host.add('latest.json', json.dumps(self.old).encode())
        self.host.events.clear()
        self.assert_rejected_without_mutations()

    def test_failed_authenticated_readback_rolls_back(self):
        self.host.head_bad = True
        with self.assertRaises(ValueError):
            self.run_entry()
        self.assertEqual(json.loads(self.host.public_manifest()), self.old)

    def test_wrong_artifact_id(self):
        self.http.routes['actions/artifacts/15307821911']['id'] = 999
        self.assert_rejected_without_mutations()

    def test_expired_artifact(self):
        self.http.routes['actions/artifacts/15307821911']['expired'] = True
        self.assert_rejected_without_mutations()

    def test_wrong_source_commit(self):
        self.http.routes['actions/artifacts/15307821911']['workflow_run']['head_sha'] = 'a' * 40
        self.assert_rejected_without_mutations()

    def test_failed_original_run(self):
        self.http.routes[f'actions/runs/{entry.RUN}']['conclusion'] = 'failure'
        self.assert_rejected_without_mutations()

    def test_public_repository(self):
        self.http.routes['']['private'] = False
        self.assert_rejected_without_mutations()

    def test_corrupt_download(self):
        self.http.blobs[15307821911] += b'bad'
        self.assert_rejected_without_mutations()

    def test_wrong_actual_info(self):
        bad = dict(self.info, MinisBuildNumber='395')
        self.ipa = zipped({'Payload/Minis.app/Info.plist': plistlib.dumps(bad)})
        self.evidence.update(bytes=len(self.ipa), sha256=hashlib.sha256(self.ipa).hexdigest())
        self.install_fixture()
        self.assert_rejected_without_mutations()

    def test_failed_original_signature_receipt(self):
        self.evidence['codesign_deep_strict'] = 'FAIL'
        self.install_fixture()
        self.assert_rejected_without_mutations()

    def test_no_manual_authorization_blocks_before_http(self):
        self.env.pop('APP394_MANUAL_PUBLICATION')
        self.assert_rejected_without_mutations()
        self.assertEqual(self.http.requests, [])

    def test_wrong_confirmation_blocks_before_http(self):
        self.event['inputs']['confirmation'] += ' '
        self.assert_rejected_without_mutations()
        self.assertEqual(self.http.requests, [])

    def test_push_event_cannot_use_exception(self):
        self.env['GITHUB_EVENT_NAME'] = 'push'
        self.assert_rejected_without_mutations()
        self.assertEqual(self.http.requests, [])

    def test_cancelled_original_run_cannot_publish(self):
        self.http.routes[f'actions/runs/{entry.RUN}']['conclusion'] = 'cancelled'
        self.assert_rejected_without_mutations()

    def test_wrong_pin_bytes_rejected(self):
        self.http.blobs[15307821911] = b'forged IPA archive'
        self.assert_rejected_without_mutations()

    def test_public_wrapper_without_policy_request_rejects(self):
        with self.assertRaisesRegex(ValueError, 'BUILD_VALIDATION_ONLY'):
            p.publish(self.host, self.root / entry.IPA, {}, self.root / 'out', entry.COMMIT)
        self.assertEqual(self.host.events, [])
        self.assertEqual(self.http.requests, [])

    def test_forged_policy_request_rejects(self):
        with self.assertRaisesRegex(ValueError, 'BUILD_VALIDATION_ONLY'):
            p.publish(self.host, None, None, self.root / 'out', existing_request={'approved': True})
        self.assertEqual(self.host.events, [])

    def test_prepare_and_resume_wrappers_still_reject(self):
        for action in (lambda: p.prepare(self.host, self.c, self.root / 'env'),
                       lambda: p.resume(self.host, self.c, self.root / 'out', entry.COMMIT)):
            with self.assertRaisesRegex(ValueError, 'BUILD_VALIDATION_ONLY'):
                action()
        self.assertEqual(self.host.events, [])

    def test_wrong_or_missing_marker_blocks_even_with_manual_context(self):
        marker = self.root / 'scripts/app-release-validation-only.json'
        marker.parent.mkdir()
        original = (p.ROOT / 'scripts/app-release-validation-only.json').read_bytes()
        for raw in (b'{}', original.replace(b'false', b'true'), original + b'\n', None):
            if raw is None:
                marker.unlink()
            else:
                marker.write_bytes(raw)
            with self.subTest(raw=raw), patch.object(p, 'ROOT', self.root):
                self.assert_rejected_without_mutations()
        self.assertEqual(self.http.requests, [])

    def test_exception_marker_forgery_is_rejected(self):
        marker = self.root / 'scripts/app-release-validation-only.json'
        marker.parent.mkdir()
        marker.write_text(json.dumps({'schema': 1, 'mode': 'publish-existing',
            'build': 394, 'publication_allowed': True}))
        with patch.object(p, 'ROOT', self.root):
            self.assert_rejected_without_mutations()

    def test_main_runs_common_policy_and_transaction(self):
        # Actual main, execute, guarded publish and transaction with fake I/O.
        lock = json.loads((entry.ROOT / 'source-lock.json').read_text())
        for name in ['source-lock.json', *lock]:
            dest = self.root / name
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes((entry.ROOT / name).read_bytes())
        event = self.root / 'event.json'
        event.write_text(json.dumps(self.event))
        env = dict(self.env, GITHUB_EVENT_PATH=str(event))
        with patch.dict(os.environ, env, clear=True), patch.object(entry, 'ROOT', self.root), \
             patch.object(entry, 'HTTP', return_value=self.http), \
             patch.object(p, 'GitHub', return_value=self.host):
            self.assertEqual(entry.main(), 0)
        self.assertEqual(json.loads(self.host.public_manifest())['build'], 394)

    def test_http_failure_no_release_write(self):
        self.http.json = lambda _: (_ for _ in ()).throw(RuntimeError('fake HTTP 403'))
        self.assert_rejected_without_mutations()


class PolicyTests(unittest.TestCase):
    def test_production_pins_not_weakened(self):
        self.assertEqual(entry.REPO_ID, 1392495730)
        self.assertEqual(p.REPOSITORY, 'Niubiprass/OpenMinis')
        self.assertEqual(p.BRANCH, 'refs/heads/ios15-160652-four-features')
        self.assertEqual(entry.RUN, 46253561542)
        self.assertEqual(entry.COMMIT, 'f795f991a9b9fcbb84d9fb6aa6e95de863c8c31a')
        self.assertEqual(entry.CONFIRM, 'PUBLISH_EXISTING_APP394_15307821911')
        self.assertEqual(entry.ARTIFACTS, {
            15307821911: ('OpenMinis-1.16-build394-iOS15.5', 90642031,
                '316a7e7d7cd5b9a8be1e3c7adfed514bd3ee45a5950c86fa1a3a30ac04682adf'),
            15307318028: ('Minis-v64r-build-evidence', 293970,
                '213cbe700b978889ddfafdbe47dd38bd89ada36b4ae50a088ddbbe02e5ff717a')})
        self.assertEqual(entry.IPA, 'Minis-1.16-build394-iOS15.5.ipa')
        self.assertEqual(entry.IPA_SIZE, 91347565)
        self.assertEqual(entry.IPA_SHA, '3156f80312698d62c86ba472955fc575e510523713f97109af29cce8881bedca')
        self.assertEqual(entry.source_gate()['build'], 394)

    def env(self):
        return {'GITHUB_ACTIONS': 'true', 'GITHUB_REPOSITORY': p.REPOSITORY,
            'GITHUB_REF': p.BRANCH, 'GITHUB_EVENT_NAME': 'workflow_dispatch',
            'GITHUB_REPOSITORY_ID': str(entry.REPO_ID),
            'GITHUB_WORKFLOW_REF': f'{p.REPOSITORY}/{entry.WORKFLOW}@{p.BRANCH}',
            'APP394_MANUAL_PUBLICATION': entry.CONFIRM, 'GH_TOKEN': 'FAKE_TEST_TOKEN_NOT_SECRET'}

    def test_explicit_manual_context_only(self):
        env = self.env()
        entry.context(env, {'inputs': {'confirmation': entry.CONFIRM}})
        for key, value in [('GITHUB_EVENT_NAME', 'push'), ('GITHUB_ACTIONS', 'false'),
                           ('GITHUB_REF', 'refs/heads/main'), ('GITHUB_REPOSITORY_ID', '0'),
                           ('GITHUB_WORKFLOW_REF', 'wrong'), ('APP394_MANUAL_PUBLICATION', ''), ('GH_TOKEN', '')]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                entry.context(dict(env, **{key: value}), {'inputs': {'confirmation': entry.CONFIRM}})
        for inputs in [{}, {'confirmation': ''}, {'confirmation': entry.CONFIRM, 'artifact': '999'},
                       {'confirmation': entry.CONFIRM + ' '},
                       {'confirmation': entry.CONFIRM.lower()}]:
            with self.assertRaises(ValueError):
                entry.context(env, {'inputs': inputs})

    def test_workflow_has_no_environment(self):
        import re
        workflow = (entry.ROOT / entry.WORKFLOW).read_text()
        self.assertIsNone(re.search(r'^\s*environment\s*:', workflow, re.M))
        self.assertNotIn('app394-existing-artifact-publication', workflow)

    def test_workflow_only_dispatch_and_exact_confirmation(self):
        import re
        workflow = (entry.ROOT / entry.WORKFLOW).read_text()
        triggers = workflow.split('\non:\n', 1)[1].split('\npermissions:', 1)[0]
        self.assertEqual(re.findall(r'^  ([A-Za-z_]+):', triggers, re.M), ['workflow_dispatch'])
        self.assertIn("github.event_name == 'workflow_dispatch'", workflow)
        self.assertIn("inputs.confirmation == '" + entry.CONFIRM + "'", workflow)
        self.assertIn('APP394_MANUAL_PUBLICATION: ' + entry.CONFIRM, workflow)
        self.assertIn('group: openminis-app-beta-latest', workflow)
        self.assertIn('cancel-in-progress: false', workflow)
        self.assertNotIn('contents: write', workflow.split('\njobs:', 1)[0])

    def test_source_lock_exact_baseline(self):
        expected = {
            'scripts/app_release.py': '1ffa3ee1ca3a74f98e46803368676d0926e24207442e4757678194cbdd31490d',
            'scripts/app_release_transaction.py': '2be6d47c8e2769721d409937e7a640a8c0b997b5a3430d596aebeb16d9a2b65d',
            'scripts/app-release.json': '2a0f82fb32fe7d05b85a6d1ad38631580b152b16cbdd822bf4fc53fa928143d4',
            'scripts/app-release-validation-only.json': '64d6646b4dcb327ba7ede80d0d3c9dca7652a6847285028e4927522a318e4cf9',
            '.github/workflows/openminis-app.yml': 'ba6e6634d778eb17ebd845f0de7bf36de8455115050d68e8ca7885316747de4d'}
        lock = json.loads((entry.ROOT / 'source-lock.json').read_text())
        self.assertEqual(set(lock), set(expected) | {'scripts/app_publication_policy.py',
            'scripts/publish_existing_394.py', entry.WORKFLOW})
        for name, digest in expected.items():
            if name != 'scripts/app_release.py':
                self.assertEqual(lock[name], digest)
        for name, digest in lock.items():
            self.assertEqual(p.sha(entry.ROOT / name), digest)
        self.assertEqual(entry.source_gate()['build'], 394)

    def test_source_gate_rejects_each_baseline_drift(self):
        lock = json.loads((entry.ROOT / 'source-lock.json').read_text())
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'source-lock.json').write_text(json.dumps(lock))
            for name in lock:
                target = root / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes((entry.ROOT / name).read_bytes())
            for name in lock:
                with self.subTest(name=name), patch.object(entry, 'ROOT', root):
                    target = root / name
                    original = target.read_bytes()
                    target.write_bytes(original + b'\n')
                    with self.assertRaises(ValueError):
                        entry.source_gate()
                    target.write_bytes(original)

    def test_original_public_wrapper_and_signal_trap_are_used(self):
        import ast
        import inspect
        wrapper = ast.parse(inspect.getsource(p.publish))
        calls = {ast.unparse(n.func) for n in ast.walk(wrapper) if isinstance(n, ast.Call)}
        self.assertIn('tx.trap_signals', calls)
        self.assertIn('tx.publish', calls)
        execute = ast.parse(inspect.getsource(entry.execute))
        calls = {ast.unparse(n.func) for n in ast.walk(execute) if isinstance(n, ast.Call)}
        self.assertIn('p.publish', calls)
        self.assertNotIn('p.main', calls)
        self.assertNotIn('tx.publish', calls)

    def test_policy_is_shared_by_cli_and_all_public_wrappers(self):
        import inspect
        for f in (p.main, p.publish, p.prepare, p.resume):
            self.assertIn('policy.authorize', inspect.getsource(f))
        import app_publication_policy as policy
        source = inspect.getsource(policy.authorize)
        self.assertLess(source.index('entry.context'), source.index('entry.candidate'))
        self.assertLess(source.index('entry.source_gate'), source.index('entry.candidate'))
        wrapper = inspect.getsource(p.publish)
        self.assertLess(wrapper.index('policy.authorize'), wrapper.index('tx.publish'))

    def test_zip_path_rejected(self):
        with tempfile.TemporaryDirectory() as d:
            f = Path(d) / 'bad.zip'
            f.write_bytes(zipped({'../escape': b'no'}))
            with self.assertRaises(ValueError):
                entry.checked_zip(f, 100)

    def test_original_build_only_cli_still_blocks(self):
        import subprocess
        r = subprocess.run(['python3', str(entry.ROOT / 'scripts/app_release.py'), 'publish'], capture_output=True)
        self.assertEqual(r.returncode, 1)
        self.assertIn(b'BUILD_VALIDATION_ONLY', r.stdout)


if __name__ == '__main__':
    unittest.main(verbosity=2)
