#!/usr/bin/env python3
"""427 only: local operator grant -> checked bytes -> original publication transaction.
No build, decryption, install, ref write or secret discovery. All real HTTP is fixed
GitHub API with redirects disabled; optional signed release CDN requests omit auth.
The CLI has no defaults for provenance or authorization and never creates a grant.
"""
from pathlib import Path
import argparse
import ast
import datetime as dt
import hashlib
import json
import math
import os
import plistlib
import re
import shutil
import struct
import subprocess
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile
import app_release as p

ROOT = p.ROOT
ACTION = 'publish-verified-app427'
PUBLIC = 'HGFdel-dav/nbp-build'
PUBLIC_ID = 1485508175
PRIVATE_ID = 1392495730
RELEASE_ID = 455434806
OPERATOR = 'Niubiprass'
WORKFLOW = '.github/workflows/openminis-app.yml'
BASE = '46c1180a5f6aa7b0a8ecc6a440794bd26251b367'
PRIVATE_HEAD_OBSERVED = '941f3293fbe0b7d6e1c5aab7a63f3aa7d59e75f4'  # evidence only, never a publish precondition
OLD_MANIFEST = (826174137, 325, '178e49b57115a7ef830a1e8a1c20c346f67b95a43f9cb8f68776dd5fd024a9b1')
OLD_IPA = (826173680, 90740532, '75654a9292653c163b5591e953891270bd74847d2bf6088400e8bd27a76ad507')
INPUTS = 'scripts/app-build-inputs-427.json'
PARSER = 'scripts/ci_verify_lyrics_ipa.py'
GRANT_KEYS = {'schema', 'action', 'operator', 'build', 'source_commit', 'source_tree',
              'workflow_id', 'run_id', 'run_attempt', 'artifacts', 'ipa_sha256',
              'ipa_size', 'receipt_sha256', 'inputs_sha256', 'config_sha256',
              'parser_sha256', 'authorization'}


def digest(raw):
    return hashlib.sha256(raw).hexdigest()


def exact_keys(value, keys, reason):
    p.need(isinstance(value, dict) and set(value) == set(keys), reason)


def integer(value):
    return type(value) is int and 0 < value < 2**53


def hash_value(value, size=64):
    return isinstance(value, str) and re.fullmatch('[a-f0-9]{%d}' % size, value) is not None and len(set(value)) > 1


def confirmation(g):
    """Reviewed grant fingerprint, NOT permission to generate/accept a grant."""
    raw = {k: v for k, v in g.items() if k != 'authorization'}
    return 'PUBLISH_VERIFIED_APP427_TO_ORIGINAL_PRIVATE_CHANNEL_' + digest(
        json.dumps(raw, sort_keys=True, separators=(',', ':')).encode())


def context(env, grant):
    exact_keys(grant, GRANT_KEYS, '427 grant fields missing/unknown')
    p.need(grant['schema'] == 1 and grant['action'] == ACTION and grant['operator'] == OPERATOR
           and type(grant['build']) is int and grant['build'] == 427, '427 exact local operator grant required')
    p.need(not env.get('GITHUB_ACTIONS') and not env.get('GITHUB_WORKFLOW_REF'), 'local operator only; do not impersonate CI')
    p.need(env.get('APP427_OPERATOR') == OPERATOR, 'independent local operator required')
    for key in ('source_commit', 'source_tree'):
        p.need(hash_value(grant[key], 40), '427 exact source identity missing')
    p.need(grant['source_commit'] != BASE, 'dirty 426 baseline is not final 427 source')
    for key in ('workflow_id', 'run_id', 'run_attempt', 'ipa_size'):
        p.need(integer(grant[key]), '427 real positive IDs/size required')
    for key in ('ipa_sha256', 'receipt_sha256', 'inputs_sha256', 'config_sha256', 'parser_sha256'):
        p.need(hash_value(grant[key]), '427 exact digest required')
    artifacts = grant['artifacts']
    p.need(isinstance(artifacts, list) and len(artifacts) == 2, 'exactly two artifacts required')
    p.need({a.get('role') for a in artifacts if isinstance(a, dict)} == {'delivery', 'evidence'}, 'artifact roles')
    for a in artifacts:
        exact_keys(a, {'role', 'id', 'name', 'sha256', 'size'}, 'artifact grant fields')
        expected = 'OpenMinis-private-' + grant['source_commit'] if a['role'] == 'delivery' else 'Minis-v64r-build-evidence'
        p.need(integer(a['id']) and integer(a['size']) and a['name'] == expected and hash_value(a['sha256']), 'exact artifact identity required')
    p.need(len({a['id'] for a in artifacts}) == 2, 'artifact IDs must differ')
    p.need(grant['authorization'] == confirmation(grant)
           and env.get('APP427_OPERATOR_AUTHORIZATION') == grant['authorization'], 'separate exact 427 authorization required')


