"""Private GitHub-control context for the existing exact-source build recipe.
Not a sandbox, not an approval factory. No network or token lookup performed here.
"""
from pathlib import Path
import hashlib,json,os,platform,re,stat,subprocess
SOURCE='Niubiprass/OpenMinis';SOURCE_ID=1392495730
BRANCH='ios15-160652-four-features'
CONTROL='HGFdel-dav/nbp-build';CONTROL_ID=1485508175
REF='refs/heads/main';WORKFLOW=CONTROL+'/.github/workflows/manual.yml@'+REF
CONTROL_FILES=('GITHUB_ENV','GITHUB_OUTPUT','GITHUB_STATE','GITHUB_STEP_SUMMARY','GITHUB_PATH')
IMAGE={'os_version':'15.8.2','os_build':'24H232','image_version':'20261130.0572.1','xcode_version':'26.0.1','xcode_build':'17A400','developer_dir':'/Applications/Xcode_26.0.1.app/Contents/Developer'}
IDENTITY=('GITHUB_ACTIONS','GITHUB_EVENT_NAME','GITHUB_REPOSITORY','GITHUB_REPOSITORY_ID','GITHUB_REF','GITHUB_SHA','GITHUB_WORKFLOW_SHA','GITHUB_WORKFLOW_REF','GITHUB_RUN_ID','GITHUB_RUN_ATTEMPT','RUNNER_OS','RUNNER_ARCH','ImageVersion')
class Refusal(ValueError):pass

def need(ok,reason):
 if not ok:raise Refusal(reason)
def hex40(v):return isinstance(v,str) and re.fullmatch('[0-9a-f]{40}',v) is not None
def unique(pairs):
 d=dict(pairs);need(len(d)==len(pairs),'duplicate_context_key');return d

def regular(path,root=None,limit=65536,read=True):
 p=Path(path);need(p.is_absolute(),'absolute_private_path_required')
 need(not p.is_symlink(),'private_file_symlink_refused')
 if root is not None:need(p.resolve(strict=True).is_relative_to(root),'private_file_outside_root')
 fd=os.open(p,os.O_RDONLY|os.O_NOFOLLOW)
 try:
  s=os.fstat(fd);need(stat.S_ISREG(s.st_mode) and stat.S_IMODE(s.st_mode)==0o600 and s.st_uid==os.getuid() and 0<=s.st_size<=limit,'private_file_mode_owner_or_size')
  if not read:return None
  with os.fdopen(fd,'rb',closefd=False) as f:data=f.read(limit+1)
  need(len(data)<=limit,'private_file_limit');return data
 finally:os.close(fd)

def directory(path,root=None,mode=None):
 need(isinstance(path,str) and Path(path).is_absolute(),'absolute_private_directory_required')
 p=Path(path);s=p.lstat();need(stat.S_ISDIR(s.st_mode) and not p.is_symlink() and s.st_uid==os.getuid(),'unsafe_private_directory')
 p=p.resolve(strict=True)
 if mode is not None:need(stat.S_IMODE(s.st_mode)==mode,'private_directory_mode')
 if root is not None:need(p!=root and p.is_relative_to(root),'private_directory_outside_root')
 return p

def git(root,*args):
 e={'PATH':os.defpath,'GIT_CONFIG_NOSYSTEM':'1','GIT_CONFIG_GLOBAL':'/nonexistent-nbp-global-config','GIT_TERMINAL_PROMPT':'0','GIT_NO_LAZY_FETCH':'1','GIT_ALLOW_PROTOCOL':''}
 p=subprocess.run(['git','--no-pager','-c','core.hooksPath=/nonexistent-nbp-hooks',*args],cwd=root,env=e,stdout=subprocess.PIPE,stderr=subprocess.PIPE,timeout=30)
 need(p.returncode==0,'private_Git_identity_unavailable');return p.stdout.decode('ascii').strip()

def digest(p):
 h=hashlib.sha256()
 with p.open('rb') as f:
  for b in iter(lambda:f.read(65536),b''):h.update(b)
 return h.hexdigest()

