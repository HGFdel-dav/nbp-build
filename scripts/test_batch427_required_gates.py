#!/usr/bin/env python3
"""Source/pipeline tests; fake executors do NOT prove Swift/native behavior."""
from pathlib import Path
import os, subprocess, tempfile, unittest, yaml
ROOT=Path(__file__).resolve().parents[1]
WF=ROOT/'.github/workflows/openminis-app.yml'
BASE='46c1180a5f6aa7b0a8ecc6a440794bd26251b367'
from priority_six436_projection import PARITY_GATES_438

def script_path(command):
 parts=command.removeprefix('V64R_REQUIRE_SWIFT=1 ').split()
 assert parts[0] in ('python3', 'swift', 'node')
 return parts[1]

COMMANDS=[
 'python3 scripts/test_mcp_always_allow_entries_20261213.py',
 'python3 scripts/test_private_update_no_consent_20261213.py',
 'python3 scripts/test_mcp_builtin_and_workflow.py --require-native',
 'python3 scripts/test_official_soul_3000_port_20261213.py',
 'python3 scripts/test_official_envvar_transfer_port_20261213.py',
 'python3 scripts/test_official_chat_search_port_20261213.py',
 'python3 scripts/test_official_i18n_port_20261213.py',
 'python3 scripts/test_official116_native_20261213.py --require-native --result ci-evidence/batch427/official-native.json',
 'python3 scripts/test_compact_resume_20261212.py --require-native',
 'python3 scripts/test_turn_continuation_runtime_20261212.py --require-native',
 'python3 scripts/test_auto_compact_continue_20261213.py --require-native --result ci-evidence/batch427/continuation-native.json',
 'python3 scripts/test_continuation_receipt_tail_20261213.py --require-native --result ci-evidence/batch427/receipt-tail-native.json',
 'python3 scripts/test_api_capacity_20261213.py --require-native --result ci-evidence/batch427/two-issues-native.json',
 'python3 scripts/test_runtime_jit_integration.py',
 'python3 scripts/test_ish_runtime_jit_patch.py --source-only',
 'python3 scripts/test_build438_integrated_contract_20261225.py',
 *PARITY_GATES_438,
 'python3 scripts/test_turn_limit_error_classification_20261225.py',
 'python3 scripts/test_ordinary_retry_hints_20261225.py',
 'python3 scripts/test_ordinary_resume_20261225.py',
 'python3 scripts/test_error_preservation432_ordinary_projection_20261225.py',
]
def gate(text):
 w=yaml.load(text,Loader=yaml.BaseLoader)
 return next(x['run'] for x in w['jobs']['build']['steps'] if x.get('id')=='source_gate')
def check_order(text):
 from test_batch428_required_gates import without428
 body=without428(gate(text));end=body.index('if [ "$source_mode" != "full" ]; then')
 last=-1
 for command in COMMANDS:
  assert body.count(command)==1,command
  pos=body.index(command); assert last<pos<end,command;last=pos
 assert body.startswith('set -euo pipefail\n')
 assert all((ROOT/script_path(c)).is_file() for c in COMMANDS),'a required gate script is missing'
 return body,body[body.index('mkdir -p ci-evidence/batch427'):end]
class Gates(unittest.TestCase):
 def test_required_native_before_every_mode(self):
  check_order(WF.read_text())
 def test_original_source_gate_exactly_preserved(self):
  from single_repo_legacy_projection import historical_text
  current=gate(historical_text(WF))
  previous=gate(subprocess.check_output(['git','show',BASE+':.github/workflows/openminis-app.yml'],cwd=ROOT,text=True))
  start=current.index('# Mandatory batch427 gates, outside smart/full selection: no native skip.')
  stop=current.index('if [ "$source_mode" != "full" ]; then',start)
  inverse=current[:start]+current[stop:]
  assert inverse.startswith('set -euo pipefail\n')
  self.assertEqual(inverse.removeprefix('set -euo pipefail\n'),previous)
 def test_bad_wiring_rejected(self):
  text=WF.read_text()
  for command in COMMANDS:
   with self.subTest(command=command),self.assertRaises(AssertionError):
    check_order(text.replace(command,'echo deliberately skipped',1))
 def test_fake_executor_failure_of_each_command_stops(self):
  _,body=check_order(WF.read_text())
  with tempfile.TemporaryDirectory(prefix='batch427-gates-') as directory:
   root=Path(directory);bin=root/'bin';bin.mkdir();record=root/'calls'
   # Use shell functions so host Node launchers cannot inject runtime flags
   # ahead of the script name. These fakes run only in this temporary shell.
   body = '''record_gate() { printf '%s\\n' "$1" >> "$RECORD"; [ "$1" != "$FAIL_SCRIPT" ]; }
python3() { record_gate "$@"; }
node() { record_gate "$@"; }
swift() { record_gate "$@"; }
''' + body
   def run(fail):
    record.write_text('')
    env=dict(os.environ,PATH=str(bin)+':/usr/bin:/bin',RECORD=str(record),FAIL_SCRIPT=fail)
    result=subprocess.run(['bash','-euo','pipefail','-c',body],cwd=root,env=env,capture_output=True,text=True,timeout=10)
    return result.returncode,record.read_text().splitlines()
   expected=[script_path(x) for x in COMMANDS]
   code,calls=run('none');self.assertEqual(code,0);self.assertEqual(calls,expected)
   for i,name in enumerate(expected):
    with self.subTest(failure=name):
     code,calls=run(name);self.assertNotEqual(code,0);self.assertEqual(calls,expected[:i+1])
 def test_public_output_is_cms_not_ipa(self):
  from single_repo_legacy_projection import historical_text
  # Historical private-delivery boundary only; current public artifact tested independently.
  w=yaml.load(historical_text(WF),Loader=yaml.BaseLoader)
  steps=w['jobs']['build']['steps']
  upload=next(s for s in steps if s.get('name')=='Upload IPA delivery envelope')
  self.assertEqual(upload['with']['path'],'${{ runner.temp }}/openminis-private.cms')
  self.assertEqual(w['permissions']['contents'],'read')
  self.assertEqual(w['concurrency']['cancel-in-progress'],'false')
if __name__=='__main__':unittest.main(verbosity=2)
