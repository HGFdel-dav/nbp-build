"""Real local files plus fake two-draft HTTPS; never real network."""
import copy,json,stat,unittest
from unittest import mock
import nbp_private_evidence as e
import nbp_delivery_status as status
import nbp_evidence_note as note
import nbp_diagnostic_journal as journal
from nbp_diagnostic_registry import COMMAND_TO_ID
import test_nbp_private_evidence as old

class MultiServer(old.Server):
    def __init__(self,case):
        super().__init__(case);self.aux=None;self.aux_hook=None
    def handle(self,host,method,path,body,headers):
        if method=='POST' and path==e.RELEASES and isinstance(body,bytes):
            p=json.loads(body)
            if p['tag_name'].startswith(e.FAILURE_PREFIX):
                self.case.assertEqual(host,'api.github.com')
                self.case.assertEqual(headers['Authorization'],'Bearer '+old.TOKEN)
                self.case.assertTrue((self.case.root/'delivery-failure-intent.json').is_file())
                self.case.assertEqual(stat.S_IMODE((self.case.root/'delivery-failure-intent.json').stat().st_mode),0o600)
                self.case.assertIsNone(self.aux)
                self.calls.append((host,method,path));self.posts.append(path)
                self.aux=dict(id=1900,url='https://api.github.com'+e.RELEASES+'/1900',
                    draft=True,prerelease=True,published_at=None,tag_name=p['tag_name'],name=p['name'],
                    target_commitish=p['target_commitish'],body=p['body'],assets=[])
                r=old.Response(201,copy.deepcopy(self.aux))
                return self.aux_hook(r) if self.aux_hook else r
        r=super().handle(host,method,path,body,headers)
        if self.aux is not None and method=='GET' and path.startswith(e.PAGE):
            rows=json.loads(r.raw);rows.append(copy.deepcopy(self.aux));r=old.Response(200,rows)
        return r

