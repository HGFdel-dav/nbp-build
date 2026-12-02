"""Simulate only platform registry structure/API results; no Apple compile on Linux."""
import contextlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock
import cm406_xcode_sdk as x

class JobRegistry(unittest.TestCase):
    def setUp(self):
        self.t=tempfile.TemporaryDirectory();self.addCleanup(self.t.cleanup);r=Path(self.t.name).resolve();self.app=r/'original/Xcode-26.3.app';(self.app/x.SDKDIR).mkdir(parents=True);self.work=r/'temp';self.work.mkdir();self.sdk=r/x.SDK_TREE/x.NAME;self.sdk.mkdir(parents=True);self.env={'RUNNER_TEMP':str(self.work)};self.detect=[];self.bad=None
    def answer(self,args,env,text):
        self.detect.append((args,dict(env)))
        if args[0]=='/usr/bin/xcrun':return str(self.app/x.REL)
        self.assertEqual(env['DEVELOPER_DIR'],str(self.work/'Xcode.app/Contents/Developer'))
        if len(args)==2:return self.bad if self.bad=='wrong Xcode' else 'Xcode 26.3\nBuild version 17C529'
        self.assertIn(args[3],['iphoneos15.5',str(self.work/'Xcode.app'/x.SDKDIR/x.NAME)])
        if args[-1]=='Path':return str(self.app if self.bad=='path' else self.sdk)
        self.assertEqual(args[-1],'SDKVersion');return '26.2' if self.bad=='version' else '15.5'
    def run_setup(self,clone=None):
        with mock.patch.object(x.platform,'system',return_value='Darwin'),mock.patch.object(x,'clone',side_effect=clone or (lambda a,b:shutil.copytree(a,b,symlinks=True))),mock.patch.object(x.subprocess,'check_output',side_effect=self.answer):
            x.setup(self.work,self.sdk,self.env)
    def test_private_clone_registrations_and_original_unchanged(self):
        self.run_setup();p=self.work/'Xcode.app'/x.SDKDIR/x.NAME;self.assertTrue(p.is_symlink());self.assertEqual(p.resolve(),self.sdk);self.assertFalse(os.path.lexists(self.app/x.SDKDIR/x.NAME));self.assertEqual(len(self.detect),6);self.assertNotIn('DEVELOPER_DIR',self.env)
    def test_no_fallback_for_wrong_xcode_root_or_version(self):
        for self.bad in ('wrong Xcode','version','path'):
            with self.subTest(bad=self.bad),self.assertRaises(ValueError):self.run_setup()
            shutil.rmtree(self.work/'Xcode.app')
    def test_refuses_registry_alias_into_host(self):
        def redirect(a,b):
            p=b/x.SDKDIR;p.parent.mkdir(parents=True);p.symlink_to(a/x.SDKDIR,target_is_directory=True)
        with self.assertRaises(ValueError):self.run_setup(redirect)
        self.assertEqual(list((self.app/x.SDKDIR).iterdir()),[])
    def test_no_clobber_or_retry_on_existing_sdk_or_interruption(self):
        (self.app/x.SDKDIR/x.NAME).mkdir()
        with self.assertRaises(FileExistsError):self.run_setup()
        with self.assertRaises(ValueError):self.run_setup()
        shutil.rmtree(self.work/'Xcode.app');
        def cancel(a,b):raise KeyboardInterrupt()
        with self.assertRaises(KeyboardInterrupt):self.run_setup(cancel)
        self.assertTrue((self.app/x.SDKDIR/x.NAME).is_dir());self.assertNotIn('DEVELOPER_DIR',self.env)
    def test_nonmatching_root_rejected_before_clone(self):
        self.env['RUNNER_TEMP']=str(self.app)
        with self.assertRaises(ValueError):self.run_setup()
        self.assertFalse(self.detect)

class DriverBinding(unittest.TestCase):
    def test_setup_error_terminates_before_any_compile_or_delivery(self):
        from test_cm406_manual import Contracts, d
        events=Contracts().simulate(fail='scripts/cm406_xcode_sdk.py')
        self.assertNotIn(d.COMPILE,events);self.assertNotIn('upload',events)

if __name__=='__main__':unittest.main(verbosity=2)
