"""Create-time safe notes only; fakeHTTPS, no metadata update/retry or real network."""
import copy,json,unittest,ast
from pathlib import Path
from unittest import mock
import nbp_private_evidence as e
import nbp_evidence_note as note
from nbp_early_diagnostic import EarlyTrace,PHASES
import test_nbp_private_evidence as old

class Peer(old.Server):
 def __init__(self,case):
  super().__init__(case)
  self.reject_asset='build.log';self.failure=None;self.unknown_create=False
  self.reject_callback=None;self.asset_attempts=[]
 def handle(self,host,method,path,body,headers):
  self.case.assertIn(method,('GET','POST'),'NO metadata update allowed')
  if method=='POST' and '?name=' in path and path.rsplit('=',1)[1]==self.reject_asset:
   self.calls.append((host,method,path));self.posts.append(path);self.asset_attempts.append(path)
   self.case.assertTrue((self.case.root/('evidence-intent-%02d.json'%len(self.posts))).exists())
   if self.reject_callback:self.reject_callback()
   if self.failure is not None:raise self.failure
   return old.Response(503,{'error':'PRIVATE_CANARY'})
  result=super().handle(host,method,path,body,headers)
  if self.unknown_create and method=='POST' and path==e.RELEASES:raise OSError('PRIVATE_CANARY')
  return result

class CreateNoteTests(unittest.TestCase):
 write=old.EvidenceTests.write
 save=old.EvidenceTests.save
 run_cli=old.EvidenceTests.run_cli
 def setUp(self):
  old.EvidenceTests.setUp(self);self.server=Peer(self)
  self.write(self.log,b'token PRIVATE_CANARY\nNBP_EARLY phase=entry.host state=begin kind=none exit_code=none errno=none\nNBP_EARLY phase=entry.host state=fail kind=os_error exit_code=none errno=13\nNBP_FAILURE no_retry=true stage=preflight kind=unexpected_error\n')
 def stopped(self,code=1):
  self.assertEqual(self.run_cli(),code)
  self.assertFalse((self.root/'evidence-result.json').exists())
  self.assertFalse((self.root/'evidence-note-intent.json').exists())
  self.assertFalse((self.root/'evidence-note-result.json').exists())
  self.assertTrue(all(x[1] in ('GET','POST') for x in self.server.calls))
 def value(self):
  body=self.server.release['body'];self.assertNotIn('PRIVATE_CANARY',body)
  self.assertNotIn(old.TOKEN,body);self.assertNotIn(str(self.root),body)
  self.assertEqual(body,self.server.created_payload['body'])
  return note.validate_body(body)
 def no_replay(self):
  n=len(self.server.calls);self.stopped();self.assertEqual(len(self.server.calls),n)
 def test_first_asset_refusal_keeps_initial_summary_with_zero_assets(self):
  oldrows=copy.deepcopy(self.server.old);self.stopped()
  self.assertEqual(self.server.assets,{});self.assertEqual(len(self.server.posts),2)
  v=self.value();self.assertEqual(v['early']['errno'],13);self.assertEqual(v['failure']['stage'],'preflight')
  self.assertEqual(v['delivery'],{'state':'unconfirmed_at_creation'})
  self.assertEqual(self.server.old,oldrows);self.no_replay()
 def test_unknown_create_response_keeps_summary_no_second_request(self):
  self.server.unknown_create=True;self.stopped();self.assertEqual(len(self.server.posts),1)
  self.assertEqual(self.value()['early']['point'],'entry.host');self.no_replay()
 def test_unknown_asset_result_no_replay_no_followup_write(self):
  self.server.failure=TimeoutError('PRIVATE_CANARY');self.stopped()
  self.assertEqual(len(self.server.asset_attempts),1);self.value();self.no_replay()
 def test_cancel_during_asset_no_followup_write(self):
  self.server.failure=e.Cancelled();self.stopped(130);self.value();self.no_replay()
 def test_receipt_refusal_retains_log_and_initial_note(self):
  self.server.reject_asset='receipt.json';self.stopped()
  self.assertEqual(set(self.server.payloads),{'build.log'});self.assertEqual(len(self.server.posts),3);self.value()
 def test_normal_delivery_does_not_upgrade_creation_note_to_success(self):
  self.server.reject_asset=None;self.assertEqual(self.run_cli(),0)
  self.assertEqual(len(self.server.posts),3)
  self.assertEqual(self.value()['delivery'],{'state':'unconfirmed_at_creation'})
  r=json.loads(self.server.payloads['receipt.json']);self.assertFalse(r['build_verified'])
  self.assertEqual(r['early_diagnostics']['errno'],13)
 def test_late_foreign_body_is_not_overwritten(self):
  self.server.reject_callback=lambda:self.server.release.update(body='OTHER_WRITER_NOTE')
  self.stopped();self.assertEqual(self.server.release['body'],'OTHER_WRITER_NOTE');self.no_replay()
 def test_late_publication_does_not_modify_release_body(self):
  self.server.reject_callback=lambda:self.server.release.update(draft=False,published_at='fixture')
  self.stopped();self.assertFalse(self.server.release['draft']);self.value();self.no_replay()
 def test_body_mismatch_in_create_response_stops_before_assets(self):
  def hook(method,path,response):
   if method=='POST' and path==e.RELEASES:
    r=json.loads(response.raw);r['body']='foreign';return old.Response(201,r)
  self.server.hook=hook;self.stopped();self.assertEqual(len(self.server.posts),1)
 def test_missing_early_and_failure_are_explicit_unknown(self):
  self.write(self.log,b'ordinary\n');self.stopped();v=self.value()
  self.assertEqual(v['early']['coverage'],'unavailable');self.assertIsNone(v['failure'])
 def test_partial_and_failed_preflight_before_journal_is_still_saved(self):
  self.write(self.log,b'NBP_EARLY phase=entry.host state=begin kind=none exit_code=none errno=none\n')
  self.stopped();self.assertEqual(self.value()['early']['coverage'],'partial')
 def test_all_early_points_passed_remains_only_early_proof(self):
  rows=['token PRIVATE_CANARY']+[f'NBP_EARLY phase={p} state={s} kind=none exit_code=none errno=none' for p in PHASES for s in ('begin','pass')]
  self.write(self.log,('\n'.join(rows)+'\n').encode());self.stopped()
  v=self.value();self.assertEqual(v['early']['state'],'passed');self.assertEqual(v['build_status'],'failed')
 def test_cancelled_build_has_no_new_method_or_claim(self):
  self.cfg['runtime']['build_status']='cancelled';self.save();self.stopped();self.assertEqual(self.value()['build_status'],'cancelled')
 def test_timed_out_build_has_no_new_method_or_claim(self):
  self.cfg['runtime']['build_status']='timeout';self.save();self.stopped();self.assertEqual(self.value()['build_status'],'timeout')
 def test_local_intent_failure_does_not_start_asset_or_metadata_update(self):
  real=e.new_record
  def fail(fd,name,obj):
   if name=='evidence-intent-02.json':raise OSError(28,'PRIVATE_CANARY')
   return real(fd,name,obj)
  with mock.patch.object(e,'new_record',side_effect=fail):self.stopped()
  self.assertEqual(len(self.server.posts),1);self.value()
 def test_old_tag_blocks_new_creation(self):
  self.server.tag_exists=True;self.stopped();self.assertEqual(self.server.posts,[])
 def test_api_unavailable_has_no_public_or_other_fallback(self):
  self.server.hook=lambda *a:(_ for _ in ()).throw(OSError(5,'PRIVATE_CANARY'))
  self.stopped();self.assertEqual(self.server.posts,[])