def load(root,env):
 need(not any(k.startswith('CM_') for k in env),'mixed_CI_context_refused')
 need(env.get('GITHUB_ACTIONS')=='true' and env.get('GITHUB_EVENT_NAME')=='workflow_dispatch','trusted_manual_GitHub_context_required')
 need(env.get('RUNNER_OS')=='macOS' and env.get('RUNNER_ARCH')=='ARM64','GitHub_arm64_host_required')
 path=env.get('NBP_CONTEXT_FILE');need(isinstance(path,str) and path,'private_context_missing')
 raw=regular(path);cfg=json.loads(raw,object_pairs_hook=unique)
 need(type(cfg) is dict and type(cfg.get('schema')) is int and cfg['schema']==1,'private_context_schema')
 need(set(cfg)=={'schema','source','control','entry','evidence_entry','approval','delivery_approval','diagnostic','image','max_seconds','log_limit_bytes','runtime'},'private_context_fields')
 source=cfg['source'];control=cfg['control'];runtime=cfg['runtime'];diag=cfg['diagnostic']
 need(type(source) is type(control) is type(runtime) is type(diag) is dict,'private_context_object_types')
 need(set(source)=={'repository','repository_id','branch','commit','tree'} and source['repository']==SOURCE and type(source['repository_id']) is int and source['repository_id']==SOURCE_ID and source['branch']==BRANCH and hex40(source['commit']) and hex40(source['tree']),'private_source_identity')
 need(set(control)=={'repository','repository_id','ref','commit','workflow_ref'} and control['repository']==CONTROL and type(control['repository_id']) is int and control['repository_id']==CONTROL_ID and control['ref']==REF and control['workflow_ref']==WORKFLOW and hex40(control['commit']),'public_control_identity')
 need(set(diag)=={'repository','repository_id','branch','tag_prefix'} and diag['repository']==SOURCE and type(diag['repository_id']) is int and diag['repository_id']==SOURCE_ID and diag['branch']==BRANCH and diag['tag_prefix']=='nbp-private-log-','private_diagnostic_identity')
 need(cfg['approval']=='build:'+source['commit']+':'+control['commit'] and cfg['delivery_approval']=='static-only:'+source['commit'],'independent_commit_approvals_required')
 need(cfg['image']==IMAGE and type(cfg['max_seconds']) is int and cfg['max_seconds']==3600 and type(cfg['log_limit_bytes']) is int and cfg['log_limit_bytes']==536870912,'reviewed_image_and_limits_required')
 need(set(runtime)=={'run_id','run_attempt','private_root','source_root','log_path','isolated_home','control_files'},'build_runtime_fields')
 runid=runtime['run_id'];need(isinstance(runid,str) and re.fullmatch('[1-9][0-9]{0,19}',runid) and type(runtime['run_attempt']) is int and runtime['run_attempt']==1,'one_GitHub_attempt_required')
 expected={'GITHUB_REPOSITORY':CONTROL,'GITHUB_REPOSITORY_ID':str(CONTROL_ID),'GITHUB_REF':REF,'GITHUB_SHA':control['commit'],'GITHUB_WORKFLOW_SHA':control['commit'],'GITHUB_WORKFLOW_REF':WORKFLOW,'GITHUB_RUN_ID':runid,'GITHUB_RUN_ATTEMPT':'1','ImageVersion':IMAGE['image_version']}
 need(all(env.get(k)==v for k,v in expected.items()),'GitHub_runtime_identity_mismatch')
 need(not env.get('ACTIONS_STEP_DEBUG') and not env.get('ACTIONS_RUNNER_DEBUG'),'debug_context_refused')
 private=directory(runtime['private_root'],mode=0o700);home=directory(runtime['isolated_home'],private,0o700);src=directory(runtime['source_root'],private)
 need(src!=home and not src.is_relative_to(home) and not home.is_relative_to(src),'private_source_home_overlap')
 need(Path(root).resolve(strict=True)==src,'not_selected_private_checkout')
 need(Path(path).resolve(strict=True).is_relative_to(private) and not Path(path).resolve().is_relative_to(src),'context_file_outside_private_metadata')
 regular(path,private);regular(runtime['log_path'],private,cfg['log_limit_bytes'],read=False)
 need(not Path(runtime['log_path']).resolve().is_relative_to(src),'log_inside_source_refused')
 need(env.get('HOME')==str(home),'isolated_home_required')
 files=runtime['control_files'];need(type(files) is dict and set(files)==set(CONTROL_FILES),'isolated_control_files_required')
 for key,value in files.items():
  regular(value,private);need(not Path(value).resolve().is_relative_to(src),'control_file_inside_source')
  # Driver may create a further private GITHUB_ENV for its pre-existing recipe.
  actual=env.get(key);need(isinstance(actual,str),'missing_isolated_control_file')
  regular(actual,private);need(not Path(actual).resolve().is_relative_to(src),'public_control_file_refused')
  if key!='GITHUB_ENV':need(actual==value,'control_file_identity_changed')
 need(len(set(map(str,files.values())))==len(files),'control_files_must_be_distinct')
 need(env.get('DEVELOPER_DIR')==IMAGE['developer_dir'],'reviewed_Xcode_selection_required')
 for key in ('NBP_SOURCE_TOKEN','NBP_EVIDENCE_TOKEN','NBP_DELIVERY_TOKEN','NBP_PRIVATE_CONFIG','GITHUB_TOKEN','GH_TOKEN','GITHUB_TOKEN_QQ','ACTIONS_RUNTIME_TOKEN','ACTIONS_RESULTS_URL','ACTIONS_CACHE_URL'):
  need(key not in env,'excess_credential_or_output_channel_in_build')
 need(git(src,'rev-parse','HEAD')==source['commit'] and git(src,'rev-parse','HEAD^{tree}')==source['tree'],'private_source_commit_tree_mismatch')
 for key in ('entry','evidence_entry'):
  e=cfg[key];need(type(e) is dict and set(e)=={'path','sha256'} and isinstance(e['path'],str) and re.fullmatch(r'scripts/[A-Za-z0-9_.-]+\.py',e['path']) and re.fullmatch('[0-9a-f]{64}',e['sha256']),'private_entry_declaration')
  f=src/e['path'];need(f.is_file() and not f.is_symlink() and f.resolve().is_relative_to(src) and digest(f)==e['sha256'],'private_entry_identity')
 return cfg


