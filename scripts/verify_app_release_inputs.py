#!/usr/bin/env python3
"""Bind this release's exact committed source before running CI checks/builds."""
from pathlib import Path
import json,os,re,subprocess,sys
ROOT=Path(__file__).resolve().parents[1]
def git(*args):
 return subprocess.check_output(['git','-c','core.hooksPath='+os.devnull,*args],cwd=ROOT,stderr=subprocess.DEVNULL)
def require(ok,reason):
 if not ok:raise ValueError(reason)
def entries(raw):
 rows={}
 for row in raw.split(b'\0'):
  if not row:continue
  meta,name=row.split(b'\t',1);mode,kind,oid=meta.decode().split();path=name.decode()
  require(mode in ('100644','100755','160000') and path not in rows,'invalid source entry')
  rows[path]={'mode':mode,'kind':kind,'git_blob':oid}
 return rows
def verify():
 cfg=json.loads((ROOT/'scripts/app-release.json').read_text());build=cfg['build'];require(type(build) is int and build in (427,428,429,430,431,432,433,434,435,436,437),'wrong reviewed release build')
 name=f'scripts/app-build-inputs-{build}.json';manifest=json.loads((ROOT/name).read_text())
 require(set(manifest)=={'schema','build','parent','excluded_manifest_path','files'} and manifest['schema']==1 and manifest['build']==build and manifest['excluded_manifest_path']==name,'invalid input declaration')
 head=git('rev-parse','HEAD').decode().strip();require(re.fullmatch('[a-f0-9]{40}',head) is not None,'invalid HEAD')
 if os.environ.get('GITHUB_ACTIONS')=='true':require(head==os.environ.get('GITHUB_SHA'),'checkout differs from workflow commit')
 require(git('rev-list','--parents','-n','1',head).decode().split()==[head,manifest['parent']],'release direct parent changed')
 actual=entries(git('ls-tree','-r','-z',head));require(name in actual,'missing committed release manifest');actual.pop(name)
 require(actual==manifest['files'],'committed source differs from release declaration')
 require(not git('diff','--no-ext-diff','--ignore-submodules=all','HEAD','--'),'tracked source differs from committed release')
 require(not git('ls-files','--others','--exclude-standard','-z'),'unreviewed untracked source before build')
 print(f'EXACT_APP_RELEASE_INPUTS_OK build={build} files={len(actual)}; not runtime proof')
if __name__=='__main__':verify()
