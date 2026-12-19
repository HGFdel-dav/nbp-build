#!/usr/bin/env python3
"""Static workflow wiring plus bash syntax; no cloud credentials or CI requests."""
from pathlib import Path
import ast,re,subprocess,unittest
from unittest.mock import patch
import yaml
import app_release as p
import app_publication_policy as policy
import cloud_release_candidate as candidate

ROOT=Path(__file__).resolve().parents[1]
NAME='.github/workflows/openminis-cloud-release.yml'

class WorkflowTests(unittest.TestCase):
    def setUp(self):
        from single_repo_legacy_projection import historical_text
        self.text=historical_text(ROOT/NAME)
        self.wf=yaml.load(self.text,Loader=yaml.BaseLoader)
        self.job=self.wf['jobs']['cloud-delivery'];self.steps=self.job['steps']
        self.build=yaml.load(historical_text(ROOT/'.github/workflows/openminis-app.yml'),Loader=yaml.BaseLoader)
    def test_private_only_fixed_dispatch_context(self):
        self.assertEqual(set(self.wf['on']),{'workflow_dispatch'})
        self.assertEqual(set(self.wf['jobs']),{'cloud-delivery'})
        for token in ["github.repository == 'Niubiprass/OpenMinis'","github.repository_id == '1392495730'","github.ref == 'refs/heads/ios15-160652-four-features'","github.event_name == 'workflow_dispatch'"]:
            self.assertIn(token,self.job['if'])
        self.assertNotIn('pull_request',self.text);self.assertNotIn('repository_dispatch',self.text)
    def test_only_private_job_can_publish_and_no_public_secrets(self):
        self.assertEqual(self.wf['permissions'],{'contents':'read'})
        self.assertEqual(self.job['permissions'],{'contents':'write'})
        self.assertEqual(self.build['permissions']['contents'],'read')
        from single_repo_legacy_projection import historical_text
        public=historical_text(ROOT/'.github/workflows/openminis-app.yml')
        self.assertNotIn('secrets.',public)
        self.assertNotIn('ORIGIN_IPA_RECIPIENT_KEY',public)
        self.assertNotIn('CLOUD_BUILD_TOKEN',public)
        self.assertIn('test -f scripts/app-release-validation-only.json',public)
        self.assertIn("env.APP_PUBLISH_ALLOWED == '1'",public)
    def test_single_cloud_build_not_a_second_compiler(self):
        for word in ['xcodebuild','CODE_SIGNING_ALLOWED','v64r_package.py','seal_origin_ipa.sh','app_release.py publish']:
            self.assertNotIn(word,self.text)
        starts=[s for s in self.steps if 'cloud_release_controller.py start ' in s.get('run','')]
        self.assertEqual(len(starts),1)
        self.assertIn('source_run_id',self.wf['on']['workflow_dispatch']['inputs'])
        self.assertIn('source_attempt',self.wf['on']['workflow_dispatch']['inputs'])
        self.assertEqual(self.build['on']['workflow_dispatch']['inputs']['release_request']['default'],'')
        self.assertEqual(self.build['run-name'],'OpenMinis build ${{ inputs.release_request || github.sha }}')
    def test_private_serialized_no_cancel_on_index_switch(self):
        self.assertEqual(self.wf['concurrency'],{'group':'openminis-app-beta-latest','cancel-in-progress':'false'})
        self.assertEqual(self.job['runs-on'],'ubuntu-24.04')
        self.assertEqual(self.job['timeout-minutes'],'360')
        self.assertNotIn('continue-on-error',self.text)
    def test_package_verification_before_online_publish_in_order(self):
        runs=[s.get('run','') for s in self.steps]
        pos=lambda t:next(i for i,s in enumerate(runs) if t in s)
        self.assertLess(pos('verify_app_release_inputs.py'),pos('cloud_release_controller.py start'))
        self.assertLess(pos('test_app_release_recovery.py'),pos('cloud_release_controller.py start'))
        self.assertLess(pos('cloud_release_controller.py start'),pos('cloud_release_controller.py wait'))
        self.assertLess(pos('cloud_release_controller.py wait'),pos('cloud_release_controller.py release'))
        for s in self.steps:
            is_release='cloud_release_controller.py release ' in s.get('run','')
            if not is_release:
                self.assertNotIn('ORIGIN_IPA_RECIPIENT_KEY',s.get('env',{}))
                self.assertNotIn('ORIGIN_IPA_RECIPIENT_KEY',s.get('run',''))
            else:
                self.assertEqual(s['env']['ORIGIN_IPA_RECIPIENT_KEY'],'${{ secrets.ORIGIN_IPA_RECIPIENT_KEY }}')
        self.assertNotIn('ORIGIN_IPA_RECIPIENT_KEY',self.wf.get('env',{}))
        self.assertNotIn('ORIGIN_IPA_RECIPIENT_KEY',self.job.get('env',{}))
    def test_artifacts_never_include_decrypted_package_or_key(self):
        artifact=next(s for s in self.steps if s.get('uses','').startswith('actions/upload-artifact@'))
        self.assertEqual(artifact['if'],'always()')
        path=artifact['with']['path']
        for forbidden in ['candidate/','.ipa','.pem','.cms','recipient','key','cloud-release/**']:
            self.assertNotIn(forbidden,path)
        self.assertIn('/COMPLETE.json',path)
        self.assertIn('/publication/publication.json',path)
    def test_checkout_immutable_without_persisted_credential_or_submodules(self):
        checkout=next(s for s in self.steps if s.get('uses','').startswith('actions/checkout@'))
        self.assertEqual(checkout['with']['ref'],'${{ github.sha }}')
        self.assertEqual(checkout['with']['persist-credentials'],'false')
        self.assertEqual(checkout['with']['submodules'],'false')
    def test_all_shell_bodies_parse_without_execution(self):
        for step in self.steps:
            if 'run' in step:
                body=re.sub(r'\$\{\{.*?\}\}','ACTION_VALUE',step['run'])
                r=subprocess.run(['bash','-n'],input=body,text=True,capture_output=True)
                self.assertEqual(r.returncode,0,step.get('name','')+r.stderr)
    def test_release_policy_explicit_action_only_and_candidate_before_tx(self):
        for action in ['prepare','publish','resume','unknown']:
            with self.subTest(action=action),self.assertRaises(ValueError):policy.authorize(action)
        for req in [None,{}, {'action':candidate.ACTION}]:
            with self.subTest(request=req),self.assertRaises(ValueError):policy.authorize(candidate.ACTION,req)
        source=object();host=object();request={'action':candidate.ACTION,'source_api':source,'host':host}
        with patch.object(candidate,'candidate',return_value=('ipa','manifest','commit')) as authorize:
            self.assertEqual(policy.authorize(candidate.ACTION,request),('ipa','manifest','commit'))
        authorize.assert_called_once_with(source,host,request)
        import inspect
        body=inspect.getsource(p.publish)
        self.assertLess(body.index('policy.authorize'),body.index('host.require_private'))
        self.assertLess(body.index('policy.authorize'),body.index('tx.publish'))
    def test_cloud_tests_always_selected_by_portable_gate(self):
        import ci_select_tests as sel
        for name in ['controller','candidate','host']:
            self.assertIn('scripts/test_cloud_release_'+name+'.py',sel.LINUX_PREFLIGHT)
        linux=self.build['jobs']['preflight-linux']['steps']
        body=next(s['run'] for s in linux if s.get('name','').startswith('Cheap Linux'))
        self.assertIn('"$RUNNER_TEMP/openminis-workflow-tools/bin/python" scripts/test_cloud_release_workflow.py',body)
        self.assertNotIn('scripts/test_cloud_release_workflow.py',sel.LINUX_PREFLIGHT)

if __name__=='__main__':unittest.main(verbosity=2)
