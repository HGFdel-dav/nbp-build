#!/usr/bin/env python3
"""Fixed public single-repository release; no credentials outside GH_TOKEN.

Runner entrypoint only. Local tests replace all Git, HTTP and environment IO.
Bootstrap deliberately has no invented previous build or previous IPA.
"""
from pathlib import Path
import argparse
import copy
import hashlib
import json
import os
import re
import tempfile
import urllib.error
import urllib.parse
import urllib.request

import app_release as p
import app_release_transaction as tx
import cloud_release_candidate as checked
import publish_verified_app427 as parser

PUBLIC = 'HGFdel-dav/nbp-build'
PUBLIC_ID = 1485508175
CHANNEL = 'beta-latest'
REF = 'refs/heads/main'
WORKFLOW = '.github/workflows/openminis-app.yml'
WORKFLOW_ID = 449112496
ACTION = 'publish-single-repo-verified'
ENV_KEYS = checked.ENV_KEYS
MAX_IPA = checked.MAX_IPA
ARTIFACT_NAMES = {'ipa': 'OpenMinis-original-', 'evidence': 'Minis-v64r-build-evidence'}
# Preserve the actual original gate/package/upload step names, except the
# intentionally removed CMS seal. Names are part of the workflow contract.
PREPARE_STEPS = ('Verify exact reviewed release inputs', 'Validate single-channel release version')
BUILD_STEPS = PREPARE_STEPS + (
    'Verify private in-app update implementation',
    'Fail fast on native music monitor runtime', 'Verify system browser window handling',
    'Verify fixed source (never fetch or re-port upstream)', 'Build native libraries',
    'Check build 429 terminal and iOS 15 permission baseline', 'Build fixed v64 repair source',
    'Package without adding elevated entitlements', 'Upload IPA delivery envelope', 'Upload build evidence')
REQUEST_KEYS = {'action', 'env', 'host', 'ipa', 'evidence', 'sums', 'artifact_id', 'evidence_artifact_id'}


def context(env):
    e = {k: env.get(k) for k in ENV_KEYS}
    p.need(all(isinstance(v, str) for v in e.values()), 'missing Actions identity')
    p.need(e['GITHUB_ACTIONS'] == 'true' and e['GITHUB_REPOSITORY'] == PUBLIC
           and e['GITHUB_REPOSITORY_ID'] == str(PUBLIC_ID) and e['GITHUB_REF'] == REF
           and e['GITHUB_EVENT_NAME'] == 'workflow_dispatch'
           and e['GITHUB_WORKFLOW_REF'] == PUBLIC + '/' + WORKFLOW + '@' + REF,
           'only fixed public main workflow_dispatch may publish')
    p.need(checked.hexadecimal(e['GITHUB_SHA'], 40), 'exact source SHA required')
    for key in ('GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT'):
        p.need(re.fullmatch('[1-9][0-9]{0,15}', e[key]) is not None
               and checked.positive(int(e[key])), 'positive run/attempt required')
    return e


def _source_snapshot(env):
    """Runner-only inspection; never ignore tracked, untracked or submodule dirt."""
    e = context(env)
    git = checked._git
    head = git('rev-parse', 'HEAD').decode().strip()
    tree = git('rev-parse', 'HEAD^{tree}').decode().strip()
    p.need(head == e['GITHUB_SHA'] and checked.hexadecimal(tree, 40), 'checkout HEAD/tree mismatch')
    p.need(not git('status', '--porcelain', '--untracked-files=all', '--ignore-submodules=none'),
           'source must be clean including inputs/submodules')
    c = p.config(checked._file(p.ROOT / 'scripts/app-release.json', 65536))
    p.need(c['build'] >= 435, 'reviewed build >=435 required')
    name = f'scripts/app-build-inputs-{c["build"]}.json'
    raw = checked._read(p.ROOT / name, 8_000_000)
    declaration = json.loads(raw)
    checked.exact(declaration, {'schema', 'build', 'parent', 'excluded_manifest_path', 'files'}, 'source declaration fields')
    p.need(type(declaration['schema']) is int and declaration['schema'] == 1
           and type(declaration['build']) is int and declaration['build'] == c['build']
           and declaration['excluded_manifest_path'] == name
           and checked.hexadecimal(declaration['parent'], 40), 'source declaration identity')
    p.need(git('rev-list', '--parents', '-n', '1', head).decode().split()
           == [head, declaration['parent']], 'declared direct parent mismatch')
    import verify_app_release_inputs as inputs
    entries = inputs.entries(git('ls-tree', '-r', '-z', head))
    p.need(name in entries, 'source declaration is not committed')
    entries.pop(name)
    p.need(entries == declaration['files'], 'source declaration does not cover exact tree')
    critical = (name, 'scripts/app-release.json', 'scripts/single_repo_release.py',
                'scripts/app_publication_policy.py', 'scripts/app_release.py',
                'scripts/app_release_transaction.py', checked.PARSER, WORKFLOW,
                'src/ios/Minis.entitlements', 'src/ios/ShareExtension/ShareExtension.entitlements')
    for path in critical:
        p.need(path == name or entries.get(path, {}).get('kind') == 'blob', 'required source file missing')
        p.need(git('show', head + ':' + path) == checked._read(p.ROOT / path, 8_000_000),
               'verification input differs from committed source')
    return {'config': c, 'commit': head, 'tree': tree,
            'inputs_sha256': hashlib.sha256(raw).hexdigest(),
            'parser_sha256': p.sha(p.ROOT / checked.PARSER)}


def _repo(row):
    return (isinstance(row, dict) and type(row.get('id')) is int and row['id'] == PUBLIC_ID
            and row.get('full_name') == PUBLIC and row.get('private') is False)


