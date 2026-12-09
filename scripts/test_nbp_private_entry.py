"""Offline adapter tests: real original driver orchestration, external work mocked.
Never downloads, compiles, signs, uploads or starts a cloud job.
"""
from pathlib import Path
import contextlib,copy,io,json,os,unittest
from unittest import mock
import cm406_driver as d
import cm406_private_delivery as delivery
import nbp_ci_context as ci
import nbp_private_entry as entry
import test_cm406_manual as old
from test_nbp_ci_context import Fixture,SHA,CONTROL_SHA

class CapturedPhaseFixture:
 def _callTestMethod(self, method):
  # Fixture phases are test data, not the outer build's startup observations.
  # Keep production parsing strict; nested explicit captures still assert content.
  with contextlib.redirect_stderr(io.StringIO()):
   return super()._callTestMethod(method)

class EntryTests(CapturedPhaseFixture,Fixture):
 def invoke(self,fail=None):
  from types import SimpleNamespace
  cfg=copy.deepcopy(self.cfg);ctx=ci.Context(cfg)
  with mock.patch.object(entry.platform,'system',return_value='Darwin'),mock.patch.object(entry.platform,'machine',return_value='x86_64'),mock.patch.dict(os.environ,self.env,clear=True),mock.patch.object(entry.Path,'cwd',return_value=self.source),mock.patch.object(d,'main',side_effect=fail) as run:
   entry.main();run.assert_called_once();self.assertIsInstance(run.call_args.kwargs['ci'],ci.Context)
 def test_full_entry_requires_driver_then_exclusive_receipt(self):
  self.invoke();value=json.loads((self.root/'result.json').read_text());self.assertEqual(value['source_commit'],SHA);self.assertEqual(value['control_commit'],CONTROL_SHA)
 def test_driver_failure_cancellation_never_writes_success(self):
  for ex,code in ((ValueError('fixture'),1),(KeyboardInterrupt(),130),(SystemExit(9),9)):
   with self.subTest(error=type(ex).__name__),self.assertRaises(SystemExit) as raised:self.invoke(ex)
   self.assertEqual(raised.exception.code,code)
   self.assertFalse((self.root/'result.json').exists())
 def test_entry_failure_logs_fixed_summary_not_exception_text(self):
  import subprocess
  err=io.StringIO();exc=subprocess.CalledProcessError(17,['/private/secret/token'])
  patches=(mock.patch.object(d,'main',side_effect=exc),mock.patch.object(d,'FAILED_STAGE','app-compile'),
   mock.patch.object(entry.platform,'system',return_value='Darwin'),mock.patch.object(entry.platform,'machine',return_value='x86_64'),
   mock.patch.dict(os.environ,self.env,clear=True),mock.patch.object(entry.Path,'cwd',return_value=self.source))
  with contextlib.ExitStack() as stack:
   for patch in patches:stack.enter_context(patch)
   with contextlib.redirect_stderr(err),self.assertRaises(SystemExit) as raised:entry.main()
  self.assertEqual(raised.exception.code,1)
  lines=err.getvalue().splitlines();markers=[line for line in lines if line.startswith('NBP_EARLY ')]
  from nbp_early_diagnostic import EarlyTrace
  trace=EarlyTrace()
  for line in markers:trace.feed(line)
  self.assertEqual(trace.summary()['coverage'],'partial');self.assertEqual(trace.summary()['completed'],3)
  self.assertEqual(len(markers),6)
  self.assertEqual([line for line in lines if not line.startswith('NBP_EARLY ')],['NBP_FAILURE no_retry=true stage=app-compile kind=command_failed exit_code=17'])
  self.assertNotIn('/private/secret',err.getvalue())
 def test_entry_cancel_and_zero_exit_do_not_claim_success(self):
  cases=((KeyboardInterrupt(),130,'kind=cancelled'),(SystemExit(0),1,'kind=unexpected_error'),(SystemExit(9),9,'kind=process_exit exit_code=9'))
  for exc,code,tail in cases:
   err=io.StringIO();patches=(mock.patch.object(d,'main',side_effect=exc),mock.patch.object(entry.platform,'system',return_value='Darwin'),mock.patch.object(entry.platform,'machine',return_value='x86_64'),mock.patch.dict(os.environ,self.env,clear=True),mock.patch.object(entry.Path,'cwd',return_value=self.source))
   with contextlib.ExitStack() as stack:
    for patch in patches:stack.enter_context(patch)
    with self.subTest(code=code),contextlib.redirect_stderr(err),self.assertRaises(SystemExit) as raised:entry.main()
   self.assertEqual(raised.exception.code,code);self.assertIn(tail,err.getvalue())
 def test_wrong_context_blocks_driver(self):
  self.env['GITHUB_EVENT_NAME']='push'
  with mock.patch.object(entry.platform,'system',return_value='Darwin'),mock.patch.object(entry.platform,'machine',return_value='x86_64'),mock.patch.dict(os.environ,self.env,clear=True),mock.patch.object(entry.Path,'cwd',return_value=self.source),mock.patch.object(d,'main') as run,self.assertRaises(ci.Refusal):entry.main()
  run.assert_not_called()
 def test_nonApple_entry_refused_before_driver(self):
  with mock.patch.object(entry.platform,'system',return_value='Linux'),mock.patch.object(d,'main') as run,self.assertRaises(ci.Refusal):entry.main()
  run.assert_not_called();self.assertFalse((self.root/'result.json').exists())
 def test_private_delivery_context_uses_source_not_control_sha(self):
  from test_cm406_private_delivery import package
  build=json.loads((old.ROOT/'scripts/app-release.json').read_text())['build']
  (self.source/'scripts/app-release.json').write_text(json.dumps({'version':'1.16','build':build,'notes':'fixture'}))
  (self.source/'scripts/app-release-validation-only.json').write_text(json.dumps({'schema':1,'mode':'build-verify-only','build':build,'publication_allowed':False,'reason':'fixture'}))
  with mock.patch.object(delivery,'head',return_value=SHA):
   self.assertEqual(delivery.context(self.source,{**self.env,**delivery.APP_ENV},True),SHA)
   self.assertNotEqual(SHA,CONTROL_SHA)
   with self.assertRaises(ci.Refusal):delivery.context(self.source,{**self.env,**delivery.APP_ENV,'GITHUB_SHA':SHA},True)
 def test_private_destination_gate_cannot_use_control_repository(self):
  api=mock.Mock();api.request.return_value={'id':ci.CONTROL_ID,'full_name':ci.CONTROL,'private':False,'visibility':'public','permissions':{'push':True}}
  with self.assertRaises(delivery.Stop):delivery.private_head(api,SHA)
  self.assertEqual(api.request.call_count,1)

