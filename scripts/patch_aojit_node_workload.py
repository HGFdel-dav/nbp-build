#!/usr/bin/env python3
"""Patch the pinned AOJIT guest Node workload to use packaged npm."""
from __future__ import annotations
import argparse
from pathlib import Path

REPLACEMENTS = (
    (b'echo "require(\'/usr/lib/node_modules/npm/lib/cli.js\')(process)" > /tmp/npmcli.js\n', b''),
    (b'node /tmp/npmcli.js --version; node /tmp/npmcli.js config get registry; node /tmp/npmcli.js ls -g --depth=0\n', b'npm --version; npm config get registry; npm ls -g --depth=0\n'),
    (b'node /tmp/npmcli.js i --prefix /tmp/trainnp ms kleur --no-audit --no-fund\n', b'npm --prefix /tmp/trainnp install ms kleur --no-audit --no-fund\n'),
)

def patch_bytes(raw: bytes) -> bytes:
    out = raw
    for old, new in REPLACEMENTS:
        if out.count(old) != 1:
            raise ValueError('pinned AOJIT node workload differs from reviewed input')
        out = out.replace(old, new, 1)
    if b'/tmp/npmcli.js' in out:
        raise ValueError('obsolete hardcoded npm CLI reference remains')
    return out

def main() -> int:
    ap = argparse.ArgumentParser()
    group = ap.add_mutually_exclusive_group(required=True)
    group.add_argument('--apply', action='store_true')
    group.add_argument('--verify', action='store_true')
    ap.add_argument('root', type=Path, help='extracted Alpine rootfs')
    a = ap.parse_args()
    target = a.root / 'tmp/aojit/node/node_train.sh'
    source = Path(__file__).resolve().parents[1] / 'deps/ish/benchmark/aojit/guest/node/node_train.sh'
    if not target.is_file() or not source.is_file():
        raise SystemExit(f'FAIL missing guest Node workload source/target: {source} / {target}')
    original = source.read_bytes()
    try:
        patched = patch_bytes(original)
    except ValueError as e:
        raise SystemExit(f'FAIL {e}') from e
    current = target.read_bytes()
    if a.apply:
        if current == patched:
            print('AOJIT_NODE_WORKLOAD_PATCH_ALREADY_APPLIED')
        elif current == original:
            target.write_bytes(patched)
            print('AOJIT_NODE_WORKLOAD_PATCH_APPLIED')
        else:
            raise SystemExit('FAIL extracted Node workload differs from pinned source')
    else:
        if current != patched:
            raise SystemExit('FAIL guest Node workload npm patch differs from exact reviewed source')
        print('AOJIT_NODE_WORKLOAD_PATCH_VERIFIED')
    return 0

if __name__ == '__main__':
    raise SystemExit(main())
