#!/usr/bin/env python3
"""Static contract for the exact iSH source patch; not an Apple/C build."""
import argparse, subprocess,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
sys.path.insert(0,str(ROOT/'scripts'))
import patch_ish_runtime_jit as patch
ISH=ROOT/'deps/ish'
ap=argparse.ArgumentParser();ap.add_argument('--source-only',action='store_true');ap.add_argument('--root',type=Path,default=ISH);args=ap.parse_args();source=args.root.resolve()
if args.source_only:
    expected=patch.patch_bytes(subprocess.check_output(['git','-C',str(source),'show',f'{patch.BASE}:{patch.REL}']))
else:
    if not (source/'.git').exists() and not (source/'.git').is_file():
        raise SystemExit('SKIP: pinned iSH submodule is not initialized')
    if subprocess.check_output(['git','-C',str(source),'rev-parse','HEAD'],text=True).strip()!=patch.BASE:
        raise SystemExit('FAIL: unexpected iSH base')
    base=subprocess.check_output(['git','-C',str(source),'show',f'{patch.BASE}:{patch.REL}'])
    expected=patch.patch_bytes(base)
    current=(source/patch.REL).read_bytes()
    assert current==expected,'worktree does not contain exact patched runtime JIT source'
s=expected.decode()
# Check the generated translation unit, not the order of Python templates.
entry=s.index('int jit_control(const char *cmd, size_t len) {')
for name, declaration in (
    ('runtime_jit_ready', 'static _Atomic bool runtime_jit_ready;'),
    ('runtime_jit_request', 'static _Atomic bool runtime_jit_request;'),
    ('runtime_jit_error', 'static _Atomic int runtime_jit_error;'),
    ('process_is_debugged', 'static bool process_is_debugged(void);'),
):
    assert s.count('\n'+declaration+'\n')==1, 'missing or duplicate declaration: '+name
    assert s.index(name)==s.index(declaration)+declaration.index(name)<entry, 'use before declaration: '+name
assert s.count('\nstatic bool process_is_debugged(void) {\n')==1
assert s.index('if (debugged && !runtime_jit_force_aot) have_region = dual ? map_dual() : map_jit();') < s.index('bool have_images = aot_nregistered > 0;')
assert 'if (!process_is_debugged()) return -2;' in s
assert 'atomic_store_explicit(&aot_only, false, memory_order_release);' in s
assert 'atomic_exchange_explicit(&runtime_jit_request, false, memory_order_acq_rel)' in s
assert 'jit_control(const char *cmd, size_t len)' in s and '"runtime-on"' in s
assert 'runtime JIT: requested; waiting for the next iSH execution step' in s
assert 'runtime JIT: ready (debugged process, dual-map executable region)' in s
assert 'runtime_jit_error, rc' in s
assert 'AOT images only (no executable memory)' in s
ent=(ROOT/'src/ios/Minis.entitlements').read_text()
for banned in ('dynamic-codesigning','com.apple.private.cs.debugger','com.apple.private.skip-library-validation'):
    assert banned not in ent, 'banned entitlement in app source: '+banned
print('PASS exact pinned iSH patch, debug gate, AOT fallback, post-attach retry, no banned entitlements')
print('STATIC ONLY: no C/Xcode build or device runtime proof')