def identity(host, env):
    """Fresh identity GETs; whole workflow may still be in progress."""
    e = context(env)
    host.require_private()  # compatibility name, STRICT PUBLIC check
    ref = host.api('git/ref/heads/main')['object']
    p.need(ref.get('type') == 'commit' and ref.get('sha') == e['GITHUB_SHA'], 'public main HEAD changed')
    wf = host.api(f'actions/workflows/{WORKFLOW_ID}')
    p.need(wf.get('id') == WORKFLOW_ID and wf.get('path') == WORKFLOW and wf.get('state') == 'active',
           'fixed workflow identity mismatch')
    rid, attempt = int(e['GITHUB_RUN_ID']), int(e['GITHUB_RUN_ATTEMPT'])
    runs = [host.api(f'actions/runs/{rid}'), host.api(f'actions/runs/{rid}/attempts/{attempt}')]
    for r in runs:
        p.need(r.get('id') == rid and type(r.get('run_attempt')) is int and r['run_attempt'] == attempt
               and r.get('workflow_id') == WORKFLOW_ID and r.get('path') == WORKFLOW
               and r.get('event') == 'workflow_dispatch' and r.get('head_branch') == 'main'
               and r.get('head_sha') == e['GITHUB_SHA'] and _repo(r.get('repository'))
               and _repo(r.get('head_repository')) and (r.get('status') == 'in_progress'
                    and r.get('conclusion') is None or r.get('status') == 'completed' and r.get('conclusion') == 'success'),
               'current run/attempt/source identity mismatch')
    p.need(runs[0]['run_started_at'] == runs[1]['run_started_at'], 'attempt start differs')
    return runs[1]


