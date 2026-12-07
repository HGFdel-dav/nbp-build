#!/usr/bin/env python3
"""Manual CM406 only. Run from the checkout root: check | upload. Python stdlib.

check: manual CM_TRIGGER_SOURCE=api, CM_REPO_SLUG, CM_BRANCH, CM_COMMIT and
OPENMINIS_PRIVATE_ARTIFACT_TOKEN; no writes.
upload also requires the original APP_MODE/APP_BUILD/APP_IPA/APP_PUBLISH_ALLOWED
and OPENMINIS_PRIVATE_DELIVERY_APPROVAL=static-only:<40-char commit>, supplied
by an authorized operator, NOT derived as a default by the build. Use a single
serialized uploader; do not change visibility or publish/edit drafts during it.
No .netrc, gh, token fallback, arbitrary endpoint, redirect, retry or cleanup.
"""
import hashlib
import http.client
import json
import os
import plistlib
import re
import stat
import subprocess
import sys
import zipfile
from collections import Counter
from contextlib import contextmanager
from pathlib import Path

REPO = 'Niubiprass/OpenMinis'
REPO_ID = 1392495730
BRANCH = 'ios15-160652-four-features'
API = 'api.github.com'
UPLOADS = 'uploads.github.com'
BASE = '/repos/' + REPO
RELEASES = BASE + '/releases'
SECRET = 'OPENMINIS_PRIVATE_ARTIFACT_TOKEN'
APPROVAL = 'OPENMINIS_PRIVATE_DELIVERY_APPROVAL'
IPA = 'Minis-1.16-build418-iOS15.5.ipa'
SUMS = 'SHA256SUMS'
RECEIPT = 'ipa-verification.json'
NAMES = (IPA, SUMS, RECEIPT)
APP_ENV = dict(APP_MODE='build', APP_BUILD='418', APP_IPA=IPA, APP_PUBLISH_ALLOWED='0')
CHUNK = 256 * 1024
JSON_LIMIT = 8 * 1024 * 1024


class Stop(Exception):
    """Only fixed messages, never a remote body, URL, path, header or credential."""


def need(condition, message):
    if not condition:
        raise Stop(message)


def integer(n):
    return type(n) is int and n > 0


def matches(pattern, text):
    return isinstance(text, str) and re.fullmatch(pattern, text) is not None


def supported_personal_access_token(token):
    # Syntax safety only, NOT proof of grants. GitHub authenticates the one
    # explicitly supplied PAT; private_head still checks repository/role/ref.
    # Classic and fine-grained PATs share the same Bearer transport. Never trim
    # whitespace, read fallback credentials, or infer permission from a prefix.
    return (isinstance(token, str) and 0 < len(token) <= 4096
            and matches(r'(?:github_pat_[A-Za-z0-9_]+|ghp_[A-Za-z0-9]+)', token))


def decode(raw):
    def unique(pairs):
        obj = dict(pairs)
        need(len(obj) == len(pairs), 'duplicate JSON key')
        return obj
    try:
        return json.loads(raw.decode('utf-8'), object_pairs_hook=unique,
                          parse_constant=lambda _: invalid_json())
    except (ValueError, UnicodeError, RecursionError):
        raise Stop('invalid JSON') from None


def invalid_json():
    raise Stop('invalid JSON number')


def head(root):
    # Local object database only; no fetch, remote inspection or inherited secrets.
    p = subprocess.run(['git', 'rev-parse', '--verify', 'HEAD^{commit}'], cwd=root,
                       env={'PATH': os.defpath, 'LC_ALL': 'C', 'GIT_NO_LAZY_FETCH': '1',
                            'GIT_ALLOW_PROTOCOL': '', 'GIT_CONFIG_NOSYSTEM': '1',
                            'GIT_CONFIG_GLOBAL': os.devnull, 'GIT_TERMINAL_PROMPT': '0'},
                       stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                       stderr=subprocess.DEVNULL, timeout=10)
    need(p.returncode == 0, 'cannot resolve local Git HEAD')
    return p.stdout.decode('ascii').strip()


@contextmanager
def regular(path):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        raise Stop('missing or unsafe input: ' + path.name) from None  # caller-pinned basename
    with os.fdopen(fd, 'rb') as f:
        need(stat.S_ISREG(os.fstat(fd).st_mode), 'not a regular input file')
        yield f


