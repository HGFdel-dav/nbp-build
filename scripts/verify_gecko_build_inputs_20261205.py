"""Verify exact build409 source tree before network/build work. Never grants approval."""
from pathlib import Path
import json,os,re,subprocess
MANIFEST='scripts/gecko-build-inputs-409.json'
BASE='0f47736f0b80992309e329d0396b429942f901c5'
SAFE={'PATH':os.defpath,'GIT_NO_LAZY_FETCH':'1','GIT_ALLOW_PROTOCOL':'','GIT_CONFIG_NOSYSTEM':'1','GIT_CONFIG_GLOBAL':os.devnull,'GIT_TERMINAL_PROMPT':'0'}
def need(ok,message):
 if not ok:raise ValueError(message)
def git(root,*args):
 return subprocess.check_output(['git','--no-pager','-c','core.hooksPath='+os.devnull,*args],cwd=root,env=SAFE,stderr=subprocess.DEVNULL)
def entries(raw):
 result={}
 for row in raw.split(b'\0'):
  if not row:continue
  metadata,name=row.split(b'\t',1);mode,kind,oid=metadata.decode().split();name=name.decode()
  need(name not in result and not name.startswith('/') and not {'','..','.'}.intersection(name.split('/')),'unsafe/duplicate source path')
  need((mode,kind) in [('100644','blob'),('100755','blob'),('160000','commit')] and re.fullmatch('[0-9a-f]{40}',oid),'unsupported source entry')
  result[name]={'mode':mode,'kind':kind,'git_blob':oid}
 return result
def verify(root,head):
 root=Path(root);need(re.fullmatch('[0-9a-f]{40}',head),'invalid selected commit')
 need(git(root,'rev-parse','HEAD').decode().strip()==head,'build source HEAD mismatch')
 header=git(root,'cat-file','-p',head).split(b'\n\n',1)[0]
 need([v for v in header.splitlines() if v.startswith(b'parent ')]==[b'parent '+BASE.encode()],'build409 must be a one-parent child of reviewed408')
 path=root/MANIFEST;need(path.is_file() and not path.is_symlink(),'build input manifest missing')
 def unique(pairs):
  obj=dict(pairs);need(len(obj)==len(pairs),'duplicate manifest key');return obj
 value=json.loads(path.read_text(),object_pairs_hook=unique)
 need(set(value)=={'schema','base','build','files','excluded_manifest_path'} and type(value['schema']) is int and value['schema']==1 and type(value['build']) is int and value['build']==409 and value['base']==BASE and value['excluded_manifest_path']==MANIFEST,'invalid build input declaration')
 actual=entries(git(root,'ls-tree','-r','-z',head))
 need(actual.get(MANIFEST,{}).get('mode')=='100644','input manifest must be tracked regular source')
 del actual[MANIFEST]
 need(actual==value['files'],'exact committed source tree differs from reviewed build inputs')
 # A correct committed tree is insufficient if the checked-out tracked bytes changed.
 need(not git(root,'diff','--no-ext-diff','--no-textconv','--ignore-submodules=none','HEAD','--'),'dirty tracked source before full build')
 need(not git(root,'ls-files','--others','--exclude-standard','-z'),'unreviewed untracked source before full build')
 for p in root.glob('deps/GeckoBrowser/Engine/*'):raise ValueError('preexisting Gecko engine output is not an approved fresh build')
 print('EXACT_BUILD409_INPUTS_OK files='+str(len(actual))+'; not a build or runtime proof',flush=True)
 return len(actual)
if __name__=='__main__':
 import sys
 try:verify(Path(__file__).resolve().parents[1],os.environ.get('CM_COMMIT',''))
 except (OSError,ValueError,subprocess.CalledProcessError):
  print('EXACT_BUILD409_INPUTS_REFUSED: source/parent/manifest/checkout mismatch',file=sys.stderr);raise SystemExit(1)
