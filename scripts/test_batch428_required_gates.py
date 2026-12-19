#!/usr/bin/env python3
"""428 required-gate wiring; fake executor checks only, NOT native evidence."""
from pathlib import Path
import os,subprocess,tempfile,unittest,yaml
ROOT=Path(__file__).resolve().parents[1];WF=ROOT/'.github/workflows/openminis-app.yml'
BASE='93e7c6200f93e4b0685221ea7b0218eff19aab13'
MARK='# Mandatory batch428 merged gates: old batch427 gates above remain unchanged.'
COMMANDS=[
 'python3 scripts/test_app_release_inputs_428.py',
 'python3 scripts/test_batch428_projection.py',
 'python3 scripts/test_codex_projection_20261214.py',
 'python3 scripts/test_completion_projection_20261215.py',
 'python3 scripts/test_approval_invocations_20261214.py --require-native --result ci-evidence/batch428/approval-native.json',
 'python3 scripts/test_capacity_gate_20261214.py --require-native --result ci-evidence/batch428/capacity-native.json',
 'python3 scripts/test_format_codex_20261214.py --require-native --legacy-projected --result ci-evidence/batch428/format-native.json',
 'python3 scripts/test_continuation_receipt_position_20261214.py --require-native --result ci-evidence/batch428/notice-native.json',
 'python3 scripts/test_private_update_response_fields_20261214.py',
 'python3 scripts/test_anthropic_model_pagination_20261214.py --require-native --result ci-evidence/batch428/models-native.json',
 'python3 scripts/test_codex_switch_20261214.py --require-native --result ci-evidence/batch428/codex-native.json',
 'python3 scripts/test_backup_tool_details_20261214.py --require-native --result ci-evidence/batch428/backup-tools-native.json',
 'python3 scripts/test_browser_window_20261215.py --native',
 'python3 scripts/test_browser_tab_profile_20261215.py --require-native --result ci-evidence/batch428/browser-tab-native.json',
]
BLOCK=MARK+'\nmkdir -p ci-evidence/batch428\n'+'\n'.join(COMMANDS)+'\n'
MARK432='# Mandatory batch432 merged gates: old batch427/428 gates above remain unchanged.'
COMMANDS432=[
 'python3 scripts/test_batch432_openai_projection.py',
 'python3 scripts/test_tool_preview432.py --require-native',
 'V64R_REQUIRE_SWIFT=1 python3 scripts/test_tool_call_folding_160651.py',
 'python3 scripts/test_stop_tool_fold_cleanup431.py',
 'python3 scripts/test_model_entry_request_scope_20261216.py --require-native --result ci-evidence/batch432/model-entry-scope.json',
 'python3 scripts/test_turn_summary432.py --require-native --result ci-evidence/batch432/turn-summary432.json',
 'python3 scripts/test_browser_finish_20261216.py',
 'python3 scripts/test_minisight_crash431.py',
 'python3 scripts/test_git_memory431.py',
]
BLOCK432=MARK432+'\nmkdir -p ci-evidence/batch432\n'+'\n'.join(COMMANDS432)+'\n'
def gate(text):
 w=yaml.load(text,Loader=yaml.BaseLoader)
 return next(x['run'] for x in w['jobs']['build']['steps'] if x.get('id')=='source_gate')
MARK433='# Mandatory build433 gates: official UserAsk, full iOS 15.5 source wiring, key backup native fixtures and translations.'
COMMANDS433=[
 'python3 scripts/test_userask433.py',
 'python3 scripts/test_tool_details433.py --require-native',
]
BLOCK433=MARK433+'\nmkdir -p ci-evidence/batch433\n'+'\n'.join(COMMANDS433)+'\n'
def without428(body):
 if BLOCK433 in body:
  assert body.count(BLOCK433)==1,'changed or missing required433 block'
  assert body.index(BLOCK433)<body.index('if [ "$source_mode" != "full" ]; then'),'433 gate only one mode'
  body=body.replace(BLOCK433,'',1)
 if BLOCK432 in body:
  assert body.count(BLOCK432)==1,'changed or missing required432 block'
  assert body.index(BLOCK432)<body.index('if [ "$source_mode" != "full" ]; then'),'432 gate only one mode'
  body=body.replace(BLOCK432,'',1)
 assert body.count(BLOCK)==1,'changed or missing required428 block'
 assert body.index(BLOCK)<body.index('if [ "$source_mode" != "full" ]; then'),'428 gate only one mode'
 return body.replace(BLOCK,'',1)
def verify(text):
 body=gate(text);without428(body)
 assert body.startswith('set -euo pipefail\n')
 for command in COMMANDS+COMMANDS432+COMMANDS433:
  assert body.count(command)==1,command
  tokens=[t for t in command.split() if not '=' in t]
  assert (ROOT/tokens[1]).is_file(),command
 return body
class Gates(unittest.TestCase):
 def test_required_in_every_mode(self):verify(WF.read_text())
 def test_exact_prior_pipeline_after_inverse(self):
  from single_repo_legacy_projection import historical_text
  # Exact historical control; shipping single-repo gates are tested independently.
  body=without428(gate(historical_text(WF)))
  old=gate(subprocess.check_output(['git','show',BASE+':.github/workflows/openminis-app.yml'],cwd=ROOT,text=True))
  self.assertEqual(body,old)
 def test_missing_each_gate_and_native_flag_is_rejected(self):
  text=WF.read_text()
  for c in COMMANDS:
   with self.subTest(c=c),self.assertRaises(AssertionError):verify(text.replace(c,'echo skip',1))
   if '--require-native' in c:
    with self.subTest(native=c),self.assertRaises(AssertionError):verify(text.replace(c,c.replace('--require-native','--offline'),1))
 def test_fail_each_command_stops_before_app(self):
  verify(WF.read_text())
  with tempfile.TemporaryDirectory(prefix='batch428-wiring-') as d:
   p=Path(d);b=p/'bin';b.mkdir();record=p/'calls'
   fake=b/'python3';fake.write_text('#!/bin/sh\nprintf "%s\\n" "$1" >> "$RECORD"\n[ "$1" != "$FAIL_SCRIPT" ]\n');fake.chmod(0o700)
   expected=[x.split()[1] for x in COMMANDS]
   for i,fail in enumerate(['none']+expected):
    record.write_text('');env=dict(os.environ,PATH=str(b)+':/usr/bin:/bin',RECORD=str(record),FAIL_SCRIPT=fail)
    r=subprocess.run(['bash','-euo','pipefail','-c',BLOCK],cwd=p,env=env,capture_output=True,timeout=15)
    self.assertEqual(r.returncode==0,fail=='none')
    self.assertEqual(record.read_text().splitlines(),expected if fail=='none' else expected[:i])
if __name__=='__main__':unittest.main(verbosity=2)