def git(*args):
    r = subprocess.run(['git', '-c', 'core.hooksPath=' + os.devnull, '-c', 'core.fsmonitor=false',
                        *args], cwd=ROOT, capture_output=True)
    p.need(r.returncode == 0, 'local committed source inspection failed')
    return r.stdout


def source_gate(g):
    p.need(git('rev-parse', 'HEAD').decode().strip() == g['source_commit'], 'final source HEAD mismatch')
    p.need(git('rev-parse', 'HEAD^{tree}').decode().strip() == g['source_tree'], 'source tree mismatch')
    p.need(not git('status', '--porcelain', '--untracked-files=all', '--ignore-submodules=none'), 'source must be clean including inputs; dirty candidate is not publishable')
    c = p.config(ROOT / 'scripts/app-release.json')
    marker = json.loads((ROOT / 'scripts/app-release-validation-only.json').read_bytes())
    p.need(c['build'] == marker.get('build') == 427 and marker.get('mode') == 'build-verify-only'
           and marker.get('publication_allowed') is False, '427 build-only marker must remain')
    for path, key in ((INPUTS, 'inputs_sha256'), ('scripts/app-release.json', 'config_sha256'), (PARSER, 'parser_sha256')):
        p.need(p.sha(ROOT / path) == g[key], 'current verification input digest mismatch')
    m = json.loads((ROOT / INPUTS).read_bytes())
    exact_keys(m, {'schema', 'build', 'parent', 'excluded_manifest_path', 'files'}, 'input declaration schema')
    p.need(m['schema'] == 1 and m['build'] == 427 and m['excluded_manifest_path'] == INPUTS
           and hash_value(m['parent'], 40), '427 reviewed parent/input declaration')
    p.need(BASE in git('rev-list', g['source_commit']).decode().split(), 'reviewed 46c baseline is not an ancestor')
    p.need(git('rev-list', '--parents', '-n', '1', 'HEAD').decode().split() == [g['source_commit'], m['parent']], '427 declared direct parent mismatch')
    entries = {}
    for row in git('ls-tree', '-r', '-z', 'HEAD').split(b'\0'):
        if not row:
            continue
        meta, name = row.split(b'\t', 1)
        mode, kind, oid = meta.decode().split()
        p.need(mode in ('100644', '100755', '160000'), 'unsafe source entry')
        entries[name.decode()] = {'mode': mode, 'kind': kind, 'git_blob': oid}
    p.need(INPUTS in entries, 'latest validation inputs must be committed')
    entries.pop(INPUTS)
    p.need(entries == m['files'], 'latest validation inputs do not cover exact source tree')
    return c


def timestamp(value):
    p.need(isinstance(value, str) and value.endswith('Z'), 'API timestamp required')
    return dt.datetime.fromisoformat(value[:-1] + '+00:00')


