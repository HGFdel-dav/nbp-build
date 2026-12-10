"""Verify exact build424 source tree before network/build work. Never grants approval."""
from pathlib import Path
import json,os,re,stat,subprocess,sys
MANIFEST='scripts/gecko-build-inputs-424.json'
BASE='d847cdd6cafb2c6d9e4aca157ce6de320f81c282'
# The reviewed 424 source baseline remains BASE; this exact immutable commit is
# the sole permitted direct parent after local fixture/manifest repair commits.
PARENT='449bfbb1044138f4dcc66fb0c320999016ef0806'
SAFE={'PATH':os.defpath,'GIT_NO_LAZY_FETCH':'1','GIT_ALLOW_PROTOCOL':'','GIT_CONFIG_NOSYSTEM':'1','GIT_CONFIG_GLOBAL':os.devnull,'GIT_TERMINAL_PROMPT':'0'}
class InputRefusal(ValueError):
 """Only constant, non-secret reasons raised by this checker."""
def need(ok,message):
 if not ok:raise InputRefusal(message)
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
# Only these existing SwiftPM/Xcode cache children are declared, not the entire
# workspace or a generic cache suffix. Dependency contents are NOT source-reviewed.
CACHE_DIRS=('checkouts','repositories','artifacts')
CACHE_STATE='workspace-state.json'
DIAGNOSTIC_LIMIT=16
DIAGNOSTIC_MAX_BYTES=4096

def report_paths(reason,raw,reviewed):
 # No contents, absolute paths, raw exception text, arbitrary names or hashes.
 # Only reviewed path components and fixed cache names are displayable. Unknown
 # components retain a safe type suffix, never their original basename.
 items=[x for x in raw.split(b'\0') if x]
 known={'SPMCache',*CACHE_DIRS,CACHE_STATE}
 for name in reviewed:
  known.update(name.split('/'))
 paths=[];withheld=0
 for item in items[:DIAGNOSTIC_LIMIT]:
  try:name=item.decode('utf-8','strict')
  except UnicodeError:name=''
  if (not name or len(item)>240 or name.startswith('/') or '\\' in name
      or any(ord(c)<32 or ord(c)>126 for c in name)
      or any(c in ('','.','..') for c in name.split('/'))):
   paths.append('<withheld-unsafe-path>');withheld+=1;continue
  if re.search(r'(?i)token|secret|password|credential|keychain|cookie|authorization|private.?key|github_pat_|gh[pousr]_|@|[A-Za-z0-9_+=-]{48,}',name):
   paths.append('<withheld-sensitive-path>');withheld+=1;continue
  parts=[];hidden=False
  for part in name.split('/'):
   if part in known and re.fullmatch(r'[A-Za-z0-9_.+-]{1,64}',part):parts.append(part)
   else:
    suffix=Path(part).suffix
    if suffix not in ('.swift','.m','.mm','.h','.py','.json','.yml','.yaml','.sh','.plist','.txt','.lock'):suffix=''
    parts.append('<withheld>'+suffix);hidden=True
  paths.append('/'.join(parts));withheld+=int(hidden)
 reason=reason if reason in ('untracked-source','unapproved-spm-cache-entry') else 'source-input-refusal'
 message={'reason':reason,'total_paths':len(items),'shown':len(paths),'withheld_shown_paths':withheld,'omitted_paths':max(0,len(items)-len(paths)),'paths':paths}
 def encode():return 'BUILD_INPUT_DIAGNOSTIC '+json.dumps(message,ensure_ascii=True,separators=(',',':'))+'\n'
 while len(encode().encode('ascii'))>DIAGNOSTIC_MAX_BYTES and paths:
  removed=paths.pop();message['withheld_shown_paths']-=int('<withheld' in removed)
  message['shown']=len(paths);message['omitted_paths']=len(items)-len(paths)
 print(encode(),end='',file=sys.stderr,flush=True)

