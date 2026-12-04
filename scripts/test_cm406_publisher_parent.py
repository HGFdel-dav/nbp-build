"""Publisher parent regression: actual Git headers, no cloud/credentials/IPA/device.
The expected parent is obtained independently of the production BASE constant.
A local sparse candidate has HEAD at its last failed parent, supplied by the
sealer only after comparing immutable push/cloud receipts. In CI HEAD is the
candidate itself; read its real commit header even when its parent is shallow.
Only private_delivery.context is substituted in the isolated header fixtures;
the production channel.gate performs its real git cat-file call unchanged.
"""
from pathlib import Path
import os
import re
import subprocess
import tempfile
import unittest
from unittest import mock
import cm406_channel as c
import cm406_private_delivery as d

ROOT=Path(__file__).resolve().parents[1]
SAFE={'PATH':os.defpath,'GIT_NO_LAZY_FETCH':'1','GIT_ALLOW_PROTOCOL':'',
      'GIT_CONFIG_NOSYSTEM':'1','GIT_CONFIG_GLOBAL':'/dev/null'}
OBSOLETE=('e6ca9076c27b7d37f485b21d07f48c686034dbb3',
          '9298049df299a8daa04e8f924564435c0ac2f3e0')


def git(root,*args,data=None):
    return subprocess.check_output(['git',*args],cwd=root,env=SAFE,
                                   input=data,stderr=subprocess.DEVNULL)


def independent_parent():
    head=git(ROOT,'rev-parse','HEAD').decode().strip()
    if not re.fullmatch('[0-9a-f]{40}',head):
        raise ValueError('unverified source HEAD')
    expected=os.environ.get('CM406_LOCAL_EXPECTED_PARENT')
    if expected is not None:
        if expected!=head:
            raise ValueError('local receipt parent differs from real view HEAD')
        return expected
    # Historical407 channel remains frozen; build408 does not acquire publication rights.
    historical='cd0dcba45a4bbca245e8c4db605d365135bb1676'
    header=git(ROOT,'cat-file','-p',historical).split(b'\n\n',1)[0]
    parents=[line[7:].decode() for line in header.splitlines() if line.startswith(b'parent ')]
    if len(parents)!=1 or not re.fullmatch('[0-9a-f]{40}',parents[0]):
        raise ValueError('source is not a one-parent approved repair')
    return parents[0]


class PublisherParent(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.expected=independent_parent()

    def setUp(self):
        legacy=mock.patch.object(d,'APP_ENV',{**d.APP_ENV,'APP_BUILD':'407','APP_IPA':'Minis-1.16-build407-iOS15.5.ipa'})
        legacy.start();self.addCleanup(legacy.stop)
        tmp=tempfile.TemporaryDirectory(prefix='cm406-header-test-');self.addCleanup(tmp.cleanup)
        self.repo=Path(tmp.name)
        git(self.repo,'init','--bare','-q')
        self.tree=git(self.repo,'hash-object','-w','-t','tree','--stdin',data=b'').decode().strip()

    def child(self,parents):
        raw=('tree '+self.tree+'\n'+''.join('parent '+p+'\n' for p in parents)+
             'author Fixture <fixture@example.invalid> 1 +0000\n'+
             'committer Fixture <fixture@example.invalid> 1 +0000\n\n'+
             'local fixture only\n').encode()
        return git(self.repo,'hash-object','-w','-t','commit','--stdin',data=raw).decode().strip()

    def env(self,sha):
        return {**d.APP_ENV,'CM_BUILD_ID':'b'*24,'CM_PROJECT_ID':c.APP,
                'CM_BRANCH':d.BRANCH,'CM_COMMIT':sha,'CM_REPO_SLUG':d.REPO,
                'CM_TRIGGER_SOURCE':'api',d.APPROVAL:c.PREFIX+sha}

    def gate(self,sha,changes=None):
        with mock.patch.object(d,'context',return_value=sha):
            return c.gate(self.repo,{**self.env(sha),**(changes or {})})

    def test_production_pin_matches_independent_real_source(self):
        self.assertEqual(c.BASE,self.expected,'publisher pin is stale, even if its fixture agrees')

    def test_actual_header_with_only_the_approved_parent_passes(self):
        sha=self.child([self.expected])
        # No parent object is installed: a shallow checkout must still be checked.
        q=subprocess.run(['git','cat-file','-e',self.expected],cwd=self.repo,env=SAFE,capture_output=True)
        self.assertNotEqual(q.returncode,0)
        self.assertEqual(self.gate(sha),sha)

    def test_valid_but_obsolete_parent_hashes_are_rejected(self):
        for parent in (*OBSOLETE,'0'*40):
            self.assertNotEqual(parent,self.expected)
            with self.subTest(parent=parent),self.assertRaisesRegex(ValueError,'approved 407 publisher revision'):
                self.gate(self.child([parent]))

    def test_no_parent_or_merge_with_extra_parent_is_rejected(self):
        for parents in ([],[self.expected,OBSOLETE[0]],[OBSOLETE[0],self.expected]):
            with self.subTest(parents=parents),self.assertRaisesRegex(ValueError,'approved 407 publisher revision'):
                self.gate(self.child(parents))

    def test_old_production_pin_mutant_rejects_the_real_next_candidate(self):
        sha=self.child([self.expected])
        with mock.patch.object(c,'BASE',OBSOLETE[0]),self.assertRaisesRegex(ValueError,'approved 407 publisher revision'):
            self.gate(sha)

    def test_parent_match_never_substitutes_job_or_commit_approval(self):
        sha=self.child([self.expected])
        for change in ({d.APPROVAL:c.PREFIX+'0'*40},{d.APPROVAL:''},
                       {'CM_PROJECT_ID':'wrong'},{'CM_TRIGGER_SOURCE':'schedule'},
                       {'CM_BRANCH':'main'},{'APP_BUILD':'408'},{'APP_PUBLISH_ALLOWED':'1'}):
            with self.subTest(change=change),self.assertRaises(ValueError):
                self.gate(sha,change)

    def test_local_expected_parent_is_checked_against_real_git_head(self):
        with mock.patch.dict(os.environ,{'CM406_LOCAL_EXPECTED_PARENT':'0'*40}),self.assertRaisesRegex(ValueError,'real view HEAD'):
            independent_parent()

if __name__=='__main__':unittest.main(verbosity=2)