class NoteSchemaTests(unittest.TestCase):
 def test_strict_schema_and_numeric_boundaries(self):
  good=EarlyTrace().summary();body=note.render('failed',None,good)
  self.assertLess(len(body),4096);self.assertEqual(note.validate_body(body)['early'],good)
  bad=[dict(good,secret='PRIVATE_CANARY'),dict(good,point='PRIVATE_CANARY'),dict(good,completed=True),dict(good,completed=11),dict(good,kind='PRIVATE_CANARY'),dict(good,exit_code=1),dict(good,source='trusted')]
  for value in bad:
   with self.assertRaises((note.Invalid,TypeError)):note.render('failed',None,value)
  failure={'stage':'preflight','kind':'command_failed','exit_code':7,'errno':None}
  self.assertEqual(note.validate_body(note.render('failed',failure,good))['failure'],failure)
  for value in [dict(failure,exit_code=True),dict(failure,exit_code=0),dict(failure,stage='PRIVATE_CANARY')]:
   with self.assertRaises(note.Invalid):note.render('failed',value,good)
 def test_duplicate_keys_noncanonical_and_claimed_delivery_rejected(self):
  body=note.render('failed',None,EarlyTrace().summary())
  for bad in (body+'\n',body.replace('"schema":1','"schema":1,"schema":1'),body.replace('"schema":1','"schema":true'),body.replace('unconfirmed_at_creation','success')):
   with self.assertRaises((note.Invalid,ValueError)):note.validate_body(bad)
 def test_update_methods_never_reach_connection(self):
  connect=mock.Mock(side_effect=AssertionError('must not dispatch'))
  api=e.GitHub(old.TOKEN,e.PREFIX+old.SHA+'-12345-1',connect)
  body=e.encode({'body':note.render('failed',None,EarlyTrace().summary())})
  for method in ('PATCH','PUT','DELETE'):
   with self.assertRaises(e.Refused):api.request(method,e.RELEASES+'/900',body,len(body),'application/json')
  connect.assert_not_called();self.assertFalse(hasattr(api,'arm_failure_note'))
  self.assertFalse(hasattr(e,'record_failure_note'))
 def test_emitters_have_no_patch_or_hidden_update_route(self):
  tree=ast.parse(Path(e.__file__).read_text())
  for n in ast.walk(tree):
   if isinstance(n,ast.Constant) and isinstance(n.value,str):self.assertNotIn(n.value,('PATCH','PUT','DELETE'))

if __name__=='__main__':unittest.main(verbosity=2)
