#!/usr/bin/env python3
"""Explicit manual exception for ONE existing App394 artifact; never builds.
Only main() supplies a real authenticated host. Tests inject fake HTTP/hosts.
Original build-only marker remains untouched; the publisher enforces an explicit policy.
"""
from pathlib import Path
import hashlib
import json
import os
import plistlib
import subprocess
import tempfile
import zipfile
import app_release as p

ROOT = Path(__file__).resolve().parents[1]
COMMIT = 'f795f991a9b9fcbb84d9fb6aa6e95de863c8c31a'
RUN = 46253561542
REPO_ID = 1392495730
IPA = 'Minis-1.16-build394-iOS15.5.ipa'
IPA_SIZE = 91347565
IPA_SHA = '3156f80312698d62c86ba472955fc575e510523713f97109af29cce8881bedca'
ARTIFACTS = {
    15307821911: ('OpenMinis-1.16-build394-iOS15.5', 90642031,
                  '316a7e7d7cd5b9a8be1e3c7adfed514bd3ee45a5950c86fa1a3a30ac04682adf'),
    15307318028: ('Minis-v64r-build-evidence', 293970,
                  '213cbe700b978889ddfafdbe47dd38bd89ada36b4ae50a088ddbbe02e5ff717a'),
}
CONFIRM = 'PUBLISH_EXISTING_APP394_15307821911'
WORKFLOW = '.github/workflows/publish-existing-app394.yml'


def context(env, event):
    p.validate_context(env)
    p.need(env.get('GITHUB_EVENT_NAME') == 'workflow_dispatch', 'manual dispatch required')
    p.need(env.get('GITHUB_REPOSITORY_ID') == str(REPO_ID), 'repository ID')
    p.need(env.get('GITHUB_WORKFLOW_REF') == f'{p.REPOSITORY}/{WORKFLOW}@{p.BRANCH}', 'workflow identity')
    p.need(event.get('inputs') == {'confirmation': CONFIRM}, 'explicit fixed-artifact confirmation required')
    p.need(env.get('APP394_MANUAL_PUBLICATION') == CONFIRM, 'manual exception not enabled')
    p.need(bool(env.get('GH_TOKEN')), 'scoped CI token required')


def source_gate():
    # This exception never removes or weakens the build-only policy.
    lock = json.loads((ROOT / 'source-lock.json').read_text())
    expected = {'scripts/app_release.py', 'scripts/app_publication_policy.py',
                'scripts/publish_existing_394.py', 'scripts/app_release_transaction.py',
                'scripts/app-release.json', 'scripts/app-release-validation-only.json',
                '.github/workflows/openminis-app.yml', '.github/workflows/publish-existing-app394.yml'}
    p.need(set(lock) == expected, 'source lock keys')
    for name, digest in lock.items():
        p.need(p.sha(ROOT / name) == digest, 'original source/policy changed')
    c = p.config(ROOT / 'scripts/app-release.json')
    p.need(c['build'] == 394, 'fixed build')
    return c


class HTTP:
    """Official gh API transport. No URL/token/error body ever logged or saved."""
    def json(self, path):
        r = subprocess.run(['gh', 'api', f'repos/{p.REPOSITORY}' + (f'/{path}' if path else '')], capture_output=True)
        p.need(r.returncode == 0, 'authenticated API read failed')
        return json.loads(r.stdout)

    def download(self, ident, target):
        # gh handles authenticated API download redirects internally. stdout is
        # only the ZIP; stderr is discarded, not a signed URL or token log.
        with target.open('wb') as out:
            r = subprocess.run(['gh', 'api', f'repos/{p.REPOSITORY}/actions/artifacts/{ident}/zip'],
                               stdout=out, stderr=subprocess.DEVNULL)
        p.need(r.returncode == 0, 'artifact download failed')


def provenance(http):
    repo = http.json('')
    p.need(repo.get('id') == REPO_ID and repo.get('full_name') == p.REPOSITORY
           and repo.get('private') is True, 'private repository identity')
    r = http.json(f'actions/runs/{RUN}')
    p.need(r.get('id') == RUN and r.get('head_sha') == COMMIT
           and r.get('head_branch') == p.BRANCH.removeprefix('refs/heads/')
           and r.get('status') == 'completed' and r.get('conclusion') == 'success'
           and r.get('repository', {}).get('id') == REPO_ID
           and r.get('head_repository', {}).get('id') == REPO_ID
           and r.get('path') == '.github/workflows/openminis-app.yml', 'successful original CI identity')
    for ident, (name, size, digest) in ARTIFACTS.items():
        a = http.json(f'actions/artifacts/{ident}')
        w = a.get('workflow_run', {})
        p.need(a.get('id') == ident and a.get('name') == name and a.get('expired') is False
               and a.get('size_in_bytes') == size and a.get('digest') == 'sha256:' + digest
               and w.get('id') == RUN and w.get('repository_id') == REPO_ID
               and w.get('head_repository_id') == REPO_ID and w.get('head_sha') == COMMIT
               and w.get('head_branch') == p.BRANCH.removeprefix('refs/heads/'), 'artifact provenance mismatch')


