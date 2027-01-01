#!/usr/bin/env python3
"""436 identity/CI wiring contracts and runner protocol tests; NOT Apple runtime proof."""
from pathlib import Path
import contextlib, io, json, subprocess, unittest
from unittest.mock import patch
import yaml
import priority_six436_projection as inverse
import test_priority_six_local_20261220 as native
import app_release as release
import app_release_validation as validation
ROOT=Path(__file__).resolve().parents[1]
WF=ROOT/'.github/workflows/openminis-app.yml'
NAME='Verify first-six native recovery and secret-decoding policies'

class Wiring(unittest.TestCase):
    def setUp(self):
        self.raw=WF.read_bytes();self.w=yaml.load(self.raw,Loader=yaml.BaseLoader)
        self.build=self.w['jobs']['build'];self.steps=self.build['steps']
    def test_identity_has_one_build_and_old_app_baseline(self):
        cfg=release.config(ROOT/'scripts/app-release.json')
        marker=json.loads((ROOT/'scripts/app-release-validation-only.json').read_text())
        self.assertIs(type(cfg['build']),int);self.assertEqual(cfg['build'],439)
        self.assertEqual(cfg['version'],'1.16');self.assertEqual(marker['build'],439)
        self.assertIs(marker['publication_allowed'],False)
        self.assertEqual(marker['mode'],'build-verify-only')
        source=(ROOT/'scripts/app_release.py').read_text()
        self.assertIn("str(info['CFBundleVersion']) == '160653'",source)
        self.assertIn("info['MinimumOSVersion'] == '15.5'",source)
    def test_workflow_only_reviewed_build_only_additions(self):
        prior=yaml.load(inverse.reviewed435_workflow(self.raw),Loader=yaml.BaseLoader)
        current=json.loads(json.dumps(self.w))
        self.assertEqual(set(prior['jobs']),set(current['jobs']))
        self.assertEqual(prior['permissions'],current['permissions'])
        self.assertEqual(prior['concurrency'],current['concurrency'])
        old_inputs=prior['on']['workflow_dispatch']['inputs']
        new_inputs=current['on']['workflow_dispatch']['inputs']
        self.assertEqual(set(new_inputs)-set(old_inputs),{'aojit_run_id','publish_release'})
        self.assertEqual(new_inputs['publish_release']['default'],'false')
        publish=dict(current['jobs']['publish'])
        publish['if']=publish['if'].replace(' && inputs.publish_release == true','',1)
        checkout=next(s for s in publish['steps'] if s.get('uses','').startswith('actions/checkout@'))
        checkout['with']['fetch-depth']='0'
        checkout['with'].pop('fetch-tags',None)
        self.assertEqual(prior['jobs']['publish'],publish)
        self.assertEqual(len(self.steps),len(prior['jobs']['build']['steps'])+7)
        names=[s.get('name') for s in self.steps]
        self.assertEqual(names.count('Check Apple silicon build environment'),1)
        self.assertEqual(names.count('Fetch and verify optional AOJIT image archive'),1)
        self.assertEqual(names.count('Record current-baseline AOJIT images and assemble archive'),1)
    def test_workflow_inverse_rejects_missing_duplicate_and_unrelated_drift(self):
        for chunk in inverse.ADDITIONS:
            for raw in (self.raw.replace(chunk.encode(),b'',1),self.raw+chunk.encode()):
                with self.subTest(kind='missing-or-duplicate'),self.assertRaises(ValueError):inverse.reviewed435_workflow(raw)
        for old,new in [(b'contents: read',b'contents: write'),(b'macos-15',b'macos-14'),(b'cancel-in-progress: false',b'cancel-in-progress: true')]:
            with self.subTest(kind=old),self.assertRaises(ValueError):inverse.reviewed435_workflow(self.raw.replace(old,new,1))
    def test_apple_host_and_tool_steps_cannot_be_downgraded(self):
        for old, new in (
            (b'runs-on: macos-15\n', b'runs-on: macos-15-intel\n'),
            (b'"$RUNNER_ARCH" == ARM64', b'"$RUNNER_ARCH" == X64'),
            (b'"$(uname -m)" == arm64', b'true'),
            (b'Build version 17A400', b'Build version other'),
            (b'timeout-minutes: 20\n', b'timeout-minutes: 360\n'),
            (b'brew install --dry-run', b'brew install'),
            (b'would build from source', b'ignored'),
            (b'brew install --force-bottle', b'brew install'),
        ):
            self.assertEqual(self.raw.count(old), 1)
            with self.subTest(mutation=old), self.assertRaises(ValueError):
                inverse.reviewed435_workflow(self.raw.replace(old, new, 1))

    def test_parity_checks_are_mandatory_once_and_in_order(self):
        rows = [('          ' + c + '\n').encode() for c in inverse.PARITY_GATES_438]
        for i, row in enumerate(rows):
            self.assertEqual(self.raw.count(row), 1)
            for replacement in (b'', row + row):
                with self.subTest(index=i, kind='duplicate' if replacement else 'missing'), self.assertRaises(ValueError):
                    inverse.reviewed435_workflow(self.raw.replace(row, replacement, 1))
        for a, b in zip(rows, rows[1:]):
            with self.subTest(kind='moved', first=a), self.assertRaises(ValueError):
                inverse.reviewed435_workflow(self.raw.replace(a + b, b + a, 1))

    def test_fixed_history_preparation_is_mandatory_once_before_source_selection(self):
        gate=next(s for s in self.steps if s.get('id')=='source_gate')
        commands=[s.strip() for s in gate['run'].splitlines() if s.strip() and not s.lstrip().startswith('#')]
        self.assertEqual(commands[:3],['set -euo pipefail','python3 scripts/cm406_history.py',"git log -1 --format='%H %s'"])
        self.assertEqual(commands.count('python3 scripts/cm406_history.py'),1)
        self.assertEqual(gate['continue-on-error'],'false')
        chunk=inverse.HISTORY_INPUTS_438
        following=b"          git log -1 --format='%H %s'\n"
        variants={
            'missing':self.raw.replace(chunk,b'',1),
            'duplicate':self.raw.replace(chunk,chunk+chunk,1),
            'moved':self.raw.replace(chunk+following,following+chunk,1),
            'swallowed-failure':self.raw.replace(b'python3 scripts/cm406_history.py\n',b'python3 scripts/cm406_history.py || true\n',1),
        }
        for kind,raw in variants.items():
            with self.subTest(kind=kind),self.assertRaises(ValueError):inverse.reviewed435_workflow(raw)

    def test_mandatory_native_gate_runs_before_source_and_package(self):
        names=[s.get('name') for s in self.steps];self.assertEqual(names.count(NAME),1)
        gate=self.steps[names.index(NAME)]
        self.assertEqual(gate['if'],"env.APP_MODE == 'build'")
        self.assertNotIn('continue-on-error',gate);self.assertNotIn('continue-on-error',self.build)
        self.assertIn('set -euo pipefail',gate['run']);self.assertIn('--require-native',gate['run'])
        for token in ('--emit-native ci-evidence/priority-six/main.swift','--result ci-evidence/priority-six/native.json'):
            self.assertIn(token,gate['run'])
        self.assertLess(names.index(NAME),names.index('Verify fixed source (never fetch or re-port upstream)'))
        self.assertLess(names.index(NAME),names.index('Package without adding elevated entitlements'))
        self.assertNotIn('source_mode',gate['run']);self.assertNotIn('|| true',gate['run'])
    def test_source_contracts_always_preflight_and_evidence_always_uploaded(self):
        pre=self.w['jobs']['preflight-linux']['steps']
        body='\n'.join(s.get('run','') for s in pre)
        self.assertIn('python3 -B scripts/test_priority_six_local_20261220.py',body)
        self.assertIn('scripts/test_priority_six_ci_436.py',body)
        evidence=next(s for s in self.steps if s.get('id')=='evidence')
        self.assertEqual(evidence['if'],"success() && env.APP_MODE == 'build'")
        self.assertIn('single-release-evidence/ipa-verification.json',evidence['with']['path'])
        self.assertIn('single-release-evidence/SHA256SUMS',evidence['with']['path'])
        diag=next(s for s in self.steps if s.get('id')=='diagnostics')
        self.assertEqual(diag['if'],'always()');self.assertIn('ci-evidence/',diag['with']['path'])
        self.assertIn('aojit/logs/',diag['with']['path'])
    def test_no_new_publication_path_or_build_permissions(self):
        self.assertEqual(self.w['permissions'],{'contents':'read','actions':'read'})
        self.assertNotIn('permissions',self.build)
        pub=self.w['jobs']['publish'];self.assertEqual(pub['needs'],['build'])
        self.assertIn("needs.build.result == 'success'",pub['if'])
        self.assertEqual(pub['permissions'],{'contents':'write','actions':'read'})
        self.assertIn('inputs.publish_release == true',pub['if'])
        self.assertEqual(self.w['on']['workflow_dispatch']['inputs']['publish_release']['default'],'false')
        self.assertEqual(set(self.w['on']),{'workflow_dispatch'})
        self.assertNotIn('secrets.',self.raw.decode())

