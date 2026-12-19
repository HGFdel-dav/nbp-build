#!/usr/bin/env python3
"""Fixed-repository cloud transport; no CLI entry point or implicit retry.

SourceAPI uses CLOUD_BUILD_TOKEN, restricted to the public build repository.
PrivateHost uses the private workflow's GH_TOKEN (github.token), NOT a user PAT.
Constructors accept environment variable NAMES, never token values. Controller
must validate its workflow context and the pending deployment before approval.
"""
from pathlib import Path
import base64
import datetime as dt
import hashlib
import json
import os
import re
import subprocess
import tempfile
import urllib.error
import urllib.parse
import urllib.request

import app_release as p

PUBLIC = 'HGFdel-dav/nbp-build'
PUBLIC_ID = 1485508175
PRIVATE = 'Niubiprass/OpenMinis'
PRIVATE_ID = 1392495730
RELEASE_ID = 455434806
CHANNEL = 'beta-latest'
BRANCH = 'ios15-160652-four-features'
TAG_SHA = 'ce7a2298de2cd999bdf8ad44c73dc8a67b908f58'
WORKFLOW_ID = 449112496
ENVIRONMENT_ID = 29756761379
SOURCE_TOKEN_ENV = 'CLOUD_BUILD_TOKEN'
PRIVATE_TOKEN_ENV = 'GH_TOKEN'
APPROVAL_COMMENT = 'Approve exact correlated OpenMinis cloud build.'
JSON_LIMIT = 2_000_000
CHUNK = 1024 * 1024
MAX_ARTIFACT = 1_000_000_000
MAX_IPA = 900_000_000


def _need(ok, message):
    if not ok:
        raise ValueError(message)


def _positive(value):
    return type(value) is int and 0 < value < 2**53


def _hex(value, length):
    return isinstance(value, str) and re.fullmatch('[a-f0-9]{%d}' % length, value) is not None


def _path(path):
    _need(isinstance(path, str) and len(path) <= 2048, 'invalid repository-relative path')
    parts = path.split('?')
    _need(len(parts) <= 2 and re.fullmatch(r'[A-Za-z0-9_./-]*', parts[0]) is not None
          and not parts[0].startswith('/') and not parts[0].endswith('/')
          and all(s not in ('.', '..', '') for s in parts[0].split('/')) if parts[0] else len(parts) == 1,
          'invalid repository-relative path')
    if len(parts) == 2:
        _need(bool(parts[1]) and re.fullmatch(r'[A-Za-z0-9_=&.,:+-]+', parts[1]) is not None,
              'invalid API query')
        pairs = urllib.parse.parse_qsl(parts[1], keep_blank_values=True)
        _need(len(pairs) <= 20 and len({k for k, _ in pairs}) == len(pairs)
              and all(re.fullmatch(r'[A-Za-z0-9_]+', k) and v for k, v in pairs), 'invalid API query')
    return path


def _bounded(response, limit):
    try:
        raw = bytearray()
        while True:
            chunk = response.read(min(CHUNK, limit + 1 - len(raw)))
            if not chunk:
                return bytes(raw)
            raw.extend(chunk)
            _need(len(raw) <= limit, 'HTTP body exceeds size limit')
    except ValueError:
        raise
    except Exception:
        raise RuntimeError('HTTP body read failed') from None


def _json_bytes(raw):
    try:
        return json.loads(raw)
    except Exception:
        raise ValueError('invalid bounded API JSON') from None


