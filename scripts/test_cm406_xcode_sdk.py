"""Offline registry fixtures. Neither a Darwin compile nor product validation."""
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from unittest import mock
import cm406_xcode_sdk as x


class JobRegistry(unittest.TestCase):
    def setUp(self):
        t = tempfile.TemporaryDirectory(); self.addCleanup(t.cleanup)
        r = Path(t.name).resolve()
        self.app = r/'original/Xcode-26.0.1.app'; (self.app/x.SDKDIR).mkdir(parents=True)
        self.info = self.app/x.REL/'Info.plist'
        # Synthetic stock metadata, not a claimed observation of the cloud host.
        self.stock = {'MinimumSDKVersion':'26.0','Other':{'Simulator':True}}
        self.original = plistlib.dumps(self.stock, fmt=plistlib.FMT_BINARY); self.info.write_bytes(self.original)
        self.work = r/'openminis406-test'; self.work.mkdir(mode=0o700)
        self.dest = self.work/'Xcode.app'; self.target = self.dest/x.SDKDIR/x.NAME
        home = r/'home'; source = r/'source'; source.mkdir()
        (source/'SDKSettings.plist').write_bytes(plistlib.dumps({'Version':'15.5'}))
        pin = x.sdk_tree(source).hex(); self.sdk = home/'Library/Caches/OpenMinisCI/sdk155'/pin/x.NAME
        self.sdk.parent.mkdir(parents=True); source.rename(self.sdk)
        self.env = {'HOME':str(home),'RUNNER_TEMP':str(self.work)}; self.detect = []; self.bad = None
        for patch in (mock.patch.object(x,'SDK_TREE',pin), mock.patch.object(x.tempfile,'gettempdir',return_value=str(r))):
            patch.start(); self.addCleanup(patch.stop)

    def answer(self,args,env,text):
        self.detect.append(args)
        if args[0]=='/usr/bin/xcrun':
            if args[-1]=='--show-sdk-version':return '26.2' if self.bad=='stock_sdk' else '26.0'
            self.assertEqual(args[-1],'--show-sdk-platform-path');return str(self.app/x.REL)
        if env is self.env:
            self.assertEqual(args,['/usr/bin/xcodebuild','-version'])
            return 'Xcode 26.3\nBuild version 17C529' if self.bad=='host_tool' else 'Xcode 26.0.1\nBuild version 17A400'
        self.assertEqual(env['DEVELOPER_DIR'],str(self.dest/'Contents/Developer'))
        self.assertEqual(env['MINIS_IOS_SDK'],str(self.target))
        self.assertEqual(args[0],'/usr/bin/xcodebuild')
        if len(args)==2: return 'wrong Xcode' if self.bad=='tool' else 'Xcode 26.0.1\nBuild version 17A400'
        self.assertIn(args[3],['iphoneos15.5',str(self.target)])
        if args[-1]=='Path':
            if self.bad=='external': return str(self.sdk)  # even the verified cache is not the job-private selection
            if self.bad=='system': return str(self.app/x.SDKDIR)
            if self.bad=='absolute' and args[3]==str(self.target): raise subprocess.CalledProcessError(64,args)
            return str(self.target)
        self.assertEqual(args[-1],'SDKVersion'); return '26.2' if self.bad=='version' else '15.5'

    def run_setup(self,clone=None):
        with mock.patch.object(x.platform,'system',return_value='Darwin'), mock.patch.object(x,'clone',side_effect=clone or (lambda a,b:shutil.copytree(a,b,symlinks=True))), mock.patch.object(x.subprocess,'check_output',side_effect=self.answer), mock.patch.object(x.subprocess,'run') as probe:
            if self.bad=='headers': probe.side_effect=subprocess.CalledProcessError(1,['header probe'])
            x.setup(self.work,self.sdk,self.env)
            args,opts=probe.call_args;self.assertEqual(Path(args[0][1]).name,'cm406_sdk_probe.py');self.assertTrue(opts['check']);self.assertEqual(opts['env']['MINIS_IOS_SDK'],str(self.target))

    def test_pinned_tree_and_single_field_only_in_private_clone(self):
        self.run_setup()
        self.assertTrue(self.target.is_dir()); self.assertFalse(self.target.is_symlink())
        self.assertEqual(x.sdk_tree(self.target).hex(),x.SDK_TREE)
        self.assertEqual(self.info.read_bytes(),self.original)
        self.assertEqual(plistlib.loads((self.dest/x.REL/'Info.plist').read_bytes()),dict(self.stock,MinimumSDKVersion='15.5'))
        self.assertFalse(os.path.lexists(self.app/x.SDKDIR/x.NAME)); self.assertNotIn('DEVELOPER_DIR',self.env)
        self.assertEqual([(a[3],a[4]) for a in self.detect if len(a)==5],[(s,k) for s in ('iphoneos15.5',str(self.target)) for k in ('Path','SDKVersion')])

    def test_no_fallback_on_wrong_xcode_version_host_cache_or_failed_probe(self):
        self.env['IPHONEOS_DEPLOYMENT_TARGET']='15.5'  # never evidence of a base SDK
        for self.bad in ('tool','version','external','system','absolute','headers'):
            with self.subTest(bad=self.bad), self.assertRaises((ValueError,subprocess.CalledProcessError)): self.run_setup()
            shutil.rmtree(self.dest)

    def test_stock_compiler_or_sdk_mismatch_stops_before_cloning(self):
        for self.bad in ('host_tool','stock_sdk'):
            with self.subTest(bad=self.bad), mock.patch.object(x,'clone') as copy:
                with self.assertRaises(ValueError):self.run_setup(clone=copy)
                copy.assert_not_called()
            self.assertFalse(self.dest.exists());self.assertEqual(self.info.read_bytes(),self.original)

    def test_floor_tracks_verified_host_without_guessing_its_literal(self):
        for floor in ('18.0','18.5','26.0'):
            # Synthetic allowed values; actual host value is logged during native setup.
            before=plistlib.dumps(dict(self.stock,MinimumSDKVersion=floor));self.info.write_bytes(before)
            with self.subTest(floor=floor):self.run_setup()
            self.assertEqual(self.info.read_bytes(),before)
            self.assertEqual(plistlib.loads((self.dest/x.REL/'Info.plist').read_bytes()),dict(self.stock,MinimumSDKVersion='15.5'))
            shutil.rmtree(self.dest)

    def test_never_adjust_unknown_missing_or_already_lowered_floor(self):
        for floor in (None, '26.1','26.2','0','15.5','15.4','26.0.1','026.0','26.x','26.0\n',26.2,True,{},[]):
            before = plistlib.dumps({} if floor is None else {'MinimumSDKVersion':floor}); self.info.write_bytes(before)
            with self.subTest(floor=floor), self.assertRaisesRegex(ValueError,'MinimumSDKVersion'): self.run_setup()
            self.assertEqual(self.info.read_bytes(),before); shutil.rmtree(self.dest)

    def test_no_write_through_registry_or_plist_links(self):
        for rel in (x.SDKDIR,x.REL/'Info.plist'):
            def redirect(a,b):
                shutil.copytree(a,b,symlinks=True)
                if a==self.app:
                    p=b/rel; shutil.rmtree(p) if p.is_dir() else p.unlink(); p.symlink_to(a/rel)
            with self.subTest(link=rel), self.assertRaises(ValueError): self.run_setup(redirect)
            self.assertEqual(self.info.read_bytes(),self.original); self.assertEqual(list((self.app/x.SDKDIR).iterdir()),[]); shutil.rmtree(self.dest)

    def test_changed_copy_or_symlink_back_to_cache_rejected(self):
        for escape in (True, False):
            def contaminate(a,b):
                if a==self.sdk and escape: b.symlink_to(a);return
                shutil.copytree(a,b,symlinks=True)
                if a==self.sdk: (b/'SDKSettings.plist').write_bytes(plistlib.dumps({'Version':'26.2'}))
            with self.subTest(escape=escape),self.assertRaisesRegex(ValueError,'pinned tree'): self.run_setup(contaminate)
            self.assertEqual((self.dest/x.REL/'Info.plist').read_bytes(),self.original); shutil.rmtree(self.dest)

    def test_no_clobber_or_retry_after_interruption(self):
        (self.app/x.SDKDIR/x.NAME).mkdir()
        with self.assertRaises(FileExistsError): self.run_setup()
        with self.assertRaises(ValueError): self.run_setup()
        shutil.rmtree(self.dest)
        def cancel(a,b): raise KeyboardInterrupt()
        with self.assertRaises(KeyboardInterrupt): self.run_setup(cancel)
        self.assertTrue((self.app/x.SDKDIR/x.NAME).is_dir()); self.assertNotIn('DEVELOPER_DIR',self.env)

    def test_refuses_non_private_work_or_unverified_source(self):
        self.work.chmod(0o755)
        with self.assertRaises(ValueError): self.run_setup()
        self.work.chmod(0o700); self.env['RUNNER_TEMP']=str(self.app)
        with self.assertRaises(ValueError): self.run_setup()
        self.env['RUNNER_TEMP']=str(self.work); self.sdk=self.app/x.SDKDIR
        with self.assertRaises(ValueError): self.run_setup()
        self.assertFalse(self.detect)


class DriverBinding(unittest.TestCase):
    def test_setup_error_terminates_before_any_compile_or_delivery(self):
        from test_cm406_manual import Contracts, d
        events=Contracts().simulate(fail='scripts/cm406_xcode_sdk.py')
        self.assertNotIn(d.COMPILE,events);self.assertNotIn('upload',events)

if __name__=='__main__':unittest.main(verbosity=2)
