#!/usr/bin/env python3
"""Local fake-only cloud candidate faults; no network, git, build or real CMS.

Only subprocess is mocked, including every crypto invocation. Synthetic Mach-O
fixtures exercise the existing pinned pure parser, not an App or toolchain.
"""
from pathlib import Path
import copy
import hashlib
import json
import os
import plistlib
import shutil
import socket
import stat
import struct
import subprocess
import tempfile
import unittest
from types import SimpleNamespace
from unittest.mock import patch
import zipfile

import app_release as p
import publish_verified_app427 as old
import cloud_release_candidate as c

REAL_ROOT = p.ROOT
SHA = '1234567890abcdef' * 2 + '12345678'
TREE = 'abcdef1234' * 4
PARENT = '543210fedcba' * 3 + '5432'
RUN, ATTEMPT = 71, 2
START, END = '2026-12-19T00:00:00Z', '2026-12-19T00:10:00Z'
MID, MIDEND = '2026-12-19T00:02:00Z', '2026-12-19T00:08:00Z'
CERT = (REAL_ROOT / 'scripts/origin-ipa-recipient.pem').read_bytes()
PARSER = (REAL_ROOT / c.PARSER).read_bytes()


def environment():
    return {'GITHUB_ACTIONS': 'true', 'GITHUB_REPOSITORY': p.REPOSITORY,
            'GITHUB_REPOSITORY_ID': str(c.PRIVATE_ID), 'GITHUB_EVENT_NAME': 'workflow_dispatch',
            'GITHUB_REF': p.BRANCH, 'GITHUB_WORKFLOW_REF': p.REPOSITORY + '/' + c.WORKFLOW + '@' + p.BRANCH,
            'GITHUB_SHA': SHA, 'GITHUB_RUN_ID': '72', 'GITHUB_RUN_ATTEMPT': '1'}


def image(entitlements):
    """Original small signed-image fixture extended with a signed XML slot."""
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


class SourceAPI:
    """No HTTP methods or sockets; fixed fake GETs and fixture ZIP copies."""
    def __init__(self, archives):
        self.calls, self.downloads = [], []
        self.files = archives
        repo = {'id': c.PUBLIC_ID, 'full_name': c.PUBLIC, 'private': False}
        run = {'id': RUN, 'run_attempt': ATTEMPT, 'workflow_id': c.BUILD_WORKFLOW_ID,
               'path': c.BUILD_WORKFLOW, 'event': 'workflow_dispatch', 'head_branch': 'main',
               'head_sha': SHA, 'status': 'completed', 'conclusion': 'success',
               'repository': repo, 'head_repository': repo, 'run_started_at': START, 'updated_at': END}
        self.rows = {'': repo, 'git/ref/heads/main': {'object': {'sha': SHA, 'type': 'commit'}},
                     f'actions/workflows/{c.BUILD_WORKFLOW_ID}': {'id': c.BUILD_WORKFLOW_ID,
                         'path': c.BUILD_WORKFLOW, 'state': 'active'},
                     f'actions/runs/{RUN}': copy.deepcopy(run),
                     f'actions/runs/{RUN}/attempts/{ATTEMPT}': copy.deepcopy(run)}
        jobs = []
        for ident, (name, steps) in enumerate(c.REQUIRED_STEPS.items(), 41):
            jobs.append({'id': ident, 'name': name, 'run_id': RUN, 'run_attempt': ATTEMPT,
                         'head_sha': SHA, 'head_branch': 'main', 'status': 'completed',
                         'conclusion': 'success', 'started_at': MID, 'completed_at': MIDEND,
                         'steps': [{'name': s, 'number': i, 'status': 'completed', 'conclusion': 'success',
                                    'started_at': MID, 'completed_at': MIDEND} for i, s in enumerate(steps, 1)]})
        self.jobs_path = f'actions/runs/{RUN}/attempts/{ATTEMPT}/jobs?per_page=100'
        self.rows[self.jobs_path] = {'total_count': len(jobs), 'jobs': jobs}
        self.artifacts_path = f'actions/runs/{RUN}/artifacts?per_page=100'
        self.rows[self.artifacts_path] = {'total_count': 2, 'artifacts': []}
        self.refresh()

    def refresh(self):
        rows = []
        for role, ident in (('delivery', 81), ('evidence', 82)):
            path = self.files[role]
            row = {'id': ident, 'name': 'OpenMinis-private-' + SHA if role == 'delivery' else 'Minis-v64r-build-evidence',
                   'expired': False, 'size_in_bytes': path.stat().st_size, 'digest': 'sha256:' + p.sha(path),
                   'created_at': MID, 'updated_at': MIDEND, 'expires_at': '2099-01-01T00:00:00Z',
                   'workflow_run': {'id': RUN, 'repository_id': c.PUBLIC_ID, 'head_repository_id': c.PUBLIC_ID,
                                    'head_sha': SHA, 'head_branch': 'main'}}
            self.rows[f'actions/artifacts/{ident}'] = copy.deepcopy(row)
            rows.append(row)
        self.rows[self.artifacts_path] = {'total_count': 2, 'artifacts': rows}

    def json(self, path):
        self.calls.append(path)
        return copy.deepcopy(self.rows[path])

    def download_artifact(self, meta, target):
        self.downloads.append((copy.deepcopy(meta), Path(target)))
        shutil.copyfile(self.files[meta['role']], target)


