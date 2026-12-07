#!/usr/bin/env python3
"""Offline evidence tests: real temporary filesystem, fake HTTPS only.
Run: PYTHONDONTWRITEBYTECODE=1 python3 -B -m unittest -v test_nbp_private_evidence
No real credentials, repository operations, sockets, cloud or device calls.
"""
import contextlib
import copy
import hashlib
import http.client
import io
import json
import os
from pathlib import Path
import socket
import stat
import tempfile
import unittest
from unittest import mock

import nbp_private_evidence as e

TOKEN = 'ghp_' + 'LOCALCANARY' * 6
SHA = 'a' * 40
CONTROL_SHA = 'b' * 40


class Response:
    def __init__(self, status, obj, headers=None):
        self.status = status
        self.raw = e.encode(obj)
        self.headers = headers or {}

    def getheader(self, name):
        return self.headers.get(name)

    def read(self, limit):
        return self.raw[:limit]


class Server:
    def __init__(self, case):
        self.case = case
        self.calls = []
        self.posts = []
        self.release = None
        self.assets = {}
        self.payloads = {}
        self.old = [dict(id=10, name='beta', tag_name='beta', assets=[{'id': 11, 'name': 'old.ipa'}])]
        self.repo = dict(id=e.REPO_ID, full_name=e.REPO, private=True, visibility='private', permissions={'push': True})
        self.branch = SHA
        self.tag_exists = False
        self.hook = None
        self.connections = []
        self.created_payload = None

    def connect(self, host, **kwargs):
        self.case.assertIn(host, ('api.github.com', 'uploads.github.com'))
        server = self
        class Connection:
            def request(self, method, path, body=None, headers=None):
                self.call = (host, method, path, body, headers)
            def getresponse(self):
                return server.handle(*self.call)
            def close(self):
                pass
        obj = Connection()
        self.connections.append(obj)
        return obj

    def handle(self, host, method, path, body, headers):
        self.calls.append((host, method, path))
        self.case.assertEqual(headers['Authorization'], 'Bearer ' + TOKEN)
        self.case.assertNotIn(e.CONTROL, path)
        if method == 'POST':
            ordinal = len(self.posts) + 1
            intent = self.case.root / ('evidence-intent-%02d.json' % ordinal)
            self.case.assertTrue(intent.is_file(), 'intent must precede each POST')
            self.case.assertEqual(stat.S_IMODE(intent.stat().st_mode), 0o600)
            self.case.assertNotIn(TOKEN, intent.read_text())
            data = body if isinstance(body, bytes) else b''.join(body)
            self.case.assertEqual(len(data), int(headers['Content-Length']))
            self.posts.append(path)
            if path == e.RELEASES:
                self.created_payload = json.loads(data)
                p = self.created_payload
                self.release = dict(id=900, url='https://api.github.com' + e.RELEASES + '/900',
                    draft=p['draft'], prerelease=p['prerelease'], published_at=None,
                    tag_name=p['tag_name'], name=p['name'], target_commitish=p['target_commitish'],
                    body=p['body'], upload_url='https://uploads.github.com'+e.RELEASES+'/900/assets{?name,label}', assets=[])
                result = Response(201, copy.deepcopy(self.release))
            else:
                name = path.split('?name=')[1]
                self.case.assertIn(name, e.NAMES)
                self.case.assertEqual(host, 'uploads.github.com')
                aid = 901 + len(self.assets)
                obj = dict(id=aid, url='https://api.github.com' + e.RELEASES + '/assets/' + str(aid),
                    name=name, state='uploaded', size=len(data), digest='sha256:' + hashlib.sha256(data).hexdigest())
                self.assets[aid] = obj
                self.payloads[name] = data
                self.release['assets'].append(copy.deepcopy(obj))
                result = Response(201, obj)
        elif path == e.BASE:
            result = Response(200, self.repo)
        elif path == e.HEAD:
            result = Response(200, dict(ref='refs/heads/' + e.BRANCH, object=dict(type='commit', sha=self.branch)))
        elif path.startswith(e.TAG_REF):
            result = Response(200, {'ref': 'occupied'}) if self.tag_exists else Response(404, {})
        elif path.startswith(e.PAGE):
            rows = self.old + ([copy.deepcopy(self.release)] if self.release else [])
            number = int(path.rsplit('=', 1)[1])
            result = Response(200, rows[(number - 1) * 100:number * 100])
        elif path == e.RELEASES + '/900':
            result = Response(200, copy.deepcopy(self.release))
        elif path.startswith(e.RELEASES + '/900/assets?per_page='):
            number = int(path.rsplit('=', 1)[1])
            result = Response(200, list(self.assets.values())[(number - 1) * 100:number * 100])
        elif path.startswith(e.RELEASES + '/assets/'):
            result = Response(200, self.assets[int(path.rsplit('/', 1)[1])])
        else:
            raise AssertionError('unrecognized offline request')
        if self.hook:
            replacement = self.hook(method, path, result)
            if replacement is not None:
                result = replacement
        return result