class RetentionTests(unittest.TestCase):
    write=old.EvidenceTests.write
    save=old.EvidenceTests.save
    run_cli=old.EvidenceTests.run_cli
    def setUp(self):
        old.EvidenceTests.setUp(self);self.server=MultiServer(self)
    def local(self):return json.loads((self.root/'delivery-failure.json').read_text())
    def no_success(self):self.assertFalse((self.root/'evidence-result.json').exists())
    def fail_intent(self,callback=None):
        real=e.new_record
        def call(fd,name,obj):
            if name=='evidence-intent-02.json':
                if callback:callback()
                raise OSError(28,'PRIVATE_CANARY')
            return real(fd,name,obj)
        return mock.patch.object(e,'new_record',side_effect=call)
    def unchanged(self,saved,oldrows):
        self.assertEqual(self.server.release,saved);self.assertEqual(self.server.old,oldrows)
        for text in [self.server.aux['body']] if self.server.aux else []:
            for secret in ('PRIVATE_CANARY',old.TOKEN,str(self.root),'https://'):
                self.assertNotIn(secret,text)
    def test_normal_and_failed_command_are_in_create_body_before_assets(self):
        journal.initialize(self.cfg);cid=COMMAND_TO_ID['python3 scripts/test_nbp_diagnostic_journal.py']
        t=journal.append_event(self.cfg,{'kind':'start','command_id':cid})
        journal.append_event(self.cfg,{'kind':'end','command_id':cid,'ticket':t,'returncode':7})
        self.assertEqual(self.run_cli(),0)
        v=note.validate_body(self.server.created_payload['body'])
        self.assertEqual(v['schema'],2);self.assertEqual(v['command']['command_id'],cid)
        self.assertEqual(v['command']['returncode'],7);self.assertEqual(v['delivery']['state'],'unconfirmed_at_creation')
        self.assertIsNone(self.server.aux);self.assertFalse((self.root/'delivery-failure.json').exists())
    def test_local_intent_error_has_one_independent_private_note(self):
        snapshots=[]
        def snap():snapshots.append((copy.deepcopy(self.server.release),copy.deepcopy(self.server.old)))
        with self.fail_intent(snap):self.assertEqual(self.run_cli(),1)
        self.no_success();v=self.local();self.assertEqual(v['delivery']['step'],'asset_intent')
        self.assertEqual(v['delivery']['errno'],28);self.assertIsNotNone(self.server.aux)
        self.assertTrue(status.validate_failure_body(self.server.aux['body']))
        self.assertEqual(len(self.server.posts),2);self.assertEqual(self.server.assets,{})
        self.unchanged(*snapshots[0]);self.assertTrue((self.root/'delivery-failure-result.json').exists())
        before=list(self.server.calls);self.assertEqual(self.run_cli(),1);self.assertEqual(self.server.calls,before)
    def test_readback_http_after_ack_is_retained_without_reupload(self):
        fired=[]
        def hook(m,p,r):
            if m=='GET' and '/assets/901' in p and not fired:
                fired.append(1);return old.Response(503,{'private':'PRIVATE_CANARY'})
        self.server.hook=hook;self.assertEqual(self.run_cli(),1);self.no_success()
        self.assertEqual(self.local()['delivery']['http_status'],503)
        self.assertEqual(self.local()['delivery']['step'],'asset_readback')
        self.assertIsNotNone(self.server.aux);self.assertEqual(len(self.server.assets),1)
        self.assertEqual(sum('?name=build.log' in x for x in self.server.posts),1)
    def test_unknown_create_never_arms_second_write(self):
        def hook(m,p,r):
            if m=='POST' and p==e.RELEASES:raise OSError(5,'PRIVATE_CANARY')
        self.server.hook=hook;self.assertEqual(self.run_cli(),1);self.no_success()
        self.assertEqual(len(self.server.posts),1);self.assertIsNone(self.server.aux)
        self.assertEqual(self.local()['delivery']['step'],'create_request')
    def test_unknown_asset_after_server_commit_is_not_adopted(self):
        def hook(m,p,r):
            if m=='POST' and '?name=build.log' in p:raise TimeoutError('PRIVATE_CANARY')
        self.server.hook=hook;self.assertEqual(self.run_cli(),1);self.no_success()
        self.assertEqual(len(self.server.assets),1);self.assertIsNone(self.server.aux)
        self.assertEqual(self.local()['delivery']['kind'],'timeout')
        before=list(self.server.calls);self.assertEqual(self.run_cli(),1);self.assertEqual(before,self.server.calls)
    def test_http_error_on_asset_is_still_unknown_no_remote_rescue(self):
        def hook(m,p,r):
            if m=='POST' and '?name=build.log' in p:return old.Response(502,{'private':'PRIVATE_CANARY'})
        self.server.hook=hook;self.assertEqual(self.run_cli(),1)
        self.assertEqual(self.local()['delivery']['http_status'],502);self.assertIsNone(self.server.aux)
    def test_create_response_body_mismatch_prevents_arming(self):
        def hook(m,p,r):
            if m=='POST' and p==e.RELEASES:
                v=json.loads(r.raw);v['body']='FOREIGN';return old.Response(201,v)
        self.server.hook=hook;self.assertEqual(self.run_cli(),1);self.no_success()
        self.assertIsNone(self.server.aux);self.assertEqual(self.local()['delivery']['step'],'create_response')
    def test_late_context_head_body_and_publication_fail_closed(self):
        for what in ('context','head','body','published'):
            # Fresh fixture per subcase, because retries are deliberately consumed.
            case=RetentionTests('test_normal_and_failed_command_are_in_create_body_before_assets');case.setUp()
            try:
                def change():
                    if what=='context':case.cfg['runtime']['build_status']='unknown';case.save()
                    elif what=='head':case.server.branch='f'*40
                    elif what=='body':case.server.release['body']='FOREIGN'
                    else:case.server.release.update(draft=False,published_at='fixture')
                with case.fail_intent(change):self.assertEqual(case.run_cli(),1)
                self.assertIsNone(case.server.aux);case.no_success()
            finally:case.doCleanups()
    def test_cleanup_error_cannot_overwrite_cancel_and_start_new_note(self):
        real=e.os.unlink
        def unlink(name,*args,**kw):
            if name=='evidence-redacted.log':raise OSError(5,'PRIVATE_CANARY')
            return real(name,*args,**kw)
        def hook(m,p,r):
            if m=='POST' and '?name=build.log' in p:raise e.Cancelled()
        self.server.hook=hook
        with mock.patch.object(e.os,'unlink',side_effect=unlink):self.assertEqual(self.run_cli(),130)
        self.assertIsNone(self.server.aux);self.assertFalse((self.root/'delivery-failure.json').exists())
    def test_build_cancelled_and_timeout_add_no_failure_record_or_note(self):
        for state in ('cancelled','timeout'):
            case=RetentionTests('test_normal_and_failed_command_are_in_create_body_before_assets');case.setUp()
            try:
                case.cfg['runtime']['build_status']=state;case.save()
                with case.fail_intent():self.assertEqual(case.run_cli(),1)
                self.assertIsNone(case.server.aux);self.assertFalse((case.root/'delivery-failure.json').exists())
            finally:case.doCleanups()
    def test_aux_unknown_result_is_consumed_not_replayed(self):
        def fail(_r):raise TimeoutError('PRIVATE_CANARY')
        self.server.aux_hook=fail
        with self.fail_intent():self.assertEqual(self.run_cli(),1)
        self.assertIsNotNone(self.server.aux);self.no_success()
        self.assertFalse((self.root/'delivery-failure-result.json').exists())
        before=list(self.server.calls);self.assertEqual(self.run_cli(),1);self.assertEqual(before,self.server.calls)
    def test_aux_client_cannot_upload_or_patch(self):
        api=e.GitHub(old.TOKEN,e.FAILURE_PREFIX+old.SHA+'-12345-1',mock.Mock(side_effect=AssertionError('no request')))
        for method,path in [('POST',e.RELEASES+'/900/assets?name=build.log'),('PATCH',e.RELEASES+'/900'),('DELETE',e.RELEASES+'/900')]:
            with self.assertRaises(e.Refused):api.request(method,path,b'',0,'application/json')
    def test_schema1_remains_readable_and_schema2_rejects_canary(self):
        from nbp_early_diagnostic import EarlyTrace
        legacy=note.render('failed',None,EarlyTrace().summary());self.assertEqual(note.validate_body(legacy)['schema'],1)
        cmd={'coverage':'complete','state':'failed','command_id':'PRIVATE_CANARY','ticket':1,'returncode':1}
        with self.assertRaises(note.Invalid):note.render('failed',None,EarlyTrace().summary(),cmd)

    def test_final_body_drift_during_second_asset_prevents_success(self):
        def hook(m,p,r):
            if m=='POST' and '?name=receipt.json' in p:self.server.release['body']='FOREIGN'
        self.server.hook=hook
        self.assertEqual(self.run_cli(),1);self.no_success();self.assertIsNone(self.server.aux)
    def test_first_transport_errno_survives_close_error(self):
        class Broken:
            def request(self,*a,**kw):raise OSError(28,'PRIVATE_CANARY')
            def close(self):raise OSError(5,'PRIVATE_CANARY')
        api=e.GitHub(old.TOKEN,e.PREFIX+old.SHA+'-12345-1',lambda *a,**k:Broken())
        with self.assertRaises(OSError) as caught:api.request('GET',e.BASE)
        self.assertEqual(caught.exception.errno,28)
    def test_aux_cancel_and_close_error_remains_130(self):
        real=self.server.connect
        class Broken:
            def request(self,*a,**kw):
                e._signal_cancelled=True
                raise e.Cancelled()
            def close(self):raise OSError(5,'PRIVATE_CANARY')
        def connect(host,**kw):
            if (self.root/'delivery-failure-intent.json').exists():return Broken()
            return real(host,**kw)
        with mock.patch.object(e,'_signal_cancelled',False),mock.patch.object(self.server,'connect',side_effect=connect),self.fail_intent():
            self.assertEqual(self.run_cli(),130)
        self.assertIsNone(self.server.aux);self.assertFalse((self.root/'delivery-failure-result.json').exists())

    def test_create_response_rejection_retains_201_numeric_status(self):
        def hook(m,p,r):
            if m=='POST' and p==e.RELEASES:
                obj=json.loads(r.raw);obj['body']='FOREIGN';return old.Response(201,obj)
        self.server.hook=hook;self.assertEqual(self.run_cli(),1)
        self.assertEqual(self.local()['delivery']['http_status'],201)
        self.assertEqual(self.local()['delivery']['kind'],'validation')
        self.assertIsNone(self.server.aux)
    def test_close_cancellation_is_not_swallowed_by_original_os_error(self):
        class Broken:
            def request(self,*a,**kw):raise OSError(28,'PRIVATE_CANARY')
            def close(self):raise e.Cancelled()
        api=e.GitHub(old.TOKEN,e.PREFIX+old.SHA+'-12345-1',lambda *a,**k:Broken())
        with self.assertRaises(e.Cancelled):api.request('GET',e.BASE)
    def test_connections_are_closed_on_success_and_expected_absence(self):
        closed=[]
        real=self.server.connect
        def connect(*args,**kw):
            conn=real(*args,**kw)
            conn.close=lambda:closed.append(1)
            return conn
        api=e.GitHub(old.TOKEN,e.PREFIX+old.SHA+'-12345-1',connect)
        api.request('GET',e.BASE)
        self.assertIs(api.request('GET',e.TAG_REF+api.tag),e.ABSENT)
        self.assertEqual(len(closed),2)

if __name__=='__main__':unittest.main(verbosity=2)
