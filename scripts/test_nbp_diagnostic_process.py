"""Real Linux child/context/Git checks; synthetic leaf scripts, NOT native tests."""
import hashlib,json,os,select,shlex,signal,subprocess,sys,tempfile,unittest
from pathlib import Path
import nbp_ci_context as c
import nbp_diagnostic_runner as r
import nbp_diagnostic_journal as j
from nbp_diagnostic_registry import COMMAND_TO_ID
HERE=Path(__file__).resolve().parent
LEAVES=('test_app_release.py','test_private_release.py','test_app_release_recovery.py')
LEAF='''import os,sys,json
from pathlib import Path
name=Path(__file__).name
with open(os.environ['FIXTURE_EVENTS'],'a') as f:
 f.write(json.dumps({'name':name,'argv':sys.argv[1:],'native':os.getenv('V64R_REQUIRE_SWIFT'),'cwd':str(Path.cwd()),'path':os.environ['PATH']})+'\\n');f.flush()
if os.environ.get('FIXTURE_BLOCK')==name:
 print('FIXTURE_READY',flush=True)
 sys.stdin.buffer.read(1)
raise SystemExit(int(os.environ.get('FIXTURE_RC_'+name,'0')))
'''
class RealProcessTests(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory(prefix='nbp-real-child-');self.addCleanup(self.tmp.cleanup)
  self.root=Path(self.tmp.name).resolve();self.root.chmod(0o700)
  self.src=self.root/'source';self.src.mkdir(mode=0o755);(self.src/'scripts').mkdir()
  self.home=self.root/'home';self.home.mkdir(mode=0o700)
  for name in ('nbp_ci_context.py','nbp_diagnostic_registry.py','nbp_diagnostic_runner.py','nbp_diagnostic_journal.py'):
   (self.src/'scripts'/name).write_bytes((HERE/name).read_bytes())
  for name in LEAVES:(self.src/'scripts'/name).write_text(LEAF)
  for name in ('entry.py','evidence.py'):(self.src/'scripts'/name).write_text('# synthetic fixture only\n')
  self.git_env={'PATH':'/usr/bin:/bin','HOME':str(self.home),'GIT_CONFIG_GLOBAL':'/nonexistent-fixture-config','GIT_CONFIG_NOSYSTEM':'1','GIT_TERMINAL_PROMPT':'0','GIT_ALLOW_PROTOCOL':''}
  self.git('init','-q','--template=');self.git('add','.')
  self.git('-c','user.name=LocalFixture','-c','user.email=fixture@invalid','-c','commit.gpgsign=false','commit','-qm','local offline fixture')
  sha=self.git('rev-parse','HEAD');tree=self.git('rev-parse','HEAD^{tree}')
  controls={}
  for name in c.CONTROL_FILES:
   p=self.root/name;p.write_bytes(b'');p.chmod(0o600);controls[name]=str(p)
  log=self.root/'raw.log';log.write_bytes(b'');log.chmod(0o600)
  control='c'*40
  self.cfg={'schema':1,'source':{'repository':c.SOURCE,'repository_id':c.SOURCE_ID,'branch':c.BRANCH,'commit':sha,'tree':tree},'control':{'repository':c.CONTROL,'repository_id':c.CONTROL_ID,'ref':c.REF,'commit':control,'workflow_ref':c.WORKFLOW},'approval':'build:'+sha+':'+control,'delivery_approval':'static-only:'+sha,'diagnostic':{'repository':c.SOURCE,'repository_id':c.SOURCE_ID,'branch':c.BRANCH,'tag_prefix':'nbp-private-log-'},'image':dict(c.IMAGE),'max_seconds':3600,'log_limit_bytes':536870912,'runtime':{'run_id':'987654','run_attempt':1,'private_root':str(self.root),'source_root':str(self.src),'isolated_home':str(self.home),'log_path':str(log),'control_files':controls}}
  for key,name in [('entry','entry.py'),('evidence_entry','evidence.py')]:
   self.cfg[key]={'path':'scripts/'+name,'sha256':hashlib.sha256((self.src/'scripts'/name).read_bytes()).hexdigest()}
  ctx=self.root/'context.json';ctx.write_text(json.dumps(self.cfg));ctx.chmod(0o600)
  self.events=self.root/'events.jsonl'
  self.env={'PATH':str(Path(sys.executable).parent)+':/usr/bin:/bin','HOME':str(self.home),'PYTHONDONTWRITEBYTECODE':'1','PYTHONNOUSERSITE':'1','GITHUB_ACTIONS':'true','GITHUB_EVENT_NAME':'workflow_dispatch','GITHUB_REPOSITORY':c.CONTROL,'GITHUB_REPOSITORY_ID':str(c.CONTROL_ID),'GITHUB_REF':c.REF,'GITHUB_SHA':control,'GITHUB_WORKFLOW_SHA':control,'GITHUB_WORKFLOW_REF':c.WORKFLOW,'GITHUB_RUN_ID':'987654','GITHUB_RUN_ATTEMPT':'1','ImageVersion':c.IMAGE['image_version'],'RUNNER_OS':'macOS','RUNNER_ARCH':'X64','DEVELOPER_DIR':c.IMAGE['developer_dir'],'NBP_CONTEXT_FILE':str(ctx),'FIXTURE_EVENTS':str(self.events),**controls}
  j.initialize(self.cfg)
 def git(self,*args):
  p=subprocess.run(['git','-C',str(self.src),*args],env=self.git_env,capture_output=True,text=True,timeout=30)
  self.assertEqual(p.returncode,0,p.stderr);return p.stdout.strip()
 def run_body(self,body,env=None):
  return subprocess.run(['/bin/bash','-euo','pipefail','-c',body],cwd=self.src,env=env or self.env,capture_output=True,text=True,timeout=90)
 def records(self):return j.load_summary(self.cfg)
 def test_real_context_cli_retains_command_exit(self):
  cmd='python3 scripts/'+LEAVES[0];self.env['FIXTURE_RC_'+LEAVES[0]]='7'
  proc=self.run_body(r.instrument_shell(cmd+'\n',self.env))
  self.assertEqual(proc.returncode,7,proc.stderr);self.assertEqual(self.records()['records'][-1]['returncode'],7)
  self.assertEqual(len(self.events.read_text().splitlines()),1)
 def test_real_full_aggregate_preserves_order_all_failures_and_environment(self):
  commands=['python3 scripts/'+n for n in LEAVES]
  body="set +e\nsource_checks_failed=0\ntrap 'source_checks_failed=1' ERR\n"+'\n'.join(commands)+"\ntrap - ERR\nset -e\nif [ \"$source_checks_failed\" -ne 0 ]; then exit 1; fi\n"
  self.env.update({'FIXTURE_RC_'+LEAVES[0]:'3','FIXTURE_RC_'+LEAVES[2]:'5'})
  old=self.run_body(body);before=self.events.read_bytes();self.events.unlink()
  new=self.run_body(r.instrument_shell(body,self.env))
  self.assertEqual((old.returncode,new.returncode),(1,1),(old.stderr,new.stderr))
  self.assertEqual(self.events.read_bytes(),before)
  self.assertEqual([x['returncode'] for x in self.records()['records'] if x['kind']=='end'],[3,0,5])
 def test_real_failfast_does_not_start_second_leaf(self):
  self.env['FIXTURE_RC_'+LEAVES[0]]='11'
  body='\n'.join('python3 scripts/'+n for n in LEAVES)+'\n'
  proc=self.run_body(r.instrument_shell(body,self.env))
  self.assertEqual(proc.returncode,11,proc.stderr);self.assertEqual(len(self.events.read_text().splitlines()),1)
  self.assertEqual(len(self.records()['records']),2)
 def test_invalid_real_context_blocks_leaf_and_journal(self):
  self.env['GITHUB_RUN_ATTEMPT']='2'
  proc=self.run_body(r.instrument_shell('python3 scripts/'+LEAVES[0]+'\n',self.env))
  self.assertNotEqual(proc.returncode,0);self.assertFalse(self.events.exists());self.assertEqual(self.records()['records'],[])
  self.assertEqual(proc.stderr.strip(),r.FIXED_ERROR)
 def test_real_effective_cwd_from_outside_and_wrong_target(self):
  self.assertNotEqual(Path.cwd(),self.src)
  cmd='python3 scripts/'+LEAVES[0]
  result=r.run_selected(cmd,env=self.env,cwd=self.src)
  self.assertEqual(result.returncode,0);count=len(self.records()['records'])
  with self.assertRaises(c.Refusal):r.run_selected(cmd,env=self.env,cwd=self.root)
  self.assertEqual(len(self.records()['records']),count)
  self.assertEqual(len(self.events.read_text().splitlines()),1)
 def test_real_group_cancel_leaves_partial_and_does_not_continue(self):
  self.env['FIXTURE_BLOCK']=LEAVES[0]
  body=r.instrument_shell('\n'.join('python3 scripts/'+n for n in LEAVES)+'\n',self.env)
  p=subprocess.Popen(['/bin/bash','-euo','pipefail','-c',body],cwd=self.src,env=self.env,stdin=subprocess.PIPE,stdout=subprocess.PIPE,stderr=subprocess.PIPE,start_new_session=True)
  try:
   self.assertTrue(select.select([p.stdout],[],[],30)[0]);self.assertEqual(p.stdout.readline(),b'FIXTURE_READY\n')
   # Match public Supervisor: all descendants remain in its one process group.
   os.killpg(p.pid,signal.SIGTERM);p.communicate(timeout=15)
   self.assertEqual(p.returncode,-15);self.assertEqual(len(self.events.read_text().splitlines()),1)
   d=self.records();self.assertEqual(d['coverage'],'partial');self.assertEqual(len(d['unfinished']),1)
  finally:
   try:os.killpg(p.pid,signal.SIGKILL)
   except ProcessLookupError:pass
   p.communicate(timeout=10)

if __name__=='__main__':unittest.main(verbosity=2)
