#!/usr/bin/env python3
"""Offline controller faults with fake cloud APIs; never reads real tokens or networks."""
from pathlib import Path
import copy,json,os,sys,tempfile,types,unittest
from unittest.mock import patch
import cloud_release_controller as c

HEAD='7'*40
ENV={'GITHUB_ACTIONS':'true','GITHUB_REPOSITORY':c.PRIVATE,'GITHUB_REPOSITORY_ID':c.PRIVATE_ID,'GITHUB_REF':c.REF,'GITHUB_WORKFLOW_REF':c.PRIVATE+'/'+c.WORKFLOW+'@'+c.REF,'GITHUB_EVENT_NAME':'workflow_dispatch','GITHUB_SHA':HEAD,'GITHUB_RUN_ID':'42','GITHUB_RUN_ATTEMPT':'1'}

def run(state='completed',conclusion='success'):
    return {'id':91,'run_attempt':1,'workflow_id':c.BUILD_WORKFLOW,'path':c.BUILD_PATH,'head_sha':HEAD,'head_branch':'main','event':'workflow_dispatch','repository':{'id':c.PUBLIC_ID},'head_repository':{'id':c.PUBLIC_ID},'status':state,'conclusion':conclusion,'display_title':'OpenMinis build '+c.request_id(ENV)}

class API:
    def __init__(self):self.calls=[];self.rows=[];self.run=run();self.waiting=[];self.dispatch_error=False;self.approval_error=False;self.jobs=[]
    def json(self,path):
        self.calls.append(('GET',path))
        if path=='':return {'id':c.PUBLIC_ID,'full_name':c.PUBLIC,'private':False}
        if path=='git/ref/heads/main':return {'object':{'sha':HEAD}}
        if path=='actions/workflows/'+str(c.BUILD_WORKFLOW):return {'id':c.BUILD_WORKFLOW,'path':c.BUILD_PATH,'state':'active'}
        if path.startswith('actions/workflows/') and '/runs?' in path:return {'total_count':len(self.rows),'workflow_runs':copy.deepcopy(self.rows)}
        if path=='actions/runs/91':return copy.deepcopy(self.run)
        if path.endswith('/pending_deployments'):return copy.deepcopy(self.waiting)
        if path.endswith('/jobs?per_page=100'):return {'total_count':len(self.jobs),'jobs':copy.deepcopy(self.jobs)}
        raise AssertionError('unexpected '+path)
    def dispatch(self,mode,ident):
        self.calls.append(('DISPATCH',mode,ident))
        if self.dispatch_error:raise RuntimeError('lost response')
        self.rows=[copy.deepcopy(self.run)]
    def approve_pending(self,rid,eid):
        self.calls.append(('APPROVE',rid,eid))
        if self.approval_error:raise RuntimeError('lost approval')

