"""Offline runner contracts: real journal, synthetic subprocess outcomes only."""
import ast,contextlib,copy,io,json,os,shlex,subprocess,sys,tempfile,unittest
from pathlib import Path
from unittest import mock
import yaml
import nbp_diagnostic_runner as r
import nbp_diagnostic_journal as j
import nbp_diagnostic_registry as reg
import ci_select_tests as sel
ROOT=Path(__file__).resolve().parents[1]

class RunnerTests(unittest.TestCase):
 def setUp(self):
  self.temp=tempfile.TemporaryDirectory(prefix='diagnostic-runner-');self.addCleanup(self.temp.cleanup)
  self.root=Path(self.temp.name).resolve();self.root.chmod(0o700);src=self.root/'source';src.mkdir(mode=0o755)
  self.cfg={'source':{'commit':'a'*40},'runtime':{'run_id':'987','run_attempt':1,'private_root':str(self.root),'source_root':str(src)}}
  j.initialize(self.cfg);self.cid=reg.COMMAND_TO_ID['python3 scripts/test_multikey_scope_20261207.py'] if 'python3 scripts/test_multikey_scope_20261207.py' in reg.COMMAND_TO_ID else reg.COMMAND_TO_ID['V64R_REQUIRE_SWIFT=1 python3 scripts/test_multikey_scope_20261207.py']
  self.env={'PATH':'/usr/bin:/bin','NBP_CONTEXT_FILE':'/unused-fixture-context'}
  self.cp=mock.patch.object(r,'context',return_value=self.cfg);self.cp.start();self.addCleanup(self.cp.stop)
  for name in ('socket.socket','socket.create_connection'):
   p=mock.patch(name,side_effect=AssertionError('network forbidden'));p.start();self.addCleanup(p.stop)
 def summary(self):return j.load_summary(self.cfg)
 def test_failure_uses_real_returncode_and_never_retries(self):
  args=['/synthetic/python','scripts/test_multikey_scope_20261207.py']
  with mock.patch.object(r.subprocess,'run',return_value=subprocess.CompletedProcess(args,7)) as run:
   r.launch(self.cfg,self.cid,args,self.env)
   self.assertEqual(run.call_count,1);self.assertEqual(run.call_args.args[0],args)
   self.assertNotIn('NBP_DIAGNOSTIC_COMMAND',self.env)
  s=self.summary();self.assertEqual(s['coverage'],'complete');self.assertEqual(s['records'][-1]['returncode'],7)
 def test_check_true_propagates_original_error_after_record(self):
  with mock.patch.object(r.subprocess,'run',return_value=subprocess.CompletedProcess(['fixture'],9)),self.assertRaises(subprocess.CalledProcessError) as caught:
   r.launch(self.cfg,self.cid,['fixture'],self.env,check=True)
  self.assertEqual(caught.exception.returncode,9);self.assertEqual(self.summary()['records'][-1]['returncode'],9)
 def test_multiple_failures_and_nested_tickets_are_not_overwritten(self):
  outer=j.append_event(self.cfg,{'kind':'start','command_id':self.cid})
  with mock.patch.object(r.subprocess,'run',side_effect=[subprocess.CompletedProcess([],3),subprocess.CompletedProcess([],5)]):
   for _ in range(2):r.launch(self.cfg,self.cid,['fixture'],self.env)
  j.append_event(self.cfg,{'kind':'end','command_id':self.cid,'ticket':outer,'returncode':1})
  self.assertEqual([x['returncode'] for x in self.summary()['records'] if x['kind']=='end'],[3,5,1])
 def test_cancel_timeout_launch_failure_leave_partial_no_fabricated_exit(self):
  for error in (KeyboardInterrupt(),subprocess.TimeoutExpired(['synthetic'],1),OSError(2,'synthetic')):
   with self.subTest(kind=type(error).__name__),mock.patch.object(r.subprocess,'run',side_effect=error):
    with self.assertRaises(type(error)):r.launch(self.cfg,self.cid,['fixture'],self.env)
  s=self.summary();self.assertEqual(s['coverage'],'partial');self.assertEqual(len(s['unfinished']),3)
 def test_signed_signal_is_not_rewritten_in_journal(self):
  with mock.patch.object(r.subprocess,'run',return_value=subprocess.CompletedProcess([], -15)):
   r.launch(self.cfg,self.cid,[],self.env)
  self.assertEqual(self.summary()['records'][-1]['returncode'],-15)
 def test_journal_refusal_prevents_dispatch(self):
  with mock.patch.object(j,'append_event',side_effect=j.Refused()),mock.patch.object(r.subprocess,'run') as run:
   with self.assertRaises(j.Refused):r.launch(self.cfg,self.cid,['fixture'],self.env)
   run.assert_not_called()
 def test_legacy_commands_are_unwrapped_and_environment_unchanged(self):
  body='set +e\npython3 scripts/test_multikey_scope_20261207.py\n'
  self.assertEqual(r.instrument_shell(body,{}),body)
  with mock.patch.object(r.subprocess,'run',return_value=subprocess.CompletedProcess([],0)) as run:
   r.run_process(['/host/python','scripts/test_cm406_private_delivery.py'],env={'PATH':'/usr/bin'},check=True)
   self.assertEqual(run.call_args.kwargs['env'],{'PATH':'/usr/bin'});self.assertTrue(run.call_args.kwargs['check'])
  self.assertEqual(self.summary()['records'],[])
 def test_direct_script_retains_selected_interpreter_argv(self):
  self.env['RUNNER_TEMP']='/private/tools'
  args=['/private/tools/openminis-workflow-tools/bin/python','scripts/test_gecko_full_build_20261204.py']
  with mock.patch.object(r.subprocess,'run',return_value=subprocess.CompletedProcess(args,0)) as run:
   r.run_process(args,env=self.env,check=True)
   self.assertEqual(run.call_args.args[0],args)
  self.assertEqual(self.summary()['records'][0]['command_id'],reg.COMMAND_TO_ID['python3 scripts/test_gecko_full_build_20261204.py'])
 def test_argument_boundaries_and_interpreter_do_not_alias(self):
  good=[sys.executable,'scripts/test_gecko_host_tools.py']
  self.assertEqual(r.command_for_process(good,self.env),reg.COMMAND_TO_ID['python3 scripts/test_gecko_host_tools.py'])
  self.assertIsNone(r.command_for_process(['/bin/echo',good[1]],self.env))
  self.assertIsNone(r.command_for_process([sys.executable,'scripts/test_gecko_compat_20261204.py --require-native'],self.env))
 def test_effective_cwd_is_given_to_real_context_validation(self):
  with mock.patch.object(r.subprocess,'run',return_value=subprocess.CompletedProcess([],0)):
   r.run_process([sys.executable,'scripts/test_gecko_host_tools.py'],env=self.env,cwd='/target/source')
   r.context.assert_called_with(self.env,'/target/source')
   r.run_selected('python3 scripts/test_gecko_host_tools.py',env=self.env,cwd='/target/source')
   r.context.assert_called_with(self.env,'/target/source')
 def test_unknown_selected_command_is_never_executed(self):
  with mock.patch.object(r.subprocess,'run') as run,self.assertRaises(ValueError):r.run_selected('python3 stolen-token',env=self.env,cwd=str(ROOT))
  run.assert_not_called()
 def test_instrumentation_roundtrips_workflow_lines_and_noncommands(self):
  w=yaml.load((ROOT/'.github/workflows/openminis-app.yml').read_text(),Loader=yaml.BaseLoader)
  total=0
  for job in w['jobs'].values():
   for step in job['steps']:
    body=step.get('run','');changed=r.instrument_shell(body,self.env)
    restored=[]
    for a,b in zip(body.splitlines(keepends=True),changed.splitlines(keepends=True)):
     if a.strip() in reg.COMMAND_TO_ID:
      cid=shlex.split(b)[-1];self.assertEqual(reg.COMMANDS[cid],a.strip());total+=1
      restored.append(a[:len(a)-len(a.lstrip())]+reg.COMMANDS[cid]+('\n' if a.endswith('\n') else ''))
     else:self.assertEqual(a,b);restored.append(b)
    self.assertEqual(''.join(restored),body)
  self.assertGreater(total,130)
 def test_native_phases_fixed_ids_and_expected_rejection_are_distinct(self):
  ticket=j.append_event(self.cfg,{'kind':'start','command_id':self.cid})
  env={**self.env,'NBP_DIAGNOSTIC_COMMAND':self.cid,'NBP_DIAGNOSTIC_TICKET':str(ticket)}
  with mock.patch.dict(os.environ,env,clear=True):
   r.native_phase('compile','good-6',0,'passed')
   r.native_phase('execute','bad-0',-6,'expected-rejection')
   with self.assertRaises(j.Refused):r.native_phase('stderr private-token','bad-0',0)
  phases=[x for x in self.summary()['records'] if x['kind']=='phase']
  self.assertEqual(len(phases),2);self.assertEqual(phases[1]['verdict'],'expected-rejection')
 def test_native_context_without_matching_ticket_refuses(self):
  with mock.patch.dict(os.environ,self.env,clear=True),self.assertRaises(ValueError):r.native_phase('compile','good-5',0)
 def test_smart_selection_keeps_all_failures_and_old_order(self):
  commands=sel.MACOS_ALWAYS[:2];events=[]
  def execute(cmd,**kwargs):events.append(cmd);return subprocess.CompletedProcess([],3+len(events))
  with mock.patch.dict(os.environ,self.env,clear=True),mock.patch.object(sys,'argv',['ci_select_tests','--files','x','--run']),mock.patch.object(sel,'classify_paths',return_value={'run_full':False,'groups':[],'reason':'fixture','commands':commands}),mock.patch.object(r,'run_selected',side_effect=execute),contextlib.redirect_stdout(io.StringIO()):
   self.assertEqual(sel.main(),1)
  self.assertEqual(events,commands)
 def test_linux_preflight_still_stops_at_first_failure(self):
  events=[]
  def execute(args,**kwargs):events.append(args);raise subprocess.CalledProcessError(7,args)
  with mock.patch.dict(os.environ,self.env,clear=True),mock.patch.object(sys,'argv',['ci_select_tests','--linux-preflight']),mock.patch.object(r,'run_process',side_effect=execute),contextlib.redirect_stdout(io.StringIO()),self.assertRaises(subprocess.CalledProcessError):sel.main()
  self.assertEqual(len(events),1);self.assertEqual(events[0],[sys.executable,sel.LINUX_PREFLIGHT[0]])

if __name__=='__main__':unittest.main(verbosity=2)
