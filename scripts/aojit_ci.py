#!/usr/bin/env python3
"""AOJIT CI gates for the iOS 15.5 candidate.

  core <rootfs>
      the five bundled core modules have the build-ids of the Alpine 3.21.0
      minirootfs the app ships (same values as the official app catalog)
  verify <images dir>
      exactly the expected aot_<name>.S, each shaped like tools/jit_aot/gen.py
      output (AOT text section at the start, register constructor at the end)
  manifest <images dir> <rootfs> <abi hex> <archive> <out.json> [key=value...]
      per image: module, real path, build-id, owning apk package, digests, and
      whether the image carries the recorder's abi; fails if a core image was
      not recorded from the bundled build or an image has another abi

None of this proves that the iOS app accepts an image or hits in it. The
AOT-only CLI check in record_aojit_macos.sh covers acceptance on macOS; the
app's AOJIT status report covers the device.
"""
import hashlib
import json
import os
import re
import struct
import sys
from pathlib import Path

# The official app catalog includes PCRE2. Its upstream pcre_train2.sh
# workload is absent from the public ish tree; use public rg/rg_train.sh,
# whose `rg -P` case loads the same libpcre2-8.so.0 module. The `rg` image
# itself stays held out because it is not in AOJITCatalog.
CORE_NAMES = ('musl', 'busybox', 'zlib', 'crypto', 'ssl')
CURRENT_NAMES = ('python', 'node', 'sqlite', 'pcre2', 'imaging', 'webp', 'jpeg', 'numpy', 'ssh', 'scp',
                 'pyjson', 'pyhashlib', 'pyblake2', 'pystruct', 'pydatetime', 'pybinascii',
                 'pymath', 'pyzlib', 'pysocket', 'pyselect')
EXPECTED = CORE_NAMES + CURRENT_NAMES

