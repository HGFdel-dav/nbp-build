"""Local-only fixtures: no GitHub, Codemagic, credentials, IPA build or device."""
from pathlib import Path
import contextlib,json,os,tempfile,unittest
from unittest import mock
import app_release as p
import app_publication_policy as policy
import cm406_channel as c
import cm406_driver as driver
import cm406_private_delivery as d
SHA='9'*40
class ChannelTests(unittest.TestCase):
    def setUp(self):
        # The 407 publisher is retained history, not permission for build408.
        patcher=mock.patch.object(d,'APP_ENV',{**d.APP_ENV,'APP_BUILD':'407','APP_IPA':'Minis-1.16-build407-iOS15.5.ipa'})
        patcher.start();self.addCleanup(patcher.stop)
    def env(self):return {**d.APP_ENV,'CM_BUILD_ID':'b'*24,'CM_PROJECT_ID':c.APP,'CM_BRANCH':d.BRANCH,'CM_COMMIT':SHA,'CM_REPO_SLUG':d.REPO,'CM_TRIGGER_SOURCE':'api',d.APPROVAL:c.PREFIX+SHA,d.SECRET:'fixture-only'}
    def test_exact_job_guard(self):
        with mock.patch.object(d,'context',return_value=SHA),mock.patch('subprocess.check_output',return_value=('tree '+SHA+'\nparent '+c.BASE+'\nauthor test\n\nfixture').encode()):
            self.assertEqual(c.gate(Path('.'),self.env()),SHA)
            for changes in ({d.APPROVAL:'static-only:'+SHA},{d.APPROVAL:c.PREFIX+'0'*40},{'CM_PROJECT_ID':'bad'},{'CM_BUILD_ID':''},{'CM_TRIGGER_SOURCE':'schedule'},{'APP_PUBLISH_ALLOWED':'1'},{'APP_BUILD':'408'},{'CM_BRANCH':'main'}):
                with self.subTest(changes=list(changes)),self.assertRaises(ValueError): c.gate(Path('.'),{**self.env(),**changes})
        with mock.patch.object(d,'context',return_value=SHA),mock.patch('subprocess.check_output',return_value=b'parent bad\n\n'):
            with self.assertRaises(ValueError):c.gate(Path('.'),self.env())
    def test_driver_distinguishes_approved_draft_and_channel(self):
        env={**self.env(),'MINIS_GECKO_COMPAT_BUILD':'1'}
        with self.assertRaises(ValueError):driver.guard(env,SHA)
        driver.guard({**env,d.APPROVAL:'static-only:'+SHA},SHA)
        for x in ('publish','',c.PREFIX+'0'*40):
            with self.assertRaises(ValueError):driver.guard({**env,d.APPROVAL:x},SHA)
    def test_channel_frozen_and_untouched_if_any_pin_differs(self):
        raw=b'old verified manifest';rd={'id':c.RID,'tag_name':'beta-latest','draft':False,'assets':[]};
        with mock.patch.object(c,'OLD_HASH',c.hashlib.sha256(raw).hexdigest()):
            for bad in ('none','private','ref','tag','release','live-id','old-build','digest','partial','immutable'):
                h=mock.Mock();h.api.return_value={'ref':p.BRANCH,'object':{'type':'commit','sha':SHA if bad!='ref' else 'a'*40}};h.tag.return_value={'sha':c.TAG if bad!='tag' else 'a'*40}
                if bad=='private':h.require_private.side_effect=ValueError('public')
                r={**rd,'id':c.RID if bad!='release' else 0,'immutable':bad=='immutable','assets':[{'name':'update-build407.transaction.json'}] if bad=='partial' else []}
                with mock.patch.object(p,'live',return_value=(r,{'id':c.OLD_ID if bad!='live-id' else 0},raw if bad!='digest' else b'wrong',{'build':406 if bad!='old-build' else 407})):
                    with self.subTest(case=bad):
                        if bad=='none':c.incumbent(h,SHA)
                        else:
                            with self.assertRaises(ValueError):c.incumbent(h,SHA)
                        h.upload.assert_not_called();h.rename.assert_not_called()
    def test_policy_does_not_unlock_generic_publication_or_other_builds(self):
        with tempfile.TemporaryDirectory() as tmp,mock.patch.object(p,'ROOT',Path(tmp)),mock.patch.object(c,'candidate',return_value=('verified','manifest',SHA)) as work:
            dr=Path(tmp)/'scripts';dr.mkdir();m=dr/'app-release-validation-only.json';
            for version in (406,407,408):
                m.write_text(json.dumps({'build':version,'mode':'build-verify-only','publication_allowed':False}));
                with self.subTest(v=version):
                    if version==407:self.assertEqual(policy.authorize(c.ACTION,{'action':c.ACTION})[2],SHA)
                    else:
                        with self.assertRaises(ValueError):policy.authorize(c.ACTION,{'action':c.ACTION})
                for action,req in [('publish',None),('resume',None),(c.ACTION,{'action':c.ACTION,'manifest':{}})]:
                    with self.assertRaises(ValueError):policy.authorize(action,req)
            self.assertEqual(work.call_count,1)
    def test_bad_ipa_is_not_seen_by_live_mutator(self):
        with mock.patch.object(c,'gate',return_value=SHA),mock.patch.object(d,'regular',return_value=contextlib.nullcontext(None)),mock.patch.object(d,'assets',side_effect=d.Stop('bad test IPA')),mock.patch.object(c,'incumbent') as channel:
            with self.assertRaises(d.Stop):c.candidate()
            channel.assert_not_called()
if __name__=='__main__':unittest.main(verbosity=2)
