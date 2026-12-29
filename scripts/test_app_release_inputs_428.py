#!/usr/bin/env python3
"""Offline committed-input contract fixtures, no actual Git commits/network/builds.
The production verifier is exercised against explicit synthetic git responses.
"""
import contextlib,hashlib,io,json,os,tempfile,unittest
from pathlib import Path
from unittest import mock
import verify_app_release_inputs as verify

class Inputs(unittest.TestCase):
    def exercise(self,build=428,*,mutation=None):
        head=hashlib.sha1(b'synthetic-current').hexdigest();parent=hashlib.sha1(b'synthetic-parent').hexdigest()
        source='src/ios/Synthetic.swift';blob=hashlib.sha1(b'synthetic-blob').hexdigest()
        manifest_path=f'scripts/app-build-inputs-{build}.json'
        entry={'mode':'100644','kind':'blob','git_blob':blob}
        manifest={'schema':1,'build':build,'parent':parent,'excluded_manifest_path':manifest_path,'files':{source:dict(entry)}}
        dirty=b'';untracked=b'';parents=[head,parent];actual=[(source,entry),(manifest_path,{'mode':'100644','kind':'blob','git_blob':hashlib.sha1(b'manifest').hexdigest()})]
        if mutation=='wrong-parent':parents=[head,head]
        elif mutation=='merge-parent':parents.append(head)
        elif mutation=='dirty':dirty=b'changed'
        elif mutation=='untracked':untracked=b'rogue.swift\0'
        elif mutation=='wrong-blob':actual[0]=(source,dict(entry,git_blob=head))
        elif mutation=='missing-lock':actual=actual[:1]
        elif mutation=='unknown-field':manifest['unsafe']=True
        elif mutation=='wrong-self-path':manifest['excluded_manifest_path']='different'
        elif mutation=='declared-extra':manifest['files']['rogue.swift']=dict(entry)
        elif mutation=='bad-mode':actual[0]=(source,dict(entry,mode='120000'))
        def git(*args):
            if args==('rev-parse','HEAD'):return (head+'\n').encode()
            if args==('rev-list','--parents','-n','1',head):return (' '.join(parents)+'\n').encode()
            if args==('ls-tree','-r','-z',head):return b''.join((e['mode']+' '+e['kind']+' '+e['git_blob']+'\t'+name+'\0').encode() for name,e in actual)
            if args and args[0]=='diff':return dirty
            if args and args[0]=='ls-files':return untracked
            raise AssertionError('unexpected fake git operation: '+str(args))
        with tempfile.TemporaryDirectory(prefix='inputs428-fixture-') as folder:
            root=Path(folder);s=root/'scripts';s.mkdir()
            (s/'app-release.json').write_text(json.dumps({'build':build}))
            (root/manifest_path).write_text(json.dumps(manifest))
            with mock.patch.object(verify,'ROOT',root),mock.patch.object(verify,'git',git),mock.patch.dict(os.environ,{'GITHUB_ACTIONS':'false'}),contextlib.redirect_stdout(io.StringIO()) as out:
                verify.verify()
            return out.getvalue()
    def test_428_exact_contract(self):
        self.assertIn('build=428 files=1',self.exercise())
    def test_prior427_contract_not_removed(self):
        self.assertIn('build=427 files=1',self.exercise(427))
    def test_429_exact_contract(self):
        self.assertIn('build=429 files=1',self.exercise(429))
    def test_430_exact_contract(self):
        self.assertIn('build=430 files=1',self.exercise(430))
    def test_431_mcp_exact_contract(self):
        self.assertIn('build=431 files=1',self.exercise(431))
    def test_432_batch_exact_contract(self):
        self.assertIn('build=432 files=1',self.exercise(432))
    def test_433_backup_userask_exact_contract(self):
        self.assertIn('build=433 files=1',self.exercise(433))
    def test_434_compaction_perf_exact_contract(self):
        self.assertIn('build=434 files=1',self.exercise(434))
    def test_435_cloud_handoff_exact_contract(self):
        self.assertIn('build=435 files=1',self.exercise(435))
    def test_436_priority_six_exact_contract(self):
        self.assertIn('build=436 files=1',self.exercise(436))
    def test_438_exact_contract(self):
        self.assertIn('build=438 files=1',self.exercise(438))
    def test_unreviewed_builds_denied(self):
        for b in [True,'430',0,-1,2**53]:
            with self.subTest(build=b),self.assertRaises(ValueError):self.exercise(b)
    def test_parent_tree_and_clean_guards_unchanged(self):
        for name in ['wrong-parent','merge-parent','dirty','untracked','wrong-blob','missing-lock','unknown-field','wrong-self-path','declared-extra','bad-mode']:
            with self.subTest(mutation=name),self.assertRaises(ValueError):self.exercise(mutation=name)
if __name__=='__main__':unittest.main(verbosity=2)