def provenance(host, env, artifact_ids=None):
    e = context(env)
    run = identity(host, e)
    rid, attempt = int(e['GITHUB_RUN_ID']), int(e['GITHUB_RUN_ATTEMPT'])
    listing = host.api(f'actions/runs/{rid}/attempts/{attempt}/jobs?per_page=100')
    rows = listing.get('jobs', [])
    p.need(type(listing.get('total_count')) is int and listing['total_count'] == len(rows) <= 100
           and len({j.get('id') for j in rows}) == len(rows), 'complete unique attempt jobs required')
    builds = [j for j in rows if j.get('name') == 'build']
    pubs = [j for j in rows if j.get('name') == 'publish']
    p.need(len(builds) == len(pubs) == 1 and pubs[0].get('status') == 'in_progress', 'fixed build/publish jobs required')
    for j in builds + pubs:
        p.need(checked.positive(j.get('id')) and j.get('run_id') == rid and j.get('run_attempt') == attempt
               and j.get('head_sha') == e['GITHUB_SHA'] and j.get('head_branch') == 'main', 'job source/attempt mismatch')
    b = builds[0]
    p.need(b.get('status') == 'completed' and b.get('conclusion') == 'success', 'build job did not succeed')
    start, end = checked.timestamp(b['started_at']), checked.timestamp(b['completed_at'])
    p.need(checked.timestamp(run['run_started_at']) <= start <= end, 'build outside attempt time window')
    steps = b.get('steps', [])
    p.need(isinstance(steps, list) and 0 < len(steps) <= 300
           and len({s.get('number') for s in steps}) == len(steps)
           and all(checked.positive(s.get('number')) and s.get('status') == 'completed'
                   and s.get('conclusion') in ('success', 'skipped') for s in steps), 'failed/cancelled/duplicate build step')
    for name in BUILD_STEPS if artifact_ids else PREPARE_STEPS:
        found = [s for s in steps if s.get('name') == name]
        p.need(len(found) == 1 and found[0].get('conclusion') == 'success', 'actual required build/source/package/upload step absent/skipped')
        p.need(start <= checked.timestamp(found[0]['started_at']) <= checked.timestamp(found[0]['completed_at']) <= end,
               'required step outside build window')
    if artifact_ids is None:
        return {'build_id': b['id']}
    p.need(set(artifact_ids) == {'ipa', 'evidence'} and all(checked.positive(i) for i in artifact_ids.values())
           and len(set(artifact_ids.values())) == 2, 'two distinct artifact IDs required')
    listing = host.api(f'actions/runs/{rid}/artifacts?per_page=100')
    rows = listing.get('artifacts', [])
    p.need(type(listing.get('total_count')) is int and listing['total_count'] == len(rows) <= 100
           and len({a.get('id') for a in rows}) == len(rows), 'complete unique artifact listing required')
    result = []
    for role, ident in artifact_ids.items():
        a = host.api(f'actions/artifacts/{ident}')
        p.need([r for r in rows if r.get('id') == ident] == [a], 'artifact not in current run')
        w = a.get('workflow_run', {})
        name = ARTIFACT_NAMES['ipa'] + e['GITHUB_SHA'] if role == 'ipa' else ARTIFACT_NAMES[role]
        p.need(a.get('id') == ident and a.get('name') == name and a.get('expired') is False
               and checked.positive(a.get('size_in_bytes')) and a['size_in_bytes'] <= checked.MAX_DELIVERY
               and isinstance(a.get('digest'), str) and a['digest'].startswith('sha256:')
               and checked.hexadecimal(a['digest'][7:]) and w.get('id') == rid
               and w.get('repository_id') == w.get('head_repository_id') == PUBLIC_ID
               and w.get('head_sha') == e['GITHUB_SHA'] and w.get('head_branch') == 'main', 'artifact identity/digest/size mismatch')
        p.need(start <= checked.timestamp(a['created_at']) <= checked.timestamp(a['updated_at']) <= end
               and checked.timestamp(a['expires_at']) > max(end, checked.dt.datetime.now(checked.dt.timezone.utc)),
               'artifact outside exact build attempt window/expired')
        result.append(dict(role=role, id=ident, size=a['size_in_bytes'], sha256=a['digest'][7:]))
    return {'build_id': b['id'], 'artifacts': result}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class Host:
    transaction_repository = PUBLIC
    transaction_channel = CHANNEL
    access_scope = 'public'

    def __init__(self, token_name='GH_TOKEN'):
        p.need(token_name == 'GH_TOKEN', 'only ephemeral built-in GH_TOKEN is supported')
        self.token_name = token_name  # variable NAME only; constructor reads no token
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())
        self._approved = None
        self._bootstrap_config = None

    def _request(self, url, *, method='GET', data=None, auth=False, accept='application/octet-stream', length=None):
        u = urllib.parse.urlsplit(url)
        p.need(u.scheme == 'https' and u.port is None and u.username is None
               and u.password is None and not u.fragment, 'canonical HTTPS required')
        headers = {'User-Agent': 'OpenMinis-Single-Repo', 'Accept': accept, 'Cache-Control': 'no-cache',
                   'X-GitHub-Api-Version': '2022-11-28'}
        base = '/repos/' + PUBLIC
        if auth:
            p.need((u.hostname == 'api.github.com' and (u.path == base or u.path.startswith(base + '/')))
                   or (u.hostname == 'uploads.github.com' and re.fullmatch(re.escape(base) + r'/releases/[1-9][0-9]*/assets', u.path)),
                   'token may reach only fixed repository API/upload endpoints')
            p.need('/../' not in u.path and '%' not in u.path and '//' not in u.path, 'noncanonical API path')
            if method != 'GET':
                p.need(self._approved is not None and method in ('POST', 'PATCH'), 'verified candidate required before writes')
                tail = u.path.removeprefix(base + '/')
                allowed = ((method == 'POST' and tail in ('git/refs', 'releases'))
                           or (method == 'POST' and u.hostname == 'uploads.github.com')
                           or (method == 'PATCH' and re.fullmatch(r'releases/(?:assets/)?[1-9][0-9]*', tail)))
                p.need(bool(allowed), 'write endpoint is not a release transaction endpoint')
            token = os.environ.get(self.token_name)
            p.need(bool(token), 'built-in GH_TOKEN is required')
            headers['Authorization'] = 'Bearer ' + token
        else:
            p.need(method == 'GET' and data is None and (u.hostname in ('github.com', 'release-assets.githubusercontent.com')
                   or re.fullmatch(r'productionresultssa[0-9]+\.blob\.core\.windows\.net', u.hostname or '')),
                   'anonymous download host/method refused')
            if u.hostname == 'github.com':
                p.need(u.path.startswith('/' + PUBLIC + '/releases/download/' + CHANNEL + '/'), 'canonical public release URL required')
        if data is not None:
            headers['Content-Type'] = 'application/octet-stream' if u.hostname == 'uploads.github.com' else 'application/json'
        if length is not None:
            headers['Content-Length'] = str(length)
        request = urllib.request.Request(url, method=method, data=data, headers=headers)
        try:
            return self.opener.open(request, timeout=120)
        except urllib.error.HTTPError as exc:
            return exc
        except Exception:
            raise RuntimeError('fixed repository transport failed') from None

    def api(self, path, method='GET', body=None, *, missing=False):
        p.need(isinstance(path, str) and re.fullmatch(r'[A-Za-z0-9_./?=&-]*', path) is not None
               and '..' not in path and not path.startswith('/'), 'noncanonical API endpoint')
        url = 'https://api.github.com/repos/' + PUBLIC + ('/' + path if path else '')
        data = json.dumps(body, separators=(',', ':')).encode() if body is not None else None
        with self._request(url, method=method, data=data, auth=True, accept='application/vnd.github+json') as r:
            if missing and r.status == 404:
                return None
            p.need(r.status in (200, 201), 'fixed repository API refused/redirected')
            raw = r.read(4_000_001)
            p.need(len(raw) <= 4_000_000, 'API response limit')
            return json.loads(raw)

    def require_private(self):
        """Legacy wrapper spelling only: require the *fixed PUBLIC identity*."""
        p.need(_repo(self.api('')), 'fixed public repository identity mismatch')

    def tag(self):
        return self.api('git/ref/tags/' + CHANNEL)['object']

    def release_optional(self):
        r = self.api('releases/tags/' + CHANNEL, missing=True)
        if r is not None:
            p.need(r.get('tag_name') == CHANNEL and r.get('draft') is False
                   and r.get('immutable', False) is False and checked.positive(r.get('id')),
                   'fixed release is draft/immutable/unavailable')
        return r

    def release(self):
        r = self.release_optional()
        if r is None and self._bootstrap_config is not None:
            self._create_channel()
            r = self.release_optional()
        p.need(r is not None, 'fixed release does not exist')
        return r

    def _create_channel(self):
        p.need(self._approved is not None, 'candidate authorization required before channel creation')
        sha = self._approved['commit']
        ref = self.api('git/ref/tags/' + CHANNEL, missing=True)
        if ref is None:
            try:
                self.api('git/refs', 'POST', {'ref': 'refs/tags/' + CHANNEL, 'sha': sha})
            except Exception:
                # Lost response is safe only after exact identity readback.
                pass
            ref = self.api('git/ref/tags/' + CHANNEL)
        p.need(ref.get('object') == {'type': 'commit', 'sha': sha}
               or ref.get('object', {}).get('type') == 'commit' and ref['object'].get('sha') == sha,
               'bootstrap tag must pin exact HEAD; never move an existing tag')
        if self.release_optional() is None:
            try:
                self.api('releases', 'POST', {'tag_name': CHANNEL, 'target_commitish': sha,
                         'name': 'OpenMinis verified publication pending', 'body': 'No active feed yet.',
                         'draft': False, 'prerelease': True})
            except Exception:
                p.need(self.release_optional() is not None, 'channel creation failed')
        p.need(self.tag() == ref['object'], 'bootstrap tag changed during creation')

    def _asset_location(self, response):
        location = response.headers.get('Location', '')
        u = urllib.parse.urlsplit(location)
        p.need(u.scheme == 'https' and u.port is None and u.username is None
               and u.password is None and not u.fragment
               and u.hostname == 'release-assets.githubusercontent.com'
               and u.path.startswith('/github-production-release-asset/'),
               'release asset redirect refused')
        return location

    @staticmethod
    def _consume_asset(response, sink, limit):
        p.need(response.status == 200, 'release asset GET refused')
        total, h = 0, hashlib.sha256()
        while chunk := response.read(1024 * 1024):
            total += len(chunk)
            p.need(total <= limit, 'release asset exceeds expected size')
            h.update(chunk)
            if sink is not None:
                sink.write(chunk)
        return total, h.hexdigest()

    def _asset_stream(self, asset, sink, limit):
        # Resolve by the immutable GitHub asset ID first.  Do not read
        # /releases/download/{tag}/{name}: after a rename GitHub's public CDN
        # can briefly serve the old bytes for that name.  The App itself also
        # resolves the manifest and IPA by asset ID.
        url = f'https://api.github.com/repos/{PUBLIC}/releases/assets/{asset["id"]}'
        with self._request(url, auth=True) as r:
            if r.status in (301, 302, 303, 307, 308):
                location = self._asset_location(r)
            else:
                return self._consume_asset(r, sink, limit)
        with self._request(location) as r:
            return self._consume_asset(r, sink, limit)

    def _asset_bytes(self, asset, limit):
        import io
        out = io.BytesIO()
        self._asset_stream(asset, out, limit)
        return out.getvalue()

    def content(self, asset):
        limit = 262144 if asset['name'].endswith('.transaction.json') else 65536
        raw = self._asset_bytes(asset, limit)
        p.need(len(raw) <= limit, 'release JSON size limit')
        return raw

    def upload(self, path):
        path = checked._file(path, MAX_IPA)
        rid = self.release()['id']
        p.need(p.asset_name(path.name), 'invalid upload name')
        url = f'https://uploads.github.com/repos/{PUBLIC}/releases/{rid}/assets?name={path.name}'
        with path.open('rb') as stream:
            with self._request(url, method='POST', data=stream, auth=True, length=path.stat().st_size,
                               accept='application/vnd.github+json') as r:
                p.need(r.status == 201, 'release upload refused/redirected')
                r.read(65537)

    def rename(self, asset, name):
        p.need(p.asset_name(name), 'invalid release asset name')
        return self.api(f'releases/assets/{asset["id"]}', 'PATCH', {'name': name})

    def metadata(self, release, body):
        p.need(set(body) <= {'name', 'body', 'prerelease'}, 'release identity metadata is immutable')
        return self.api(f'releases/{release["id"]}', 'PATCH', body)

    def _public_stream(self, name, sink, limit):
        p.need(p.asset_name(name), 'invalid public asset name')
        url = f'https://github.com/{PUBLIC}/releases/download/{CHANNEL}/{name}'
        for _ in range(4):
            with self._request(url) as r:
                if r.status in (301, 302, 303, 307, 308):
                    url = r.headers.get('Location', '')
                    u = urllib.parse.urlsplit(url)
                    p.need(u.scheme == 'https' and u.hostname == 'release-assets.githubusercontent.com'
                           and u.path.startswith('/github-production-release-asset/'), 'public release redirect refused')
                    continue
                p.need(r.status == 200, 'anonymous public GET unavailable')
                total, h = 0, hashlib.sha256()
                while chunk := r.read(1024 * 1024):
                    total += len(chunk)
                    p.need(total <= limit, 'public stream exceeds expected size')
                    h.update(chunk)
                    if sink is not None:
                        sink.write(chunk)
                return total, h.hexdigest()
        raise ValueError('public redirect limit')

    def _public_bytes(self, name, limit):
        import io
        out = io.BytesIO()
        self._public_stream(name, out, limit)
        return out.getvalue()

    def public_manifest(self):
        return self.content(p.named(self.release(), 'latest.json'))

    def public_ipa(self, manifest):
        p.validate_manifest(manifest)
        asset = p.named(self.release(), manifest['ipa'])
        p.check_asset(asset, manifest['size'], manifest['sha256'])
        size, digest = self._asset_stream(asset, None, manifest['size'])
        p.need(size == manifest['size'] and digest == manifest['sha256'], 'release IPA SHA/size mismatch')

    def download_artifact(self, meta, target):
        target = Path(target)
        p.need(not os.path.lexists(target), 'artifact target already exists')
        url = f'https://api.github.com/repos/{PUBLIC}/actions/artifacts/{meta["id"]}/zip'
        # GitHub's Actions artifact archive endpoint requires the JSON media
        # type even though the response redirects to a ZIP download. Keep the
        # fresh CDN request below unauthenticated with the binary default.
        with self._request(url, auth=True, accept='application/vnd.github+json') as r:
            p.need(r.status in (200, 302), 'artifact GET refused')
            location = r.headers.get('Location', '') if r.status == 302 else None
            if location is None:
                _save_stream(r, target, meta)
                return
        u = urllib.parse.urlsplit(location)
        p.need(u.scheme == 'https' and u.port is None and u.username is None and u.password is None and not u.fragment
               and re.fullmatch(r'productionresultssa[0-9]+\.blob\.core\.windows\.net', u.hostname or ''),
               'artifact redirect host refused')
        # Fresh anonymous request; never reuse authenticated Request/headers.
        with self._request(location) as r:
            p.need(r.status == 200, 'anonymous artifact GET refused/redirected')
            _save_stream(r, target, meta)


