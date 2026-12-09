#!/usr/bin/env python3
"""Offline tests only. Synthetic ZIP/receipt and HTTP peer, NOT signing or delivery evidence."""
import copy
import hashlib
import http.client
import io
import json
import plistlib
import socket
import tempfile
import unittest
import zipfile
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import cm406_private_delivery as d
from nbp_c054_result import t10_point, t10_scope

SHA = 'a' * 40
TOKEN = 'github_pat_' + 'offline_fixture'
POISON = 'https://other.invalid/signed?secret=do-not-log'
TAG = 'cm406-private-' + SHA
R = '/repos/Niubiprass/OpenMinis/releases'
RID = R + '/75'


def h(data):
    return hashlib.sha256(data).hexdigest()


def package(root):
    info = dict(CFBundleIdentifier='com.openminis.app', CFBundleExecutable='Minis',
                CFBundleShortVersionString='1.16', CFBundleVersion='160652',
                MinisBuildNumber='424', MinimumOSVersion='15.5')
    images, negatives = [], []
    with zipfile.ZipFile(root / d.IPA, 'w') as z:
        z.writestr(d.PREFIX + 'Info.plist', plistlib.dumps(info))
        for n in ('Minis', d.SHARE):
            raw = bytes.fromhex('cffaedfe') + n.encode() * 129  # fixture, not a signed executable
            z.writestr(d.PREFIX + n, raw)
            part = dict(architecture='arm64', build=[dict(platform=2, SDK='26.0.0' if n == 'Minis' else '15.5.0', minOS='15.5.0')],
                        codeDirectories=[dict(codePagesVerified=True, codePages=1)])
            images.append(dict(path=n, bytes=len(raw), sha256=h(raw), slices=[part]))
            negatives.append(dict(image=n, rejected='code page 0 rejected'))
    raw = (root / d.IPA).read_bytes()  # small synthetic data, in tests only
    receipt = dict(ipa=d.IPA, commit=SHA, sha256=h(raw), bytes=len(raw), info=info, CRC='PASS',
                   codesign_deep_strict='PASS', entitlements_exact_source=True, images=images,
                   tampered_codepages_rejected=negatives, device_tested=False)
    (root / d.RECEIPT).write_text(json.dumps(receipt))
    (root / d.SUMS).write_text(f'{h(raw)}  {d.IPA}\n')
    return receipt


