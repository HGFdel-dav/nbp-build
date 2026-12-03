"""Offline tests: real pinned source bytes, fake compiler/process results. Not Swift execution."""
from pathlib import Path
import contextlib,io,json,plistlib,subprocess,tempfile,unittest
from unittest import mock
import cm406_nio155 as n
FIX=Path(__file__).with_name('fixtures')/'cm406_nio155'

class TestNIO155(unittest.TestCase):
 def setUp(self):
  self.temp=tempfile.TemporaryDirectory();self.addCleanup(self.temp.cleanup);self.d=Path(self.temp.name)
  self.root=self.d/'nio';self.folder=self.root/n.DIRECTORY;self.folder.mkdir(parents=True)
  self.original=(FIX/'_TinyArray.swift').read_bytes()
  for name in n.HASHES:(self.folder/name).write_bytes((FIX/name).read_bytes())
  self.receipt=self.d/'receipt.json';self.sdk=self.d/'iPhoneOS15.5.sdk';self.sdk.mkdir();(self.sdk/'SDKSettings.plist').write_bytes(plistlib.dumps({'Version':'15.5'}))
  self.mac=self.d/'MacOSX.sdk';self.mac.mkdir();self.swift=self.d/'swiftc';self.swift.touch()
  self.env={'MINIS_IOS_SDK':str(self.sdk)};self.calls=[];self.failure=None
 def fake_run(self,args,env):
  a=list(map(str,args));self.calls.append(a);out='';err='';rc=0
  if a[0]=='git':
   if 'rev-parse' in a:out=(('a'*40) if self.failure=='revision' else n.REVISION)+'\n'
   elif 'status' in a:out=(' M '+n.DIRECTORY+'/_TinyArray.swift\n') if (self.folder/'_TinyArray.swift').read_bytes()!=self.original else ''
   else:self.fail('unexpected git operation')
  elif a[0]=='/usr/bin/xcrun':out=str(self.swift if '--find' in a else self.mac)+'\n'
  elif '-typecheck' in a:
   self.assertIn(str(self.sdk),a);self.assertEqual(a[a.index('-target')+1],'arm64-apple-ios12.0')
   self.assertEqual(len([s for s in a if s.endswith('.swift')]),3)
   before=any('/before/' in s for s in a)
   if before:
    rc=1;err="protocol 'Sequence' does not have primary associated types\nprotocol 'IteratorProtocol' does not have primary associated types"
    if self.failure=='no-negative':rc=0;err=''
    if self.failure=='wrong-negative':err='unrelated failure'
   elif self.failure=='device':rc=1;err='synthetic device compiler failure'
  elif '-o' in a:
   self.assertIn(str(self.mac),a)
   if self.failure=='host-compile':rc=1;err='synthetic host compiler failure'
  elif a[0].endswith('/probe'):
   out='remove-throw []\nPASS TinyArray behavior offline fixture\n'
   if self.failure=='host-run':rc=1;err='synthetic runtime failure'
   if self.failure=='mismatch' and '/after/' in a[0]:out='changed\n'+out
  else:self.fail('unexpected subprocess '+str(a))
  return subprocess.CompletedProcess(a,rc,out,err)
 def prepare(self):
  with mock.patch.object(n.platform,'system',return_value='Darwin'),mock.patch.object(n.platform,'machine',return_value='arm64'),mock.patch.object(n,'run',side_effect=self.fake_run),contextlib.redirect_stdout(io.StringIO()),contextlib.redirect_stderr(io.StringIO()):n.prepare(self.root,self.receipt,self.env)
 def verify(self):
  with mock.patch.object(n,'run',side_effect=self.fake_run),contextlib.redirect_stdout(io.StringIO()):n.verify(self.root,self.receipt,self.env)
 def test_exact_upstream_input_and_seven_declarations(self):
  self.assertEqual(len(n.REPLACEMENTS),7);actual=n.adapt(self.original).decode()
  for old,new in n.REPLACEMENTS:self.assertEqual(actual.count(new),1);self.assertNotIn(old,actual)
  for old,new in reversed(n.REPLACEMENTS):actual=actual.replace(new,old)
  self.assertEqual(actual.encode(),self.original)
 def test_bodies_attributes_and_licence_are_byte_identical(self):
  changed=n.adapt(self.original).decode().splitlines();original=self.original.decode().splitlines();self.assertEqual(len(changed),len(original))
  differences=[(a,b) for a,b in zip(original,changed) if a!=b];self.assertEqual(len(differences),7)
  self.assertEqual(changed[:100],original[:100]);self.assertIn('throws where S.Element == Result<Element, E>',n.adapt(self.original).decode())
 def test_unknown_original_is_rejected(self):
  for raw in (self.original+b'\n',self.original.replace(b'try iterator.next()',b'iterator.next()'),b''):
   with self.subTest(size=len(raw)),self.assertRaises(ValueError):n.adapt(raw)
 def test_already_adapted_is_not_silently_reapplied(self):
  with self.assertRaises(ValueError):n.adapt(n.adapt(self.original))
 def test_other_module_source_drift_stops(self):
  (self.folder/'Heap.swift').write_bytes(b'changed')
  with self.assertRaises(ValueError):self.prepare()
  self.assertEqual((self.folder/'_TinyArray.swift').read_bytes(),self.original);self.assertFalse(self.receipt.exists())
 def test_symlink_source_refused(self):
  path=self.folder/'_TinyArray.swift';path.unlink();path.symlink_to(FIX/'_TinyArray.swift')
  with self.assertRaises(ValueError):n.read_inputs(self.root)
 def test_wrong_revision_refused_before_compiling(self):
  self.failure='revision'
  with self.assertRaises(ValueError):self.prepare()
  self.assertFalse(any('-typecheck' in a for a in self.calls))
 def test_full_mock_pipeline_only_applies_after_success(self):
  self.prepare();self.verify();self.assertEqual((self.folder/'_TinyArray.swift').read_bytes(),n.adapt(self.original))
  self.assertEqual(len([a for a in self.calls if '-typecheck' in a]),2)
  self.assertEqual(len([a for a in self.calls if a[0].endswith('/probe')]),2)
 def test_every_native_failure_leaves_checkout_original(self):
  for failure in ['no-negative','wrong-negative','device','host-compile','host-run','mismatch']:
   with self.subTest(failure=failure):
    self.failure=failure
    with self.assertRaises(ValueError):self.prepare()
    self.assertEqual((self.folder/'_TinyArray.swift').read_bytes(),self.original);self.assertFalse(self.receipt.exists())
 def test_wrong_sdk_refused(self):
  (self.sdk/'SDKSettings.plist').write_bytes(plistlib.dumps({'Version':'26.0'}))
  with self.assertRaises(ValueError):self.prepare()
  self.assertFalse(any('-typecheck' in a for a in self.calls))
 def test_private_credential_refused(self):
  self.env['OPENMINIS_PRIVATE_ARTIFACT_TOKEN']='synthetic-test-only'
  with self.assertRaises(ValueError):self.prepare()
  self.assertFalse(any('-typecheck' in a for a in self.calls))
 def test_verify_refuses_reverted_source(self):
  self.prepare();(self.folder/'_TinyArray.swift').write_bytes(self.original)
  with self.assertRaises(ValueError):self.verify()
 def test_verify_refuses_tampered_result(self):
  self.prepare();good=self.receipt.read_bytes()
  for k,v in [('revision','f'*40),('device_typecheck','SKIP'),('host_equivalence','SKIP'),('adapted_sha256','f'*64),('source_sha256',{}),('sdk','/wrong'),('schema',0)]:
   with self.subTest(field=k):
    r=json.loads(good);r[k]=v;self.receipt.write_text(json.dumps(r))
    with self.assertRaises(ValueError):self.verify()
 def test_no_fake_local_native_success(self):
  with mock.patch.object(n.platform,'system',return_value='Linux'),self.assertRaises(ValueError):n.prepare(self.root,self.receipt,self.env)
 def test_receipt_failure_restores_original(self):
  write=Path.write_text
  def broken(p,*a,**kw):
   if p==self.receipt:raise OSError('synthetic receipt error')
   return write(p,*a,**kw)
  with mock.patch.object(Path,'write_text',broken),self.assertRaises(OSError):self.prepare()
  self.assertEqual((self.folder/'_TinyArray.swift').read_bytes(),self.original);self.assertFalse(self.receipt.exists())

 def test_cancel_after_write_restores_original(self):
  with mock.patch.object(n,'verify',side_effect=KeyboardInterrupt),self.assertRaises(KeyboardInterrupt):self.prepare()
  self.assertEqual((self.folder/'_TinyArray.swift').read_bytes(),self.original);self.assertFalse(self.receipt.exists())
 def test_cancel_before_write_never_changes_checkout(self):
  def cancelled(args,env):
   if '-typecheck' in args:raise KeyboardInterrupt
   return self.fake_run(args,env)
  with mock.patch.object(n.platform,'system',return_value='Darwin'),mock.patch.object(n.platform,'machine',return_value='arm64'),mock.patch.object(n,'run',side_effect=cancelled),self.assertRaises(KeyboardInterrupt):n.prepare(self.root,self.receipt,self.env)
  self.assertEqual((self.folder/'_TinyArray.swift').read_bytes(),self.original);self.assertFalse(self.receipt.exists())

 def test_upstream_clean_cache_is_noop(self):
  before=(self.folder/'_TinyArray.swift').stat().st_mtime_ns
  with mock.patch.object(n,'run',side_effect=self.fake_run):n.upstream(self.root,self.env,True);n.upstream(self.root,self.env)
  self.assertEqual((self.folder/'_TinyArray.swift').stat().st_mtime_ns,before)
 def test_upstream_only_exact_known_adapter_is_undone(self):
  (self.folder/'_TinyArray.swift').write_bytes(n.adapt(self.original))
  with mock.patch.object(n,'run',side_effect=self.fake_run):
   with self.assertRaises(ValueError):n.upstream(self.root,self.env)
   n.upstream(self.root,self.env,True);n.upstream(self.root,self.env)
  self.assertEqual((self.folder/'_TinyArray.swift').read_bytes(),self.original)
 def test_upstream_unknown_modification_is_never_overwritten(self):
  raw=n.adapt(self.original)+b'\n// unknown edit\n';(self.folder/'_TinyArray.swift').write_bytes(raw)
  with mock.patch.object(n,'run',side_effect=self.fake_run),self.assertRaises(ValueError):n.upstream(self.root,self.env,True)
  self.assertEqual((self.folder/'_TinyArray.swift').read_bytes(),raw)
 def test_restore_cancel_before_replace_preserves_original_cache(self):
  raw=n.adapt(self.original);(self.folder/'_TinyArray.swift').write_bytes(raw)
  with mock.patch.object(n,'run',side_effect=self.fake_run),mock.patch.object(n.os,'replace',side_effect=KeyboardInterrupt),self.assertRaises(KeyboardInterrupt):n.upstream(self.root,self.env,True)
  self.assertEqual((self.folder/'_TinyArray.swift').read_bytes(),raw)
  self.assertEqual(sorted(p.name for p in self.folder.iterdir()),sorted(n.HASHES))
 def test_restore_postcheck_failure_rolls_back_only_own_write(self):
  raw=n.adapt(self.original);(self.folder/'_TinyArray.swift').write_bytes(raw)
  def check(root,env,patched=False):
   if not patched:raise ValueError('synthetic postcheck failure')
  with mock.patch.object(n,'check_checkout',side_effect=check),self.assertRaises(ValueError):n.upstream(self.root,self.env,True)
  self.assertEqual((self.folder/'_TinyArray.swift').read_bytes(),raw)
 def test_restore_real_git_worktree(self):
  # Exercise real Git status/diff behavior, not the fake compiler runner.
  import os
  env={'PATH':os.environ['PATH'],'HOME':str(self.d),'GIT_CONFIG_NOSYSTEM':'1','GIT_CONFIG_GLOBAL':'/dev/null','GIT_AUTHOR_NAME':'Fixture','GIT_AUTHOR_EMAIL':'fixture@example.invalid','GIT_COMMITTER_NAME':'Fixture','GIT_COMMITTER_EMAIL':'fixture@example.invalid'}
  def git(*args):return subprocess.check_output(['git','-C',str(self.root),*args],env=env).decode().strip()
  git('init','-q');git('add','.');git('commit','-qm','isolated fixture');revision=git('rev-parse','HEAD')
  (self.folder/'_TinyArray.swift').write_bytes(n.adapt(self.original))
  with mock.patch.object(n,'REVISION',revision):
   n.upstream(self.root,env,True);n.upstream(self.root,env)
   self.assertEqual(git('status','--porcelain'),'')
   (self.folder/'Heap.swift').write_bytes(b'unknown')
   with self.assertRaises(ValueError):n.upstream(self.root,env,True)
  self.assertEqual((self.folder/'Heap.swift').read_bytes(),b'unknown')

if __name__=='__main__':unittest.main(verbosity=2)