def provenance(http, g):
    repo = http.json('')
    p.need(repo.get('id') == PUBLIC_ID and repo.get('full_name') == PUBLIC and repo.get('private') is False, 'source public repository mismatch')
    p.need(http.json('git/ref/heads/main').get('object', {}).get('sha') == g['source_commit'], 'source main changed')
    workflow = http.json(f'actions/workflows/{g["workflow_id"]}')
    p.need(workflow.get('id') == g['workflow_id'] and workflow.get('path') == WORKFLOW
           and workflow.get('state') == 'active', 'source workflow identity')
    runs = [http.json(f'actions/runs/{g["run_id"]}'),
            http.json(f'actions/runs/{g["run_id"]}/attempts/{g["run_attempt"]}')]
    for r in runs:
        p.need(r.get('id') == g['run_id'] and r.get('run_attempt') == g['run_attempt']
               and r.get('workflow_id') == g['workflow_id'] and r.get('path') == WORKFLOW
               and r.get('event') == 'workflow_dispatch' and r.get('head_branch') == 'main'
               and r.get('head_sha') == g['source_commit'] and r.get('status') == 'completed'
               and r.get('conclusion') == 'success' and r.get('repository', {}).get('id') == PUBLIC_ID
               and r.get('head_repository', {}).get('id') == PUBLIC_ID, 'fresh successful source run/attempt mismatch')
    start, end = timestamp(runs[1]['run_started_at']), timestamp(runs[1]['updated_at'])
    p.need(start <= end, 'invalid run time window')
    listing = http.json(f'actions/runs/{g["run_id"]}/artifacts?per_page=100')
    rows = listing.get('artifacts', [])
    p.need(listing.get('total_count') == len(rows) and len(rows) <= 100, 'artifact listing incomplete')
    for a in g['artifacts']:
        actual = http.json(f'actions/artifacts/{a["id"]}')
        p.need([x for x in rows if x.get('id') == a['id']] == [actual], 'artifact not in source run')
        w = actual.get('workflow_run', {})
        p.need(actual.get('id') == a['id'] and actual.get('name') == a['name'] and actual.get('expired') is False
               and actual.get('size_in_bytes') == a['size'] and actual.get('digest') == 'sha256:' + a['sha256']
               and w.get('id') == g['run_id'] and w.get('repository_id') == PUBLIC_ID
               and w.get('head_repository_id') == PUBLIC_ID and w.get('head_sha') == g['source_commit']
               and w.get('head_branch') == 'main'
               and start <= timestamp(actual['created_at']) <= timestamp(actual['updated_at']) <= end,
               'artifact identity/digest/size/attempt window mismatch')


def checked_zip(path, limit):
    p.need(not Path(path).is_symlink() and Path(path).is_file(), 'unsafe archive input')
    z = zipfile.ZipFile(path)
    try:
        rows = z.infolist()
        names = z.namelist()
        p.need(len(names) == len(set(names)) and len(names) <= 20000, 'duplicate/excess ZIP entries')
        p.need(all(not n.startswith('/') and '\\' not in n and '..' not in n.split('/') for n in names), 'unsafe ZIP path')
        p.need(sum(i.file_size for i in rows) <= limit and all(not i.flag_bits & 1 for i in rows), 'ZIP expansion/encryption refused')
        p.need(all((i.external_attr >> 16) & 0o170000 != 0o120000 for i in rows), 'ZIP symlink refused')
        p.need(z.testzip() is None, 'ZIP CRC failed')
        return z
    except BaseException:
        z.close()
        raise


def code_parser(g):
    """Extract ONLY the two pure functions from the reviewed CI parser, no import
    of its top-level codesign/xcrun/IPA execution. Hash is bound by the grant and
    the committed input declaration; local files must match that exact tree.
    """
    raw = (ROOT / PARSER).read_bytes()
    p.need(digest(raw) == g['parser_sha256'], 'actual code-page parser changed')
    tree = ast.parse(raw)
    functions = [n for n in tree.body if isinstance(n, ast.FunctionDef) and n.name in ('pages', 'slices')]
    p.need([n.name for n in functions] == ['pages', 'slices'], 'CI pure parser structure changed')
    ns = {'need': p.need, 'struct': struct, 'math': math, 'hashlib': hashlib,
          'version': lambda v: '.'.join(str(x) for x in (v >> 16, (v >> 8) & 255, v & 255))}
    exec(compile(ast.Module(body=functions, type_ignores=[]), PARSER, 'exec'), ns)
    return ns['pages'], ns['slices']


