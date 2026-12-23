#!/usr/bin/env python3
"""Source-only checks for AOJIT package closure and Node workload patch."""
import importlib.util
import tempfile
import unittest
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('patch_aojit_node_workload', ROOT/'scripts/patch_aojit_node_workload.py')
mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
SOURCE = ROOT/'deps/ish/benchmark/aojit/guest/node/node_train.sh'
RECORDER = (ROOT/'scripts/record_aojit_macos.sh').read_text()
class WorkloadPatch(unittest.TestCase):
    def test_pinned_workload_has_exact_patch_and_npm_calls(self):
        original = SOURCE.read_bytes(); patched = mod.patch_bytes(original)
        self.assertNotIn(b'/tmp/npmcli.js', patched)
        self.assertIn(b'npm --version; npm config get registry; npm ls -g --depth=0', patched)
        self.assertIn(b'npm --prefix /tmp/trainnp install ms kleur --no-audit --no-fund', patched)
    def test_patch_rejects_missing_or_duplicate_source_anchors(self):
        raw = SOURCE.read_bytes()
        for bad in (raw.replace(b'/usr/lib/node_modules/npm/lib/cli.js', b'/different/npm.js'), raw+raw):
            with self.assertRaises(ValueError): mod.patch_bytes(bad)
    def test_patch_script_is_wired_after_suite_install(self):
        call='python3 "$ROOT/scripts/patch_aojit_node_workload.py" --apply "$R"'
        verify='python3 "$ROOT/scripts/patch_aojit_node_workload.py" --verify "$R"'
        self.assertIn(call, RECORDER); self.assertIn(verify, RECORDER)
        self.assertLess(RECORDER.index('"$SUITE/install.sh"'), RECORDER.index(call))
        self.assertLess(RECORDER.index(call), RECORDER.index("say 'recording, one image at a time'"))
    def test_apk_closure_pins_npm_and_openssh_scp_provider(self):
        apk=RECORDER.split('APK_PACKAGES="',1)[1].split('"',1)[0]
        self.assertIn('nodejs=22.23.5-r0', apk)
        self.assertIn('npm=10.9.1-r0', apk)
        self.assertIn('openssh-client-common=9.9_p2-r1', apk)
        self.assertIn('for c in node npm ssh scp; do command -v', RECORDER)
        self.assertIn('openssh-client-common=9.9_p2-r1 && command -v scp', RECORDER)
        self.assertIn("die 'sshd packages/scp server command'", RECORDER)
    def test_failure_package_logs_are_uploaded(self):
        wf=(ROOT/'.github/workflows/openminis-app.yml').read_text()
        for name in ('apk.log','apk-installed.txt','package-commands.txt'):
            self.assertIn('${{ runner.temp }}/aojit/logs/'+name, wf)

if __name__=='__main__': unittest.main(verbosity=2)
