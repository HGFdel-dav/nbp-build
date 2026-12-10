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
  self.manifest={'schema':1,'base':v.BASE,'build':424,'files':rows,'excluded_manifest_path':v.MANIFEST}
  f=self.root/v.MANIFEST;f.parent.mkdir(parents=True,exist_ok=True);f.write_text(json.dumps(self.manifest));self.git('add','.');self.tree=self.git('write-tree').decode().strip();self.advance(parent or v.PARENT)
 def advance(self,parent):
  raw=('tree '+self.tree+'\nparent '+parent+'\nauthor Fixture <offline@example.invalid> 1 +0000\ncommitter Fixture <offline@example.invalid> 1 +0000\n\nnot a product commit\n').encode()
  self.head=self.git('hash-object','-w','-t','commit','--stdin',data=raw).decode().strip();self.git('update-ref','refs/heads/test',self.head);self.git('symbolic-ref','HEAD','refs/heads/test')
 def verify(self):
  with contextlib.redirect_stdout(io.StringIO()):return v.verify(self.root,self.head)
 def test_exact_tree_and_clean_files_pass(self):self.assertEqual(self.verify(),2)
 def test_wrong_selected_commit_refused(self):
  with self.assertRaisesRegex(ValueError,'HEAD mismatch'):v.verify(self.root,'f'*40)
 def test_original_reviewed_base_is_not_accepted_as_direct_parent(self):
  self.advance(v.BASE)
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
 def test_current_c165_fix_commit_is_accepted_as_exact_direct_parent(self):
  self.advance('5aefcc0b9b77af1dd61a92c6c00e387fdf363080')
  self.assertEqual(self.verify(),2)
 def test_previous_local_fix_commit_is_not_accepted_as_direct_parent(self):
  self.advance('d33d6df8cdd22f1b26ed14a8c0af0bbf924aa2d5')
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
 def test_intermediate_repair_commit_is_not_accepted_as_direct_parent(self):
  self.advance('fa0ae8a6f764728e17f9b36cfec299e0ac9c82d2')
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
 def test_new_inserted_commit_after_pin_is_refused_even_with_pin_as_ancestor(self):
  raw=('tree '+self.tree+'\nparent '+v.PARENT+'\nauthor Fixture <offline@example.invalid> 1 +0000\ncommitter Fixture <offline@example.invalid> 1 +0000\n\ninserted unreviewed commit\n').encode()
  inserted=self.git('hash-object','-w','-t','commit','--stdin',data=raw).decode().strip()
  self.advance(inserted)
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
 def test_wrong_selected_parent_refused(self):
  self.advance('a'*40)
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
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
  self.manifest['files'].pop('plain.txt');(self.root/v.MANIFEST).write_text(json.dumps(self.manifest));self.git('add','.');self.tree=self.git('write-tree').decode().strip();self.advance(v.PARENT)
  with self.assertRaisesRegex(ValueError,'source tree differs'):self.verify()
 def test_wrong_recorded_mode_refused(self):
  self.manifest['files']['run.sh']['mode']='100644';(self.root/v.MANIFEST).write_text(json.dumps(self.manifest));self.git('add','.');self.tree=self.git('write-tree').decode().strip();self.advance(v.PARENT)
  with self.assertRaisesRegex(ValueError,'source tree differs'):self.verify()
 def test_wrong_recorded_blob_refused(self):
  self.manifest['files']['run.sh']['git_blob']='b'*40;(self.root/v.MANIFEST).write_text(json.dumps(self.manifest));self.git('add','.');self.tree=self.git('write-tree').decode().strip();self.advance(v.PARENT)
  with self.assertRaisesRegex(ValueError,'source tree differs'):self.verify()
 def test_stale_or_preexisting_engine_refused(self):
  f=self.root/'deps/GeckoBrowser/Engine/dist/XUL';f.parent.mkdir(parents=True);f.write_text('unbound');self.git('config','status.showUntrackedFiles','no')
  with self.assertRaises(ValueError):self.verify()
 def commit_manifest(self):
  (self.root/v.MANIFEST).write_text(json.dumps(self.manifest));self.git('add','.');self.tree=self.git('write-tree').decode().strip();self.advance(v.PARENT)
 def test_424_identity_is_pinned_to_actual_pushed_logfix_parent(self):
  self.assertEqual(v.BASE,'d847cdd6cafb2c6d9e4aca157ce6de320f81c282')
  self.assertEqual(v.PARENT,'5aefcc0b9b77af1dd61a92c6c00e387fdf363080')
  self.assertEqual(v.MANIFEST,'scripts/gecko-build-inputs-424.json')
 def test_previous_413_and_415_parents_are_refused(self):
  for parent in ('709fb9ade21e786df07b6e5bfe7ca25041f96f77','08a3c8399985cff2c0c58ce8d45286bc8819c0f7'):
   with self.subTest(parent=parent):
    self.advance(parent)
    with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
 def test_merge_parent_is_refused(self):
  self.advance(v.PARENT+'\nparent '+'a'*40)
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
 def test_previous_combined_416_manifest_and_parent_refused(self):
  self.advance('8a13609f8c1e9c133ff4c9c4c5c772112518546e')
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
  self.manifest['build']=416;self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_previous_417_manifest_and_parent_refused(self):
  self.advance('c053b83f68602a760ba588e5d8a9975e1feb27da')
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
  self.manifest['build']=417;self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_previous_418_manifest_and_parent_refused(self):
  self.advance('4e81092587425fcb3f1b3caea09e7c3bffbb95d2')
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
  self.manifest['build']=418;self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_previous_419_manifest_and_parent_refused(self):
  self.advance('cbfbe1f416774d137c4a85220969be9afb8026a2')
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
  self.manifest['build']=419;self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_previous_420_manifest_and_parent_refused(self):
  self.advance('af9f95cf1fbb2942162da5378d69639ba365c405')
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
  self.manifest['build']=420;self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_previous_421_manifest_and_parent_refused(self):
  self.advance('3b2edd3f9c2897442cbf1e640e0b024060b6676d')
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
  self.manifest['build']=421;self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_previous_422_manifest_and_parent_refused(self):
  self.advance('7d605b13784e5e8ba8bf4a4b3cae4fa23581fcea')
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
  self.manifest['build']=422;self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_previous_423_manifest_and_parent_refused(self):
  self.advance('4d8e2004fa8465f44a616eba625bc76ae6cae65d')
  with self.assertRaisesRegex(v.InputRefusal,'pinned reviewed repair commit'):self.verify()
  self.manifest['build']=423;self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_previous_build_415_manifest_refused(self):
  self.manifest['build']=415;self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_manifest_cannot_keep_old_parent_declaration(self):
  self.manifest['base']='709fb9ade21e786df07b6e5bfe7ca25041f96f77';self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_manifest_cannot_exclude_old_415_filename(self):
  self.manifest['excluded_manifest_path']='scripts/gecko-build-inputs-415.json';self.commit_manifest()
  with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_build_type_not_coerced(self):
  for value in ('424',True,424.0,None):
   with self.subTest(value=value):
    self.manifest['build']=value;self.commit_manifest()
    with self.assertRaisesRegex(v.InputRefusal,'invalid build input declaration'):self.verify()
 def test_five_changed_logfix_files_require_updated_blob_records(self):
  names=('cm406_driver.py','nbp_private_entry.py','nbp_private_evidence.py','test_nbp_private_entry.py','test_nbp_private_evidence.py')
  files={'plain.txt':('100644',b'original'),'run.sh':('100755',b'#!/bin/sh\nexit 0\n')}
  files.update({'scripts/'+name:('100644',b'old log fixture '+name.encode()) for name in names})
  self.install(files);self.assertEqual(self.verify(),7)
  for name in names:(self.root/'scripts'/name).write_bytes(b'changed log fixture '+name.encode())
  self.git('add','.');self.tree=self.git('write-tree').decode().strip();self.advance(v.PARENT)
  with self.assertRaisesRegex(v.InputRefusal,'source tree differs'):self.verify()
  for name in names:
   path='scripts/'+name;self.manifest['files'][path]['git_blob']=self.git('hash-object','--no-filters',path).decode().strip()
  self.commit_manifest();self.assertEqual(self.verify(),7)
if __name__=='__main__':unittest.main(verbosity=2)
