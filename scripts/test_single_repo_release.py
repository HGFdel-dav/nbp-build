#!/usr/bin/env python3
"""Fake-only functional tests: no network, Git, token, key or device access."""
from pathlib import Path
import copy
import hashlib
import io
import json
import os
import plistlib
import shutil
import socket
import struct
import tempfile
import unittest
import zipfile
from unittest.mock import patch

import app_release as p
import app_release_transaction as tx
import single_repo_release as s
import publish_verified_app427 as parser


def image(entitlements):
    """Existing test_cloud_release_candidate.image fixture, no key/crypto tool.

    Standard SHA256 CodeDirectory+XML slots exercise parser functional
    correctness, not a cryptographic attack or a real signing credential.
    """
    code = bytearray(8192)
    struct.pack_into('<8I', code, 0, 0xfeedfacf, 0x100000c, 2, 2, 2, 40, 0, 0)
    struct.pack_into('<6I', code, 32, 0x32, 24, 2, 0x0f0500, 0x1a0000, 0)
    ent = plistlib.dumps(entitlements)
    ent = struct.pack('>II', 0xfade7171, 8 + len(ent)) + ent
    hoff = 44 + 5 * 32
    cd = bytearray(hoff + 32)
    struct.pack_into('>9I', cd, 0, 0xfade0c02, len(cd), 0x20200, 0, hoff, 40, 5, 1, len(code))
    struct.pack_into('>4B', cd, 36, 32, 2, 0, 13)
    total = 28 + len(cd) + len(ent)
    struct.pack_into('<4I', code, 56, 0x1d, 16, len(code), total)
    cd[44:76] = hashlib.sha256(ent).digest()
    cd[hoff:] = hashlib.sha256(code).digest()
    return bytes(code) + struct.pack('>7I', 0xfade0cc0, total, 2, 0, 28, 5, 28 + len(cd)) + cd + ent

SHA, TREE = '1234567890abcdef' * 2 + '12345678', 'a' * 40
RUN, ATTEMPT = 71, 2
START, MID, END = '2026-12-19T00:00:00Z', '2026-12-19T00:01:00Z', '2026-12-19T00:10:00Z'
PARSER = (p.ROOT / s.checked.PARSER).read_bytes()


def environment():
    return dict(GITHUB_ACTIONS='true', GITHUB_REPOSITORY=s.PUBLIC, GITHUB_REPOSITORY_ID=str(s.PUBLIC_ID),
                GITHUB_EVENT_NAME='workflow_dispatch', GITHUB_REF=s.REF,
                GITHUB_WORKFLOW_REF=s.PUBLIC + '/' + s.WORKFLOW + '@' + s.REF,
                GITHUB_SHA=SHA, GITHUB_RUN_ID=str(RUN), GITHUB_RUN_ATTEMPT=str(ATTEMPT))