def build_environment(env):
 keys=set(IDENTITY)|set(CONTROL_FILES)|{'PATH','HOME','TMPDIR','USER','LOGNAME','LANG','LC_ALL','TZ','DEVELOPER_DIR','PYTHONUNBUFFERED','PYTHONDONTWRITEBYTECODE','CI','NBP_CONTEXT_FILE','MINIS_GECKO_COMPAT_BUILD','MINIS_GECKO_COMPAT_APPROVAL'}
 return {k:v for k,v in env.items() if k in keys}

class Context:
 def __init__(self,cfg):self.cfg=cfg
 def authorize(self,root,env,head):
  current=load(root,env);need(current==self.cfg,'private_context_changed')
  need(head==current['source']['commit'],'selected_private_HEAD_mismatch')
  need(env.get('OPENMINIS_PRIVATE_DELIVERY_APPROVAL')==current['delivery_approval'] and bool(env.get('OPENMINIS_PRIVATE_ARTIFACT_TOKEN')),'private_delivery_grant_missing')
  need(env.get('MINIS_GECKO_COMPAT_BUILD')=='1' and env.get('MINIS_GECKO_COMPAT_APPROVAL')=='build:'+head,'full_engine_grant_missing')
 def verify_host(self,env):
  need(platform.system()=='Darwin' and platform.machine()=='arm64','Apple_silicon_host_required')
  for flag,value in (('-productVersion',IMAGE['os_version']),('-buildVersion',IMAGE['os_build'])):
   need(subprocess.check_output(['/usr/bin/sw_vers',flag],env=env,text=True).splitlines()==[value],'GitHub_macOS_image_mismatch')
  need(env.get('ImageVersion')==IMAGE['image_version'] and env.get('DEVELOPER_DIR')==IMAGE['developer_dir'],'GitHub_selected_image_mismatch')
 def work(self):return Path(self.cfg['runtime']['private_root'])
 def complete(self):
  c=self.cfg;r=c['runtime'];p=Path(r['private_root'])/'result.json'
  value={'schema':1,'source_commit':c['source']['commit'],'control_commit':c['control']['commit'],'run_id':r['run_id'],'status':'build_verified_private_delivery_complete'}
  fd=os.open(p,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
  with os.fdopen(fd,'w') as f:json.dump(value,f,sort_keys=True);f.write('\n');f.flush();os.fsync(f.fileno())

def from_environment(root,env):return Context(load(root,env))
