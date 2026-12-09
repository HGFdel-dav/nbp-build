"""Offline runner observation tests; synthetic exceptions, original c054 tests."""
import ast,copy,io,json,os,sys,unittest
from pathlib import Path
from unittest.mock import patch
import nbp_c054_result as observer
import nbp_c054_trace as protocol
import nbp_evidence_note as note
import nbp_private_evidence as evidence
import nbp_diagnostic_journal as journal
import test_cm406_private_delivery as original
import test_nbp_private_evidence as evidence_fixture
from nbp_early_diagnostic import EarlyTrace

VERSION=[3,12,16,3,0]
def trace_of(lines,exitcode=0):
 t=protocol.C054Trace()
 for line in lines:t.feed(line.rstrip('\n'))
 j={'schema':1,'coverage':'complete','records':[
    {'seq':1,'kind':'start','command_id':'c054','ticket':1},
    {'seq':2,'kind':'end','command_id':'c054','ticket':1,'returncode':exitcode}], 'unfinished':[]}
 return t.summary(j)

def synthetic(mode):
 def body(self):
  if mode=='failure':self.fail('SECRET_CANARY /private/path')
  elif mode=='error':raise TypeError('SECRET_CANARY')
  elif mode=='subfailure':
   for n in (1,2):
    with self.subTest(private='SECRET_CANARY',n=n):self.assertEqual(n,1)
  elif mode=='suberror':
   with self.subTest(private='SECRET_CANARY'):raise KeyError('SECRET_CANARY')
  elif mode=='cancel':raise KeyboardInterrupt('SECRET_CANARY')
  elif mode=='systemexit':raise SystemExit(7)
  elif mode=='skip':self.skipTest('SECRET_CANARY')
 fn=body
 if mode=='xfail':fn=unittest.expectedFailure(lambda self:self.fail('SECRET_CANARY'))
 if mode=='xpass':fn=unittest.expectedFailure(lambda self:None)
 return type('SyntheticFixedCase',(unittest.TestCase,),{protocol.CASE_METHODS[0]:fn})

