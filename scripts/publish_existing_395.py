#!/usr/bin/env python3
"""Explicit manual exception for ONE existing App395 artifact; never builds.
Only main() supplies a real authenticated host. Tests inject fake HTTP/hosts.
Original build-only marker remains untouched; the publisher enforces an explicit policy.
"""
from pathlib import Path
import json
import os
import plistlib
import shutil
import subprocess
import tempfile
import zipfile
import app_release as p

ROOT = Path(__file__).resolve().parents[1]
COMMIT = '52e75bcf3969e655169adf36cbec1108a89d9fcc'
RUN = 46350358273
REPO_ID = 1392495730
IPA = 'Minis-1.16-build395-iOS15.5.ipa'
IPA_SIZE = 91427393
IPA_SHA = '63a671d8099c8043fcb93dc4fbb5e2056b0294626689b58e08c4a4925d0b05d6'
ARTIFACTS = {
    15346668152: ('OpenMinis-1.16-build395-iOS15.5', 90721756,
                  '5091abe7a2be5a3dfd344be68a7c75d232a8e39e8764a402a76e3d2b87211e66'),
    15346433812: ('Minis-v64r-build-evidence', 296239,
                  'b2bde39391ade191c91a1254495ddea757db0005741f44f104c06e4c0b818267'),
}
CONFIRM = 'PUBLISH_EXISTING_APP395_15346668152'
WORKFLOW = '.github/workflows/publish-existing-app395.yml'


def context(env, event):
    p.validate_context(env)
    p.need(env.get('GITHUB_EVENT_NAME') == 'workflow_dispatch', 'manual dispatch required')
    p.need(env.get('GITHUB_REPOSITORY_ID') == str(REPO_ID), 'repository ID')
    p.need(env.get('GITHUB_WORKFLOW_REF') == f'{p.REPOSITORY}/{WORKFLOW}@{p.BRANCH}', 'workflow identity')
    p.need(event.get('inputs') == {'confirmation': CONFIRM}, 'explicit fixed-artifact confirmation required')
    p.need(env.get('APP395_MANUAL_PUBLICATION') == CONFIRM, 'manual exception not enabled')
    p.need(bool(env.get('GH_TOKEN')), 'scoped CI token required')


def source_gate():
    c = p.config(ROOT / 'scripts/app-release.json')
    p.need(c['build'] == 395, 'fixed build 395')
    m = json.loads((ROOT / 'scripts/app-release-validation-only.json').read_text())
    p.need(m.get('build') == 395 and m.get('publication_allowed') is False and m.get('mode') == 'build-verify-only',
           'build-verify-only 395 marker required')
    return c


class HTTP:
    """Official gh API transport. No URL/token/error body ever logged or saved."""
    def json(self, path):
        r = subprocess.run(['gh', 'api', f'repos/{p.REPOSITORY}' + (f'/{path}' if path else '')], capture_output=True)
        p.need(r.returncode == 0, 'authenticated API read failed')
        return json.loads(r.stdout)

    def download(self, ident, target):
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
    if env is None:
        env = os.environ
    if event is None:
        event = json.loads(Path(env['GITHUB_EVENT_PATH']).read_text())
    return p.publish(host, None, None, output, existing_request={
        'action': 'publish-existing-395', 'http': http, 'work': work, 'env': env, 'event': event})


def main():
    try:
        event = json.loads(Path(os.environ['GITHUB_EVENT_PATH']).read_text())
        context(os.environ, event)
        c = source_gate()
        with tempfile.TemporaryDirectory(prefix='publish-existing395-') as tmp:
            result = execute(HTTP(), p.GitHub(), Path(tmp), c, ROOT / 'release-evidence-existing395')
        print('APP395 manual existing-artifact transaction:', result['phase'])
        return 0
    except BaseException as error:
        import traceback
        frames = [{'file': Path(f.filename).name, 'line': f.lineno, 'function': f.name}
                  for f in traceback.extract_tb(error.__traceback__)]
        out = ROOT / 'release-evidence-existing395'
        out.mkdir(exist_ok=True)
        (out / 'entry-failure.json').write_text(json.dumps({
            'error_type': type(error).__name__, 'trace_locations': frames}, indent=2) + '\n')
        print('APP395 BLOCKED:', type(error).__name__, json.dumps(frames))
        return 1


if __name__ == '__main__':
    raise SystemExit(main())
