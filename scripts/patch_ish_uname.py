#!/usr/bin/env python3
"""Apply and verify the one reviewed recorder/app iSH source adjustment.

The upstream pinned submodule remains untouched in Git. The app CI applies a
single bounded copy change to the checked-out worktree so long macOS runner
hostnames cannot overflow Linux utsname.nodename[65]. Both the App library and
AOJIT recorder use this exact adjusted source.
"""
from __future__ import annotations
import argparse
import subprocess
from pathlib import Path

BASE = "8a61cd5d3a6e226d6a56cfd556123b8658225f69"
REL = "kernel/uname.c"
OLD = b"    strcpy(uts->hostname, hostname);\n"
NEW = b'    snprintf(uts->hostname, sizeof(uts->hostname), "%s", hostname);\n'

def run(root: Path, *args: str) -> str:
    return subprocess.check_output(["git", "-C", str(root), *args], text=True).strip()

def patch_bytes(original: bytes) -> bytes:
    if original.count(OLD) != 1 or NEW in original:
        raise ValueError("pinned uname source differs from reviewed input")
    return original.replace(OLD, NEW, 1)

def expected(root: Path) -> bytes:
    head = run(root, "rev-parse", "HEAD")
    if head != BASE:
        raise SystemExit(f"FAIL unexpected pinned iSH revision {head}")
    original = subprocess.check_output(["git", "-C", str(root), "show", f"{BASE}:{REL}"])
    try:
        return patch_bytes(original)
    except ValueError as e:
        raise SystemExit(f"FAIL {e}") from e

def main() -> int:
    ap = argparse.ArgumentParser()
    group = ap.add_mutually_exclusive_group(required=True)
    group.add_argument("--apply", action="store_true")
    group.add_argument("--verify", action="store_true")
    ap.add_argument("root", type=Path)
    a = ap.parse_args()
    root = a.root.resolve()
    target = root / REL
    want = expected(root)
    current = target.read_bytes()
    if a.apply:
        if current == want:
            print("ISH_UNAME_BOUNDED_COPY_ALREADY_APPLIED")
        elif current == subprocess.check_output(["git", "-C", str(root), "show", f"{BASE}:{REL}"]):
            target.write_bytes(want)
            print("ISH_UNAME_BOUNDED_COPY_APPLIED")
        else:
            raise SystemExit("FAIL unexpected modifications in pinned uname.c")
    else:
        if current != want:
            raise SystemExit("FAIL bounded uname copy is not applied exactly")
        print("ISH_UNAME_BOUNDED_COPY_VERIFIED")
    return 0

if __name__ == "__main__":
    raise SystemExit(main())
