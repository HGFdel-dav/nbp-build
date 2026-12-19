"""Offline public Actions wiring: execute the actual bash body with fake tools.
Only /usr/bin/xcrun is replaced by a disposable probe, to run on Linux/iSH.
No real SDK, compiler, gem install, Mozilla fetch, CI trigger or model request.
"""
from pathlib import Path
import json,os,re,shutil,subprocess,sys,tempfile,unittest
import yaml
from single_repo_legacy_projection import historical_text
ROOT=Path(__file__).resolve().parents[1]
NAME='Prepare pinned Gecko engine and register project'
SDK='/Applications/Xcode_26.0.1.app/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS26.0.sdk'
SHA='7'*40
TOOLS=r'''import json,os,signal,sys
from pathlib import Path
name=Path(sys.argv[0]).name;a=sys.argv[1:]
if name=='git':
 assert a==['rev-parse','HEAD'];print(os.environ.get('FAKE_HEAD','7'*40));sys.exit()
if name=='xcrun':
 assert a[:2]==['--sdk','iphoneos']
 print(os.environ['FAKE_SDK'] if a[2]=='--show-sdk-path' else os.environ.get('FAKE_VERSION','26.0'));sys.exit()
if name=='gem':
 assert a==['install','xcodeproj','--version','1.27.0','--no-document','--install-dir',os.environ['GEM_HOME']];stage='gem'
 assert os.environ['GEM_HOME']==os.environ['GEM_PATH']==os.environ['RUNNER_TEMP']+'/gecko-project-gems'
else:
 assert name=='python3';stage=a[0]
 assert stage in ('scripts/prepare_gecko_engine.py','scripts/prepare_gecko_browser.py','scripts/verify_gecko_engine.py')
 assert os.environ['MINIS_GECKO_CI_BUILD_APPROVED']=='1'
 if stage.endswith('prepare_gecko_engine.py'):
  assert a[1:]==['--build','--sdk',os.environ['FAKE_SDK'],'--work',os.environ['RUNNER_TEMP']+'/gecko-source']
 elif stage.endswith('prepare_gecko_browser.py'):assert a[1:]==['--project-only']
 else:assert len(a)==1
with open(os.environ['EVENTS'],'a') as f:f.write(json.dumps(stage)+'\n')
if os.environ.get('CANCEL')==stage:os.kill(os.getppid(),signal.SIGTERM);sys.exit(143)
if os.environ.get('FAIL')==stage:sys.exit(37)
'''
class PublicGeckoPipeline(unittest.TestCase):
 def setUp(self):
  self.wf=yaml.load(historical_text(ROOT/'.github/workflows/openminis-app.yml'),Loader=yaml.BaseLoader)
  self.steps=self.wf['jobs']['build']['steps'];matches=[s for s in self.steps if s.get('name')==NAME]
  self.assertEqual(len(matches),1);self.step=matches[0]
 def execute(self,changes=None):
  with tempfile.TemporaryDirectory(prefix='public-gecko-offline-') as td:
   p=Path(td);tools=p/'bin';tools.mkdir();events=p/'events'
   for name in ('git','xcrun','python3','gem'):
    q=tools/name;q.write_text('#!'+sys.executable+'\n'+TOOLS);q.chmod(0o700)
   env={'PATH':str(tools)+os.pathsep+os.defpath,'HOME':td,'RUNNER_TEMP':td,'EVENTS':str(events),'FAKE_SDK':SDK,'GITHUB_SHA':SHA,'MINIS_GECKO_COMPAT_BUILD':'1','MINIS_GECKO_COMPAT_APPROVAL':'build:'+SHA,'MINIS_GECKO_CI_BUILD_APPROVED':'1',**(changes or {})}
   body=self.step['run'];self.assertEqual(body.count('/usr/bin/xcrun'),2)
   body=body.replace('/usr/bin/xcrun',str(tools/'xcrun'))
   proc=subprocess.run([shutil.which('bash'),'-c',body],cwd=p,env=env,stdin=subprocess.DEVNULL,capture_output=True,text=True,timeout=15)
   rows=[json.loads(line) for line in events.read_text().splitlines()] if events.exists() else []
   return proc,rows
 def test_native_engine_and_project_precede_single_app_compile(self):
  names=[s.get('name') for s in self.steps]
  self.assertLess(names.index('Build native libraries'),names.index(NAME))
  self.assertLess(names.index(NAME),names.index('Build fixed v64 repair source'))
  self.assertLess(names.index('Build fixed v64 repair source'),names.index('Package without adding elevated entitlements'))
  self.assertEqual(self.step['if'],"env.APP_MODE == 'build' && env.MINIS_GECKO_COMPAT_BUILD == '1'")
  self.assertEqual(self.wf['env']['MINIS_GECKO_COMPAT_BUILD'], '0')
  self.assertEqual(self.step['env'],{'MINIS_GECKO_CI_BUILD_APPROVED':'1','MINIS_GECKO_COMPAT_APPROVAL':'build:${{ github.sha }}'})
  self.assertNotIn('continue-on-error',self.step);self.assertNotIn('cache-hit',self.step['run'])
 def test_exact_existing_preparation_chain_runs_once(self):
  proc,rows=self.execute();self.assertEqual(proc.returncode,0,proc.stderr)
  self.assertEqual(rows,['scripts/prepare_gecko_engine.py','gem','scripts/prepare_gecko_browser.py','scripts/verify_gecko_engine.py'])
 def test_each_failure_stops_without_retry_or_later_stage(self):
  stages=['scripts/prepare_gecko_engine.py','gem','scripts/prepare_gecko_browser.py','scripts/verify_gecko_engine.py']
  for index,stage in enumerate(stages):
   with self.subTest(stage=stage):
    proc,rows=self.execute({'FAIL':stage});self.assertEqual(proc.returncode,37,proc.stderr);self.assertEqual(rows,stages[:index+1])
 def test_engine_cancellation_cannot_reach_project_registration(self):
  proc,rows=self.execute({'CANCEL':'scripts/prepare_gecko_engine.py'})
  self.assertLess(proc.returncode,0);self.assertEqual(rows,['scripts/prepare_gecko_engine.py'])
 def test_wrong_commit_sdk_or_flavor_stops_before_engine(self):
  for change in ({'FAKE_HEAD':'8'*40},{'MINIS_GECKO_COMPAT_APPROVAL':'build:'+'8'*40},{'MINIS_GECKO_COMPAT_BUILD':'0'},{'FAKE_VERSION':'15.5'},{'FAKE_SDK':'/wrong/iPhoneOS26.0.sdk'}):
   with self.subTest(change=change):
    proc,rows=self.execute(change);self.assertNotEqual(proc.returncode,0);self.assertEqual(rows,[])
 def test_preflight_covers_new_wiring_and_host_architecture(self):
  preflight=self.wf['jobs']['preflight-linux']['steps'];body=next(s['run'] for s in preflight if s.get('name','').startswith('Cheap Linux'))
  self.assertIn('python3 scripts/test_gecko_host_tools.py',body)
  self.assertIn('python3 scripts/test_cm406_effective_sdk.py',body)
  self.assertIn('python3 scripts/test_cm406_effective_sdk_public_recipe.py',body)
  self.assertIn('"$RUNNER_TEMP/openminis-workflow-tools/bin/python" scripts/test_public_gecko_pipeline.py',body)
  self.assertEqual(self.wf['jobs']['build']['needs'],'[preflight-linux]' if isinstance(self.wf['jobs']['build']['needs'],str) else ['preflight-linux'])
 def test_private_ipa_boundary_and_original_source_gate_are_not_weakened(self):
  self.assertEqual(self.wf['permissions']['contents'],'read')
  self.assertEqual(set(self.wf['on']),{'workflow_dispatch'})
  self.assertEqual(self.wf['jobs']['build']['environment'],'private-build')
  gate=next(s for s in self.steps if s.get('id')=='source_gate');self.assertEqual(gate['continue-on-error'],'false')
  seal=next(s for s in self.steps if s.get('name')=='Seal verified IPA for private delivery')
  upload=next(s for s in self.steps if s.get('name')=='Upload IPA delivery envelope')
  self.assertEqual(seal['run'],'bash scripts/seal_origin_ipa.sh "$APP_IPA" "$RUNNER_TEMP/openminis-private.cms"')
  self.assertLess(self.steps.index(seal),self.steps.index(upload))
  self.assertEqual(upload['with']['path'],'${{ runner.temp }}/openminis-private.cms')
  for s in self.steps:
   if s.get('uses','').startswith('actions/upload-artifact@'):
    for line in s['with']['path'].splitlines():
     self.assertNotIn('.ipa',line.lower());self.assertNotIn('Payload',line);self.assertNotIn('DerivedData',line)
  publish=next(s for s in self.steps if s.get('name')=='Publish beta release for the in-app updater')
  self.assertIn("env.APP_PUBLISH_ALLOWED == '1'",publish['if'])
 def test_gecko_profile_requires_preparation_instead_of_wk_blanket_rejection(self):
  from test_webkit_test_profile_406 import verify_browser_workflow
  text=historical_text(ROOT/'.github/workflows/openminis-app.yml');verify_browser_workflow(text,True)
  for command in ('python3 scripts/prepare_gecko_engine.py --build','python3 scripts/prepare_gecko_browser.py --project-only','python3 scripts/verify_gecko_engine.py'):
   with self.subTest(command=command),self.assertRaises(ValueError):verify_browser_workflow(text.replace(command,'echo skipped'),True)
  with self.assertRaises(ValueError):verify_browser_workflow(text.replace("MINIS_GECKO_CI_BUILD_APPROVED: '1'","MINIS_GECKO_CI_BUILD_APPROVED: '0'"),True)
  with self.assertRaises(ValueError):verify_browser_workflow(text.replace('name: Build fixed v64 repair source','name: unsupported'),True)
 def test_wk_profile_still_rejects_every_gecko_injection_token(self):
  from test_webkit_test_profile_406 import verify_browser_workflow
  verify_browser_workflow('name: Build fixed v64 repair source',False)
  for token in ('prepare_gecko_engine','verify_gecko_engine','integrate_gecko_project','MINIS_GECKO_CI_BUILD_APPROVED','test_gecko_browser'):
   with self.subTest(token=token),self.assertRaises(ValueError):verify_browser_workflow(token,False)
 def test_public_shell_steps_parse_without_execution(self):
  for s in self.steps:
   if 'run' in s:
    body=re.sub(r'\$\{\{.*?\}\}','ACTION_VALUE',s['run'])
    proc=subprocess.run([shutil.which('bash'),'-n'],input=body,capture_output=True,text=True)
    self.assertEqual(proc.returncode,0,s.get('name','?')+': '+proc.stderr)
if __name__=='__main__':unittest.main(verbosity=2)