def actual_ipa(ipa, evidence, g):
    pages, slices = code_parser(g)
    images, negatives = [], []
    with checked_zip(ipa, 900_000_000) as z:
        info = plistlib.loads(z.read('Payload/Minis.app/Info.plist'))
        p.need(all(str(info.get(k)) == str(v) for k, v in evidence['info'].items()), 'actual IPA Info differs from CI evidence')
        for name in sorted(z.namelist()):
            if name.endswith('/'):
                continue
            with z.open(name) as stream:
                magic = stream.read(4)
            if magic not in (b'\xcf\xfa\xed\xfe', b'\xca\xfe\xba\xbe', b'\xca\xfe\xba\xbf'):
                continue
            p.need(name.startswith('Payload/Minis.app/'), 'Mach-O outside expected App')
            relative = name.removeprefix('Payload/Minis.app/')
            raw = z.read(name)
            rows = []
            for data in slices(raw):
                row = pages(data)
                rows.append(row)
                for b in row['build']:
                    p.need(b['platform'] == 2, 'non-iOS image')
                    if relative == 'Minis':
                        p.need(b['minOS'] == '15.5.0' and b['SDK'] == '26.0.0', 'main minOS/SDK differs')
                    minimum = tuple(int(v) for v in b['minOS'].split('.'))
                    if relative == 'Frameworks/RealTimeCutVADCXXLibrary.framework/RealTimeCutVADCXXLibrary':
                        p.need(minimum == (15, 6, 0), 'VAD baseline differs')
                    else:
                        p.need(minimum <= (15, 5, 0), 'incompatible minOS')
                changed = bytearray(data)
                changed[4096 if len(changed) > 4096 else 31] ^= 1
                try:
                    pages(changed)
                except (ValueError, struct.error) as error:
                    p.need('code page' in str(error), 'tamper did not reach code-page check')
                    negatives.append({'image': relative, 'rejected': str(error)})
                else:
                    raise ValueError('actual tampered code page survived')
            images.append({'path': relative, 'bytes': len(raw), 'sha256': digest(raw), 'slices': rows})
    expected = [{k: row[k] for k in ('path', 'bytes', 'sha256', 'slices')} for row in evidence['images']]
    p.need(images == expected and negatives == evidence['tampered_codepages_rejected'], 'actual code-page/minOS/tamper evidence differs')


def candidate(http, host, work, env, grant, ipa, archives):
    context(env, grant)
    c = source_gate(grant)
    provenance(http, grant)  # uncached fresh GET, no supplied remote JSON accepted
    host.require_private()
    work = Path(work)
    p.need(work.is_dir() and not any(work.iterdir()), 'private empty staging directory required')
    p.need(set(archives) == {'delivery', 'evidence'}, 'two local artifact archives required')
    paths = {}
    for a in grant['artifacts']:
        original = Path(archives[a['role']])
        p.need(original.is_file() and not original.is_symlink(), 'unsafe artifact archive')
        target = work / (a['role'] + '.zip')
        shutil.copyfile(original, target)
        p.need(target.stat().st_size == a['size'] and p.sha(target) == a['sha256'], 'actual artifact ZIP bytes mismatch')
        paths[a['role']] = target
    with checked_zip(paths['delivery'], 400_000_000) as delivery:
        p.need(delivery.namelist() == ['openminis-private.cms'], 'public delivery must contain CMS only, never plaintext IPA')
        p.need(delivery.getinfo('openminis-private.cms').file_size > grant['ipa_size'], 'invalid CMS envelope size')
    with checked_zip(paths['evidence'], 300_000_000) as receipts:
        raw = receipts.read('ipa-verification.json')
        p.need(digest(raw) == grant['receipt_sha256'], 'exact CI verification receipt mismatch')
        evidence = json.loads(raw)
        sums = work / 'SHA256SUMS'
        sums.write_bytes(receipts.read('SHA256SUMS'))
    ipa = Path(ipa)
    p.need(ipa.is_file() and not ipa.is_symlink() and ipa.name == p.ipa_name(c), 'local unsealed IPA required')
    staged = work / ipa.name
    shutil.copyfile(ipa, staged)
    p.need(staged.stat().st_size == grant['ipa_size'] and p.sha(staged) == grant['ipa_sha256'], 'grant IPA bytes mismatch')
    manifest = p.verify_ipa(staged, evidence, sums, c, grant['source_commit'])
    actual_ipa(staged, evidence, grant)
    # Close the local/remote validation window before any transaction mutation.
    p.need(p.sha(staged) == grant['ipa_sha256'], 'IPA changed during verification')
    source_gate(grant)
    provenance(http, grant)
    host.require_private()
    return staged, manifest, grant['source_commit']


