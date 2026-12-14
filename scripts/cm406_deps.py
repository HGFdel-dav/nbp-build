#!/usr/bin/env python3
"""Local cache for the 406 five-command native recipe; never runs that recipe.

Run at a clean pinned checkout, with an exclusive workspace and a private HOME.
The parent pins Go, Xcode, SDK, and CM406_NATIVE_TOOLS_ID (immutable image/brew
lock identity, NOT a job ID) before restore *and* store. Only install miss-only
tools according to that lock. Call store only after all five scripts succeeded.
The payload is ZIP_STORED, with a keyed inventory and numbered data streams;
no archive member is ever extracted by name. No remote/cache-root CLI options.
"""
import argparse
import contextlib
import gzip
from xml.parsers.expat import ExpatError
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile
import unicodedata
import zipfile
import zlib

SCRIPTS = ('build_lame.sh', 'build_ffmpeg.sh', 'build_ish.sh',
           'prepare_alpine_rootfs.sh', 'build_rclone_ios.sh')
FIXED_SDK = '4a48e5409f8ea6ac422c44d91b86fa0f8ae010ff:iPhoneOS15.5.sdk'
LIBS = ('avcodec', 'avformat', 'avutil', 'avfilter', 'swresample', 'swscale')
ARCHIVES = ('libish.a', 'libish_emu.a', 'libfakefs.a')
SLICES = ('ios-arm64', 'ios-arm64-simulator')
ROOTS = ('frameworks', 'libs', 'include', 'alpine-rootfs.tar.gz', 'resources')
XC = 'frameworks/Rclone.xcframework'
ALP = 'resources/alpine-rootfs'
PATCH = 'resources/RootfsPatch.bundle'
VDSO = 'resources/libvdso.so.elf'  # explicitly optional in build_ish.sh
FW = tuple('frameworks/' + n + '.framework' for n in ('FFmpeg', *('lib' + s for s in LIBS)))
ANCHORS = (*FW, XC, *('libs/' + n for n in ARCHIVES), 'include/ish', ALP,
           ALP + '.zip', PATCH, VDSO, 'alpine-rootfs.tar.gz')
ENV_KEYS = '''CM406_NATIVE_TOOLS_ID DEVELOPER_DIR TOOLCHAINS SDKROOT ARCHS
IOS_DEPLOYMENT_TARGET IPHONEOS_DEPLOYMENT_TARGET MACOSX_DEPLOYMENT_TARGET
CODE_SIGN_IDENTITY EXPANDED_CODE_SIGN_IDENTITY CODE_SIGNING_ALLOWED CODE_SIGNING_REQUIRED
DEVELOPMENT_TEAM CC CXX CFLAGS CPPFLAGS LDFLAGS CGO_CFLAGS CGO_CPPFLAGS CGO_LDFLAGS
GOFLAGS GOEXPERIMENT GOARM64 GOTOOLCHAIN MINIS_ISH_ACCELERATION'''.split()
CHUNK = 1024 * 1024


class Invalid(ValueError):
    """Incomplete/incompatible outputs, corrupt cache, or checkout collision."""


def need(ok, why):
    if not ok:
        raise Invalid(why)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def encode(obj):
    return json.dumps(obj, separators=(',', ':'), sort_keys=True).encode('ascii')


def pump(src, dst=None):
    h = hashlib.sha256()
    while True:
        b = src.read(CHUNK)
        if not b:
            return h.hexdigest()
        h.update(b)
        if dst is not None:
            dst.write(b)


def command(repo, *args):
    # Explicit child environment. In particular, no auth helpers, lazy fetching,
    # Go toolchain downloads or inherited CI credentials; no stderr echoing.
    env = {k: os.environ[k] for k in ('PATH', 'HOME', 'DEVELOPER_DIR', 'TOOLCHAINS', 'SDKROOT')
           if k in os.environ}
    env.update(LC_ALL='C', GIT_ALLOW_PROTOCOL='', GIT_TERMINAL_PROMPT='0',
               GIT_OPTIONAL_LOCKS='0', GIT_NO_LAZY_FETCH='1', GIT_CONFIG_NOSYSTEM='1',
               GIT_CONFIG_GLOBAL='/nonexistent/cm406-gitconfig', GIT_NO_REPLACE_OBJECTS='1',
               GOTOOLCHAIN='local', GOENV='off', GOWORK='off', GOPROXY='off', GOTELEMETRY='off')
    p = subprocess.run(args, cwd=repo, env=env, input=b'',
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60)
    if p.returncode:
        raise RuntimeError('local probe failed: ' + args[0] + ' ' + args[1])
    return p.stdout


