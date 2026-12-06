"""Offline context/path/receipt tests. Only disposable files; no Git or network."""
from pathlib import Path
import contextlib,copy,hashlib,json,os,tempfile,unittest
from unittest import mock
import nbp_ci_context as c
SHA='a'*40;TREE='b'*40;CONTROL_SHA='c'*40
class Fixture(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory(prefix='nbp-context-test-');self.addCleanup(self.tmp.cleanup);self.root=Path(self.tmp.name).resolve();self.root.chmod(0o700)
  self.home=self.root/'home';self.home.mkdir(mode=0o700);self.source=self.root/'src';self.source.mkdir();(self.source/'scripts').mkdir()
  self.context=self.root/'context.json';self.log=self.root/'build.log';self.log.write_bytes(b'test log');self.log.chmod(0o600)
  self.files={}
  for name in c.CONTROL_FILES:
   p=self.root/name;p.write_bytes(b'');p.chmod(0o600);self.files[name]=str(p)
  entries={}
  for key,name in [('entry','entry.py'),('evidence_entry','evidence.py')]:
   p=self.source/'scripts'/name;p.write_text('# fixture only\n');entries[key]={'path':'scripts/'+name,'sha256':hashlib.sha256(p.read_bytes()).hexdigest()}
  self.cfg={'schema':1,'source':{'repository':c.SOURCE,'repository_id':c.SOURCE_ID,'branch':c.BRANCH,'commit':SHA,'tree':TREE},'control':{'repository':c.CONTROL,'repository_id':c.CONTROL_ID,'ref':c.REF,'commit':CONTROL_SHA,'workflow_ref':c.WORKFLOW},**entries,'approval':'build:'+SHA+':'+CONTROL_SHA,'delivery_approval':'static-only:'+SHA,'diagnostic':{'repository':c.SOURCE,'repository_id':c.SOURCE_ID,'branch':c.BRANCH,'tag_prefix':'nbp-private-log-'},'image':dict(c.IMAGE),'max_seconds':3600,'log_limit_bytes':536870912,'runtime':{'run_id':'123456','run_attempt':1,'private_root':str(self.root),'source_root':str(self.source),'log_path':str(self.log),'isolated_home':str(self.home),'control_files':dict(self.files)}}
  self.env={'GITHUB_ACTIONS':'true','GITHUB_EVENT_NAME':'workflow_dispatch','GITHUB_REPOSITORY':c.CONTROL,'GITHUB_REPOSITORY_ID':str(c.CONTROL_ID),'GITHUB_REF':c.REF,'GITHUB_SHA':CONTROL_SHA,'GITHUB_WORKFLOW_SHA':CONTROL_SHA,'GITHUB_WORKFLOW_REF':c.WORKFLOW,'GITHUB_RUN_ID':'123456','GITHUB_RUN_ATTEMPT':'1','ImageVersion':c.IMAGE['image_version'],'RUNNER_OS':'macOS','RUNNER_ARCH':'ARM64','HOME':str(self.home),'PATH':os.defpath,'DEVELOPER_DIR':c.IMAGE['developer_dir'],'NBP_CONTEXT_FILE':str(self.context),'CI':'true',**self.files,'OPENMINIS_PRIVATE_ARTIFACT_TOKEN':'fixture-private-pat','OPENMINIS_PRIVATE_DELIVERY_APPROVAL':'static-only:'+SHA,'MINIS_GECKO_COMPAT_BUILD':'1','MINIS_GECKO_COMPAT_APPROVAL':'build:'+SHA}
  self.write()
  p=mock.patch.object(c,'git',side_effect=lambda root,*a:SHA if a==('rev-parse','HEAD') else TREE if a==('rev-parse','HEAD^{tree}') else self.fail('unexpected Git operation'));p.start();self.addCleanup(p.stop)
 def write(self):
  self.context.write_text(json.dumps(self.cfg));self.context.chmod(0o600)
 def loaded(self):return c.load(self.source,self.env)

class ContextTests(Fixture):
 def test_exact_context_and_approval(self):
  self.assertEqual(self.loaded(),self.cfg);obj=c.Context(self.cfg);obj.authorize(self.source,self.env,SHA)
 def test_runtime_control_identity_each_wrong_refused(self):
  for k in c.IDENTITY:
   with self.subTest(field=k),self.assertRaises(c.Refusal):c.load(self.source,{**self.env,k:'wrong'})
 def test_retries_and_nonmanual_events_refused(self):
  for key,v in [('GITHUB_RUN_ATTEMPT','2'),('GITHUB_EVENT_NAME','pull_request'),('GITHUB_EVENT_NAME','push'),('GITHUB_EVENT_NAME','workflow_run'),('GITHUB_EVENT_NAME','pull_request_target'),('GITHUB_WORKFLOW_SHA','d'*40)]:
   with self.subTest(key=key,value=v),self.assertRaises(c.Refusal):c.load(self.source,{**self.env,key:v})
 def test_no_mixed_CM_or_other_secret_channels(self):
  for k in ('CM_COMMIT','CM_TRIGGER_SOURCE','NBP_SOURCE_TOKEN','NBP_EVIDENCE_TOKEN','NBP_DELIVERY_TOKEN','NBP_PRIVATE_CONFIG','GITHUB_TOKEN','GITHUB_TOKEN_QQ','GH_TOKEN','ACTIONS_RUNTIME_TOKEN','ACTIONS_CACHE_URL','ACTIONS_RESULTS_URL','ACTIONS_STEP_DEBUG'):
   with self.subTest(field=k),self.assertRaises(c.Refusal):c.load(self.source,{**self.env,k:'not-a-real-secret'})
 def test_wrong_private_source_and_public_destination_refused(self):
  base=copy.deepcopy(self.cfg)
  for obj,key,v in [('source','repository',c.CONTROL),('source','repository_id',c.CONTROL_ID),('source','branch','main'),('diagnostic','repository',c.CONTROL),('diagnostic','repository_id',c.CONTROL_ID),('control','repository',c.SOURCE),('control','repository_id',c.SOURCE_ID)]:
   self.cfg=copy.deepcopy(base);self.cfg[obj][key]=v;self.write()
   with self.subTest(object=obj,field=key),self.assertRaises(c.Refusal):self.loaded()
 def test_wrong_sha_tree_and_approvals(self):
  base=copy.deepcopy(self.cfg)
  for obj,key,v in [('source','commit','d'*40),('source','tree','d'*40),('control','commit','d'*40)]:
   self.cfg=copy.deepcopy(base);self.cfg[obj][key]=v;self.write()
   with self.assertRaises(c.Refusal):self.loaded()
  for key in ('approval','delivery_approval'):
   self.cfg=copy.deepcopy(base);self.cfg[key]='';self.write()
   with self.assertRaises(c.Refusal):self.loaded()
 def test_exact_config_types_and_keys(self):
  base=copy.deepcopy(self.cfg)
  for key,value in [('schema',True),('schema',2),('max_seconds',True),('max_seconds',3599),('log_limit_bytes',True),('image',{}),('extra','anything')]:
   self.cfg=copy.deepcopy(base);self.cfg[key]=value;self.write()
   with self.subTest(field=key),self.assertRaises(c.Refusal):self.loaded()
 def test_invalid_context_JSON_and_duplicate_keys(self):
  for raw in ('[]','null','{"schema":1,"schema":1}','not-json'):
   self.context.write_text(raw)
   with self.assertRaises((c.Refusal,ValueError,TypeError)):self.loaded()
 def test_context_symlink_wrong_mode_and_size_refused(self):
  self.context.chmod(0o644)
  with self.assertRaises(c.Refusal):self.loaded()
  self.context.chmod(0o600);other=self.root/'other';self.context.rename(other);self.context.symlink_to(other)
  with self.assertRaises(c.Refusal):self.loaded()
  self.context.unlink();self.context.write_bytes(b' '*65537);self.context.chmod(0o600)
  with self.assertRaises(c.Refusal):self.loaded()
 def test_private_root_home_and_source_isolation(self):
  self.root.chmod(0o755)
  with self.assertRaises(c.Refusal):self.loaded()
  self.root.chmod(0o700)
  with self.assertRaises(c.Refusal):c.load(self.source,{**self.env,'HOME':str(self.root)})
  self.cfg['runtime']['source_root']=str(self.home);self.write()
  with self.assertRaises(c.Refusal):self.loaded()
 def test_control_files_outside_source_and_private_root(self):
  outside=Path(self.tmp.name).parent/'nbp-fixture-outside-does-not-exist'
  for key in c.CONTROL_FILES:
   with self.subTest(field=key),self.assertRaises((c.Refusal,OSError)):c.load(self.source,{**self.env,key:str(outside)})
  evil=self.source/'env';evil.write_bytes(b'');evil.chmod(0o600)
  with self.assertRaises(c.Refusal):c.load(self.source,{**self.env,'GITHUB_ENV':str(evil)})
 def test_private_recipe_environment_file_allowed(self):
  p=self.root/'private-recipe-env';p.write_bytes(b'');p.chmod(0o600)
  self.assertEqual(c.load(self.source,{**self.env,'GITHUB_ENV':str(p)}),self.cfg)
 def test_entry_digest_symlink_and_escape(self):
  p=self.source/self.cfg['entry']['path'];p.write_text('# different')
  with self.assertRaises(c.Refusal):self.loaded()
  self.cfg['entry']['path']='../entry.py';self.write()
  with self.assertRaises(c.Refusal):self.loaded()
 def test_build_environment_whitelist_strips_credentials(self):
  e=c.build_environment({**self.env,'OTHER_API_KEY':'fixture','NBP_PRIVATE_CONFIG':'fixture','ACTIONS_RUNTIME_TOKEN':'fixture','CM_COMMIT':'fixture'})
  for key in ('OPENMINIS_PRIVATE_ARTIFACT_TOKEN','OPENMINIS_PRIVATE_DELIVERY_APPROVAL','OTHER_API_KEY','NBP_PRIVATE_CONFIG','ACTIONS_RUNTIME_TOKEN','CM_COMMIT'):self.assertNotIn(key,e)
  self.assertEqual(e['GITHUB_REPOSITORY'],c.CONTROL);self.assertEqual(e['GITHUB_SHA'],CONTROL_SHA)
 def test_context_changed_after_load_is_refused(self):
  ctx=c.Context(self.loaded());self.cfg['entry']['sha256']='d'*64;self.write()
  with self.assertRaises(c.Refusal):ctx.authorize(self.source,self.env,SHA)
 def test_real_host_probe_expected_and_bad_OS(self):
  ctx=c.Context(self.cfg)
  with mock.patch.object(c.platform,'system',return_value='Darwin'),mock.patch.object(c.platform,'machine',return_value='arm64'),mock.patch.object(c.subprocess,'check_output',side_effect=['15.8.2\n','24H232\n']):ctx.verify_host(self.env)
  with mock.patch.object(c.platform,'system',return_value='Darwin'),mock.patch.object(c.platform,'machine',return_value='arm64'),mock.patch.object(c.subprocess,'check_output',return_value='15.7\n'),self.assertRaises(c.Refusal):ctx.verify_host(self.env)
 def test_completed_receipt_exclusive_and_private(self):
  ctx=c.Context(self.cfg);ctx.complete();p=self.root/'result.json';self.assertEqual(p.stat().st_mode&0o777,0o600)
  self.assertEqual(json.loads(p.read_text()),{'schema':1,'source_commit':SHA,'control_commit':CONTROL_SHA,'run_id':'123456','status':'build_verified_private_delivery_complete'})
  with self.assertRaises(FileExistsError):ctx.complete()

if __name__=='__main__':unittest.main(verbosity=2)