def execute(http, host, work, output, *, env, grant, ipa, archives):
    return p.publish(host, None, None, output, existing_request={
        'action': ACTION, 'http': http, 'host': host, 'work': work, 'env': env,
        'grant': grant, 'ipa': ipa, 'archives': archives})


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class FixedAPI:
    """Only fixed GitHub API endpoints. Never log URLs, bodies, tokens or errors.
    No implicit redirects (including same-host), cookies, proxy credentials or gh.
    token_name is a variable NAME; constructors do not read its value.
    """
    def __init__(self, repository, token_name):
        p.need((repository, token_name) in ((PUBLIC, 'GITHUB_TOKEN_QQ'), (p.REPOSITORY, 'GITHUB_TOKEN')), 'fixed API scope')
        self.repository, self.token_name = repository, token_name
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

    def request(self, url, *, method='GET', data=None, accept='application/vnd.github+json', auth=True, content_type=None):
        u = urllib.parse.urlsplit(url)
        p.need(u.scheme == 'https' and u.hostname in ('api.github.com', 'uploads.github.com', 'github.com', 'release-assets.githubusercontent.com')
               and u.port is None and u.username is None and u.password is None and not u.fragment, 'fixed HTTPS host only')
        if auth:
            allowed = '/repos/' + self.repository
            p.need((u.hostname == 'api.github.com' and (u.path == allowed or u.path.startswith(allowed + '/')
                    or (self.repository == p.REPOSITORY and u.path == '/user')))
                   or (self.repository == p.REPOSITORY and u.hostname == 'uploads.github.com'
                       and u.path == f'/repos/{p.REPOSITORY}/releases/{RELEASE_ID}/assets'), 'token repository scope must not cross')
        if self.repository == PUBLIC:
            p.need(method == 'GET' and data is None and u.hostname == 'api.github.com', 'public reader is GET-only')
        headers = {'Accept': accept, 'User-Agent': 'OpenMinis-427-Local-Operator', 'Cache-Control': 'no-cache', 'X-GitHub-Api-Version': '2022-11-28'}
        if auth:
            p.need(u.hostname in ('api.github.com', 'uploads.github.com'), 'Authorization must never reach download host')
            token = os.environ.get(self.token_name)
            p.need(bool(token), 'required scoped environment token unavailable: ' + self.token_name)
            headers['Authorization'] = 'Bearer ' + token
        if content_type:
            headers['Content-Type'] = content_type
        req = urllib.request.Request(url, method=method, data=data, headers=headers)
        try:
            return self.opener.open(req, timeout=60)
        except urllib.error.HTTPError as error:
            return error
        except Exception:
            raise RuntimeError('fixed GitHub transport failed') from None

    def json(self, path):
        p.need(re.fullmatch(r'[A-Za-z0-9_./?=&-]*', path) is not None and '..' not in path, 'fixed API path')
        url = 'https://api.github.com/repos/' + self.repository + ('/' + path if path else '')
        with self.request(url) as r:
            p.need(r.status == 200, 'fresh source API GET refused; redirects forbidden')
            raw = r.read(2_000_001)
            p.need(len(raw) <= 2_000_000, 'API JSON limit')
            return json.loads(raw)