def tree(repo, ref, *paths):
    out = command(repo, 'git', 'ls-tree', '-z', ref, '--', *paths)
    result = {}
    for line in out.split(b'\0')[:-1]:
        info, path = line.split(b'\t', 1)
        result[os.fsdecode(path)] = info.decode('ascii')  # mode, type, actual OID
    return result


def git_inputs(repo):
    if Path(os.fsdecode(command(repo, 'git', 'rev-parse', '--show-toplevel').rstrip(b'\n'))) != repo:
        raise RuntimeError('cwd must be the repository root')
    deps = tree(repo, 'HEAD:deps')  # one level only, no walk of unrelated trees
    inputs = {n: v for n, v in deps.items() if n in ROOTS or n in SCRIPTS or
              n in ('ffmpeg-patch', 'lame-3.100', 'rclone-mobile', 'ffmpeg-6.1.2', 'talloc',
                    'acceleration-lock.json', 'patches') or
              (n.startswith('build') and n.endswith('.sh')) or v.startswith('160000 ')}
    mods = tree(repo, 'HEAD', '.gitmodules')
    for n, typ in [*((n, 'blob') for n in SCRIPTS), ('ffmpeg-patch', 'tree'),
                   ('lame-3.100', 'tree'), ('rclone-mobile', 'tree'), ('ish', 'commit'),
                   ('proot', 'commit'), ('.gitmodules', 'blob')]:
        if (' ' + typ + ' ') not in (mods if n == '.gitmodules' else inputs).get(n, ''):
            raise RuntimeError('missing committed native input: ' + n)
    workflow = command(repo, 'git', 'cat-file', 'blob', 'HEAD:.github/workflows/openminis-app.yml')
    step = re.findall(rb'(?m)^( +)- name: Build native libraries[ \t]*\r?$', workflow)
    if len(step) != 1:
        raise RuntimeError('missing or ambiguous native recipe')
    indent = step[0]
    block = workflow.split(indent + b'- name: Build native libraries', 1)[1]
    block = re.split(rb'\n {0,' + str(len(indent)).encode() + rb'}\S', block, 1)[0]
    return [mods, inputs, sha(block)]


def tool_inputs(repo):
    if not os.environ.get('CM406_NATIVE_TOOLS_ID', '').strip():
        raise RuntimeError('CM406_NATIVE_TOOLS_ID must identify the pinned native tool set')
    cmds = [('/usr/bin/xcodebuild', '-version'), ('/usr/bin/xcrun', '--version'), ('go', 'version')]
    for sdk in ('iphoneos', 'iphonesimulator'):
        for flags in [('--show-sdk-version',), ('--show-sdk-build-version',), ('clang', '--version')]:
            cmds.append(('/usr/bin/xcrun', '--sdk', sdk, *flags))
    versions = []
    for cmd in cmds:
        out = command(repo, *cmd).strip()
        if not out or (cmd[-2:] == ('clang', '--version') and b'Apple clang' not in out):
            raise RuntimeError('missing selected Apple/Go tool version')
        versions.append(sha(out))
    fixed = os.environ.get('MINIS_IOS_SDK')
    settings = None
    if fixed:
        data = (Path(fixed) / 'SDKSettings.plist').read_bytes()
        if plistlib.loads(data).get('Version') != '15.5':
            raise RuntimeError('MINIS_IOS_SDK is not 15.5')
        settings = sha(data)  # never use the per-job absolute staging path
    return [platform.system(), platform.release(), platform.machine(), versions, settings,
            {k: os.environ.get(k) for k in ENV_KEYS}]


def verify_ish_source(repo, entries):
    # A successful cold build has the pinned iSH checkout. Compare the copied
    # bundle and header inventory to that tree; do not cache arbitrary overlay
    # files dropped into RootfsPatch.bundle. No submodule checkout on hits.
    sub = repo / 'deps/ish'
    if not mode_at(sub / '.git'):
        raise RuntimeError('store requires the initialized iSH source')
    root = 'app/RootfsPatch.bundle/'
    dirs = ('emu', 'kernel', 'fs', 'fs/proc', 'util', 'platform', 'asbestos',
            'asbestos/guest-arm64/gadgets-aarch64', 'emu/arch/arm64', 'kernel/arch/arm64')
    raw = command(sub, 'git', 'ls-tree', '-rz', '--name-only', 'HEAD', '--', root[:-1], *dirs)
    paths = [os.fsdecode(p) for p in raw.split(b'\0')[:-1]]
    expected = {PATCH + '/' + p[len(root):] for p in paths if p.startswith(root)}
    need(expected and expected == {p for p, v in entries.items() if p.startswith(PATCH + '/') and v[0] != 'd'},
         'patch bundle differs from source inventory')
    for p in paths:
        if p.endswith('.h') and p.rpartition('/')[0] in dirs:
            need('include/ish/' + p in entries, 'incomplete exported iSH headers')


