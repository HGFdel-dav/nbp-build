#!/usr/bin/env python3
"""Offline Swift 5/6 harness for official-first primary + secondary API key backup/restore.

Extracts actual production declarations unchanged. Missing swiftc always reports
NATIVE_NOTRUN and exits 1 (fail-closed); --check-extract checks extraction and
source contracts locally without claiming native compilation or runtime proof.
"""
import argparse, hashlib, json, shutil, subprocess, sys, tempfile
from pathlib import Path
from test_turn_retry_entry_20261212 import declaration

ROOT = Path(__file__).resolve().parents[1]
SECRETS = ROOT / 'src/ios/Agent/Backup/BackupSecrets.swift'
POLICY = ROOT / 'src/ios/Agent/Backup/BackupAPIKeyRestorePolicy.swift'
IMPORTER = ROOT / 'src/ios/Agent/Backup/BackupSecretsImporter.swift'
MULTI = ROOT / 'src/ios/Providers/ProviderMultiKeys.swift'
STORE = ROOT / 'src/ios/Providers/ProviderConfigStore.swift'
RESTORE_VIEW = ROOT / 'src/ios/Views/Settings/BackupRestoreView.swift'
FIXTURE = ROOT / 'scripts/fixtures/backup_credentials433.swift'


def slice_between(text, start, end):
    assert text.count(start) == 1, start
    a = text.index(start)
    if end is None:
        return text[a:].rstrip()
    assert text.count(end) == 1, end
    b = text.index(end, a)
    return text[a:b]


def assemble():
    secrets, policy, importer = SECRETS.read_text(), POLICY.read_text(), IMPORTER.read_text()
    multi, store, view = MULTI.read_text(), STORE.read_text(), RESTORE_VIEW.read_text()
    assert 'apiKeyPolicySection' not in view and 'apiKeyRestorePolicy' not in view, 'bespoke restore UI must stay removed'
    assert 'BackupCredentialPolicy.plan(' in importer and 'BackupCredentialPolicy.plan(' in policy, 'official policy required'
    assert 'restoreForBackup(from:' in (ROOT / 'src/ios/Agent/Backup/BackupImporter+Categories.swift').read_text()
    assert 'collectForBackup(instances:' in (ROOT / 'src/ios/Agent/Backup/BackupExporter.swift').read_text()
    # Only this type owns the backup members. File-level trace declarations
    # after its closing brace must never become part of the fixture manager.
    manager = declaration(multi, 'final class ProviderMultiKeyManager:')
    mgr_block = slice_between(manager, '    // MARK: - Backup snapshot / restore\n', None)
    assert mgr_block.endswith('\n}'), 'manager extension tail changed'
    mgr_block = mgr_block[:-1].replace('UserDefaults.standard', 'defaults')
    fragments = {
        'SECRET_TYPE': declaration(secrets, 'struct BackupSecrets:'),
        'KEY_POLICY': policy.replace('import Foundation\n', ''),
        'KEY_TYPE': declaration(multi, 'struct ProviderAPIKey:'),
        'STRATEGY': declaration(multi, 'enum MultiKeyStrategy:'),
        'BACKUP_ERROR': declaration(multi, 'enum ProviderMultiKeyBackupError:'),
        'MANAGER_BACKUP': mgr_block,
        'UPSERT': declaration(store, '    static func restoreAPIKeyForBackup('),
        'COLLECT_RING': declaration(secrets, '    static func collectForBackup('),
        'IMPORTER': declaration(importer, 'enum BackupSecretsImporter {'),
    }
    source = FIXTURE.read_text()
    for name, body in fragments.items():
        marker = f'/* ACTUAL_{name} */'
        assert source.count(marker) == 1, marker
        source = source.replace(marker, body, 1)
    assert '/* ACTUAL_' not in source
    return source, fragments


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--check-extract', action='store_true')
    p.add_argument('--emit-harness', type=Path)
    args = p.parse_args()
    source, fragments = assemble()
    if args.emit_harness:
        args.emit_harness.parent.mkdir(parents=True, exist_ok=True)
        args.emit_harness.write_text(source)
    summary = {
        'extraction': 'PASS',
        'fragments': {k: hashlib.sha256(v.encode()).hexdigest()[:16] for k, v in fragments.items()},
        'harness_sha256': hashlib.sha256(source.encode()).hexdigest(),
        'native': 'NOTRUN_NO_SWIFTC',
    }
    if args.check_extract:
        print(json.dumps(summary, indent=2))
        return 0
    swiftc = shutil.which('swiftc')
    if not swiftc:
        print(json.dumps(summary, indent=2))
        print('BACKUP433_NATIVE_NOTRUN: swiftc unavailable')
        return 1
    with tempfile.TemporaryDirectory() as td:
        src = Path(td) / 'main.swift'
        src.write_text(source)
        for ver in ('5', '6'):
            exe = Path(td) / f'run{ver}'
            c = subprocess.run([swiftc, '-swift-version', ver, '-parse-as-library', str(src), '-o', str(exe)],
                               capture_output=True, text=True)
            if c.returncode != 0:
                print(c.stderr or c.stdout, file=sys.stderr)
                return c.returncode
            r = subprocess.run([str(exe)], capture_output=True, text=True)
            if r.returncode != 0 or 'BACKUP433_NATIVE_PASS' not in r.stdout:
                print(r.stdout + r.stderr, file=sys.stderr)
                return r.returncode or 1
            print(f'Swift {ver}: {r.stdout.strip()}')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
