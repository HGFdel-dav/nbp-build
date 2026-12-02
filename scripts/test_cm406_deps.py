#!/usr/bin/env python3
"""Offline fixtures. Real git/ZIP/files; mock only unavailable Mac/Go version probes."""
import contextlib
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import sqlite3
import stat
import subprocess
import sys
import tarfile
import tempfile
import unittest
from unittest import mock
import zipfile

sys.dont_write_bytecode = True
import cm406_deps as cm


def put(p, data=b'fixture\n'):
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_bytes(data)
    return p


def ar():
    return (b'!<arch>\nobj.o/          ' + b'0           0     0     100644  ' + b'4         `\n' + b'obj!')


def outputs(d):
    macho = bytes.fromhex('cffaedfe 0c000001 00000000 06000000 01000000 08000000 00000000 00000000 00000000 08000000')
    for n in ('FFmpeg', 'libavcodec', 'libavfilter', 'libavformat', 'libavutil', 'libswresample', 'libswscale'):
        fw = d / 'frameworks' / (n + '.framework')
        put(fw / 'Info.plist', plistlib.dumps({'CFBundleExecutable': n}))
        put(fw / n, macho).chmod(0o751)
        put(fw / '_CodeSignature/CodeResources')
        h = n.removeprefix('lib') + '.h'
        put(fw / 'Headers' / h)
        if n != 'FFmpeg':
            put(d / 'frameworks/FFmpeg.framework/Headers' / n / h)
    for n in ('libish.a', 'libish_emu.a', 'libfakefs.a'):
        put(d / 'libs' / n, ar())
    for n in ('debug.h', 'ish.h', 'xX_main_Xx.h', 'misc.h', 'kernel/init.h', 'fs/fd.h', 'emu/cpu.h', 'platform/platform.h'):
        put(d / 'include/ish' / n)
    (d / 'include/ish/kernel/debug.h').symlink_to('../debug.h')
    xc = d / 'frameworks/Rclone.xcframework'
    rows = []
    for s in ('ios-arm64', 'ios-arm64-simulator'):
        r = dict(LibraryIdentifier=s, LibraryPath='librclone.a', HeadersPath='Headers',
                 SupportedArchitectures=['arm64'], SupportedPlatform='ios')
        if s.endswith('simulator'):
            r['SupportedPlatformVariant'] = 'simulator'
        rows.append(r)
        put(xc / s / 'librclone.a', ar())
        put(xc / s / 'Headers/librclone.h')
    put(xc / 'Info.plist', plistlib.dumps(dict(AvailableLibraries=rows)))
    put(d / 'resources/RootfsPatch.bundle/etc/profile')
    a = d / 'resources/alpine-rootfs'
    a.mkdir(parents=True)
    with contextlib.closing(sqlite3.connect(a / 'meta.db')) as db:
        db.execute('CREATE TABLE paths(inode INTEGER, path TEXT)')
    for n in ('data/bin/busybox', 'data/etc/profile', 'data/etc/alpine-release'):
        put(a / n)
    with zipfile.ZipFile(a.with_suffix('.zip'), 'w', zipfile.ZIP_DEFLATED) as z:
        for p in sorted(a.rglob('*')):
            z.write(p, p.relative_to(a.parent))


class CacheTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name).resolve()
        self.home = self.tmp / 'home'
        self.home.mkdir()
        self.repo = self.tmp / 'repo'
        self.repo.mkdir()
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.repo)
        env = mock.patch.object(os, 'environ', {'HOME': str(self.home), 'PATH': os.defpath,
                               'CM406_NATIVE_TOOLS_ID': 'image-and-brew-lock-A',
                               'GOTOOLCHAIN': 'local', 'GOENV': 'off', 'GOWORK': 'off'})
        env.start()
        self.addCleanup(env.stop)
        self.d = self.repo / 'deps'
        put(self.repo / '.github/workflows/openminis-app.yml',
            b'      - name: Build native libraries\n        run: |\n          bash deps/build_ish.sh\n')
        self.git('init', '-q', '--template=')
        for p in ('build_lame.sh', 'build_ffmpeg.sh', 'build_ish.sh', 'prepare_alpine_rootfs.sh',
                  'build_rclone_ios.sh', 'ffmpeg-patch/p.patch', 'lame-3.100/configure',
                  'rclone-mobile/go.mod', 'rclone-mobile/backends/backends.go'):
            put(self.d / p)
        put(self.repo / '.gitmodules', b''.join(f'[submodule "{n}"]\n path = deps/{n}\n'.encode()
                                                 for n in ('ish', 'proot')))
        self.keep = put(self.d / 'include/keep.txt', b'checkout-only-marker')
        self.keep.chmod(0o711)
        self.tracked = put(self.d / 'include/ish/stock.h', b'original-header-not-payload')
        self.tracked.chmod(0o740)
        self.git('add', '.')
        for n in ('ish', 'proot'):
            sub = self.d / n
            sub.mkdir()
            oid = 'a' * 40
            if n == 'ish':
                self.git('-C', str(sub), 'init', '-q', '--template=')
                put(sub / 'app/RootfsPatch.bundle/etc/profile')
                put(sub / 'kernel/init.h')
                self.git('-C', str(sub), 'add', '.')
                self.git('-C', str(sub), 'commit', '-qm', 'fixture ish')
                oid = self.git('-C', str(sub), 'rev-parse', 'HEAD').decode().strip()
            self.git('update-index', '--add', '--cacheinfo', f'160000,{oid},deps/{n}')
        self.commit()
        self.probes = {}
        real = cm.command

        def cmd(repo, *args):
            if args[0] == 'git':
                return real(repo, *args)
            self.assertTrue(args[0] in ('/usr/bin/xcrun', '/usr/bin/xcodebuild', 'go'))
            return self.probes.get(args, b'Apple clang version fixture' if 'clang' in args else b'fixture 1')

        m = mock.patch.object(cm, 'command', cmd)
        m.start()
        self.addCleanup(m.stop)
        self.base = self.home / 'Library/Caches/OpenMinisCI/native-v1'

    def git(self, *args):
        return subprocess.check_output(['git', '-c', 'user.name=test', '-c', 'user.email=test@invalid', *args],
                                       env=dict(HOME=str(self.home), PATH=os.defpath, GIT_ALLOW_PROTOCOL='',
                                                GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL='/nonexistent/cm406-gitconfig'))

    def commit(self):
        self.git('commit', '-qm', 'fixture')

    def call(self, action, rc, text=None):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            got = cm.main([action])
        self.assertEqual(got, rc, (out.getvalue(), err.getvalue()))
        if text is not None:
            self.assertEqual(out.getvalue(), text + '\n')
        return out.getvalue() + err.getvalue()

    def store(self):
        outputs(self.d)
        self.call('store', 0, 'STORED')
        return next(self.base.glob('*.zip'))

    def clear_outputs(self):
        for p in cm.ANCHORS:
            if p == 'include/ish':
                for child in (self.d / p).iterdir():
                    if child != self.tracked:
                        if child.is_dir(): shutil.rmtree(child)
                        else: child.unlink()
                continue
            x = self.d / p
            if x.is_dir(): shutil.rmtree(x)
            elif x.exists(): x.unlink()

    def test_cold_warm_cross_commit_no_leak(self):
        self.call('restore', 3, 'MISS')
        self.assertFalse(self.base.exists())
        marker = b'synthetic-not-for-cache'
        for n in ('outside.ipa', 'deps/resources/unrelated.ipa', 'deps/libs/.env', 'deps/build/rclone/notes'):
            put(self.repo / n, marker)
        os.environ['UNRELATED_TEST_CREDENTIAL'] = marker.decode()
        a = self.store()
        raw = a.read_bytes()
        for b in (marker, self.keep.read_bytes(), self.tracked.read_bytes(), os.fsencode(self.repo)):
            self.assertNotIn(b, raw)
        self.clear_outputs()
        put(self.repo / 'App.swift')
        self.git('add', 'App.swift')
        self.commit()
        before = tuple(x.stat().st_ino for x in (self.keep, self.tracked))
        self.call('restore', 0, 'HIT')
        self.assertEqual(before, tuple(x.stat().st_ino for x in (self.keep, self.tracked)))
        for p, m in ((self.keep, 0o711), (self.tracked, 0o740), (self.d / 'frameworks/FFmpeg.framework/FFmpeg', 0o751)):
            self.assertEqual(stat.S_IMODE(p.stat().st_mode), m)
        self.assertEqual(os.readlink(self.d / 'include/ish/kernel/debug.h'), '../debug.h')
        self.call('restore', 0, 'HIT')
        self.assertFalse((self.d / 'alpine-rootfs.tar.gz').exists())

    def test_real_optional_tar_and_vdso(self):
        with tarfile.open(self.d / 'alpine-rootfs.tar.gz', 'w:gz') as t:
            m = tarfile.TarInfo('./etc/alpine-release')
            m.size = 4
            t.addfile(m, io.BytesIO(b'3.21'))
        put(self.d / cm.VDSO, b'\x7fELFfixture')
        self.store()
        self.clear_outputs()
        self.call('restore', 0, 'HIT')
        self.assertTrue((self.d / 'alpine-rootfs.tar.gz').is_file())
        self.assertTrue((self.d / cm.VDSO).is_file())

    def test_fingerprints(self):
        self.store()
        for cmd in [('/usr/bin/xcodebuild', '-version'), ('/usr/bin/xcrun', '--version'), ('go', 'version'),
                    ('/usr/bin/xcrun', '--sdk', 'iphoneos', 'clang', '--version'),
                    ('/usr/bin/xcrun', '--sdk', 'iphonesimulator', '--show-sdk-build-version')]:
            with self.subTest(cmd=cmd), mock.patch.dict(self.probes, {cmd: b'Apple clang version 2'}):
                self.call('restore', 3, 'MISS')
        for k in ('CODE_SIGN_IDENTITY', 'DEVELOPER_DIR', 'IOS_DEPLOYMENT_TARGET', 'ARCHS', 'CM406_NATIVE_TOOLS_ID'):
            with self.subTest(k=k), mock.patch.dict(os.environ, {k: 'other'}):
                self.call('restore', 3, 'MISS')
        with mock.patch.object(cm.platform, 'machine', return_value='other'):
            self.call('restore', 3, 'MISS')
        with mock.patch.object(cm, 'FIXED_SDK', 'another revision'):
            self.call('restore', 3, 'MISS')

    def test_git_object_changes_and_dirty_inputs(self):
        self.store()
        orig = self.git('rev-parse', 'HEAD').decode().strip()
        for n in ('deps/build_ish.sh', 'deps/ffmpeg-patch/p.patch', 'deps/lame-3.100/configure',
                  'deps/rclone-mobile/go.mod', '.gitmodules'):
            with self.subTest(n=n):
                with (self.repo / n).open('ab') as f: f.write(b'# change\n')
                self.call('restore', 3, 'MISS')
                self.git('add', n)
                self.commit()
                self.call('restore', 3, 'MISS')
                self.git('reset', '-q', '--hard', orig)
        put(self.d / 'ffmpeg-patch/extra.patch')
        self.call('restore', 3, 'MISS')
        (self.d / 'ffmpeg-patch/extra.patch').unlink()
        self.git('update-index', '--cacheinfo', '160000,' + 'b' * 40 + ',deps/ish')
        self.commit()
        self.call('restore', 3, 'MISS')

    def test_invalid_store_keeps_good_entry(self):
        good = self.store()
        first = good.read_bytes()
        for n, invalid in [('frameworks/FFmpeg.framework/FFmpeg', b'wrong'), ('libs/libish.a', ar()[:-1]),
                           ('include/ish/emu/cpu.h', b''), (cm.XC + '/ios-arm64-simulator/Headers/librclone.h', b''),
                           (cm.ALP + '.zip', b'junk'), (cm.ALP + '/meta.db', b'broken'),
                           (cm.PATCH + '/etc/profile', b'')]:
            with self.subTest(n=n):
                f = self.d / n
                old = f.read_bytes()
                f.write_bytes(invalid)
                self.call('store', 1)
                f.write_bytes(old)
                self.assertEqual(good.read_bytes(), first)
        self.assertEqual(list(self.base.iterdir()), [good])
        self.assertFalse(list(self.d.glob('.cm406-*')))

    def test_tampered_partial_cache_never_installs(self):
        a = self.store()
        self.clear_outputs()
        original = a.read_bytes()
        a.write_bytes(original[:-12])
        self.call('restore', 3, 'MISS')
        with zipfile.ZipFile(io.BytesIO(original)) as src:
            for variant in ('missing', 'bad-bytes', 'wrong-key', 'link-escape', 'extra'):
                with self.subTest(variant=variant), zipfile.ZipFile(a, 'w') as dst:
                    payload = {k: src.read(k) for k in src.namelist()}
                    key, rows = json.loads(payload['manifest'])
                    i = str(sorted(rows).index('libs/libish.a'))
                    if variant == 'missing': del payload[i]
                    if variant == 'bad-bytes': payload[i] += b'bad'
                    if variant == 'wrong-key': key = '0' * 64
                    if variant == 'link-escape': rows['include/ish/kernel/debug.h'][2] = '../../../../outside'
                    if variant == 'extra': payload['../outside'] = b'junk'
                    payload['manifest'] = cm.encode([key, rows])
                    for k, v in payload.items(): dst.writestr(k, v)
                    dst.comment = cm.sha(payload['manifest']).encode()
                self.call('restore', 3, 'MISS')
                self.assertFalse((self.d / 'libs/libish.a').exists())
                self.assertFalse((self.repo / 'outside').exists())
        self.assertEqual(self.keep.read_bytes(), b'checkout-only-marker')

    def test_links_collisions_and_private_paths(self):
        a = self.store()
        link = self.d / 'include/ish/kernel/debug.h'
        link.unlink()
        link.symlink_to(self.keep)
        self.call('store', 1)
        link.unlink()
        link.symlink_to('debug.h')  # loop
        self.call('store', 1)
        link.unlink()
        private = put(self.d / cm.PATCH / '.ssh/id_rsa', b'synthetic-only')
        self.call('store', 1)
        self.assertNotIn(private.read_bytes(), a.read_bytes())
        self.clear_outputs()
        self.tracked.write_bytes(b'local edit')
        self.call('restore', 3, 'MISS')
        self.assertEqual(self.tracked.read_bytes(), b'local edit')
        self.tracked.write_bytes(b'original-header-not-payload')
        conflict = put(self.d / 'resources/alpine-rootfs.zip', b'checkout original')
        self.call('restore', 3, 'MISS')
        self.assertFalse((self.d / 'libs/libish.a').exists())
        self.assertEqual(conflict.read_bytes(), b'checkout original')
        conflict.unlink()
        (self.d / 'libs').rmdir()
        (self.d / 'libs').symlink_to(self.tmp)
        self.call('restore', 3, 'MISS')
        self.assertFalse((self.tmp / 'libish.a').exists())

    def test_errors_are_not_misses(self):
        with mock.patch.dict(self.probes, {('go', 'version'): b''}): self.call('restore', 1)
        with mock.patch.dict(os.environ, {'CM406_NATIVE_TOOLS_ID': ''}): self.call('restore', 1)
        os.chdir(self.tmp)
        self.call('restore', 1)


if __name__ == '__main__':
    unittest.main()
