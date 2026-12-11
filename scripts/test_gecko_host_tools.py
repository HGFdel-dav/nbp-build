"""Offline tests: fake Rust trees/installers and local Python children ONLY.
Network is forbidden. Never executes rustup, Mach, downloaded source or a compiler.
"""
from pathlib import Path
import ast,contextlib,hashlib,io,json,os,signal,socket,subprocess,sys,tempfile,time,unittest
from unittest import mock
import gecko_host_tools as h

def tooltree(root,host=None):
 host=host or h.HOST
 for name in ('rustc','cargo','rustdoc'):
  p=root/'bin'/name;p.parent.mkdir(parents=True,exist_ok=True);p.write_text('offline fake '+name);p.chmod(0o700)
 for target in (host,h.TARGET):
  p=root/'lib/rustlib'/target/'lib/libstd-fake.rlib';p.parent.mkdir(parents=True,exist_ok=True);p.write_text('not object code')
 return root

class FakeCommands:
 def __init__(self,home,fail=None,cancel=None,bad=None):self.home=home;self.fail=fail;self.cancel=cancel;self.bad=bad or {};self.calls=[];self.events=[]
 def run(self,stage,args,env,cwd,timeout=30,allow_failure=False):
  h.checkpoint();args=list(map(str,args));self.calls.append((stage,args,dict(env)));self.events.append({'stage':stage,'exit':0,'reason':None,'launches':1})
  if self.cancel==stage:raise h.Cancelled()
  if self.fail==stage:
   if allow_failure:return 1,'failed'
   raise h.Stop('fake_failed')
  host=h.host_for(env);toolchain=h.TOOLCHAINS[host]
  rh=Path(env['RUSTUP_HOME']);root=rh/'toolchains'/toolchain
  if stage=='install_manager':
   p=Path(env['CARGO_HOME'])/'bin/rustup';p.parent.mkdir(parents=True);p.write_text('fake manager');p.chmod(0o700)
  if stage=='install_toolchain':tooltree(root,host)
  if stage in self.bad:return 0,self.bad[stage]
  text=''
  if stage in ('rustup_version','private_rustup_version'):text='rustup 1.29.0 (fake)\n'
  elif stage=='installed_toolchains':text=toolchain+' (default)\n'
  elif stage.startswith('resolve_'):text=str(root/'bin'/stage.removeprefix('resolve_'))+'\n'
  elif stage=='rustc_identity':text='rustc '+h.RUST+' (0ef1bc386 2026-11-09)\nbinary: rustc\ncommit-hash: '+h.RUST_COMMIT+'\nhost: '+host+'\nrelease: '+h.RUST+'\n'
  elif stage=='cargo_identity':text='cargo '+h.RUST+' (3acc79c0c 2026-11-05)\nrelease: '+h.RUST+'\ncommit-hash: '+h.CARGO_COMMIT_PREFIX+'000000\nhost: '+host+'\n'
  elif stage in ('rust_sysroot','selected_sysroot'):text=str(Path(args[0]).parent.parent)+'\n'
  elif stage=='installed_targets':text=host+'\n'+h.TARGET+'\n'
  elif stage=='target_library':text=str(root/'lib/rustlib'/args[-1]/'lib')+'\n'
  return 0,text