def _save_stream(response, target, meta):
    fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    size, digest = 0, hashlib.sha256()
    with os.fdopen(fd, 'wb') as out:
        while chunk := response.read(1024 * 1024):
            size += len(chunk)
            p.need(size <= meta['size'], 'artifact exceeded metadata size')
            out.write(chunk)
            digest.update(chunk)
    p.need(size == meta['size'] and digest.hexdigest() == meta['sha256'], 'artifact ZIP digest/size mismatch')


def _outside_source(path, reason, *, allow_existing_dir=True):
    """Ensure a path stays outside source; reject symlinks on the target or its
    components inside our control while allowing OS root aliases (/var -> /private/var).
    """
    raw = Path(os.fspath(path))
    p.need('..' not in raw.parts and not any(part in ('', '.') for part in raw.parts[1:]), reason)
    raw = raw.absolute()
    p.need('..' not in raw.parts, reason)
    resolved = raw.resolve()
    root = Path(p.ROOT).resolve()
    p.need(not resolved.is_relative_to(root) and not root.is_relative_to(resolved), reason)
    parts = raw.parts
    prefix = Path(parts[0])
    for index, part in enumerate(parts[1:], 1):
        prefix = prefix / part
        if os.path.lexists(prefix) and prefix.is_symlink():
            # Allow canonical macOS root system alias (/var -> /private/var, /tmp -> /private/tmp)
            # only at depth 1 when the full target resolves outside source.
            target = Path(os.path.realpath(prefix))
            p.need(index == 1 and str(prefix) in ('/var', '/tmp')
                   and (target == Path('/private' + str(prefix))
                        or target.is_relative_to(Path('/private' + str(prefix)))), reason)
    if os.path.lexists(raw):
        p.need(not raw.is_symlink(), reason)
        if allow_existing_dir:
            p.need(raw.is_dir(), 'unsafe release output')
    return resolved