def _cdn(location, kind):
    """Validate signed URLs, not their opaque signature; never return/log errors."""
    try:
        _need(isinstance(location, str) and 0 < len(location) <= 16384
              and all(32 < ord(c) < 127 for c in location), 'invalid signed download redirect')
        u = urllib.parse.urlsplit(location)
        _need(u.scheme == 'https' and u.username is None and u.password is None
              and u.port is None and not u.fragment and '\\' not in location,
              'invalid signed download redirect')
        _need(not re.search(r'%(?![0-9A-Fa-f]{2})', location), 'invalid signed download redirect')
        path = urllib.parse.unquote(u.path)
        _need(not any(s in ('.', '..') for s in path.split('/')), 'invalid signed download redirect')
        release = (u.hostname == 'release-assets.githubusercontent.com'
                   and path.startswith('/github-production-release-asset/'))
        artifact = (kind == 'artifact' and (
            (re.fullmatch(r'productionresultssa[0-9]{1,3}\.blob\.core\.windows\.net', u.hostname or '')
             and path.startswith('/actions-results/'))
            or (u.hostname == 'objects.githubusercontent.com'
                and path.startswith('/github-production-repository-file-'))))
        _need(release or artifact, 'invalid signed download redirect')
        pairs = urllib.parse.parse_qsl(u.query, keep_blank_values=True, strict_parsing=True)
        _need(len({k for k, _ in pairs}) == len(pairs), 'invalid signed download redirect')
        q = dict(pairs)
        _need(bool(q.get('sig')) and q.get('spr') == 'https' and bool(q.get('se'))
              and ('sp' not in q or q['sp'] == 'r'), 'invalid signed download redirect')
        expiry = dt.datetime.fromisoformat(q['se'].replace('Z', '+00:00'))
        _need(expiry.tzinfo is not None and expiry > dt.datetime.now(dt.timezone.utc),
              'expired signed download redirect')
        return location
    except Exception:
        raise ValueError('expired or malformed signed download redirect') from None


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


class _Transport:
    def __init__(self, repository, token_name, intent_dir):
        self.repository, self.token_name = repository, token_name
        self.intent_dir = Path(intent_dir) if intent_dir is not None else None
        self.opener = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

    def _token(self):
        token = os.environ.get(self.token_name)
        _need(isinstance(token, str) and re.fullmatch(r'[A-Za-z0-9_.-]{1,2048}', token) is not None,
              'required scoped token unavailable: ' + self.token_name)
        return token

    def _intent(self, method, path, **safe):
        if self.intent_dir is None:
            return
        out = self.intent_dir
        _need(not out.is_symlink(), 'unsafe intent directory')
        out.mkdir(parents=True, exist_ok=True, mode=0o700)
        value = dict(method=method, path=path, repository=self.repository, **safe)
        for index in range(1, 100001):
            try:
                with (out / f'host-intent-{index:06d}.json').open('x', encoding='utf-8') as stream:
                    json.dump(value, stream, sort_keys=True)
                    stream.write('\n')
                    stream.flush()
                    os.fsync(stream.fileno())
                return
            except FileExistsError:
                continue
        raise ValueError('intent index exhausted')

    def _open(self, url, *, method='GET', data=None, auth=True,
              accept='application/vnd.github+json', content_type=None):
        # Only internal callers construct authenticated URLs. Double-check scope
        # at the final transport boundary, before reading any token.
        try:
            u = urllib.parse.urlsplit(url)
            base = '/repos/' + self.repository
            allowed = (u.scheme == 'https' and u.port is None and u.username is None
                       and u.password is None and not u.fragment)
            if auth:
                allowed = allowed and ((u.hostname == 'api.github.com'
                    and (u.path == base or u.path.startswith(base + '/')))
                    or (self.repository == PRIVATE and u.hostname == 'uploads.github.com'
                        and u.path == base + f'/releases/{RELEASE_ID}/assets'))
            else:
                allowed = allowed and method == 'GET' and data is None and u.hostname in (
                    'github.com', 'release-assets.githubusercontent.com', 'objects.githubusercontent.com') or (
                    allowed and not auth and method == 'GET' and data is None
                    and re.fullmatch(r'productionresultssa[0-9]{1,3}\.blob\.core\.windows\.net', u.hostname or '') is not None)
            _need(allowed, 'fixed HTTPS repository scope required')
            headers = {'Accept': accept, 'User-Agent': 'OpenMinis-Cloud-Release',
                       'Cache-Control': 'no-cache', 'X-GitHub-Api-Version': '2022-11-28'}
            if auth:
                headers['Authorization'] = 'Bearer ' + self._token()
            if content_type:
                headers['Content-Type'] = content_type
            req = urllib.request.Request(url, method=method, data=data, headers=headers)
            return self.opener.open(req, timeout=90)
        except urllib.error.HTTPError as error:
            return error
        except ValueError:
            raise ValueError('invalid request or required scoped token unavailable') from None
        except Exception:
            raise RuntimeError('fixed GitHub transport failed; no automatic retry') from None

    def _json(self, path, *, method='GET', body=None, expected=200):
        _path(path)
        url = 'https://api.github.com/repos/' + self.repository + ('/' + path if path else '')
        data = None if body is None else json.dumps(body, separators=(',', ':')).encode()
        with self._open(url, method=method, data=data, content_type='application/json') as response:
            _need(response.status == expected, 'fixed API operation refused; no automatic retry')
            raw = _bounded(response, JSON_LIMIT)
        if expected == 204:
            _need(not raw, 'unexpected dispatch response body')
            return None
        return _json_bytes(raw)

    def _stream(self, path, kind):
        url = 'https://api.github.com/repos/' + self.repository + '/' + _path(path)
        response = self._open(url, accept='application/octet-stream')
        if response.status == 200:
            return response
        try:
            _need(response.status == 302, 'authenticated asset download refused')
            location = _cdn(response.headers.get('Location', ''), kind)
        finally:
            response.close()
        # New request/opener with neither Authorization nor Cookie. No redirect
        # chain, cookie jar, ambient proxy or CLI auto-headers are ever used.
        response = self._open(location, auth=False, accept='application/octet-stream')
        if response.status != 200:
            response.close()
            raise ValueError('signed download refused; no automatic retry')
        return response


