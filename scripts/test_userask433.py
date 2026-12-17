#!/usr/bin/env python3
"""Fail-closed source/standalone native gates for App build 433."""
import argparse,json,shutil,subprocess,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]; IOS=ROOT/'src/ios'
RUNTIME=['Agent/Chat/AIChatViewModel+UserAsk.swift','Agent/Chat/UserAskCore.swift','Agent/Chat/UserAskSettings.swift','Agent/Chat/UserAskStores.swift','Agent/Chat/UserAskCenter.swift','Views/Chat/UserAskCardView.swift','Views/Chat/UserAskBlockCardView.swift','Views/Chat/UserAskCompat.swift']
def run(args,*,cwd=ROOT):
 print('+',' '.join(map(str,args)),flush=True);subprocess.run(list(map(str,args)),cwd=cwd,check=True)
def main():
 ap=argparse.ArgumentParser();ap.add_argument('--source-only',action='store_true');a=ap.parse_args()
 if not a.source_only and (not shutil.which('swiftc') or not shutil.which('swift')):
  raise SystemExit('USERASK433_STRICT_NATIVE_REQUIRED: macOS swiftc and swift are mandatory')
 pbx=(IOS/'Minis.xcodeproj/project.pbxproj').read_text()
 for rel in RUNTIME:
  name=Path(rel).name; refs=[line for line in pbx.splitlines() if f'/* {name} */ = {{isa = PBXFileReference;' in line]
  builds=[line for line in pbx.splitlines() if f'/* {name} in Sources */ = {{isa = PBXBuildFile;' in line]
  assert len(refs)==len(builds)==1,(rel,len(refs),len(builds))
  refid=refs[0].split(' /*',1)[0].strip(); bid=builds[0].split(' /*',1)[0].strip()
  assert pbx.count(refid)==3,(rel,'file reference missing from group',pbx.count(refid))
  assert pbx.count(bid)==2,(rel,'build entry missing from app Sources phase',pbx.count(bid))
  assert (IOS/rel).is_file(),rel
 # Every new user-visible key must be present in English and zh-Hans.
 run(['python3','-B','scripts/test_userask_localization433.py'])
 run(['python3','-B','scripts/audit_userask.py'])
 if a.source_only:
  run(['sh','scripts/verify-userask.sh'])
  print('USERASK433_SOURCE_ONLY_PASS; native gates NOTRUN')
  return 0
 run(['sh','scripts/verify-userask.sh','--require-native'])
 # Execute official v1.16 pure-Foundation request/state-machine regression against shipped core.
 run(['swift','src/ios/MinisTests/Standalone/UserAskCoreTests.swift'])
 print('USERASK433_ALL_REQUIRED_NATIVE_GATES_PASS')
if __name__=='__main__':main()