def _work(output):
    output = _outside_source(output, 'release output must be outside source; clean source is never relaxed')
    output.mkdir(parents=True, exist_ok=True)
    p.need(output.is_dir() and not output.is_symlink(), 'unsafe release output')
    return output


def _archives(work, proof):
    for meta in proof['artifacts']:
        file = checked._file(work / (meta['role'] + '.zip'), checked.MAX_DELIVERY)
        p.need(file.stat().st_size == meta['size'] and p.sha(file) == meta['sha256'], 'local original artifact ZIP mismatch')


def _verify_files(work, source, proof):
    _archives(work, proof)
    c, sha = source['config'], source['commit']
    ipa = work / p.ipa_name(c)
    with checked._zip(work / 'ipa.zip', MAX_IPA, 1) as z:
        p.need(z.namelist() == [ipa.name], 'original artifact must contain only versioned plaintext IPA')
        p.need(z.getinfo(ipa.name).file_size == checked._file(ipa, MAX_IPA).stat().st_size, 'extracted IPA size mismatch')
        digest = hashlib.sha256()
        with z.open(ipa.name) as stream:
            while data := stream.read(1024 * 1024):
                digest.update(data)
        p.need(digest.hexdigest() == p.sha(ipa), 'extracted IPA differs from original artifact')
    with checked._zip(work / 'evidence.zip', checked.MAX_EVIDENCE) as z:
        names = z.namelist()
        p.need('ipa-verification.json' in names and 'SHA256SUMS' in names
               and not any(n.casefold().endswith(('.ipa', '.cms', '.key', '.pem', '.p12')) for n in names),
               'evidence must contain receipt/sums and no IPA/CMS/key material')
        p.need(z.getinfo('ipa-verification.json').file_size <= 8_000_000
               and z.getinfo('SHA256SUMS').file_size <= 4096, 'receipt/sums size limit')
        raw, sums = z.read('ipa-verification.json'), z.read('SHA256SUMS')
    p.need(checked._read(work / 'ipa-verification.json', 8_000_000) == raw
           and checked._read(work / 'SHA256SUMS', 4096) == sums, 'local receipt/sums differ from original artifact')
    evidence = json.loads(raw)
    p.need(sums == f'{evidence["sha256"]}  {ipa.name}\n'.encode(), 'exact SHA256SUMS required')
    m = p.verify_ipa(ipa, evidence, work / 'SHA256SUMS', c, sha)
    # Mature code loads only the two pinned pure functions, not artifact code.
    # No subprocess/codesign/openssl/key operations occur here.
    previous = parser.ROOT
    try:
        parser.ROOT = p.ROOT
        parser.actual_ipa(ipa, evidence, {'parser_sha256': source['parser_sha256']})
        checked._layout(ipa, source)
    finally:
        parser.ROOT = previous
    p.need(p.sha(ipa) == m['sha256'] and ipa.stat().st_size == m['size'], 'IPA changed during verification')
    _archives(work, proof)
    return ipa, m


def candidate(request):
    """Policy entry. Re-derive source/env/receipt and GET fresh remote proof."""
    p.need(isinstance(request, dict) and set(request) == REQUEST_KEYS and request['action'] == ACTION,
           'exact single-repository candidate request required')
    e = context(os.environ)
    p.need(request['env'] == e, 'caller environment differs from current Actions identity')
    host = request['host']
    p.need((host.transaction_repository, host.transaction_channel, host.access_scope) == (PUBLIC, CHANNEL, 'public'),
           'candidate host destination mismatch')
    source = _source_snapshot(e)
    work = _outside_source(Path(request['ipa']).parent, 'candidate staging must stay outside source')
    p.need(work.is_dir(), 'candidate staging must stay outside source')
    for key, name in (('ipa', p.ipa_name(source['config'])), ('evidence', 'ipa-verification.json'), ('sums', 'SHA256SUMS')):
        item = _outside_source(request[key], 'candidate path mismatch', allow_existing_dir=False)
        p.need(item == work / name, 'candidate path mismatch')
    ids = {'ipa': request['artifact_id'], 'evidence': request['evidence_artifact_id']}
    proof = provenance(host, e, ids)
    ipa, m = _verify_files(work, source, proof)
    p.need(_source_snapshot(e) == source, 'source changed during candidate verification')
    p.need(provenance(host, e, ids) == proof, 'artifact provenance changed during verification')
    p.need(p.sha(ipa) == m['sha256'], 'candidate IPA changed before authorization')
    host._approved = {'commit': source['commit'], 'manifest': copy.deepcopy(m)}
    return ipa, m, source['commit']


