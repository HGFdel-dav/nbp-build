#!/usr/bin/env python3
"""Read-only cloud original-IPA recovery and fresh provenance authorization.

No transport, token discovery, key creation, build, App execution or publication.
The caller supplies a fixed-repository fresh-GET SourceAPI and private Host.
"""
from pathlib import Path, PurePosixPath
import copy
import datetime as dt
import hashlib
import json
import os
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import zipfile

import app_release as p
import publish_verified_app427 as old

ACTION = 'publish-cloud-verified'
WORKFLOW = '.github/workflows/openminis-cloud-release.yml'
PUBLIC = 'HGFdel-dav/nbp-build'
PUBLIC_ID = 1485508175
PRIVATE_ID = 1392495730
BUILD_WORKFLOW_ID = 449112496
BUILD_WORKFLOW = '.github/workflows/openminis-app.yml'
CERTIFICATE_SHA256 = '5844a01d4ad67d0eaedba740e8928a6d76b3ca9b03abedbfbf1e6c6274b736ed'
PARSER = 'scripts/ci_verify_lyrics_ipa.py'
ENV_KEYS = {'GITHUB_ACTIONS', 'GITHUB_REPOSITORY', 'GITHUB_REPOSITORY_ID',
            'GITHUB_EVENT_NAME', 'GITHUB_REF', 'GITHUB_WORKFLOW_REF',
            'GITHUB_SHA', 'GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT'}
REQUEST_KEYS = {'action', 'env', 'run_id', 'attempt', 'work', 'ipa', 'archives',
                'source', 'provenance'}
MAX_IPA = 900_000_000
MAX_DELIVERY = 1_000_000_000
MAX_EVIDENCE = 300_000_000
SUBPROCESS_ENV = {'PATH': '/usr/bin:/bin', 'LC_ALL': 'C',
                  'OPENSSL_CONF': os.devnull, 'GIT_CONFIG_NOSYSTEM': '1',
                  'GIT_CONFIG_GLOBAL': os.devnull, 'GIT_TERMINAL_PROMPT': '0'}
REQUIRED_STEPS = {
    'preflight-linux': (
        'Verify exact reviewed release inputs',
        'Cheap Linux portable preflight (1/10 macOS cost; fails fast before macOS)'),
    'build': (
        'Verify exact reviewed release inputs',
        'Validate single-channel release version',
        'Verify private in-app update implementation',
        'Fail fast on native music monitor runtime',
        'Verify system browser window handling',
        'Verify fixed source (never fetch or re-port upstream)',
        'Build native libraries',
        'Check build 429 terminal and iOS 15 permission baseline',
        'Build fixed v64 repair source',
        'Package without adding elevated entitlements',
        'Seal verified IPA for private delivery',
        'Upload IPA delivery envelope',
        'Upload build evidence')}


def exact(value, keys, reason):
    p.need(isinstance(value, dict) and set(value) == set(keys), reason)


def positive(value):
    return type(value) is int and 0 < value < 2**53


def hexadecimal(value, length=64):
    return isinstance(value, str) and re.fullmatch('[a-f0-9]{%d}' % length, value) is not None


def context(env):
    """Return only non-secret controller identity; never copy the cloud env."""
    p.need(hasattr(env, 'get'), 'explicit GitHub Actions context required')
    e = {k: env.get(k) for k in ENV_KEYS}
    p.need(all(isinstance(v, str) for v in e.values()), 'missing controller context')
    p.need(e['GITHUB_ACTIONS'] == 'true' and e['GITHUB_REPOSITORY'] == p.REPOSITORY
           and e['GITHUB_REPOSITORY_ID'] == str(PRIVATE_ID)
           and e['GITHUB_EVENT_NAME'] == 'workflow_dispatch'
           and e['GITHUB_REF'] == p.BRANCH
           and e['GITHUB_WORKFLOW_REF'] == p.REPOSITORY + '/' + WORKFLOW + '@' + p.BRANCH,
           'only the canonical private workflow_dispatch controller may publish')
    p.need(hexadecimal(e['GITHUB_SHA'], 40), 'exact controller source SHA required')
    for key in ('GITHUB_RUN_ID', 'GITHUB_RUN_ATTEMPT'):
        p.need(re.fullmatch('[1-9][0-9]{0,15}', e[key]) is not None
               and positive(int(e[key])), 'positive controller run/attempt required')
    return e


