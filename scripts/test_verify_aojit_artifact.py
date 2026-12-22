#!/usr/bin/env python3
"""Offline tests for strict AOJIT artifact consumption (no API/network)."""
import hashlib
import json
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import aojit_ci
import test_aojit_ci as fixture
import verify_aojit_artifact as consumer


class ArtifactPayload(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.ish = consumer.EXPECTED_ISH_COMMIT
        self.archive = self.root / 'libish_aot.a'
        self.archive.write_bytes(b'archive-bytes')
        (self.root / 'logs').mkdir()
        rows = []
        for name in aojit_ci.EXPECTED:
            rows.append({'name': name, 'module': aojit_ci.EXPECTED_MODULES[name],
                         'module_build_id': aojit_ci.EXPECTED_BUILD_IDS[name],
                         'package': aojit_ci.EXPECTED_PACKAGES[name],
                         'image_has_recorder_abi': True,
                         'image': 'aot_' + name + '.S', 'image_sha256': 'a' * 64})
        doc = {'ish_commit': self.ish, 'expected': list(aojit_ci.EXPECTED),
               'recorder_abi': '1f3bb5a0', 'images': rows,
               'archive': {'path': 'libish_aot.a', 'bytes': self.archive.stat().st_size,
                           'sha256': consumer.sha(self.archive)}}
        self.manifest = self.root / 'logs/aojit-manifest.json'
        self.manifest.write_text(json.dumps(doc))
        self.write_sums()

    def tearDown(self):
        self.tmp.cleanup()

    def write_sums(self):
        paths = [self.archive, self.manifest]
        lines = [f'{consumer.sha(p)}  ./{p.relative_to(self.root).as_posix()}' for p in paths]
        (self.root / 'SHA256SUMS').write_text('\n'.join(lines) + '\n')

    def invoke(self, ish=None):
        members = [f'aot_{name}.o' for name in aojit_ci.EXPECTED]
        nm = ''.join(f'0000000000000000 D _ish_aot_module_{name}\n' for name in aojit_ci.EXPECTED)

        def check_output(args, **kwargs):
            if args[:2] == ['ar', '-t']:
                return ('\n'.join(members) + '\n').encode() if kwargs.get('text') is False else '\n'.join(members) + '\n'
            if args[:2] == ['nm', '-g']:
                return nm.encode() if kwargs.get('text') is False else nm
            if args[0] == 'otool':
                text = 'cmd LC_BUILD_VERSION\n platform 2\n minos 15.5\n sdk 26.0\n'
                return text.encode() if kwargs.get('text') is False else text
            raise AssertionError(args)

        def check_call(args, cwd=None, **kwargs):
            if args[:2] == ['ar', '-x']:
                (Path(cwd) / 'aot_pyselect.o').write_bytes(b'object')
                return 0
            raise AssertionError(args)

        with patch.object(consumer.subprocess, 'check_output', side_effect=check_output), \
             patch.object(consumer.subprocess, 'check_call', side_effect=check_call):
            return consumer.verify_payload(self.root, ish or self.ish)

    def test_exact_payload_passes(self):
        result = self.invoke()
        self.assertEqual(result['catalog_images'], 25)
        self.assertEqual(result['minimum_os'], '15.5')
        self.assertEqual(result['ish_commit'], self.ish)

    def test_wrong_current_engine_is_rejected(self):
        with self.assertRaisesRegex(ValueError, 'approved AOJIT engine'):
            self.invoke('1' * 40)

    def test_archive_manifest_hash_mismatch_is_rejected(self):
        doc = json.loads(self.manifest.read_text())
        doc['archive']['sha256'] = '0' * 64
        self.manifest.write_text(json.dumps(doc))
        self.write_sums()
        with self.assertRaisesRegex(ValueError, 'archive differs'):
            self.invoke()

    def test_missing_checksum_is_rejected(self):
        (self.root / 'SHA256SUMS').write_text('0' * 64 + '  ./libish_aot.a\n')
        with self.assertRaisesRegex(ValueError, 'checksum mismatch'):
            self.invoke()

    def test_archive_wrong_platform_is_rejected(self):
        original = consumer.subprocess.check_output

        def bad_platform(args, **kwargs):
            if args[0] == 'otool':
                return 'cmd LC_BUILD_VERSION\n platform 7\n minos 18.0\n'
            if args[:2] == ['ar', '-t']:
                return '\n'.join(f'aot_{name}.o' for name in aojit_ci.EXPECTED) + '\n'
            if args[:2] == ['nm', '-g']:
                return ''.join(f'0000000000000000 D _ish_aot_module_{n}\n' for n in aojit_ci.EXPECTED)
            return original(args, **kwargs)

        def check_call(args, cwd=None, **kwargs):
            (Path(cwd) / 'aot_pyselect.o').write_bytes(b'object')
            return 0

        with patch.object(consumer.subprocess, 'check_output', side_effect=bad_platform), \
             patch.object(consumer.subprocess, 'check_call', side_effect=check_call):
            with self.assertRaisesRegex(ValueError, 'platform iOS'):
                consumer.verify_payload(self.root, self.ish)

    def test_zip_slip_is_rejected(self):
        zpath = self.root / 'bad.zip'
        with zipfile.ZipFile(zpath, 'w') as zf:
            zf.writestr('../escape', 'x')
        with zipfile.ZipFile(zpath) as zf:
            with self.assertRaisesRegex(ValueError, 'unsafe artifact member path'):
                consumer.safe_extract(zf, self.root / 'extract')


if __name__ == '__main__':
    unittest.main(verbosity=1)