class Peer:
    """In-memory peer underneath stdlib HTTP framing; no listening socket or DNS."""
    def __init__(self):
        self.calls, self.listed, self.blocks = [], [], {}
        self.release = None
        self.by_id = {}
        self.existing_tag = False
        self.filter = lambda method, path, status, obj: (status, obj)

    def connection(self, host, **kw):
        peer = self

        class Wire:
            def __init__(self):
                self.parts = []

            def sendall(self, data):
                self.parts.append(bytes(data))

            def makefile(self, mode):
                header, body = b''.join(self.parts).split(b'\r\n\r\n', 1)
                first, headers = header.split(b'\r\n', 1)
                method, path, _ = first.decode().split()
                hdr = http.client.parse_headers(io.BytesIO(headers + b'\r\n\r\n'))
                assert hdr['Host'] == host and hdr['Authorization'] == 'Bearer ' + TOKEN
                assert int(hdr.get('Content-Length', 0)) == len(body)
                peer.calls.append((host, method, path))
                try:
                    status, obj = peer.route(method, path, body)
                    status, obj = peer.filter(method, path, status, copy.deepcopy(obj))
                except TimeoutError as exc:
                    # Raise during body reading after HTTPResponse initializes fp.
                    class TimeoutBody:
                        def __init__(self, error):
                            self.header = io.BytesIO(b'HTTP/1.1 200 mock\r\nContent-Length: 1\r\n\r\n')
                            self.error = error

                        def readline(self, *args):
                            return self.header.readline(*args)

                        def read(self, *args):
                            raise self.error

                        def close(self):
                            pass

                    return TimeoutBody(exc)
                if method == 'POST' and '?name=' in path:
                    peer.blocks[path.split('=')[-1]] = list(map(len, self.parts[1:]))
                raw = json.dumps(obj).encode()
                return io.BytesIO(f'HTTP/1.1 {status} mock\r\nLocation: {POISON}\r\nContent-Length: {len(raw)}\r\n\r\n'.encode() + raw)

            def close(self):
                pass

        assert host in ('api.github.com', 'uploads.github.com')
        c = http.client.HTTPConnection(host, blocksize=kw['blocksize'])
        c.connect = lambda: setattr(c, 'sock', Wire())
        return c

    def route(self, method, path, body):
        host = self.calls[-1][0]
        if method == 'GET':
            assert host == 'api.github.com'
            if path == d.BASE:
                return 200, dict(id=1392495730, full_name='Niubiprass/OpenMinis', private=True,
                                 visibility='private', permissions={'push': True})
            if path == d.HEAD_REF:
                return 200, {'ref': 'refs/heads/ios15-160652-four-features', 'object': dict(type='commit', sha=SHA)}
            if path == d.TAG_REF + SHA:
                return (200, {}) if self.existing_tag else (404, {})
            if path.startswith(d.PAGE):
                start = 20 * (int(path.split('=')[-1]) - 1)
                rows = self.listed + ([self.release] if self.release else [])
                return 200, rows[start:start + 20]
            if path == RID:
                return 200, self.release
            if path.startswith(R + '/assets/'):
                return 200, self.by_id[int(path.rsplit('/', 1)[-1])]
        if method == 'POST' and path == R:
            assert host == 'api.github.com' and self.release is None
            data = json.loads(body)
            assert data['tag_name'] == data['name'] == TAG and data['target_commitish'] == SHA
            assert data['draft'] is True and data['prerelease'] is True and data['make_latest'] == 'false'
            self.release = dict(data, id=75, url='https://api.github.com' + RID, published_at=None,
                                upload_url=POISON, assets=[])
            return 201, self.release
        if method == 'POST' and path.startswith(RID + '/assets?name='):
            assert host == 'uploads.github.com'
            n = path.split('=')[-1]
            assert n in d.NAMES
            aid = 800 + len(self.by_id)
            row = dict(id=aid, name=n, state='uploaded', size=len(body), digest='sha256:' + h(body),
                       url=f'https://api.github.com{R}/assets/{aid}', browser_download_url=POISON)
            self.release['assets'].append(row)
            self.by_id[aid] = row
            return 201, row
        raise AssertionError('unexpected route')


