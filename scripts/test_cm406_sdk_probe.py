"""Portable tests of the SDK checks; no local iOS compile, no networking."""
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest import mock
import yaml
import cm406_sdk_probe as probe

ROOT = Path(__file__).resolve().parents[1]


class ExternalSDK(unittest.TestCase):
    def setUp(self):
        self.t = tempfile.TemporaryDirectory(); self.addCleanup(self.t.cleanup)
        self.root = Path(self.t.name) / 'external-ios15.5'
        self.root.mkdir()
        self.meta = {'Version': '15.5', 'CanonicalName': 'iphoneos15.5', 'DefaultProperties': {'PLATFORM_NAME': 'iphoneos'}}
        self.write(self.meta)
        self.selected = Path(self.t.name) / 'xcode-iphoneos26.2.sdk'
        self.selected.mkdir()
        (self.selected / 'SDKSettings.plist').write_bytes(plistlib.dumps({'Version':'26.2','CanonicalName':'iphoneos26.2','DefaultProperties':{'PLATFORM_NAME':'iphoneos'}}))
        for obj, key, kw in [(probe.platform, 'system', {'return_value': 'Darwin'}),
                             (probe.subprocess, 'check_output', {'return_value': str(self.selected)+'\n'}),
                             (probe.subprocess, 'run', {})]:
            p = mock.patch.object(obj, key, **kw); setattr(self, key, p.start()); self.addCleanup(p.stop)

    def write(self, meta):
        (self.root / 'SDKSettings.plist').write_bytes(plistlib.dumps(meta))

    def test_real_selected_root_and_header_check_are_both_required(self):
        self.assertEqual(probe.verify(str(self.root)), '15.5')
        self.check_output.assert_called_once_with(['xcrun','--sdk','iphoneos','--show-sdk-path'], text=True)
        argv, opts = self.run.call_args
        self.assertEqual(argv[0], ['xcrun','--sdk','iphoneos','clang','-target','arm64-apple-ios15.5','-isysroot',str(self.root.resolve()),'-x','c','-fsyntax-only','-'])
        self.assertTrue(opts['check']); self.assertEqual(opts['input'], probe.SOURCE)
        for part in ('Availability.h','TargetConditionals.h','__IPHONE_OS_VERSION_MAX_ALLOWED != __IPHONE_15_5','TARGET_OS_SIMULATOR','__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__ != 150500'):
            self.assertIn(part, opts['input'])

    def test_invalid_metadata_cannot_report_a_version(self):
        for patch in ({'Version':'26.2'}, {'CanonicalName':'iphonesimulator15.5'}, {'DefaultProperties':{'PLATFORM_NAME':'macosx'}}, {'DefaultProperties':{}}):
            with self.subTest(patch=patch), self.assertRaises(ValueError):
                self.write(dict(self.meta, **patch)); probe.verify(str(self.root))
        self.run.assert_not_called()

    def test_no_fallback_on_missing_or_mismatched_root(self):
        for selected in ('', '.', '/', str(self.root/'missing')):
            self.check_output.return_value=selected
            with self.subTest(selected=selected), self.assertRaises((OSError, ValueError)): probe.verify(str(self.root))
        self.run.assert_not_called()

    def test_no_fake_host_and_no_relative_or_absent_pin(self):
        for v in ('', None, 'sdk'):
            with self.assertRaises(ValueError): probe.verify(v)
        self.system.return_value = 'Linux'
        with self.assertRaises(ValueError): probe.verify(str(self.root))
        self.check_output.assert_not_called()

    def test_native_diagnostics_propagate_including_interruption(self):
        for code in (1, -15):
            self.run.side_effect=subprocess.CalledProcessError(code,['clang'])
            with self.assertRaises(subprocess.CalledProcessError): probe.verify(str(self.root))
        self.assertEqual(self.run.call_count, 2)


class Gate(unittest.TestCase):
    def test_both_sdk_checks_fail_closed_and_stock_workflow_still_works(self):
        data=yaml.load((ROOT/'.github/workflows/openminis-app.yml').read_text(), Loader=yaml.BaseLoader)
        gate=next(s['run'] for s in data['jobs']['build']['steps'] if s.get('id')=='source_gate')
        tail=gate.split('xcodebuild -version\n')[-1]; stock='xcrun --sdk iphoneos --show-sdk-version'; self.assertIn('(\n  PATH=/usr/bin:/bin\n  '+stock+'\n)',tail); fixed='python3 scripts/cm406_sdk_probe.py'
        self.assertEqual((tail.count(stock),tail.count(fixed)),(1,1)); self.assertLess(tail.index(stock),tail.index(fixed))
        for env, stock_rc, fixed_rc, wanted, events in [({},0,4,0,'s'), ({},3,0,3,'s'), ({'CM_BUILD_ID':'build'},0,4,4,'sf'), ({'MINIS_IOS_SDK':''},0,4,4,'sf'), ({'CM_BUILD_ID':'id','MINIS_IOS_SDK':'/valid'},0,0,0,'sf'), ({'CM_BUILD_ID':'id'},3,0,3,'s')]:
            body=tail.replace(stock, f"(printf s; exit {stock_rc})").replace(fixed, f"(printf f; exit {fixed_rc})")
            r=subprocess.run(['/bin/bash','-euo','pipefail','-c',body],env={'PATH':os.defpath,**env},capture_output=True,text=True)
            self.assertEqual((r.returncode,r.stdout),(wanted,events))

if __name__=='__main__':unittest.main(verbosity=2)