class RunnerTests(unittest.TestCase):
 def run_pair(self,cls):
  plain=unittest.TextTestRunner(stream=io.StringIO()).run(unittest.defaultTestLoader.loadTestsFromTestCase(cls))
  lines=[];runner=observer.runner_class(cls,1,lines.append,VERSION)
  traced=runner(stream=io.StringIO()).run(unittest.defaultTestLoader.loadTestsFromTestCase(cls))
  self.assertEqual((plain.testsRun,len(plain.failures),len(plain.errors),len(plain.skipped),len(plain.expectedFailures),len(plain.unexpectedSuccesses),plain.wasSuccessful()),
                   (traced.testsRun,len(traced.failures),len(traced.errors),len(traced.skipped),len(traced.expectedFailures),len(traced.unexpectedSuccesses),traced.wasSuccessful()))
  self.assertNotIn('SECRET_CANARY',''.join(lines));self.assertNotIn('/private/path',''.join(lines))
  return trace_of(lines,0 if traced.wasSuccessful() else 1),lines
 def test_pass_failure_error_skip_and_expected_outcomes_keep_original_result(self):
  for mode,outcome,kind in [('pass','pass','none'),('failure','failure','assertion'),('error','error','type'),('subfailure','failure','assertion'),('suberror','error','key'),('skip','skip','none'),('xfail','xfail','assertion'),('xpass','xpass','none'),('systemexit','error','process')]:
   with self.subTest(mode=mode):
    v,_=self.run_pair(synthetic(mode));self.assertEqual(v['coverage'],'partial');self.assertEqual(v['cases'],[{'id':'t01','outcome':outcome,'kind':kind}])
 def test_setup_and_cleanup_failure_are_observed(self):
  for phase in ('setUp','tearDown','cleanup'):
   cls=synthetic('pass')
   def fail(_self):raise OSError(28,'SECRET_CANARY')
   if phase=='cleanup':
    def setup(case):case.addCleanup(lambda:fail(case))
    cls.setUp=setup
   else:setattr(cls,phase,fail)
   v,_=self.run_pair(cls);self.assertEqual(v['cases'][0]['outcome'],'error');self.assertEqual(v['cases'][0]['kind'],'os')
 def test_keyboard_interrupt_keeps_original_escape_and_no_finish(self):
  cls=synthetic('cancel');lines=[]
  with self.assertRaises(KeyboardInterrupt):unittest.TextTestRunner(stream=io.StringIO()).run(unittest.defaultTestLoader.loadTestsFromTestCase(cls))
  with self.assertRaises(KeyboardInterrupt):observer.runner_class(cls,1,lines.append,VERSION)(stream=io.StringIO()).run(unittest.defaultTestLoader.loadTestsFromTestCase(cls))
  self.assertFalse(any('event=finish' in line for line in lines));self.assertNotIn('SECRET_CANARY',''.join(lines))
  t=protocol.C054Trace()
  for l in lines:t.feed(l.rstrip('\n'))
  v=t.summary({'schema':1,'coverage':'partial','records':[{'seq':1,'kind':'start','command_id':'c054','ticket':1}],'unfinished':[{'ticket':1,'command_id':'c054'}]})
  self.assertEqual(v['coverage'],'partial')
 def test_diagnostic_writer_error_cannot_convert_test_failure_to_success(self):
  cls=synthetic('failure')
  def broken(_line):raise OSError('SECRET_CANARY')
  r=observer.runner_class(cls,1,broken,VERSION)(stream=io.StringIO()).run(unittest.defaultTestLoader.loadTestsFromTestCase(cls))
  self.assertFalse(r.wasSuccessful());self.assertEqual(len(r.failures),1)
 def test_diagnostic_writer_keyboard_interrupt_not_swallowed(self):
  def cancel(_line):raise KeyboardInterrupt()
  with self.assertRaises(KeyboardInterrupt):observer.runner_class(synthetic('pass'),1,cancel,VERSION)(stream=io.StringIO()).run(unittest.TestSuite())
 def test_gating_requires_c054_validated_context_and_canonical_ticket(self):
  with patch.dict(os.environ,{},clear=True):self.assertIsNone(observer.private_runner(original.DeliveryTests))
  import nbp_ci_context as ci
  with patch.object(ci,'load',side_effect=ci.Refusal('fixture refused')) as load:
   for bad in ('0','01','-1','4096','secret'):
    with patch.dict(os.environ,{'NBP_DIAGNOSTIC_COMMAND':'c054','NBP_CONTEXT_FILE':'/fixture','NBP_DIAGNOSTIC_TICKET':bad},clear=True):self.assertIsNone(observer.private_runner(original.DeliveryTests))
   load.assert_not_called()
   with patch.dict(os.environ,{'NBP_DIAGNOSTIC_COMMAND':'c054','NBP_CONTEXT_FILE':'/fixture','NBP_DIAGNOSTIC_TICKET':'1'},clear=True):self.assertIsNone(observer.private_runner(original.DeliveryTests))
   self.assertEqual(load.call_count,1)
 def test_other_suite_ids_are_never_silently_claimed_as_c054(self):
  cls=type('Unknown',(unittest.TestCase,),{'test_SECRET_CANARY':lambda self:None});lines=[]
  r=observer.runner_class(cls,1,lines.append,VERSION)(stream=io.StringIO()).run(unittest.defaultTestLoader.loadTestsFromTestCase(cls))
  self.assertTrue(r.wasSuccessful());self.assertFalse(any('event=finish' in x for x in lines));self.assertNotIn('SECRET_CANARY',''.join(lines))
 def test_fixed_sixteen_observer_matches_success_failure_and_error_results(self):
  # Observer correctness must not require the real delivery suite to pass first.
  # The driver runs the unchanged real c054 suite once, with its real verdict.
  for mode in ('pass','failure','error'):
   with self.subTest(mode=mode):
    calls=[]
    def body(name):
     def run(case):
      calls.append(name)
      if name==protocol.CASE_METHODS[-1]:
       if mode=='failure':case.fail('SECRET_CANARY')
       if mode=='error':raise TypeError('SECRET_CANARY')
     return run
    cls=type('FixedObserverFixture',(unittest.TestCase,),{n:body(n) for n in protocol.CASE_METHODS})
    v,lines=self.run_pair(cls)
    self.assertEqual(calls,list(protocol.CASE_METHODS)*2)
    self.assertEqual(v['coverage'],'complete');self.assertEqual(len(v['cases']),16)
    self.assertEqual(v['exit_code'],0 if mode=='pass' else 1)
    expected=[{'id':n,'outcome':'pass','kind':'none'} for n in protocol.CASE_IDS]
    if mode!='pass':expected[-1].update(outcome=mode,kind='assertion' if mode=='failure' else 'type')
    self.assertEqual(v['cases'],expected)
    self.assertNotIn(original.TOKEN,''.join(lines));self.assertNotIn(original.POISON,''.join(lines))

 def test_actual_stderr_interleaving_remains_parseable(self):
  import nbp_ci_context as ci
  cls=synthetic('pass');stream=io.StringIO()
  with patch.dict(os.environ,{'NBP_DIAGNOSTIC_COMMAND':'c054','NBP_CONTEXT_FILE':'/fixture','NBP_DIAGNOSTIC_TICKET':'1'},clear=True),patch.object(ci,'load',return_value={}),patch.object(sys,'stderr',stream):
   runner=observer.private_runner(cls)
   r=runner(stream=stream).run(unittest.defaultTestLoader.loadTestsFromTestCase(cls))
  self.assertTrue(r.wasSuccessful());v=trace_of(stream.getvalue().splitlines())
  self.assertEqual(v['coverage'],'partial');self.assertEqual(v['cases'][0]['outcome'],'pass')
  self.assertEqual(v['python'][:3],list(sys.version_info[:3]))
 def test_failfast_and_subtest_preserve_first_failure_and_stop(self):
  def fail(case):
   for n in (1,2):
    with case.subTest(private='SECRET_CANARY',n=n):case.fail('SECRET_CANARY')
  cls=type('Failfast',(unittest.TestCase,),{protocol.CASE_METHODS[0]:fail,protocol.CASE_METHODS[1]:lambda self:None})
  lines=[];r=observer.runner_class(cls,1,lines.append,VERSION)(stream=io.StringIO(),failfast=True).run(unittest.defaultTestLoader.loadTestsFromTestCase(cls))
  self.assertEqual(r.testsRun,1);self.assertFalse(r.wasSuccessful());self.assertEqual(len(trace_of(lines,1)['cases']),1)
 def test_original_entrypoint_keeps_unittest_cli_control(self):
  text=Path(original.__file__).read_text();tree=ast.parse(text)
  guard=tree.body[-1];self.assertIsInstance(guard,ast.If)
  call=guard.body[-1].value;self.assertEqual(ast.unparse(call.func),'unittest.main')
  self.assertEqual([k.arg for k in call.keywords],['testRunner'])

