#!/usr/bin/env python3
"""Import reviewed Gecko sources then register real framework/helper in Minis.
No network, compiler, profile access, signing or file deletion. CI can rerun this
with already imported deps, without any /var/minis or BrowserLab dependency.
"""
from pathlib import Path
import argparse, hashlib, json, os, plistlib, shutil, subprocess
ROOT=Path(__file__).resolve().parents[1]
DEST=ROOT/'deps/GeckoBrowser'
def sha(p):
 h=hashlib.sha256()
 with p.open('rb') as f:
  for b in iter(lambda:f.read(65536),b''):h.update(b)
 return h.hexdigest()
def copy_checked(source,dest,root):
 source=source.resolve(strict=True)
 assert source.is_file() and root.resolve() in source.parents, 'source path escapes import root'
 dest.parent.mkdir(parents=True,exist_ok=True)
 assert not dest.is_symlink(), 'destination symlink refused'
 if dest.exists():
  assert sha(dest)==sha(source),'refuse replacing different existing dependency: '+str(dest)
 else:shutil.copy2(source,dest)
def stage_mgb():
 src=DEST/'Transport'
 # Rebuild only the owned generated files; the vendor and current App remain intact.
 for sub,target in [('Helper/Helper.swift','Stage/Helper/Helper.swift'),('Helper/main.m','Stage/Helper/main.m'),('Runtime/GeckoRuntime+MinisReceiver.swift','Stage/GeckoView/Runtime/GeckoRuntime+MinisReceiver.swift')]:
  source=src/sub;dest=DEST/'Generated'/target
  assert source.is_file() and not dest.is_symlink(),target
  dest.parent.mkdir(parents=True,exist_ok=True);dest.write_bytes(source.read_bytes())
 helper=DEST/'Generated/Config/Helper-Info.plist'
 value=plistlib.loads(helper.read_bytes());ext=value['NSExtension']
 ext['NSExtensionPrincipalClass']='MGBGeckoHelperMain'
 ext['NSExtensionContextClass']='MGBChildContext'
 # Exact key verified in public ios-deploy installer error table; target15.5
 # key bytes were outside previous authorized device reads, so runtime remains unverified.
 ext['NSExtensionContextHostClass']='MGBHostContext'
 value['MGBContentIsolationPolicy']='legacy-extension-v1'
 helper.write_bytes(plistlib.dumps(value,sort_keys=False))
 # Historical entitlement candidates are not selected by the new target;
 # keep their files as historical data rather than deleting source evidence.

p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--prototype-source',type=Path);p.add_argument('--project-only',action='store_true')
a=p.parse_args()
if a.prototype_source:
 proto=a.prototype_source.resolve();lock=json.loads((proto/'UPSTREAM-LOCK.json').read_text())
 assert lock['commit']=='337bc70141cbe52f2a6d57ff50f051f12041a53e'
 for name,digest in lock['files'].items():
  f=proto/'vendor/reynard'/name
  assert sha(f)==digest, 'upstream drift: '+name
  copy_checked(f,DEST/'vendor/reynard'/name,proto)
 copy_checked(proto/'UPSTREAM-LOCK.json',DEST/'UPSTREAM-LOCK.json',proto)
 for sub in ['Stage','Config']:
  for f in sorted((proto/'Generated'/sub).rglob('*')):
   if f.is_file():copy_checked(f,DEST/'Generated'/f.relative_to(proto/'Generated'),proto)
 for name in ['add_gecko.py','macho_check.py']:
  copy_checked(proto/'tools'/name,DEST/'tools'/name,proto)
# Validate imported original bytes every run. The only staged transform remains
# removal of child jetsam changes; manifest explicitly retains original hashes.
lock=json.loads((DEST/'UPSTREAM-LOCK.json').read_text())
for name,digest in lock['files'].items():assert sha(DEST/'vendor/reynard'/name)==digest,name
stage_mgb()
helper=DEST/'Generated/Config/Helper-Info.plist'
assert helper.is_file() and (DEST/'Generated/Config/GeckoView.modulemap').is_file()
env=dict(os.environ)
if a.prototype_source and (a.prototype_source/'.gems').is_dir():
 env['GEM_HOME']=str(a.prototype_source/'.gems');env['GEM_PATH']=env['GEM_HOME']
r=subprocess.run(['ruby',str(ROOT/'scripts/integrate_gecko_project.rb'),str(ROOT)],env=env,check=True,text=True,capture_output=True)
print(r.stdout,end='')
print(json.dumps({'status':'IMPORTED_AND_PROJECT_REGISTERED_NOT_COMPILED','vendor_count':len(lock['files']),
 'SDK':'26.0','engine_binaries':'not downloaded or compiled','network':False,'signed':False}))