class EvidenceTests(unittest.TestCase):
    def setUp(self):
        self.env_patch = mock.patch.dict(os.environ, {}, clear=True)
        self.env_patch.start()
        self.addCleanup(self.env_patch.stop)
        for target in ('socket.socket', 'socket.create_connection', 'http.client.HTTPConnection', 'http.client.HTTPSConnection'):
            p = mock.patch(target, side_effect=AssertionError('offline network forbidden'))
            p.start()
            self.addCleanup(p.stop)
        self.temp = tempfile.TemporaryDirectory(prefix='nbp-evidence-offline-')
        self.addCleanup(self.temp.cleanup)
        # Resolve the temporary base before deriving any fixture paths. On macOS,
        # tempfile may put its directory below /tmp, which can be a symlink.
        self.root = Path(self.temp.name).resolve()
        self.root.chmod(0o700)
        (self.root / 'source').mkdir(mode=0o700)
        (self.root / 'home').mkdir(mode=0o700)
        self.log = self.root / 'sanitized-input.log'
        self.write(self.log, b'ordinary build output\n')
        controls = {}
        for name in sorted(e.CONTROL_KEYS):
            p = self.root / name
            self.write(p, b'')
            controls[name] = str(p)
        self.cfg = dict(schema=1,
            source=dict(repository=e.REPO, repository_id=e.REPO_ID, branch=e.BRANCH, commit=SHA, tree='c' * 40),
            control=dict(repository=e.CONTROL, repository_id=e.CONTROL_ID, ref='refs/heads/main', commit=CONTROL_SHA,
                         workflow_ref=e.CONTROL + '/.github/workflows/manual.yml@refs/heads/main'),
            diagnostic=dict(repository=e.REPO, repository_id=e.REPO_ID, branch=e.BRANCH, tag_prefix=e.PREFIX),
            entry=dict(path='scripts/nbp_private_entry.py', sha256='d' * 64),
            evidence_entry=dict(path='scripts/nbp_private_evidence.py', sha256='e' * 64),
            approval='build:' + SHA + ':' + CONTROL_SHA, delivery_approval='static-only:' + SHA,
            image=dict(os_version='15.8.2', os_build='24H232', image_version='20261130.0572.1',
                xcode_version='26.0.1', xcode_build='17A400', developer_dir='/Applications/Xcode_26.0.1.app/Contents/Developer'),
            max_seconds=3600, log_limit_bytes=536870912,
            runtime=dict(run_id='12345', run_attempt=1, private_root=str(self.root), source_root=str(self.root / 'source'),
                         log_path=str(self.log), isolated_home=str(self.root / 'home'), control_files=controls, build_status='failed'))
        self.context = self.root / 'context.json'
        self.save()
        self.env = {'NBP_CONTEXT_FILE': str(self.context), 'NBP_EVIDENCE_TOKEN': TOKEN}
        self.server = Server(self)

    def write(self, path, data):
        path.write_bytes(data)
        path.chmod(0o600)

    def save(self):
        self.write(self.context, e.encode(self.cfg))

    def run_cli(self, args=None, env=None):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = e.cli([] if args is None else args, self.env if env is None else env,
                           lambda token, tag: e.GitHub(token, tag, self.server.connect))
        self.assertEqual(out.getvalue(), '')
        self.assertEqual(err.getvalue(), '' if status == 0 else e.FIXED_ERROR + '\n')
        return status

    def refused(self, posts=None):
        self.assertNotEqual(self.run_cli(), 0)
        self.assertFalse((self.root / 'evidence-result.json').exists())
        if posts is not None:
            self.assertEqual(len(self.server.posts), posts)

    def test_normal_exact_private_result_and_no_public_references(self):
        old = copy.deepcopy(self.server.old)
        self.assertEqual(self.run_cli(['upload']), 0)
        self.assertEqual(self.server.old, old)
        result = self.root / 'evidence-result.json'
        self.assertEqual(json.loads(result.read_bytes()), dict(schema=1, source_commit=SHA, run_id='12345', status='private_evidence_confirmed'))
        self.assertEqual(stat.S_IMODE(result.stat().st_mode), 0o600)
        self.assertEqual(set(self.server.payloads), set(e.NAMES))
        self.assertEqual(self.server.created_payload['make_latest'], 'false')
        self.assertEqual(self.server.created_payload['target_commitish'], SHA)
        self.assertTrue(self.server.created_payload['draft'])
        self.assertTrue(self.server.created_payload['prerelease'])
        receipt = json.loads(self.server.payloads['receipt.json'])
        self.assertFalse(receipt['build_verified'])
        self.assertFalse(receipt['device_tested'])
        self.assertEqual(receipt['build_status'], 'failed')
        self.assertIsNone(receipt['failure_summary'])
        self.assertEqual(receipt['log']['sha256'], hashlib.sha256(self.server.payloads['build.log']).hexdigest())
        for payload in self.server.payloads.values():
            for value in (e.CONTROL.encode(), str(e.CONTROL_ID).encode(), str(self.root).encode(), TOKEN.encode()):
                self.assertNotIn(value, payload)
        self.assertFalse((self.root / 'evidence-redacted.log').exists())
        self.assertEqual(len(self.server.posts), 3)

    def test_failure_summary_survives_while_free_text_stays_hidden(self):
        raw = (b'START gecko-real-engine-and-project\n'
               b'Fetching https://example.invalid/private/source\n'
               b'ordinary compile failure detail\n'
               b'BUILD_TIMING gecko-real-engine-and-project: 12.3 failed\n'
               b'NBP_FAILURE no_retry=true stage=gecko-real-engine-and-project kind=command_failed exit_code=17\n')
        self.write(self.log, raw)
        self.assertEqual(self.run_cli(), 0)
        cleaned = self.server.payloads['build.log']
        self.assertIn(b'START gecko-real-engine-and-project', cleaned)
        self.assertNotIn(b'https://example.invalid', cleaned)
        self.assertNotIn(b'ordinary compile failure detail', cleaned)
        self.assertNotIn(b'BUILD_TIMING gecko-real-engine-and-project: 12.3 failed', cleaned)
        self.assertNotIn(b'NBP_FAILURE no_retry=true stage=gecko-real-engine-and-project kind=command_failed exit_code=17', cleaned)
        receipt = json.loads(self.server.payloads['receipt.json'])
        self.assertEqual(receipt['failure_summary'], dict(stage='gecko-real-engine-and-project',
            kind='command_failed', exit_code=17, errno=None))

    def test_failure_summary_rejects_unknown_stage_and_extra_text(self):
        self.assertIsNone(e.parse_failure_summary('NBP_FAILURE no_retry=true stage=private/path kind=command_failed exit_code=17'))
        self.assertIsNone(e.parse_failure_summary('NBP_FAILURE no_retry=true stage=app-compile kind=command_failed exit_code=17 /private/secret'))
        self.assertIsNone(e.parse_failure_summary('NBP_FAILURE no_retry=true stage=app-compile kind=command_failed exit_code=0'))
        self.assertIsNone(e.parse_failure_summary('NBP_FAILURE no_retry=true stage=app-compile kind=os_error errno=99999'))

    def test_no_network_is_default_in_tests(self):
        with self.assertRaises(AssertionError):
            e.GitHub(TOKEN, e.PREFIX + SHA + '-12345-1').request('GET', e.BASE)

    def test_wrong_private_and_public_server_identity(self):
        for change in ({'private': False}, {'visibility': 'public'}, {'id': e.CONTROL_ID}, {'full_name': e.CONTROL}, {'permissions': {'push': False}}):
            with self.subTest(change=change):
                self.server.repo.update(change)
                self.refused(0)
                attempt = self.root / 'evidence-attempt.json'
                if attempt.exists():
                    attempt.unlink()
                self.server.repo = dict(id=e.REPO_ID, full_name=e.REPO, private=True, visibility='private', permissions={'push': True})

    def test_public_config_cannot_override_hard_gate(self):
        self.cfg['diagnostic'].update(repository=e.CONTROL, repository_id=e.CONTROL_ID, branch='main')
        self.save()
        self.refused(0)
        self.assertFalse(self.server.calls)

    def test_all_repository_fields_rejected_when_public(self):
        self.cfg['diagnostic'].update(repository=e.CONTROL, repository_id=e.CONTROL_ID)
        self.cfg['source'].update(repository=e.CONTROL, repository_id=e.CONTROL_ID)
        self.save()
        self.refused(0)

    def test_bad_approval_and_delivery_approval(self):
        for key in ('approval', 'delivery_approval'):
            previous = self.cfg[key]
            self.cfg[key] = 'not-approved'
            self.save()
            self.refused(0)
            self.cfg[key] = previous

    def test_schema_types_and_unknown_secret_fields(self):
        for key, value in (('schema', True), ('schema', 2), ('log_limit_bytes', 1), ('token', TOKEN)):
            original = copy.deepcopy(self.cfg)
            self.cfg[key] = value
            self.save()
            self.refused(0)
            self.cfg = original
        for key, value in (('run_attempt', '1'), ('run_attempt', True), ('run_attempt', 2), ('run_id', 123), ('run_id', '1/2'), ('build_status', 'untrusted')):
            original = copy.deepcopy(self.cfg)
            self.cfg['runtime'][key] = value
            self.save()
            self.refused(0)
            self.cfg = original

    def test_duplicate_json_key(self):
        self.write(self.context, e.encode(self.cfg).replace(b'"schema":1', b'"schema":1,"schema":1'))
        self.refused(0)

    def test_missing_token_never_uses_host_credentials(self):
        self.env.pop('NBP_EVIDENCE_TOKEN')
        os.environ.update(GITHUB_TOKEN=TOKEN, GITHUB_TOKEN_QQ=TOKEN, NBP_DELIVERY_TOKEN=TOKEN)
        self.refused(0)
        self.assertFalse(self.server.calls)

    def test_only_two_environment_names_are_read(self):
        class Restricted(dict):
            def get(self, key, default=None):
                if key not in ('NBP_EVIDENCE_TOKEN', 'NBP_CONTEXT_FILE'):
                    raise AssertionError('unexpected environment access')
                return super().get(key, default)
            def __iter__(self):
                raise AssertionError('environment enumeration forbidden')
        self.assertEqual(self.run_cli(env=Restricted(self.env)), 0)

    def test_pat_syntax_classic_and_fine_no_trim_or_fallback(self):
        for token in ('ghp_X', 'github_pat_LOCAL_fixture'):
            self.assertTrue(e.pat(token))
        for token in ('', 'ghs_installation', 'gho_oauth', TOKEN + '\n', ' ' + TOKEN, 'github_pat_', 'ghp_a-b', 'ghp_' + 'a' * 4096, None):
            self.env['NBP_EVIDENCE_TOKEN'] = token
            self.refused(0)

    def test_redacts_real_cross_chunk_canaries_and_long_legal_line(self):
        other = 'github_pat_' + 'Z' * 180000
        jwt = 'eyJ' + 'A' * 70 + '.' + 'B' * 70 + '.' + 'C' * 70
        prefix = b'ordinary survives\n'
        raw = prefix + b'x' * (e.CHUNK - len(prefix) - 2) + TOKEN.encode() + b'\n\n'
        raw += ('a' * 90000 + other + '\n\n').encode()
        raw += ('Authorization: Bearer AUTH_CANARY\n folded AUTH_TAIL\n\n' + jwt + '\n\n').encode()
        raw += b'https://user:USERINFO_CANARY@example.invalid/x?token=QUERY_CANARY\n\n'
        raw += b'-----BEGIN PRIVATE KEY-----\nKEY_CANARY\n-----END PRIVATE KEY-----\n\nordinary survives\n'
        self.write(self.log, raw)
        self.assertEqual(self.run_cli(), 0)
        cleaned = self.server.payloads['build.log']
        for secret in (TOKEN.encode(), b'Z' * 100, b'AUTH_CANARY', b'AUTH_TAIL', jwt.encode(), b'USERINFO_CANARY', b'QUERY_CANARY', b'KEY_CANARY'):
            self.assertNotIn(secret, cleaned)
        self.assertIn(b'ordinary survives', cleaned)
        self.assertIn(b'[REDACTED]', cleaned)

    def test_overlong_line_refuses_without_truncation_or_upload(self):
        self.write(self.log, b'prefix\n' + b'X' * (e.LINE_CAP + 1) + TOKEN.encode() + b'TAIL_CANARY\n')
        self.refused(0)
        self.assertFalse(self.server.calls)
        self.assertFalse((self.root / 'evidence-redacted.log').exists())

    def test_unterminated_private_key_refuses(self):
        self.write(self.log, b'-----BEGIN RSA PRIVATE KEY-----\nCANARY\n')
        self.refused(0)
        self.assertFalse(self.server.calls)

    def test_binary_and_invalid_utf8_refuse_before_network(self):
        for raw in (b'PK\x03\x04IPA', b'\xffbad', b'\x1b[31mhidden'):
            self.write(self.log, raw)
            self.refused(0)
            attempt = self.root / 'evidence-attempt.json'
            if attempt.exists():
                attempt.unlink()
        self.assertFalse(self.server.calls)

    def test_size_cap_stops_before_read_or_upload(self):
        with self.log.open('r+b') as f:
            f.truncate(e.CAP + 1)
        self.refused(0)
        self.assertFalse(self.server.calls)

    def test_partial_redaction_read_error_never_uploads(self):
        with mock.patch.object(e, 'redact', side_effect=OSError(TOKEN + str(self.root) + 'HTTP_BODY')):
            self.refused(0)
        self.assertFalse((self.root / 'evidence-redacted.log').exists())

    def test_log_in_source_root_is_refused(self):
        new = self.root / 'source' / 'build.log'
        self.write(new, b'not secret but still prohibited input location')
        self.cfg['runtime']['log_path'] = str(new)
        self.save()
        self.refused(0)

    def test_outside_log_and_controls_are_refused(self):
        for target in ('log_path', 'control'):
            previous = copy.deepcopy(self.cfg)
            if target == 'control':
                self.cfg['runtime']['control_files']['GITHUB_ENV'] = '/tmp/outside-synthetic-control'
            else:
                self.cfg['runtime']['log_path'] = '/tmp/outside-synthetic-log'
            self.save()
            self.refused(0)
            self.cfg = previous

    def test_symlink_and_hardlink_log_refused(self):
        actual = self.root / 'actual.log'
        self.log.rename(actual)
        self.log.symlink_to(actual)
        self.refused(0)
        self.log.unlink()
        os.link(actual, self.log)
        self.refused(0)

    def test_symlink_context_and_intermediate_directory_refused(self):
        original = self.root / 'original-context.json'
        self.context.rename(original)
        self.context.symlink_to(original)
        self.refused(0)
        self.context.unlink()
        original.rename(self.context)
        real = self.root / 'real'
        real.mkdir(mode=0o700)
        self.log.rename(real / 'build.log')
        (self.root / 'alias').symlink_to(real, target_is_directory=True)
        self.cfg['runtime']['log_path'] = str(self.root / 'alias' / 'build.log')
        self.save()
        self.refused(0)

    def test_private_permissions_are_exact(self):
        for p, invalid, valid in ((self.root, 0o755, 0o700), (self.context, 0o644, 0o600),
                                  (self.log, 0o640, 0o600), (self.root / 'home', 0o750, 0o700),
                                  (self.root / 'GITHUB_OUTPUT', 0o644, 0o600)):
            p.chmod(invalid)
            self.refused(0)
            p.chmod(valid)

    def test_relative_context_and_dot_path_refused(self):
        self.env['NBP_CONTEXT_FILE'] = 'context.json'
        self.refused(0)
        self.env['NBP_CONTEXT_FILE'] = str(self.root) + '/./context.json'
        self.refused(0)

    def test_fifo_log_refused_without_blocking(self):
        self.log.unlink()
        os.mkfifo(self.log, 0o600)
        self.refused(0)

    def test_empty_log_is_private_valid_evidence_not_success_claim(self):
        self.write(self.log, b'')
        self.assertEqual(self.run_cli(), 0)
        self.assertEqual(self.server.payloads['build.log'], b'')
        self.assertFalse(json.loads(self.server.payloads['receipt.json'])['build_verified'])

    def test_cancelled_build_logs_can_be_saved(self):
        self.cfg['runtime']['build_status'] = 'cancelled'
        self.save()
        self.assertEqual(self.run_cli(), 0)
        self.assertEqual(json.loads(self.server.payloads['receipt.json'])['build_status'], 'cancelled')

    def test_redirect_refused_without_reading_or_following_location(self):
        class Redirect:
            status = 307
            def read(self, _limit):
                raise AssertionError('redirect body must not be read')
            def getheader(self, _name):
                raise AssertionError('redirect location must not be read')
        self.server.hook = lambda *_: Redirect()
        self.refused(0)
        self.assertEqual(len(self.server.calls), 1)

    def test_readback_missing_or_wrong_digest_refuses(self):
        for digest in (None, 'sha256:' + '0' * 64):
            def hook(method, path, response):
                if method == 'GET' and '/assets/901' in path:
                    obj = json.loads(response.raw)
                    obj['digest'] = digest
                    return Response(200, obj)
            self.server.hook = hook
            self.refused(2)
            break

    def test_readback_wrong_digest_is_refused(self):
        def hook(method, path, response):
            if method == 'GET' and '/assets/901' in path:
                obj = json.loads(response.raw)
                obj['digest'] = 'sha256:' + '0' * 64
                return Response(200, obj)
        self.server.hook = hook
        self.refused(2)

    def test_final_draft_cannot_become_published(self):
        def hook(method, path, response):
            if method == 'GET' and path == e.RELEASES + '/900' and len(self.server.assets) == 2:
                obj = json.loads(response.raw)
                obj['draft'] = False
                return Response(200, obj)
        self.server.hook = hook
        self.refused(3)

    def test_missing_published_at_is_not_a_draft(self):
        def hook(method, path, response):
            if method == 'POST' and path == e.RELEASES:
                obj = json.loads(response.raw)
                del obj['published_at']
                return Response(201, obj)
        self.server.hook = hook
        self.refused(1)

    def test_unknown_create_post_is_not_retried(self):
        def hook(method, path, _response):
            if method == 'POST' and path == e.RELEASES:
                raise OSError(TOKEN + ' ambiguous server result')
        self.server.hook = hook
        self.refused(1)
        self.assertIsNotNone(self.server.release)  # server may have committed
        self.assertTrue((self.root / 'evidence-intent-01.json').exists())
        before = len(self.server.calls)
        self.refused(1)
        self.assertEqual(len(self.server.calls), before)

    def test_unknown_asset_post_is_not_retried_or_replayed(self):
        def hook(method, path, _response):
            if method == 'POST' and '?name=build.log' in path:
                raise TimeoutError('CANARY returned body')
        self.server.hook = hook
        self.refused(2)
        self.assertEqual(len(self.server.assets), 1)
        self.assertTrue((self.root / 'evidence-intent-02.json').exists())
        before = len(self.server.calls)
        self.refused(2)
        self.assertEqual(len(self.server.calls), before)

    def test_success_replay_refuses_without_network(self):
        self.assertEqual(self.run_cli(), 0)
        before = len(self.server.calls)
        self.assertNotEqual(self.run_cli(), 0)
        self.assertEqual(len(self.server.calls), before)
        self.assertTrue((self.root / 'evidence-result.json').exists())

    def test_existing_tag_and_duplicate_draft_refused(self):
        self.server.tag_exists = True
        self.refused(0)
        (self.root / 'evidence-attempt.json').unlink()
        self.server.tag_exists = False
        tag = e.PREFIX + SHA + '-12345-1'
        self.server.old.append(dict(id=70, tag_name=tag, name=tag, draft=True))
        self.refused(0)

    def test_full_release_pagination_leaves_all_old_assets_untouched(self):
        self.server.old = [dict(id=n, name='old-' + str(n), tag_name='old-' + str(n), assets=[{'id': 1000 + n, 'name': 'old.ipa'}]) for n in range(1, 202)]
        before = copy.deepcopy(self.server.old)
        self.assertEqual(self.run_cli(), 0)
        self.assertEqual(self.server.old, before)
        self.assertTrue(any(path == e.PAGE + '3' for _, _, path in self.server.calls))
        self.assertTrue(all(method in ('GET', 'POST') for _, method, _ in self.server.calls))

    def test_duplicate_list_page_and_incomplete_pagination_refused(self):
        def hook(method, path, response):
            if path.startswith(e.PAGE):
                row = dict(id=1, name='old', tag_name='old')
                return Response(200, [row, row])
        self.server.hook = hook
        self.refused(0)

    def test_short_page_with_next_link_refused(self):
        def hook(method, path, response):
            if path.startswith(e.PAGE):
                return Response(200, [], {'Link': '<https://api.github.com' + e.PAGE + '2>; rel="next"'})
        self.server.hook = hook
        self.refused(0)

    def test_foreign_pagination_link_never_followed(self):
        def hook(method, path, response):
            if path.startswith(e.PAGE):
                return Response(200, [], {'Link': '<https://attacker.invalid/exfil>; rel="next"'})
        self.server.hook = hook
        self.refused(0)

    def test_maximum_pagination_refuses(self):
        self.server.old = [dict(id=n, name='old-' + str(n), tag_name='old-' + str(n)) for n in range(1, 101)]
        with mock.patch.object(e, 'MAX_PAGES', 1):
            self.refused(0)

    def test_foreign_or_extra_asset_in_new_draft_refuses(self):
        def hook(method, path, response):
            if path == e.RELEASES + '/900/assets?per_page=100&page=1':
                return Response(200, [dict(id=999, name='forbidden.ipa')])
        self.server.hook = hook
        self.refused(1)

    def test_remote_source_movement_prevents_confirmation(self):
        def hook(method, path, response):
            if method == 'POST' and path == e.RELEASES:
                self.server.branch = 'f' * 40
        self.server.hook = hook
        self.refused(1)

    def test_source_directory_replacement_prevents_upload(self):
        def hook(method, path, response):
            if method == 'POST' and path == e.RELEASES:
                (self.root / 'source').rename(self.root / 'old-source')
                (self.root / 'source').mkdir(mode=0o700)
        self.server.hook = hook
        self.refused(1)

    def test_context_change_between_requests_refuses(self):
        def hook(method, path, response):
            if method == 'POST' and path == e.RELEASES:
                self.cfg['runtime']['run_id'] = '54321'
                self.save()
        self.server.hook = hook
        self.refused(1)

    def test_keyboard_interrupt_is_never_success_or_retry(self):
        def hook(method, path, response):
            if method == 'POST':
                raise KeyboardInterrupt(TOKEN)
        self.server.hook = hook
        self.assertEqual(self.run_cli(), 130)
        self.assertFalse((self.root / 'evidence-result.json').exists())
        self.assertEqual(len(self.server.posts), 1)
        self.assertNotEqual(self.run_cli(), 0)
        self.assertEqual(len(self.server.posts), 1)

    def test_sigterm_style_cancellation_refuses(self):
        self.server.hook = lambda *_: (_ for _ in ()).throw(e.Cancelled())
        self.assertEqual(self.run_cli(), 130)
        self.assertFalse((self.root / 'evidence-result.json').exists())

    def test_cancellation_during_receipt_write_removes_partial_result(self):
        original = e.new_record
        def cancelled(rootfd, name, obj):
            original(rootfd, name, obj)
            if name == 'evidence-result.json':
                raise KeyboardInterrupt()
        with mock.patch.object(e, 'new_record', side_effect=cancelled):
            self.assertEqual(self.run_cli(), 130)
        self.assertFalse((self.root / 'evidence-result.json').exists())

    def test_error_body_is_not_read_or_printed(self):
        class Error:
            status = 403
            def read(self, _limit):
                raise AssertionError('error body must not be read')
            def getheader(self, _name):
                raise AssertionError('error headers must not be read')
        self.server.hook = lambda *_: Error()
        self.refused(0)

    def test_route_whitelist_blocks_public_host_ipa_query_and_methods(self):
        api = e.GitHub(TOKEN, e.PREFIX + SHA + '-12345-1', self.server.connect)
        for method, path in (('GET', 'https://api.github.com' + e.BASE),
                ('GET', '/repos/' + e.CONTROL), ('DELETE', e.RELEASES + '/900'),
                ('PATCH', e.RELEASES + '/900'), ('POST', e.RELEASES + '/900/assets?name=evil.ipa'),
                ('POST', e.RELEASES + '/900/assets?name=build.log&token=CANARY'),
                ('POST', e.RELEASES + '/900/assets?name=../build.log'), ('GET', e.BASE + '/contents/secret')):
            with self.assertRaises(e.Refused):
                api.request(method, path)
        self.assertFalse(self.server.calls)

    def test_arbitrary_cli_arguments_only_emit_fixed_error(self):
        self.assertEqual(self.run_cli(['--token=' + TOKEN, str(self.root)]), 2)
        self.assertFalse(self.server.calls)


    def test_split_protected_prefix_across_lines_refuses(self):
        self.write(self.log, b'header\ngh\np_' + b'CROSS_LINE_CANARY\n')
        self.refused(0)
        self.assertFalse(self.server.calls)

    def test_safe_stage_before_secret_and_summary_after_secret(self):
        self.write(self.log, b'safe prefix\nSTART app-compile\nghp_ABC\nordinary error detail\nBUILD_TIMING app-compile: 12.3 failed\nNBP_FAILURE no_retry=true stage=app-compile kind=command_failed exit_code=17\n')
        self.assertEqual(self.run_cli(), 0)
        cleaned = self.server.payloads['build.log']
        self.assertIn(b'START app-compile', cleaned)
        self.assertNotIn(b'ghp_ABC', cleaned)
        self.assertNotIn(b'ordinary error detail', cleaned)
        self.assertNotIn(b'BUILD_TIMING app-compile: 12.3 failed', cleaned)
        self.assertNotIn(b'NBP_FAILURE no_retry=true stage=app-compile kind=command_failed exit_code=17', cleaned)
        receipt = json.loads(self.server.payloads['receipt.json'])
        self.assertEqual(receipt['failure_summary'], dict(stage='app-compile', kind='command_failed', exit_code=17, errno=None))

    def test_header_continuation_and_later_free_text_remain_redacted(self):
        self.write(self.log, b'safe prefix\nAuthorization: Bearer AUTH_CANARY\n folded AUTH_TAIL\n\nERROR: compiler failed\n')
        self.assertEqual(self.run_cli(), 0)
        cleaned = self.server.payloads['build.log']
        self.assertNotIn(b'AUTH_CANARY', cleaned)
        self.assertNotIn(b'AUTH_TAIL', cleaned)
        self.assertNotIn(b'ERROR: compiler failed', cleaned)
        self.assertIn(b'safe prefix', cleaned)

    def test_temp_cleanup_failure_has_no_success_receipt(self):
        original = e.os.unlink
        def fail(path, *args, **kwargs):
            if path == 'evidence-redacted.log':
                raise OSError('fixed synthetic cleanup failure')
            return original(path, *args, **kwargs)
        with mock.patch.object(e.os, 'unlink', side_effect=fail):
            self.refused(3)


    def test_every_secret_pattern_independently_redacts_across_chunks(self):
        patterns = [TOKEN.encode(), b'github_pat_' + b'Z' * 180000,
            b'eyJ' + b'A' * 60 + b'.' + b'B' * 60 + b'.' + b'C' * 60,
            b'Authorization: Bearer AUTH_CANARY', b'Proxy-Authorization: Basic CANARY',
            b'https://u:USER_CANARY@example.invalid/?token=QUERY_CANARY',
            b'PRIVATE_KEY=KEY_CANARY', b'Cookie: SESSION_CANARY',
            b'-----BEGIN PRIVATE KEY-----\nKEY_CANARY\n-----END PRIVATE KEY-----']
        target = self.root / 'pattern-redacted.tmp'
        for pattern in patterns:
            with self.subTest(marker=pattern[:12]):
                self.write(self.log, b'x' * (e.CHUNK - 2) + pattern + b'\n')
                self.write(target, b'')
                with e.regular(str(self.log)) as inp, target.open('r+b') as out:
                    e.redact(inp, out, TOKEN)
                content = target.read_bytes()
                self.assertNotIn(pattern, content)
                self.assertNotIn(b'CANARY', content)
                self.assertNotIn(b'Z' * 100, content)
                self.assertIn(b'[REDACTED]', content)
        self.assertFalse(self.server.calls)

    def test_fine_grained_pat_uses_same_explicit_transport(self):
        api = e.GitHub('github_pat_SYNTHETIC_only', e.PREFIX + SHA + '-12345-1', self.server.connect)
        captured = []
        class Connection:
            def request(self, method, path, body=None, headers=None):
                captured.append(headers['Authorization'])
            def getresponse(self):
                return Response(200, self_repo)
            def close(self):
                pass
        self_repo = self.server.repo
        api.connection_factory = lambda *_args, **_kw: Connection()
        self.assertEqual(api.request('GET', e.BASE)['id'], e.REPO_ID)
        self.assertEqual(captured, ['Bearer github_pat_SYNTHETIC_only'])


if __name__ == '__main__':
    unittest.main()