def small(path, limit):
    with regular(path) as f:
        data = f.read(limit + 1)
    need(0 < len(data) <= limit, 'metadata missing or too large')
    return data


def context(root, env, uploading):
    if env.get('NBP_CONTEXT_FILE'):
        from nbp_ci_context import load
        selected=load(root,env)
        sha=selected['source']['commit']
        need(sha==head(root),'private source HEAD changed')
        need(env.get(APPROVAL)==selected['delivery_approval'],'private delivery approval differs')
    else:
        need(env.get('CM_TRIGGER_SOURCE') == 'api' and env.get('CM_REPO_SLUG', '').lower() == REPO.lower(),
             'not the manual workflow for this repository')
        need(env.get('CM_BRANCH') == BRANCH and not env.get('CM_TAG'), 'wrong CM branch or tag')
        # CM_PULL_REQUEST can be "false" or unset for non-PR builds.
        need(env.get('CM_PULL_REQUEST', 'false').lower() == 'false' and not env.get('CM_PULL_REQUEST_NUMBER'),
             'pull requests are not delivery builds')
        sha = env.get('CM_COMMIT')
        need(matches('[a-f0-9]{40}', sha) and sha == head(root), 'CM_COMMIT differs from HEAD')
    need(env.get('CI_TEST_MODE', 'smart') in ('smart', 'full'), 'invalid CI_TEST_MODE')
    mode = decode(small(root / 'scripts/app-release-validation-only.json', 65536))
    cfg = decode(small(root / 'scripts/app-release.json', 65536))
    need(isinstance(mode, dict) and set(mode) == {'schema', 'mode', 'build', 'publication_allowed', 'reason'}
         and isinstance(mode['reason'], str) and mode['reason'] and type(mode['schema']) is int and mode['schema'] == 1
         and mode['mode'] == 'build-verify-only' and mode['publication_allowed'] is False
         and type(mode['build']) is int and mode['build'] == 418, 'not validation-only 418')
    need(isinstance(cfg, dict) and set(cfg) == {'version', 'build', 'notes'} and type(cfg['build']) is int
         and cfg['build'] == 418 and cfg['version'] == '1.16' and isinstance(cfg['notes'], str)
         and 0 < len(cfg['notes'].encode()) <= 32768, 'wrong configured build/version')
    for key, expected in APP_ENV.items():
        need((not uploading and key not in env) or env.get(key) == expected, 'wrong/missing ' + key)
    if uploading:
        need(env.get(APPROVAL) == 'static-only:' + sha, 'missing explicit static-only commit approval')
    return sha


class VerifiedIPA:
    """Keep the fd open. Check each block BEFORE sending, even after a local edit."""
    def __init__(self, f):
        self.file = f
        self.size = os.fstat(f.fileno()).st_size
        need(0 < self.size < 2**31, 'invalid IPA size for GitHub asset')
        self.blocks = []
        total = 0
        digest = hashlib.sha256()
        while total < self.size:
            block = f.read(min(CHUNK, self.size - total))
            need(block, 'IPA truncated')
            digest.update(block)
            self.blocks.append(hashlib.sha256(block).digest())
            total += len(block)
        need(not f.read(1), 'IPA grew during verification')
        self.sha = digest.hexdigest()

    def __iter__(self):
        self.file.seek(0)
        for i, expected in enumerate(self.blocks):
            block = self.file.read(CHUNK)
            need(hashlib.sha256(block).digest() == expected, 'IPA changed before send')
            if i + 1 == len(self.blocks):
                need(not self.file.read(1), 'IPA grew before send')
            yield block


PREFIX = 'Payload/Minis.app/'
SHARE = 'PlugIns/MinisShare.appex/MinisShare'
MACH = {bytes.fromhex(h) for h in ('cffaedfe', 'cafebabe', 'cafebabf')}


class ZipInput:
    """Bound zipfile's metadata reads too (e.g. a bogus central directory size)."""
    def __init__(self, f, size):
        self.file, self.size = f, size
        self.seek, self.tell, self.seekable = f.seek, f.tell, f.seekable

    def read(self, n=-1):
        remaining = max(0, self.size - self.tell())
        n = remaining if n < 0 else min(n, remaining)
        need(n <= 32 * 1024**2, 'oversized ZIP metadata read')
        return self.file.read(n)