CORE = {
    'musl': (('lib/ld-musl-aarch64.so.1',), '384940f9110e809da953d6fbabcb31d297c217b5'),
    'busybox': (('bin/busybox',), '2f8b429ec88eacccb94c8bb23ec060ab4a028ee8'),
    'zlib': (('usr/lib/libz.so.1.3.1', 'lib/libz.so.1.3.1', 'usr/lib/libz.so.1', 'lib/libz.so.1'), '0b23d104a896ab2e7e3a8144b70175fb3ce8cbd9'),
    'crypto': (('usr/lib/libcrypto.so.3', 'lib/libcrypto.so.3'), '1dcac613c1f6b724c56844356ad82a8c97ff401a'),
    'ssl': (('usr/lib/libssl.so.3', 'lib/libssl.so.3'), 'd0b98a4924a7a7dcc3f3f31dc5645db6ffd4fd9c'),
}
# Exact module build-ids from the official app catalog. A newer APK can be
# recorded successfully yet be useless to this catalog; reject it here rather
# than make an image that silently never matches on the device.
EXPECTED_BUILD_IDS = {
    'musl': '384940f9110e809da953d6fbabcb31d297c217b5',
    'busybox': '2f8b429ec88eacccb94c8bb23ec060ab4a028ee8',
    'python': '2845aa4dc27db8f860cb82bb1e733fff26a1e111',
    'node': '75fddd4ad61eb31ca5eb9917be4217eeebc889c6',
    'imaging': '4c527f1dd53c539fadb6e761f32fe1c97453f94e',
    'webp': '8ef75205b20db80a13c5a7cc73c4010bf5ee4d6f',
    'jpeg': '18c1b17b04d907c6774bf76263b9fa42e9408db8',
    'numpy': '04b4971c8e52a43f5c0608f64d7b13207b8c1c3e',
    'zlib': '0b23d104a896ab2e7e3a8144b70175fb3ce8cbd9',
    'sqlite': '0cd2f33152f67d2b77c8468184bbe0cef1d7e7f2',
    'crypto': '1dcac613c1f6b724c56844356ad82a8c97ff401a',
    'ssl': 'd0b98a4924a7a7dcc3f3f31dc5645db6ffd4fd9c',
    'pcre2': '670947d4acae16869d787c05238433d38333e1a1',
    'ssh': '33af3e0eafe4766f4d33ae4eb16c8ea713be19e4',
    'scp': 'cbc5234e3d96db92e8acd726e6743ec76b66e03d',
    'pyjson': '12cee56865fb4afcc00f1e63be9f36e948488bd2',
    'pyhashlib': '04dff23fff61f99ac22c4108fc8f70568f143e9d',
    'pyblake2': '03d10fff74925418d8c4906ca19770360950ed03',
    'pystruct': 'ecbcff3097cc4dd5979c23c48a984a2d0fd30140',
    'pydatetime': 'fcd4442d8c5e41cb71112640a189e7c280db9377',
    'pybinascii': '7072c03062e91be10b95a26d5a47b7b439b2d8a9',
    'pymath': '31ed699ffa119d5a25859a07b52c3d96770df3c7',
    'pyzlib': '90b5288013235ec78c00dd519d77053f613995e3',
    'pysocket': 'f8ed76b8a5d6e84dac715cb934b26dc2caa28a88',
    'pyselect': 'fd5415e308662b00a8e8426432c97de619fda99d',
}
EXPECTED_MODULES = {
    'musl': '/lib/ld-musl-aarch64.so.1', 'busybox': '/bin/busybox',
    'python': '/usr/lib/libpython3.12.so.1.0', 'node': '/usr/bin/node',
    'imaging': '/usr/lib/python3.12/site-packages/PIL/_imaging.cpython-312-aarch64-linux-musl.so',
    'webp': '/usr/lib/libwebp.so.7.1.9', 'jpeg': '/usr/lib/libjpeg.so.8.3.2',
    'numpy': '/usr/lib/python3.12/site-packages/numpy/_core/_multiarray_umath.cpython-312-aarch64-linux-musl.so',
    'zlib': '/usr/lib/libz.so.1.3.1', 'sqlite': '/usr/lib/libsqlite3.so.0.8.6',
    'crypto': '/usr/lib/libcrypto.so.3', 'ssl': '/usr/lib/libssl.so.3',
    'pcre2': '/usr/lib/libpcre2-8.so.0.12.0', 'ssh': '/usr/bin/ssh', 'scp': '/usr/bin/scp',
    'pyjson': '/usr/lib/python3.12/lib-dynload/_json.cpython-312-aarch64-linux-musl.so',
    'pyhashlib': '/usr/lib/python3.12/lib-dynload/_hashlib.cpython-312-aarch64-linux-musl.so',
    'pyblake2': '/usr/lib/python3.12/lib-dynload/_blake2.cpython-312-aarch64-linux-musl.so',
    'pystruct': '/usr/lib/python3.12/lib-dynload/_struct.cpython-312-aarch64-linux-musl.so',
    'pydatetime': '/usr/lib/python3.12/lib-dynload/_datetime.cpython-312-aarch64-linux-musl.so',
    'pybinascii': '/usr/lib/python3.12/lib-dynload/binascii.cpython-312-aarch64-linux-musl.so',
    'pymath': '/usr/lib/python3.12/lib-dynload/math.cpython-312-aarch64-linux-musl.so',
    'pyzlib': '/usr/lib/python3.12/lib-dynload/zlib.cpython-312-aarch64-linux-musl.so',
    'pysocket': '/usr/lib/python3.12/lib-dynload/_socket.cpython-312-aarch64-linux-musl.so',
    'pyselect': '/usr/lib/python3.12/lib-dynload/select.cpython-312-aarch64-linux-musl.so',
}
EXPECTED_PACKAGES = {
    'musl': 'musl 1.2.5-r8', 'busybox': 'busybox 1.37.0-r8',
    'python': 'python3 3.12.16-r0', 'node': 'nodejs 22.23.5-r0',
    'imaging': 'py3-pillow 11.0.0-r0', 'webp': 'libwebp 1.4.0-r0',
    'jpeg': 'libjpeg-turbo 3.0.4-r0', 'numpy': 'py3-numpy 2.1.3-r0',
    'zlib': 'zlib 1.3.1-r2', 'sqlite': 'sqlite-libs 3.48.0-r4',
    'crypto': 'libcrypto3 3.3.2-r4', 'ssl': 'libssl3 3.3.2-r4',
    'pcre2': 'pcre2 10.43-r1', 'ssh': 'openssh-client-default 9.9_p2-r1',
    'scp': 'openssh-client-common 9.9_p2-r1',
    'pyjson': 'python3 3.12.16-r0', 'pyhashlib': 'python3 3.12.16-r0',
    'pyblake2': 'python3 3.12.16-r0', 'pystruct': 'python3 3.12.16-r0',
    'pydatetime': 'python3 3.12.16-r0', 'pybinascii': 'python3 3.12.16-r0',
    'pymath': 'python3 3.12.16-r0', 'pyzlib': 'python3 3.12.16-r0',
    'pysocket': 'python3 3.12.16-r0', 'pyselect': 'python3 3.12.16-r0',
}
if any(set(m) != set(EXPECTED) for m in (EXPECTED_BUILD_IDS, EXPECTED_MODULES, EXPECTED_PACKAGES)):
    raise RuntimeError('AOJIT lock does not cover the exact app catalog')