def checked_zip(path, max_expanded):
    z = zipfile.ZipFile(path)
    names = z.namelist()
    p.need(len(names) == len(set(names)) and len(names) <= 20000, 'duplicate/excess ZIP entries')
    p.need(all(not n.startswith('/') and '\\' not in n and '..' not in n.split('/') for n in names), 'unsafe ZIP path')
    p.need(sum(i.file_size for i in z.infolist()) <= max_expanded, 'ZIP expansion limit')
    p.need(all(not i.flag_bits & 1 for i in z.infolist()), 'encrypted ZIP')
    p.need(z.testzip() is None, 'ZIP CRC failed')
    return z


def candidate(http, work, c):
    # No release mutations until BOTH pinned ZIPs, full IPA and Info pass.
    provenance(http)
    paths = []
    for ident, (_, size, digest) in ARTIFACTS.items():
        target = work / f'{ident}.zip'
        http.download(ident, target)
        p.need(target.stat().st_size == size and p.sha(target) == digest, 'artifact ZIP size/hash mismatch')
        paths.append(target)
    with checked_zip(paths[0], 150_000_000) as package, checked_zip(paths[1], 20_000_000) as receipts:
        p.need(set(package.namelist()) == {IPA, 'SHA256SUMS', 'minos-v64r.txt'}, 'IPA artifact members')
        evidence = json.loads(receipts.read('ipa-verification.json'))
        sums = receipts.read('SHA256SUMS')
        p.need(package.read('SHA256SUMS') == sums, 'artifact/receipt sums disagree')
        ipa = work / IPA
        with package.open(IPA) as src, ipa.open('wb') as dst:
            import shutil
            shutil.copyfileobj(src, dst)
        p.need(ipa.stat().st_size == IPA_SIZE and p.sha(ipa) == IPA_SHA, 'fixed IPA bytes mismatch')
        sums_file = work / 'SHA256SUMS'
        sums_file.write_bytes(sums)
        m = p.verify_ipa(ipa, evidence, sums_file, c, COMMIT)
        with checked_zip(ipa, 700_000_000) as contents:
            info = plistlib.loads(contents.read('Payload/Minis.app/Info.plist'))
            p.need(all(str(info.get(k)) == str(v) for k, v in evidence['info'].items()), 'actual IPA Info differs from signed CI receipt')
        return ipa, m


def execute(http, host, work, c, output, *, env=None, event=None):
    # The public wrapper invokes the common policy, which verifies all artifacts
    # before entering the unchanged durable transaction. No preapproved boolean.
    if env is None:
        env = os.environ
    if event is None:
        event = json.loads(Path(env['GITHUB_EVENT_PATH']).read_text())
    return p.publish(host, None, None, output, existing_request={
        'http': http, 'work': work, 'env': env, 'event': event})


def main():
    try:
        event = json.loads(Path(os.environ['GITHUB_EVENT_PATH']).read_text())
        context(os.environ, event)
        c = source_gate()
        with tempfile.TemporaryDirectory(prefix='publish-existing394-') as tmp:
            result = execute(HTTP(), p.GitHub(), Path(tmp), c, ROOT / 'release-evidence-existing394')
        print('APP394 manual existing-artifact transaction:', result['phase'])
        return 0
    except BaseException as error:
        # Never print arbitrary exception contents (HTTP/CLI may contain secrets).
        # Trace locations only: no source text, exception message, URLs or locals.
        import traceback
        frames = [{'file': Path(f.filename).name, 'line': f.lineno, 'function': f.name}
                  for f in traceback.extract_tb(error.__traceback__)]
        out = ROOT / 'release-evidence-existing394'
        out.mkdir(exist_ok=True)
        (out / 'entry-failure.json').write_text(json.dumps({
            'error_type': type(error).__name__, 'trace_locations': frames}, indent=2) + '\n')
        print('APP394 BLOCKED:', type(error).__name__, json.dumps(frames))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