def _verify_stream(response, size, sha256, output=None):
    count, h = 0, hashlib.sha256()
    try:
        while True:
            chunk = response.read(min(CHUNK, size + 1 - count))
            if not chunk:
                break
            count += len(chunk)
            _need(count <= size, 'stream exceeds expected size')
            h.update(chunk)
            if output is not None:
                output.write(chunk)
    except ValueError:
        raise
    except Exception:
        raise RuntimeError('stream interrupted; no automatic retry') from None
    _need(count == size and h.hexdigest() == sha256, 'stream size/SHA256 mismatch')


class SourceAPI(_Transport):
    def __init__(self, token_name=SOURCE_TOKEN_ENV, *, intent_dir=None):
        _need(token_name == SOURCE_TOKEN_ENV, 'fixed build token environment name required')
        super().__init__(PUBLIC, token_name, intent_dir)

    def json(self, path):
        return self._json(path)

    def dispatch(self, test_mode, request_id):
        _need(test_mode in ('full', 'smart') and _hex(request_id, 32), 'invalid correlated build dispatch')
        path = f'actions/workflows/{WORKFLOW_ID}/dispatches'
        self._intent('POST', path, request_id=request_id, test_mode=test_mode)
        return self._json(path, method='POST', expected=204, body={
            'ref': 'main', 'inputs': {'test_mode': test_mode, 'release_request': request_id}})

    def approve_pending(self, run_id, env_id=ENVIRONMENT_ID):
        _need(_positive(run_id) and type(env_id) is int and env_id == ENVIRONMENT_ID,
              'fixed pending deployment approval required')
        path = f'actions/runs/{run_id}/pending_deployments'
        self._intent('POST', path, run_id=run_id, environment_id=env_id)
        return self._json(path, method='POST', body={
            'environment_ids': [ENVIRONMENT_ID], 'state': 'approved', 'comment': APPROVAL_COMMENT})

    def download_artifact(self, meta, target):
        required = {'role', 'id', 'name', 'size', 'sha256'}
        _need(isinstance(meta, dict) and required <= set(meta)
              and set(meta) <= required | {'created_at', 'updated_at', 'expires_at'},
              'normalized verified artifact metadata required')
        _need(meta['role'] in ('delivery', 'evidence') and _positive(meta['id'])
              and p.asset_name(meta['name']) and _positive(meta['size'])
              and meta['size'] <= MAX_ARTIFACT and _hex(meta['sha256'], 64),
              'invalid normalized artifact identity/digest')
        target = Path(target)
        _need(not target.exists() and not target.is_symlink(), 'artifact target must be absent')
        temp = None
        try:
            with tempfile.NamedTemporaryFile(dir=target.parent, prefix='.cloud-artifact-', delete=False) as output:
                temp = Path(output.name)
                with self._stream(f'actions/artifacts/{meta["id"]}/zip', 'artifact') as response:
                    _verify_stream(response, meta['size'], meta['sha256'], output)
                output.flush()
                os.fsync(output.fileno())
            # Atomic non-replacing install: preserve a destination created while
            # the download was in flight rather than overwriting it.
            os.link(temp, target)
            return target
        finally:
            if temp is not None:
                temp.unlink(missing_ok=True)


