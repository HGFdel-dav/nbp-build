#!/usr/bin/env python3
"""Offline mutation tests for the source contract, NOT execution of Swift.
Each negative changes one shipping-source gate and must make the contract fail.
"""
from pathlib import Path
import subprocess, tempfile, json, argparse, sys
ROOT = Path(__file__).resolve().parents[1]
p = argparse.ArgumentParser(); p.add_argument('--result', type=Path); a = p.parse_args()
about = ROOT / 'src/ios/Views/Settings/AboutView.swift'
env = ROOT / 'src/ios/Shared/EnvVarStore.swift'
from single_repo_legacy_projection import historical_text
s = historical_text(about)
print("HISTORICAL435 private-auth source mutations; not shipping public-runtime proof",flush=True)
mutations = {
    'extra consent UI returns': ('                updateStateRow', '                Text("允许私有应用更新？")\n                updateStateRow'),
    'snapshot consent dependency returns': ('        let revision = credentialRevision\n        guard let chosen', '        let consent = readConsent()\n        let revision = credentialRevision\n        guard let chosen'),
    'duplicate credential accepted': ('matches.count == 1', 'matches.count >= 1'),
    'disabled credential accepted': ('store.isEnabled(id: entry.id)', 'true'),
    'public repo accepted': ('repo.private,', 'true,'),
    'wrong repository ID accepted': ('repositoryID: Int64 = 1_392_495_730', 'repositoryID: Int64 = 99'),
    'wrong account accepted': ('user.login == PrivateUpdateURLPolicy.owner', 'true'),
    'revision ignored': ('now.credentialRevision == expected.credentialRevision', 'true'),
    'generation ignored': ('now.generation == expected.generation', 'true'),
    'fingerprint ignored': ('now.fingerprint == expected.fingerprint', 'true'),
    'entry ID ignored': ('now.entryID == expected.entryID', 'true'),
    'automatic opt-out bypassed': ('        guard enabled else { return }', '        // opted-out auto check bypass'),
    'cancel removed': ('        task?.cancel()', '        // cancellation removed'),
    'cached credential clear removed': ('Self.cachedAuthorizationKey,Self.lastCheckKey,Self.checkedBuildKey,Self.pendingBuildKey', 'Self.lastCheckKey,Self.checkedBuildKey'),
    'integrity removed': ('var hasher = SHA256()', 'var hasher = NoIntegrity()'),
    'install confirmation removed': ('confirmUpdateInstall', 'unconfirmedInstall'),
    'CDN wrong repo allowed': ('/github-production-release-asset/\\(repositoryID)/', '/github-production-release-asset/'),
    'CDN token query allowed': ('signedFields.contains($0.name)', 'true'),
    'background bearer persisted': ('sourceURL: url.absoluteString', 'sourceURL: signedURL.absoluteString'),
}
rows = []
with tempfile.TemporaryDirectory(prefix='private-update-source-mutations-') as tmp:
    root = Path(tmp)
    dest = root / about.relative_to(ROOT); dest.parent.mkdir(parents=True)
    ef = root / env.relative_to(ROOT); ef.parent.mkdir(parents=True); ef.write_text(env.read_text())
    command = [sys.executable, str(ROOT/'scripts/test_private_inapp_update.py'), '--app', str(root)]
    dest.write_text(s)
    baseline = subprocess.run(command, capture_output=True, text=True, timeout=120)
    assert baseline.returncode == 0, baseline.stdout + baseline.stderr
    for name, (old, new) in mutations.items():
        assert old in s, name
        dest.write_text(s.replace(old, new))
        r = subprocess.run(command, capture_output=True, text=True, timeout=120)
        rows.append({'case': name, 'rejected': r.returncode != 0, 'exit': r.returncode})
result = {'status': 'PASS' if all(r['rejected'] for r in rows) else 'FAIL',
          'scope': 'source contract mutation only; Swift behavior NOTRUN here',
          'baseline_exit': baseline.returncode, 'mutations': rows}
if a.result: a.result.write_text(json.dumps(result, ensure_ascii=False, indent=2)+'\n')
print(json.dumps(result, ensure_ascii=False, indent=2))
sys.exit(0 if result['status'] == 'PASS' else 1)