class ControllerTests(unittest.TestCase):
    def setUp(self):
        self.tmp=tempfile.TemporaryDirectory();self.out=Path(self.tmp.name)/'out';self.api=API()
        self.gate=patch.dict(sys.modules,{'cloud_release_candidate':types.SimpleNamespace(source_gate=lambda e:{'build':435,'version':'1.16','notes':'fixture'})});self.gate.start()
    def tearDown(self):self.gate.stop();self.tmp.cleanup()
    def start(self,**kw):return c.start(self.api,ENV,self.out,wait=lambda _:None,**kw)
    def receipt(self):return {'head':HEAD,'run_id':91,'attempt':1}
    def approval(self):
        self.api.run=run('waiting',None)
        self.api.waiting=[{'environment':{'id':c.BUILD_ENVIRONMENT,'name':'private-build'},'current_user_can_approve':True}]
        self.api.jobs=[{'name':'preflight-linux','run_id':91,'head_sha':HEAD,'conclusion':'success','status':'completed'},{'name':'build','run_id':91,'head_sha':HEAD,'conclusion':None,'status':'waiting'}]
        self.out.mkdir()
    def test_context_exact_private_identity(self):
        self.assertEqual(c.validate_context(ENV),HEAD)
        for key,value in [('GITHUB_ACTIONS','false'),('GITHUB_REPOSITORY',c.PUBLIC),('GITHUB_REPOSITORY_ID','1'),('GITHUB_REF','refs/heads/main'),('GITHUB_EVENT_NAME','pull_request'),('GITHUB_WORKFLOW_REF','other'),('GITHUB_SHA','x'*40),('GITHUB_RUN_ID','0'),('GITHUB_RUN_ATTEMPT','True')]:
            with self.subTest(key=key),self.assertRaises(ValueError):c.validate_context(dict(ENV,**{key:value}))
    def test_request_identifier_stable_but_attempt_specific(self):
        a=c.request_id(ENV);self.assertRegex(a,'^[a-f0-9]{32}$');self.assertEqual(a,c.request_id(dict(ENV)))
        self.assertNotEqual(a,c.request_id(dict(ENV,GITHUB_RUN_ATTEMPT='2')))
    def test_one_dispatch_exact_correlation(self):
        r=self.start();self.assertEqual(r['run_id'],91);self.assertEqual(r['attempt'],1)
        self.assertEqual(sum(x[0]=='DISPATCH' for x in self.api.calls),1)
        self.assertTrue((self.out/'DISPATCH.intent.json').is_file());self.assertTrue((self.out/'run.json').is_file())
    def test_lost_dispatch_response_is_not_retried(self):
        self.api.dispatch_error=True
        with self.assertRaises(RuntimeError):self.start()
        self.assertTrue((self.out/'DISPATCH.intent.json').exists());self.assertFalse((self.out/'DISPATCH.receipt.json').exists())
        self.assertEqual(sum(x[0]=='DISPATCH' for x in self.api.calls),1)
    def test_existing_any_build_prevents_new_dispatch(self):
        for state,conclusion in [('completed','success'),('completed','failure'),('queued',None)]:
            self.api.rows=[run(state,conclusion)]
            with self.subTest(state=state,conclusion=conclusion),self.assertRaises(ValueError):self.start()
        self.assertFalse(any(x[0]=='DISPATCH' for x in self.api.calls))
    def test_resume_success_never_dispatches(self):
        r=self.start(existing_id=91,existing_attempt=1);self.assertEqual(r['mode'],'resume-existing-no-build')
        self.assertFalse(any(x[0]=='DISPATCH' for x in self.api.calls))
    def test_resume_failed_wrong_attempt_or_head_refused(self):
        for change in [{'conclusion':'failure'},{'run_attempt':2},{'head_sha':'8'*40},{'event':'pull_request'},{'repository':{'id':1}}]:
            self.api.run=dict(run(),**change)
            with self.subTest(change=change),self.assertRaises(ValueError):self.start(existing_id=91,existing_attempt=1)
        self.assertFalse(any(x[0]=='DISPATCH' for x in self.api.calls))
    def test_unrelated_title_does_not_choose_other_build(self):
        original=self.api.dispatch
        def other(mode,ident):original(mode,ident);self.api.rows[0]['display_title']='another build'
        self.api.dispatch=other
        with self.assertRaises(ValueError):self.start()
        self.assertFalse((self.out/'run.json').exists())
    def test_duplicate_correlated_runs_refused(self):
        original=self.api.dispatch
        def duplicate(mode,ident):original(mode,ident);self.api.rows.append(dict(self.api.rows[0],id=92))
        self.api.dispatch=duplicate
        with self.assertRaises(ValueError):self.start()
    def test_no_visible_run_times_out_without_redispatch(self):
        self.api.dispatch=lambda mode,ident:self.api.calls.append(('DISPATCH',mode,ident))
        ticks=iter([0,121])
        with self.assertRaises(ValueError):self.start(clock=lambda:next(ticks))
        self.assertEqual(sum(x[0]=='DISPATCH' for x in self.api.calls),1)
    def test_approval_normal_environment_once(self):
        self.approval();self.assertTrue(c.approve(self.api,self.api.run,ENV,self.out))
        self.assertFalse(c.approve(self.api,self.api.run,ENV,self.out))
        self.assertEqual(sum(x[0]=='APPROVE' for x in self.api.calls),1)
    def test_wrong_environment_permission_or_job_prevents_approval(self):
        self.approval()
        for change in [{'environment':{'id':1,'name':'private-build'}},{'current_user_can_approve':False}]:
            original=self.api.waiting;self.api.waiting=[dict(original[0],**change)]
            with self.subTest(change=change),self.assertRaises(ValueError):c.approve(self.api,self.api.run,ENV,self.out)
            self.api.waiting=original
        self.api.jobs[0]['conclusion']='failure'
        with self.assertRaises(ValueError):c.approve(self.api,self.api.run,ENV,self.out)
        self.assertFalse(any(x[0]=='APPROVE' for x in self.api.calls))
    def test_lost_approval_is_not_retried(self):
        self.approval();self.api.approval_error=True
        with self.assertRaises(RuntimeError):c.approve(self.api,self.api.run,ENV,self.out)
        self.assertFalse(c.approve(self.api,self.api.run,ENV,self.out))
        self.assertEqual(sum(x[0]=='APPROVE' for x in self.api.calls),1)
    def test_successful_build_finishes_without_poll_wait(self):
        r=c.await_build(self.api,ENV,self.receipt(),self.out,wait=lambda _:self.fail('unneeded wait'))
        self.assertEqual(r['conclusion'],'success')
    def test_failure_cancel_or_attempt_change_never_rebuilds(self):
        for change in [{'conclusion':'failure'},{'conclusion':'cancelled'},{'run_attempt':2},{'head_sha':'8'*40}]:
            self.api.run=dict(run(),**change)
            with self.subTest(change=change),self.assertRaises(ValueError):c.await_build(self.api,ENV,self.receipt(),self.out,wait=lambda _:None)
        self.assertFalse(any(x[0] in ('DISPATCH','APPROVE') for x in self.api.calls))
    def test_wait_budget_ends_without_cancel_or_rebuild(self):
        self.api.run=run('queued',None);ticks=iter([0,2])
        with self.assertRaises(ValueError):c.await_build(self.api,ENV,self.receipt(),self.out,clock=lambda:next(ticks),wait=lambda _:None,max_seconds=1)
        self.assertFalse(any(x[0]=='DISPATCH' for x in self.api.calls))
    def test_private_key_file_permissions_and_no_value_in_name(self):
        path=c.private_key_file({'ORIGIN_IPA_RECIPIENT_KEY':'synthetic fixture, not a key'},self.tmp.name)
        self.assertEqual(path.stat().st_mode&0o777,0o600);self.assertNotIn('synthetic',path.name);path.unlink()
    def test_missing_receiver_key_fails_without_file(self):
        before=set(Path(self.tmp.name).iterdir())
        with self.assertRaises(ValueError):c.private_key_file({},self.tmp.name)
        self.assertEqual(before,set(Path(self.tmp.name).iterdir()))
    def test_candidate_error_cannot_call_publisher(self):
        fake=types.SimpleNamespace(recover_candidate=lambda *a:(_ for _ in ()).throw(ValueError('unverified bytes')))
        with patch.dict(sys.modules,{'cloud_release_candidate':fake}),patch.object(c.p,'publish') as pub:
            with self.assertRaises(ValueError):c.publish_existing(self.api,object(),ENV,self.receipt(),self.out,Path('/synthetic-key-path'))
        pub.assert_not_called()
    def test_complete_requires_online_verified_phase(self):
        fake=types.SimpleNamespace(recover_candidate=lambda *a:{'action':'publish-cloud-verified','env':ENV})
        with patch.dict(sys.modules,{'cloud_release_candidate':fake}),patch.object(c.p,'publish',return_value={'phase':'PUBLICATION_FAILED'}):
            with self.assertRaises(ValueError):c.publish_existing(self.api,object(),ENV,self.receipt(),self.out,Path('/synthetic-key-path'))
        self.assertFalse((self.out/'COMPLETE.json').exists())
    def test_cloud_success_records_no_phone_transfer(self):
        fake=types.SimpleNamespace(recover_candidate=lambda *a:{'action':'publish-cloud-verified','env':ENV})
        result={'phase':'PUBLISHED_PRIVATE_FEED_VERIFIED','build':435,'ipa_sha256':'a'*64,'ipa_bytes':100}
        with patch.dict(sys.modules,{'cloud_release_candidate':fake}),patch.object(c.p,'publish',return_value=result) as pub:
            self.assertEqual(c.publish_existing(self.api,object(),ENV,self.receipt(),self.out,Path('/synthetic-key-path')),result)
        pub.assert_called_once();out=json.loads((self.out/'COMPLETE.json').read_text());self.assertFalse(out['phone_transfer']);self.assertEqual(out['source_run'],91)

    def test_success_and_failure_both_clear_only_private_staging(self):
        def recover(*args):
            work=args[2];self.assertEqual(work.stat().st_mode&0o777,0o700)
            (work/'temporary.ipa').write_bytes(b'synthetic private data')
            return {'action':'publish-cloud-verified','env':ENV}
        fake=types.SimpleNamespace(recover_candidate=recover)
        result={'phase':'PUBLISHED_PRIVATE_FEED_VERIFIED','build':435,'ipa_sha256':'a'*64,'ipa_bytes':100}
        with patch.dict(sys.modules,{'cloud_release_candidate':fake}),patch.object(c.p,'publish',return_value=result):
            c.publish_existing(self.api,object(),ENV,self.receipt(),self.out,Path('/synthetic-key-path'))
        self.assertFalse((self.out/'candidate').exists());self.assertTrue((self.out/'COMPLETE.json').exists())
        with patch.dict(sys.modules,{'cloud_release_candidate':fake}),patch.object(c.p,'publish',side_effect=KeyboardInterrupt('cancel')):
            with self.assertRaises(KeyboardInterrupt):c.publish_existing(self.api,object(),ENV,self.receipt(),self.out,Path('/synthetic-key-path'))
        self.assertFalse((self.out/'candidate').exists())

if __name__=='__main__':unittest.main(verbosity=2)