BOOT_SCHEMA = 'single-repo-bootstrap-v1'
BOOT_KEYS = {'schema', 'repository', 'channel', 'release_id', 'tag_object', 'commit',
             'manifest', 'new_ipa_id', 'ready_asset_id', 'ready_name'}


def bootstrap_name(build):
    return f'update-build{build}.bootstrap.transaction.json'


def bootstrap_record(host, c, commit):
    r = host.release_optional()
    if r is None:
        return None
    a = p.named(r, bootstrap_name(c['build']), required=False)
    if a is None:
        return None
    raw = host.content(a)
    p.check_asset(a, len(raw), tx.digest(raw))
    t = json.loads(raw)
    p.need(isinstance(t, dict) and set(t) == BOOT_KEYS and t['schema'] == BOOT_SCHEMA
           and t['repository'] == PUBLIC and t['channel'] == CHANNEL, 'bootstrap schema/destination mismatch')
    m = p.validate_manifest(t['manifest'])
    p.need(t['commit'] == commit and checked.hexadecimal(commit, 40)
           and all(m[k] == c[k] for k in ('build', 'version', 'notes')) and m['ipa'] == p.ipa_name(c),
           'bootstrap exact source/config mismatch')
    tag = host.tag()
    p.need(r['id'] == t['release_id'] and tag == t['tag_object'] and tag.get('type') == 'commit'
           and tag.get('sha') == commit, 'bootstrap release/tag identity changed')
    p.need(t['ready_name'] == f'latest-build{c["build"]}.ready.json', 'bootstrap ready name differs')
    raw_manifest = tx.raw_manifest(m)
    p.check_asset(tx.asset_id(r, t['new_ipa_id']), m['size'], m['sha256'])
    p.need(tx.asset_id(r, t['new_ipa_id'])['name'] == m['ipa'], 'bootstrap IPA renamed')
    ready = tx.asset_id(r, t['ready_asset_id'])
    p.need(ready['name'] in (t['ready_name'], 'latest.json'), 'bootstrap ready renamed')
    p.check_asset(ready, len(raw_manifest), tx.digest(raw_manifest))
    p.need(host.content(ready) == raw_manifest, 'bootstrap ready bytes differ')
    return t


def _guard_current(host, t, *, bootstrap=False):
    r = host.release()
    a = p.named(r, 'latest.json', required=False)
    allowed = (t['ready_asset_id'],) if bootstrap else (t['old_asset_id'], t['ready_asset_id'])
    p.need(a is None or a['id'] in allowed, 'newer or unrelated live feed; no mutations allowed')
    if a is not None:
        raw = host.content(a)
        p.check_asset(a, len(raw), tx.digest(raw))
        m = p.validate_manifest(json.loads(raw))
        p.need(m['build'] <= t['manifest']['build'], 'old transaction cannot replace newer feed')
    return a


def _trusted_live(host):
    """An imported/unknown feed is NOT silently adopted as this channel."""
    r, a, raw, m = p.live(host)
    cfg = {k: m[k] for k in ('build', 'version', 'notes')}
    record_asset = p.named(r, tx.record_name(m['build']), required=False)
    boot = p.named(r, bootstrap_name(m['build']), required=False)
    p.need(bool(record_asset) != bool(boot), 'live feed must have one exact durable transaction')
    blob = host.content(record_asset or boot)
    p.check_asset(record_asset or boot, len(blob), tx.digest(blob))
    saved = json.loads(blob)
    t = tx.record(host, cfg, saved['commit']) if record_asset else bootstrap_record(host, cfg, saved['commit'])
    p.need(t is not None and t['manifest'] == m and t['ready_asset_id'] == a['id']
           and tx.raw_manifest(m) == raw, 'unrelated live feed transaction')
    return m


def decision(host, source):
    c, commit = source['config'], source['commit']
    r = host.release_optional()
    tag = host.api('git/ref/tags/' + CHANNEL, missing=True)
    if r is None:
        p.need(tag is None or tag.get('object', {}).get('type') == 'commit'
               and tag['object'].get('sha') == commit, 'existing bootstrap tag is unrelated; never move tag')
        return 'build', None, True
    p.need(tag is not None, 'release tag missing')
    boot = bootstrap_record(host, c, commit)
    normal = tx.record(host, c, commit)
    p.need(not (boot and normal), 'ambiguous bootstrap/mature transactions')
    if boot or normal:
        _guard_current(host, boot or normal, bootstrap=bool(boot))
        return 'resume', boot or normal, bool(boot)
    a = p.named(r, 'latest.json', required=False)
    if a is None:
        p.need(not r['assets'], 'partial or unrelated channel without exact durable transaction; never rebuild')
        p.need(tag.get('object', {}).get('type') == 'commit' and tag['object'].get('sha') == commit,
               'fresh release tag is unrelated')
        return 'build', None, True
    old = _trusted_live(host)
    p.need(c['build'] > old['build'], 'same/older build without exact transaction cannot rebuild')
    p.need(p.named(r, p.ipa_name(c), required=False) is None
           and p.named(r, f'latest-build{c["build"]}.ready.json', required=False) is None,
           'same build partial assets without exact transaction; never rebuild')
    return 'build', None, False