class IntegrationTests(unittest.TestCase):
 def fixture(self):
  c=evidence_fixture.EvidenceTests();c.setUp();self.addCleanup(c.doCleanups);return c
 def rows(self,exitcode=1):
  rows=['NBP_C054 v=1 ticket=1 event=runtime python=3.15.2.3.0']
  for identifier in protocol.CASE_IDS:
   rows.extend(['NBP_C054 v=1 ticket=1 event=start test='+identifier,
      'NBP_C054 v=1 ticket=1 event=result test='+identifier+' outcome='+('failure kind=assertion' if identifier=='t16' and exitcode else 'pass kind=none')])
  return rows+['NBP_C054 v=1 ticket=1 event=finish count=16 exit='+str(exitcode)]
 def deliver(self,c,rows,rc):
  journal.initialize(c.cfg);ticket=journal.append_event(c.cfg,{'kind':'start','command_id':'c054'});self.assertEqual(ticket,1)
  journal.append_event(c.cfg,{'kind':'end','command_id':'c054','ticket':ticket,'returncode':rc})
  c.write(c.log,('token SECRET_CANARY\n'+'\n'.join(rows)+'\nNBP_FAILURE no_retry=true stage=portable-and-native-checks kind=command_failed exit_code=1\n').encode())
  self.assertEqual(c.run_cli(),0)
  return json.loads(c.server.payloads['receipt.json']),note.validate_body(c.server.release['body'])
 def test_real_private_receipt_and_create_body_preserve_only_fixed_test_fields(self):
  c=self.fixture();r,n=self.deliver(c,self.rows(),1);v=r['c054_diagnostics']
  self.assertEqual(v,n['c054']);self.assertEqual(n['schema'],3);self.assertEqual(v['python'],[3,15,2,3,0]);self.assertEqual(v['cases'][-1],{'id':'t16','outcome':'failure','kind':'assertion'})
  self.assertEqual(r['diagnostics']['testcase_coverage'],'c054_only');self.assertFalse(r['build_verified'])
  for body in [c.server.release['body'],*map(lambda x:x.decode(),c.server.payloads.values())]:
   for poison in ('SECRET_CANARY',evidence_fixture.TOKEN,str(c.root)):self.assertNotIn(poison,body)
  self.assertNotIn(b'NBP_C054',c.server.payloads['build.log'])
 def test_journal_mismatch_or_invalid_marker_falls_back_without_forging_results(self):
  for bad in ('wrong_ticket','bad_text','wrong_exit'):
   c=self.fixture();rows=self.rows()
   if bad=='wrong_ticket':rows=[x.replace('ticket=1','ticket=2') for x in rows]
   elif bad=='bad_text':rows.append('NBP_C054 SECRET_CANARY /private/path')
   else:rows[-1]=rows[-1].replace('exit=1','exit=0')
   r,n=self.deliver(c,rows,1);self.assertEqual(r['c054_diagnostics']['coverage'],'unavailable');self.assertEqual(n['schema'],2);self.assertNotIn('c054',n)
 def test_old_schema_roundtrip_and_strict_extra_rejection(self):
  early=EarlyTrace().summary();command={'coverage':'unavailable','state':'unavailable','command_id':None,'ticket':None,'returncode':None}
  for cmd,want in ((None,1),(command,2)):
   body=note.render('failed',None,early,cmd);self.assertEqual(note.validate_body(body)['schema'],want)
  valid=trace_of(self.rows(),1)
  body=note.render('failed',None,early,command,valid);self.assertLessEqual(len(body.encode('ascii')),4096);self.assertEqual(note.validate_body(body)['schema'],3)
  for bad in (dict(valid,secret='SECRET_CANARY'),dict(valid,python=[True,15,2,3,0]),dict(valid,cases=[{'id':'SECRET_CANARY','outcome':'error','kind':'type'}])):
   with self.assertRaises(note.Invalid):note.render('failed',None,early,command,bad)
 def test_redactor_cancellation_and_byte_content_rules_unchanged(self):
  c=self.fixture()
  class Cancel:
   def feed(self,_):raise KeyboardInterrupt()
  with evidence.regular(str(c.log)) as f:
   with (c.root/'output').open('w+b') as out,self.assertRaises(KeyboardInterrupt):evidence.redact(f,out,evidence_fixture.TOKEN,c054_trace=Cancel())

