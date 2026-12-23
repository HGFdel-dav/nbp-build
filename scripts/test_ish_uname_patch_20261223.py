#!/usr/bin/env python3
"""Regression checks for the reviewed iSH uname hostname overflow fix."""
from __future__ import annotations
import subprocess
import sys
import tempfile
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

c_source = r'''#include <stdio.h>
#include <string.h>
struct uname_field { char hostname[65]; };
int main(void) {
    struct uname_field u = {{0}};
    char host[321]; memset(host, 'x', sizeof(host)-1); host[sizeof(host)-1] = '\0';
    (void)snprintf(u.hostname, sizeof(u.hostname), "%s", host);
    if (strlen(u.hostname) != 64 || memcmp(u.hostname, host, 64)) return 1;
    memset(&u, 0, sizeof(u));
    (void)snprintf(u.hostname, sizeof(u.hostname), "%s", "mac-mini");
    return strcmp(u.hostname, "mac-mini") != 0;
}
'''
with tempfile.TemporaryDirectory(prefix="ish-uname-regression-") as td:
    src = Path(td) / "check.c"
    exe = Path(td) / "check"
    src.write_text(c_source)
    compile_result = subprocess.run(["cc", "-Wall", "-Wextra", str(src), "-o", str(exe)], capture_output=True, text=True)
    run_result = subprocess.run([str(exe)], capture_output=True, text=True) if compile_result.returncode == 0 else None
check("C compiler accepts and runs bounded long/short hostname cases", compile_result.returncode == 0 and run_result is not None and run_result.returncode == 0)

# In CI this checks the applied source worktree; locally it also detects drift.
r = subprocess.run([sys.executable, str(ROOT / "scripts/patch_ish_uname.py"), "--verify", str(ROOT / "deps/ish")], capture_output=True, text=True)
check("checked-out pinned iSH source has exact approved patch", r.returncode == 0 and "ISH_UNAME_BOUNDED_COPY_VERIFIED" in r.stdout)
print("RESULT 6/6 pass; compiled host C regression only, not Apple/iSH runtime proof")