def prepare(env, output, env_file, *, host=None):
    e = context(env)
    source = _source_snapshot(e)
    _outside_source(output, 'prepare output/env file must stay outside source')
    _outside_source(env_file, 'prepare output/env file must stay outside source', allow_existing_dir=False)
    host = host or Host()
    identity(host, e)
    mode, _, _ = decision(host, source)
    p.need(_source_snapshot(e) == source, 'source changed during prepare')
    c = source['config']
    with Path(env_file).open('a') as out:
        out.write(f'APP_MODE={mode}\nAPP_BUILD={c["build"]}\nAPP_IPA={p.ipa_name(c)}\nAPP_PUBLISH_ALLOWED=1\n')
    return mode


def bootstrap_activate(host, t, output):
    c = {k: t['manifest'][k] for k in ('build', 'version', 'notes')}
    p.need(bootstrap_record(host, c, t['commit']) == t, 'bootstrap durable record changed')
    entry = _guard_current(host, t, bootstrap=True)
    online_at_entry = entry is not None
    m, raw = t['manifest'], tx.raw_manifest(t['manifest'])
    tx.save_state(output, phase='bootstrap_verified', build=m['build'], commit=t['commit'])
    try:
        if not online_at_entry:
            host.rename(tx.asset_id(host.release(), t['ready_asset_id']), 'latest.json')
        r, active, actual_raw, actual = p.live(host)
        p.need(active['id'] == t['ready_asset_id'] and actual_raw == raw and actual == m, 'bootstrap activation mismatch')
        if not online_at_entry:
            host.metadata(r, {'name': f'测试版 {m["version"]} / build {m["build"]}',
                          'body': m['notes'] + '\n\nApp commit ' + t['commit'] + '\n未代安装或真机验收。', 'prerelease': True})
        p.need(host.tag() == t['tag_object'], 'bootstrap tag changed')
        p.need(host.public_manifest() == raw, 'anonymous public feed mismatch')
        host.public_ipa(m)
        _, active, final_raw, final_manifest = p.live(host)
        p.need(active['id'] == t['ready_asset_id'] and final_raw == raw and final_manifest == m
               and host.tag() == t['tag_object'], 'bootstrap final feed/tag mismatch')
        return tx.save_state(output, phase='PUBLISHED_PUBLIC_FEED_VERIFIED', build=m['build'], commit=t['commit'],
                 mode='verify_only_already_online' if online_at_entry else 'bootstrap',
                 manifest_url=f'https://github.com/{PUBLIC}/releases/download/{CHANNEL}/latest.json',
                 ipa_sha256=m['sha256'], ipa_bytes=m['size'], old_assets_retained=True)
    except BaseException:
        outcome = 'not_attempted_already_online' if online_at_entry else 'no_previous_feed_recovery_required'
        if not online_at_entry:
            try:
                current = p.named(host.release(), 'latest.json', required=False)
                if current and current['id'] == t['ready_asset_id'] and host.tag() == t['tag_object']:
                    host.rename(current, t['ready_name'])
                p.need(p.named(host.release(), 'latest.json', required=False) is None, 'another feed exists')
                outcome = 'no_previous_feed_retained'
            except BaseException:
                pass
        tx.save_state(output, phase='PUBLICATION_REVERIFY_FAILED' if online_at_entry else 'BOOTSTRAP_FAILED',
                      build=m['build'], commit=t['commit'], rollback=outcome)
        raise


def bootstrap_publish(host, ipa, manifest, output, commit):
    """Called only after ACTION policy authorization; no fake old manifest."""
    p.need(host._approved == {'commit': commit, 'manifest': manifest}, 'bootstrap requires verified candidate')
    c = {k: manifest[k] for k in ('build', 'version', 'notes')}
    host._bootstrap_config = c
    r = host.release()  # create only now, after complete candidate verification
    old = bootstrap_record(host, c, commit)
    if old:
        p.need(old['manifest'] == manifest, 'same build bootstrap refers to different bytes')
        return bootstrap_activate(host, old, output)
    p.need(p.named(r, 'latest.json', required=False) is None, 'bootstrap cannot overwrite existing live feed')
    allowed_names = {p.ipa_name(c), f'latest-build{c["build"]}.ready.json'}
    p.need(all(a['name'] in allowed_names for a in r['assets']), 'unrelated pre-bootstrap assets')
    p.need(host.tag().get('type') == 'commit' and host.tag().get('sha') == commit, 'bootstrap tag must be exact source')
    package = p.ensure_asset(host, Path(ipa), manifest['sha256'])
    readyfile = Path(output) / f'latest-build{c["build"]}.ready.json'
    readyfile.write_bytes(tx.raw_manifest(manifest))
    ready = p.ensure_asset(host, readyfile, p.sha(readyfile))
    t = dict(schema=BOOT_SCHEMA, repository=PUBLIC, channel=CHANNEL, release_id=r['id'],
             tag_object=host.tag(), commit=commit, manifest=manifest, new_ipa_id=package['id'],
             ready_asset_id=ready['id'], ready_name=readyfile.name)
    transaction = Path(output) / bootstrap_name(c['build'])
    transaction.write_bytes(tx.raw_manifest(t))
    p.ensure_asset(host, transaction, p.sha(transaction))
    p.need(bootstrap_record(host, c, commit) == t, 'bootstrap transaction readback mismatch')
    return bootstrap_activate(host, t, output)


class _BootstrapBoundary(Exception):
    """Exit the legacy wrapper after policy authorization, before mature tx."""