class OrderingTests(unittest.TestCase):
 # Execute the actual driver's stage with offline leaf callbacks, not a second
 # copy of its ordering. The real child and cancellation tests remain in c165.
 DIAGNOSTICS=('test_nbp_diagnostic_journal.py','test_nbp_diagnostic_runner.py','test_nbp_diagnostic_evidence.py','test_nbp_diagnostic_process.py','test_nbp_early_diagnostic.py','test_nbp_evidence_note.py','test_nbp_evidence_paths.py','test_nbp_delivery_status.py','test_nbp_delivery_retention.py','test_nbp_c054_trace.py','test_nbp_c054_result.py','test_nbp_c054_process.py','test_nbp_c054_t10.py','test_nbp_intel_host_20261209.py','test_nbp_intel_integration_20261209.py')
 def stage(self,fail=None,cancel=False,private=True,gecko=True):
  import contextlib,subprocess
  from types import SimpleNamespace
  tree=ast.parse((Path(__file__).parent/'cm406_driver.py').read_text())
  stages=[n for n in ast.walk(tree) if isinstance(n,ast.With) and any(isinstance(i.context_expr,ast.Call) and ast.unparse(i.context_expr.func)=='clock' and i.context_expr.args and isinstance(i.context_expr.args[0],ast.Constant) and i.context_expr.args[0].value=='portable-and-native-checks' for i in n.items)]
  self.assertEqual(len(stages),1);events=[]
  def run(*args,env,check=True):
   name=args[1];events.append(name)
   if name==fail:
    if cancel:raise KeyboardInterrupt()
    if check:raise subprocess.CalledProcessError(1,args)
    return SimpleNamespace(returncode=1)
   return SimpleNamespace(returncode=0)
  scope=dict(clock=lambda _:contextlib.nullcontext(),ci=object() if private else None,gecko=gecko,run=run,sys=sys,vp='fixture-python',env={},jobs={'preflight-linux':[{'name':'Cheap Linux fixture','run':'preflight'}]},shell=lambda body,env:events.append('shell:'+body),steps={'update':'update','music':'music','browser':'browser'},UPDATE='update',MUSIC='music',BROWSER='browser',base=SimpleNamespace(read=lambda _:None),marker=None,gate='source-gate',source_ok=False)
  code=compile(ast.Module(body=[copy.deepcopy(stages[0])],type_ignores=[]),'<actual-driver-stage>','exec')
  with patch('builtins.print'):
   if fail:
    with self.assertRaises(KeyboardInterrupt if cancel else subprocess.CalledProcessError):exec(code,scope)
   else:exec(code,scope)
  return events,scope['source_ok']
 def test_real_delivery_runs_once_before_every_diagnostic_selftest(self):
  events,ok=self.stage();self.assertTrue(ok)
  real='scripts/test_cm406_private_delivery.py';self.assertEqual(events[0],real);self.assertEqual(events.count(real),1)
  for name in self.DIAGNOSTICS:
   full='scripts/'+name;self.assertEqual(events.count(full),1);self.assertLess(events.index(real),events.index(full))
  self.assertIn('shell:source-gate',events);self.assertIn('scripts/test_gecko_compat_20261204.py',events)
 def test_delivery_failure_and_cancellation_stop_before_selftests(self):
  real='scripts/test_cm406_private_delivery.py'
  for cancel in (False,True):
   events,ok=self.stage(real,cancel);self.assertEqual(events,[real]);self.assertFalse(ok)
 def test_all_diagnostic_failures_remain_mandatory(self):
  for name in self.DIAGNOSTICS:
   with self.subTest(name=name):
    events,ok=self.stage('scripts/'+name);self.assertEqual(events[-1],'scripts/'+name);self.assertFalse(ok);self.assertNotIn('shell:source-gate',events)
 def test_nonprivate_and_nongecko_routes_keep_prior_scope(self):
  events,ok=self.stage(private=False);self.assertTrue(ok);self.assertEqual(events.count('scripts/test_cm406_private_delivery.py'),1)
  self.assertFalse(any('scripts/'+n in events for n in self.DIAGNOSTICS))
  events,ok=self.stage(private=False,gecko=False);self.assertTrue(ok);self.assertNotIn('scripts/test_cm406_private_delivery.py',events)
 def test_observer_selftest_does_not_require_real_delivery_success(self):
  with patch.object(original.DeliveryTests,'setUp',side_effect=AssertionError('original suite failed')) as original_setup:
   case=RunnerTests('test_fixed_sixteen_observer_matches_success_failure_and_error_results')
   result=unittest.TextTestRunner(stream=io.StringIO()).run(case)
   self.assertTrue(result.wasSuccessful());original_setup.assert_not_called()

if __name__=='__main__':unittest.main(verbosity=2)
