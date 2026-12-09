#!/usr/bin/env python3
"""Independent, fail-closed private diagnostic delivery. Stdlib; no import actions.
CLI: python -Bu nbp_private_evidence.py [upload], with only NBP_CONTEXT_FILE and
NBP_EVIDENCE_TOKEN. Success is silent and requires evidence-result.json, not a
build-success claim. Never retries, resumes, follows URLs, edits or deletes drafts.
"""
import hashlib
import http.client
import json
import os
import re
import signal
import stat
import sys
from contextlib import contextmanager

REPO = 'Niubiprass/OpenMinis'
REPO_ID = 1392495730
BRANCH = 'ios15-160652-four-features'
CONTROL = 'HGFdel-dav/nbp-build'
CONTROL_ID = 1485508175
BASE = '/repos/' + REPO
RELEASES = BASE + '/releases'
HEAD = BASE + '/git/ref/heads/' + BRANCH
TAG_REF = BASE + '/git/ref/tags/'
PREFIX = 'nbp-private-log-'
FAILURE_PREFIX = 'nbp-private-evidence-failure-'
PAGE = RELEASES + '?per_page=100&page='
NAMES = ('build.log', 'receipt.json')
SECRET = 'NBP_EVIDENCE_TOKEN'
CAP = 512 * 1024 * 1024
CHUNK = 64 * 1024
LINE_CAP = 1024 * 1024
JSON_CAP = 4 * 1024 * 1024
MAX_PAGES = 500
CONTROL_KEYS = {'GITHUB_ENV', 'GITHUB_OUTPUT', 'GITHUB_STATE', 'GITHUB_STEP_SUMMARY', 'GITHUB_PATH'}
ABSENT = object()
FIXED_ERROR = 'PRIVATE_EVIDENCE_UNCONFIRMED'
_signal_cancelled = False


class Refused(Exception):
    def __init__(self):
        super().__init__(FIXED_ERROR)


class Cancelled(BaseException):
    pass


def need(ok):
    if not ok:
        raise Refused()


def match(pattern, value):
    return isinstance(value, str) and re.fullmatch(pattern, value) is not None


def positive(value):
    return type(value) is int and value > 0


def pat(value):
    return (isinstance(value, str) and 0 < len(value) <= 4096
            and match(r'(?:ghp_[A-Za-z0-9]+|github_pat_[A-Za-z0-9_]+)', value))


def decode(raw):
    def pairs(items):
        obj = dict(items)
        need(len(obj) == len(items))
        return obj
    def bad(_):
        raise Refused()
    try:
        return json.loads(raw.decode('utf-8'), object_pairs_hook=pairs, parse_constant=bad)
    except (ValueError, UnicodeError, RecursionError):
        raise Refused() from None


def encode(obj):
    return (json.dumps(obj, sort_keys=True, separators=(',', ':')) + '\n').encode('utf-8')


def shape(obj, keys):
    need(type(obj) is dict and set(obj) == set(keys.split()))


def absolute(path):
    need(isinstance(path, str) and path.startswith('/') and '\x00' not in path
         and os.path.normpath(path) == path and path != '/')
    return path


@contextmanager
def directory(path):
    """Walk every component without following even an intermediate symlink."""
    absolute(path)
    fd = os.open('/', os.O_RDONLY | os.O_DIRECTORY)
    try:
        for part in path[1:].split('/'):
            nxt = os.open(part, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=fd)
            os.close(fd)
            fd = nxt
        yield fd
    finally:
        os.close(fd)


def file_stat(st):
    need(stat.S_ISREG(st.st_mode) and stat.S_IMODE(st.st_mode) == 0o600
         and st.st_uid == os.geteuid() and st.st_nlink == 1)