class PrivateHost(FixedAPI):
    access_scope = 'private_authenticated'

    def __init__(self, commit):
        super().__init__(p.REPOSITORY, 'GITHUB_TOKEN')
        self.commit = commit

    def api(self, path, method='GET', body=None):
        p.need(re.fullmatch(r'[A-Za-z0-9_./?=&-]*', path) is not None and '..' not in path, 'fixed private API path')
        p.need(method == 'GET' or (method == 'PATCH' and
               (re.fullmatch(r'releases/assets/[1-9][0-9]*', path) or path == f'releases/{RELEASE_ID}')), 'only fixed release PATCH allowed')
        url = 'https://api.github.com/repos/' + p.REPOSITORY + ('/' + path if path else '')
        with self.request(url, method=method, data=None if body is None else json.dumps(body).encode(), content_type='application/json') as r:
            p.need(r.status == 200, 'private release API operation failed')
            raw = r.read(2_000_001)
            p.need(len(raw) <= 2_000_000, 'private API JSON limit')
            return json.loads(raw)

    def anonymous_404(self, url):
        with self.request(url, auth=False) as r:
            p.need(r.status == 404, 'anonymous access must be denied, not redirected')

    def require_private(self):
        repo = self.api('')
        p.need(repo.get('id') == PRIVATE_ID and repo.get('full_name') == p.REPOSITORY
               and repo.get('private') is True and repo.get('owner', {}).get('login') == OPERATOR
               and repo.get('owner', {}).get('type') == 'User' and repo.get('permissions', {}).get('push') is True,
               'original private owner/repository/write scope required')
        with self.request('https://api.github.com/user') as r:
            p.need(r.status == 200, 'private token account read failed')
            user = json.loads(r.read(65537))
        p.need(user.get('login') == OPERATOR and user.get('id') == repo['owner']['id'] and user.get('type') == 'User', 'private token must belong to sole owner')
        collaborators = self.api('collaborators?affiliation=all&per_page=100')
        # Personal owner is already independently bound above. GitHub may omit
        # that implicit owner from the collaborator list; allow only no entries
        # or the owner itself, never another account or a truncated full page.
        p.need(isinstance(collaborators, list) and len(collaborators) <= 1
               and all(a.get('id') == user['id'] and a.get('login') == OPERATOR for a in collaborators),
               'sole-account private read access not established')
        p.need(self.api('git/ref/heads/' + p.BRANCH.removeprefix('refs/heads/'))['object']['sha'] == self.commit, 'private source ref differs from exact grant source')
        source = FixedAPI(PUBLIC, 'GITHUB_TOKEN_QQ')
        p.need(source.json('git/ref/heads/main')['object']['sha'] == self.commit, 'public source ref changed')
        r = self.release()
        for ident, size, sha256 in (OLD_MANIFEST, OLD_IPA):
            rows = [a for a in r['assets'] if a.get('id') == ident]
            p.need(len(rows) == 1, 'original 406 assets must never disappear')
            p.check_asset(rows[0], size, sha256)
        self.anonymous_404('https://api.github.com/repos/' + p.REPOSITORY)
        self.anonymous_404('https://api.github.com/repos/' + p.REPOSITORY + '/releases/tags/' + p.CHANNEL)
        self.anonymous_404('https://github.com/' + p.REPOSITORY + '/releases/download/' + p.CHANNEL + '/latest.json')
        latest = p.named(r, 'latest.json', required=False)
        staged = p.named(r, 'update-build427.transaction.json', required=False)
        if staged is None:
            p.need(latest is not None and latest['id'] == OLD_MANIFEST[0], 'first 427 publication must start from exact original 406 feed')
        if latest:
            self.anonymous_404('https://api.github.com/repos/' + p.REPOSITORY + f'/releases/assets/{latest["id"]}')

    def release(self):
        r = self.api('releases/tags/' + p.CHANNEL)
        p.need(r.get('id') == RELEASE_ID and r.get('tag_name') == p.CHANNEL and r.get('draft') is False
               and not r.get('immutable', False), 'original beta release required')
        return r

    def tag(self):
        return self.api('git/ref/tags/' + p.CHANNEL)['object']

    def asset_stream(self, a):
        p.need(integer(a['id']), 'asset ID')
        r = self.request('https://api.github.com/repos/' + p.REPOSITORY + f'/releases/assets/{a["id"]}', accept='application/octet-stream')
        if r.status == 200:
            return r
        try:
            p.need(r.status == 302, 'private asset read denied')
            location = r.headers.get('Location', '')
            u = urllib.parse.urlsplit(location)
            q = urllib.parse.parse_qs(u.query, keep_blank_values=True)
            p.need(u.scheme == 'https' and u.hostname == 'release-assets.githubusercontent.com'
                   and u.port is None and u.username is None and u.password is None and not u.fragment
                   and u.path.startswith('/github-production-release-asset/') and q.get('spr') == ['https']
                   and bool(q.get('sig', [''])[0]) and bool(q.get('se', [''])[0]), 'unexpected signed asset redirect')
        finally:
            r.close()
        # A separate request without Authorization or Cookie; no second redirect.
        r = self.request(location, auth=False, accept='application/octet-stream')
        if r.status != 200:
            r.close()
            raise ValueError('signed private download failed; redirect refused')
        return r

    def content(self, a):
        limit = 262144 if a['name'].endswith('.transaction.json') else 65536
        with self.asset_stream(a) as r:
            raw = r.read(limit + 1)
        p.need(len(raw) <= limit, 'release JSON asset limit')
        return raw

    def upload(self, path):
        self.require_private()
        path = Path(path)
        p.need(p.asset_name(path.name) and (path.name == 'Minis-1.16-build427-iOS15.5.ipa'
               or path.name in ('latest-build427.ready.json', 'update-build427.transaction.json')), 'only 427 transaction assets may upload')
        with self.request(f'https://uploads.github.com/repos/{p.REPOSITORY}/releases/{RELEASE_ID}/assets?name={path.name}',
                          method='POST', data=path.read_bytes(), content_type='application/octet-stream') as r:
            p.need(r.status == 201, 'private upload failed; redirects forbidden')

    def rename(self, a, name):
        self.require_private()
        p.need(p.asset_name(name) and not name.lower().endswith('.ipa'), 'only feed names may change')
        return self.api(f'releases/assets/{a["id"]}', 'PATCH', {'name': name})

    def metadata(self, r, body):
        self.require_private()
        p.need(r['id'] == RELEASE_ID and set(body) == {'name', 'body', 'prerelease'}, 'fixed release metadata only')
        return self.api(f'releases/{RELEASE_ID}', 'PATCH', body)

    def public_manifest(self):
        self.require_private()
        return self.content(p.named(self.release(), 'latest.json'))

    def public_ipa(self, m):
        self.require_private()
        a = p.named(self.release(), m['ipa'])
        p.check_asset(a, m['size'], m['sha256'])
        self.anonymous_404('https://api.github.com/repos/' + p.REPOSITORY + f'/releases/assets/{a["id"]}')
        count, h = 0, hashlib.sha256()
        with self.asset_stream(a) as r:
            while chunk := r.read(1024 * 1024):
                count += len(chunk)
                p.need(count <= m['size'], 'private IPA length exceeds grant')
                h.update(chunk)
        p.need(count == m['size'] and h.hexdigest() == m['sha256'], 'App-equivalent private IPA byte verification failed')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for flag in ('grant', 'ipa', 'delivery-zip', 'evidence-zip', 'output'):
        parser.add_argument('--' + flag, type=Path, required=True)
    args = parser.parse_args()
    try:
        p.need(not args.grant.is_symlink() and args.grant.is_file(), 'local operator grant required')
        grant = json.loads(args.grant.read_bytes())
        context(os.environ, grant)  # before any token or network access
        source_gate(grant)  # current dirty candidate is blocked before network
        p.need(not args.output.resolve().is_relative_to(ROOT.resolve()), 'receipts must stay outside source checkout')
        with tempfile.TemporaryDirectory(prefix='app427-private-') as work:
            os.chmod(work, 0o700)
            result = execute(FixedAPI(PUBLIC, 'GITHUB_TOKEN_QQ'), PrivateHost(grant['source_commit']), Path(work), args.output,
                             env=os.environ, grant=grant, ipa=args.ipa,
                             archives={'delivery': args.delivery_zip, 'evidence': args.evidence_zip})
        print('APP427:', result['phase'], '; private App-equivalent only; no install/device proof')
        return 0
    except BaseException as error:
        # Never expose request URLs, response bodies, token values or exception text.
        print('APP427 BLOCKED:', type(error).__name__)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
