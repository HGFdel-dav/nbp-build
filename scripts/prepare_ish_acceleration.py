#!/usr/bin/env python3
"""Offline, fail-closed input gate. Does not compile, launch, sign or install."""
import argparse
import hashlib
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
LOCK = ROOT / 'deps/acceleration-lock.json'

class Blocked(Exception):
    pass

def digest(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()

def validate(mode='runtime', apply=False):
    if mode not in ('off', 'runtime', 'aojit'):
        raise Blocked('Unknown acceleration mode (off/runtime/aojit only).')
    lock = json.loads(LOCK.read_text())
    if mode == 'aojit':
        # Fail before any source mutation, not after applying a patch.
        raise Blocked(lock['aojit_blocker'])
    ish = ROOT / 'deps/ish'
    commit = subprocess.check_output(['git', '-C', str(ish), 'rev-parse', 'HEAD'], text=True).strip()
    if commit != lock['engine_commit']:
        raise Blocked('Engine pin differs; do not substitute a master/tag or old e6521d9 checkout.')
    source = ish / 'asbestos/guest-arm64/jit.c'
    patch = ROOT / 'deps/patches/ish-runtime-startup.patch'
    if digest(patch) != lock['patch_sha256']:
        raise Blocked('Native permission patch hash differs.')
    current = digest(source)
    if current == lock['original_jit_sha256'] and apply:
        subprocess.run(['git', '-C', str(ish), 'apply', '--check', str(patch)], check=True)
        subprocess.run(['git', '-C', str(ish), 'apply', str(patch)], check=True)
        current = digest(source)
    if current != lock['patched_jit_sha256']:
        raise Blocked('Native source is not the verified patched input (use --apply on the exact original).')
    if mode == 'aojit':
        # The public image repo/README is not a reproducible ABI-locked artifact.
        # Do not accept a user-invented hash or an extracted __ish_aot section.
        raise Blocked(lock['aojit_blocker'])
    return {'status': 'INPUTS_VERIFIED_NOT_COMPILED', 'mode': mode,
            'engine_commit': commit, 'jit_source_sha256': current,
            'meson': ['-Djit=' + ('true' if mode == 'runtime' else 'false'),
                      '-Djit_emit=' + ('true' if mode == 'runtime' else 'false')],
            'fallback': 'AOJIT only if valid images are linked; otherwise normal gadgets',
            'aojit_images': 'BLOCKED: no ABI-locked image artifact',
            'native_compile': 'NOTRUN', 'device': 'NOTRUN'}

def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--mode', default='runtime')
    p.add_argument('--apply', action='store_true')
    p.add_argument('--check', action='store_true')
    p.add_argument('--cancel', action='store_true')
    a = p.parse_args()
    if a.cancel:
        print(json.dumps({'status': 'CANCELLED', 'mutated': False}))
        return 130
    try:
        print(json.dumps(validate(a.mode, a.apply), indent=2))
        return 0
    except (Blocked, OSError, KeyError, ValueError, subprocess.SubprocessError) as e:
        print(json.dumps({'status': 'BLOCKED', 'reason': str(e), 'compiled': False}), file=sys.stderr)
        return 78

if __name__ == '__main__':
    sys.exit(main())
