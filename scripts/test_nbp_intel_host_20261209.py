"""Independent Intel host contract; offline, no installer/compiler execution."""
from pathlib import Path
import ast,contextlib,io,json,socket,tempfile,unittest
from unittest import mock
import gecko_host_tools as h
import nbp_ci_context as c
import nbp_private_entry as entry
import cm406_driver as driver
from test_gecko_host_tools import FakeCommands,tooltree

EXPECTED_IMAGE={'os_version':'15.7.9','os_build':'24G830','image_version':'20260824.0482.1','xcode_version':'26.0.1','xcode_build':'17A400','developer_dir':'/Applications/Xcode_26.0.1.app/Contents/Developer'}
class IntelContract(unittest.TestCase):
 def setUp(self):
  for name in ('create_connection','getaddrinfo'):
   p=mock.patch.object(socket,name,side_effect=AssertionError('offline network forbidden'));p.start();self.addCleanup(p.stop)
 def test_independent_constants_keep_phone_target_and_versions(self):
  self.assertEqual(c.IMAGE,EXPECTED_IMAGE)
  self.assertEqual((h.HOST,h.TARGET,h.RUST,h.RUSTUP),('x86_64-apple-darwin','aarch64-apple-ios','1.100.0','1.29.0'))
  self.assertEqual(h.TOOLCHAIN,'1.100.0-x86_64-apple-darwin')
  self.assertEqual(h.INSTALLER_PATH,'/rustup/archive/1.29.0/x86_64-apple-darwin/rustup-init')
  self.assertEqual(h.INSTALLER_SHA,'33cf85df9142bc6d29cbc62fa5ca1d4c29622cddb55213a4c1a43c457fb9b2d7')
  self.assertEqual(h.MANIFEST_SHA,'3051e859570f64a8c5acb9d09e87425db52c7d97287c67e8f6d57d7d34ef9258')
 def test_real_platform_gate_accepts_only_darwin_intel(self):
  env={'CI':'true','MINIS_GECKO_CI_BUILD_APPROVED':'1'}
  for system,machine,ok in [('Darwin','x86_64',True),('Darwin','arm64',False),('Darwin','aarch64',False),('Linux','x86_64',False),('Darwin','X64',False)]:
   with self.subTest(system=system,machine=machine),mock.patch.object(h.platform,'system',return_value=system),mock.patch.object(h.platform,'machine',return_value=machine):
    if ok:h.gate(env)
    else:
     with self.assertRaises(h.Stop):h.gate(env)
 def test_private_entry_and_driver_refuse_old_arm_before_context(self):
  with mock.patch.object(h.platform,'system',return_value='Darwin'),mock.patch.object(h.platform,'machine',return_value='arm64'),mock.patch.object(c,'from_environment',side_effect=AssertionError('context must not run')),contextlib.redirect_stderr(io.StringIO()):
   with self.assertRaises(c.Refusal):entry.main()
   with self.assertRaisesRegex(ValueError,'only hosted Intel'):driver.main(ci=object())
 def test_private_image_exact_and_drift_refused(self):
  env={'ImageVersion':'20260824.0482.1','DEVELOPER_DIR':EXPECTED_IMAGE['developer_dir']};ctx=c.Context({})
  with mock.patch.object(c.platform,'system',return_value='Darwin'),mock.patch.object(c.platform,'machine',return_value='x86_64'):
   with mock.patch.object(c.subprocess,'check_output',side_effect=['15.7.9\n','24G830\n']):ctx.verify_host(env)
   for values,changes in [(['15.8.2\n','24H232\n'],{}),(['15.7.9\n','24G830\n'],{'ImageVersion':'20261130.0572.1'}),(['15.7.9\n','24G830\n'],{'DEVELOPER_DIR':'/Applications/Xcode.app/Contents/Developer'})]:
    with mock.patch.object(c.subprocess,'check_output',side_effect=values),self.assertRaises(c.Refusal):ctx.verify_host({**env,**changes})
 def test_old_runner_arch_rejected_before_private_file(self):
  for arch in ('ARM64','arm64','x86_64',''):
   with self.assertRaisesRegex(c.Refusal,'GitHub_x64_host_required'):c.load(Path.cwd(),{'GITHUB_ACTIONS':'true','GITHUB_EVENT_NAME':'workflow_dispatch','RUNNER_OS':'macOS','RUNNER_ARCH':arch})
 def test_intel_homebrew_only_candidates(self):
  with mock.patch('shutil.which',return_value=None),mock.patch.object(h,'executable',return_value=True):
   found=h.candidates({'HOME':'/fixture','PATH':'/usr/bin:/bin'})
  self.assertIn('/usr/local/opt/rustup/bin/rustup',found);self.assertIn('/usr/local/bin/rustup',found)
  self.assertFalse(any('/opt/homebrew' in x for x in found))
 def test_installer_arm_path_or_sha_rejected_without_network(self):
  with mock.patch.object(h.http.client,'HTTPSConnection',side_effect=AssertionError('must not connect')) as conn:
   for path,sha in [('/rustup/archive/1.29.0/aarch64-apple-darwin/rustup-init',h.INSTALLER_SHA),(h.INSTALLER_PATH,'aeb4105778ca1bd3c6b0e75768f581c656633cd51368fa61289b6a71696ac7e1')]:
    with self.assertRaisesRegex(h.Stop,'download_not_pinned'):h.download(path,Path('/not-written'),sha,32*1024*1024)
   conn.assert_not_called()
 def test_real_probe_and_configure_reject_host_target_swap(self):
  with tempfile.TemporaryDirectory() as td:
   p=Path(td).resolve();home=p/'home';home.mkdir();rh=home/'.rustup';cargo=home/'.cargo';up=cargo/'bin/rustup';up.parent.mkdir(parents=True);up.write_text('fixture');up.chmod(0o700)
   root=tooltree(rh/'toolchains'/h.TOOLCHAIN);env={'HOME':str(home),'PATH':'/usr/bin:/bin'};commands=FakeCommands(home)
   self.assertIsNotNone(h.probe(str(up),cargo,rh,env,commands,p))
   for stage in ('rustc_identity','cargo_identity'):
    good=FakeCommands(home).run(stage,[],{'RUSTUP_HOME':str(rh)},p)[1]
    for wrong in ('aarch64-apple-darwin','aarch64-apple-ios'):
     self.assertIsNone(h.probe(str(up),cargo,rh,env,FakeCommands(home,bad={stage:good.replace('x86_64-apple-darwin',wrong)}),p))
   tree=p/'tree';tree.mkdir();config=p/'mozconfig';config.write_text('fixture');receipt=p/'configure.json';paths={n:root/'bin'/n for n in ('rustc','cargo')}
   sub={'RUSTC':str(paths['rustc']),'CARGO':str(paths['cargo']),'RUST_TARGET':'aarch64-apple-ios','RUST_HOST_TARGET':'x86_64-apple-darwin','RUSTC_VERSION':'1.100.0',**{k:'observed' for k in ('CC','CXX','HOST_CC','HOST_CXX','CBINDGEN','NODEJS')}}
   data={'topsrcdir':str(tree),'topobjdir':str(tree/'obj-minis-gecko'),'mozconfig':{'path':str(config)},'substs':sub};receipt.write_text(json.dumps(data));h.configure_readback(receipt,{'paths':paths},tree,config)
   for changes in ({'RUST_HOST_TARGET':'aarch64-apple-darwin'},{'RUST_TARGET':'x86_64-apple-ios'},{'RUST_TARGET':'x86_64-apple-darwin'},{'RUST_HOST_TARGET':'aarch64-apple-ios'}):
    receipt.write_text(json.dumps({**data,'substs':{**sub,**changes}}))
    with self.assertRaisesRegex(h.Stop,'configure_Rust_target_mismatch'):h.configure_readback(receipt,{'paths':paths},tree,config)
if __name__=='__main__':unittest.main(verbosity=2)
