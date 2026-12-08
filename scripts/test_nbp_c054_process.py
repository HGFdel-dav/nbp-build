"""Real local child+context integration, never cloud/device/actual HTTP delivery."""
from pathlib import Path
import hashlib,json,os,select,signal,subprocess,sys,time,unittest
import nbp_ci_context as ci
import nbp_diagnostic_journal as journal
from nbp_c054_trace import C054Trace
import test_nbp_diagnostic_process as previous

HERE=Path(__file__).resolve().parent
FILES=('nbp_c054_result.py','nbp_c054_trace.py','nbp_delivery_status.py',
       'test_cm406_private_delivery.py','cm406_private_delivery.py')
class ProcessTests(unittest.TestCase):
 def setup_case(self,mutation=None):
  fixture=previous.RealProcessTests();fixture.setUp();self.addCleanup(fixture.doCleanups)
  for name in FILES:(fixture.src/'scripts'/name).write_bytes((HERE/name).read_bytes())
  test=fixture.src/'scripts/test_cm406_private_delivery.py';text=test.read_text()
  if mutation=='failure':
   old="        self.assertIs(result['draft'], True)";new="        self.assertIs(result['draft'], False)"
  elif mutation=='error':
   old='        self.root = Path(td.name)';new="        self.root = Path(td.name)\n        raise TypeError('SECRET_CANARY')"
  elif mutation=='cancel':
   old='    def test_check_only_two_gets_even_without_outputs(self):';new=old+"\n        import time;time.sleep(60)"
  else:old=new=None
  if old is not None:
   self.assertEqual(text.count(old),1);test.write_text(text.replace(old,new,1))
  fixture.git('add','.');fixture.git('-c','user.name=LocalFixture','-c','user.email=fixture@invalid','-c','commit.gpgsign=false','commit','-qm','local c054 observation fixture')
  fixture.cfg['source']['commit']=fixture.git('rev-parse','HEAD')
  fixture.cfg['source']['tree']=fixture.git('rev-parse','HEAD^{tree}')
  fixture.cfg['approval']='build:'+fixture.cfg['source']['commit']+':'+fixture.cfg['control']['commit']
  fixture.cfg['delivery_approval']='static-only:'+fixture.cfg['source']['commit']
  p=fixture.root/'context.json';p.write_text(json.dumps(fixture.cfg));p.chmod(0o600)
  (fixture.root/journal.NAME).unlink();journal.initialize(fixture.cfg)
  return fixture
 def completed(self,mutation,expected):
  f=self.setup_case(mutation);out=f.root/'c054-private-output.log'
  with out.open('wb') as stream:
   p=subprocess.run([sys.executable,'-Bu','scripts/nbp_diagnostic_runner.py','c054'],cwd=f.src,env=f.env,stdout=stream,stderr=subprocess.STDOUT,timeout=120)
  self.assertEqual(p.returncode,expected)
  parser=C054Trace()
  for line in out.read_text().splitlines():parser.feed(line)
  j=journal.load_summary(f.cfg);self.assertEqual(j['coverage'],'complete')
  summary=parser.summary(j);self.assertEqual(summary['coverage'],'complete')
  self.assertEqual(summary['exit_code'],expected);self.assertEqual(summary['python'][:3],list(sys.version_info[:3]))
  self.assertEqual(len(summary['cases']),16);self.assertNotIn('SECRET_CANARY',json.dumps(summary))
  return summary
 def test_real_child_context_emits_complete_original_sixteen(self):
  summary=self.completed(None,0);self.assertTrue(all(x['outcome']=='pass' for x in summary['cases']))
 def test_real_child_assertion_retains_fixed_test_id_and_original_exit_one(self):
  summary=self.completed('failure',1)
  self.assertEqual([x for x in summary['cases'] if x['outcome']!='pass'],[{'id':'t15','outcome':'failure','kind':'assertion'}])
 def test_real_child_setup_error_retains_type_without_exception_message(self):
  summary=self.completed('error',1);self.assertTrue(all(x['outcome']=='error' and x['kind']=='type' for x in summary['cases']))
 def test_real_group_cancel_keeps_partial_and_never_claims_finish(self):
  f=self.setup_case('cancel');p=subprocess.Popen([sys.executable,'-Bu','scripts/nbp_diagnostic_runner.py','c054'],cwd=f.src,env=f.env,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,start_new_session=True)
  chunks=[];deadline=time.monotonic()+30
  try:
   while b'event=start test=t01\n' not in b''.join(chunks):
    remaining=deadline-time.monotonic();self.assertGreater(remaining,0,'no bounded start marker')
    self.assertTrue(select.select([p.stdout],[],[],remaining)[0],'no bounded output')
    b=os.read(p.stdout.fileno(),4096);self.assertTrue(b,'child exited before start marker');chunks.append(b)
   os.killpg(p.pid,signal.SIGTERM);tail,_=p.communicate(timeout=15);chunks.append(tail)
   self.assertEqual(p.returncode,-signal.SIGTERM)
   text=b''.join(chunks).decode();self.assertNotIn('event=finish',text)
   parser=C054Trace()
   for line in text.splitlines():parser.feed(line)
   j=journal.load_summary(f.cfg);self.assertEqual(j['coverage'],'partial')
   summary=parser.summary(j);self.assertEqual(summary['coverage'],'partial');self.assertEqual(summary['active'],'t01');self.assertIsNone(summary['exit_code'])
  finally:
   try:os.killpg(p.pid,signal.SIGKILL)
   except ProcessLookupError:pass
   p.communicate(timeout=10)

if __name__=='__main__':unittest.main(verbosity=2)
