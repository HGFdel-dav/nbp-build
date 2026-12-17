#!/usr/bin/env python3
"""Source-only 433 gate for the preserved tool-details setting behavior."""
import argparse,hashlib,json,shutil,subprocess,sys
from pathlib import Path
if not __debug__:
 raise SystemExit('TOOL_DETAILS433_STRICT_CHECKS_REQUIRED: Python optimization disables assertions')
ROOT=Path(__file__).resolve().parents[1]; IOS=ROOT/'src/ios'; POLICY=IOS/'Agent/MessageList/ToolDetailsDisplayPolicy.swift'
CHECKS_SHA256='09da0c58f54538d46b96e51b6a904638f54c2be25fb7cde4617eba1ef22454ba'
def assemble(policy, template):
 required=['static let defaultValue = false','static let previewBytes = 512','static func rowHeight(','static func groupHeight(','static func cacheSuffix(isTool: Bool)','static func preview(_ raw: String?)']
 assert all(x in policy for x in required)
 assert all(x not in policy for x in ('JSONSerialization','URLSession','FileManager'))
 assert policy.startswith('import Foundation\n') and policy.count('import Foundation\n') == 1
 assert policy.count('enum ToolDetailsDisplayPolicy {') == 1 and policy.count('UserDefaults.standard') == 1
 assert template.count('/* ACTUAL_TOOL_DETAILS_POLICY */') == 1
 calls=[line.strip() for line in template.splitlines() if line.strip().startswith('expect(')]
 assert len(calls) == 8 and hashlib.sha256(('\n'.join(calls)+'\n').encode()).hexdigest() == CHECKS_SHA256, 'the original eight checks changed'
 assert '@MainActor @main struct ToolDetails433Fixture {' in template
 assert 'static let fixtureDefaults = UserDefaults(suiteName: suiteName)!' in template
 assert 'static let suiteName = "ToolDetails433." + UUID().uuidString' in template
 assert 'static var failures = 0' in template and 'static var checks = 0' in template
 assert 'static func expect(_ label: String, _ ok: Bool)' in template and 'static func main() {' in template
 assert template.count('fixtureDefaults.removePersistentDomain(forName: suiteName)') == 2
 assert template.count('if failures == 0 && checks == 8 { print("TOOL_DETAILS433_NATIVE_PASS checks=8") } else { exit(1) }') == 1
 assert template.count('checks += 1') == 1 and template.count('if !ok { print("FAIL \\(label)"); failures += 1 }') == 1
 assert all(x not in template for x in ('nonisolated','@unchecked Sendable','UserDefaults.standard'))
 # Only the test copy gets an actor annotation and its isolated settings store.
 # Every production function body is preserved verbatim after reversing these substitutions.
 body=policy.removeprefix('import Foundation\n')
 injected=body.replace('enum ToolDetailsDisplayPolicy {','@MainActor\nenum ToolDetailsDisplayPolicy {',1).replace('UserDefaults.standard','ToolDetails433Fixture.fixtureDefaults',1)
 restored=injected.replace('@MainActor\nenum ToolDetailsDisplayPolicy {','enum ToolDetailsDisplayPolicy {',1).replace('ToolDetails433Fixture.fixtureDefaults','UserDefaults.standard',1)
 assert restored == body, 'production policy body changed during assembly'
 fixture=template.replace('/* ACTUAL_TOOL_DETAILS_POLICY */',injected,1)
 assert '/* ACTUAL_' not in fixture and fixture.count('@main') == 1
 return fixture

def main():
 ap=argparse.ArgumentParser();mode=ap.add_mutually_exclusive_group();mode.add_argument('--source-only',action='store_true');mode.add_argument('--require-native',action='store_true');ap.add_argument('--emit-harness',type=Path);a=ap.parse_args()
 fixture=assemble(POLICY.read_text(),(ROOT/'scripts/fixtures/tool_details_policy433.swift').read_text())
 if a.emit_harness:
  a.emit_harness.parent.mkdir(parents=True,exist_ok=True);a.emit_harness.write_text(fixture)
 print('TOOL_DETAILS433_SOURCE_PASS bounded preview, old geometry default-off, independent persisted key')
 if a.source_only:
  print('TOOL_DETAILS433_NATIVE_NOTRUN_SOURCE_ONLY');return 0
 if not shutil.which('swiftc'):
  if a.require_native: raise SystemExit('TOOL_DETAILS433_STRICT_NATIVE_REQUIRED: swiftc unavailable')
  print('TOOL_DETAILS433_NATIVE_NOTRUN');return 0
 out=ROOT.parent/'checks/tool-details433';out.mkdir(parents=True,exist_ok=True);src=out/'ToolDetails433Fixture.swift';src.write_text(fixture)
 # @main supplies the sole entry; library parsing accepts declarations, not
 # executable top-level statements. The fixture and test policy share MainActor.
 for v in ('5','6'):
  exe=out/f'tool-details-native-{v}'
  print(f'TOOL_DETAILS433_NATIVE_STAGE swift={v} compile',flush=True)
  c=subprocess.run(['swiftc','-swift-version',v,'-parse-as-library',str(src),'-o',str(exe)],capture_output=True,text=True,timeout=180)
  (out/f'swift{v}-compile.log').write_text(f'Swift {v} compile rc={c.returncode}\n'+c.stdout+c.stderr)
  assert c.returncode==0,f'Swift {v} compile rc={c.returncode}\n'+c.stdout+c.stderr
  print(f'TOOL_DETAILS433_NATIVE_STAGE swift={v} run',flush=True)
  r=subprocess.run([str(exe)],capture_output=True,text=True,timeout=60)
  (out/f'swift{v}-run.log').write_text(f'Swift {v} run rc={r.returncode}\n'+r.stdout+r.stderr)
  assert r.returncode==0 and r.stdout.splitlines().count('TOOL_DETAILS433_NATIVE_PASS checks=8')==1 and 'FAIL ' not in r.stdout+r.stderr,f'Swift {v} run rc={r.returncode}\n'+r.stdout+r.stderr
 print('TOOL_DETAILS433_NATIVE_PASS swift5+swift6 checks=8')
if __name__=='__main__':main()
