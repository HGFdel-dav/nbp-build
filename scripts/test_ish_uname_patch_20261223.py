#!/usr/bin/env python3
"""Regression checks for the reviewed iSH uname hostname overflow fix."""
from __future__ import annotations
import ctypes
import sys
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import patch_ish_uname as patch

def check(name: str, ok: bool) -> None:
    print(("PASS " if ok else "FAIL ") + name)
    if not ok:
        raise SystemExit(1)

sample = b"void do_uname(struct uname *uts) {\n    strcpy(uts->hostname, hostname);\n}\n"
fixed = patch.patch_bytes(sample)
check("only hostname copy is replaced by a bounded snprintf", fixed == sample.replace(patch.OLD, patch.NEW, 1))
for bad in (b"no hostname copy here\n", sample + sample):
    try:
        patch.patch_bytes(bad)
    except ValueError:
        rejected = True
    else:
        rejected = False
    check("missing/ambiguous source rejected", rejected)

libc = ctypes.CDLL(None)
libc.snprintf.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_char_p, ctypes.c_char_p]
libc.snprintf.restype = ctypes.c_int
buf = ctypes.create_string_buffer(65)
host = b"runner-hostname-" * 20
written = libc.snprintf(buf, ctypes.sizeof(buf), b"%s", host)
check("65-byte uname field safely truncates long host name", buf.value == host[:64] and len(buf.value) == 64)
short = b"mac-mini"
buf2 = ctypes.create_string_buffer(65)
written2 = libc.snprintf(buf2, ctypes.sizeof(buf2), b"%s", short)
check("short host name remains byte-identical", written2 == len(short) and buf2.value == short)

# In CI this checks the applied source worktree; locally it also detects drift.
import subprocess
r = subprocess.run([sys.executable, str(ROOT / "scripts/patch_ish_uname.py"), "--verify", str(ROOT / "deps/ish")], capture_output=True, text=True)
check("checked-out pinned iSH source has exact approved patch", r.returncode == 0 and "ISH_UNAME_BOUNDED_COPY_VERIFIED" in r.stdout)
print("RESULT 6/6 pass; source/host C-library regression only, not Apple build/runtime proof")