def _git(*args):
    result = subprocess.run(['/usr/bin/git', '-c', 'core.hooksPath=' + os.devnull,
                             '-c', 'core.fsmonitor=false', *args], cwd=p.ROOT,
                            env=dict(SUBPROCESS_ENV), stdin=subprocess.DEVNULL,
                            capture_output=True, timeout=120, close_fds=True)
    p.need(result.returncode == 0, 'committed source inspection failed')
    return result.stdout


def _file(path, limit=None, private=False):
    path = Path(path)
    st = path.lstat()
    p.need(stat.S_ISREG(st.st_mode) and st.st_nlink == 1, 'unsafe/nonregular local input')
    if limit is not None:
        p.need(0 < st.st_size <= limit, 'local input size limit')
    if private:
        p.need(st.st_uid == os.getuid() and not st.st_mode & 0o077, 'private owned input required')
    return path


def _read(path, limit):
    path = _file(path, limit)
    with path.open('rb') as stream:
        raw = stream.read(limit + 1)
    p.need(len(raw) <= limit, 'local input grew beyond limit')
    return raw


def source_gate(env):
    """Controller interface: exactly the reviewed build/version/notes config."""
    return _source_snapshot(env)['config']


def _source_snapshot(env):
    """Runner-only git inspection. Local snapshot tests MUST mock subprocess."""
    e = context(env)
    head = _git('rev-parse', 'HEAD').decode().strip()
    tree = _git('rev-parse', 'HEAD^{tree}').decode().strip()
    p.need(head == e['GITHUB_SHA'] and hexadecimal(tree, 40), 'checkout HEAD/tree differs from controller')
    p.need(not _git('status', '--porcelain', '--untracked-files=all', '--ignore-submodules=none'),
           'source must be clean including inputs/submodules')
    c = p.config(_file(p.ROOT / 'scripts/app-release.json', 65536))
    p.need(c['build'] >= 435, 'build 434 is already live; reviewed future build >=435 required')
    inputs = f'scripts/app-build-inputs-{c["build"]}.json'
    raw = _read(p.ROOT / inputs, 8_000_000)
    declaration = json.loads(raw)
    exact(declaration, {'schema', 'build', 'parent', 'excluded_manifest_path', 'files'}, 'source input declaration fields')
    p.need(type(declaration['schema']) is int and declaration['schema'] == 1
           and type(declaration['build']) is int and declaration['build'] == c['build']
           and declaration['excluded_manifest_path'] == inputs
           and hexadecimal(declaration['parent'], 40), 'reviewed input declaration identity')
    p.need(_git('rev-list', '--parents', '-n', '1', head).decode().split()
           == [head, declaration['parent']], 'declared direct parent differs')
    entries = {}
    for row in _git('ls-tree', '-r', '-z', head).split(b'\0'):
        if not row:
            continue
        meta, name = row.split(b'\t', 1)
        mode, kind, oid = meta.decode().split()
        name = name.decode()
        p.need(name not in entries and hexadecimal(oid, 40)
               and (mode, kind) in (('100644', 'blob'), ('100755', 'blob'), ('160000', 'commit')),
               'unsafe committed source entry')
        entries[name] = {'mode': mode, 'kind': kind, 'git_blob': oid}
    p.need(inputs in entries, 'input declaration is not committed')
    entries.pop(inputs)
    p.need(entries == declaration['files'], 'input declaration does not cover exact source blobs')
    critical = (inputs, 'scripts/app-release.json', 'scripts/app-release-validation-only.json',
                PARSER, 'scripts/origin-ipa-recipient.pem', 'scripts/seal_origin_ipa.sh',
                'scripts/app_release.py', 'scripts/publish_verified_app427.py',
                'scripts/cloud_release_candidate.py', WORKFLOW, BUILD_WORKFLOW,
                'src/ios/Minis.entitlements', 'src/ios/ShareExtension/ShareExtension.entitlements')
    for name in critical:
        p.need(name == inputs or entries.get(name, {}).get('kind') == 'blob', 'required verification source missing')
        p.need(_git('show', head + ':' + name) == _read(p.ROOT / name, 8_000_000),
               'verification file differs from pinned source blob')
    marker = json.loads(_read(p.ROOT / 'scripts/app-release-validation-only.json', 65536))
    p.need(marker.get('schema') == 1 and marker.get('mode') == 'build-verify-only'
           and type(marker.get('build')) is int and marker['build'] == c['build']
           and marker.get('publication_allowed') is False, 'public build-only marker must remain intact')
    p.need(p.sha(p.ROOT / 'scripts/origin-ipa-recipient.pem') == CERTIFICATE_SHA256,
           'recipient certificate SHA256 mismatch')
    return {'config': c, 'commit': head, 'tree': tree, 'parent': declaration['parent'],
            'inputs_path': inputs, 'inputs_sha256': hashlib.sha256(raw).hexdigest(),
            'config_sha256': p.sha(p.ROOT / 'scripts/app-release.json'),
            'parser_sha256': p.sha(p.ROOT / PARSER), 'certificate_sha256': CERTIFICATE_SHA256}