class ActualDriverAdapter(CapturedPhaseFixture,unittest.TestCase):
 def simulate(self,fail=None,cancel=False,bad_auth=False):
  events=[];self.events=events;original_main=d.main;original_patch_object=mock.patch.object
  test=self
  class Adapter:
   cfg={'fixture':'authorized-context-placeholder'}
   def work(self):return Path(os.environ['HOME'])
   def authorize(self,root,env,head):
    events.append(('authorize',));test.assertFalse(any(k.startswith('CM_') for k in env));test.assertEqual(head,old.SHA)
    if bad_auth:raise ValueError('fixture context refusal')
   def verify_host(self,env):events.append(('github-host',));test.assertEqual(env['GITHUB_REPOSITORY'],ci.CONTROL)
  adapter=Adapter()
  def enter():
   for k in tuple(os.environ):
    if k.startswith('CM_'):os.environ.pop(k)
   os.environ.update(GITHUB_ACTIONS='true',GITHUB_REPOSITORY=ci.CONTROL,GITHUB_SHA=CONTROL_SHA,GITHUB_WORKFLOW_SHA=CONTROL_SHA,NBP_CONTEXT_FILE=str(Path(os.environ['HOME'])/'fixture-context'),MINIS_GECKO_COMPAT_APPROVAL='build:'+old.SHA)
   return original_main(ci=adapter)
  new_tests=('scripts/test_nbp_ci_context.py','scripts/test_nbp_private_entry.py','scripts/test_nbp_private_evidence.py','scripts/test_nbp_diagnostic_journal.py','scripts/test_nbp_diagnostic_runner.py','scripts/test_nbp_diagnostic_evidence.py','scripts/test_nbp_diagnostic_process.py','scripts/test_nbp_early_diagnostic.py','scripts/test_nbp_evidence_note.py','scripts/test_nbp_evidence_paths.py','scripts/test_nbp_delivery_status.py','scripts/test_nbp_delivery_retention.py','scripts/test_nbp_c054_trace.py','scripts/test_nbp_c054_result.py','scripts/test_nbp_c054_process.py')
  new_stages=(*new_tests,'scripts/prepare_gecko_engine.py','scripts/prepare_gecko_browser.py','scripts/verify_gecko_engine.py')
  def patched(target,attribute,*args,**kw):
   if target is d and attribute=='run' and 'side_effect' in kw:
    fn=kw['side_effect']
    def step(*args,env,check=True):
     paths=tuple(map(str,args));events.append(paths)
     if any(n in paths for n in new_tests):
      test.assertEqual(paths[0],str(Path(env['RUNNER_TEMP'])/'openminis-workflow-tools/bin/python'));test.assertTrue(check)
     if 'scripts/cm406_private_delivery.py' not in paths:
      for k in (d.TOKEN,d.APPROVE,'NBP_SOURCE_TOKEN','NBP_EVIDENCE_TOKEN'):test.assertNotIn(k,env)
     if fail and fail in paths:
      if cancel:raise KeyboardInterrupt()
      raise ValueError('fixture stage failure')
     if any(x in paths for x in new_stages) or paths[0]=='gem':return mock.Mock(returncode=0)
     return fn(*args,env=env,check=check)
    kw['side_effect']=step
   elif target is d.subprocess and attribute=='check_output' and 'side_effect' in kw:
    fn=kw['side_effect']
    kw['side_effect']=lambda args,**opts:'/stock/iPhoneOS26.0.sdk\n' if args==['/usr/bin/xcrun','--sdk','iphoneos','--show-sdk-path'] else fn(args,**opts)
   return original_patch_object(target,attribute,*args,**kw)
  def initialize(cfg):
   test.assertIs(cfg,adapter.cfg);events.append(('diagnostic-init',))
   if fail=='diagnostic-init':raise ValueError('fixture diagnostic initialization refusal')
  with original_patch_object(d,'main',side_effect=enter),original_patch_object(ci,'git',return_value=old.SHA),mock.patch('nbp_diagnostic_journal.initialize',side_effect=initialize),mock.patch('unittest.mock.patch.object',side_effect=patched):
   case=old.Contracts('test_hot_skips_brew_and_all_five_native_builds')
   if fail or bad_auth:
    with self.assertRaises(KeyboardInterrupt if cancel else ValueError):case.simulate(gecko=True)
   else:case.simulate(gecko=True)
  return events
 def test_actual_driver_all_prior_checks_one_engine_one_delivery(self):
  e=self.simulate();flat=[x for row in e for x in row]
  for n in ('scripts/test_gecko_host_tools.py','scripts/test_gecko_full_build_20261204.py','scripts/test_gecko_compat_20261204.py','scripts/test_nbp_ci_context.py','scripts/test_nbp_private_entry.py','scripts/test_nbp_private_evidence.py','scripts/prepare_gecko_engine.py','scripts/verify_gecko_engine.py','upload'):self.assertEqual(flat.count(n),1,n)
  self.assertNotIn('publish',flat);self.assertLess(flat.index('github-host'),flat.index('check'))
 def test_diagnostic_initialization_precedes_all_work_and_refusal_stops(self):
  e=self.simulate();self.assertEqual(e.count(('diagnostic-init',)),1)
  self.assertLess(e.index(('authorize',)),e.index(('diagnostic-init',)))
  self.assertLess(e.index(('diagnostic-init',)),e.index(('github-host',)))
  self.assertEqual(self.simulate(fail='diagnostic-init'),[('authorize',),('diagnostic-init',)])
 def test_new_context_refusal_has_no_steps(self):self.assertEqual(self.simulate(bad_auth=True),[('authorize',)])
 def test_new_mandatory_test_failure_and_cancel_stop_engine_delivery(self):
  for n in ('scripts/test_nbp_ci_context.py','scripts/test_nbp_private_entry.py','scripts/test_nbp_private_evidence.py','scripts/test_nbp_diagnostic_journal.py','scripts/test_nbp_diagnostic_runner.py','scripts/test_nbp_diagnostic_evidence.py','scripts/test_nbp_diagnostic_process.py','scripts/test_nbp_early_diagnostic.py','scripts/test_nbp_evidence_note.py','scripts/test_nbp_evidence_paths.py','scripts/test_nbp_delivery_status.py','scripts/test_nbp_delivery_retention.py','scripts/test_nbp_c054_trace.py','scripts/test_nbp_c054_result.py','scripts/test_nbp_c054_process.py'):
   for cancel in (False,True):
    with self.subTest(test=n,cancel=cancel):
     flat=[x for row in self.simulate(fail=n,cancel=cancel) for x in row]
     self.assertEqual(flat.count(n),1);self.assertNotIn('scripts/prepare_gecko_engine.py',flat);self.assertNotIn('upload',flat)
 def test_independent_pin_preflight_failure_cancel_and_order(self):
  name='scripts/test_cm406_submodules.py'
  events=self.simulate();flat=[x for row in events for x in row]
  self.assertEqual(flat.count(name),1);self.assertEqual(flat.count('--require-checkout'),1)
  self.assertLess(flat.index(name),flat.index('--recursive'))
  for cancel in (False,True):
   events=self.simulate(fail=name,cancel=cancel);flat=[x for row in events for x in row]
   self.assertEqual(flat.count(name),1)
   self.assertNotIn('--recursive',flat);self.assertNotIn('upload',flat)
   self.assertNotIn('scripts/prepare_gecko_engine.py',flat)
 def test_independent_dependency_preflight_precedes_submodule_download_and_cancel_stops(self):
  events=self.simulate();flat=[x for row in events for x in row]
  self.assertEqual(flat.count('scripts/test_cm406_submodules.py'),1)
  self.assertIn('--require-checkout',flat)
  self.assertLess(flat.index('scripts/test_cm406_submodules.py'),flat.index('--recursive'))
  for cancel in (False,True):
   observed=[x for row in self.simulate(fail='scripts/test_cm406_submodules.py',cancel=cancel) for x in row]
   self.assertNotIn('--recursive',observed)
   self.assertNotIn('scripts/prepare_gecko_engine.py',observed)
   self.assertNotIn('upload',observed)
 def test_engine_failure_and_cancel_never_deliver(self):
  for cancel in (False,True):
   flat=[x for row in self.simulate(fail='scripts/prepare_gecko_engine.py',cancel=cancel) for x in row]
   self.assertNotIn('upload',flat);self.assertNotIn('scripts/prepare_gecko_browser.py',flat)

