#!/usr/bin/env python3
"""Pinned Gecko source-to-dist recipe for a future approved Apple CI run.
No compiler/network work without --build, CI=true and an explicit build grant.
The embedding patch calls the existing SwiftUI App exactly once, not a second
UIApplicationMain. SDK15.5 porting changes are recorded, never called validated.
"""
from pathlib import Path
import argparse, hashlib, json, os, platform, plistlib, shutil, subprocess, sys
ROOT=Path(__file__).resolve().parents[1];DEPS=ROOT/'deps/GeckoBrowser'
FIREFOX='9c70d5d48c866afc2e581d6b7ff6de98a1371d99'
REYNARD='337bc70141cbe52f2a6d57ff50f051f12041a53e'

def sha(p):
 h=hashlib.sha256()
 with p.open('rb') as f:
  for b in iter(lambda:f.read(65536),b''):h.update(b)
 return h.hexdigest()
def run(args,cwd=None,env=None):
 subprocess.run([str(v) for v in args],cwd=cwd,env=env,check=True)
def transform(tree):
 path=tree/'widget/uikit/nsAppShell.mm';s=path.read_text()
 marker='MINIS_GECKO_SWIFTUI_MAIN_V1'
 if marker not in s:
  anchor='    UIApplicationMain(1, (char**)argv, nil, @"AppShellDelegate");'
  assert s.count(anchor)==1,'fixed native AppShell entry changed'
  code='''    // Minis local embedding: SwiftUI owns the sole UIKit loop and iSH.
    if (XRE_IsParentProcess() && getenv("MINIS_GECKO_SWIFTUI_MAIN_V1")) {
      using MinisUIKitMain = int (*)();
      auto entry = reinterpret_cast<MinisUIKitMain>(dlsym(RTLD_DEFAULT, "MinisGeckoUIKitMain"));
      if (!entry) { return NS_ERROR_FAILURE; }
      return entry() == 0 ? NS_OK : NS_ERROR_FAILURE;
    }
'''
  s=s.replace(anchor,code+anchor).replace('#import <UIKit/UIApplication.h>',
   '#include <dlfcn.h>\n#include <cstdlib>\n#import <UIKit/UIApplication.h>',1)
  path.write_text(s)
 # The pinned source requires SDK18.4 by configuration. This explicit port
 # lowers the configured SDK floor, not compiler errors/API availability checks.
 # Any APIs absent from 15.5 remain actual compilation failures to fix from CI.
 path=tree/'build/moz.configure/toolchain.configure';s=path.read_text()
 old='    def ios_sdk_min_version():\n        return "18.4"'
 new='    def ios_sdk_min_version():\n        return "15.5"'
 assert old in s or new in s,'upstream SDK minimum contract changed'
 path.write_text(s.replace(old,new,1))
 from gecko_ios15_compat import adapt_cpp_library
 cpp_ports = adapt_cpp_library(tree)
 return {'embedding':'MinisGeckoUIKitMain-v1','configured_sdk_floor_port':'18.4 -> 15.5',
  'SDK_API_compatibility':'narrow C++ library ports applied; remaining APIs must still compile with SDK15.5',
  'modified_files':dict({n:sha(tree/n) for n in ['widget/uikit/nsAppShell.mm','build/moz.configure/toolchain.configure']}, **cpp_ports)}