@contextmanager
def regular(path):
    absolute(path)
    with directory(os.path.dirname(path)) as parent:
        fd = os.open(os.path.basename(path), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
    try:
        file_stat(os.fstat(fd))
        with os.fdopen(fd, 'rb', closefd=False) as stream:
            yield stream
    finally:
        os.close(fd)


def snapshot(st):
    return (st.st_dev, st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns)


def beneath(path, root):
    absolute(path)
    need(path.startswith(root + '/'))


def private_dir(path, exact=True):
    with directory(path) as fd:
        st = os.fstat(fd)
        need(st.st_uid == os.geteuid() and
             (stat.S_IMODE(st.st_mode) == 0o700 if exact else st.st_mode & 0o022 == 0))
        return st.st_dev, st.st_ino


def context(path):
    with regular(path) as f:
        before = snapshot(os.fstat(f.fileno()))
        raw = f.read(65537)
        need(0 < len(raw) <= 65536 and snapshot(os.fstat(f.fileno())) == before)
    c = decode(raw)
    shape(c, 'schema source control entry evidence_entry approval delivery_approval diagnostic image max_seconds log_limit_bytes runtime')
    need(type(c['schema']) is int and c['schema'] == 1)
    s, ctl, d, rt = (c[k] for k in ('source', 'control', 'diagnostic', 'runtime'))
    shape(s, 'repository repository_id branch commit tree')
    shape(ctl, 'repository repository_id ref commit workflow_ref')
    shape(d, 'repository repository_id branch tag_prefix')
    shape(rt, 'run_id run_attempt private_root source_root log_path isolated_home control_files build_status')
    need(s['repository'] == d['repository'] == REPO and type(s['repository_id']) is int
         and type(d['repository_id']) is int and s['repository_id'] == d['repository_id'] == REPO_ID
         and s['branch'] == d['branch'] == BRANCH and d['tag_prefix'] == PREFIX)
    need(ctl['repository'] == CONTROL and type(ctl['repository_id']) is int
         and ctl['repository_id'] == CONTROL_ID and ctl['repository'] != d['repository']
         and ctl['repository_id'] != d['repository_id'] and ctl['ref'] == 'refs/heads/main'
         and ctl['workflow_ref'] == CONTROL + '/.github/workflows/manual.yml@refs/heads/main')
    need(all(match('[0-9a-f]{40}', value) for value in (s['commit'], s['tree'], ctl['commit'])))
    need(c['approval'] == 'build:' + s['commit'] + ':' + ctl['commit']
         and c['delivery_approval'] == 'static-only:' + s['commit'])
    for key in ('entry', 'evidence_entry'):
        shape(c[key], 'path sha256')
        p = c[key]['path']
        need(isinstance(p, str) and p and not p.startswith('/') and '\\' not in p
             and not set(p.split('/')).intersection({'', '.', '..'}) and '\x00' not in p
             and match('[0-9a-f]{64}', c[key]['sha256']))
    shape(c['image'], 'os_version os_build image_version xcode_version xcode_build developer_dir')
    need(c['image'] == dict(os_version='15.7.9', os_build='24G830', image_version='20260824.0482.1',
         xcode_version='26.0.1', xcode_build='17A400', developer_dir='/Applications/Xcode_26.0.1.app/Contents/Developer'))
    need(type(c['max_seconds']) is int and c['max_seconds'] == 3600
         and type(c['log_limit_bytes']) is int and c['log_limit_bytes'] == 536870912)
    need(match('[0-9]{1,30}', rt['run_id']) and type(rt['run_attempt']) is int and rt['run_attempt'] == 1
         and rt['build_status'] in ('success', 'failed', 'cancelled', 'timeout', 'unknown'))
    root = absolute(rt['private_root'])
    identity = private_dir(root)
    for p in (path, rt['source_root'], rt['log_path'], rt['isolated_home']):
        beneath(p, root)
    private_dir(rt['source_root'], exact=False)
    private_dir(rt['isolated_home'])
    need(rt['source_root'] != rt['isolated_home'] and not rt['isolated_home'].startswith(rt['source_root'] + '/')
         and not rt['source_root'].startswith(rt['isolated_home'] + '/'))
    need(type(rt['control_files']) is dict and set(rt['control_files']) == CONTROL_KEYS)
    files = [path, rt['log_path'], *rt['control_files'].values()]
    need(len(set(files)) == len(files))
    for p in files:
        beneath(p, root)
        need(not p.startswith(rt['source_root'] + '/'))
        with regular(p) as f:
            if p == rt['log_path']:
                need(os.fstat(f.fileno()).st_size <= CAP)
    return c, identity


# Complete physical lines are buffered before emitting anything. Long lines,
# malformed UTF-8/binary input and unterminated PEM blocks fail BEFORE any HTTP.
# Any secret-looking record suppresses all later free-form text to EOF. A
# tightly validated failure summary is extracted separately for the private
# receipt; it never releases the original line or later log content.
SENSITIVE = re.compile(r'(?i)(?:gh[pousr]_|github_pat_|eyJ|'
    r'authorization|proxy.authorization|cookie|password|passwd|'
    r'credential|secret|token|api[_ -]?key|private[_ -]?key|'
    r'://|\b(?:bearer|basic)\s+|'
    r'(?<![A-Za-z0-9_-])[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{10,})')
PEM_BEGIN = re.compile(r'-----BEGIN (?:[A-Z0-9 ]* )?PRIVATE KEY-----')
PEM_END = re.compile(r'-----END (?:[A-Z0-9 ]* )?PRIVATE KEY-----')
SUMMARY_STAGES = frozenset(('preflight', 'total', 'private-destination-preflight',
    'verify-historical-sources', 'prepare-host-and-source', 'fixed-device-sdk',
    'native-regression-sdk-headers', 'stock-app-sdk', 'effective-minis-release-sdk',
    'restore-pinned-nio-upstream', 'early-ios15-ui-checks', 'portable-and-native-checks',
    'go-toolchain', 'native-dependencies', 'native:build_lame', 'native:build_ffmpeg',
    'native:build_ish', 'native:prepare_alpine_rootfs', 'native:build_rclone_ios',
    'gecko-real-engine-and-project', 'app-compile', 'ipa-package-and-verify', 'private-delivery'))
FAILURE_LINE = re.compile(r'^NBP_FAILURE no_retry=true stage=([a-z0-9:_-]{1,80}) '
    r'kind=(command_failed|os_error|validation_refused|cancelled|process_exit|unexpected_error)'
    r'(?: exit_code=(-?[0-9]{1,3}))?(?: errno=([0-9]{1,4}))?$')



def parse_failure_summary(text):
    match = FAILURE_LINE.fullmatch(text)
    if not match or match[1] not in SUMMARY_STAGES:
        return None
    stage, kind, exit_code, error_number = match.groups()
    if kind in ('command_failed', 'process_exit'):
        if exit_code is None or error_number is not None or not -255 <= int(exit_code) <= 255 or int(exit_code) == 0:
            return None
    elif kind == 'os_error':
        if exit_code is not None or error_number is None or not 1 <= int(error_number) <= 4095:
            return None
    elif exit_code is not None or error_number is not None:
        return None
    return dict(stage=stage, kind=kind,
                exit_code=int(exit_code) if exit_code is not None else None,
                errno=int(error_number) if error_number is not None else None)



def redact(source, target, token, early_trace=None, c054_trace=None):
    before = snapshot(os.fstat(source.fileno()))
    need(before[2] <= CAP)
    total = 0
    pending = b''
    sensitive_record = False
    pem = False
    failure = None
    # A split marker must never be mistaken for unrelated log lines. Keep a
    # bounded rolling normalized marker tail, and reject if a protected prefix
    # crosses a physical line boundary rather than risk exposing half a secret.
    folded_tail = ''
    protected = re.compile(r'(?i)gh[pousr]_|github_pat_|eyJ|authorization|'
                           r'private[_-]?key|password|credential|secret|token|://')

    def line(raw):
        nonlocal sensitive_record, pem, folded_tail, failure
        need(len(raw) <= LINE_CAP)
        try:
            text = raw.decode('utf-8')
        except UnicodeError:
            raise Refused() from None
        need(not any(ord(ch) < 32 and ch not in '\t\n\r' for ch in text))
        folded = ''.join(text.split())
        combined = folded_tail + folded[:64]
        boundary = len(folded_tail)
        need(not any(m.start() < boundary < m.end() for m in protected.finditer(combined)))
        folded_tail = (folded_tail + folded)[-64:]
        body = text.rstrip('\r\n')
        if early_trace is not None:
            early_trace.feed(body)
        if c054_trace is not None:
            c054_trace.feed(body)
        if PEM_BEGIN.search(body):
            need(not pem)
            pem = True
        end = bool(PEM_END.search(body))
        if end:
            need(pem)
        marked = token in text or SENSITIVE.search(body) is not None or pem
        if marked:
            sensitive_record = True
        summary = parse_failure_summary(body)
        if summary is not None:
            failure = summary
        out = raw if not sensitive_record else b'[REDACTED]\n'
        if end:
            pem = False
        need(target.tell() + len(out) <= CAP)
        target.write(out)

    while True:
        chunk = source.read(CHUNK)
        if not chunk:
            break
        total += len(chunk)
        need(total <= CAP)
        pending += chunk
        while b'\n' in pending:
            raw, pending = pending.split(b'\n', 1)
            line(raw + b'\n')
        need(len(pending) <= LINE_CAP)
    if pending:
        line(pending)
    need(not pem and total == before[2] and snapshot(os.fstat(source.fileno())) == before)
    target.flush()
    os.fsync(target.fileno())
    return failure


class FileBody:
    """Only generated sanitized files: verify each block before it is sent."""
    def __init__(self, f):
        self.f = f
        file_stat(os.fstat(f.fileno()))
        self.identity = snapshot(os.fstat(f.fileno()))
        self.size = self.identity[2]
        need(self.size <= CAP)
        self.blocks = []
        digest = hashlib.sha256()
        f.seek(0)
        while block := f.read(CHUNK):
            digest.update(block)
            self.blocks.append(hashlib.sha256(block).digest())
        self.sha = digest.hexdigest()
        need(snapshot(os.fstat(f.fileno())) == self.identity)

    def __iter__(self):
        need(snapshot(os.fstat(self.f.fileno())) == self.identity)
        self.f.seek(0)
        for expected in self.blocks:
            block = self.f.read(CHUNK)
            need(hashlib.sha256(block).digest() == expected)
            yield block
        need(not self.f.read(1) and snapshot(os.fstat(self.f.fileno())) == self.identity)


class MemoryBody:
    def __init__(self, raw):
        self.raw = raw
        self.size = len(raw)
        self.sha = hashlib.sha256(raw).hexdigest()

    def __iter__(self):
        yield self.raw


class Page(list):
    def __init__(self, values, next_page=False):
        super().__init__(values)
        self.next_page = next_page


class GitHub:
    """No proxy/netrc/environment credential lookup, redirects or retries."""
    def __init__(self, token, tag, connection_factory=None):
        need(pat(token) and match('(?:' + re.escape(PREFIX) + '|' + re.escape(FAILURE_PREFIX) + r')[a-f0-9]{40}-[0-9]{1,30}-1', tag))
        self.token, self.tag = token, tag
        self.trace = None
        self.connection_factory = connection_factory or http.client.HTTPSConnection

    def request(self, method, path, body=None, length=None, mime=None):
        if self.trace is not None:
            self.trace.http = None
        tagref = path == TAG_REF + self.tag
        page = match(re.escape(PAGE) + r'[1-9][0-9]{0,2}', path)
        assets_page = match(re.escape(RELEASES) + r'/[1-9][0-9]*/assets\?per_page=100&page=[1-9][0-9]{0,2}', path)
        item = match(re.escape(RELEASES) + r'/(?:assets/)?[1-9][0-9]*', path)
        upload = match(re.escape(RELEASES) + r'/[1-9][0-9]*/assets\?name=(?:build\.log|receipt\.json)', path)
        need((method == 'GET' and (path in (BASE, HEAD) or tagref or page or assets_page or item))
             or (method == 'POST' and (path == RELEASES or upload)))
        failure_client = self.tag.startswith(FAILURE_PREFIX)
        need(not failure_client or method == 'GET' or path == RELEASES)
        need(method != 'POST' or (type(length) is int and 0 <= length <= CAP
             and mime in ('application/json', 'text/plain; charset=utf-8')))
        host = 'uploads.github.com' if upload else 'api.github.com'
        conn = self.connection_factory(host, timeout=90, blocksize=CHUNK)
        headers = {'Authorization': 'Bearer ' + self.token, 'User-Agent': 'OpenMinis-private-evidence',
                   'Accept': 'application/vnd.github+json', 'X-GitHub-Api-Version': '2022-11-28'}
        if method == 'POST':
            headers.update({'Content-Length': str(length), 'Content-Type': mime})
        result = None
        try:
            conn.request(method, path, body=body, headers=headers)
            response = conn.getresponse()
            if self.trace is not None:
                self.trace.observe_http(response.status)
            need(not 300 <= response.status < 400)
            if tagref and response.status == 404:
                result = ABSENT
            else:
                need(response.status == (201 if method == 'POST' else 200))
                need(response.getheader('Content-Encoding') in (None, 'identity'))
                raw = response.read(JSON_CAP + 1)
                need(len(raw) <= JSON_CAP)
                result = decode(raw)
                link = response.getheader('Link')
                if page or assets_page:
                    need(type(result) is list)
                    next_page = False
                    if link:
                        need(isinstance(link, str) and len(link) <= 4096)
                        seen = set()
                        current = int(path.rsplit('=', 1)[1])
                        for part in link.split(','):
                            m = re.fullmatch(r'\s*<([^<>]+)>;\s*rel="(next|prev|first|last)"\s*', part)
                            need(m is not None and m[2] not in seen)
                            seen.add(m[2])
                            prefix = 'https://api.github.com' + path.rsplit('=', 1)[0] + '='
                            need(m[1].startswith(prefix) and match('[1-9][0-9]{0,2}', m[1][len(prefix):]))
                            number = int(m[1][len(prefix):])
                            need(number <= MAX_PAGES)
                            if m[2] == 'next':
                                need(number == current + 1)
                                next_page = True
                            elif m[2] == 'last':
                                need(number >= current and (number == current or 'next' in link))
                    result = Page(result, next_page)
                else:
                    need(not link)
        except BaseException as original:
            if self.trace is not None:
                self.trace.capture(original)
            try:
                conn.close()
            except BaseException as cleanup_error:
                if self.trace is not None:
                    self.trace.capture(cleanup_error)
                if isinstance(cleanup_error, (Cancelled, KeyboardInterrupt)) or _signal_cancelled:
                    raise Cancelled() from None
                # An ordinary close error cannot overwrite the first failure.
            raise
        try:
            conn.close()
        except BaseException as close_error:
            if self.trace is not None:
                self.trace.capture(close_error)
            raise
        return result


def private_head(api, sha):
    repo = api.request('GET', BASE)
    need(type(repo) is dict and type(repo.get('id')) is int and repo['id'] == REPO_ID
         and repo.get('full_name') == REPO and repo.get('private') is True
         and repo.get('visibility') == 'private' and repo.get('permissions', {}).get('push') is True)
    obj = api.request('GET', HEAD)
    need(type(obj) is dict and obj.get('ref') == 'refs/heads/' + BRANCH
         and obj.get('object', {}).get('type') == 'commit' and obj['object'].get('sha') == sha)


def listing(api, prefix):
    seen = set()
    for number in range(1, MAX_PAGES + 1):
        rows = api.request('GET', prefix + str(number))
        need(isinstance(rows, list) and len(rows) <= 100)
        need(not getattr(rows, 'next_page', False) or len(rows) == 100)
        for row in rows:
            need(type(row) is dict and positive(row.get('id')) and row['id'] not in seen)
            seen.add(row['id'])
            yield row
        if len(rows) < 100:
            return
    raise Refused()


def unique(api, tag, own=None):
    need(api.request('GET', TAG_REF + tag) is ABSENT)
    found = 0
    for row in listing(api, PAGE):
        need(isinstance(row.get('tag_name'), str) and isinstance(row.get('name'), str))
        if row['tag_name'] == tag or row['name'] == tag:
            need(own is not None and row['id'] == own and row['tag_name'] == row['name'] == tag)
            found += 1
    need(found == int(own is not None))


def asset(row, name, body, digest_required=True):
    need(type(row) is dict and positive(row.get('id')))
    aid = row['id']
    need(row.get('url') == 'https://api.github.com' + RELEASES + '/assets/' + str(aid)
         and row.get('name') == name and row.get('state') == 'uploaded'
         and type(row.get('size')) is int and row['size'] == body.size)
    if digest_required or row.get('digest') is not None:
        need(row.get('digest') == 'sha256:' + body.sha)
    return aid


def asset_set(rows, sent, files):
    need(isinstance(rows, list) and len(rows) == len(sent))
    observed = {}
    for row in rows:
        need(type(row) is dict and row.get('name') in sent and row['name'] not in observed)
        n = row['name']
        observed[n] = asset(row, n, files[n])
    need(observed == sent)


def draft(obj, rid, tag, sha, sent, files):
    need(type(obj) is dict and positive(rid) and type(obj.get('id')) is int and obj['id'] == rid
         and obj.get('url') == 'https://api.github.com' + RELEASES + '/' + str(rid)
         and obj.get('draft') is True and obj.get('prerelease') is True
         and 'published_at' in obj and obj['published_at'] is None and obj.get('name') == tag
         and obj.get('tag_name') == tag and obj.get('target_commitish') == sha)
    asset_set(obj.get('assets'), sent, files)


def new_record(rootfd, name, obj):
    fd = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=rootfd)
    try:
        with os.fdopen(fd, 'wb', closefd=False) as f:
            f.write(encode(obj))
            f.flush()
            os.fsync(fd)
        os.fsync(rootfd)
    finally:
        os.close(fd)