# Do not walk deps, the checkout, HOME, or even unrelated siblings in the five roots.
def safe_name(p):
    for s in p.split('/'):
        n = s.casefold()
        need(n not in ('', '.', '..', '.git', '.svn', '.ssh', '.aws', '.gnupg',
                       '.netrc', '.npmrc', '.git-credentials', 'credentials', 'rclone.conf')
             and not n.startswith(('.env', 'id_rsa', 'id_ed25519', 'authkey_'))
             and not n.endswith(('.ipa', '.app', '.p8', '.p12', '.pfx', '.keychain',
                                 '.keychain-db', '.mobileprovision', '.key'))
             and '\\' not in n and ':' not in n and all(ord(c) >= 32 for c in n),
             'unsafe artifact name')


def allowed(p, kind):
    if p in ANCHORS or p in ROOTS:
        return True
    if p.startswith((ALP + '/', PATCH + '/')):
        return True
    if p.startswith('include/ish/'):
        return kind == 'd' or p.endswith('.h')
    base, _, r = p.partition('/')
    if base != 'frameworks':
        return False
    name, _, r = r.partition('/')
    if 'frameworks/' + name in FW:
        return (r in (name[:-10], 'Info.plist', '_CodeSignature', '_CodeSignature/CodeResources', 'Headers')
                or (r.startswith('Headers/') and (kind == 'd' or r.endswith('.h'))))
    if name == 'Rclone.xcframework':
        return r == 'Info.plist' or any(r == s + suf for s in SLICES for suf in
                                        ('', '/Headers', '/Headers/librclone.h', '/librclone.a'))
    return False


def mode_at(p):
    try:
        return p.lstat().st_mode
    except FileNotFoundError:
        return 0


def inventory(deps):
    entries = {}

    def visit(p):
        path = deps / p
        m = mode_at(path)
        if not m:
            return
        k = 'd' if stat.S_ISDIR(m) else 'f' if stat.S_ISREG(m) else 'l' if stat.S_ISLNK(m) else '?'
        if not allowed(p, k):
            return
        safe_name(p)
        need(k != '?' and not m & 0o6000, 'special file in artifact')
        entries[p] = [k, stat.S_IMODE(m), os.readlink(path) if k == 'l' else '']
        if p in ROOTS and p != 'alpine-rootfs.tar.gz':
            need(k == 'd', 'redirected output root')
            for a in ANCHORS:
                if a.startswith(p + '/'):
                    visit(a)
        elif k == 'd':
            for child in sorted(os.listdir(path)):
                visit(p + '/' + child)

    for p in ROOTS:
        visit(p)
    return entries


def check_layout(entries):
    seen = set()
    for p, (k, m, v) in entries.items():
        safe_name(p)
        need(k in ('d', 'f', 'l') and allowed(p, k) and type(m) is int and 0 <= m <= 0o1777,
             'invalid entry')
        norm = unicodedata.normalize('NFD', p).casefold()
        parent = p.rpartition('/')[0]
        need(norm not in seen and (not parent or entries.get(parent, [''])[0] == 'd'),
             'ambiguous path or non-directory parent')
        seen.add(norm)
        if k == 'l':
            # Resolve component by component *in the manifest*. Never call realpath
            # on a link supplied by a cache, even if it eventually points back in.
            parts = p.split('/')[:-1]
            todo = [p.split('/')[-1]]
            hops = 0
            while todo:
                s = todo.pop()
                if s == '..':
                    need(parts, 'escaping link')
                    parts.pop()
                elif s != '.':
                    parts.append(s)
                    row = entries.get('/'.join(parts))
                    need(row is not None, 'dangling link')
                    if row[0] == 'l':
                        target = row[2]
                        hops += 1
                        need(hops <= 40 and isinstance(target, str) and target and
                             not target.startswith('/') and '\\' not in target and
                             '' not in target.split('/'), 'invalid link')
                        parts.pop()
                        todo.extend(reversed(target.split('/')))
                    elif todo:
                        need(row[0] == 'd', 'link through non-directory')
            need(parts, 'link to container')