class PrivateHost(_Transport):
    """Private installation-token host for the unchanged durable release transaction."""
    access_scope = 'private_authenticated'

    def __init__(self, commit, build, token_name=PRIVATE_TOKEN_ENV, *, intent_dir=None):
        _need(_hex(commit,40) and type(build) is int and build>=435 and build<2**53,'future reviewed source/build required')
        _need(token_name==PRIVATE_TOKEN_ENV,'fixed private workflow token environment required')
        super().__init__(PRIVATE,token_name,intent_dir)
        self.commit,self.build=commit,build
        self.ipa_name=f'Minis-1.16-build{build}-iOS15.5.ipa'
        self.allowed_uploads={self.ipa_name,f'latest-build{build}.ready.json',f'update-build{build}.transaction.json'}
        self.retained=None

    def api(self,path,method='GET',body=None):
        _path(path)
        if method!='GET':
            _need(method=='PATCH' and isinstance(body,dict),'private mutation must be a fixed PATCH')
            if path==f'releases/{RELEASE_ID}':
                _need(set(body)=={'name','body','prerelease'} and isinstance(body['name'],str) and isinstance(body['body'],str) and type(body['prerelease']) is bool,'fixed release metadata fields only')
            else:
                _need(re.fullmatch(r'releases/assets/[1-9][0-9]*',path) is not None and set(body)=={'name'} and p.asset_name(body['name']) and body['name'].endswith('.json'),'fixed manifest rename fields only')
            self._intent(method,path,fields=sorted(body))
        else:_need(body is None,'GET body refused')
        return self._json(path,method=method,body=body)

    def release(self):
        r=self.api('releases/tags/'+CHANNEL)
        _need(r.get('id')==RELEASE_ID and r.get('tag_name')==CHANNEL and r.get('draft') is False and not r.get('immutable',False),'original mutable private beta release required')
        rows=r.get('assets',[])
        _need(isinstance(rows,list) and len(rows)<1000 and len({a['id'] for a in rows})==len(rows) and len({a['name'] for a in rows})==len(rows),'complete unique release assets required')
        # REST embeds only an initial page for large releases: fetch all pages.
        assets=[]
        for page in range(1,12):
            chunk=self.api(f'releases/{RELEASE_ID}/assets?per_page=100&page={page}')
            _need(isinstance(chunk,list) and len(chunk)<=100,'release asset page required')
            assets.extend(chunk)
            if len(chunk)<100:break
        else:raise ValueError('too many release assets')
        _need(len({a['id'] for a in assets})==len(assets) and len({a['name'] for a in assets})==len(assets),'duplicate release asset pages')
        r['assets']=assets
        return r

    def tag(self):
        obj=self.api('git/ref/tags/'+CHANNEL).get('object',{})
        _need(obj.get('sha')==TAG_SHA and obj.get('type')=='commit','fixed beta tag anchor changed')
        return obj

    def anonymous_404(self,url):
        allowed=['https://github.com/'+PRIVATE,'https://github.com/'+PRIVATE+'/releases/tags/'+CHANNEL,
                 'https://github.com/'+PRIVATE+'/releases/download/'+CHANNEL+'/latest.json']
        _need(url in allowed or url=='https://github.com/'+PRIVATE+'/releases/download/'+CHANNEL+'/'+self.ipa_name,'fixed private visibility probe required')
        with self._open(url,auth=False) as r:_need(r.status==404,'private release must not become anonymously visible')

    def _transaction(self,release=None):
        # Derive rename authority from the already persisted, fully validated
        # transaction, never from a caller-supplied asset name or arbitrary ID.
        r=release if release is not None else self.release()
        if p.named(r,f'update-build{self.build}.transaction.json',required=False) is None:
            return None
        import app_release_transaction as tx
        config=p.config(p.ROOT/'scripts/app-release.json')
        _need(config['build']==self.build,'transaction build differs from pinned source')
        t=tx.record(self,config,self.commit)
        _need(t is not None and t['ready_name']==f'latest-build{self.build}.ready.json'
              and len({t['old_asset_id'],t['ready_asset_id'],t['new_ipa_id']})==3,
              'exact feed transaction identity required')
        return t

    def _transaction_names(self,t,ident):
        if t is None:return None
        if ident==t['ready_asset_id']:
            return {'latest.json',t['ready_name']}
        if ident==t['old_asset_id']:
            old=p.validate_manifest(json.loads(base64.b64decode(t['old_manifest_b64'],validate=True)))
            return {'latest.json',f'latest-build{old["build"]}.json',
                    f'latest-build{old["build"]}.previous-{ident}.json'}
        return None

    def require_private(self):
        repo=self.api('')
        _need(repo.get('id')==PRIVATE_ID and repo.get('full_name')==PRIVATE and repo.get('private') is True and repo.get('owner',{}).get('login')=='Niubiprass' and repo.get('permissions',{}).get('push') is True,'private owner/repository/write scope required')
        ref=self.api('git/ref/heads/'+BRANCH).get('object',{})
        _need(ref.get('sha')==self.commit and ref.get('type')=='commit','private canonical source changed')
        self.tag()
        self.anonymous_404('https://github.com/'+PRIVATE)
        self.anonymous_404('https://github.com/'+PRIVATE+'/releases/tags/'+CHANNEL)
        self.anonymous_404('https://github.com/'+PRIVATE+'/releases/download/'+CHANNEL+'/latest.json')
        release=self.release();rows=release['assets'];transaction=self._transaction(release)
        if self.retained is None:self.retained={a['id']:{k:a[k] for k in ('name','size','digest','state')} for a in rows}
        else:
            actual={a['id']:a for a in rows}
            for ident,before in self.retained.items():
                _need(ident in actual and all(actual[ident].get(k)==before[k] for k in ('size','digest','state')),'retained release asset changed')
                old_name,new_name=before['name'],actual[ident]['name']
                if old_name!=new_name:
                    allowed=self._transaction_names(transaction,ident)
                    _need(allowed is not None and old_name in allowed and new_name in allowed,
                          'asset renamed outside this exact persistent feed transaction')

    def asset_stream(self,a):
        _need(isinstance(a,dict) and _positive(a.get('id')),'fixed asset ID required')
        return self._stream(f'releases/assets/{a["id"]}','release')

    def content(self,a):
        _need(p.asset_name(a.get('name')),'manifest asset name required')
        limit=262144 if a['name'].endswith('.transaction.json') else 65536
        with self.asset_stream(a) as r:return _bounded(r,limit)

    def upload(self,path):
        path=Path(path)
        _need(not path.is_symlink() and path.is_file() and path.stat().st_nlink==1,'upload must be a regular nonlinked file')
        _need(path.name in self.allowed_uploads,'only own original IPA/ready/transaction may upload')
        self.require_private()
        _need(p.named(self.release(),path.name,required=False) is None,'asset already exists; never upload twice')
        url=f'https://uploads.github.com/repos/{PRIVATE}/releases/{RELEASE_ID}/assets?name='+urllib.parse.quote(path.name,safe='')
        self._intent('POST',f'releases/{RELEASE_ID}/assets',name=path.name,size=path.stat().st_size,sha256=p.sha(path))
        if path.name==self.ipa_name:
            _need(4<=path.stat().st_size<=MAX_IPA,'IPA upload size limit')
            fd,name=tempfile.mkstemp(prefix='cloud-upload-',suffix='.json',dir=path.parent);os.close(fd);response=Path(name)
            try:
                command=['curl','-qfsS','--proto','=https','--max-time','900','-X','POST','-H','@-','-H','Content-Type: application/octet-stream','-H','Accept: application/vnd.github+json','-H','X-GitHub-Api-Version: 2022-11-28','--data-binary','@'+str(path),'-o',str(response),url]
                result=subprocess.run(command,input=('Authorization: Bearer '+self._token()+'\n').encode(),capture_output=True,env={'PATH':'/usr/bin:/bin','HOME':str(path.parent),'LC_ALL':'C'},timeout=930)
                _need(result.returncode==0,'IPA upload failed; inspect existing asset, no automatic retry')
                raw=response.read_bytes();_need(len(raw)<=JSON_LIMIT,'upload JSON limit');a=_json_bytes(raw)
                _need(a.get('name')==path.name,'uploaded IPA asset name differs');p.check_asset(a,path.stat().st_size,p.sha(path))
            finally:response.unlink(missing_ok=True)
        else:
            _need(0<path.stat().st_size<=262144,'release JSON upload limit')
            with self._open(url,method='POST',data=path.read_bytes(),content_type='application/octet-stream') as r:
                _need(r.status==201,'manifest upload failed; no automatic retry');a=_json_bytes(_bounded(r,JSON_LIMIT))
                _need(a.get('name')==path.name,'uploaded manifest asset name differs');p.check_asset(a,path.stat().st_size,p.sha(path))

    def rename(self,a,name):
        _need(isinstance(a,dict) and _positive(a.get('id')) and p.asset_name(name),'exact manifest ID/name required')
        self.require_private()
        release=self.release();matches=[x for x in release['assets'] if x['id']==a['id']]
        _need(len(matches)==1,'feed asset ID disappeared')
        current=matches[0]
        _need(all(current.get(k)==a.get(k) for k in ('size','digest','state')),
              'feed asset bytes changed before rename')
        # Mature recovery can retain a pre-recovery object. Re-read its CURRENT
        # name by exact ID rather than weakening the permitted transitions.
        t=self._transaction(release);allowed=self._transaction_names(t,a['id'])
        _need(allowed is not None and current['name'] in allowed and name in allowed,
              'rename is not owned by this exact durable feed transaction')
        collision=p.named(release,name,required=False)
        _need(collision is None or collision['id']==current['id'],'another feed owns the destination name')
        if current['name']==name:return current
        return self.api(f'releases/assets/{a["id"]}','PATCH',{'name':name})

    def metadata(self,r,body):
        _need(r.get('id')==RELEASE_ID,'fixed release metadata required')
        self.require_private();return self.api(f'releases/{RELEASE_ID}','PATCH',body)

    def public_manifest(self):
        self.require_private();return self.content(p.named(self.release(),'latest.json'))

    def public_ipa(self,m):
        p.validate_manifest(m)
        _need(m['build']==self.build and m['ipa']==self.ipa_name,'own verified build required')
        self.require_private();asset=p.named(self.release(),m['ipa']);p.check_asset(asset,m['size'],m['sha256'])
        self.anonymous_404('https://github.com/'+PRIVATE+'/releases/download/'+CHANNEL+'/'+self.ipa_name)
        with self.asset_stream(asset) as r:_verify_stream(r,m['size'],m['sha256'])
        self.require_private()
