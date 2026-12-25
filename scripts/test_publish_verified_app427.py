#!/usr/bin/env python3
"""427 gate: pure fake HTTP, synthetic Mach-O/IPA, local-only unit faults.
No environment token reads, network, build, CI, device or real release artifacts.
"""
from pathlib import Path
import copy
import hashlib
import json
import os
import plistlib
import struct
import tempfile
import unittest
from unittest.mock import patch
import zipfile
import app_release as p
import app_publication_policy as policy
import app_release_transaction as tx
import publish_verified_app427 as e
from test_app_release import Host


def signed_image():
    """Minimal synthetic arm64e image with real CodeDirectory SHA256 code hash."""
    code = bytearray(8192)
    struct.pack_into('<8I', code, 0, 0xfeedfacf, 0x100000c, 2, 2, 2, 40, 0, 0)
    struct.pack_into('<6I', code, 32, 0x32, 24, 2, 0x0f0500, 0x1a0000, 0)
    cd = bytearray(44 + 32)
    struct.pack_into('>9I', cd, 0, 0xfade0c02, len(cd), 0x20200, 0, 44, 40, 0, 1, 8192)
    struct.pack_into('>4B', cd, 36, 32, 2, 0, 13)
    total = 20 + len(cd)
    struct.pack_into('<4I', code, 56, 0x1d, 16, 8192, total)
    cd[44:] = hashlib.sha256(code).digest()
    return bytes(code) + struct.pack('>5I', 0xfade0cc0, total, 1, 0, 20) + cd


class HTTP:
    def __init__(self, g):
        self.calls = []
        self.g = g
        run = {'id': g['run_id'], 'run_attempt': g['run_attempt'], 'workflow_id': g['workflow_id'],
               'path': e.WORKFLOW, 'event': 'workflow_dispatch', 'head_branch': 'main',
               'head_sha': g['source_commit'], 'status': 'completed', 'conclusion': 'success',
               'repository': {'id': e.PUBLIC_ID}, 'head_repository': {'id': e.PUBLIC_ID},
               'run_started_at': '2026-12-13T00:00:00Z', 'updated_at': '2026-12-13T00:10:00Z'}
        self.rows = {'': {'id': e.PUBLIC_ID, 'full_name': e.PUBLIC, 'private': False},
                     'git/ref/heads/main': {'object': {'sha': g['source_commit']}},
                     f'actions/workflows/{g["workflow_id"]}': {'id': g['workflow_id'], 'path': e.WORKFLOW, 'state': 'active'},
                     f'actions/runs/{g["run_id"]}': copy.deepcopy(run),
                     f'actions/runs/{g["run_id"]}/attempts/{g["run_attempt"]}': copy.deepcopy(run)}
        rows = []
        for a in g['artifacts']:
            row = {'id': a['id'], 'name': a['name'], 'expired': False, 'size_in_bytes': a['size'],
                   'digest': 'sha256:' + a['sha256'], 'created_at': '2026-12-13T00:05:00Z',
                   'updated_at': '2026-12-13T00:06:00Z', 'workflow_run': {'id': g['run_id'],
                   'repository_id': e.PUBLIC_ID, 'head_repository_id': e.PUBLIC_ID,
                   'head_sha': g['source_commit'], 'head_branch': 'main'}}
            self.rows[f'actions/artifacts/{a["id"]}'] = copy.deepcopy(row)
            rows.append(row)
        self.rows[f'actions/runs/{g["run_id"]}/artifacts?per_page=100'] = {'total_count': 2, 'artifacts': rows}

    def json(self, path):
        self.calls.append(path)
        return copy.deepcopy(self.rows[path])


class Private(Host):
    access_scope = 'private_authenticated'
    def require_private(self):
        return None