def check_spm_cache(root,reviewed):
 root=Path(root).resolve(strict=True);cache=root/'SPMCache'
 tracked=[n for n in reviewed if n=='SPMCache' or n.startswith('SPMCache/')]
 indexed=git(root,'ls-files','--cached','-z','--','SPMCache')
 need(not tracked and not indexed,'SPM dependency cache must not be tracked source')
 try:mode=cache.lstat().st_mode
 except FileNotFoundError:
  print('SPM_CACHE_BOUNDARY absent; no cache created; dependency bytes not verified',flush=True);return
 need(stat.S_ISDIR(mode) and not stat.S_ISLNK(mode),'unsafe SPM cache root type')
 need(cache.resolve(strict=True).parent==root,'SPM cache root escapes checkout')
 children=sorted(cache.iterdir(),key=lambda p:os.fsencode(p.name))
 unknown=[p for p in children if p.name not in (*CACHE_DIRS,CACHE_STATE)]
 if unknown:
  report_paths('unapproved-spm-cache-entry',b'\0'.join(os.fsencode('SPMCache/'+p.name) for p in unknown)+b'\0',reviewed)
  need(False,'unapproved SPM cache top-level entry')
 for p in children:
  mode=p.lstat().st_mode
  good=stat.S_ISDIR(mode) if p.name in CACHE_DIRS else stat.S_ISREG(mode)
  need(good and not stat.S_ISLNK(mode),'unsafe SPM cache entry type')
  need(p.resolve(strict=True).parent==cache,'SPM cache entry escapes cache')
  # Do not follow checkout/repository aliases into an unbounded external root.
  # This is only a directory boundary check, never a recursive dependency audit.
  if p.name in ('checkouts','repositories'):
   for child in p.iterdir():
    mode=child.lstat().st_mode
    need(stat.S_ISDIR(mode) and not stat.S_ISLNK(mode),'unsafe SPM checkout or repository root')
    need(child.resolve(strict=True).parent==p,'SPM checkout or repository escapes cache')
 print('SPM_CACHE_BOUNDARY declared-layout; dependency bytes not verified',flush=True)

def verify(root,head):
 root=Path(root);need(re.fullmatch('[0-9a-f]{40}',head),'invalid selected commit')
 need(git(root,'rev-parse','HEAD').decode().strip()==head,'build source HEAD mismatch')
 header=git(root,'cat-file','-p',head).split(b'\n\n',1)[0]
 need([v for v in header.splitlines() if v.startswith(b'parent ')]==[b'parent '+PARENT.encode()],'build424 must be a one-parent child of pinned reviewed repair commit')
 path=root/MANIFEST;need(path.is_file() and not path.is_symlink(),'build input manifest missing')
 def unique(pairs):
  obj=dict(pairs);need(len(obj)==len(pairs),'duplicate manifest key');return obj
 value=json.loads(path.read_text(),object_pairs_hook=unique)
 need(type(value) is dict,'build input declaration must be an object')
 need(set(value)=={'schema','base','build','files','excluded_manifest_path'} and type(value['schema']) is int and value['schema']==1 and type(value['build']) is int and value['build']==424 and value['base']==BASE and value['excluded_manifest_path']==MANIFEST,'invalid build input declaration')
 actual=entries(git(root,'ls-tree','-r','-z',head))
 need(actual.get(MANIFEST,{}).get('mode')=='100644','input manifest must be tracked regular source')
 del actual[MANIFEST]
 need(actual==value['files'],'exact committed source tree differs from reviewed build inputs')
 # A correct committed tree is insufficient if the checked-out tracked bytes changed.
 need(not git(root,'diff','--no-ext-diff','--no-textconv','--ignore-submodules=none','HEAD','--'),'dirty tracked source before full build')
 check_spm_cache(root,actual)
 untracked=git(root,'ls-files','--others','--exclude-standard','-z')
 if untracked:report_paths('untracked-source',untracked,actual)
 need(not untracked,'unreviewed untracked source before full build')
 for p in root.glob('deps/GeckoBrowser/Engine/*'):raise ValueError('preexisting Gecko engine output is not an approved fresh build')
 print('EXACT_BUILD424_INPUTS_OK files='+str(len(actual))+'; not a build or runtime proof',flush=True)
 return len(actual)
if __name__=='__main__':
 import sys
 try:verify(Path(__file__).resolve().parents[1],os.environ.get('CM_COMMIT',''))
 except InputRefusal as error:
  print('EXACT_BUILD424_INPUTS_REFUSED: '+str(error),file=sys.stderr);raise SystemExit(1)
 except (OSError,ValueError,subprocess.CalledProcessError):
  print('EXACT_BUILD424_INPUTS_REFUSED: source/parent/manifest/checkout mismatch',file=sys.stderr);raise SystemExit(1)