class DeliveryTests(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.root = Path(td.name)
        scripts = self.root / 'scripts'
        scripts.mkdir()
        self.marker = scripts / 'app-release-validation-only.json'
        self.marker.write_text(json.dumps(dict(schema=1, mode='build-verify-only', build=424,
                                               publication_allowed=False, reason='offline fixture')))
        (scripts / 'app-release.json').write_text(json.dumps(dict(build=424, version='1.16', notes='fixture')))
        self.receipt = package(self.root)
        self.env = {d.SECRET: TOKEN, d.APPROVAL: 'static-only:' + SHA, 'CM_COMMIT': SHA,
                    'CM_TRIGGER_SOURCE': 'api', 'CM_REPO_SLUG': 'Niubiprass/OpenMinis',
                    'CM_BRANCH': 'ios15-160652-four-features', **d.APP_ENV}
        self.peer = Peer()
        for p in (patch.object(d.subprocess, 'run', return_value=SimpleNamespace(returncode=0, stdout=SHA.encode())),
                  patch.object(d, 'CHUNK', 256), patch.object(socket, 'getaddrinfo', side_effect=AssertionError('DNS')),
                  patch.object(socket.socket, 'connect', side_effect=AssertionError('network'))):
            p.start()
            self.addCleanup(p.stop)

    def invoke(self, action='upload', ok=False):
        out, err = io.StringIO(), io.StringIO()
        t10_point(self, 'invoke')
        with patch.object(http.client, 'HTTPSConnection', self.peer.connection), redirect_stdout(out), redirect_stderr(err):
            status = d.cli([action], self.root, self.env)
        text = out.getvalue() + err.getvalue()
        t10_point(self, 'token', rc=status, redirect='redirect refused' in text)
        self.assertNotIn(TOKEN, text)
        t10_point(self, 'poison')
        self.assertNotIn(POISON, text)
        t10_point(self, 'status')
        self.assertEqual(status, 0 if ok else 1, text)
        if not ok:
            t10_point(self, 'stdout')
            self.assertFalse(out.getvalue())
            t10_point(self, 'stop')
            self.assertTrue(text.startswith('STOP: '))
        return json.loads(text) if ok else text

    def posts(self):
        return [path for _, m, path in self.peer.calls if m == 'POST']

    def test_check_only_two_gets_even_without_outputs(self):
        self.env.pop(d.APPROVAL)
        for k in d.APP_ENV:
            self.env.pop(k)
        for n in d.NAMES:
            (self.root / n).unlink()
        self.assertTrue(self.invoke('check', ok=True)['private'])
        self.assertEqual(self.peer.calls, [('api.github.com', 'GET', p) for p in (d.BASE, d.HEAD_REF)])

    def test_missing_secret_never_reads_fallback_or_connects(self):
        del self.env[d.SECRET]
        self.env.update(GH_TOKEN=TOKEN, GITHUB_TOKEN=TOKEN)
        self.assertIn('missing ' + d.SECRET, self.invoke('check'))
        self.assertIn('missing ' + d.SECRET, self.invoke())
        self.env[d.SECRET] = 'not-a-fine-grained-fixture'
        self.assertIn('supported personal access token', self.invoke())
        self.assertFalse(self.peer.calls)

    def test_local_context_and_explicit_approval(self):
        for key, value in [('CM_TRIGGER_SOURCE', 'webhook'), ('CM_REPO_SLUG', 'fork/OpenMinis'),
                           ('CM_BRANCH', 'main'), ('CM_COMMIT', 'b' * 40), ('CM_TAG', 'v1'),
                           ('CM_PULL_REQUEST', 'true'), ('CI_TEST_MODE', 'none'), ('APP_MODE', 'resume'),
                           ('APP_PUBLISH_ALLOWED', '1'), ('APP_BUILD', '405'), ('APP_IPA', '/tmp/other'),
                           (d.APPROVAL, ''), (d.APPROVAL, 'static-only:' + 'b' * 40)]:
            with self.subTest(key=key), patch.dict(self.env, {key: value}):
                self.invoke()
                self.assertFalse(self.peer.calls)
        self.marker.write_text(self.marker.read_text().replace('false', 'true'))
        self.assertIn('validation-only', self.invoke('check'))
        self.marker.unlink()
        self.invoke('check')
        self.assertFalse(self.peer.calls)

    def test_live_repo_and_ref_required(self):
        for path, change in [(d.BASE, {'private': False}), (d.BASE, {'private': 'true'}),
                             (d.BASE, {'visibility': 'internal'}), (d.BASE, {'id': 4}),
                             (d.BASE, {'permissions': {'push': False}}), (d.BASE, {'permissions': {}}),
                             (d.BASE, {'full_name': 'other/OpenMinis'}), (d.HEAD_REF, {'ref': 'refs/heads/main'}),
                             (d.HEAD_REF, {'object': {'type': 'commit', 'sha': 'b' * 40}})]:
            with self.subTest(change=change):
                self.peer.filter = lambda m, p, s, o: (s, dict(o, **change) if p == path else o)
                self.invoke('check')
                self.invoke()
                self.assertFalse(self.posts())

    def test_strict_receipt(self):
        for keys, bad in [(('device_tested',), v) for v in (0, True, 'false')] + [
            (('codesign_deep_strict',), True), (('CRC',), 'FAIL'), (('entitlements_exact_source',), 1),
            (('commit',), 'c' * 40), (('bytes',), 42), (('sha256',), '0' * 64), (('ipa',), 'x.ipa'),
            (('info', 'MinisBuildNumber'), '405'), (('info', 'CFBundleVersion'), '406'),
            (('images',), []), (('images', 0, 'sha256'), '0' * 64), (('images', 0, 'slices'), []),
            (('images', 0, 'slices', 0, 'codeDirectories', 0, 'codePagesVerified'), False),
            (('tampered_codepages_rejected',), []), (('tampered_codepages_rejected', 0, 'rejected'), 'PASS')]:
            with self.subTest(keys=keys, bad=bad):
                e = copy.deepcopy(self.receipt)
                obj = e
                for k in keys[:-1]:
                    obj = obj[k]
                obj[keys[-1]] = bad
                (self.root / d.RECEIPT).write_text(json.dumps(e))
                self.invoke()
                self.assertFalse(self.posts())

    def test_wrong_sdk_or_deployment_stops_before_any_upload(self):
        for key, value in [('SDK','15.5.0'),('SDK','26.2.0'),('SDK',''),('minOS','16.0.0'),('minOS','15.6.0'),('platform',7)]:
            with self.subTest(key=key,value=value):
                e=copy.deepcopy(self.receipt);e['images'][0]['slices'][0]['build'][0][key]=value
                (self.root/d.RECEIPT).write_text(json.dumps(e))
                self.invoke();self.assertFalse(self.posts())

    def test_non_ipa_even_with_consistent_sha_and_size(self):
        forged = b'no valid zip or bundle'
        self.receipt.update(bytes=len(forged), sha256=h(forged))
        (self.root / d.IPA).write_bytes(forged)
        (self.root / d.SUMS).write_text(f'{h(forged)}  {d.IPA}\n')
        (self.root / d.RECEIPT).write_text(json.dumps(self.receipt))
        self.invoke()
        self.assertFalse(self.posts())

    def test_sums_and_symlink_and_changed_block(self):
        (self.root / d.SUMS).write_text('unused\n')
        self.assertIn('SHA256SUMS', self.invoke())
        p = self.root / d.IPA
        p.rename(self.root / 'other')
        p.symlink_to('other')
        self.invoke()
        self.assertFalse(self.posts())
        with (self.root / 'other').open('rb', buffering=0) as f:
            sealed = d.VerifiedIPA(f)
            with (self.root / 'other').open('r+b') as w:
                w.write(b'NEW')
            with self.assertRaisesRegex(d.Stop, 'changed before send'):
                next(iter(sealed))

    def test_verified_upload_chunked_readback_and_no_resume(self):
        result = self.invoke(ok=True)
        self.assertIs(result['draft'], True)
        self.assertIs(result['device_tested'], False)
        self.assertEqual((result['commit'], result['tag_name']), (SHA, TAG))
        self.assertEqual(set(result['assets']), set(d.NAMES))
        self.assertEqual(self.posts(), [R] + [RID + '/assets?name=' + n for n in d.NAMES])
        for n, asset in result['assets'].items():
            raw = (self.root / n).read_bytes()
            self.assertEqual((asset['sha256'], asset['bytes']), (h(raw), len(raw)))
            self.assertIn(('api.github.com', 'GET', R + '/assets/' + str(asset['id'])), self.peer.calls)
        chunks = self.peer.blocks[d.IPA]
        self.assertGreater(len(chunks), 1)
        self.assertLessEqual(max(chunks), d.CHUNK)
        self.peer.calls.clear()
        self.assertIn('release exists', self.invoke())
        self.assertFalse(self.posts())

    def test_existing_tag_or_draft_on_second_page(self):
        self.peer.existing_tag = True
        self.assertIn('tag already exists', self.invoke())
        self.peer.existing_tag = False
        self.peer.listed = [dict(id=i, name=None, tag_name='old') for i in range(20)]
        self.peer.listed.append(dict(id=76, name=None, tag_name=TAG, draft=True))
        self.assertIn('release exists', self.invoke())
        self.assertIn(('api.github.com', 'GET', d.PAGE + '2'), self.peer.calls)
        self.assertFalse(self.posts())

    def test_redirect_failure_timeout_never_repeat_or_follow(self):
        for number, (path, code) in enumerate([(d.BASE, 401), (d.BASE, 403), (d.BASE, 302), (R, 307), (R, 422),
                           (RID + '/assets?name=' + d.IPA, 308), (RID + '/assets?name=' + d.IPA, 502),
                           (RID + '/assets?name=' + d.IPA, None)], 1):
            with self.subTest(path=path, code=code), t10_scope(self, number):
                self.peer = Peer()

                def fail(m, p, status, obj):
                    if p == path:
                        if code is None:
                            raise TimeoutError(POISON + TOKEN)
                        return code, {'message': POISON + TOKEN}
                    return status, obj

                self.peer.filter = fail
                try:
                    text = self.invoke()
                    if code in (302, 307, 308):
                        t10_point(self, 'redirect')
                        self.assertIn('redirect refused', text)
                    calls = [p for _, _, p in self.peer.calls]
                    t10_point(self, 'count')
                    self.assertEqual(calls.count(path), 1)
                    t10_point(self, 'last')
                    self.assertEqual(calls[-1], path)
                finally:
                    if getattr(self, '_nbp_c054_record', None) is not None:
                        t10_point(self, n=len(self.peer.calls),
                                  m=sum(p == path for _, _, p in self.peer.calls),
                                  last=bool(self.peer.calls and self.peer.calls[-1][2] == path))

    def test_release_must_remain_same_unpublished_draft(self):
        for path, update in [(R, dict(draft=False)), (RID, dict(published_at='today')),
                             (RID, dict(target_commitish='main')), (RID, dict(id=74)),
                             (RID, dict(tag_name='beta-latest')), (RID, dict(url=POISON))]:
            with self.subTest(path=path, update=update):
                self.peer = Peer()
                self.peer.filter = lambda m, p, s, o: (s, dict(o, **update) if p == path else o)
                self.invoke()
                self.assertEqual(self.posts(), [R])

    def test_private_changes_mid_upload(self):
        def flip(m, p, s, o):
            if p == d.BASE and len(self.peer.by_id) == 1:
                o.update(private=False, visibility='public')
            return s, o
        self.peer.filter = flip
        self.assertIn('not private', self.invoke())
        self.assertEqual(self.posts(), [R, RID + '/assets?name=' + d.IPA])

    def test_independent_digest_and_metadata_required(self):
        for change in (dict(digest=None), dict(digest='sha256:' + 'f' * 64), dict(size=1),
                       dict(id=123), dict(state='open'), dict(name='different.ipa')):
            with self.subTest(change=change):
                self.peer = Peer()
                path = R + '/assets/800'
                self.peer.filter = lambda m, p, s, o: (s, dict(o, **change) if p == path else o)
                self.invoke()
                self.assertEqual(self.peer.calls[-1][2], path)
                self.assertEqual(self.posts(), [R, RID + '/assets?name=' + d.IPA])

    def test_final_inventory_and_privacy_not_assumed(self):
        for path in (RID, d.BASE, d.HEAD_REF):
            with self.subTest(path=path):
                self.peer = Peer()

                def corrupt(m, p, s, o):
                    if p == path and len(self.peer.by_id) == 3:
                        if p == RID:
                            o['assets'].pop()
                        elif p == d.BASE:
                            o['private'] = False
                        else:
                            o['object']['sha'] = 'b' * 40
                    return s, o

                self.peer.filter = corrupt
                self.invoke()
                self.assertEqual(len(self.posts()), 4)

    def test_transport_has_no_other_write_or_url_route(self):
        api = d.GitHub(TOKEN)
        with patch.object(http.client, 'HTTPSConnection') as net:
            for method, path in [('PATCH', RID), ('DELETE', RID), ('POST', d.BASE + '/git/refs'),
                                 ('GET', POISON), ('GET', '//other.invalid'), ('POST', RID + '/assets?name=latest.json')]:
                with self.assertRaisesRegex(d.Stop, 'blocked'):
                    api.request(method, path)
            net.assert_not_called()


if __name__ == '__main__':
    from nbp_c054_result import private_runner
    unittest.main(testRunner=private_runner(DeliveryTests))