def timestamp(value):
    p.need(isinstance(value, str) and re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{1,6})?Z', value),
           'explicit UTC API timestamp required')
    return dt.datetime.fromisoformat(value[:-1] + '+00:00')


def _repo(row):
    return (isinstance(row, dict) and row.get('id') == PUBLIC_ID
            and row.get('full_name') == PUBLIC and row.get('private') is False)


def _artifact(raw, role, env, run_id, start, end):
    expected = 'OpenMinis-private-' + env['GITHUB_SHA'] if role == 'delivery' else 'Minis-v64r-build-evidence'
    w = raw.get('workflow_run', {})
    digest = raw.get('digest', '')
    p.need(positive(raw.get('id')) and raw.get('name') == expected and raw.get('expired') is False
           and positive(raw.get('size_in_bytes')) and raw['size_in_bytes'] <= (MAX_DELIVERY if role == 'delivery' else MAX_EVIDENCE)
           and isinstance(digest, str) and digest.startswith('sha256:') and hexadecimal(digest[7:])
           and w.get('id') == run_id and w.get('repository_id') == PUBLIC_ID
           and w.get('head_repository_id') == PUBLIC_ID and w.get('head_branch') == 'main'
           and w.get('head_sha') == env['GITHUB_SHA'], 'source artifact identity/digest/size differs')
    p.need(start <= timestamp(raw.get('created_at')) <= timestamp(raw.get('updated_at')) <= end,
           'artifact is not from the requested attempt time window')
    p.need(timestamp(raw.get('expires_at')) > max(end, dt.datetime.now(dt.timezone.utc)), 'artifact expired')
    return dict(role=role, id=raw['id'], name=raw['name'], size=raw['size_in_bytes'], sha256=digest[7:],
                created_at=raw['created_at'], updated_at=raw['updated_at'], expires_at=raw['expires_at'])