class Base(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory(prefix='gecko-host-offline-');self.addCleanup(self.tmp.cleanup);self.root=Path(self.tmp.name).resolve(strict=True)
  self.home=self.root/'home';self.home.mkdir();self.work=self.root/'work';self.work.mkdir();self.tree=self.root/'firefox';self.tree.mkdir()
  self.config=self.work/'minis.mozconfig';self.config.write_text('test iOS config\n')
  self.env={'HOME':str(self.home),'PATH':'/usr/bin:/bin','CI':'true','MINIS_GECKO_CI_BUILD_APPROVED':'1','MOZCONFIG':str(self.config)}
  for patch in (mock.patch.object(h.platform,'system',return_value='Darwin'),mock.patch.object(h.platform,'machine',return_value='x86_64'),mock.patch.object(h.http.client,'HTTPSConnection',side_effect=AssertionError('offline: network forbidden'))):patch.start();self.addCleanup(patch.stop)
  self.out=io.StringIO();c=contextlib.redirect_stdout(self.out);c.__enter__();self.addCleanup(c.__exit__,None,None,None)
  h._CANCEL=0;self.addCleanup(setattr,h,'_CANCEL',0)
 def existing(self,host=None):
  host=host or h.host_for(self.env)
  cargo=self.home/'.cargo';rhome=self.home/'.rustup';root=tooltree(rhome/'toolchains'/h.TOOLCHAINS[host],host)
  up=cargo/'bin/rustup';up.parent.mkdir(parents=True);up.write_text('fake manager');up.chmod(0o700)
  return up,cargo,rhome,root
 def prep(self,c=None):return h.prepare_rust(self.work,self.env,c or FakeCommands(self.home))
 def assert_no_later(self,commands):self.assertFalse(any(s in ('install_manager','install_toolchain') for s,a,e in commands.calls))

class Preparation(Base):
 def test_complete_existing_nonpath_tool_reused_without_install(self):
  up,cargo,rhome,root=self.existing();c=FakeCommands(self.home)
  original=h.digest(up);selection=self.prep(c)
  self.assertEqual(selection['mode'],'reused_exact_complete');self.assert_no_later(c)
  self.assertEqual(selection['env']['RUSTC'],str(root/'bin/rustc'));self.assertEqual(selection['env']['RUSTUP_TOOLCHAIN'],str(root))
  self.assertNotEqual(selection['env']['CARGO_HOME'],str(cargo));self.assertEqual(original,h.digest(up))
  self.assertEqual(selection['env']['RUSTUP_AUTO_INSTALL'],'0');self.assertTrue((self.work/'host-tools/ready.json').is_file())
 def test_wrong_host_missing_grant_zero_work(self):
  for changes in ({'CI':'false'},{'MINIS_GECKO_CI_BUILD_APPROVED':'0'}):
   with self.subTest(changes=changes),self.assertRaises(h.Stop):h.prepare_rust(self.work,{**self.env,**changes},FakeCommands(self.home))
  with mock.patch.object(h.platform,'machine',return_value='armv7'),self.assertRaises(h.Stop):self.prep()
  with mock.patch.object(h.platform,'system',return_value='Linux'),self.assertRaises(h.Stop):self.prep()
  self.assertFalse((self.work/'host-tools').exists())
 def test_arm64_runner_reuses_only_matching_official_host_toolchain(self):
  env={**self.env,'RUNNER_ARCH':'ARM64'}
  with mock.patch.object(h.platform,'machine',return_value='arm64'):
   up,cargo,rhome,root=self.existing(h.HOST_ARM);commands=FakeCommands(self.home)
   selection=h.prepare_rust(self.work,env,commands)
  self.assertEqual(selection['host'],h.HOST_ARM)
  self.assertEqual(selection['toolchain'],h.TOOLCHAINS[h.HOST_ARM])
  self.assertEqual(selection['mode'],'reused_exact_complete')
  self.assertFalse(any(stage in ('install_manager','install_toolchain') for stage,args,e in commands.calls))
  self.assertEqual(selection['identity']['host'],h.HOST_ARM)
 def test_arm64_private_install_uses_only_arm_installer_and_toolchain(self):
  env={**self.env,'RUNNER_ARCH':'ARM64'};downloads=[];original=h.digest
  def dl(path,dest,expected,limit):downloads.append((path,expected));dest.write_bytes(b'offline fake')
  def digest(p):return h.INSTALLERS[h.HOST_ARM][1] if Path(p).name=='rustup-init' else original(p)
  with mock.patch.object(h.platform,'machine',return_value='arm64'),mock.patch.object(h,'candidates',return_value=[]),mock.patch.object(h,'download',side_effect=dl),mock.patch.object(h,'digest',side_effect=digest):
   commands=FakeCommands(self.home);sel=h.prepare_rust(self.work,env,commands)
  self.assertEqual(downloads,[(h.MANIFEST_PATH,h.MANIFEST_SHA),h.INSTALLERS[h.HOST_ARM]])
  self.assertEqual(sel['host'],h.HOST_ARM);self.assertEqual(sel['mode'],'prepared_task_private')
  installs={s:a for s,a,e in commands.calls if s in ('install_manager','install_toolchain')}
  self.assertEqual(installs['install_manager'][installs['install_manager'].index('--default-host')+1],h.HOST_ARM)
  self.assertIn(h.TOOLCHAINS[h.HOST_ARM],installs['install_toolchain']);self.assertNotIn(h.TOOLCHAIN,installs['install_toolchain'])
 def test_mismatched_runner_architecture_is_rejected_before_state_creation(self):
  for machine,runner in [('arm64','X64'),('x86_64','ARM64'),('aarch64','X64')]:
   with self.subTest(machine=machine,runner=runner),mock.patch.object(h.platform,'machine',return_value=machine),self.assertRaises(h.Stop):
    h.prepare_rust(self.work,{**self.env,'RUNNER_ARCH':runner},FakeCommands(self.home))
  self.assertFalse((self.work/'host-tools').exists())
 def test_environment_drops_flags_overrides_and_credentials(self):
  hostile={**self.env,'SDKROOT':'/ios','IPHONEOS_DEPLOYMENT_TARGET':'15.5','CFLAGS':'bad','CXXFLAGS':'bad','LDFLAGS':'bad','GITHUB_TOKEN':'not-secret-fixture','RUSTC':'/wrong','CARGO_BUILD_RUSTC':'/wrong','RUSTFLAGS':'bad','RUSTC_WRAPPER':'/wrong','RUSTUP_DIST_SERVER':'https://wrong.invalid','PYTHONPATH':'/wrong','MOZ_AUTOMATION':'1','MACH_USE_SYSTEM_PYTHON':'1'}
  clean=h.clean_env(hostile)
  for name in set(hostile)-set(self.env):
   if name!='RUSTUP_DIST_SERVER':self.assertNotIn(name,clean)
  self.assertEqual(clean['RUSTUP_DIST_SERVER'],'https://static.rust-lang.org');self.assertEqual(clean['MOZCONFIG'],str(self.config))
 def test_owned_attempt_is_not_replayed(self):
  self.existing();self.prep();c=FakeCommands(self.home)
  with self.assertRaises(h.Stop):self.prep(c)
  self.assertEqual(c.calls,[])
 def test_pre_cancel_zero_process_no_download(self):
  self.existing();c=FakeCommands(self.home);h._CANCEL=15
  with self.assertRaises(h.Cancelled):self.prep(c)
  self.assertEqual(c.calls,[])
 def test_probe_rejects_each_wrong_identity_and_missing_target(self):
  up,cargo,rh,root=self.existing()
  host=h.host_for(self.env)
  bads={'rustup_version':'rustup 1.28.0\n','installed_toolchains':'1.99.0-'+host+'\n','rustc_identity':'rustc 1.99.0\n','cargo_identity':'cargo 1.99.0\n','installed_targets':host+'\n','rust_sysroot':str(root.parent/'other')+'\n','target_library':str(root/'wrong')+'\n','resolve_cargo':str(root.parent/'B/bin/cargo')+'\n'}
  for stage,bad in bads.items():
   with self.subTest(stage=stage):self.assertIsNone(h.probe(str(up),cargo,rh,h.clean_env(self.env),FakeCommands(self.home,bad={stage:bad}),self.work))
 def test_toolchain_A_B_mixing_rejected_even_existing_executable(self):
  up,cargo,rh,root=self.existing();other=tooltree(rh/'toolchains/B')
  self.assertIsNone(h.probe(str(up),cargo,rh,h.clean_env(self.env),FakeCommands(self.home,bad={'resolve_cargo':str(other/'bin/cargo')+'\n'}),self.work))
 def test_rust_wrong_architecture_or_commit_rejected(self):
  up,cargo,rh,root=self.existing();good=FakeCommands(self.home).run('rustc_identity',[],{**self.env,'RUSTUP_HOME':str(rh)},self.work)[1]
  host=h.host_for(self.env)
  for bad in (good.replace(host,h.HOST_ARM if host==h.HOST else h.HOST),good.replace(h.RUST_COMMIT,'0'*40)):
   self.assertIsNone(h.probe(str(up),cargo,rh,h.clean_env(self.env),FakeCommands(self.home,bad={'rustc_identity':bad}),self.work))
 def test_stated_target_without_actual_library_rejected(self):
  up,cargo,rh,root=self.existing();(root/'lib/rustlib'/h.TARGET/'lib/libstd-fake.rlib').unlink()
  self.assertIsNone(h.probe(str(up),cargo,rh,h.clean_env(self.env),FakeCommands(self.home),self.work))
 def test_installer_path_pins_and_private_environment(self):
  downloads=[];original_digest=h.digest
  def dl(path,dest,expected,limit):downloads.append((path,expected));dest.write_bytes(b'fake installer' if path==h.INSTALLER_PATH else b'fake manifest');return {}
  def digest(p):return h.INSTALLER_SHA if Path(p).name=='rustup-init' else original_digest(p)
  c=FakeCommands(self.home)
  with mock.patch.object(h,'download',side_effect=dl),mock.patch.object(h,'digest',side_effect=digest),mock.patch.object(h,'candidates',return_value=[]):selection=self.prep(c)
  self.assertEqual(selection['mode'],'prepared_task_private');self.assertEqual(downloads,[(h.MANIFEST_PATH,h.MANIFEST_SHA),(h.INSTALLER_PATH,h.INSTALLER_SHA)])
  install=[x for x in c.calls if x[0] in ('install_manager','install_toolchain')];self.assertEqual(len(install),2)
  self.assertIn('--no-modify-path',install[0][1]);self.assertIn('--no-self-update',install[1][1]);self.assertIn(h.TOOLCHAIN,install[1][1]);self.assertIn(h.TARGET,install[1][1]);self.assertNotIn('stable',install[1][1])
  for s,a,e in install:
   for key in ('CARGO_HOME','RUSTUP_HOME'):self.assertTrue(Path(e[key]).is_relative_to(self.work/'host-tools'))
  self.assertFalse((self.home/'.cargo').exists());self.assertFalse((self.home/'.rustup').exists())
 def test_install_failure_and_cancel_never_retry_or_mark_ready(self):
  original=h.digest
  for stage in ('install_manager','install_toolchain'):
   for cancelled in (False,True):
    with self.subTest(stage=stage,cancelled=cancelled):
     work=self.root/(stage+str(cancelled));work.mkdir();c=FakeCommands(self.home,**({'cancel':stage} if cancelled else {'fail':stage}))
     def dl(path,dest,expected,limit):dest.write_bytes(b'fake')
     with mock.patch.object(h,'download',side_effect=dl),mock.patch.object(h,'digest',side_effect=lambda p:h.INSTALLER_SHA if Path(p).name=='rustup-init' else original(p)),mock.patch.object(h,'candidates',return_value=[]):
      with self.assertRaises(h.Cancelled if cancelled else h.Stop):h.prepare_rust(work,self.env,c)
     self.assertEqual(sum(s==stage for s,a,e in c.calls),1);self.assertFalse((work/'host-tools/ready.json').exists());self.assertTrue((work/'host-tools/failed.json').is_file())
 def test_download_failure_or_tamper_stops_before_installer(self):
  for tamper in (False,True):
   work=self.root/('tamper'+str(tamper));work.mkdir();c=FakeCommands(self.home)
   def dl(path,dest,expected,limit):
    if not tamper:raise h.Stop('digest_mismatch')
    dest.write_bytes(b'untrusted')
   with mock.patch.object(h,'download',side_effect=dl),mock.patch.object(h,'candidates',return_value=[]),self.assertRaises(h.Stop):h.prepare_rust(work,self.env,c)
   self.assertEqual(c.calls,[])
 def test_changed_binary_and_environment_rejected_before_build(self):
  self.existing();c=FakeCommands(self.home);selection=self.prep(c)
  selection['env']['RUSTC']='/unapproved'
  with self.assertRaises(h.Stop):h.verify_selection(selection,c,self.work)
  selection['env']['RUSTC']=str(selection['paths']['rustc']);selection['paths']['cargo'].write_text('changed')
  with self.assertRaises(h.Stop):h.verify_selection(selection,c,self.work)

class Downloads(Base):
 def response(self,body,status=200,length=None):
  class R:
   def __init__(self):self.status=status;self.f=io.BytesIO(body)
   def getheader(self,key,default=None):return str(len(body)) if key=='Content-Length' and length is None else length if key=='Content-Length' else default
   def read(self,n):return self.f.read(n)
  conn=mock.Mock();conn.getresponse.return_value=R();return conn
 def test_streamed_hash_verified_success_with_offline_fixture(self):
  data=b'not installer executable';sha=hashlib.sha256(data).hexdigest();conn=self.response(data);dest=self.work/'file'
  installers=dict(h.INSTALLERS);installers[h.HOST]=(h.INSTALLER_PATH,sha)
  with mock.patch.object(h,'INSTALLERS',installers),mock.patch.object(h,'INSTALLER_SHA',sha),mock.patch.object(h.http.client,'HTTPSConnection',return_value=conn) as create:
   value=h.download(h.INSTALLER_PATH,dest,sha,32*1024*1024)
  self.assertEqual(value['sha256'],sha);self.assertEqual(dest.read_bytes(),data);create.assert_called_once_with('static.rust-lang.org',timeout=30)
  self.assertEqual(conn.request.call_count,1);conn.close.assert_called_once();self.assertFalse(dest.stat().st_mode&0o111)
 def test_hash_mismatch_removes_only_new_file(self):
  dest=self.work/'file';conn=self.response(b'wrong')
  with mock.patch.object(h.http.client,'HTTPSConnection',return_value=conn),self.assertRaises(h.Stop):h.download(h.INSTALLER_PATH,dest,h.INSTALLER_SHA,32*1024*1024)
  self.assertFalse(dest.exists());self.assertEqual(conn.request.call_count,1)
 def test_non200_and_incomplete_and_oversize_refused(self):
  for conn in (self.response(b'bad',302),self.response(b'bad',length='100'),self.response(b'bad',length=str(33*1024*1024))):
   dest=self.work/'file'
   with mock.patch.object(h.http.client,'HTTPSConnection',return_value=conn),self.assertRaises(h.Stop):h.download(h.INSTALLER_PATH,dest,h.INSTALLER_SHA,32*1024*1024)
   self.assertFalse(dest.exists());self.assertEqual(conn.request.call_count,1)
 def test_no_unpinned_url_and_preserve_preexisting_file(self):
  dest=self.work/'file';dest.write_bytes(b'original')
  with self.assertRaises(h.Stop):h.download('/other',dest,h.INSTALLER_SHA,32*1024*1024)
  with mock.patch.object(h.http.client,'HTTPSConnection',return_value=self.response(b'fake')),self.assertRaises(FileExistsError):h.download(h.INSTALLER_PATH,dest,h.INSTALLER_SHA,32*1024*1024)
  self.assertEqual(dest.read_bytes(),b'original')
 def test_cancellation_during_read_deletes_partial_only(self):
  dest=self.work/'file';conn=self.response(b'fake');conn.getresponse.return_value.read=mock.Mock(side_effect=h.Cancelled())
  with mock.patch.object(h.http.client,'HTTPSConnection',return_value=conn),self.assertRaises(h.Cancelled):h.download(h.INSTALLER_PATH,dest,h.INSTALLER_SHA,32*1024*1024)
  self.assertFalse(dest.exists());conn.close.assert_called_once()

class Sequence(Base):
 def run_sequence(self,fail=None,cancel=None,bad=None):
  self.existing();calls=[];self.calls=calls;c=FakeCommands(self.home)
  def run(args,cwd=None,env=None):
   args=list(map(str,args));stage='python' if 'python' in args else 'configure' if 'configure' in args else 'environment' if 'environment' in args else 'build';calls.append((stage,args,dict(env)))
   self.assertEqual(cwd,self.tree);self.assertEqual(env['MACH_BUILD_PYTHON_NATIVE_PACKAGE_SOURCE'],'pip');self.assertNotIn('SDKROOT',env)
   if fail==stage:raise subprocess.CalledProcessError(3,args)
   if cancel==stage:h._CANCEL=15;return
   if stage=='environment':
    data={'topsrcdir':str(self.tree),'topobjdir':str(self.tree/'obj-minis-gecko'),'mozconfig':{'path':str(self.config)},'substs':dict(RUSTC=env['RUSTC'],CARGO=env['CARGO'],RUSTC_VERSION=h.RUST,RUST_TARGET=h.TARGET,RUST_HOST_TARGET=h.host_for(env),**{k:'selected' for k in ('CC','CXX','HOST_CC','HOST_CXX','CBINDGEN','NODEJS')})}
    if bad:data['substs'].update(bad)
    Path(args[-1]).write_text(json.dumps(data))
  with mock.patch.object(h,'Commands',return_value=c):h.configured_build(self.work,self.tree,self.env,run)
  return calls
 def test_exact_same_env_and_one_sequence(self):
  calls=self.run_sequence();self.assertEqual([x[0] for x in calls],['python','configure','environment','build'])
  self.assertTrue(all(x[2]==calls[0][2] for x in calls));self.assertIn('--virtualenv',calls[0][1]);self.assertEqual(calls[-1][1][1:],['mach','build'])
  self.assertTrue((self.work/'host-tools/complete.json').exists());self.assertFalse((self.work/'host-tools/configure-environment.json').exists())
 def test_arm64_sequence_receipts_follow_selected_host(self):
  self.env['RUNNER_ARCH']='ARM64'
  with mock.patch.object(h.platform,'machine',return_value='arm64'):calls=self.run_sequence()
  self.assertEqual([s for s,a,e in calls],['python','configure','environment','build'])
  for name in ('ready.json','configured.json','complete.json'):
   self.assertEqual(json.loads((self.work/'host-tools'/name).read_text())['host'],h.HOST_ARM)
 def test_arm64_configure_with_intel_host_is_rejected_before_build(self):
  self.env['RUNNER_ARCH']='ARM64'
  with mock.patch.object(h.platform,'machine',return_value='arm64'),self.assertRaises(h.Stop):self.run_sequence(bad={'RUST_HOST_TARGET':h.HOST})
  self.assertNotIn('build',[s for s,a,e in self.calls])
 def test_failed_python_no_configure_build(self):
  with self.assertRaises(subprocess.CalledProcessError):self.run_sequence(fail='python')
  self.assertEqual([s for s,a,e in self.calls],['python']);self.assertFalse((self.work/'host-tools/complete.json').exists())
 def test_failed_configure_no_build(self):
  with self.assertRaises(subprocess.CalledProcessError):self.run_sequence(fail='configure')
  self.assertEqual([s for s,a,e in self.calls],['python','configure'])
 def test_failed_readback_no_build(self):
  with self.assertRaises(subprocess.CalledProcessError):self.run_sequence(fail='environment')
  self.assertNotIn('build',[s for s,a,e in self.calls])
 def test_configured_other_toolchain_no_build(self):
  with self.assertRaises(h.Stop):self.run_sequence(bad={'RUSTC':'/wrong/rustc'})
  self.assertNotIn('build',[s for s,a,e in self.calls])
 def test_configured_wrong_target_no_build(self):
  with self.assertRaises(h.Stop):self.run_sequence(bad={'RUST_TARGET':h.HOST})
  self.assertNotIn('build',[s for s,a,e in self.calls])
 def test_missing_other_tool_no_build(self):
  with self.assertRaises(h.Stop):self.run_sequence(bad={'CBINDGEN':None})
  self.assertNotIn('build',[s for s,a,e in self.calls])
 def test_late_cancelled_success_does_not_progress(self):
  with self.assertRaises(h.Cancelled):self.run_sequence(cancel='configure')
  self.assertEqual([s for s,a,e in self.calls],['python','configure']);self.assertFalse((self.work/'host-tools/complete.json').exists())
 def test_failed_build_does_not_publish_ready_engine(self):
  with self.assertRaises(subprocess.CalledProcessError):self.run_sequence(fail='build')
  self.assertEqual(sum(s=='build' for s,a,e in self.calls),1);self.assertFalse((self.work/'host-tools/complete.json').exists())
 def test_cancel_after_build_zero_not_success(self):
  with self.assertRaises(h.Cancelled):self.run_sequence(cancel='build')
  self.assertFalse((self.work/'host-tools/complete.json').exists())

class Processes(Base):
 def localenv(self):return {'PATH':os.defpath,'HOME':str(self.home),'PYTHONMALLOC':'malloc'}
 def test_real_success_and_nonzero_propagation_without_output_leak(self):
  c=h.Commands();code,text=c.run('local_python',[sys.executable,'-c','print("fixture-secret")'],self.localenv(),self.work)
  self.assertEqual(code,0);self.assertEqual(text.strip(),'fixture-secret');self.assertNotIn('fixture-secret',self.out.getvalue())
  with self.assertRaises(h.Stop):c.run('local_failure',[sys.executable,'-c','raise SystemExit(7)'],self.localenv(),self.work)
  self.assertEqual(c.events[-1]['exit'],7);self.assertEqual(len(c.events),2)
 def test_real_output_limit_kills_child(self):
  c=h.Commands()
  with mock.patch.object(h,'OUTPUT_LIMIT',1024),self.assertRaises(h.Stop):c.run('local_limit',[sys.executable,'-c','print("x"*100000)'],self.localenv(),self.work)
  self.assertEqual(c.events[-1]['reason'],'output_limit');self.assertIsNotNone(c.events[-1]['exit'])
 def test_real_timeout_kills_child(self):
  c=h.Commands()
  with self.assertRaises(h.Stop):c.run('local_timeout',[sys.executable,'-c','import time;time.sleep(60)'],self.localenv(),self.work,timeout=.4)
  self.assertEqual(c.events[-1]['reason'],'timeout');self.assertLess(c.events[-1]['exit'],0)
 def test_precancel_zero_actual_launch(self):
  h._CANCEL=15;c=h.Commands()
  with mock.patch.object(h.subprocess,'Popen',side_effect=AssertionError('must not launch')),self.assertRaises(h.Cancelled):c.run('local_cancel',[sys.executable,'-c','pass'],self.localenv(),self.work)
  self.assertEqual(c.events,[])
 def test_real_mach_runner_failure(self):
  with self.assertRaises(subprocess.CalledProcessError) as exc:h.mach_run([sys.executable,'-c','raise SystemExit(9)'],cwd=self.work,env=self.localenv())
  self.assertEqual(exc.exception.returncode,9)
 def test_real_signal_after_launch_cleans_group(self):
  # Exercise actual runner in isolated child; parent CI test never signals itself.
  script='import os,signal,sys;sys.path.insert(0,sys.argv[1]);import gecko_host_tools as h\ndef stop(s,f): h._CANCEL=s;raise h.Cancelled()\nsignal.signal(signal.SIGTERM,stop)\ntry: h.mach_run([sys.executable,"-c","import os,signal,time;os.kill(os.getppid(),signal.SIGTERM);time.sleep(60)"],env=dict(os.environ))\nexcept h.Cancelled: print("CANCELLED_AND_REAPED");sys.exit(23)\nsys.exit(90)'
  result=subprocess.run([sys.executable,'-B','-c',script,str(Path(h.__file__).parent)],env=self.localenv(),capture_output=True,text=True,timeout=20)
  self.assertEqual(result.returncode,23,result.stderr);self.assertIn('CANCELLED_AND_REAPED',result.stdout)

class Integration(Base):
 def test_real_entry_calls_new_helper_within_failure_preservation(self):
  source=Path(__file__).with_name('prepare_gecko_engine.py').read_text();tree=ast.parse(source)
  calls=[n for n in ast.walk(tree) if isinstance(n,ast.Call) and isinstance(n.func,ast.Name) and n.func.id=='configured_build'];self.assertEqual(len(calls),1)
  self.assertEqual([n.id for n in calls[0].args],['work','tree','env','mach_run'])
  self.assertIn('except BaseException:',source);self.assertNotIn("run(['rustup','target','add'",source)
  self.assertIn("'--enable-bootstrap'",source.replace('ac_add_options ',''));self.assertIn('--with-ios-sdk=',source);self.assertIn('--enable-ios-target=15.5',source)
 def test_cli_plan_and_unapproved_build_do_not_prepare(self):
  env={'PATH':os.defpath,'HOME':str(self.home),'PYTHONMALLOC':'malloc'}
  script=Path(__file__).with_name('prepare_gecko_engine.py')
  result=subprocess.run([sys.executable,'-B',str(script),'--plan-only'],env=env,capture_output=True,text=True,timeout=20)
  self.assertEqual(result.returncode,0,result.stderr);self.assertFalse(json.loads(result.stdout)['build_executed'])
  result=subprocess.run([sys.executable,'-B',str(script),'--build'],env=env,capture_output=True,text=True,timeout=20)
  self.assertNotEqual(result.returncode,0);self.assertIn('REFUSED',result.stderr)

class Additional(Base):
 def test_precancelled_sequence_never_resets_cancellation(self):
  h._CANCEL=15
  with mock.patch.object(h,'prepare_rust',side_effect=AssertionError('must not prepare')),self.assertRaises(h.Cancelled):h.configured_build(self.work,self.tree,self.env,lambda *a,**k:None)
 def test_reuse_all_new_state_private(self):
  self.existing();sel=self.prep()
  for key in ('CARGO_HOME','RUSTUP_HOME','MOZBUILD_STATE_PATH'):self.assertTrue(Path(sel['env'][key]).is_relative_to(self.work/'host-tools'))
 def test_required_python_probe_refuses_missing_and_wrong_packages(self):
  # Execute our own tiny readback script with synthetic modules, not Mozilla code.
  import types
  class V:
   def __init__(self,s):self.v=tuple(map(int,s.split('.')))
   def __le__(self,o):return self.v<=o.v
  mods={'zstandard':types.ModuleType('zstandard'),'taskgraph':types.ModuleType('taskgraph'),'packaging':types.ModuleType('packaging'),'packaging.version':types.ModuleType('packaging.version')};mods['packaging.version'].Version=V
  for tg,zstd,passed in [('24.1.1','0.25.0',True),('24.1.0','0.25.0',False),('24.1.1','0.26.0',False),('24.1.1','0.10.0',False)]:
   with self.subTest(tg=tg,zstd=zstd),mock.patch.dict(sys.modules,mods),mock.patch('importlib.metadata.version',side_effect=lambda n:tg if n=='taskcluster-taskgraph' else zstd):
    if passed:exec(h.PYTHON_CHECK,{})
    else:
     with self.assertRaises(AssertionError):exec(h.PYTHON_CHECK,{})
  with mock.patch.dict(sys.modules,{**mods,'taskgraph':None}),self.assertRaises(ModuleNotFoundError):exec(h.PYTHON_CHECK,{})
 def test_configure_readback_type_location_and_version_gates(self):
  self.existing();sel=self.prep();f=self.work/'config.json'
  base={'topsrcdir':str(self.tree),'topobjdir':str(self.tree/'obj-minis-gecko'),'mozconfig':{'path':str(self.config)},'substs':dict(RUSTC=sel['env']['RUSTC'],CARGO=sel['env']['CARGO'],RUSTC_VERSION=h.RUST,RUST_TARGET=h.TARGET,RUST_HOST_TARGET=sel['host'],**{k:'selected' for k in ('CC','CXX','HOST_CC','HOST_CXX','CBINDGEN','NODEJS')})}
  for key,value in [('topsrcdir','/wrong'),('topobjdir','/wrong'),('mozconfig',{'path':'/wrong'}),('substs',[]),('substs',{**base['substs'],'RUSTC_VERSION':'1.99.0'}),('substs',{**base['substs'],'RUST_HOST_TARGET':'aarch64-apple-darwin'})]:
   f.write_text(json.dumps({**base,key:value}))
   with self.subTest(key=key),self.assertRaises(h.Stop):h.configure_readback(f,sel,self.tree,self.config)
 def test_public_process_failure_categories_do_not_leak_output(self):
  c=h.Commands()
  with self.assertRaises(h.Stop):c.run('local_error',[sys.executable,'-c','print("checksum fixture-secret");raise SystemExit(7)'],{'PATH':os.defpath,'HOME':str(self.home)},self.work)
  self.assertEqual(c.events[-1]['failure_categories'],['checksum']);self.assertNotIn('fixture-secret',self.out.getvalue())

class RealFakeTool(Base):
 def test_real_subprocess_probe_preserves_exact_arguments_and_private_state(self):
  up,cargo,rh,root=self.existing()
  data={'root':str(root),'host':h.HOST,'target':h.TARGET,'version':h.RUST,'commit':h.RUST_COMMIT,'cargo':h.CARGO_COMMIT_PREFIX,'toolchain':h.TOOLCHAIN}
  code='#!'+sys.executable+'\n'+'''import os,sys,json
from pathlib import Path
d=DATA
a=sys.argv[1:];name=Path(sys.argv[0]).name;root=Path(d['root'])
assert os.environ.get('RUSTUP_AUTO_INSTALL')=='0'
if name=='rustup':
 if a==['--version']:print('rustup 1.29.0 (fixture)')
 elif a==['toolchain','list']:print(d['toolchain'])
 elif len(a)==4 and a[:3]==['which','--toolchain',d['toolchain']]:print(root/'bin'/a[3])
 elif a==['target','list','--installed','--toolchain',d['toolchain']]:print(d['host']+'\\n'+d['target'])
 else:raise SystemExit(88)
elif name in ('rustc','cargo') and a==['--version','--verbose']:
 print(name+' '+d['version']+' (fixture)\\nrelease: '+d['version']+'\\ncommit-hash: '+(d['commit'] if name=='rustc' else d['cargo'])+'\\nhost: '+d['host'])
elif name=='rustc' and a==['--print','sysroot']:print(root)
elif name=='rustc' and a[:3]==['--print','target-libdir','--target']:print(root/'lib/rustlib'/a[3]/'lib')
else:raise SystemExit(89)
'''.replace('DATA',repr(data),1)
  for p in (up,root/'bin/rustc',root/'bin/cargo',root/'bin/rustdoc'):p.write_text(code);p.chmod(0o700)
  commands=h.Commands();sel=h.prepare_rust(self.work,self.env,commands)
  self.assertEqual(sel['mode'],'reused_exact_complete');self.assertEqual(len(commands.events),12)
  self.assertTrue(all(x['exit']==0 for x in commands.events));self.assertEqual(sel['env']['RUSTC'],str(root/'bin/rustc'))
  for key in ('CARGO_HOME','RUSTUP_HOME'):self.assertTrue(Path(sel['env'][key]).is_relative_to(self.work/'host-tools'))

class PathAliases(Base):
 """Real disposable symlinks, not spelling substitution or mocked Path.resolve."""
 def alias_root(self):
  alias=self.root/'alias';alias.symlink_to(self.root,target_is_directory=True)
  self.assertTrue(alias.is_symlink());self.assertTrue(alias.samefile(self.root))
  return alias
 def assert_private_state(self,selection,work):
  # Assert the trusted canonical parent first. Resolving both sides of an
  # untrusted symlink alone could otherwise bless an escaped private home.
  trusted=Path(work).resolve(strict=True)/'host-tools'
  state=selection['state'];self.assertEqual(state,trusted)
  self.assertFalse(state.is_symlink());self.assertEqual(state.resolve(strict=True),trusted)
  for key,leaf in (('CARGO_HOME','cargo'),('RUSTUP_HOME','rustup'),('MOZBUILD_STATE_PATH','mozbuild')):
   with self.subTest(key=key):
    p=Path(selection['env'][key]);self.assertTrue(p.is_absolute())
    self.assertEqual(p,trusted/leaf);self.assertTrue(p.is_relative_to(trusted))
    # mozbuild is deliberately absent until configured_build, unlike homes.
    self.assertEqual(p.resolve(strict=leaf!='mozbuild'),trusted/leaf)
 def test_original_four_cases_under_real_directory_alias(self):
  physical=self.root/'physical-tmp';physical.mkdir();alias=self.root/'tmp-alias'
  alias.symlink_to(physical,target_is_directory=True)
  self.assertNotEqual(str(alias),str(physical));self.assertTrue(alias.samefile(physical))
  original=tempfile.TemporaryDirectory
  def create(*args,**kwargs):
   self.assertNotIn('dir',kwargs)
   return original(*args,dir=alias,**kwargs)
  cases=[Preparation('test_complete_existing_nonpath_tool_reused_without_install'),
         Preparation('test_installer_path_pins_and_private_environment'),
         Additional('test_reuse_all_new_state_private'),
         RealFakeTool('test_real_subprocess_probe_preserves_exact_arguments_and_private_state')]
  output=io.StringIO()
  with mock.patch.object(tempfile,'TemporaryDirectory',side_effect=create):
   result=unittest.TextTestRunner(stream=output,verbosity=2).run(unittest.TestSuite(cases))
  self.assertEqual(result.testsRun,4);self.assertEqual(result.skipped,[])
  self.assertTrue(result.wasSuccessful(),output.getvalue())
 def test_reuse_alias_input_keeps_canonical_tools_and_private_state(self):
  up,cargo,rh,root=self.existing();alias=self.alias_root();c=FakeCommands(self.home)
  env={**self.env,'HOME':str(alias/'home'),'MOZCONFIG':str(alias/'work/minis.mozconfig')}
  sel=h.prepare_rust(alias/'work',env,c)
  self.assertEqual(sel['mode'],'reused_exact_complete');self.assert_no_later(c)
  self.assertEqual(sel['root'],root.resolve(strict=True))
  for name in ('rustc','cargo','rustdoc'):
   self.assertEqual(sel['paths'][name],root/'bin'/name)
   self.assertTrue(sel['paths'][name].samefile(alias/'home/.rustup/toolchains'/h.TOOLCHAIN/'bin'/name))
  self.assert_private_state(sel,self.work)
 def test_install_alias_input_records_only_canonical_private_homes(self):
  alias=self.alias_root();c=FakeCommands(self.home);real_digest=h.digest
  def dl(path,dest,expected,limit):dest.write_bytes(b'fake installer or manifest')
  with mock.patch.object(h,'candidates',return_value=[]),mock.patch.object(h,'download',side_effect=dl),mock.patch.object(h,'digest',side_effect=lambda p:h.INSTALLER_SHA if Path(p).name=='rustup-init' else real_digest(p)):
   sel=h.prepare_rust(alias/'work',self.env,c)
  self.assertEqual(sel['mode'],'prepared_task_private');self.assert_private_state(sel,self.work)
  calls=[x for x in c.calls if x[0] in ('install_manager','install_toolchain')]
  self.assertEqual(len(calls),2)
  for stage,args,env in calls:
   for key,leaf in (('CARGO_HOME','cargo'),('RUSTUP_HOME','rustup')):
    self.assertEqual(Path(env[key]),self.work/'host-tools'/leaf)
  self.assertFalse((self.home/'.cargo').exists());self.assertFalse((self.home/'.rustup').exists())
 def test_probe_rejects_real_outside_and_same_prefix_tool_roots(self):
  up,cargo,rh,root=self.existing()
  for outside in (self.root/'outside/toolchain',rh/'toolchains-extra'/h.TOOLCHAIN):
   with self.subTest(outside=outside.name):
    tooltree(outside);self.assertFalse(outside.resolve(strict=True).is_relative_to(rh/'toolchains'))
    bad={'resolve_'+n:str(outside/'bin'/n)+'\n' for n in ('rustc','cargo','rustdoc')}
    c=FakeCommands(self.home,bad=bad)
    self.assertIsNone(h.probe(str(up),cargo,rh,h.clean_env(self.env),c,self.work))
    self.assertFalse(any(s in ('rustc_identity','install_manager','install_toolchain') for s,a,e in c.calls))
 def test_probe_rejects_toolchain_symlink_outside_selected_home(self):
  import shutil
  up,cargo,rh,root=self.existing();outside=tooltree(self.root/'outside/toolchain')
  shutil.rmtree(root);root.symlink_to(outside,target_is_directory=True)
  self.assertTrue(root.samefile(outside));self.assertFalse(root.resolve().is_relative_to(rh/'toolchains'))
  c=FakeCommands(self.home)
  self.assertIsNone(h.probe(str(up),cargo,rh,h.clean_env(self.env),c,self.work))
  self.assert_no_later(c)
 def test_probe_rejects_cargo_symlink_to_another_toolchain(self):
  up,cargo,rh,root=self.existing();other=tooltree(rh/'toolchains/B')
  link=root/'bin/cargo';link.unlink();link.symlink_to(other/'bin/cargo')
  self.assertTrue(link.samefile(other/'bin/cargo'))
  c=FakeCommands(self.home)
  self.assertIsNone(h.probe(str(up),cargo,rh,h.clean_env(self.env),c,self.work));self.assert_no_later(c)
 def test_private_state_assertion_rejects_outside_and_symlinked_homes(self):
  self.existing();sel=self.prep();self.assert_private_state(sel,self.work)
  outside=self.root/'outside';outside.mkdir()
  for path in (outside,self.work/'host-tools-extra/cargo'):
   hostile={**sel,'env':{**sel['env'],'CARGO_HOME':str(path)}}
   # Use a plain TestCase assertion context: helper subTests must not swallow
   # the intentional AssertionError as a nested failure in this test result.
   with mock.patch.object(self,'subTest',return_value=contextlib.nullcontext()):
    with self.assertRaises(AssertionError):self.assert_private_state(hostile,self.work)
  home=Path(sel['env']['CARGO_HOME']);home.rmdir();home.symlink_to(outside,target_is_directory=True)
  self.assertTrue(home.samefile(outside))
  with mock.patch.object(self,'subTest',return_value=contextlib.nullcontext()):
   with self.assertRaises(AssertionError):self.assert_private_state(sel,self.work)
 def test_preexisting_state_symlink_is_rejected_without_process_or_download(self):
  outside=self.root/'outside';outside.mkdir();state=self.work/'host-tools';state.symlink_to(outside,target_is_directory=True)
  c=FakeCommands(self.home)
  with mock.patch.object(h.subprocess,'Popen',side_effect=AssertionError('must not launch')) as launch,mock.patch.object(h,'download',side_effect=AssertionError('must not download')) as download:
   with self.assertRaisesRegex(h.Stop,'^host_preparation_already_attempted$'):self.prep(c)
  launch.assert_not_called();download.assert_not_called()
  self.assertEqual(c.calls,[]);self.assertEqual(list(outside.iterdir()),[])

if __name__=='__main__':unittest.main(verbosity=2)
