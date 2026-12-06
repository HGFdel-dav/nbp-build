"""Real temporary Git fixtures; not a product commit, cloud build, IPA or device test."""
from pathlib import Path
import contextlib,io,json,os,subprocess,tempfile,unittest
import verify_gecko_build_inputs_20261205 as v
class ExactInputs(unittest.TestCase):
 def setUp(self):
  temp=tempfile.TemporaryDirectory(prefix='gecko-input-fixture-');self.addCleanup(temp.cleanup);self.root=Path(temp.name)
  self.git('init','-q');self.git('config','user.name','Offline fixture');self.git('config','user.email','offline@example.invalid')
  self.install({'plain.txt':('100644',b'original'),'run.sh':('100755',b'#!/bin/sh\nexit 0\n')})
 def git(self,*args,data=None):return subprocess.check_output(['git',*args],cwd=self.root,env=v.SAFE,input=data,stderr=subprocess.DEVNULL)
 def install(self,files,parent=None):
  rows={}
  for name,(mode,data) in files.items():
   f=self.root/name;f.parent.mkdir(parents=True,exist_ok=True);f.write_bytes(data);f.chmod(int(mode[-3:],8));rows[name]={'mode':mode,'kind':'blob','git_blob':self.git('hash-object','-w','--stdin',data=data).decode().strip()}
  self.manifest={'schema':1,'base':v.BASE,'build':415,'files':rows,'excluded_manifest_path':v.MANIFEST}
  f=self.root/v.MANIFEST;f.parent.mkdir(parents=True,exist_ok=True);f.write_text(json.dumps(self.manifest));self.git('add','.');self.tree=self.git('write-tree').decode().strip();self.advance(parent or v.BASE)
 def advance(self,parent):
  raw=('tree '+self.tree+'\nparent '+parent+'\nauthor Fixture <offline@example.invalid> 1 +0000\ncommitter Fixture <offline@example.invalid> 1 +0000\n\nnot a product commit\n').encode()
  self.head=self.git('hash-object','-w','-t','commit','--stdin',data=raw).decode().strip();self.git('update-ref','refs/heads/test',self.head);self.git('symbolic-ref','HEAD','refs/heads/test')
 def verify(self):
  with contextlib.redirect_stdout(io.StringIO()):return v.verify(self.root,self.head)
 def test_exact_tree_and_clean_files_pass(self):self.assertEqual(self.verify(),2)
 def test_wrong_selected_commit_refused(self):
  with self.assertRaisesRegex(ValueError,'HEAD mismatch'):v.verify(self.root,'f'*40)
 def test_actual_wrong_parent_refused(self):
  self.advance('a'*40)
  with self.assertRaisesRegex(ValueError,'one-parent'):self.verify()
 def test_dirty_tracked_bytes_refused(self):
  (self.root/'plain.txt').write_text('edited')
  with self.assertRaisesRegex(ValueError,'dirty tracked'):self.verify()
 def test_dirty_executable_mode_refused(self):
  (self.root/'run.sh').chmod(0o644)
  with self.assertRaisesRegex(ValueError,'dirty tracked'):self.verify()
 def test_untracked_source_refused(self):
  (self.root/'extra.swift').write_text('extra')
  with self.assertRaisesRegex(ValueError,'untracked'):self.verify()
 def test_manifest_omission_in_real_committed_tree_refused(self):
  self.manifest['files'].pop('plain.txt');(self.root/v.MANIFEST).write_text(json.dumps(self.manifest));self.git('add','.');self.tree=self.git('write-tree').decode().strip();self.advance(v.BASE)
  with self.assertRaisesRegex(ValueError,'source tree differs'):self.verify()
 def test_wrong_recorded_mode_refused(self):
  self.manifest['files']['run.sh']['mode']='100644';(self.root/v.MANIFEST).write_text(json.dumps(self.manifest));self.git('add','.');self.tree=self.git('write-tree').decode().strip();self.advance(v.BASE)
  with self.assertRaisesRegex(ValueError,'source tree differs'):self.verify()
 def test_wrong_recorded_blob_refused(self):
  self.manifest['files']['run.sh']['git_blob']='b'*40;(self.root/v.MANIFEST).write_text(json.dumps(self.manifest));self.git('add','.');self.tree=self.git('write-tree').decode().strip();self.advance(v.BASE)
  with self.assertRaisesRegex(ValueError,'source tree differs'):self.verify()
 def test_stale_or_preexisting_engine_refused(self):
  f=self.root/'deps/GeckoBrowser/Engine/dist/XUL';f.parent.mkdir(parents=True);f.write_text('unbound');self.git('config','status.showUntrackedFiles','no')
  with self.assertRaises(ValueError):self.verify()
if __name__=='__main__':unittest.main(verbosity=2)