class _BootstrapPolicyHost:
    """Transparent GET/verification adapter with one policy-to-tx boundary.

    p.publish first calls policy.candidate, then require_private. Only the latter
    call (after candidate's final approval) exits into our bootstrap transaction.
    No mature tx function or legacy repository constant is monkeypatched.
    """
    def __init__(self, host):
        object.__setattr__(self, '_host', host)

    def __getattr__(self, key):
        return getattr(self._host, key)

    def __setattr__(self, key, value):
        setattr(self._host, key, value)

    def require_private(self):
        self._host.require_private()
        if self._host._approved is not None:
            raise _BootstrapBoundary()


def _receive(host, env, source, ids, output):
    proof = provenance(host, env, ids)
    work = Path(tempfile.mkdtemp(prefix='candidate-', dir=output))
    for meta in proof['artifacts']:
        host.download_artifact(copy.deepcopy(meta), work / (meta['role'] + '.zip'))
    p.need(provenance(host, env, ids) == proof, 'artifact metadata changed during receive')
    _archives(work, proof)
    with checked._zip(work / 'ipa.zip', MAX_IPA, 1) as z:
        name = p.ipa_name(source['config'])
        p.need(z.namelist() == [name], 'original artifact must contain only the expected plaintext IPA')
        fd = os.open(work / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, 'wb') as out, z.open(name) as stream:
            while block := stream.read(1024 * 1024):
                out.write(block)
    with checked._zip(work / 'evidence.zip', checked.MAX_EVIDENCE) as z:
        for name, limit in (('ipa-verification.json', 8_000_000), ('SHA256SUMS', 4096)):
            p.need(z.getinfo(name).file_size <= limit, 'receipt/sums size limit')
            fd = os.open(work / name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, 'wb') as out:
                out.write(z.read(name))
    return work


def publish(env, output, artifact_id, evidence_artifact_id, *, host=None, ipa=None, evidence=None, sums=None):
    e = context(env)
    p.need(e == context(os.environ), 'publish environment must be actual Actions context')
    source = _source_snapshot(e)
    host = host or Host()
    identity(host, e)
    mode, _, bootstrap = decision(host, source)
    p.need(mode == 'build', 'exact durable transaction exists; use resume, never rebuild')
    output = _work(output)
    ids = {'ipa': artifact_id, 'evidence': evidence_artifact_id}
    work = _receive(host, e, source, ids, output)
    provided = (ipa, evidence, sums)
    if any(x is not None for x in provided):
        p.need(all(x is not None for x in provided), 'supply all optional IPA/evidence/sums paths together')
        for path, expected in zip(provided, (work / p.ipa_name(source['config']), work / 'ipa-verification.json', work / 'SHA256SUMS')):
            checked._file(path, MAX_IPA)
            p.need(Path(path).stat().st_size == expected.stat().st_size and p.sha(path) == p.sha(expected),
                   'provided files differ from original artifacts')
    host._approved = None
    adapter = _BootstrapPolicyHost(host) if bootstrap else host
    request = {'action': ACTION, 'env': e, 'host': adapter,
               'ipa': str(work / p.ipa_name(source['config'])), 'evidence': str(work / 'ipa-verification.json'),
               'sums': str(work / 'SHA256SUMS'), 'artifact_id': artifact_id, 'evidence_artifact_id': evidence_artifact_id}
    try:
        return p.publish(adapter, None, None, output, existing_request=request)
    except _BootstrapBoundary:
        p.need(bootstrap and host._approved is not None, 'bootstrap boundary without complete candidate authorization')
        approved = host._approved
        p.need(approved['commit'] == source['commit'], 'bootstrap source changed')
        with tx.trap_signals():
            return bootstrap_publish(host, Path(request['ipa']), approved['manifest'], output, approved['commit'])


def resume(env, output, *, host=None):
    """Exact source durable continuation; NO current-run build/artifacts needed."""
    e = context(env)
    source = _source_snapshot(e)
    host = host or Host()
    identity(host, e)
    mode, record, bootstrap = decision(host, source)
    p.need(mode == 'resume' and record is not None, 'exact source durable transaction absent')
    p.need(_source_snapshot(e) == source, 'source changed before resume')
    host._approved = {'commit': source['commit'], 'manifest': record['manifest']}
    with tx.trap_signals():
        if bootstrap:
            return bootstrap_activate(host, record, _work(output))
        p.need(hasattr(tx, 'destination') and tx.destination(host) == (PUBLIC, CHANNEL),
               'mature transaction fixed-public destination adapter not installed')
        return tx.resume(host, source['config'], _work(output), source['commit'])


def main(argv=None):
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('action', choices=('prepare', 'publish', 'resume'))
    cli.add_argument('--output', type=Path, required=True)
    cli.add_argument('--env-file', type=Path)
    cli.add_argument('--artifact-id', type=int)
    cli.add_argument('--evidence-artifact-id', type=int)
    for name in ('ipa', 'evidence', 'sums'):
        cli.add_argument('--' + name, type=Path)
    args = cli.parse_args(argv)
    try:
        if args.action == 'prepare':
            p.need(args.env_file is not None or bool(os.environ.get('GITHUB_ENV')), 'GITHUB_ENV or --env-file required')
            result = prepare(os.environ, args.output, args.env_file or Path(os.environ['GITHUB_ENV']))
            print('SINGLE PUBLIC CHANNEL:', result)
        elif args.action == 'resume':
            result = resume(os.environ, args.output)
            print('SINGLE PUBLIC CHANNEL:', result['phase'])
        else:
            p.need(checked.positive(args.artifact_id) and checked.positive(args.evidence_artifact_id), 'both artifact IDs required')
            result = publish(os.environ, args.output, args.artifact_id, args.evidence_artifact_id,
                             ipa=args.ipa, evidence=args.evidence, sums=args.sums)
            print('SINGLE PUBLIC CHANNEL:', result['phase'])
        return 0
    except BaseException as exc:
        # Never expose HTTP Location, bodies, raw errors, local env or secrets.
        print('SINGLE PUBLICATION BLOCKED:', type(exc).__name__)
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