def verify_package(f, e, commit, ipa):
    need(e['ipa'] == IPA and e['commit'] == commit, 'receipt IPA/commit mismatch')
    need(integer(e['bytes']) and e['bytes'] == ipa.size and e['sha256'] == ipa.sha,
         'receipt IPA size/SHA mismatch')
    need(e['device_tested'] is False and e['CRC'] == e['codesign_deep_strict'] == 'PASS'
         and e['entitlements_exact_source'] is True, 'missing static-only native verification')
    info = e['info']
    need(info['CFBundleIdentifier'] == 'com.openminis.app' and info['CFBundleExecutable'] == 'Minis'
         and info['CFBundleShortVersionString'] == '1.16' and str(info['CFBundleVersion']) == '160652'
         and str(info['MinisBuildNumber']) == '418' and info['MinimumOSVersion'] == '15.5',
         'receipt bundle/version mismatch')
    need(isinstance(e['images'], list), 'invalid Mach-O evidence')
    images = {im['path']: im for im in e['images']}
    need(len(images) == len(e['images']) and {'Minis', SHARE} <= images.keys(),
         'missing/duplicate main or Share image evidence')
    covered = Counter()
    for name, im in images.items():
        need(isinstance(im['slices'], list) and im['slices'], 'missing Mach-O slices')
        for part in im['slices']:
            need(part['architecture'] in ('arm64', 'arm64e') and part['build']
                 and all(b['platform'] == 2 and (name != 'Minis' or (b['SDK'] == '26.0.0' and b['minOS'] == '15.5.0'))
                         for b in part['build']), 'wrong image platform/SDK')
            need(part['codeDirectories'] and all(cd['codePagesVerified'] is True and integer(cd['codePages'])
                 for cd in part['codeDirectories']), 'code pages not verified')
            covered[name] += 1
    negatives = e['tampered_codepages_rejected']
    need(isinstance(negatives, list) and Counter(n['image'] for n in negatives) == covered
         and all(matches(r'code page [0-9]+ rejected', n['rejected']) for n in negatives),
         'tampered code page evidence missing')

    # The native verifier ran on macOS. Here independently bind its plist and
    # image inventory to ZIP members, without extracting or loading the IPA.
    with zipfile.ZipFile(ZipInput(f, ipa.size)) as z:
        entries = z.infolist()
        seen = set()
        need(len(entries) <= 200000 and sum(i.file_size for i in entries) <= 8 * 1024**3, 'oversized expanded IPA')
        for i in entries:
            path = i.filename.rstrip('/')
            need(path not in seen and path.split('/')[0] == 'Payload' and '\\' not in path
                 and not {'', '.', '..'}.intersection(path.split('/')), 'unsafe/duplicate IPA member')
            seen.add(path)
        plist = z.getinfo(PREFIX + 'Info.plist')
        need(0 < plist.file_size <= 1024 * 1024, 'invalid packaged Info.plist size')
        actual = plistlib.loads(z.read(plist))
        need(all(info[k] == actual.get(k) for k in ('CFBundleIdentifier', 'CFBundleExecutable',
                 'CFBundleShortVersionString', 'CFBundleVersion', 'MinisBuildNumber', 'MinimumOSVersion')),
             'packaged Info.plist differs from receipt')
        found = set()
        for i in entries:
            if i.is_dir() or not i.filename.startswith(PREFIX):
                continue
            with z.open(i) as member:
                magic = member.read(4)
                if magic not in MACH:
                    continue
                name = i.filename[len(PREFIX):]
                im = images.get(name)
                need(im and integer(im['bytes']) and im['bytes'] == i.file_size, 'unverified image size/path')
                h = hashlib.sha256(magic)
                while block := member.read(CHUNK):
                    h.update(block)
                need(h.hexdigest() == im['sha256'], 'packaged image SHA mismatch')
                found.add(name)
        need(found == set(images), 'receipt image absent from package')