class RunnerProtocol(unittest.TestCase):
    def test_real_source_and_main_actor_fixture_are_used(self):
        texts,result=native.source_checks();unit=native.harness(texts)
        self.assertEqual((result['source_contracts'],result['source_mutations_rejected']),(26,84))
        self.assertIn('@MainActor\n@main\nstruct PrioritySixFixture',unit)
        self.assertIn('static func main() throws',unit)
        self.assertIn('ScheduledJobRecovery.plans',unit)
        self.assertIn('if checks != 25',unit)
    def run_fake(self,receipt='PRIORITY_SIX_POLICY_PASS checks=25\n',failure=None):
        calls=[]
        def invoke(args,**kwargs):
            calls.append(args)
            if args[0]=='xcrun':
                if failure=='compile':raise subprocess.CalledProcessError(1,args)
                if failure=='timeout':raise subprocess.TimeoutExpired(args,1)
                return subprocess.CompletedProcess(args,0)
            return subprocess.CompletedProcess(args,0,receipt,'')
        with patch.object(native.subprocess,'run',side_effect=invoke):rows=native.execute_native('synthetic protocol only')
        return rows,calls
    def test_both_swift_modes_strict_entry_and_exact_receipt(self):
        rows,calls=self.run_fake();self.assertEqual([r['swift'] for r in rows],['5','6'])
        self.assertEqual(len(calls),4)
        for version,command in zip(('5','6'),calls[::2]):
            self.assertEqual(command[:4],['xcrun','swiftc','-swift-version',version])
            for flag in ('-parse-as-library','-strict-concurrency=complete','-warnings-as-errors'):self.assertIn(flag,command)
    def test_compile_timeout_and_missing_or_extra_receipt_fail_closed(self):
        for fail in ('compile','timeout'):
            with self.subTest(fail=fail),self.assertRaises(subprocess.SubprocessError):self.run_fake(failure=fail)
        for text in ('','PRIORITY_SIX_POLICY_PASS checks=24','prefix PRIORITY_SIX_POLICY_PASS checks=25','PRIORITY_SIX_POLICY_PASS checks=25\nEXTRA'):
            with self.subTest(text=text),self.assertRaises(ValueError):self.run_fake(receipt=text)
    def test_unavailable_apple_is_not_success(self):
        with patch.object(native.platform,'system',return_value='Linux'),patch('sys.argv',['gate','--require-native']),contextlib.redirect_stdout(io.StringIO()) as out:
            rc=native.main()
        self.assertEqual(rc,77);self.assertEqual(json.loads(out.getvalue())['native'],'NOTRUN_APPLE_SWIFT_UNAVAILABLE')
    def test_native_compile_failure_is_recorded_and_nonzero(self):
        with patch.object(native.platform,'system',return_value='Darwin'),patch.object(native.shutil,'which',return_value='/fake/xcrun'),patch.object(native,'execute_native',side_effect=ValueError('fake missing receipt')),patch('sys.argv',['gate','--require-native']),contextlib.redirect_stdout(io.StringIO()) as out:
            rc=native.main()
        result=json.loads(out.getvalue());self.assertEqual(rc,1);self.assertEqual(result['native'],'FAIL')
        self.assertNotIn('native_rows',result)

if __name__=='__main__':unittest.main(verbosity=2)