def inside(root, guest_path):
    """Host path of a guest path, following symlinks without leaving the rootfs."""
    root = Path(root)
    todo = [p for p in guest_path.strip('/').split('/') if p]
    done = []
    hops = 0
    while todo:
        part = todo.pop(0)
        if part == '.':
            continue
        if part == '..':
            if done:
                done.pop()
            continue
        host = root.joinpath(*done, part)
        if host.is_symlink():
            hops += 1
            if hops > 32:
                raise ValueError(f'symlink loop under {guest_path}')
            target = os.readlink(host)
            if target.startswith('/'):
                done = []
            todo = [p for p in target.split('/') if p] + todo
            continue
        done.append(part)
    return root.joinpath(*done)


def guest_path(root, host):
    return '/' + str(Path(host).relative_to(root))


def build_id(path):
    """NT_GNU_BUILD_ID of a 64-bit little-endian ELF (as gen.py reads it), '' if none."""
    with open(path, 'rb') as f:
        data = f.read(1 << 16)
        if data[:6] != b'\x7fELF\x02\x01':
            return ''
        phoff, = struct.unpack_from('<Q', data, 0x20)
        phentsize, phnum = struct.unpack_from('<HH', data, 0x36)
        for i in range(phnum):
            f.seek(phoff + i * phentsize)
            ptype, _, noff, _, _, nsize = struct.unpack('<IIQQQQ', f.read(40))
            if ptype != 4:   # PT_NOTE
                continue
            f.seek(noff)
            notes, p = f.read(nsize), 0
            while p + 12 <= len(notes):
                namesz, descsz, ntype = struct.unpack_from('<III', notes, p)
                name, desc = p + 12, p + 12 + ((namesz + 3) & ~3)
                if ntype == 3 and notes[name:name + namesz] == b'GNU\0' and 0 < descsz <= 20:
                    return notes[desc:desc + descsz].hex()
                p = desc + ((descsz + 3) & ~3)
    return ''