def validate_source_run(source_api, env, run_id, attempt):
    """Fresh GETs only; accepts neither supplied run JSON nor supplied metadata."""
    e = context(env)
    p.need(positive(run_id) and positive(attempt), 'positive source run and attempt required')
    repo = source_api.json('')
    p.need(_repo(repo), 'source repository is not the fixed public repository')
    ref = source_api.json('git/ref/heads/main')
    p.need(ref.get('object', {}).get('sha') == e['GITHUB_SHA']
           and ref.get('object', {}).get('type') == 'commit', 'public main moved or is not a commit')
    wf = source_api.json(f'actions/workflows/{BUILD_WORKFLOW_ID}')
    p.need(wf.get('id') == BUILD_WORKFLOW_ID and wf.get('path') == BUILD_WORKFLOW
           and wf.get('state') == 'active', 'source build workflow identity differs')
    runs = [source_api.json(f'actions/runs/{run_id}'),
            source_api.json(f'actions/runs/{run_id}/attempts/{attempt}')]
    for run in runs:
        p.need(run.get('id') == run_id and type(run.get('run_attempt')) is int
               and run['run_attempt'] == attempt and run.get('workflow_id') == BUILD_WORKFLOW_ID
               and run.get('path') == BUILD_WORKFLOW and run.get('event') == 'workflow_dispatch'
               and run.get('head_branch') == 'main' and run.get('head_sha') == e['GITHUB_SHA']
               and run.get('status') == 'completed' and run.get('conclusion') == 'success'
               and _repo(run.get('repository')) and _repo(run.get('head_repository')),
               'fresh successful source run/current attempt mismatch')
    window = [(timestamp(r.get('run_started_at')), timestamp(r.get('updated_at'))) for r in runs]
    p.need(window[0] == window[1] and window[0][0] <= window[0][1], 'source attempt time window differs')
    start, end = window[0]
    jobs = source_api.json(f'actions/runs/{run_id}/attempts/{attempt}/jobs?per_page=100')
    rows = jobs.get('jobs', [])
    p.need(type(jobs.get('total_count')) is int and jobs['total_count'] == len(rows) == 2
           and {j.get('name') for j in rows} == set(REQUIRED_STEPS)
           and len({j.get('id') for j in rows}) == 2, 'exact two source jobs required; pagination/duplicates refused')
    job_proof = []
    for job in rows:
        p.need(positive(job.get('id')) and job.get('run_id') == run_id
               and type(job.get('run_attempt')) is int and job['run_attempt'] == attempt
               and job.get('head_sha') == e['GITHUB_SHA'] and job.get('head_branch') == 'main'
               and job.get('status') == 'completed' and job.get('conclusion') == 'success',
               'source job identity/status differs')
        js, je = timestamp(job.get('started_at')), timestamp(job.get('completed_at'))
        p.need(start <= js <= je <= end, 'job outside attempt window')
        steps = job.get('steps', [])
        p.need(isinstance(steps, list) and 0 < len(steps) <= 300
               and all(positive(s.get('number')) and s.get('status') == 'completed'
                       and s.get('conclusion') in ('success', 'skipped') for s in steps)
               and len({s['number'] for s in steps}) == len(steps), 'failed/cancelled/duplicate source step')
        for name in REQUIRED_STEPS[job['name']]:
            found = [s for s in steps if s.get('name') == name]
            p.need(len(found) == 1 and found[0]['conclusion'] == 'success', 'required actual source/native/build/package/seal/upload step missing or skipped')
            p.need(js <= timestamp(found[0].get('started_at')) <= timestamp(found[0].get('completed_at')) <= je,
                   'required source step outside job window')
        job_proof.append({'id': job['id'], 'name': job['name'], 'started_at': job['started_at'],
                          'completed_at': job['completed_at'], 'steps': copy.deepcopy(steps)})
    listing = source_api.json(f'actions/runs/{run_id}/artifacts?per_page=100')
    artifacts = listing.get('artifacts', [])
    p.need(type(listing.get('total_count')) is int and listing['total_count'] == len(artifacts) == 2,
           'exact delivery/evidence artifacts required; truncated listings refused')
    proof = []
    for role, name in (('delivery', 'OpenMinis-private-' + e['GITHUB_SHA']),
                       ('evidence', 'Minis-v64r-build-evidence')):
        found = [a for a in artifacts if a.get('name') == name]
        p.need(len(found) == 1 and positive(found[0].get('id')), 'missing/duplicate artifact role')
        actual = source_api.json(f'actions/artifacts/{found[0]["id"]}')
        p.need(actual == found[0], 'artifact metadata changed/listing membership differs')
        proof.append(_artifact(actual, role, e, run_id, start, end))
    p.need(len({a['id'] for a in proof}) == 2, 'artifact roles share an ID')
    return {'commit': e['GITHUB_SHA'], 'run_id': run_id, 'attempt': attempt,
            'workflow_id': BUILD_WORKFLOW_ID, 'started_at': runs[1]['run_started_at'],
            'completed_at': runs[1]['updated_at'], 'jobs': sorted(job_proof, key=lambda x: x['name']),
            'artifacts': proof}