def _deliver(env, api_factory, trace):
    # Access exactly these two environment names, never enumerate/fallback.
    token = env.get(SECRET)
    need(pat(token))
    path = env.get('NBP_CONTEXT_FILE')
    c, root_identity = context(path)
    rt, s = c['runtime'], c['source']
    root, sha = rt['private_root'], s['commit']
    source_identity = private_dir(rt['source_root'], exact=False)
    tag = PREFIX + sha + '-' + rt['run_id'] + '-1'
    api = api_factory(token, tag)
    api.trace = trace
    trace.bind(c, root_identity, source_identity, path, api, api_factory)

    def guard():
        current, identity = context(path)
        need(current == c and identity == root_identity
             and private_dir(rt['source_root'], exact=False) == source_identity)
        private_head(api, sha)

    with directory(root) as rootfd:
        need((os.fstat(rootfd).st_dev, os.fstat(rootfd).st_ino) == root_identity)
        # Any pre-existing completion or attempt is a refusal, never a resume.
        for name in ('evidence-result.json', 'evidence-redacted.log',
                     'evidence-intent-01.json', 'evidence-intent-02.json', 'evidence-intent-03.json'):
            try:
                os.stat(name, dir_fd=rootfd, follow_symlinks=False)
            except FileNotFoundError:
                continue
            raise Refused()
        record = dict(schema=1, source_commit=sha, run_id=rt['run_id'])
        trace.at('attempt')
        new_record(rootfd, 'evidence-attempt.json', dict(record, phase='attempt_started'))
        trace.started = True
        redacted_created = False
        result_created = False
        try:
            trace.at('redact')
            fd = os.open('evidence-redacted.log', os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                         0o600, dir_fd=rootfd)
            redacted_created = True
            with os.fdopen(fd, 'w+b') as cleaned:
                from nbp_early_diagnostic import EarlyTrace
                from nbp_c054_trace import C054Trace
                early_trace = EarlyTrace()
                c054_trace = C054Trace()
                with regular(rt['log_path']) as raw:
                    failure_summary = redact(raw, cleaned, token, early_trace, c054_trace)
                early_summary = early_trace.summary()
                trace.at('journal')
                from nbp_diagnostic_journal import load_summary
                diagnostics = load_summary(c)
                c054_summary = c054_trace.summary(diagnostics)
                from nbp_delivery_status import summarize_commands
                trace.command = summarize_commands(diagnostics)
                diagnostics['coverage_scope'] = 'recorded_events_only'
                diagnostics['testcase_coverage'] = 'c054_only' if c054_summary['coverage'] != 'unavailable' else 'unavailable'
                diagnostics['native_phase_coverage'] = 'partial'
                from nbp_diagnostic_registry import COMMAND_TO_ID
                diagnostics['native_phase_commands'] = [COMMAND_TO_ID[
                    'V64R_REQUIRE_SWIFT=1 python3 scripts/test_multikey_scope_20261207.py']]
                trace.at('files')
                log = FileBody(cleaned)
                receipt = MemoryBody(encode(dict(record, build_status=rt['build_status'],
                    proof='private_sanitized_diagnostic_only', build_verified=False, device_tested=False,
                    failure_summary=failure_summary, diagnostics=diagnostics, early_diagnostics=early_summary,
                    c054_diagnostics=c054_summary,
                    log=dict(name='build.log', bytes=log.size, sha256=log.sha))))
                files = {'build.log': log, 'receipt.json': receipt}
                trace.files = files
                trace.at('precreate_guard')
                guard()
                unique(api, tag)
                guard()
                from nbp_evidence_note import render
                initial_body = render(rt['build_status'], failure_summary, early_summary, trace.command,
                                      c054_summary if c054_summary['coverage'] != 'unavailable' else None)
                payload = encode(dict(tag_name=tag, name=tag, target_commitish=sha, draft=True,
                    prerelease=True, make_latest='false', generate_release_notes=False,
                    body=initial_body))
                trace.at('create_intent')
                new_record(rootfd, 'evidence-intent-01.json', dict(record, phase='create_draft', tag=tag))
                trace.at('create_request')
                obj = api.request('POST', RELEASES, payload, len(payload), 'application/json')
                trace.at('create_response')
                need(type(obj) is dict and positive(obj.get('id')))
                rid = obj['id']
                sent = {}
                draft(obj, rid, tag, sha, sent, files)
                need(obj.get('body') == initial_body)
                release = RELEASES + '/' + str(rid)
                trace.primary = (rid, tag, initial_body)
                for index, name in enumerate(NAMES, 2):
                    trace.at('asset_guard', name)
                    guard()
                    unique(api, tag, rid)
                    trace.at('asset_get', name)
                    current_draft = api.request('GET', release)
                    draft(current_draft, rid, tag, sha, sent, files)
                    need(current_draft.get('body') == initial_body)
                    asset_set(list(listing(api, release + '/assets?per_page=100&page=')), sent, files)
                    trace.armed = True
                    body = files[name]
                    trace.at('asset_intent', name)
                    new_record(rootfd, 'evidence-intent-%02d.json' % index,
                               dict(record, phase='upload_asset', release_id=rid, asset=name))
                    trace.at('asset_post', name)
                    trace.post_pending = True
                    row = api.request('POST', release + '/assets?name=' + name, body, body.size,
                                      'application/json' if name == 'receipt.json' else 'text/plain; charset=utf-8')
                    trace.at('asset_response', name)
                    aid = asset(row, name, body, digest_required=False)
                    need(aid not in sent.values())
                    trace.post_pending = False
                    trace.acknowledged[name] = aid
                    trace.at('asset_readback', name)
                    back = api.request('GET', RELEASES + '/assets/' + str(aid))
                    need(asset(back, name, body) == aid)
                    sent[name] = aid
                trace.at('final_guard')
                guard()
                unique(api, tag, rid)
                final_draft = api.request('GET', release)
                draft(final_draft, rid, tag, sha, sent, files)
                need(final_draft.get('body') == initial_body)
                asset_set(list(listing(api, release + '/assets?per_page=100&page=')), sent, files)
                # A final independent per-asset read and private-head check.
                for name, aid in sent.items():
                    need(asset(api.request('GET', RELEASES + '/assets/' + str(aid)), name, files[name]) == aid)
                guard()
                # Cleanup completes before the confirmation exists. A cleanup error
                # or cancellation therefore cannot leave a false-success receipt.
                trace.at('cleanup')
                os.unlink('evidence-redacted.log', dir_fd=rootfd)
                redacted_created = False
                # Mark before creation so exceptions/cancellation remove partial results.
                result_created = True
                trace.at('result_write')
                new_record(rootfd, 'evidence-result.json', dict(record, status='private_evidence_confirmed'))
        except BaseException as exc:
            trace.capture(exc)
            if result_created:
                try:
                    os.unlink('evidence-result.json', dir_fd=rootfd)
                except OSError:
                    pass
            raise
        finally:
            if redacted_created:
                os.unlink('evidence-redacted.log', dir_fd=rootfd)


