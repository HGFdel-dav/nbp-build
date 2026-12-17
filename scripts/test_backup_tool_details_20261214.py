#!/usr/bin/env python3
"""Compatibility entry for the mandatory backup/tools native gate.

The 428 source contract originally covered the old restore-policy UI. Build 433
removed that bespoke UI and follows the pinned official backup-first behavior;
this entry keeps the workflow command stable while delegating to the current
backup and adjacent tool-details fixtures.
"""
import argparse,json,subprocess,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]
def main():
 ap=argparse.ArgumentParser();ap.add_argument('--require-native',action='store_true');ap.add_argument('--result',type=Path);a=ap.parse_args()
 commands=[['python3','-B','scripts/test_backup_credentials433.py'],['python3','-B','scripts/test_tool_details433.py']]
 if a.require_native:
  commands[1].append('--require-native')
 else:
  commands[0].append('--check-extract');commands[1].append('--source-only')
 records=[];rc=0
 for cmd in commands:
  r=subprocess.run(cmd,cwd=ROOT,capture_output=True,text=True)
  print(r.stdout,end='');print(r.stderr,end='',file=sys.stderr)
  records.append({'command':' '.join(cmd),'returncode':r.returncode,'stdout':r.stdout,'stderr':r.stderr})
  if r.returncode:rc=r.returncode or 1;break
 out={'schema':1,'build':433,'result':'PASS' if rc==0 else 'FAIL','native_required':a.require_native,'commands':records,'device_Keychain':'NOTRUN','real_backup_restore':False}
 if a.result:
  a.result.parent.mkdir(parents=True,exist_ok=True);a.result.write_text(json.dumps(out,ensure_ascii=False,indent=2)+'\n')
 print('BACKUP_TOOLS_433_COMPAT_GATE_'+('PASS' if rc==0 else 'FAIL'))
 return rc
if __name__=='__main__':raise SystemExit(main())