def tracked_outputs(repo):
    raw = command(repo, 'git', 'ls-tree', '-rz', '--name-only', 'HEAD:deps', '--', *ROOTS)
    return set(map(os.fsdecode, raw.split(b'\0')[:-1]))


def pack(path, deps, key, tracked):
    e = inventory(deps)
    check_layout(e)
    verify_ish_source(deps.parent, e)
    with zipfile.ZipFile(path, 'w', compression=zipfile.ZIP_STORED) as z:
        for i, (p, row) in enumerate(sorted(e.items())):
            if row[0] == 'f':
                with (deps / p).open('rb') as src:
                    if p in tracked:  # reference, not a copy of a checkout file
                        row[2] = pump(src)
                    else:
                        with z.open(str(i), 'w', force_zip64=True) as dst:
                            row[2] = pump(src, dst)
        manifest = encode([key, e])
        z.writestr('manifest', manifest)
        z.comment = sha(manifest).encode()


def plain_parents(base, p):
    for parent in reversed(Path(p).parents):
        if not stat.S_ISDIR(mode_at(base / parent)):
            return False
    return True


def unpack(path, stage, deps, key, tracked):
    with zipfile.ZipFile(path) as z:
        infos = z.infolist()
        need(len(infos) <= 100000 and all(i.compress_type == zipfile.ZIP_STORED and
             not i.flag_bits & 1 for i in infos) and sum(i.file_size for i in infos) <= 8 << 30,
             'unexpected cache format')
        names = {i.filename for i in infos}
        need(len(infos) == len(names) and 'manifest' in names and
             z.getinfo('manifest').file_size <= 16 << 20, 'invalid manifest')
        raw = z.read('manifest')
        need(sha(raw).encode() == z.comment, 'manifest checksum')
        k, e = json.loads(raw)
        need(k == key and isinstance(e, dict) and raw == encode([k, e]), 'cache key/format mismatch')
        check_layout(e)
        expected = {'manifest'}
        for i, (p, (kind, mode, v)) in enumerate(sorted(e.items())):
            dst = stage / p
            if kind == 'd':
                need(v == '', 'invalid directory')
                dst.mkdir()
            elif kind == 'l':
                dst.symlink_to(v)
            else:
                if p in tracked:
                    need(plain_parents(deps, p) and stat.S_ISREG(mode_at(deps / p)),
                         'missing original checkout file')
                    src = (deps / p).open('rb')
                else:
                    expected.add(str(i))
                    need(str(i) in names, 'missing payload')
                    src = z.open(str(i))
                with src, dst.open('xb') as out:
                    need(pump(src, out) == v, 'artifact digest mismatch')
                dst.chmod(mode)
        need(expected == names, 'unlisted cache payload')
        for p, (kind, mode, _) in sorted(e.items(), reverse=True):
            if kind == 'd':
                (stage / p).chmod(mode)
    return e


def archive(p):
    # A thin archive depends on the discarded build directory: never reusable.
    end = p.stat().st_size
    with p.open('rb') as f:
        need(f.read(8) == b'!<arch>\n' and end > 68, 'not a static archive')
        while f.tell() < end:
            h = f.read(60)
            need(len(h) == 60 and h[-2:] == b'`\n' and h[48:58].strip().isdigit(), 'bad ar member')
            size = int(h[48:58])
            f.seek(size + size % 2, 1)
        need(f.tell() == end, 'truncated ar member')