class Host:
    def __init__(self):
        self.calls, self.events = [], []
        self.head = SHA
        self.private = True

    def api(self, path, method='GET', body=None):
        if method != 'GET' or body is not None:
            raise AssertionError('candidate must never mutate host')
        self.calls.append(path)
        if path != 'git/ref/heads/' + p.BRANCH.removeprefix('refs/heads/'):
            raise AssertionError('unexpected private API GET')
        return {'object': {'type': 'commit', 'sha': self.head}}

    def require_private(self):
        self.calls.append('require_private')
        p.need(self.private, 'private host check failed')

    def upload(self, *args):
        raise AssertionError('candidate tried host upload')

    rename = metadata = upload


class Tests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.source_root = self.root / 'checkout'
        (self.source_root / 'scripts').mkdir(parents=True)
        self.ent = {'com.apple.security.application-groups': ['group.com.openminis.app']}
        for name in ('Minis.entitlements', 'ShareExtension/ShareExtension.entitlements'):
            path = self.source_root / 'src/ios' / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(plistlib.dumps(self.ent))
        (self.source_root / c.PARSER).write_bytes(PARSER)
        (self.source_root / 'scripts/origin-ipa-recipient.pem').write_bytes(CERT)
        self.cfg = {'build': 435, 'version': '1.16', 'notes': 'LOCAL SYNTHETIC fixture; not a real release'}
        (self.source_root/'scripts/app-release-validation-only.json').write_text(json.dumps({'schema':1,'mode':'build-verify-only','build':435,'publication_allowed':False,'reason':'synthetic policy fixture'}))
        self.source = {'config': self.cfg, 'commit': SHA, 'tree': TREE, 'parent': PARENT,
                       'inputs_path': 'scripts/app-build-inputs-435.json',
                       'inputs_sha256': hashlib.sha256(b'inputs fixture').hexdigest(),
                       'config_sha256': hashlib.sha256(json.dumps(self.cfg).encode()).hexdigest(),
                       'parser_sha256': hashlib.sha256(PARSER).hexdigest(), 'certificate_sha256': c.CERTIFICATE_SHA256}
        self.env = environment()
        self.work = self.root / 'work'
        self.key = self.root / 'runner-temp-key'
        self.key.write_bytes(b'FAKE_KEY_NOT_CRYPTO')
        self.key.chmod(0o600)
        self.info = {'CFBundleIdentifier': 'com.openminis.app', 'CFBundleExecutable': 'Minis',
                     'CFBundleShortVersionString': '1.16', 'CFBundleVersion': '160652',
                     'MinisBuildNumber': 435, 'MinimumOSVersion': '15.5'}
        self.ipa = self.root / p.ipa_name(self.cfg)
        self.executable = image(self.ent)
        with zipfile.ZipFile(self.ipa, 'w') as z:
            z.writestr('Payload/Minis.app/Info.plist', plistlib.dumps(self.info))
            z.writestr('Payload/Minis.app/Minis', self.executable)
            z.writestr('Payload/Minis.app/PlugIns/MinisShare.appex/Info.plist', plistlib.dumps({
                'CFBundleIdentifier': 'com.openminis.app.ShareExtension', 'CFBundleExecutable': 'MinisShare'}))
            z.writestr('Payload/Minis.app/PlugIns/MinisShare.appex/MinisShare', self.executable)
        pages, _ = old.code_parser({'parser_sha256': self.source['parser_sha256']})
        row = pages(self.executable)
        images = ['Minis', 'PlugIns/MinisShare.appex/MinisShare']
        self.evidence = {'ipa': self.ipa.name, 'bytes': self.ipa.stat().st_size, 'sha256': p.sha(self.ipa),
                         'commit': SHA, 'info': self.info, 'CRC': 'PASS', 'codesign_deep_strict': 'PASS',
                         'entitlements_exact_source': True, 'images': [{'path': name, 'bytes': len(self.executable),
                          'sha256': hashlib.sha256(self.executable).hexdigest(), 'slices': [copy.deepcopy(row)]} for name in images],
                         'tampered_codepages_rejected': [{'image': name, 'rejected': 'code page 0 rejected'} for name in images]}
        self.archives = {role: self.root / (role + '.zip') for role in ('delivery', 'evidence')}
        self.make_archives()
        self.api, self.host = SourceAPI(self.archives), Host()
        self.patches = [patch.object(p, 'ROOT', self.source_root),
                        patch.object(c, '_source_snapshot', return_value=copy.deepcopy(self.source)),
                        patch.object(c.subprocess, 'run', side_effect=self.crypto),
                        patch.object(socket, 'socket', side_effect=AssertionError('network is forbidden'))]
        for item in self.patches:
            item.start()
            self.addCleanup(item.stop)
        self.addCleanup(self.temp.cleanup)

    def make_archives(self):
        with zipfile.ZipFile(self.archives['evidence'], 'w') as z:
            z.writestr('ipa-verification.json', json.dumps(self.evidence).encode())
            z.writestr('SHA256SUMS', self.evidence['sha256'] + '  ' + self.ipa.name + '\n')
        with zipfile.ZipFile(self.archives['delivery'], 'w') as z:
            z.writestr('openminis-private.cms', b'FAKE CMS NOT ENCRYPTION' + b'x' * self.ipa.stat().st_size)
        if hasattr(self, 'api'):
            self.api.refresh()

    def crypto(self, command, **kwargs):
        self.assertEqual(command[:7], ['/usr/bin/openssl', 'cms', '-decrypt', '-binary', '-inform', 'DER', '-in'])
        self.assertEqual(command[command.index('-inkey') + 1], str(self.key))
        self.assertEqual(kwargs['env'], {'PATH': '/usr/bin:/bin', 'HOME': str(self.work), 'TMPDIR': str(self.work)})
        self.assertEqual(kwargs['stdin'], subprocess.DEVNULL)
        shutil.copyfile(self.ipa, command[command.index('-out') + 1])
        return SimpleNamespace(returncode=0, stdout=b'', stderr=b'')

    def recover(self, **kwargs):
        args = dict(source_api=self.api, host=self.host, work=self.work, env=self.env,
                    run_id=RUN, attempt=ATTEMPT, key_path=self.key)
        args.update(kwargs)
        return c.recover_candidate(**args)

    def check_run(self):
        return c.validate_source_run(self.api, self.env, RUN, ATTEMPT)

    def assert_rejected(self, function=None):
        with self.assertRaises((ValueError, KeyError, zipfile.BadZipFile, FileNotFoundError)):
            (function or self.recover)()
        self.assertEqual(self.host.events, [])
        self.assertTrue(self.key.exists(), 'caller retains responsibility for key destruction')

    def test_valid_recovery_and_policy_request_use_existing_verifiers(self):
        request = self.recover()
        self.assertEqual(set(request), c.REQUEST_KEYS)
        self.assertEqual(len(self.api.downloads), 2)
        self.assertNotIn('GH_TOKEN', request['env'])
        ipa, manifest, commit = c.candidate(self.api, self.host, request)
        self.assertEqual(commit, SHA)
        self.assertEqual(manifest['sha256'], self.evidence['sha256'])
        self.assertEqual(Path(ipa).read_bytes(), self.ipa.read_bytes())
        self.assertEqual(self.host.events, [])

    def test_context_rejects_public_local_wrong_ref_or_run(self):
        for key, value in [('GITHUB_ACTIONS', 'false'), ('GITHUB_REPOSITORY', c.PUBLIC),
                           ('GITHUB_REPOSITORY_ID', '1'), ('GITHUB_EVENT_NAME', 'pull_request'),
                           ('GITHUB_REF', 'refs/heads/main'), ('GITHUB_SHA', 'not-a-sha'),
                           ('GITHUB_WORKFLOW_REF', 'wrong'), ('GITHUB_RUN_ID', '0')]:
            with self.subTest(key=key), self.assertRaises(ValueError):
                c.context(dict(self.env, **{key: value}))
        self.assertEqual(set(c.context(dict(self.env, GH_TOKEN='synthetic-secret'))), c.ENV_KEYS)

    def test_failed_cancelled_wrong_head_attempt_and_workflow_refused(self):
        path = f'actions/runs/{RUN}'
        original = copy.deepcopy(self.api.rows[path])
        for change in [{'conclusion': 'failure'}, {'conclusion': 'cancelled'}, {'status': 'in_progress'},
                       {'head_sha': 'a'*40}, {'run_attempt': 1}, {'event': 'pull_request'},
                       {'workflow_id': 1}, {'repository': {'id': 1}}]:
            self.api.rows[path] = dict(original, **change)
            with self.subTest(change=change): self.assert_rejected(self.check_run)
        self.api.rows[path] = original

    def test_attempt_endpoint_also_must_match(self):
        self.api.rows[f'actions/runs/{RUN}/attempts/{ATTEMPT}']['conclusion'] = 'failure'
        self.assert_rejected(self.check_run)

    def test_repository_ref_and_workflow_are_fresh(self):
        for path, change in [('', {'private': True}),
                             ('git/ref/heads/main', {'object': {'type': 'commit', 'sha': 'b'*40}}),
                             (f'actions/workflows/{c.BUILD_WORKFLOW_ID}', {'state': 'disabled_manually'})]:
            before = copy.deepcopy(self.api.rows[path]);self.api.rows[path].update(change)
            with self.subTest(path=path): self.assert_rejected(self.check_run)
            self.api.rows[path] = before

    def test_skipped_required_step_and_failed_job_refused(self):
        jobs = self.api.rows[self.api.jobs_path]['jobs']
        for change in [('step', 'skipped'), ('step', 'failure'), ('job', 'failure')]:
            original = copy.deepcopy(jobs)
            if change[0] == 'step':jobs[1]['steps'][-1]['conclusion'] = change[1]
            else:jobs[1]['conclusion'] = change[1]
            with self.subTest(change=change):self.assert_rejected(self.check_run)
            jobs[:] = original
        self.api.rows[self.api.jobs_path]['total_count'] = 3
        self.assert_rejected(self.check_run)

    def test_artifact_identity_expiry_digest_and_attempt_window_refused(self):
        original = copy.deepcopy(self.api.rows[self.api.artifacts_path])
        for change in [{'expired': True}, {'digest': None}, {'size_in_bytes': 0},
                       {'name': 'plaintext.ipa'}, {'created_at': '2025-01-01T00:00:00Z'},
                       {'expires_at': '2025-01-01T00:00:00Z'},
                       {'workflow_run': {'id': RUN+1}}]:
            self.api.rows[self.api.artifacts_path] = copy.deepcopy(original)
            self.api.rows[self.api.artifacts_path]['artifacts'][0].update(change)
            a = self.api.rows[self.api.artifacts_path]['artifacts'][0]
            self.api.rows[f'actions/artifacts/{a["id"]}'] = copy.deepcopy(a)
            with self.subTest(change=change): self.assert_rejected(self.check_run)
        self.api.refresh()

    def test_duplicate_or_truncated_artifact_roles_refused(self):
        for total in (1, 3):
            self.api.rows[self.api.artifacts_path]['total_count'] = total
            with self.subTest(total=total):self.assert_rejected(self.check_run)
        self.api.refresh()
        self.api.rows[self.api.artifacts_path]['artifacts'][1] = copy.deepcopy(self.api.rows[self.api.artifacts_path]['artifacts'][0])
        self.assert_rejected(self.check_run)

    def test_metadata_changed_during_download_cannot_reach_decryption(self):
        original = self.api.download_artifact
        def changed(meta, target):
            original(meta, target)
            self.api.rows[f'actions/runs/{RUN}']['conclusion'] = 'cancelled'
        self.api.download_artifact = changed
        self.assert_rejected()
        self.assertFalse(self.work.exists())

    def test_download_wrong_bytes_cleanup_and_no_host_mutations(self):
        self.api.download_artifact = lambda meta, target: Path(target).write_bytes(b'not-the-artifact')
        self.assert_rejected()
        self.assertFalse(self.work.exists())

    def test_public_plaintext_delivery_archive_refused(self):
        with zipfile.ZipFile(self.archives['delivery'], 'w') as z:z.writestr('leaked.ipa', b'x'*100)
        self.api.refresh();self.assert_rejected();self.assertFalse(self.work.exists())

    def test_unsafe_duplicate_and_symlink_zip_entries_refused(self):
        import warnings
        for variant in ('path', 'duplicate', 'symlink'):
            with warnings.catch_warnings():
                warnings.simplefilter('ignore')
                with zipfile.ZipFile(self.archives['delivery'], 'w') as z:
                    if variant == 'path':z.writestr('../openminis-private.cms', b'x'*100)
                    elif variant == 'duplicate':
                        z.writestr('openminis-private.cms', b'x'*100);z.writestr('openminis-private.cms', b'x'*100)
                    else:
                        i = zipfile.ZipInfo('openminis-private.cms');i.external_attr = (stat.S_IFLNK | 0o777)<<16;z.writestr(i,b'elsewhere')
            self.api.refresh()
            with self.subTest(variant=variant):self.assert_rejected()
            self.assertFalse(self.work.exists())

    def test_receipt_source_build_or_sha_and_sums_mismatch_refused(self):
        original = copy.deepcopy(self.evidence)
        for change in [{'commit': 'a'*40}, {'ipa': 'other.ipa'}, {'sha256': 'b'*64},
                       {'CRC': 'FAIL'}, {'entitlements_exact_source': False}]:
            self.evidence = dict(original, **change);self.make_archives()
            with self.subTest(change=change):self.assert_rejected()
            self.assertFalse(self.work.exists())
        self.evidence = original;self.make_archives()
        with zipfile.ZipFile(self.archives['evidence'], 'w') as z:
            z.writestr('ipa-verification.json', json.dumps(self.evidence));z.writestr('SHA256SUMS', 'wrong\n')
        self.api.refresh();self.assert_rejected()

    def test_decryption_failure_and_cancel_cleanup_only_owned_staging(self):
        for error in ('rc', 'cancel'):
            def fail(*a, **kw):
                if error == 'cancel':raise KeyboardInterrupt('synthetic cancellation')
                return SimpleNamespace(returncode=1, stdout=b'', stderr=b'synthetic diagnostics not printed')
            with patch.object(c.subprocess, 'run', side_effect=fail):
                with self.subTest(error=error),self.assertRaises((ValueError, KeyboardInterrupt)):self.recover()
            self.assertFalse(self.work.exists());self.assertTrue(self.key.exists())

    def test_key_missing_world_readable_and_symlink_refused(self):
        self.key.chmod(0o644);self.assert_rejected();self.assertFalse(self.work.exists())
        self.key.chmod(0o600);real = self.key.with_name('real-key');self.key.rename(real);self.key.symlink_to(real)
        self.assert_rejected();self.assertTrue(real.exists())

    def test_certificate_changed_is_not_decrypted(self):
        (self.source_root/'scripts/origin-ipa-recipient.pem').write_bytes(b'wrong recipient')
        self.assert_rejected();self.assertFalse(self.work.exists())

    def test_actual_code_page_modification_is_refused(self):
        with zipfile.ZipFile(self.ipa) as z:rows=[(i,z.read(i)) for i in z.infolist()]
        with zipfile.ZipFile(self.ipa,'w') as z:
            for i,data in rows:
                if i.filename.endswith('/Minis'):
                    data=bytearray(data);data[4096]^=1;data=bytes(data)
                z.writestr(i,data)
        self.evidence['sha256']=p.sha(self.ipa);self.evidence['bytes']=self.ipa.stat().st_size
        self.make_archives();self.assert_rejected();self.assertFalse(self.work.exists())

    def test_request_unknown_field_does_not_delete_supplied_path(self):
        request=self.recover();request['unknown']='no'
        with self.assertRaises(ValueError):c.candidate(self.api,self.host,request)
        self.assertTrue(self.work.is_dir());self.assertTrue(self.key.exists())

    def test_request_transport_mismatch_refused(self):
        request=self.recover();request.update(source_api=object(),host=self.host)
        with self.assertRaises(ValueError):c.candidate(self.api,self.host,request)
        self.assertTrue(self.work.is_dir())

    def test_request_ipa_or_provenance_change_refused_and_cleanup(self):
        for field,value in [('ipa','/not-owned.ipa'),('provenance',{})]:
            request=self.recover();request[field]=value
            with self.subTest(field=field),self.assertRaises(ValueError):c.candidate(self.api,self.host,request)
            # Forged marker/provenance is refused before trusting cleanup paths.
            if self.work.exists():shutil.rmtree(self.work)
            self.assertTrue(self.key.exists())

    def test_source_change_before_publication_prevents_host_mutation(self):
        request=self.recover();self.source['tree']='f'*40
        with patch.object(c,'_source_snapshot',return_value=self.source):self.assert_rejected(lambda:c.candidate(self.api,self.host,request))
        self.assertFalse(self.work.exists())

    def test_private_ref_or_privacy_changed_stops_candidate(self):
        self.host.head='a'*40;self.assert_rejected();self.assertFalse(self.work.exists())
        self.host.head=SHA;self.host.private=False;self.assert_rejected();self.assertFalse(self.work.exists())

    def test_actual_cloud_policy_and_durable_transaction_publish_same_verified_bytes(self):
        from test_app_release import Host as BaseHost
        class PrivateMemoryHost(BaseHost):
            access_scope='private_authenticated'
            def require_private(inner):return None
            def api(inner,path,method='GET',body=None):
                if path=='git/ref/heads/'+p.BRANCH.removeprefix('refs/heads/') and method=='GET':return {'object':{'sha':SHA,'type':'commit'}}
                raise AssertionError('unplanned fake host API')
        old_manifest={'build':434,'version':'1.16','notes':'old','ipa':'old.ipa','size':7,'sha256':hashlib.sha256(b'old IPA').hexdigest()}
        self.host=PrivateMemoryHost(old_manifest)
        request=self.recover();request.update(source_api=self.api,host=self.host)
        result=p.publish(self.host,None,None,self.root/'publication',existing_request=request)
        self.assertEqual(result['phase'],'PUBLISHED_PRIVATE_FEED_VERIFIED')
        current=json.loads(self.host.public_manifest())
        self.assertEqual(current['sha256'],self.evidence['sha256']);self.assertEqual(current['build'],435)
        self.assertTrue(any(a['name']=='latest-build434.json' for a in self.host.assets))
        # Same transaction can reverify without a new IPA upload or compiler action.
        count=sum(e[0]=='upload' for e in self.host.events)
        result2=p.publish(self.host,None,None,self.root/'publication',existing_request=request)
        self.assertEqual(result2['mode'],'verify_only_already_online')
        self.assertEqual(sum(e[0]=='upload' for e in self.host.events),count)

    def test_actual_cloud_policy_cancel_restores_previous_feed(self):
        from test_app_release import Host as BaseHost
        class PrivateMemoryHost(BaseHost):
            access_scope='private_authenticated'
            def require_private(inner):return None
            def api(inner,path,method='GET',body=None):return {'object':{'sha':SHA,'type':'commit'}}
        old_manifest={'build':434,'version':'1.16','notes':'old','ipa':'old.ipa','size':7,'sha256':hashlib.sha256(b'old IPA').hexdigest()}
        self.host=PrivateMemoryHost(old_manifest);self.host.cancel_activate=True
        request=self.recover();request.update(source_api=self.api,host=self.host)
        with self.assertRaises(KeyboardInterrupt):p.publish(self.host,None,None,self.root/'publication',existing_request=request)
        self.assertEqual(json.loads(self.host.public_manifest()),old_manifest)
        state=json.loads((self.root/'publication/publication.json').read_text())
        self.assertEqual(state['phase'],'PUBLICATION_FAILED')
        self.assertTrue(any(a['name']=='update-build435.transaction.json' for a in self.host.assets))