def assets(root, f, commit):
    sums = small(root / SUMS, 512)
    raw = small(root / RECEIPT, JSON_LIMIT)
    ipa = VerifiedIPA(f)
    need(sums == f'{ipa.sha}  {IPA}\n'.encode(), 'SHA256SUMS differs from packaged bytes')
    verify_package(f, decode(raw), commit, ipa)
    result = {n: (b, len(b), hashlib.sha256(b).hexdigest()) for n, b in ((SUMS, sums), (RECEIPT, raw))}
    result[IPA] = (ipa, ipa.size, ipa.sha)
    return result


TAG_PREFIX = 'cm406-private-'
HEAD_REF = BASE + '/git/ref/heads/' + BRANCH
TAG_REF = BASE + '/git/ref/tags/' + TAG_PREFIX
PAGE = RELEASES + '?per_page=20&page='
ABSENT = object()


class GitHub:
    """Small non-redirecting HTTP transport. Never interpret a returned URL."""
    def __init__(self, token):
        need(token, 'missing ' + SECRET)
        need(supported_personal_access_token(token), 'expected explicit supported personal access token')
        self.token = token

    def request(self, method, path, body=None, length=None, mime=None):
        # No arbitrary path even on an allowed host. The only optional 404 is
        # for our proposed *new* tag; not a substitute for listing drafts.
        tag_ref = matches(re.escape(TAG_REF) + '[0-9a-f]{40}', path)
        page = matches(re.escape(PAGE) + '[1-9][0-9]{0,2}', path)
        item = matches(re.escape(RELEASES) + r'/(assets/)?[1-9][0-9]*', path)
        asset_post = matches(re.escape(RELEASES) + r'/[1-9][0-9]*/assets\?name=('
                             + '|'.join(map(re.escape, NAMES)) + ')', path)
        need((method == 'GET' and (path in (BASE, HEAD_REF) or page or item or tag_ref))
             or (method == 'POST' and (path == RELEASES or asset_post)), 'blocked GitHub route')
        host = UPLOADS if asset_post else API
        conn = http.client.HTTPSConnection(host, timeout=90, blocksize=CHUNK)
        headers = {'Authorization': 'Bearer ' + self.token, 'User-Agent': 'OpenMinis-private-406',
                   'Accept': 'application/vnd.github+json', 'X-GitHub-Api-Version': '2022-11-28'}
        if method == 'POST':
            headers.update({'Content-Length': str(length), 'Content-Type': mime})
        try:
            conn.request(method, path, body=body, headers=headers)
            r = conn.getresponse()
            if 300 <= r.status < 400:
                raise Stop('GitHub redirect refused')  # never access Location
            if tag_ref and r.status == 404:
                return ABSENT
            need(r.status == (201 if method == 'POST' else 200), f'GitHub {method} HTTP {r.status}')
            raw = r.read(JSON_LIMIT + 1)
            need(len(raw) <= JSON_LIMIT, 'oversized GitHub response')
            return decode(raw)
        finally:
            conn.close()


def private_head(api, sha):
    repo = api.request('GET', BASE)
    need(type(repo['id']) is int and repo['id'] == REPO_ID and repo['full_name'] == REPO,
         'unexpected GitHub repository identity')
    need(repo['private'] is True and repo['visibility'] == 'private', 'repository is not private')
    # A necessary repository role for seeing drafts, not proof of the PAT's grants.
    need(repo.get('permissions', {}).get('push') is True, 'cannot confirm write-role draft visibility')
    ref = api.request('GET', HEAD_REF)
    need(ref['ref'] == 'refs/heads/' + BRANCH and ref['object']['type'] == 'commit'
         and ref['object']['sha'] == sha, 'remote branch head differs')


def unique_tag(api, sha, own_id=None):
    tag = TAG_PREFIX + sha
    need(api.request('GET', TAG_REF + sha) is ABSENT, 'Git tag already exists')
    # Authenticated listing includes drafts. Never follow a Link header. With a
    # deterministic name rerunning even an incomplete delivery will not resume it.
    found = 0
    for page in range(1, 501):
        rows = api.request('GET', PAGE + str(page))
        need(isinstance(rows, list) and len(rows) <= 20, 'invalid release listing')
        for row in rows:
            if row['tag_name'] == tag or row['name'] == tag:
                need(own_id is not None and row['id'] == own_id, 'release exists; no overwrite/resume')
                found += 1
        if len(rows) < 20:
            need(found == int(own_id is not None), 'cannot confirm unique draft')
            return
    raise Stop('cannot prove release name unused')