def _private_ref(host, e):
    data = host.api('git/ref/heads/' + p.BRANCH.removeprefix('refs/heads/'))
    p.need(data.get('object', {}).get('type') == 'commit'
           and data.get('object', {}).get('sha') == e['GITHUB_SHA'], 'private canonical source ref changed')


def _safe_work(work, create=False):
    path = Path(work)
    p.need(path.is_absolute() and path == path.resolve() and len(path.parts) >= 3,
           'canonical absolute staging directory required')
    root = Path(p.ROOT).resolve()
    p.need(not path.is_relative_to(root) and not root.is_relative_to(path), 'staging must be outside source checkout')
    if create and not os.path.lexists(path):
        path.mkdir(mode=0o700)
    st = path.lstat()
    p.need(stat.S_ISDIR(st.st_mode) and st.st_uid == os.getuid() and stat.S_IMODE(st.st_mode) == 0o700,
           'owned mode-0700 nonsymlink staging directory required')
    if create:
        p.need(not any(path.iterdir()), 'new empty staging directory required')
    return path


def _write(path, raw):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'wb') as stream:
        stream.write(raw)


def _mark(e, run_id, attempt, source, provenance):
    return (json.dumps({'schema': 1, 'env': e, 'run_id': run_id, 'attempt': attempt,
                        'source': source, 'provenance': provenance},
                       sort_keys=True, separators=(',', ':')) + '\n').encode()


def _archives(work, paths, provenance):
    exact(paths, {'delivery', 'evidence'}, 'exact local artifact roles required')
    for meta in provenance['artifacts']:
        target = work / (meta['role'] + '.zip')
        p.need(paths[meta['role']] == str(target), 'artifact path must stay in owned staging')
        _file(target, MAX_DELIVERY if meta['role'] == 'delivery' else MAX_EVIDENCE, private=True)
        p.need(target.stat().st_size == meta['size'] and p.sha(target) == meta['sha256'], 'artifact ZIP bytes differ from fresh metadata')


def _zip(path, limit, count=20000):
    """Mature CRC/path/size check plus reject ambiguous/special ZIP names."""
    z = old.checked_zip(path, limit)
    try:
        p.need(0 < len(z.infolist()) <= count, 'ZIP entry count limit')
        for i in z.infolist():
            n = i.filename
            mode = (i.external_attr >> 16) & 0o170000
            p.need(i.orig_filename == n and '\x00' not in n and ':' not in n
                   and all(ord(ch) >= 32 and ord(ch) != 127 for ch in n)
                   and str(PurePosixPath(n)) == n.rstrip('/')
                   and n.rstrip('/') not in ('', '.') and mode in (0, stat.S_IFREG, stat.S_IFDIR)
                   and (mode != stat.S_IFDIR or i.is_dir()), 'ambiguous/special ZIP entry')
        return z
    except BaseException:
        z.close()
        raise