class SourceGateTests(unittest.TestCase):
    def test_actual_source_gate_uses_committed_inputs_and_private_context(self):
        with tempfile.TemporaryDirectory() as td:
            root=Path(td);(root/'scripts').mkdir()
            cfg={'build':435,'version':'1.16','notes':'synthetic reviewed config'}
            (root/'scripts/app-release.json').write_text(json.dumps(cfg))
            (root/'scripts/app-release-validation-only.json').write_text(json.dumps({'schema':1,'mode':'build-verify-only','build':435,'publication_allowed':False,'reason':'fixture'}))
            critical=['scripts/app-release.json','scripts/app-release-validation-only.json',c.PARSER,'scripts/origin-ipa-recipient.pem','scripts/seal_origin_ipa.sh','scripts/app_release.py','scripts/publish_verified_app427.py','scripts/cloud_release_candidate.py',c.WORKFLOW,c.BUILD_WORKFLOW,'src/ios/Minis.entitlements','src/ios/ShareExtension/ShareExtension.entitlements']
            for name in critical:
                q=root/name;q.parent.mkdir(parents=True,exist_ok=True)
                if not q.exists():q.write_bytes(CERT if name.endswith('origin-ipa-recipient.pem') else b'fixture source\n')
            entries={name:{'mode':'100644','kind':'blob','git_blob':hashlib.sha1(b'blob '+str((root/name).stat().st_size).encode()+b'\0'+(root/name).read_bytes()).hexdigest()} for name in critical}
            name='scripts/app-build-inputs-435.json';decl={'schema':1,'build':435,'parent':PARENT,'excluded_manifest_path':name,'files':copy.deepcopy(entries)}
            (root/name).write_text(json.dumps(decl));entries[name]={'mode':'100644','kind':'blob','git_blob':'d'*40}
            def git(*args):
                if args==('rev-parse','HEAD'):return SHA.encode()+b'\n'
                if args==('rev-parse','HEAD^{tree}'):return TREE.encode()+b'\n'
                if args[0]=='status':return b''
                if args[0]=='rev-list':return (SHA+' '+PARENT+'\n').encode()
                if args[0]=='ls-tree':return b''.join((v['mode']+' '+v['kind']+' '+v['git_blob']+'\t'+k+'\0').encode() for k,v in entries.items())
                if args[0]=='show':return (root/args[1].split(':',1)[1]).read_bytes()
                self.fail(str(args))
            with patch.object(p,'ROOT',root),patch.object(c,'_git',side_effect=git):
                self.assertEqual(c.source_gate(environment()),cfg)
                decl['parent']='e'*40;(root/name).write_text(json.dumps(decl))
                with self.assertRaises(ValueError):c.source_gate(environment())
                decl['parent']=PARENT;decl['files'].pop('scripts/app_release.py');(root/name).write_text(json.dumps(decl))
                with self.assertRaises(ValueError):c.source_gate(environment())
            # No Git subprocess is run; only the actual gate logic against synthetic files.

if __name__=='__main__':unittest.main(verbosity=2)