def asset_id(obj, name, file, digest_required=True):
    _, size, sha = file
    aid = obj['id']
    need(integer(aid) and obj['url'] == f'https://{API}{RELEASES}/assets/{aid}', 'wrong asset identity')
    need(obj['name'] == name and obj['state'] == 'uploaded' and integer(obj['size']) and obj['size'] == size,
         'wrong uploaded asset name/state/size')
    if digest_required or obj.get('digest') is not None:
        need(obj.get('digest') == 'sha256:' + sha, 'GitHub SHA-256 missing or different')
    return aid


def draft(obj, rid, sha, sent, files):
    tag = TAG_PREFIX + sha
    need(integer(rid) and integer(obj['id']) and obj['id'] == rid
         and obj['url'] == f'https://{API}{RELEASES}/{rid}', 'wrong release identity')
    need(obj['draft'] is True and obj['prerelease'] is True and obj['published_at'] is None
         and obj['name'] == obj['tag_name'] == tag and obj['target_commitish'] == sha, 'not our private-test draft')
    rows = obj['assets']
    need(isinstance(rows, list) and len(rows) == len(sent), 'unexpected draft assets')
    observed = {}
    for row in rows:
        n = row['name']
        need(n in sent and n not in observed, 'foreign/duplicate draft asset')
        observed[n] = asset_id(row, n, files[n])
    need(observed == sent, 'draft asset IDs changed')


def deliver(api, sha, files):
    unique_tag(api, sha)
    private_head(api, sha)
    tag = TAG_PREFIX + sha
    payload = json.dumps({'tag_name': tag, 'name': tag, 'target_commitish': sha,
                          'draft': True, 'prerelease': True, 'make_latest': 'false',
                          'generate_release_notes': False, 'body': '406 private static test only. Not device-tested.'}).encode()
    obj = api.request('POST', RELEASES, payload, len(payload), 'application/json')
    rid = obj['id']
    sent = {}
    draft(obj, rid, sha, sent, files)
    release = f'{RELEASES}/{rid}'
    for n in NAMES:
        private_head(api, sha)
        draft(api.request('GET', release), rid, sha, sent, files)
        body, size, _ = files[n]
        mime = {IPA: 'application/octet-stream', SUMS: 'text/plain', RECEIPT: 'application/json'}[n]
        row = api.request('POST', release + '/assets?name=' + n, body, size, mime)
        aid = asset_id(row, n, files[n], digest_required=False)
        readback = api.request('GET', RELEASES + '/assets/' + str(aid))
        need(aid not in sent.values() and asset_id(readback, n, files[n]) == aid, 'asset readback ID differs')
        sent[n] = aid
    unique_tag(api, sha, rid)
    draft(api.request('GET', release), rid, sha, sent, files)
    private_head(api, sha)
    return {'release_id': rid, 'tag_name': tag, 'draft': True, 'device_tested': False,
            'assets': {n: {'id': sent[n], 'bytes': files[n][1], 'sha256': files[n][2]} for n in NAMES}}


def cli(args, root, env):
    if args not in (['check'], ['upload']):
        print('usage: cm406_private_delivery.py check | upload', file=sys.stderr)
        return 2
    uploading = args == ['upload']
    try:
        api = GitHub(env.get(SECRET))  # fail before even reading build metadata
        sha = context(root, env, uploading)
        private_head(api, sha)
        result = dict(repository=REPO, repository_id=REPO_ID, private=True, commit=sha,
                      branch=BRANCH, mode='build-verify-only', operation=args[0])
        if uploading:
            with regular(root / IPA) as f:
                result.update(deliver(api, sha, assets(root, f, sha)))
        print(json.dumps(result, sort_keys=True))
        return 0
    except Stop as exc:
        message = str(exc)
    except (OSError, http.client.HTTPException, subprocess.SubprocessError):
        message = 'file, HTTPS or local Git operation failed'
    except Exception:  # parser errors can contain URLs, secret-like strings or local paths
        message = 'invalid package, receipt or GitHub response'
    print('STOP: ' + message + ('; no retry. Inspect any partial draft manually.' if uploading else ''), file=sys.stderr)
    return 1


if __name__ == '__main__':
    sys.exit(cli(sys.argv[1:], Path.cwd(), os.environ))