def deliver(env, api_factory=GitHub):
    from nbp_delivery_failure import DeliveryTrace
    trace = DeliveryTrace()
    try:
        return _deliver(env, api_factory, trace)
    except BaseException as exc:
        trace.capture(exc)
        trace.retain()
        if trace.cancelled or _signal_cancelled:
            raise Cancelled() from None
        raise


def cli(args=None, env=None, api_factory=GitHub):
    args = sys.argv[1:] if args is None else args
    if args not in ([], ['upload']):
        print(FIXED_ERROR, file=sys.stderr)
        return 2
    try:
        deliver(os.environ if env is None else env, api_factory)
        return 0
    except BaseException as exc:
        # Never render exception text, HTTP body, token, path, URL or digest.
        print(FIXED_ERROR, file=sys.stderr)
        return 130 if isinstance(exc, (KeyboardInterrupt, Cancelled)) else 1


def main():
    def cancel(_signum, _frame):
        global _signal_cancelled
        _signal_cancelled = True
        raise Cancelled()
    signal.signal(signal.SIGINT, cancel)
    signal.signal(signal.SIGTERM, cancel)
    return cli()


if __name__ == '__main__':
    # Shared validators and cancellation use this exact CLI module, not a
    # second imported copy with distinct exception and signal state.
    sys.modules.setdefault('nbp_private_evidence', sys.modules[__name__])
    sys.exit(main())
