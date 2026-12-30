#!/usr/bin/env python3
"""Current shipping single-repository workflow contracts, no CI/network/device."""
from pathlib import Path
import ast,copy,json,re,subprocess,unittest
from unittest.mock import patch
import yaml
import app_release as p
import app_release_transaction as tx
import app_publication_policy as policy
import single_repo_release as release
ROOT=Path(__file__).resolve().parents[1]
WF=ROOT/'.github/workflows/openminis-app.yml'

class Workflow(unittest.TestCase):
    def setUp(self):
        self.text=WF.read_text();self.w=yaml.load(self.text,Loader=yaml.BaseLoader)
        self.jobs=self.w['jobs'];self.steps=self.jobs['build']['steps']
    def test_one_public_workflow_and_one_compiler(self):
        self.assertEqual(set(self.w['on']),{'workflow_dispatch'})
        self.assertEqual(set(self.jobs),{'preflight-linux','build','publish'})
        self.assertEqual(self.jobs['build']['runs-on'],'macos-15')
        self.assertEqual(self.text.count('CODE_SIGNING_ALLOWED=NO'),1)
        self.assertFalse((ROOT/'.github/workflows/openminis-cloud-release.yml').exists())
        self.assertTrue((ROOT/'.github/archived-workflows/openminis-cloud-release.yml.disabled').is_file())
        for name in ['preflight-linux','build','publish']:
            self.assertIn("github.repository == 'HGFdel-dav/nbp-build'",self.jobs[name]['if'])
            self.assertIn("github.ref == 'refs/heads/main'",self.jobs[name]['if'])
        self.assertIn("github.repository_id == '1485508175'",self.jobs['publish']['if'])
    def test_build_requires_native_apple_tools_before_expensive_steps(self):
        names = [s.get('name') for s in self.steps]
        check = names.index('Check Apple silicon build environment')
        tools = names.index('Install build tools')
        self.assertEqual(self.jobs['build']['timeout-minutes'], '360')
        self.assertEqual(check, names.index('Select pinned App Xcode 26.0.1') + 1)
        self.assertLess(check, names.index('Prepare fixed iOS 15.5 SDK for source gate'))
        self.assertLess(check, names.index('Verify fixed source (never fetch or re-port upstream)'))
        self.assertLess(check, tools)
        self.assertLess(tools, names.index('Build native libraries'))
        for index, minutes in ((check, '5'), (tools, '20')):
            step = self.steps[index]
            self.assertEqual(step['if'], "env.APP_MODE == 'build'")
            self.assertEqual(step['timeout-minutes'], minutes)
            self.assertEqual(step['shell'], 'bash')
            self.assertNotIn('continue-on-error', step)
        body = self.steps[tools]['run']
        self.assertIn('tools=(meson ninja pkg-config nasm llvm lld libarchive ccache openssl@3)', body)
        self.assertLess(body.index('brew install --dry-run'), body.index('would build from source'))
        self.assertLess(body.index('would build from source'), body.index('brew install --force-bottle'))

    def test_build_is_readonly_publish_has_own_scoped_token_only(self):
        self.assertEqual(self.w['permissions'],{'contents':'read','actions':'read'})
        self.assertNotIn('permissions',self.jobs['build'])
        self.assertEqual(self.jobs['publish']['permissions'],{'contents':'write','actions':'read'})
        self.assertNotIn('secrets.',self.text)
        for forbidden in ['GITHUB_TOKEN_QQ','ORIGIN_IPA_RECIPIENT_KEY','CLOUD_BUILD_TOKEN','scripts/seal_origin_ipa.sh','openminis-private.cms','Niubiprass/OpenMinis']:
            self.assertNotIn(forbidden,self.text)
        self.assertEqual(self.jobs['build']['environment'],'private-build')
        self.assertEqual(self.w['concurrency'],{'group':'openminis-app-beta-latest','cancel-in-progress':'false'})
    def test_same_workflow_publish_depends_on_completed_build(self):
        pub=self.jobs['publish'];self.assertEqual(pub['needs'],['build'])
        self.assertIn("needs.build.result == 'success'",pub['if'])
        self.assertIn("needs.build.outputs.mode == 'build'",pub['if'])
        self.assertIn("needs.build.outputs.mode == 'resume'",pub['if'])
        self.assertEqual(pub['runs-on'],'ubuntu-24.04')
        for job in self.jobs.values():
            self.assertNotEqual(job.get('continue-on-error'),'true')
            for step in job['steps']:
                self.assertNotEqual(step.get('continue-on-error'),'true')
        for s in pub['steps']:
            run=s.get('run','')
            self.assertNotIn('xcodebuild',run)
            self.assertNotIn('dispatches',run)
            self.assertNotIn('workflow_run',run)
    def test_checkout_keeps_main_history_without_scanning_every_ref(self):
        # The current main lineage has fewer than 2,000 commits; retain every
        # ancestor for exact historical gates, but avoid fetching all branches/tags.
        for name in ('preflight-linux', 'build', 'publish'):
            checkout = next(s for s in self.jobs[name]['steps']
                            if s.get('uses', '').startswith('actions/checkout@'))
            self.assertEqual(checkout['with']['fetch-depth'], '2000', name)
            self.assertEqual(checkout['with']['fetch-tags'], 'false', name)
        history = int(subprocess.check_output(['git', 'rev-list', '--count', 'HEAD'], cwd=ROOT, text=True))
        self.assertLess(history, 2000, 'increase bounded checkout depth before main history reaches the cap')
        ancestor = subprocess.run(['git', 'merge-base', '--is-ancestor',
                                   '46c1180a5f6aa7b0a8ecc6a440794bd26251b367', 'HEAD'], cwd=ROOT)
        self.assertEqual(ancestor.returncode, 0, 'mandatory historical gate baseline must remain available')
    def test_mode_and_exact_artifact_ids_cross_jobs(self):
        outputs=self.jobs['build']['outputs']
        self.assertEqual(outputs,{'mode':'${{ steps.prepare.outputs.mode }}','ipa_artifact_id':'${{ steps.original_ipa.outputs.artifact-id }}','evidence_artifact_id':'${{ steps.evidence.outputs.artifact-id }}'})
        prepare=next(s for s in self.steps if s.get('id')=='prepare')
        self.assertIn('single_repo_release.py prepare',prepare['run'])
        self.assertIn('"$RUNNER_TEMP/single-mode.env"',prepare['run'])
        self.assertIn('"$GITHUB_OUTPUT"',prepare['run'])
        self.assertEqual(prepare['env']['GH_TOKEN'],'${{ github.token }}')
        pub=next(s for s in self.jobs['publish']['steps'] if 'single_repo_release.py publish ' in s.get('run',''))
        self.assertEqual(pub['env']['IPA_ARTIFACT_ID'],'${{ needs.build.outputs.ipa_artifact_id }}')
        self.assertEqual(pub['env']['EVIDENCE_ARTIFACT_ID'],'${{ needs.build.outputs.evidence_artifact_id }}')
        self.assertIn('--artifact-id "$IPA_ARTIFACT_ID"',pub['run'])
        self.assertIn('--evidence-artifact-id "$EVIDENCE_ARTIFACT_ID"',pub['run'])
        self.assertEqual(pub['if'],"needs.build.outputs.mode == 'build'")
        resume=next(s for s in self.jobs['publish']['steps'] if 'single_repo_release.py resume ' in s.get('run',''))
        self.assertEqual(resume['if'],"needs.build.outputs.mode == 'resume'")
        self.assertNotIn('artifact-id',resume['run'])
    def test_current_ipa_and_evidence_are_explicit_original_bytes(self):
        ipa=next(s for s in self.steps if s.get('id')=='original_ipa')
        self.assertEqual(ipa['name'],'Upload IPA delivery envelope')
        self.assertEqual(ipa['with']['name'],'OpenMinis-original-${{ github.sha }}')
        self.assertEqual(ipa['with']['path'],'${{ env.APP_IPA }}')
        self.assertEqual(ipa['with']['if-no-files-found'],'error')
        self.assertEqual(ipa['if'],"env.APP_MODE == 'build'")
        evidence=next(s for s in self.steps if s.get('id')=='evidence')
        self.assertEqual(evidence['with']['name'],'Minis-v64r-build-evidence')
        self.assertEqual(evidence['if'],'success() && env.APP_MODE == \'build\'')
        self.assertIn('single-release-evidence/ipa-verification.json',evidence['with']['path'])
        self.assertIn('single-release-evidence/SHA256SUMS',evidence['with']['path'])
        diagnostics=next(s for s in self.steps if s.get('id')=='diagnostics')
        self.assertEqual(diagnostics['if'],'always()')
        self.assertIn('ci-evidence/',diagnostics['with']['path'])
        self.assertIn('aojit/logs/',diagnostics['with']['path'])
        stage=next(s for s in self.steps if s.get('name')=='Stage exact release evidence at artifact root')
        self.assertLess(self.steps.index(stage),self.steps.index(evidence))
        self.assertIn('ipa-verification.json',stage['run']);self.assertIn('SHA256SUMS',stage['run'])
        for step in self.jobs['publish']['steps']:
            if step.get('uses','').startswith('actions/upload-artifact@'):
                paths=step['with']['path']
                for forbidden in ['candidate/','.ipa','.pem','.cms','single-release/**']:
                    self.assertNotIn(forbidden,paths)
    def test_native_package_checks_cannot_be_skipped_before_upload(self):
        names=[s.get('name') for s in self.steps]
        for name in release.BUILD_STEPS:
            self.assertEqual(names.count(name),1,name)
        gate=next(s for s in self.steps if s.get('id')=='source_gate')
        self.assertEqual(gate['continue-on-error'],'false')
        package=next(s for s in self.steps if s.get('name')=='Package without adding elevated entitlements')
        body=package['run']
        self.assertIn('steps.source_gate.outcome',body)
        self.assertLess(body.index('Set :MinisBuildNumber'),body.index('v64r_package.py'))
        self.assertLess(body.index('zip -qry'),body.index('codesign --verify --deep --strict'))
        self.assertLess(body.index('codesign --verify --deep --strict'),body.index('ci_verify_lyrics_ipa.py'))
        self.assertLess(names.index(package['name']),names.index('Upload IPA delivery envelope'))
        updater=next(s for s in self.steps if s.get('name')=='Verify private in-app update implementation')
        self.assertIn('test_single_repo_updater.py --require-native',updater['run'])
    def test_shell_bodies_parse_without_execution(self):
        for job in self.jobs.values():
            for step in job['steps']:
                if 'run' not in step:continue
                body=re.sub(r'\$\{\{.*?\}\}','ACTION_VALUE',step['run'])
                result=subprocess.run(['bash','-n'],input=body,capture_output=True,text=True)
                self.assertEqual(result.returncode,0,step.get('name','')+result.stderr)
    def test_new_tests_are_mandatory_not_only_historical_projection(self):
        import ci_select_tests as select
        for file in ['test_single_repo_release.py','test_single_repo_updater.py']:
            self.assertIn('scripts/'+file,select.LINUX_PREFLIGHT)
        body=next(s['run'] for s in self.jobs['preflight-linux']['steps'] if s.get('name','').startswith('Cheap Linux'))
        self.assertIn('"$RUNNER_TEMP/openminis-workflow-tools/bin/python" scripts/test_single_repo_workflow.py',body)
        self.assertIn('test_single_repo_updater.py --require-native',str(self.steps))
    def test_unreviewed_destinations_and_old_unguarded_cli_still_refused(self):
        self.assertEqual(tx.destination(object()),('Niubiprass/OpenMinis','beta-latest'))
        class New:
            transaction_repository='HGFdel-dav/nbp-build';transaction_channel='beta-latest'
        self.assertEqual(tx.destination(New()),('HGFdel-dav/nbp-build','beta-latest'))
        for repo,tag in [('other/repo','beta-latest'),('Niubiprass/OpenMinis','beta-latest'),('HGFdel-dav/nbp-build','unreviewed')]:
            obj=type('Bad',(),{'transaction_repository':repo,'transaction_channel':tag})()
            with self.subTest(repo=repo,tag=tag),self.assertRaises(ValueError):tx.destination(obj)
        for action in ['prepare','publish','resume','unrelated']:
            with self.subTest(action=action),self.assertRaises(ValueError):policy.authorize(action)
        request={'action':release.ACTION}
        with patch.object(release,'candidate',return_value=('ipa','manifest','sha')) as guard:
            self.assertEqual(policy.authorize(release.ACTION,request),('ipa','manifest','sha'))
        guard.assert_called_once_with(request)
    def test_exact_historical_inverse_refuses_unrelated_drift(self):
        import single_repo_legacy_projection as historic
        inventory=historic.projection_inventory()
        self.assertEqual(len(inventory),3)
        for name in inventory:
            expected=historic.historical_bytes(ROOT/name)
            original=Path.read_bytes
            def altered(path):
                data=original(path)
                return data+b'\n' if path==ROOT/historic.CURRENT_PATH[name] else data
            with self.subTest(name=name),patch.object(Path,'read_bytes',altered),self.assertRaises(ValueError):
                historic.historical_bytes(ROOT/name)
            self.assertEqual(__import__('hashlib').sha256(expected).hexdigest(),historic.BASE_SHA[name])

if __name__=='__main__':unittest.main(verbosity=2)