def _evidence(work, c, commit):
    with _zip(work / 'delivery.zip', MAX_DELIVERY, 1) as delivery:
        p.need(delivery.namelist() == ['openminis-private.cms'], 'public delivery must be CMS only; plaintext IPA is forbidden')
        cms = delivery.getinfo('openminis-private.cms')
        p.need(0 < cms.file_size <= MAX_DELIVERY, 'CMS size limit')
    with _zip(work / 'evidence.zip', MAX_EVIDENCE) as z:
        names = z.namelist()
        p.need('ipa-verification.json' in names and 'SHA256SUMS' in names
               and not any(n.casefold().endswith(('.ipa', '.cms', '.pem', '.key', '.p12')) for n in names),
               'evidence must contain receipt/sums, never plaintext IPA or key material')
        p.need(z.getinfo('ipa-verification.json').file_size <= 8_000_000
               and z.getinfo('SHA256SUMS').file_size <= 4096, 'receipt/sums size limit')
        receipt, sums = z.read('ipa-verification.json'), z.read('SHA256SUMS')
    evidence = json.loads(receipt)
    p.need(isinstance(evidence, dict) and evidence.get('ipa') == p.ipa_name(c)
           and evidence.get('commit') == commit and positive(evidence.get('bytes'))
           and 4 <= evidence['bytes'] <= MAX_IPA and hexadecimal(evidence.get('sha256')),
           'receipt source/IPA/size/digest differs')
    p.need(sums == f'{evidence["sha256"]}  {p.ipa_name(c)}\n'.encode(), 'exact one-line CI SHA256SUMS required')
    p.need(cms.file_size > evidence['bytes'], 'invalid/truncated CMS envelope')
    return evidence, receipt, sums


def _equal_file(path, raw):
    p.need(_read(path, max(1, len(raw))) == raw, 'staged receipt/sums differ from verified artifact')


def _cleanup(work):
    # work is accepted only after the ownership/path/marker checks, never from
    # unknown request fields. Does not follow links; never touches runner key.
    shutil.rmtree(work, ignore_errors=True)


def _entitlements(data):
    """Read the standard embedded XML-entitlements slot, after pages() checks.

    No codesign execution or artifact-supplied code. The pinned mature parser
    verifies the CodeDirectory internal-special-slot hashes beforehand.
    """
    _, _, _, _, ncmds, _, _, _ = struct.unpack_from('<8I', data)
    pos, signature = 32, None
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', data, pos)
        if cmd == 0x1d:
            signature = struct.unpack_from('<II', data, pos + 8)
        pos += size
    p.need(signature is not None, 'embedded signature missing')
    at, length = signature
    raw = data[at:at + length]
    magic, size, count = struct.unpack_from('>3I', raw)
    p.need(magic == 0xfade0cc0 and 12 + count * 8 <= size <= len(raw), 'embedded signature bounds')
    found = []
    for i in range(count):
        slot, offset = struct.unpack_from('>II', raw, 12 + i * 8)
        if slot == 5:
            kind, size = struct.unpack_from('>II', raw, offset)
            p.need(kind == 0xfade7171 and 8 <= size <= 1_000_000
                   and offset + size <= len(raw), 'XML-entitlements bounds/type')
            found.append(plistlib.loads(raw[offset + 8:offset + size]))
    p.need(len(found) == 1 and isinstance(found[0], dict), 'one signed XML-entitlements slot required')
    return found[0]