class Tests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.work = self.root / 'work'
        self.work.mkdir()
        self.out = self.root / 'out'
        self.c = {'build': 427, 'version': '1.16', 'notes': 'synthetic 427 local gate only'}
        self.g = {'schema': 1, 'action': e.ACTION, 'operator': e.OPERATOR, 'build': 427,
                  'source_commit': '1234567890abcdef' * 2 + '12345678', 'source_tree': 'abcdef1234' * 4,
                  'workflow_id': 42, 'run_id': 71, 'run_attempt': 2, 'artifacts': [],
                  'ipa_sha256': '', 'ipa_size': 1, 'receipt_sha256': '',
                  'inputs_sha256': hashlib.sha256(b'fixture inputs').hexdigest(),
                  'config_sha256': hashlib.sha256(b'fixture config').hexdigest(),
                  'parser_sha256': p.sha(e.ROOT / e.PARSER), 'authorization': ''}
        self.info = {'CFBundleIdentifier': 'com.openminis.app', 'CFBundleExecutable': 'Minis',
                     'CFBundleShortVersionString': '1.16', 'CFBundleVersion': '160653',
                     'MinisBuildNumber': 427, 'MinimumOSVersion': '15.5'}
        self.ipa = self.root / p.ipa_name(self.c)
        with zipfile.ZipFile(self.ipa, 'w') as z:
            z.writestr('Payload/Minis.app/Info.plist', plistlib.dumps(self.info))
            z.writestr('Payload/Minis.app/Minis', signed_image())
        pages, _ = e.code_parser(self.g)
        row = pages(signed_image())
        self.ev = {'ipa': self.ipa.name, 'bytes': self.ipa.stat().st_size, 'sha256': p.sha(self.ipa),
                   'commit': self.g['source_commit'], 'info': self.info, 'CRC': 'PASS',
                   'codesign_deep_strict': 'PASS', 'entitlements_exact_source': True,
                   'images': [{'path': 'Minis', 'bytes': len(signed_image()), 'sha256': e.digest(signed_image()),
                               'slices': [row], 'vtool': 'synthetic'}],
                   'tampered_codepages_rejected': [{'image': 'Minis', 'rejected': 'code page 0 rejected'}]}
        self.archives = {'delivery': self.root / 'delivery.zip', 'evidence': self.root / 'evidence.zip'}
        self.make_archives()
        self.old = dict(self.c, build=406, ipa='Minis-1.16-build406-iOS15.5.ipa',
                        size=90740532, sha256='75654a9292653c163b5591e953891270bd74847d2bf6088400e8bd27a76ad507')
        self.host = Private(self.old)
        self.http = HTTP(self.g)
        self.env = {'APP427_OPERATOR': e.OPERATOR, 'APP427_OPERATOR_AUTHORIZATION': self.g['authorization']}

    def tearDown(self):
        self.tmp.cleanup()

    def resign(self):
        self.g['authorization'] = e.confirmation(self.g)
        if hasattr(self, 'env'):
            self.env['APP427_OPERATOR_AUTHORIZATION'] = self.g['authorization']
        if hasattr(self, 'http'):
            self.http = HTTP(self.g)

    def make_archives(self):
        raw = json.dumps(self.ev).encode()
        with zipfile.ZipFile(self.archives['evidence'], 'w') as z:
            z.writestr('ipa-verification.json', raw)
            z.writestr('SHA256SUMS', self.ev['sha256'] + '  ' + self.ipa.name + '\n')
        with zipfile.ZipFile(self.archives['delivery'], 'w') as z:
            z.writestr('openminis-private.cms', b'SYNTHETIC CMS NOT REAL' + b'x' * self.ipa.stat().st_size)
        self.g.update(ipa_size=self.ipa.stat().st_size, ipa_sha256=p.sha(self.ipa), receipt_sha256=e.digest(raw))
        self.g['artifacts'] = [{'role': role, 'id': i, 'name': 'OpenMinis-private-' + self.g['source_commit'] if role == 'delivery' else 'Minis-v64r-build-evidence',
                               'sha256': p.sha(path), 'size': path.stat().st_size}
                              for i, (role, path) in enumerate(self.archives.items(), 81)]
        self.resign()

    def run_entry(self):
        # Source validation has independent tests below. Real parser, grant,
        # provenance, ZIP, bytes, policy wrapper and original tx all run here.
        # Once the repo advances to 428, the live 428 marker MUST refuse the
        # 427-only publisher; test the 427 publisher against a synthetic 427
        # validation marker without relaxing app_publication_policy.py.
        policy_root = self.root / 'policy-427'
        (policy_root / 'scripts').mkdir(parents=True, exist_ok=True)
        (policy_root / 'scripts/app-release-validation-only.json').write_text(json.dumps(
            {'schema': 1, 'mode': 'build-verify-only', 'build': 427,
             'publication_allowed': False, 'reason': 'synthetic 427 policy fixture'}))
        with patch.object(p, 'ROOT', policy_root), patch.object(e, 'source_gate', return_value=self.c):
            return e.execute(self.http, self.host, self.work, self.out, env=self.env,
                             grant=self.g, ipa=self.ipa, archives=self.archives)

    def test_context_independent_operator_no_ci_or_395(self):
        e.context(self.env, self.g)
        for update in ({'GITHUB_ACTIONS': 'true'}, {'APP427_OPERATOR_AUTHORIZATION': 'PUBLISH_EXISTING_APP395_15346668152'}, {'APP427_OPERATOR': 'HGFdel-dav'}):
            with self.subTest(update=update), self.assertRaises(ValueError):
                e.context(dict(self.env, **update), self.g)

    def test_missing_default_or_changed_grant_denied(self):
        for key, value in [('run_id', 0), ('run_attempt', None), ('source_commit', e.BASE), ('receipt_sha256', '0' * 64), ('ipa_sha256', '')]:
            bad = dict(self.g, **{key: value})
            with self.subTest(key=key), self.assertRaises(ValueError):
                e.context(self.env, bad)
        with self.assertRaises(ValueError):
            e.context(self.env, {})
        bad = copy.deepcopy(self.g)
        bad['artifacts'][0]['id'] += 1
        with self.assertRaises(ValueError):
            e.context(self.env, bad)

    def test_success_real_policy_and_tx_then_readonly_reverify(self):
        with patch.object(policy, 'authorize', wraps=policy.authorize) as gate:
            result = self.run_entry()
            self.assertEqual(gate.call_args.args[0], e.ACTION)
        self.assertEqual(result['phase'], 'PUBLISHED_PRIVATE_FEED_VERIFIED')
        self.assertGreaterEqual(self.http.calls.count(f'actions/runs/{self.g["run_id"]}'), 2)
        self.assertIn(self.old['ipa'], [a['name'] for a in self.host.assets])
        self.host.events.clear()
        for path in self.work.iterdir():
            path.unlink()
        result = self.run_entry()
        self.assertEqual(result['mode'], 'verify_only_already_online')
        self.assertFalse(any(x[0] in ('upload', 'rename', 'metadata') for x in self.host.events))

    def test_first_activation_failure_preserves_406(self):
        self.host.head_bad = True
        with self.assertRaises(ValueError):
            self.run_entry()
        self.assertEqual(p.live(self.host)[3], self.old)
        self.assertEqual(json.loads((self.out / 'publication.json').read_bytes())['phase'], 'PUBLICATION_FAILED')
        self.assertIn(self.ipa.name, [a['name'] for a in self.host.assets])

    def test_online_failure_never_downgrades(self):
        self.run_entry()
        for path in self.work.iterdir():
            path.unlink()
        self.host.events.clear()
        self.host.head_bad = True
        with self.assertRaises(ValueError):
            self.run_entry()
        self.assertEqual(p.live(self.host)[3]['build'], 427)
        self.assertFalse(any(x[0] in ('upload', 'rename', 'metadata') for x in self.host.events))
        self.assertEqual(json.loads((self.out / 'publication.json').read_bytes())['phase'], 'PUBLICATION_REVERIFY_FAILED')

    def test_run_failure_wrong_attempt_repo_or_artifact_denied(self):
        path = f'actions/runs/{self.g["run_id"]}'
        for key, value in [('conclusion', 'failure'), ('status', 'in_progress'), ('run_attempt', 1), ('head_sha', e.BASE), ('workflow_id', 99), ('repository', {'id': e.PRIVATE_ID})]:
            http = HTTP(self.g)
            http.rows[path][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                e.provenance(http, self.g)
        for key, value in [('expired', True), ('digest', 'sha256:' + 'f' * 64), ('size_in_bytes', 1), ('created_at', '2026-12-12T23:00:00Z')]:
            http = HTTP(self.g)
            http.rows['actions/artifacts/81'][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                e.provenance(http, self.g)

    def test_arbitrary_ipa_and_receipt_json_not_sufficient(self):
        # Attacker rewrites ALL local JSON/hashes; actual code-page parser still rejects.
        raw = bytearray(signed_image())
        raw[4096] ^= 1
        with zipfile.ZipFile(self.ipa, 'w') as z:
            z.writestr('Payload/Minis.app/Info.plist', plistlib.dumps(self.info))
            z.writestr('Payload/Minis.app/Minis', raw)
        self.ev.update(bytes=self.ipa.stat().st_size, sha256=p.sha(self.ipa))
        self.ev['images'][0]['sha256'] = e.digest(raw)
        self.make_archives()
        with self.assertRaisesRegex(ValueError, 'code page'):
            self.run_entry()
        self.assertFalse(self.host.events)

    def test_actual_info_image_evidence_and_parser_must_match(self):
        for key, value in [('parser_sha256', e.digest(b'not parser')), ('receipt_sha256', e.digest(b'not receipt'))]:
            bad = dict(self.g, **{key: value})
            with self.subTest(key=key), self.assertRaises(ValueError):
                if key == 'parser_sha256':
                    e.actual_ipa(self.ipa, self.ev, bad)
                else:
                    with patch.object(e, 'source_gate', return_value=self.c):
                        e.candidate(HTTP(bad), self.host, self.work, dict(self.env, APP427_OPERATOR_AUTHORIZATION=e.confirmation(bad)),
                                    dict(bad, authorization=e.confirmation(bad)), self.ipa, self.archives)
        evidence = copy.deepcopy(self.ev)
        evidence['images'][0]['slices'][0]['build'][0]['minOS'] = '1.0.0'
        with self.assertRaises(ValueError):
            e.actual_ipa(self.ipa, evidence, self.g)

    def test_archive_bytes_and_cms_only_delivery(self):
        self.archives['delivery'].write_bytes(b'forged')
        with self.assertRaises(ValueError):
            self.run_entry()
        self.assertFalse(self.host.events)

    def test_default_policy_actions_still_denied(self):
        for action in ('prepare', 'publish', 'resume', 'publish-existing-395', 'publish-codemagic-407', e.ACTION):
            with self.subTest(action=action), self.assertRaises((ValueError, TypeError)):
                policy.authorize(action)
        # Live 428 validation marker must never authorize the 427-only publisher.
        with self.assertRaisesRegex(ValueError, '427 marker required'):
            e.execute(self.http, self.host, self.work, self.out, env=self.env,
                      grant=self.g, ipa=self.ipa, archives=self.archives)

    def test_current_dirty_checkout_fails_before_http(self):
        with self.assertRaises(ValueError):
            e.source_gate(self.g)
        self.assertEqual(self.http.calls, [])

    def test_direct_transaction_rejects_different_source_or_bytes(self):
        self.run_entry()
        manifest = p.live(self.host)[3]
        for source, candidate in [(e.BASE, manifest), (self.g['source_commit'], dict(manifest, sha256='a' * 64)),
                                  (self.g['source_commit'], dict(manifest, build=426))]:
            self.host.events.clear()
            with self.subTest(source=source, build=candidate['build']), self.assertRaises(ValueError):
                tx.publish(self.host, self.ipa, candidate, self.out, source)
            self.assertFalse(self.host.events)


    def test_same_427_source_bytes_recovers_staged_failure(self):
        self.host.fail_activate = True
        with self.assertRaises(RuntimeError):
            self.run_entry()
        self.assertEqual(p.live(self.host)[3], self.old)
        self.host.fail_activate = False
        self.host.events.clear()
        for path in self.work.iterdir():
            path.unlink()
        result = self.run_entry()
        self.assertEqual(result['phase'], 'PUBLISHED_PRIVATE_FEED_VERIFIED')
        self.assertFalse(any(x[0] == 'upload' for x in self.host.events))

    def test_unsafe_zip_crc_and_public_plaintext_delivery_refused(self):
        import warnings
        bad = self.root / 'unsafe.zip'
        for members in [('../escape',), ('/absolute',), ('duplicate', 'duplicate')]:
            with warnings.catch_warnings():
                warnings.simplefilter('ignore', UserWarning)
                with zipfile.ZipFile(bad, 'w') as z:
                    for member in members:
                        z.writestr(member, b'not trusted')
            with self.subTest(members=members), self.assertRaises(ValueError):
                e.checked_zip(bad, 1000)
        with zipfile.ZipFile(self.archives['delivery'], 'w') as z:
            z.writestr(self.ipa.name, self.ipa.read_bytes())
        artifact = self.g['artifacts'][0]
        artifact.update(size=self.archives['delivery'].stat().st_size, sha256=p.sha(self.archives['delivery']))
        self.resign()
        with self.assertRaisesRegex(ValueError, 'CMS only'):
            self.run_entry()
        self.assertFalse(self.host.events)

    def test_transport_refuses_anonymous_success_and_untrusted_redirect(self):
        import io
        class Response(io.BytesIO):
            def __init__(self, status, headers=None):
                super().__init__(b'')
                self.status, self.headers = status, headers or {}
        host = e.PrivateHost(self.g['source_commit'])
        for status in (200, 302, 403):
            host.request = lambda *a, _status=status, **kw: Response(_status)
            with self.subTest(status=status), self.assertRaises(ValueError):
                host.anonymous_404('https://api.github.com/repos/' + p.REPOSITORY)
        calls = []
        def evil(*args, **kwargs):
            calls.append(args)
            return Response(302, {'Location': 'https://evil.invalid/package'})
        host.request = evil
        with self.assertRaises(ValueError):
            host.asset_stream({'id': 17})
        self.assertEqual(len(calls), 1)

    def test_synthetic_committed_source_gate_and_latest_inputs(self):
        import subprocess
        root = self.root / 'source-fixture'
        (root / 'scripts').mkdir(parents=True)
        def git(*args):
            return subprocess.check_output(['git', '-c', 'core.hooksPath=' + os.devnull,
                                           '-c', 'user.name=Local Fake Test', '-c', 'user.email=fake@invalid',
                                           *args], cwd=root, stderr=subprocess.DEVNULL)
        git('init', '-q')
        cfg = root / 'scripts/app-release.json'
        cfg.write_text(json.dumps(self.c))
        (root / 'scripts/app-release-validation-only.json').write_text(json.dumps(
            {'build': 427, 'publication_allowed': False, 'mode': 'build-verify-only'}))
        (root / e.PARSER).write_bytes((e.ROOT / e.PARSER).read_bytes())
        git('add', '.')
        git('commit', '-qm', 'synthetic parent')
        parent = git('rev-parse', 'HEAD').decode().strip()
        files = {}
        for row in git('ls-tree', '-r', '-z', 'HEAD').split(b'\0'):
            if row:
                meta, name = row.split(b'\t', 1)
                mode, kind, oid = meta.decode().split()
                files[name.decode()] = {'mode': mode, 'kind': kind, 'git_blob': oid}
        inputs = root / e.INPUTS
        inputs.write_text(json.dumps({'schema': 1, 'build': 427, 'parent': parent,
                                      'excluded_manifest_path': e.INPUTS, 'files': files}))
        git('add', '.')
        git('commit', '-qm', 'synthetic final inputs')
        grant = dict(self.g, source_commit=git('rev-parse', 'HEAD').decode().strip(),
                     source_tree=git('rev-parse', 'HEAD^{tree}').decode().strip(),
                     inputs_sha256=p.sha(inputs), config_sha256=p.sha(cfg))
        with patch.object(e, 'ROOT', root), patch.object(e, 'BASE', parent):
            self.assertEqual(e.source_gate(grant), self.c)
            with patch.object(e, 'BASE', '0123456789abcdef' * 2 + '01234567'):
                with self.assertRaisesRegex(ValueError, 'ancestor'):
                    e.source_gate(grant)
            real_git = e.git
            def wrong_parent(*args):
                if args[:2] == ('rev-list', '--parents'):
                    return (grant['source_commit'] + ' ' + self.g['source_tree'] + '\n').encode()
                return real_git(*args)
            with patch.object(e, 'git', side_effect=wrong_parent):
                with self.assertRaisesRegex(ValueError, 'parent'):
                    e.source_gate(grant)
            cfg.write_text(json.dumps(dict(self.c, notes='dirty input')))
            with self.assertRaisesRegex(ValueError, 'clean'):
                e.source_gate(grant)
            git('checkout', '--', 'scripts/app-release.json')
            (root / 'unreviewed.txt').write_text('not approved')
            with self.assertRaisesRegex(ValueError, 'clean'):
                e.source_gate(grant)
            (root / 'unreviewed.txt').unlink()
            with self.assertRaises(ValueError):
                e.source_gate(dict(grant, inputs_sha256=e.digest(b'old inputs')))

    def test_redirects_never_forward_authorization_and_public_token_cannot_write_private(self):
        import io
        class Response(io.BytesIO):
            def __init__(self, status, raw=b'', headers=None):
                super().__init__(raw)
                self.status, self.headers = status, headers or {}
        host = e.PrivateHost(self.g['source_commit'])
        calls = []
        class Opener:
            def open(inner, req, timeout):
                calls.append(req)
                if len(calls) == 1:
                    return Response(302, headers={'Location': 'https://release-assets.githubusercontent.com/github-production-release-asset/1/a?sig=FAKE&se=FAKE&spr=https'})
                return Response(200, b'fake private bytes')
        host.opener = Opener()
        with patch.dict(os.environ, {'GITHUB_TOKEN': 'SYNTHETIC-NOT-REAL'}, clear=True):
            with host.asset_stream({'id': 17}) as response:
                self.assertEqual(response.read(), b'fake private bytes')
        self.assertIn('Authorization', calls[0].headers)
        self.assertNotIn('Authorization', calls[1].headers)
        self.assertNotIn('Cookie', calls[1].headers)
        self.assertIsNone(e.NoRedirect().redirect_request(None, None, 302, None, None, None))
        public = e.FixedAPI(e.PUBLIC, 'GITHUB_TOKEN_QQ')
        with self.assertRaises(ValueError):
            public.request('https://api.github.com/repos/' + p.REPOSITORY)
        with self.assertRaises(ValueError):
            public.request('https://api.github.com/repos/' + e.PUBLIC, method='PATCH', data=b'{}')
        with self.assertRaises(ValueError):
            host.request('https://github.com/Niubiprass/OpenMinis', auth=True)
        with self.assertRaises(ValueError):
            host.api('git/refs/heads/main', 'PATCH', {'sha': e.BASE})

    def test_private_owner_collaborators_visibility_and_refs_fail_closed(self):
        import io
        owner = {'id': 29, 'login': e.OPERATOR, 'type': 'User'}
        repo = {'id': e.PRIVATE_ID, 'full_name': p.REPOSITORY, 'private': True,
                'owner': owner, 'permissions': {'push': True}}
        host = e.PrivateHost(self.g['source_commit'])
        rows = {'': repo, 'collaborators?affiliation=all&per_page=100': [owner],
                'git/ref/heads/' + p.BRANCH.removeprefix('refs/heads/'): {'object': {'sha': self.g['source_commit']}},
                'releases/tags/' + p.CHANNEL: {'id': e.RELEASE_ID, 'tag_name': p.CHANNEL, 'draft': False,
                    'assets': [{'id': ident, 'name': 'latest.json' if ident == e.OLD_MANIFEST[0] else 'old.ipa',
                                'size': size, 'digest': 'sha256:' + sha256, 'state': 'uploaded'}
                               for ident, size, sha256 in (e.OLD_MANIFEST, e.OLD_IPA)]}}
        class Response(io.BytesIO):
            status = 200
        host.request = lambda *a, **kw: Response(json.dumps(owner).encode())
        host.api = lambda path, *a, **kw: copy.deepcopy(rows[path])
        host.anonymous_404 = lambda url: None
        with patch.object(e.FixedAPI, 'json', return_value={'object': {'sha': self.g['source_commit']}}):
            host.require_private()
            for key, value in [('private', False), ('id', e.PUBLIC_ID), ('owner', dict(owner, login='wrong'))]:
                rows[''] = dict(repo, **{key: value})
                with self.subTest(key=key), self.assertRaises(ValueError):
                    host.require_private()
            rows[''] = repo
            ref = 'git/ref/heads/' + p.BRANCH.removeprefix('refs/heads/')
            rows[ref] = {'object': {'sha': e.PRIVATE_HEAD_OBSERVED}}
            with self.assertRaisesRegex(ValueError, 'private source ref'):
                host.require_private()
            rows[ref] = {'object': {'sha': self.g['source_commit']}}
            with patch.object(e.FixedAPI, 'json', return_value={'object': {'sha': e.BASE}}):
                with self.assertRaisesRegex(ValueError, 'public source ref'):
                    host.require_private()
            rows['collaborators?affiliation=all&per_page=100'] = []
            host.require_private()  # implicit owner was independently checked
            rows['collaborators?affiliation=all&per_page=100'] = [owner, dict(owner, id=30, login='other')]
            with self.assertRaises(ValueError):
                host.require_private()


if __name__ == '__main__':
    # Absolute network tripwire: a regression cannot silently use real HTTP.
    with patch('socket.socket', side_effect=AssertionError('network forbidden in local tests')):
        unittest.main(verbosity=2)