class FirstProcessCredentialBoundary(CapturedPhaseFixture,unittest.TestCase):
 def test_first_HEAD_child_receives_no_write_or_other_credentials(self):
  import subprocess,sys,tempfile
  original_run=subprocess.run;observed=[]
  class ApprovedStop(BaseException):pass
  class Adapter:
   def authorize(self,root,env,head):
    self_head.assertEqual(head,SHA);raise ApprovedStop()
  self_head=self
  def inspect_child(args,**kwargs):
   self.assertEqual(args[-2:],['rev-parse','HEAD'])
   self.assertIn('env',kwargs)
   childenv=kwargs['env']
   for k in (d.TOKEN,d.APPROVE,'NBP_SOURCE_TOKEN','NBP_EVIDENCE_TOKEN','GITHUB_TOKEN','ACTIONS_RUNTIME_TOKEN'):
    self.assertNotIn(k,childenv)
   # Real child confirms the explicit environment passed at this dispatch site.
   result=original_run([sys.executable,'-B','-c',"import os; assert not any('TOKEN' in k or 'APPROVAL' in k for k in os.environ); print('"+SHA+"')"],env=childenv,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=15)
   self.assertEqual(result.returncode,0);observed.append(True);return result
  with tempfile.TemporaryDirectory() as td,mock.patch.dict(os.environ,{d.TOKEN:'not-real-private-canary',d.APPROVE:'not-real-grant','NBP_SOURCE_TOKEN':'not-real-source','PATH':os.defpath},clear=True),mock.patch.object(d.platform,'system',return_value='Darwin'),mock.patch.object(d.platform,'machine',return_value='x86_64'),mock.patch.object(d.base,'git',side_effect=AssertionError('must not inherit environment')),mock.patch.object(ci.subprocess,'run',side_effect=inspect_child),self.assertRaises(ApprovedStop):
   d.main(ci=Adapter())
  self.assertEqual(observed,[True])

class FailureSummaryTests(CapturedPhaseFixture,unittest.TestCase):
 def test_nested_failure_records_innermost_stage_and_numeric_exit_only(self):
  import subprocess
  d.FAILED_STAGE=None;out=io.StringIO();exc=subprocess.CalledProcessError(17,['/private/secret/build-command'])
  with contextlib.redirect_stdout(out),self.assertRaises(subprocess.CalledProcessError):
   with d.clock('total'):
    with d.clock('app-compile'):raise exc
  line=d.failure_line(exc)
  self.assertEqual(line,'NBP_FAILURE no_retry=true stage=app-compile kind=command_failed exit_code=17')
  self.assertNotIn('/private/secret',line);self.assertNotIn('build-command',line)
  self.assertNotIn('/private/secret',out.getvalue())
 def test_exit_zero_is_not_a_failure_summary(self):
  import subprocess
  self.assertIn('kind=unexpected_error',d.failure_line(subprocess.CalledProcessError(0,['/private/command'])))
  self.assertIn('kind=unexpected_error',d.failure_line(SystemExit(0)))

if __name__=='__main__':unittest.main(verbosity=2)