def _layout(ipa, source):
    grant = {'parser_sha256': source['parser_sha256']}
    pages, slices = old.code_parser(grant)
    app = 'Payload/Minis.app/'
    share = app + 'PlugIns/MinisShare.appex/'
    expected = {
        app + 'Minis': plistlib.loads(_read(p.ROOT / 'src/ios/Minis.entitlements', 1_000_000)),
        share + 'MinisShare': plistlib.loads(_read(p.ROOT / 'src/ios/ShareExtension/ShareExtension.entitlements', 1_000_000))}
    with _zip(ipa, MAX_IPA) as z:
        names = z.namelist()
        p.need(all(n.startswith(app) or n in ('Payload/', app.rstrip('/') + '/') for n in names), 'unexpected file outside App')
        extensions = {part for n in names for part in PurePosixPath(n).parts if part.endswith('.appex')}
        p.need(extensions == {'MinisShare.appex'}, 'only the original compatible Share extension is allowed')
        forbidden = {'xul', 'geckoview.framework', 'browserautomation', 'omni.ja', 'libmozglue.dylib',
                     'geckohelper.appex', 'reynard helper.appex'}
        p.need(not any(part.casefold() in forbidden for n in names for part in PurePosixPath(n).parts),
               'alternative-engine/automation payload in system-browser IPA')
        info = plistlib.loads(z.read(share + 'Info.plist'))
        p.need(info.get('CFBundleIdentifier') == 'com.openminis.app.ShareExtension'
               and info.get('CFBundleExecutable') == 'MinisShare', 'Share extension identity differs')
        for name, ent in expected.items():
            p.need('group.com.openminis.app' in ent.get('com.apple.security.application-groups', []), 'source App group missing')
            for data in slices(z.read(name)):
                result = pages(data)
                p.need(all(5 in d['internalSpecialSlots'] for d in result['codeDirectories']),
                       'entitlements are not covered by every CodeDirectory')
                p.need(_entitlements(data) == ent, 'actual IPA entitlements differ from pinned source')


def _verify(work, source, provenance, paths):
    _archives(work, paths, provenance)
    evidence, receipt, sums = _evidence(work, source['config'], source['commit'])
    _equal_file(work / 'ipa-verification.json', receipt)
    _equal_file(work / 'SHA256SUMS', sums)
    ipa = _file(work / p.ipa_name(source['config']), MAX_IPA, private=True)
    p.need(ipa.stat().st_size == evidence['bytes'] and p.sha(ipa) == evidence['sha256'], 'local IPA size/SHA differs from CI receipt')
    # Historical parser is intentionally reused without modifying that module;
    # only the source-pinned parser SHA is passed, no historical operator grant.
    previous = old.ROOT
    try:
        old.ROOT = p.ROOT
        manifest = p.verify_ipa(ipa, evidence, work / 'SHA256SUMS', source['config'], source['commit'])
        old.actual_ipa(ipa, evidence, {'parser_sha256': source['parser_sha256']})
        _layout(ipa, source)
    finally:
        old.ROOT = previous
    p.need(ipa.stat().st_size == evidence['bytes'] and p.sha(ipa) == evidence['sha256'], 'IPA changed during verification')
    return ipa, manifest


