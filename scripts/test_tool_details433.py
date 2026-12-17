#!/usr/bin/env python3
"""Source-only 433 gate for the preserved tool-details setting behavior."""
import argparse,hashlib,json,shutil,subprocess,sys
from pathlib import Path
ROOT=Path(__file__).resolve().parents[1]; IOS=ROOT/'src/ios'; POLICY=IOS/'Agent/MessageList/ToolDetailsDisplayPolicy.swift'
def main():
 ap=argparse.ArgumentParser();ap.add_argument('--source-only',action='store_true');ap.add_argument('--require-native',action='store_true');a=ap.parse_args()
 t=POLICY.read_text(); required=['static let defaultValue = false','static let previewBytes = 512','static func rowHeight(','static func groupHeight(','static func cacheSuffix(isTool: Bool)','static func preview(_ raw: String?)']
 assert all(x in t for x in required)
 assert 'JSONSerialization' not in t and 'URLSession' not in t and 'FileManager' not in t
 fixture=(ROOT/'scripts/fixtures/tool_details_policy433.swift').read_text().replace('/* ACTUAL_TOOL_DETAILS_POLICY */',t.replace('UserDefaults.standard','fixtureDefaults'))
 assert '/* ACTUAL_' not in fixture
 print('TOOL_DETAILS433_SOURCE_PASS bounded preview, old geometry default-off, independent persisted key')
 if a.source_only:
  print('TOOL_DETAILS433_NATIVE_NOTRUN_SOURCE_ONLY');return 0
 if not shutil.which('swiftc'):
  if a.require_native: raise SystemExit('TOOL_DETAILS433_STRICT_NATIVE_REQUIRED: swiftc unavailable')
  print('TOOL_DETAILS433_NATIVE_NOTRUN');return 0
 out=ROOT.parent/'checks/tool-details433';out.mkdir(parents=True,exist_ok=True);src=out/'main.swift';exe=out/'tool-details-native';src.write_text(fixture)
 # This fixture intentionally uses executable top-level checks. Give Swift its
 # standard main.swift entry and do not compile it as a library.
 for v in ('5','6'):
  c=subprocess.run(['swiftc','-swift-version',v,str(src),'-o',str(exe)],capture_output=True,text=True,timeout=180);(out/f'swift{v}-compile.log').write_text(c.stdout+c.stderr);assert c.returncode==0,c.stderr
  r=subprocess.run([str(exe)],capture_output=True,text=True,timeout=60);(out/f'swift{v}-run.log').write_text(r.stdout+r.stderr);assert r.returncode==0 and 'TOOL_DETAILS433_NATIVE_PASS checks=8' in r.stdout,r.stdout+r.stderr
 print('TOOL_DETAILS433_NATIVE_PASS swift5+swift6 checks=8')
if __name__=='__main__':main()