class MemoryHost(s.Host):
    def __init__(self, archives):
        super().__init__()
        repo = dict(id=s.PUBLIC_ID, full_name=s.PUBLIC, private=False)
        run = dict(id=RUN, run_attempt=ATTEMPT, workflow_id=s.WORKFLOW_ID, path=s.WORKFLOW,
                   event='workflow_dispatch', head_branch='main', head_sha=SHA, status='in_progress',
                   conclusion=None, repository=repo, head_repository=repo, run_started_at=START, updated_at=END)
        self.rows = {'': repo, 'git/ref/heads/main': {'object': {'type': 'commit', 'sha': SHA}},
                     f'actions/workflows/{s.WORKFLOW_ID}': dict(id=s.WORKFLOW_ID, path=s.WORKFLOW, state='active'),
                     f'actions/runs/{RUN}': copy.deepcopy(run), f'actions/runs/{RUN}/attempts/{ATTEMPT}': copy.deepcopy(run)}
        build = dict(id=21, name='build', run_id=RUN, run_attempt=ATTEMPT, head_sha=SHA, head_branch='main',
                     status='completed', conclusion='success', started_at=MID, completed_at=END,
                     steps=[dict(name=name, number=i, status='completed', conclusion='success',
                                 started_at=MID, completed_at=END) for i, name in enumerate(s.BUILD_STEPS, 1)])
        pub = dict(id=22, name='publish', run_id=RUN, run_attempt=ATTEMPT, head_sha=SHA,
                   head_branch='main', status='in_progress', conclusion=None)
        self.jobs = f'actions/runs/{RUN}/attempts/{ATTEMPT}/jobs?per_page=100'
        self.artifacts = f'actions/runs/{RUN}/artifacts?per_page=100'
        self.rows[self.jobs] = dict(total_count=2, jobs=[build, pub])
        self.archives = archives
        self.rel, self.tag_value, self.events, self.bytes = None, None, [], {}
        self.next_id, self.public_bad, self.cancel_metadata = 101, False, False
        self.refresh()

    def refresh(self):
        rows = []
        for role, ident in (('ipa', 81), ('evidence', 82)):
            path = self.archives[role]
            a = dict(id=ident, name=s.ARTIFACT_NAMES['ipa'] + SHA if role == 'ipa' else s.ARTIFACT_NAMES['evidence'],
                     expired=False, size_in_bytes=path.stat().st_size, digest='sha256:' + p.sha(path),
                     created_at=MID, updated_at=END, expires_at='2099-01-01T00:00:00Z',
                     workflow_run=dict(id=RUN, repository_id=s.PUBLIC_ID, head_repository_id=s.PUBLIC_ID,
                                       head_sha=SHA, head_branch='main'))
            rows.append(a)
            self.rows[f'actions/artifacts/{ident}'] = copy.deepcopy(a)
        self.rows[self.artifacts] = dict(total_count=2, artifacts=rows)

    def api(self, path, method='GET', body=None, *, missing=False):
        if method == 'GET':
            if path == 'releases/tags/' + s.CHANNEL:
                return copy.deepcopy(self.rel)
            if path == 'git/ref/tags/' + s.CHANNEL:
                return {'object': copy.deepcopy(self.tag_value)} if self.tag_value else None
            return copy.deepcopy(self.rows[path])
        p.need(self._approved is not None, 'unexpected unapproved write')
        self.events.append((method, path))
        if path == 'git/refs':
            self.tag_value = dict(type='commit', sha=body['sha'])
            return {'object': self.tag_value}
        if path == 'releases':
            self.rel = dict(id=51, tag_name=s.CHANNEL, draft=False, immutable=False, assets=[],
                            name=body['name'], body=body['body'], prerelease=True)
            return copy.deepcopy(self.rel)
        raise AssertionError('unexpected fake API write')

    def content(self, asset):
        return self.bytes[asset['id']]

    def upload(self, path):
        p.need(self._approved is not None, 'unapproved fake upload')
        self.add(Path(path).name, Path(path).read_bytes())
        self.events.append(('upload', Path(path).name))

    def add(self, name, raw):
        ident = self.next_id
        self.next_id += 1
        self.bytes[ident] = raw
        self.rel['assets'].append(dict(id=ident, name=name, state='uploaded', size=len(raw), digest='sha256:' + tx.digest(raw)))
        return self.rel['assets'][-1]

    def rename(self, asset, name):
        p.need(self._approved is not None, 'unapproved fake rename')
        p.need(not any(a['name'] == name for a in self.rel['assets']), 'name conflict')
        actual = tx.asset_id(self.rel, asset['id'])
        actual['name'] = name
        self.events.append(('rename', name))
        return copy.deepcopy(actual)

    def metadata(self, release, body):
        if self.cancel_metadata:
            raise KeyboardInterrupt('synthetic cancellation')
        self.rel.update(body)
        self.events.append(('metadata', release['id']))

    def public_manifest(self):
        p.need(not self.public_bad, 'synthetic anonymous GET failure')
        return self.content(p.named(self.release(), 'latest.json'))

    def public_ipa(self, m):
        p.need(not self.public_bad, 'synthetic public stream failure')
        self.public_reads = getattr(self, 'public_reads', 0) + 1
        data = self.content(p.named(self.release(), m['ipa']))
        p.need(len(data) == m['size'] and tx.digest(data) == m['sha256'], 'public full hash failed')

    def download_artifact(self, meta, target):
        shutil.copyfile(self.archives[meta['role']], target)


class SingleReleaseTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.checkout = self.root / 'checkout'
        (self.checkout / 'scripts').mkdir(parents=True)
        (self.checkout / 'scripts/app-release-validation-only.json').write_text(json.dumps({
            'schema': 1, 'mode': 'build-verify-only', 'build': 435, 'publication_allowed': False}))
        (self.checkout / s.checked.PARSER).write_bytes(PARSER)
        self.ent = {'com.apple.security.application-groups': ['group.com.openminis.app']}
        for name in ('Minis.entitlements', 'ShareExtension/ShareExtension.entitlements'):
            path = self.checkout / 'src/ios' / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(plistlib.dumps(self.ent))
        self.cfg = dict(build=435, version='1.16', notes='Synthetic public release fixture')
        self.source = dict(config=self.cfg, commit=SHA, tree=TREE, inputs_sha256='b'*64,
                           parser_sha256=tx.digest(PARSER))
        self.ipa = self.root / p.ipa_name(self.cfg)
        self.info = dict(CFBundleIdentifier='com.openminis.app', CFBundleExecutable='Minis',
                         CFBundleShortVersionString='1.16', CFBundleVersion='160652', MinisBuildNumber=435,
                         MinimumOSVersion='15.5')
        self.executable = image(self.ent)
        with zipfile.ZipFile(self.ipa, 'w') as z:
            z.writestr('Payload/Minis.app/Info.plist', plistlib.dumps(self.info))
            z.writestr('Payload/Minis.app/Minis', self.executable)
            z.writestr('Payload/Minis.app/PlugIns/MinisShare.appex/Info.plist', plistlib.dumps({
                'CFBundleIdentifier': 'com.openminis.app.ShareExtension', 'CFBundleExecutable': 'MinisShare'}))
            z.writestr('Payload/Minis.app/PlugIns/MinisShare.appex/MinisShare', self.executable)
        # Real mature pure parser computes code pages and tamper rejection text.
        with patch.object(parser, 'ROOT', self.checkout):
            pages, _ = parser.code_parser({'parser_sha256': self.source['parser_sha256']})
            row = pages(self.executable)
            tampered = bytearray(self.executable)
            tampered[4096] ^= 1
            try:
                pages(tampered)
            except ValueError as exc:
                rejection = str(exc)
        paths = ['Minis', 'PlugIns/MinisShare.appex/MinisShare']
        self.evidence = dict(ipa=self.ipa.name, commit=SHA, bytes=self.ipa.stat().st_size, sha256=p.sha(self.ipa),
                             info=self.info, CRC='PASS', codesign_deep_strict='PASS', entitlements_exact_source=True,
                             images=[dict(path=n, bytes=len(self.executable), sha256=tx.digest(self.executable), slices=[row]) for n in paths],
                             tampered_codepages_rejected=[dict(image=n, rejected=rejection) for n in paths])
        self.archives = {k: self.root / (k + '.zip') for k in ('ipa', 'evidence')}
        self.make_archives()
        self.host = MemoryHost(self.archives)
        self.env = environment()
        self.output = self.root / 'out'
        self.output.mkdir()
        self.source_patch = patch.object(s, '_source_snapshot', return_value=copy.deepcopy(self.source))
        for item in (patch.object(p, 'ROOT', self.checkout), self.source_patch,
                     patch.dict(os.environ, self.env, clear=True),
                     patch.object(s.checked, '_git', side_effect=AssertionError('Git forbidden in tests')),
                     patch.object(socket, 'socket', side_effect=AssertionError('network forbidden in tests'))):
            item.start()
            self.addCleanup(item.stop)

    def make_archives(self):
        with zipfile.ZipFile(self.archives['ipa'], 'w') as z:
            z.write(self.ipa, self.ipa.name)
        with zipfile.ZipFile(self.archives['evidence'], 'w') as z:
            z.writestr('ipa-verification.json', json.dumps(self.evidence))
            z.writestr('SHA256SUMS', self.evidence['sha256'] + '  ' + self.ipa.name + '\n')
        if hasattr(self, 'host'):
            self.host.refresh()

    def request(self):
        work = s._receive(self.host, self.env, self.source, {'ipa': 81, 'evidence': 82}, self.output)
        return dict(action=s.ACTION, env=self.env, host=self.host, ipa=str(work / self.ipa.name),
                    evidence=str(work / 'ipa-verification.json'), sums=str(work / 'SHA256SUMS'),
                    artifact_id=81, evidence_artifact_id=82)

    def authorize(self, action, request):
        self.assertEqual(action, s.ACTION)
        return s.candidate(request)

    def publish(self):
        import app_publication_policy as policy
        with patch.object(policy, 'authorize', side_effect=self.authorize):
            return s.publish(self.env, self.output, 81, 82, host=self.host)

    def test_prepare_fresh_get_only_exports_fixed_config(self):
        result = s.prepare(self.env, self.output, self.root / 'env', host=self.host)
        self.assertEqual(result, 'build')
        self.assertEqual((self.root / 'env').read_text(), 'APP_MODE=build\nAPP_BUILD=435\nAPP_IPA=' + self.ipa.name + '\nAPP_PUBLISH_ALLOWED=1\n')
        self.assertEqual(self.host.events, [])
        self.assertIsNone(self.host.rel)
        self.assertIsNone(self.host.tag_value)

    def test_context_wrong_repo_event_ref_workflow_id_or_sha(self):
        for key, value in [('GITHUB_REPOSITORY', p.REPOSITORY), ('GITHUB_REPOSITORY_ID', '1'),
                           ('GITHUB_EVENT_NAME', 'push'), ('GITHUB_REF', 'refs/heads/other'),
                           ('GITHUB_WORKFLOW_REF', 'forged'), ('GITHUB_SHA', 'bad'), ('GITHUB_RUN_ATTEMPT', '0')]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                s.prepare(dict(self.env, **{key: value}), self.output, self.root/'env', host=self.host)
        self.assertEqual(self.host.events, [])
        self.assertFalse((self.root/'env').exists())

    def test_wrong_head_attempt_workflow_or_private_repo_no_mutations(self):
        for path, key, value in [('git/ref/heads/main', 'object', {'type': 'commit', 'sha': 'a'*40}),
                                 (f'actions/runs/{RUN}', 'run_attempt', 1),
                                 (f'actions/workflows/{s.WORKFLOW_ID}', 'path', '.github/workflows/other.yml'),
                                 ('', 'private', True)]:
            old = copy.deepcopy(self.host.rows[path])
            self.host.rows[path][key] = value
            with self.subTest(path=path), self.assertRaises(ValueError):
                s.identity(self.host, self.env)
            self.host.rows[path] = old
        self.assertEqual(self.host.events, [])

    def test_current_run_in_progress_is_accepted(self):
        proof = s.provenance(self.host, self.env, {'ipa':81, 'evidence':82})
        self.assertEqual([x['id'] for x in proof['artifacts']], [81,82])

    def test_artifact_wrong_attempt_time_head_id_digest_or_size(self):
        request = self.request()
        path = 'actions/artifacts/81'
        for key, value in [('created_at', '2025-01-01T00:00:00Z'), ('digest', 'sha256:'+'0'*64),
                           ('size_in_bytes', 1), ('id', 80), ('expired', True),
                           ('workflow_run', {'id':RUN, 'repository_id':1})]:
            old = copy.deepcopy(self.host.rows[path]);self.host.rows[path][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError): s.candidate(request)
            self.host.rows[path] = old
        self.assertEqual(self.host.events, [])

    def test_failed_skipped_build_or_package_step_refused(self):
        build = self.host.rows[self.host.jobs]['jobs'][0]
        build['conclusion'] = 'cancelled'
        with self.assertRaises(ValueError): s.provenance(self.host, self.env, {'ipa':81, 'evidence':82})
        build['conclusion'] = 'success'
        build['steps'][-3]['conclusion'] = 'skipped'
        with self.assertRaises(ValueError): s.provenance(self.host, self.env, {'ipa':81, 'evidence':82})
        self.assertEqual(self.host.events, [])

    def test_candidate_actual_signed_pages_and_entitlements(self):
        ipa, manifest, commit = s.candidate(self.request())
        self.assertEqual(commit, SHA)
        self.assertEqual(manifest['sha256'], p.sha(ipa))
        self.assertEqual(self.host.events, [])

    def test_candidate_hash_failure_cannot_create_tag_or_release(self):
        self.evidence['sha256'] = '0'*64
        self.make_archives()
        with self.assertRaises(ValueError): self.publish()
        self.assertEqual(self.host.events, [])
        self.assertIsNone(self.host.rel)

    def test_candidate_does_not_trust_receipt_with_bad_actual_codepages(self):
        request = self.request()
        file = Path(request['ipa'])
        data = bytearray(file.read_bytes());data[len(data)//2] ^= 1;file.write_bytes(data)
        with self.assertRaises(ValueError): s.candidate(request)
        self.assertEqual(self.host.events, [])

    def test_request_environment_is_rederived_not_claimed(self):
        request = self.request();request['env'] = dict(self.env, GITHUB_RUN_ATTEMPT='3')
        with self.assertRaises(ValueError): s.candidate(request)

    def test_bootstrap_publish_durable_schema_and_online_result(self):
        result = self.publish()
        self.assertEqual(result['phase'], 'PUBLISHED_PUBLIC_FEED_VERIFIED')
        self.assertIn('/' + s.PUBLIC + '/', result['manifest_url'])
        t = s.bootstrap_record(self.host, self.cfg, SHA)
        self.assertEqual(t['schema'], s.BOOT_SCHEMA)
        self.assertNotIn('old_manifest_b64', t)
        self.assertEqual(self.host.tag_value, {'type':'commit','sha':SHA})
        self.assertFalse(any(e[0] == 'DELETE' for e in self.host.events))

    def test_bootstrap_cancel_keeps_no_feed_and_same_source_resume(self):
        self.host.cancel_metadata = True
        with self.assertRaises(KeyboardInterrupt): self.publish()
        self.assertIsNone(p.named(self.host.release(), 'latest.json', required=False))
        self.assertIsNotNone(s.bootstrap_record(self.host, self.cfg, SHA))
        self.host.cancel_metadata = False
        self.host.events.clear()
        self.assertEqual(s.prepare(self.env, self.output, self.root/'env', host=self.host), 'resume')
        self.assertEqual(self.host.events, [], 'prepare must not recover/mutate')
        result = s.resume(self.env, self.output, host=self.host)
        self.assertEqual(result['phase'], 'PUBLISHED_PUBLIC_FEED_VERIFIED')
        self.assertFalse(any(e[0] == 'upload' for e in self.host.events))

    def test_completed_bootstrap_resume_is_read_only_no_artifacts(self):
        self.publish();self.host.events.clear()
        self.host.rows.pop(self.host.jobs)
        self.host.rows.pop(self.host.artifacts)
        result = s.resume(self.env, self.output, host=self.host)
        self.assertEqual(result['mode'], 'verify_only_already_online')
        self.assertEqual(self.host.events, [])

    def test_bootstrap_online_reverify_failure_never_downgrades(self):
        self.publish();self.host.events.clear();self.host.public_bad = True
        with self.assertRaises(ValueError): s.resume(self.env, self.output, host=self.host)
        self.assertIsNotNone(p.named(self.host.release(), 'latest.json'))
        self.assertEqual(self.host.events, [])

    def test_same_build_different_bytes_and_old_source_cannot_rebuild(self):
        self.publish();self.host.events.clear()
        self.host._approved['manifest']['sha256'] = '0'*64
        with self.assertRaises(ValueError):
            s.bootstrap_publish(self.host, self.ipa, self.host._approved['manifest'], self.output, SHA)
        source = dict(self.source, commit='a'*40)
        with self.assertRaises(ValueError): s.decision(self.host, source)
        self.assertEqual(self.host.events, [])

    def test_unknown_same_or_newer_feed_without_transaction_refused(self):
        self.publish()
        self.host.rel['assets'] = [a for a in self.host.rel['assets'] if not a['name'].endswith('.transaction.json')]
        self.host.events.clear()
        for build in (434,435,436):
            source = dict(self.source, config=dict(self.cfg, build=build))
            with self.subTest(build=build), self.assertRaises(ValueError): s.decision(self.host, source)
        self.assertEqual(self.host.events, [])

    def test_existing_unrelated_tag_cannot_move(self):
        self.host.tag_value = {'type':'commit','sha':'a'*40}
        with self.assertRaises(ValueError): s.prepare(self.env, self.output, self.root/'env', host=self.host)
        self.assertEqual(self.host.events, [])

    def test_partial_bootstrap_without_record_never_rebuilds(self):
        self.publish()
        self.host.rel['assets'] = [a for a in self.host.rel['assets'] if a['name'] == self.ipa.name]
        self.host.events.clear()
        with self.assertRaises(ValueError): s.decision(self.host, self.source)
        self.assertEqual(self.host.events, [])

    def test_newer_or_unrelated_live_feed_blocks_old_resume(self):
        self.publish()
        current = p.named(self.host.rel, 'latest.json')
        self.host.rename(current, 'retained.json')
        m = dict(self.host._approved['manifest'], build=436)
        self.host.add('latest.json', tx.raw_manifest(m));self.host.events.clear()
        with self.assertRaises(ValueError): s.resume(self.env, self.output, host=self.host)
        self.assertEqual(self.host.events, [])

    def test_mature_followup_uses_public_destination_not_legacy_constant(self):
        self.publish()
        old_repository = p.REPOSITORY
        self.cfg['build'] = 436
        ipa = self.root / p.ipa_name(self.cfg);ipa.write_bytes(b'followup synthetic transaction bytes')
        m = dict(self.cfg, ipa=ipa.name, size=ipa.stat().st_size, sha256=p.sha(ipa))
        self.host._approved = {'commit':SHA, 'manifest':m}
        result = tx.publish(self.host, ipa, m, self.output, SHA)
        self.assertIn('/' + s.PUBLIC + '/', result['manifest_url'])
        t = tx.record(self.host, self.cfg, SHA)
        self.assertEqual(t['repository'], s.PUBLIC)
        self.assertEqual(p.REPOSITORY, old_repository)
        self.assertEqual(old_repository, 'Niubiprass/OpenMinis')

    def test_real_parent_policy_dispatch_authorizes_bootstrap(self):
        result = s.publish(self.env, self.output, 81, 82, host=self.host)
        self.assertEqual(result['phase'], 'PUBLISHED_PUBLIC_FEED_VERIFIED')

    def test_prepare_rejects_source_output_even_when_gate_is_mocked(self):
        with self.assertRaises(ValueError):
            s.prepare(self.env, self.checkout / 'release-evidence', self.root/'env', host=self.host)
        self.assertFalse((self.root/'env').exists())
        self.assertEqual(self.host.events, [])

    def test_macos_system_var_alias_accepted_while_other_symlinks_rejected(self):
        # Simulate macOS root alias (/var -> /private/var) and ensure arbitrary symlinks stay rejected.
        real_lexists, real_islink, real_realpath = os.path.lexists, os.path.islink, os.path.realpath
        def resolve_alias(path):
            q = Path(path)
            if q == Path('/var') or q.is_relative_to(Path('/var')):
                rel = q.relative_to(Path('/var'))
                return Path('/private/var') if str(rel) == '.' else Path('/private/var') / rel
            return Path(real_realpath(q))
        def lexists_alias(path):
            text = os.fspath(path)
            if text in ('/var', '/var/folders', '/var/folders/out', '/private', '/private/var', '/private/var/folders', '/private/var/folders/out'):
                return True
            return real_lexists(path)
        def islink_alias(path):
            text = os.fspath(path)
            if text == '/var':
                return True
            if text.startswith(('/var/', '/private/')):
                return False
            return real_islink(path)
        def isdir_alias(path):
            text = os.fspath(path)
            if text in ('/var/folders/out', '/private/var/folders/out'):
                return True
            return os.path.isdir(path)
        # Also check that a path equal to or inside source via /var alias is rejected,
        # and candidate() resolves aliased staging paths cleanly while keeping leaf symlinks rejected.
        with patch.object(s.Path, 'resolve', resolve_alias), \
             patch.object(s.os.path, 'lexists', lexists_alias), \
             patch.object(s.os.path, 'islink', islink_alias), \
             patch.object(s.os.path, 'realpath', lambda path: str(resolve_alias(path))), \
             patch.object(s.Path, 'is_symlink', lambda self: islink_alias(self)), \
             patch.object(s.Path, 'is_dir', lambda self: isdir_alias(self)), \
             patch.object(s.Path, 'mkdir', lambda self, parents=False, exist_ok=False: None):
            self.assertEqual(s._work('/var/folders/out'), Path('/private/var/folders/out'))
            self.assertEqual(s._outside_source('/var/folders/out/single-mode.env', 'env', allow_existing_dir=False),
                             Path('/private/var/folders/out/single-mode.env'))
            with self.assertRaises(ValueError):
                s._outside_source('/var/folders/out/../../etc/bad', 'bad')
            with patch.object(s.p, 'ROOT', Path('/private/var/folders/out/repo')):
                with self.assertRaises(ValueError):
                    s._outside_source('/var/folders/out/repo/sub', 'inside source')
        with self.assertRaises(ValueError):
            req = self.request()
            bad = self.root / 'bad-link.ipa'
            bad.symlink_to(req['ipa'])
            req['ipa'] = str(bad)
            s.candidate(req)
        # Also test non-system intermediate symlinks and leaf symlinks with real filesystem symlinks.
        real_sub = self.root / 'sub' / 'target'
        real_sub.mkdir(parents=True)
        user_link = self.root / 'alias'
        user_link.symlink_to('sub')
        with self.assertRaises(ValueError):
            s._work(user_link / 'target')
        leaf_link = self.root / 'leaf-link'
        leaf_link.symlink_to(real_sub)
        with self.assertRaises(ValueError):
            s._work(leaf_link)
        source_link = self.root / 'into-source'
        source_link.symlink_to(self.checkout)
        with self.assertRaises(ValueError):
            s._work(source_link / 'sub')

    def test_lost_bootstrap_activation_response_retains_no_feed_then_resumes(self):
        original = self.host.rename
        lost = [False]
        def rename(asset, name):
            result = original(asset, name)
            if name == 'latest.json' and not lost[0]:
                lost[0] = True
                raise RuntimeError('synthetic lost response')
            return result
        self.host.rename = rename
        with self.assertRaises(RuntimeError): self.publish()
        self.assertIsNone(p.named(self.host.release(), 'latest.json', required=False))
        self.host.events.clear()
        self.assertEqual(s.resume(self.env, self.output, host=self.host)['phase'], 'PUBLISHED_PUBLIC_FEED_VERIFIED')
        self.assertFalse(any(e[0] == 'upload' for e in self.host.events))

    def test_bootstrap_public_failure_deactivates_only_own_feed(self):
        self.host.public_bad = True
        with self.assertRaises(ValueError): self.publish()
        self.assertIsNone(p.named(self.host.release(), 'latest.json', required=False))
        self.assertIsNotNone(s.bootstrap_record(self.host, self.cfg, SHA))
        self.host.public_bad = False
        self.assertEqual(s.resume(self.env, self.output, host=self.host)['phase'], 'PUBLISHED_PUBLIC_FEED_VERIFIED')

    def test_actual_codepages_fail_even_after_receipt_and_archive_hash_refresh(self):
        with zipfile.ZipFile(self.ipa) as z:
            files = {name: z.read(name) for name in z.namelist()}
        raw = bytearray(files['Payload/Minis.app/Minis']);raw[4096] ^= 1
        files['Payload/Minis.app/Minis'] = raw
        with zipfile.ZipFile(self.ipa, 'w') as z:
            for name, data in files.items(): z.writestr(name, data)
        self.evidence.update(bytes=self.ipa.stat().st_size, sha256=p.sha(self.ipa))
        self.make_archives()
        with self.assertRaisesRegex(ValueError, 'code page'): self.publish()
        self.assertEqual(self.host.events, [])

    def test_source_gate_never_ignores_dirty(self):
        self.source_patch.stop()
        def git(*args):
            if args == ('rev-parse','HEAD'): return (SHA+'\n').encode()
            if args == ('rev-parse','HEAD^{tree}'): return (TREE+'\n').encode()
            self.assertEqual(args, ('status','--porcelain','--untracked-files=all','--ignore-submodules=none'))
            return b'?? unreviewed.py\n'
        with patch.object(s.checked, '_git', side_effect=git), self.assertRaises(ValueError):
            s._source_snapshot(self.env)
        self.source_patch.start()


class Response(io.BytesIO):
    def __init__(self, data=b'', status=200, headers=None):
        super().__init__(data);self.status=status;self.headers=headers or {}


class TransportTests(unittest.TestCase):
    def setUp(self):
        self.host = s.Host()
        self.requests = []
        self.addCleanup(patch.stopall)
        patch.object(socket, 'socket', side_effect=AssertionError('network forbidden')).start()
        # No real token is installed, inspected or used; only fake bytes.
        patch.dict(os.environ, {'GH_TOKEN':'SYNTHETIC_NOT_A_TOKEN'}, clear=True).start()

    def opener(self, responses):
        def open_request(request, **kwargs):
            self.requests.append(request)
            return responses.pop(0)
        self.host.opener.open = open_request

    def test_asset_id_manifest_stream_uses_authenticated_api_then_cdn(self):
        raw = b'{"build":436}'
        asset = {'id':9, 'name':'latest.json', 'size':len(raw), 'digest':'sha256:'+tx.digest(raw), 'state':'uploaded'}
        self.opener([Response(status=302, headers={'Location':'https://release-assets.githubusercontent.com/github-production-release-asset/1/x?sig=fixture'}), Response(raw)])
        self.assertEqual(self.host.content(asset), raw)
        self.assertEqual(len(self.requests), 2)
        self.assertIn('/releases/assets/9', self.requests[0].full_url)
        self.assertTrue(self.requests[0].has_header('Authorization'))
        self.assertFalse(self.requests[1].has_header('Authorization'))

    def test_asset_id_ipa_stream_uses_fresh_asset_redirect(self):
        raw = b'ipa fixture payload'*100000
        asset = {'id':9, 'name':'Minis-1.16-build436-iOS15.5.ipa', 'size':len(raw), 'digest':'sha256:'+tx.digest(raw), 'state':'uploaded'}
        manifest = dict(build=436, version='1.16', notes='x', ipa=asset['name'], size=len(raw), sha256=tx.digest(raw))
        self.host.release = lambda: {'assets':[asset]}
        self.opener([Response(status=302, headers={'Location':'https://release-assets.githubusercontent.com/github-production-release-asset/1/x?sig=fixture'}), Response(raw)])
        self.host.public_ipa(manifest)
        self.assertEqual(len(self.requests), 2)
        self.assertIn('/releases/assets/9', self.requests[0].full_url)
        self.assertTrue(self.requests[0].has_header('Authorization'))
        self.assertFalse(self.requests[1].has_header('Authorization'))

    def test_same_length_wrong_asset_bytes_fail_full_sha(self):
        raw = b'evil'
        asset = {'id':9, 'name':'app.ipa', 'size':4, 'digest':'sha256:'+tx.digest(raw), 'state':'uploaded'}
        manifest = dict(build=435, version='1.16', notes='x', ipa='app.ipa', size=4, sha256=tx.digest(b'good'))
        self.host.release = lambda: {'assets':[asset]}
        self.opener([Response(raw)])
        with self.assertRaises(ValueError): self.host.public_ipa(manifest)

    def test_authenticated_api_redirect_is_not_followed(self):
        self.opener([Response(status=302, headers={'Location':'https://evil.invalid/'})])
        with self.assertRaises(ValueError): self.host.api('')
        self.assertEqual(len(self.requests), 1)
        self.assertTrue(self.requests[0].has_header('Authorization'))

    def test_token_never_crosses_repo_or_reaches_cdn(self):
        for url in ('https://api.github.com/repos/other/repo/releases',
                    'https://release-assets.githubusercontent.com/github-production-release-asset/1/x',
                    'https://api.github.com/repos/'+s.PUBLIC+'/../other',
                    'https://api.github.com:443/repos/'+s.PUBLIC):
            with self.subTest(url=url), self.assertRaises(ValueError): self.host._request(url, auth=True)
        self.assertEqual(self.requests, [])

    def test_write_requires_candidate_and_forbids_delete_or_ref_move(self):
        base = 'https://api.github.com/repos/' + s.PUBLIC + '/'
        with self.assertRaises(ValueError): self.host._request(base+'releases', method='POST', auth=True, data=b'{}')
        self.host._approved = {'commit':SHA}
        for method, path in [('DELETE','releases/1'), ('PATCH','git/refs/tags/beta-latest')]:
            with self.assertRaises(ValueError): self.host._request(base+path, method=method, auth=True, data=b'{}')

    def test_artifact_redirect_restarts_without_auth_and_hashes_original_zip(self):
        data=b'original zip fixture'
        self.opener([Response(status=302, headers={'Location':'https://productionresultssa11.blob.core.windows.net/fixture?sig=fake'}), Response(data)])
        with tempfile.TemporaryDirectory() as root:
            target=Path(root)/'ipa.zip'
            self.host.download_artifact(dict(id=81,size=len(data),sha256=tx.digest(data)), target)
            self.assertEqual(target.read_bytes(), data)
        self.assertTrue(self.requests[0].has_header('Authorization'))
        self.assertEqual(self.requests[0].get_header('Accept'), 'application/vnd.github+json')
        self.assertFalse(self.requests[1].has_header('Authorization'))
        self.assertEqual(self.requests[1].get_header('Accept'), 'application/octet-stream')
        self.assertEqual([r.get_method() for r in self.requests], ['GET','GET'])

    def test_artifact_direct_200_body_uses_json_accept_and_verifies(self):
        data=b'direct archive bytes'
        self.opener([Response(data)])
        with tempfile.TemporaryDirectory() as root:
            target=Path(root)/'evidence.zip'
            self.host.download_artifact(dict(id=82,size=len(data),sha256=tx.digest(data)), target)
            self.assertEqual(target.read_bytes(), data)
        self.assertEqual(len(self.requests), 1)
        self.assertTrue(self.requests[0].has_header('Authorization'))
        self.assertEqual(self.requests[0].get_header('Accept'), 'application/vnd.github+json')

    def test_artifact_415_fails_closed_without_cdn_followup(self):
        body=b'{"message":"Unsupported Accept header"}'
        self.opener([Response(body, status=415)])
        with tempfile.TemporaryDirectory() as root:
            target=Path(root)/'evidence.zip'
            with self.assertRaisesRegex(ValueError, 'artifact GET refused'):
                self.host.download_artifact(dict(id=82,size=100,sha256='a'*64), target)
            self.assertFalse(target.exists())
        self.assertEqual(len(self.requests), 1)
        self.assertTrue(self.requests[0].has_header('Authorization'))
        self.assertEqual(self.requests[0].get_header('Accept'), 'application/vnd.github+json')


if __name__ == '__main__':
    unittest.main(verbosity=2)
