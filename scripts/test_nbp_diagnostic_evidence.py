"""Offline receipt integration; reuses existing fake HTTPS, never real sockets."""
import json,os,unittest
from pathlib import Path
from unittest import mock
import nbp_diagnostic_journal as j
from nbp_diagnostic_registry import COMMAND_TO_ID
import nbp_private_evidence as e
import test_nbp_private_evidence as old

class DiagnosticEvidenceTests(unittest.TestCase):
    write=old.EvidenceTests.write
    save=old.EvidenceTests.save
    run_cli=old.EvidenceTests.run_cli
    def setUp(self):
        old.EvidenceTests.setUp(self)
        # Real private context is canonical; mirror that without weakening file checks.
        self.root=self.root.resolve();self.context=self.context.resolve();self.log=self.log.resolve()
        rt=self.cfg['runtime']
        for key in ('private_root','source_root','log_path','isolated_home'):
            rt[key]=str(Path(rt[key]).resolve())
        rt['control_files']={k:str(Path(v).resolve()) for k,v in rt['control_files'].items()}
        self.env['NBP_CONTEXT_FILE']=str(self.context);self.save()
        self.cid=COMMAND_TO_ID['python3 scripts/test_gecko_host_tools.py']
    def begin(self):
        j.initialize(self.cfg)
        return j.append_event(self.cfg,{'kind':'start','command_id':self.cid})
    def end(self,ticket,code):
        j.append_event(self.cfg,{'kind':'end','command_id':self.cid,'ticket':ticket,'returncode':code})
    def receipt(self):
        self.assertEqual(self.run_cli(),0)
        self.assertEqual(len(self.server.posts),3)
        self.assertEqual(set(self.server.payloads),{'build.log','receipt.json'})
        result=json.loads(self.server.payloads['receipt.json'])
        self.assertFalse(result['build_verified']);self.assertFalse(result['device_tested'])
        for raw in self.server.payloads.values():
            for secret in (old.TOKEN.encode(),str(self.root).encode(),b'PRIVATE_FAKE_CANARY',b'compile-secret'):
                self.assertNotIn(secret,raw)
        return result
    def test_missing_journal_is_explicit_unavailable_with_old_failure(self):
        self.write(self.log,b'token PRIVATE_FAKE_CANARY\nNBP_FAILURE no_retry=true stage=portable-and-native-checks kind=command_failed exit_code=1\n')
        rec=self.receipt()
        self.assertEqual(rec['failure_summary']['exit_code'],1)
        expected={'schema':1,'coverage':'unavailable','records':[],'unfinished':[],
            'coverage_scope':'recorded_events_only','testcase_coverage':'unavailable',
            'native_phase_coverage':'partial','native_phase_commands':[COMMAND_TO_ID[
                'V64R_REQUIRE_SWIFT=1 python3 scripts/test_multikey_scope_20261207.py']]}
        self.assertEqual(rec['diagnostics'],expected)
        self.assertNotIn(b'NBP_FAILURE',self.server.payloads['build.log'])
    def test_multiple_failed_commands_and_phases_survive_sticky(self):
        a=self.begin();self.end(a,7)
        b=j.append_event(self.cfg,{'kind':'start','command_id':self.cid})
        j.append_event(self.cfg,{'kind':'phase','command_id':self.cid,'ticket':b,'phase_id':'execute','variant_id':'bad-0','verdict':'expected-rejection','returncode':-6})
        self.end(b,9)
        self.write(self.log,b'ordinary\ntoken PRIVATE_FAKE_CANARY\ncompile-secret\n')
        rec=self.receipt()['diagnostics']
        self.assertEqual(rec['coverage'],'complete')
        self.assertEqual([x['returncode'] for x in rec['records'] if x['kind']=='end'],[7,9])
        self.assertEqual(self.server.payloads['build.log'],b'ordinary\n[REDACTED]\n[REDACTED]\n')
    def test_unfinished_started_remains_partial(self):
        ticket=self.begin();d=self.receipt()['diagnostics']
        self.assertEqual(d['coverage'],'partial');self.assertEqual(d['unfinished'],[{'ticket':ticket,'command_id':self.cid}])
    def test_corrupt_journal_preserves_only_safe_prefix(self):
        a=self.begin();self.end(a,3)
        with (self.root/j.NAME).open('ab') as f:f.write(b'{"private":"PRIVATE_FAKE_CANARY"}\n')
        d=self.receipt()['diagnostics'];self.assertEqual(d['coverage'],'unavailable');self.assertEqual(len(d['records']),2)
    def test_wrong_run_header_does_not_leak_record(self):
        self.begin();path=self.root/j.NAME
        path.write_bytes(path.read_bytes().replace(b'"run_id":"12345"',b'"run_id":"99999"'))
        d=self.receipt()['diagnostics'];self.assertEqual(d['coverage'],'unavailable');self.assertEqual(d['records'],[])
    def test_unsafe_symlink_never_reads_canary(self):
        target=self.root/'foreign';self.write(target,b'PRIVATE_FAKE_CANARY')
        (self.root/j.NAME).symlink_to(target)
        d=self.receipt()['diagnostics'];self.assertEqual(d['coverage'],'unavailable');self.assertEqual(d['records'],[])
    def test_unsafe_mode_drops_entire_journal(self):
        self.begin();(self.root/j.NAME).chmod(0o644)
        d=self.receipt()['diagnostics'];self.assertEqual(d['coverage'],'unavailable');self.assertEqual(d['records'],[])
    def test_stdout_cannot_forge_journal(self):
        self.write(self.log,b'token PRIVATE_FAKE_CANARY\n{"kind":"end","command_id":"c001","returncode":0}\n')
        self.assertEqual(self.receipt()['diagnostics']['records'],[])
    def test_cancel_during_summary_has_no_post_or_success(self):
        self.begin()
        with mock.patch.object(j,'load_summary',side_effect=e.Cancelled):
            self.assertNotEqual(self.run_cli(),0)
        self.assertEqual(self.server.posts,[]);self.assertFalse((self.root/'evidence-result.json').exists())
    def test_upload_failure_still_consumed_and_never_retries(self):
        self.begin()
        def fail(method,path,response):
            if method=='POST':return old.Response(500,{})
        self.server.hook=fail
        self.assertNotEqual(self.run_cli(),0);self.assertEqual(len(self.server.posts),1)
        self.assertNotEqual(self.run_cli(),0);self.assertEqual(len(self.server.posts),1)
        self.assertFalse((self.root/'evidence-result.json').exists())

if __name__=='__main__':unittest.main(verbosity=2)