def artifacts(d, entries):
    def file(p):
        f = d / p
        need(f.is_file() and f.stat().st_size, 'missing/empty ' + p)
        return f

    def plist(p):
        f = file(p)
        need(f.stat().st_size < 1 << 20, 'oversized plist')
        with f.open('rb') as s:
            obj = plistlib.load(s)
        need(isinstance(obj, dict), 'invalid plist')
        return obj

    for fw in FW:
        n = fw.split('/')[-1][:-10]
        need(plist(fw + '/Info.plist').get('CFBundleExecutable') == n, 'framework executable')
        with file(fw + '/' + n).open('rb') as f:
            h = f.read(32)
            need(len(h) == 32 and h[:8] == b'\xcf\xfa\xed\xfe\x0c\x00\x00\x01' and
                 int.from_bytes(h[12:16], 'little') == 6 and
                 0 < int.from_bytes(h[20:24], 'little') <= os.fstat(f.fileno()).st_size - 32,
                 'not an arm64 Mach-O dylib')
        file(fw + '/Headers/' + (n if n == 'FFmpeg' else n[3:]) + '.h')
        file(fw + '/_CodeSignature/CodeResources')
        if n != 'FFmpeg':
            file(FW[0] + '/Headers/' + n + '/' + n[3:] + '.h')
    for n in ARCHIVES:
        archive(file('libs/' + n))
    for n in ('ish.h', 'debug.h', 'misc.h', 'xX_main_Xx.h', 'kernel/init.h', 'fs/fd.h',
              'emu/cpu.h', 'platform/platform.h'):
        file('include/ish/' + n)
    slices = plist(XC + '/Info.plist').get('AvailableLibraries')
    need(isinstance(slices, list) and len(slices) == 2, 'xcframework slices')
    for s in SLICES:
        need(any(isinstance(row, dict) and row.get('LibraryIdentifier') == s and
                 row.get('LibraryPath') == 'librclone.a' and row.get('HeadersPath') == 'Headers' and
                 row.get('SupportedArchitectures') == ['arm64'] and row.get('SupportedPlatform') == 'ios' and
                 row.get('SupportedPlatformVariant') == ('simulator' if s.endswith('simulator') else None)
                 for row in slices), 'rclone slice metadata')
        archive(file(XC + '/' + s + '/librclone.a'))
        file(XC + '/' + s + '/Headers/librclone.h')
    need(any(p.startswith(PATCH + '/') and row[0] == 'f' and (d / p).stat().st_size
             for p, row in entries.items()), 'empty RootfsPatch.bundle')
    if VDSO in entries:
        with file(VDSO).open('rb') as f:
            need(f.read(4) == b'\x7fELF', 'invalid VDSO')
    dbfile = file(ALP + '/meta.db')
    with contextlib.closing(sqlite3.connect(dbfile.as_uri() + '?mode=ro&immutable=1', uri=True)) as db:
        db.execute('PRAGMA trusted_schema=OFF')
        need(db.execute('PRAGMA quick_check(1)').fetchone() == ('ok',) and
             db.execute("SELECT 1 FROM sqlite_master WHERE type='table' LIMIT 1").fetchone(), 'invalid fakefs database')
    for n in ('data/bin/busybox', 'data/etc/profile', 'data/etc/alpine-release'):
        file(ALP + '/' + n)
    # The recipe creates a fakefs tree AND a zip; the pbxproj consumes the zip.
    with zipfile.ZipFile(file(ALP + '.zip')) as z:
        seen = set()
        need(sum(i.file_size for i in z.infolist()) <= 1 << 30, 'oversized rootfs zip')
        for i in z.infolist():
            n = 'resources/' + i.filename.rstrip('/')
            safe_name(n)
            need((n == ALP or n.startswith(ALP + '/')) and n not in seen, 'unexpected rootfs member')
            seen.add(n)
            f = d / n
            if i.is_dir():
                need(f.is_dir(), 'rootfs directory mismatch')
                continue
            need(f.is_file() or f.is_symlink(), 'rootfs file missing')
            with z.open(i) as src:
                if stat.S_ISLNK(i.external_attr >> 16):
                    need(i.file_size <= 4096 and f.is_symlink() and src.read() == os.fsencode(os.readlink(f)),
                         'rootfs link mismatch')
                else:
                    with f.open('rb') as orig:
                        need(pump(src) == pump(orig), 'rootfs zip/tree mismatch')
        need(all(p in seen for p, row in entries.items() if p.startswith(ALP + '/') and
                 row[0] != 'd' and not p.endswith(('.db-shm', '.db-wal'))), 'partial rootfs zip')
    # Legacy fifth path: not emitted by this recipe. If present it must be a
    # genuine Alpine archive, not a made-up marker file. Never extract it.
    if 'alpine-rootfs.tar.gz' in entries:
        import gzip
        alpine = False
        with gzip.open(file('alpine-rootfs.tar.gz')) as g, tarfile.open(fileobj=g, mode='r|') as t:
            for member in t:
                n = member.name.removeprefix('./').rstrip('/')
                if n not in ('', '.'):
                    safe_name(n)
                    alpine |= n.endswith('etc/alpine-release') and member.isfile() and member.size > 0
            while g.read(CHUNK):  # also check gzip trailer
                pass
        need(alpine, 'not an Alpine tarball')