def main():
 p=argparse.ArgumentParser(description=__doc__)
 p.add_argument('--build',action='store_true');p.add_argument('--plan-only',action='store_true')
 p.add_argument('--sdk',type=Path);p.add_argument('--work',type=Path)
 a=p.parse_args()
 plan={'reynard':REYNARD,'firefox':FIREFOX,'sdk':'15.5','target':'aarch64-apple-ios',
  'allocator':'--disable-jemalloc (coexists with the current iSH allocator)',
  'local_embedding':'SwiftUI owns UIApplicationMain; Gecko AppShell lifecycle observer remains',
  'porting_note':'pinned Firefox configure floor is18.4; local15.5 configure adaptation does not prove APIs compile',
  'build_executed':False,'device_validated':False}
 if a.plan_only or not a.build:
  print(json.dumps(plan,indent=2));return 0
 if platform.system()!='Darwin' or os.environ.get('CI')!='true' or os.environ.get('MINIS_GECKO_CI_BUILD_APPROVED')!='1':
  raise SystemExit('REFUSED: approved Apple CI only; no local iOS compilation or implicit download')
 assert a.sdk and a.sdk.is_dir() and a.work and a.work.is_absolute(),'explicit SDK/work required'
 info=plistlib.loads((a.sdk/'SDKSettings.plist').read_bytes())
 assert str(info.get('Version',''))=='15.5','SDK15.5 required; no silent upgrade'
 upstream=DEPS/'vendor/reynard';lock=json.loads((DEPS/'UPSTREAM-LOCK.json').read_text())
 assert lock['commit']==REYNARD
 for name,digest in lock['files'].items():assert sha(upstream/name)==digest,name
 work=a.work.resolve();work.mkdir(parents=True,exist_ok=True)
 tree=work/'firefox'
 if not tree.exists():
  run(['git','init',tree]);run(['git','-C',tree,'remote','add','origin','https://github.com/mozilla-firefox/firefox'])
  run(['git','-C',tree,'fetch','--depth','1','origin',FIREFOX]);run(['git','-C',tree,'checkout','--detach','FETCH_HEAD'])
 actual=subprocess.check_output(['git','-C',str(tree),'rev-parse','HEAD'],text=True).strip();assert actual==FIREFOX
 receipt=work/'prepared-source.json'
 if not receipt.exists():
  assert not subprocess.check_output(['git','-C',str(tree),'status','--porcelain'],text=True).strip(),'refuse modifying dirty external source'
  for patch in sorted((upstream/'patches').rglob('*.patch')):
   run(['git','-C',tree,'apply','--check',patch]);run(['git','-C',tree,'apply','--whitespace=nowarn',patch])
  adaptations=transform(tree)
  receipt.write_text(json.dumps(dict(plan,adaptations=adaptations),indent=2)+'\n')
 else:
  previous=json.loads(receipt.read_text());assert previous['firefox']==FIREFOX
  for n,v in previous['adaptations']['modified_files'].items():assert sha(tree/n)==v,'prepared source drift: '+n
 config='\n'.join(['mk_add_options MOZ_OBJDIR=@TOPSRCDIR@/obj-minis-gecko',
  'ac_add_options --enable-application=mobile/ios','ac_add_options --target=aarch64-apple-ios',
  'ac_add_options --enable-ios-target=15.5','ac_add_options --with-ios-sdk='+str(a.sdk.resolve()),
  'ac_add_options --enable-optimize','ac_add_options --enable-release','ac_add_options --disable-debug',
  'ac_add_options --disable-tests','ac_add_options --disable-jemalloc','ac_add_options --enable-bootstrap'])+'\n'
 mozconfig=work/'minis.mozconfig';mozconfig.write_text(config)
 env=dict(os.environ,MOZCONFIG=str(mozconfig),MOZ_NOSPAM='1')
 # mach creates Python extension modules and host tools before cross-compiling
 # the engine. A global iOS SDKROOT makes pip/clang produce iOS .so files that
 # macOS Python cannot load and also confuses its host SDK discovery. The
 # target SDK/deployment stay explicit in .mozconfig, never the host environment.
 for key in ['SDKROOT','IPHONEOS_DEPLOYMENT_TARGET','CFLAGS','CXXFLAGS','LDFLAGS']:
  env.pop(key,None)
 run(['rustup','target','add','aarch64-apple-ios'],env=env)
 try:
  run([sys.executable,'mach','build'],cwd=tree,env=env)
 except subprocess.CalledProcessError:
  # Preserve the compiler/configure evidence even though this private source
  # workspace is under RUNNER_TEMP and the App product has not been built.
  evidence=ROOT/'ci-evidence/gecko-engine';evidence.mkdir(parents=True,exist_ok=True)
  for relative in ['config.log','obj-minis-gecko/config.log','obj-minis-gecko/.mozbuild/last_log.json']:
   source=tree/relative
   if source.is_file():shutil.copy2(source,evidence/relative.replace('/','_'))
  (evidence/'build-inputs.json').write_text(json.dumps(dict(plan,python=sys.version,host_sdk_environment='SDKROOT removed; target only in mozconfig'),indent=2)+'\n')
  raise
 dist=tree/'obj-minis-gecko/dist';theme=tree/'toolkit/mozapps/extensions/default-theme'
 assert (dist/'bin/XUL').is_file() and (dist/'include').is_dir() and theme.is_dir(),'engine build outputs incomplete'
 engine=DEPS/'Engine';engine.mkdir(exist_ok=True)
 for src,dst in [(dist,engine/'dist'),(theme,engine/'default-theme')]:
  if dst.exists():raise SystemExit('Refuse replacing existing engine outputs; use an explicitly fresh CI worktree')
  shutil.copytree(src,dst,symlinks=False)
 provenance=dict(plan,build_executed=True,SDK=str(info.get('Version')),embedding='MinisGeckoUIKitMain-v1',
  source_receipt=json.loads(receipt.read_text()),files={str(f.relative_to(engine)):sha(f) for f in engine.rglob('*') if f.is_file()})
 (engine/'PROVENANCE.json').write_text(json.dumps(provenance,indent=2)+'\n')
 print(json.dumps({'status':'ENGINE_COMPILED_NOT_DEVICE_VALIDATED','engine':str(engine),'sdk':'15.5'}));return 0
if __name__=='__main__':raise SystemExit(main())