def sha256(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(8 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def head_tail(path, head=1 << 16, tail=1 << 18):
    size = os.path.getsize(path)
    with open(path, 'rb') as f:
        first = f.read(head)
        f.seek(max(0, size - tail))
        last = f.read(tail)
    return first.decode('utf-8', 'replace'), last.decode('utf-8', 'replace')


def cmd_core(rootfs):
    bad = 0
    for name in CORE_NAMES:
        candidates, want = CORE[name]
        found = next((inside(rootfs, c) for c in candidates if inside(rootfs, c).is_file()), None)
        got = build_id(found) if found else ''
        ok = got == want
        bad += not ok
        where = guest_path(rootfs, found) if found else '/' + candidates[0]
        print(f"{'PASS' if ok else 'FAIL'} {name}: {where} build-id {got or '-'} (want {want})")
    return 1 if bad else 0


def images(d):
    return {p.stem[4:]: p for p in sorted(Path(d).glob('aot_*.S'))}


def cmd_verify(d):
    found = images(d)
    errors = []
    missing = [n for n in EXPECTED if n not in found]
    extra = sorted(set(found) - set(EXPECTED))
    if missing:
        errors.append(f'missing images: {missing}')
    if extra:
        errors.append(f'unexpected images: {extra}')
    for name, path in found.items():
        if path.stat().st_size < 4096:
            errors.append(f'{path.name}: only {path.stat().st_size} bytes')
            continue
        first, last = head_tail(path)
        if '.section __TEXT,__ish_aot' not in first:
            errors.append(f'{path.name}: no __TEXT,__ish_aot section at the start')
        if f'_ish_aot_module_{name}:' not in last or 'b _ish_aot_register' not in last:
            errors.append(f'{path.name}: no _ish_aot_module_{name} descriptor / register constructor at the end')
    for e in errors:
        print('FAIL', e)
    if errors:
        return 1
    print(f'PASS {len(found)}/{len(EXPECTED)} AOJIT images present and shaped like gen.py output')
    return 0


def installed_owners(rootfs):
    """guest path -> 'package version', from the rootfs's apk database."""
    db = Path(rootfs) / 'lib/apk/db/installed'
    owners, pkg, ver, folder = {}, None, None, ''
    if not db.is_file():
        return owners
    for line in db.read_text(errors='replace').splitlines():
        if not line:
            pkg, ver, folder = None, None, ''
        elif line.startswith('P:'):
            pkg = line[2:]
        elif line.startswith('V:'):
            ver = line[2:]
        elif line.startswith('F:'):
            folder = line[2:]
        elif line.startswith('R:') and pkg:
            owners['/' + '/'.join(x for x in (folder, line[2:]) if x)] = f'{pkg} {ver}'
    return owners


def cmd_manifest(d, rootfs, abi_hex, archive, out, *extra):
    abi = int(abi_hex, 16)
    # gen.py writes the descriptor as `_ish_aot_module_<name>:`, `.quad Lpath`, `.quad <size>`,
    # the digest bytes, `.long ntrans, nidx`, `.quad Ltrans`, then
    # `.long prologue_words, entry_off, n_pinned, abi`: the first 4-number .long after the label.
    descriptor_abi = re.compile(r'^\s*\.long\s+\d+,\s*\d+,\s*\d+,\s*(\d+)\s*$', re.M)
    owners = installed_owners(rootfs)
    rows, errors = [], []
    found_images = images(d)
    if set(found_images) != set(EXPECTED):
        errors.append(f"image names differ: missing={sorted(set(EXPECTED) - set(found_images))} extra={sorted(set(found_images) - set(EXPECTED))}")
    for name, path in found_images.items():
        first, last = head_tail(path)
        m = re.search(r'// AOT image of (\S+?):', first)
        module = m.group(1) if m else None
        label = f'_ish_aot_module_{name}:'
        found = descriptor_abi.search(last, last.find(label)) if label in last else None
        abis = {int(found.group(1))} if found else set()
        row = {'name': name, 'group': 'core' if name in CORE else 'current', 'image': path.name,
               'image_bytes': path.stat().st_size, 'image_sha256': sha256(path), 'module': module,
               'expected_module': EXPECTED_MODULES[name], 'expected_build_id': EXPECTED_BUILD_IDS[name],
               'expected_package': EXPECTED_PACKAGES[name], 'image_has_recorder_abi': abi in abis}
        if not row['image_has_recorder_abi']:
            errors.append(f'{path.name}: descriptor abi {sorted(abis)} is not the recorder abi {abi:08x}')
        if module:
            if module != EXPECTED_MODULES[name]:
                errors.append(f'{path.name}: module {module!r} differs from catalog {EXPECTED_MODULES[name]!r}')
            host = inside(rootfs, module)
            row['module_real_path'] = guest_path(rootfs, host)
            if host.is_file():
                row['module_build_id'] = build_id(host)
                row['module_sha256'] = sha256(host)
                row['module_bytes'] = host.stat().st_size
            row['package'] = owners.get(row['module_real_path'])
            if row.get('module_build_id') != EXPECTED_BUILD_IDS[name]:
                errors.append(f'{path.name}: module build-id {row.get("module_build_id")} differs from catalog {EXPECTED_BUILD_IDS[name]}')
            if row.get('package') != EXPECTED_PACKAGES[name]:
                errors.append(f'{path.name}: package {row.get("package")} differs from catalog {EXPECTED_PACKAGES[name]}')
        else:
            errors.append(f'{path.name}: no module in the header')
        rows.append(row)
    archive_info = None
    if archive != '-':
        if not os.path.isfile(archive):
            errors.append(f'archive missing: {archive}')
        else:
            archive_info = {'path': os.path.basename(archive), 'bytes': os.path.getsize(archive),
                            'sha256': sha256(archive)}
    doc = {'recorder_abi': f'{abi:08x}', 'expected': list(EXPECTED), 'images': rows}
    if archive_info:
        doc['archive'] = archive_info
    for kv in extra:
        k, _, v = kv.partition('=')
        doc[k] = v
    Path(out).write_text(json.dumps(doc, indent=2, sort_keys=True) + '\n')
    for e in errors:
        print('FAIL', e)
    if errors:
        return 1
    print(f'PASS manifest {out}: {len(rows)} images, abi {abi:08x}')
    return 0


def main(argv):
    if len(argv) == 3 and argv[1] == 'core':
        return cmd_core(argv[2])
    if len(argv) == 3 and argv[1] == 'verify':
        return cmd_verify(argv[2])
    if len(argv) >= 7 and argv[1] == 'manifest':
        return cmd_manifest(*argv[2:])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv))