def install(stage, deps, entries):
    # Plan the entire merge before the first rename. No rm -rf of checkout
    # outputs. Rename only previously absent nodes, on the same filesystem.
    need(inventory(deps).keys() <= entries.keys(), 'stale checkout outputs')
    moves = []

    def visit(p):
        dst = deps / p
        m = mode_at(dst)
        if not m:
            moves.append(p)
            return
        k, mode, v = entries[p]
        if k == 'd':
            need(stat.S_ISDIR(m), 'directory collision')
            for child in sorted(os.listdir(stage / p)):
                visit(p + '/' + child)
        elif k == 'l':
            need(stat.S_ISLNK(m) and os.readlink(dst) == v, 'link collision')
        else:
            need(stat.S_ISREG(m) and stat.S_IMODE(m) == mode, 'file mode collision')
            with dst.open('rb') as s:
                need(pump(s) == v, 'file collision')

    for root in ROOTS:
        if root in entries:
            visit(root)
    done = []
    try:
        for p in moves:
            os.rename(stage / p, deps / p)
            done.append(p)
    except BaseException:
        for p in reversed(done):
            os.rename(deps / p, stage / p)
        raise


def clean_inputs(repo, inputs):
    paths = ['.gitmodules', *['deps/' + p for p in inputs if p not in ROOTS]]
    dirty = command(repo, 'git', '-c', 'core.fsmonitor=false', 'diff', '--name-only', '-z',
                    '--no-ext-diff', '--no-textconv', '--ignore-submodules=untracked', 'HEAD', '--', *paths)
    extra = command(repo, 'git', 'ls-files', '--others', '-z', '--', 'deps/ffmpeg-patch', 'deps/rclone-mobile')
    need(not dirty and not extra, 'uncommitted native inputs')


def cache_dir(repo, create):
    base = Path.home().resolve(strict=True)
    for n in ('Library', 'Caches', 'OpenMinisCI', 'native-v1'):
        base /= n
        if create:
            base.mkdir(mode=0o700, exist_ok=True)
        m = mode_at(base)
        if m and not stat.S_ISDIR(m):
            raise RuntimeError('unsafe cache directory')
    if base.is_relative_to(repo) or repo.is_relative_to(base):
        raise RuntimeError('cache overlaps checkout')
    return base


def run(action, repo):
    inputs = git_inputs(repo)
    clean_inputs(repo, inputs[1])
    key = sha(encode(['cm406-native-v1', sha(Path(__file__).read_bytes()), SCRIPTS,
                      FIXED_SDK, SLICES, inputs, tool_inputs(repo)]))
    deps = repo / 'deps'
    if not stat.S_ISDIR(mode_at(deps)):
        raise RuntimeError('missing or redirected deps directory')
    store = action == 'store'
    base = cache_dir(repo, store)
    target = base / (key + '.zip')
    if not store:
        need(stat.S_ISREG(mode_at(target)), 'no cache for these inputs')
    tracked = tracked_outputs(repo)
    with contextlib.ExitStack() as stack:
        path = target
        if store:
            tmp = stack.enter_context(tempfile.NamedTemporaryFile(dir=base, prefix='.pending-', delete=False))
            path = Path(tmp.name)
            tmp.close()
            stack.callback(path.unlink, missing_ok=True)
            pack(path, deps, key, tracked)
        stage = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=deps, prefix='.cm406-')))
        # Validate bytes read back from the *closed* cache, never just its source.
        try:
            e = unpack(path, stage, deps, key, tracked)
            artifacts(stage, e)
        except (ValueError, TypeError, KeyError, EOFError, IndexError, RecursionError,
                NotImplementedError, gzip.BadGzipFile, zipfile.BadZipFile, tarfile.TarError,
                plistlib.InvalidFileException, ExpatError, sqlite3.DatabaseError, zlib.error) as exc:
            raise Invalid('cache readback rejected') from exc
        if store:
            os.replace(path, target)
        else:
            install(stage, deps, e)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('action', choices=('restore', 'store'))
    action = ap.parse_args(argv).action
    try:
        run(action, Path.cwd())
    except Invalid as exc:
        if action == 'restore':
            print('MISS')
            return 3
        print('native cache: refused incomplete/invalid store (' + type(exc).__name__ + ')', file=sys.stderr)
        return 1
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        print('native cache: local operation failed (' + type(exc).__name__ + ')', file=sys.stderr)
        return 1
    print('STORED' if action == 'store' else 'HIT')
    return 0


if __name__ == '__main__':
    sys.exit(main())
