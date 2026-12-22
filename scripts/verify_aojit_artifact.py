#!/usr/bin/env python3
"""Fetch and fail-closed verify a prior AOJIT image-only workflow artifact.

No app build, release, or device action. GitHub API credentials come only from
GH_TOKEN in the environment and are never printed. The artifact must come from
this repository's successful aojit-images.yml run, contain all 25 catalog
images, match the current checkout's iSH commit, carry a valid internal
SHA256SUMS and contain an iOS 15.5 arm64 archive with 25 module constructors.
"""
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path, PurePosixPath

ROOT = Path(__file__).resolve().parents[1]
REPO = 'HGFdel-dav/nbp-build'
REPO_ID = 1485508175
EXPECTED_ISH_COMMIT = '8a61cd5d3a6e226d6a56cfd556123b8658225f69'
WORKFLOW_PATH = '.github/workflows/aojit-images.yml'


def need(ok, message):
    if not ok:
        raise ValueError(message)


def sha(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(8 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def safe_extract(zf, dest):
    root = Path(dest).resolve()
    for info in zf.infolist():
        p = PurePosixPath(info.filename)
        need(not p.is_absolute() and '..' not in p.parts and '\\' not in info.filename,
             'unsafe artifact member path')
        target = (root / Path(*p.parts)).resolve()
        need(target == root or root in target.parents, 'artifact member escapes extraction root')
        mode = info.external_attr >> 16
        need((mode & 0o170000) != 0o120000, 'symlink in artifact zip')
    zf.extractall(root)


def verify_checksums(root):
    sums = Path(root) / 'SHA256SUMS'
    need(sums.is_file(), 'artifact SHA256SUMS missing')
    entries, seen = [], set()
    for line in sums.read_text().splitlines():
        m = re.fullmatch(r'([0-9a-f]{64})  (\./.+)', line)
        need(m is not None, 'malformed SHA256SUMS')
        rel = m.group(2)[2:]
        p = PurePosixPath(rel)
        need(not p.is_absolute() and '..' not in p.parts and rel not in seen, 'unsafe/duplicate checksum path')
        seen.add(rel)
        path = Path(root) / Path(*p.parts)
        need(path.is_file() and sha(path) == m.group(1), 'artifact checksum mismatch: ' + rel)
        entries.append(rel)
    need('libish_aot.a' in seen and 'logs/aojit-manifest.json' in seen,
         'archive or catalog manifest is not checksummed')
    return entries


def verify_payload(root, expected_ish):
    import aojit_ci

    need(expected_ish == EXPECTED_ISH_COMMIT, 'current iSH checkout is not the approved AOJIT engine commit')
    entries = verify_checksums(root)
    archive = Path(root) / 'libish_aot.a'
    manifest_path = Path(root) / 'logs/aojit-manifest.json'
    doc = json.loads(manifest_path.read_text())
    need(doc.get('ish_commit') == expected_ish, 'recording iSH commit differs from current checkout')
    need(doc.get('expected') == list(aojit_ci.EXPECTED), 'manifest catalog differs from the current app catalog')
    need(doc.get('recorder_abi') and re.fullmatch(r'[0-9a-f]{8}', doc['recorder_abi']), 'invalid recorder ABI')
    rows = doc.get('images')
    need(isinstance(rows, list) and len(rows) == 25, 'manifest does not contain 25 images')
    need({row.get('name') for row in rows} == set(aojit_ci.EXPECTED), 'manifest image names differ')
    for row in rows:
        name = row['name']
        need(row.get('module') == aojit_ci.EXPECTED_MODULES[name], name + ': module mismatch')
        need(row.get('module_build_id') == aojit_ci.EXPECTED_BUILD_IDS[name], name + ': build-id mismatch')
        need(row.get('package') == aojit_ci.EXPECTED_PACKAGES[name], name + ': package version mismatch')
        need(row.get('image_has_recorder_abi') is True, name + ': ABI mismatch')
        rel = row.get('image')
        need(rel == 'aot_' + name + '.S', name + ': unsafe/mismatched image name')
        need(re.fullmatch(r'[0-9a-f]{64}', row.get('image_sha256', '')) is not None,
             name + ': invalid image SHA256 in manifest')
    archive_meta = doc.get('archive', {})
    need(archive_meta.get('sha256') == sha(archive) and archive_meta.get('bytes') == archive.stat().st_size,
         'archive differs from the manifest')

    members = subprocess.check_output(['ar', '-t', str(archive)], text=True).splitlines()
    expected_members = {f'aot_{name}.o' for name in aojit_ci.EXPECTED}
    image_members = {x for x in members if re.fullmatch(r'aot_[a-z0-9_]+\.o', x)}
    need(image_members == expected_members, 'archive member names differ from the exact 25-image catalog')
    nm = subprocess.check_output(['nm', '-g', str(archive)], text=True, stderr=subprocess.DEVNULL)
    expected_symbols = {'_ish_aot_module_' + name for name in aojit_ci.EXPECTED}
    defined_symbols = set()
    for line in nm.splitlines():
        fields = line.split()
        if len(fields) >= 2 and fields[-1].startswith('_ish_aot_module_') and fields[-2] not in ('U', 'u'):
            defined_symbols.add(fields[-1])
    need(defined_symbols == expected_symbols, 'defined module descriptors differ from the exact 25-image catalog')
    with tempfile.TemporaryDirectory() as td:
        subprocess.check_call(['ar', '-x', str(archive), 'aot_pyselect.o'], cwd=td)
        load = subprocess.check_output(['otool', '-l', str(Path(td) / 'aot_pyselect.o')], text=True)
        build_commands = load.split('cmd LC_BUILD_VERSION')[1:]
        need(build_commands, 'archive object has no LC_BUILD_VERSION')
        build = build_commands[0]
        need(re.search(r'^\s*platform 2\s*$', build, re.M), 'archive object is not platform iOS')
        need(re.search(r'^\s*minos 15\.5\s*$', build, re.M), 'archive object minimum OS is not iOS 15.5')
    return {'archive_bytes': archive.stat().st_size, 'archive_sha256': sha(archive),
            'catalog_images': 25, 'archive_members': len(image_members),
            'module_symbols': len(defined_symbols), 'minimum_os': '15.5',
            'platform': 'iOS', 'manifest_sha256': sha(manifest_path),
            'checksummed_files': len(entries), 'ish_commit': expected_ish,
            'recorder_abi': doc['recorder_abi']}


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def api_json(url, token):
    req = urllib.request.Request(url, headers={
        'Accept': 'application/vnd.github+json',
        'Authorization': 'Bearer ' + token,
        'X-GitHub-Api-Version': '2022-11-28',
        'User-Agent': 'OpenMinis-AOJIT-artifact-verifier'})
    with urllib.request.urlopen(req, timeout=45) as r:
        need(r.status == 200, 'GitHub API status ' + str(r.status))
        return json.loads(r.read())


def download_zip(url, token, out):
    req = urllib.request.Request(url, headers={
        'Accept': 'application/vnd.github+json',
        'Authorization': 'Bearer ' + token,
        'X-GitHub-Api-Version': '2022-11-28',
        'User-Agent': 'OpenMinis-AOJIT-artifact-verifier'})
    opener = urllib.request.build_opener(NoRedirect())
    try:
        response = opener.open(req, timeout=45)
    except urllib.error.HTTPError as e:
        need(e.code in (302, 303), f'artifact download expected redirect, got HTTP {e.code}')
        location = e.headers.get('Location')
        need(location is not None, 'GitHub artifact redirect has no location')
        parsed = urllib.parse.urlparse(location)
        need(parsed.scheme == 'https', 'artifact redirect is not HTTPS')
        # Deliberately do not forward the GitHub token to the signed object URL.
        response = urllib.request.urlopen(urllib.request.Request(location), timeout=180)
    try:
        need(response.status == 200, 'artifact object response is not HTTP 200')
        with open(out, 'wb') as f:
            shutil.copyfileobj(response, f, length=8 << 20)
    finally:
        response.close()


def fetch(run_id, expected_ish, out_dir):
    token = os.environ.get('GH_TOKEN', '')
    need(token, 'GH_TOKEN is required for GitHub artifact read')
    need(re.fullmatch(r'[1-9][0-9]{0,18}', str(run_id)), 'invalid workflow run id')
    base = f'https://api.github.com/repos/{REPO}'
    wf = api_json(base + '/actions/workflows/aojit-images.yml', token)
    run = api_json(base + '/actions/runs/' + str(run_id), token)
    need(wf.get('path') == WORKFLOW_PATH and run.get('workflow_id') == wf.get('id'),
         'run did not execute the AOJIT image-only workflow')
    repo = run.get('repository') or {}
    need(repo.get('id') == REPO_ID and run.get('head_repository', {}).get('id') == REPO_ID,
         'AOJIT run is not from the expected public repository')
    need(run.get('status') == 'completed' and run.get('conclusion') == 'success',
         'AOJIT workflow is not a successful completed run')
    need(str(run.get('head_branch', '')).startswith('aojit-images-'),
         'AOJIT artifacts must be produced from an aojit-images-* branch')
    head = run.get('head_sha', '')
    attempt = run.get('run_attempt')
    need(re.fullmatch(r'[0-9a-f]{40}', head) and isinstance(attempt, int) and attempt > 0,
         'invalid AOJIT run identity')
    name = f'OpenMinis-aojit-{head}-{attempt}'
    listing = api_json(base + f'/actions/runs/{run_id}/artifacts?per_page=100', token)
    matches = [a for a in listing.get('artifacts', []) if a.get('name') == name and not a.get('expired')]
    need(len(matches) == 1, 'expected one unexpired AOJIT artifact for this exact run attempt')
    artifact = matches[0]
    need(artifact.get('workflow_run', {}).get('id') == int(run_id), 'artifact belongs to another run')
    Path(out_dir).mkdir(parents=True, exist_ok=True)
    zip_path = Path(out_dir) / 'artifact.zip'
    download_zip(base + f"/actions/artifacts/{artifact['id']}/zip", token, zip_path)
    payload = Path(out_dir) / 'payload'
    payload.mkdir(exist_ok=True)
    with zipfile.ZipFile(zip_path) as zf:
        bad = zf.testzip()
        need(bad is None, 'artifact zip CRC failure: ' + str(bad))
        safe_extract(zf, payload)
    result = verify_payload(payload, expected_ish)
    result.update({'run_id': int(run_id), 'run_sha': head, 'run_attempt': attempt,
                   'artifact_id': artifact['id'], 'artifact_name': name})
    return result, payload


def main(argv):
    if len(argv) != 5 or argv[1] != 'fetch':
        print('usage: verify_aojit_artifact.py fetch <run-id> <expected-ish-commit> <output-dir>', file=sys.stderr)
        return 2
    try:
        result, payload = fetch(argv[2], argv[3], argv[4])
        print(json.dumps(result, sort_keys=True))
        print(str(payload / 'libish_aot.a'))
        return 0
    except Exception as e:
        print('AOJIT_ARTIFACT_REJECTED: ' + str(e), file=sys.stderr)
        return 1


if __name__ == '__main__':
    sys.exit(main(sys.argv))