def recover_candidate(source_api, host, work, env, run_id, attempt, key_path):
    e = context(env)
    source = _source_snapshot(e)
    provenance = validate_source_run(source_api, e, run_id, attempt)
    _private_ref(host, e)
    work = _safe_work(work, create=True)
    try:
        _write(work / '.cloud-candidate.json', _mark(e, run_id, attempt, source, provenance))
        # Check metadata both before and after *each* download. The adapter must
        # download only the supplied artifact ID into the exact absent target.
        paths = {}
        for meta in provenance['artifacts']:
            before = validate_source_run(source_api, e, run_id, attempt)
            p.need(before == provenance, 'source provenance changed before download')
            target = work / (meta['role'] + '.zip')
            p.need(not os.path.lexists(target), 'download destination already exists')
            source_api.download_artifact(copy.deepcopy(meta), target)
            _file(target, MAX_DELIVERY if meta['role'] == 'delivery' else MAX_EVIDENCE)
            os.chmod(target, 0o600)
            p.need(target.stat().st_size == meta['size'] and p.sha(target) == meta['sha256'], 'downloaded artifact bytes differ')
            p.need(validate_source_run(source_api, e, run_id, attempt) == provenance, 'artifact metadata changed during download')
            paths[meta['role']] = str(target)
        evidence, receipt, sums = _evidence(work, source['config'], source['commit'])
        _write(work / 'ipa-verification.json', receipt)
        _write(work / 'SHA256SUMS', sums)
        sealed = work / 'openminis-private.cms'
        with _zip(work / 'delivery.zip', MAX_DELIVERY, 1) as z:
            fd = os.open(sealed, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, 'wb') as out, z.open('openminis-private.cms') as stream:
                shutil.copyfileobj(stream, out, 1024 * 1024)
        key = _file(Path(key_path), 1_000_000, private=True)
        p.need(key.is_absolute() and key == key.resolve() and not key.is_relative_to(work)
               and not key.is_relative_to(Path(p.ROOT).resolve()), 'runner temporary key must be outside source/staging')
        cert = _file(p.ROOT / 'scripts/origin-ipa-recipient.pem', 65536)
        p.need(p.sha(cert) == CERTIFICATE_SHA256, 'recipient certificate SHA256 mismatch')
        temporary = work / '.unseal.ipa'
        _write(temporary, b'')
        command = ['/usr/bin/openssl', 'cms', '-decrypt', '-binary', '-inform', 'DER',
                   '-in', str(sealed), '-recip', str(cert), '-inkey', str(key), '-out', str(temporary)]
        try:
            result = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True,
                                    env={'PATH': '/usr/bin:/bin', 'HOME': str(work), 'TMPDIR': str(work)},
                                    timeout=600, close_fds=True)
        except Exception:
            raise ValueError('CMS recovery failed; private staging discarded') from None
        p.need(result.returncode == 0, 'CMS recovery failed; private staging discarded')
        _file(temporary, MAX_IPA, private=True)
        p.need(temporary.stat().st_size == evidence['bytes'] and p.sha(temporary) == evidence['sha256'], 'recovered IPA size/SHA differs from receipt')
        ipa = work / p.ipa_name(source['config'])
        p.need(not os.path.lexists(ipa), 'final IPA destination already exists')
        temporary.rename(ipa)
        request = {'action': ACTION, 'env': e, 'run_id': run_id, 'attempt': attempt,
                   'work': str(work), 'ipa': str(ipa), 'archives': paths,
                   'source': source, 'provenance': provenance}
        candidate(source_api, host, request)
        return request
    except BaseException:
        _cleanup(work)
        raise


def candidate(source_api, host, request):
    p.need(isinstance(request, dict), 'cloud candidate request required')
    keys = set(request)
    p.need(keys in (REQUEST_KEYS, REQUEST_KEYS | {'source_api', 'host'}), 'cloud request has missing/unknown fields')
    if 'source_api' in request:
        p.need(request['source_api'] is source_api and request['host'] is host, 'request transport/host identity differs')
    p.need(request['action'] == ACTION, 'wrong cloud publication action')
    e = context(request['env'])
    p.need(request['env'] == e and positive(request['run_id']) and positive(request['attempt']), 'unsanitized context or invalid source run/attempt')
    work = _safe_work(request['work'])
    _equal_file(work / '.cloud-candidate.json', _mark(e, request['run_id'], request['attempt'], request['source'], request['provenance']))
    try:
        source = _source_snapshot(e)
        p.need(source == request['source'], 'source snapshot changed')
        provenance = validate_source_run(source_api, e, request['run_id'], request['attempt'])
        p.need(provenance == request['provenance'], 'fresh source provenance changed')
        p.need(request['ipa'] == str(work / p.ipa_name(source['config'])), 'IPA path outside owned staging')
        _private_ref(host, e)
        ipa, manifest = _verify(work, source, provenance, request['archives'])
        # Finish *all* local/remote/actual-byte gates before the caller can enter
        # its private publication transaction. No method here mutates a host.
        p.need(_source_snapshot(e) == source, 'source changed while verifying candidate')
        p.need(validate_source_run(source_api, e, request['run_id'], request['attempt']) == provenance, 'source run/artifacts changed while verifying candidate')
        _archives(work, request['archives'], provenance)
        p.need(ipa.stat().st_size == manifest['size'] and p.sha(ipa) == manifest['sha256'], 'candidate IPA changed before authorization')
        _private_ref(host, e)
        host.require_private()
        return ipa, manifest, source['commit']
    except BaseException:
        _cleanup(work)
        raise
