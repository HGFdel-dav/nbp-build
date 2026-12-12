#!/usr/bin/env python3
"""Offline Codemagic contract and branch simulation. Does not access host account, macOS or network."""
import contextlib,io,json,os,subprocess,tempfile,unittest
from pathlib import Path
from unittest import mock
import yaml
import cm406_driver as d
from test_cm406_submodules import PINS as INDEPENDENT_PINS
import cm406_test_base as baseline
from cm406_tools import sdk_tree
ROOT=Path(__file__).resolve().parents[1];SHA='7'*40

def shape():
    y=yaml.load((ROOT/'.github/workflows/openminis-app.yml').read_text(),Loader=yaml.BaseLoader);return {k:[s for s in j['steps'] if 'run' in s] for k,j in y['jobs'].items()}
class Contracts(unittest.TestCase):
    def test_no_automatic_build_or_public_download(self):
        y=yaml.safe_load((ROOT/'codemagic.yaml').read_text()); self.assertEqual(set(y),{'workflows'});self.assertEqual(list(y['workflows']),['openminis-private-manual']); w=next(iter(y['workflows'].values()));self.assertEqual(set(w),{'name','instance_type','max_build_duration','environment','scripts','cache'});self.assertEqual(w['instance_type'],'mac_mini_m2');self.assertEqual(w['max_build_duration'],60);self.assertEqual(w['environment']['xcode'],'26.0'); self.assertEqual(len(w['scripts']),1);self.assertEqual(w['scripts'][0]['script'].count('cm406_driver.py'),1)
        self.assertFalse(any('DerivedData' in x or 'IPA' in x or '.ipa' in x for x in w['cache']['cache_paths']));gh=yaml.load((ROOT/'.github/workflows/openminis-app.yml').read_text(),Loader=yaml.BaseLoader);self.assertEqual(set(gh['on']),{'workflow_dispatch'});self.assertTrue(all("github.ref == 'refs/heads/main'" in job['if'] for job in gh['jobs'].values()))
    def test_non_manual_wrong_target_and_no_delivery_refused(self):
        good={'CM_REPO_SLUG':'Niubiprass/OpenMinis','CM_BRANCH':d.BRANCH,'CM_COMMIT':SHA,'CM_TRIGGER_SOURCE':'api','MINIS_GECKO_COMPAT_BUILD':'1',d.TOKEN:'test-value',d.APPROVE:'static-only:'+SHA};d.guard(good,SHA)
        for changes in [{'CM_TRIGGER_SOURCE':'webhook'},{'CM_TRIGGER_SOURCE':'schedule'},{'CM_BRANCH':'main'},{'CM_REPO_SLUG':'another/repo'},{'CM_PULL_REQUEST':'true'},{'CM_TAG':'v1'},{'CM_COMMIT':'8'*40},{d.APPROVE:''},{d.TOKEN:''},{'MINIS_GECKO_COMPAT_BUILD':'0'},{'MINIS_GECKO_COMPAT_BUILD':''},{d.APPROVE:'publish-407-beta-latest:'+SHA}]:
            with self.subTest(changes=list(changes)),self.assertRaises(ValueError):d.guard({**good,**changes},SHA)
    def test_pack_guard_requires_real_success(self):
        package=next(s['run'] for s in shape()['build'] if s['name']==d.PACKAGE); self.assertIn('"failure" != success',d.package_body(package,False));self.assertIn('"success" != success',d.package_body(package,True));self.assertIn('ci_verify_lyrics_ipa.py',package)
    def test_verified_baseline_requires_success_and_ancestor(self):
        m={'schema':1,'context':'x','source':SHA,'verified':True};self.assertEqual(baseline.match(m,'x',lambda s:True),SHA)
        for x in [dict(m,verified=False),dict(m,context='old-host'),dict(m,source='HEAD~1'),{},None]:self.assertIsNone(baseline.match(x,'x',lambda s:True))
        self.assertIsNone(baseline.match(m,'x',lambda s:False))
    def test_sdk_hash_matches_a_real_git_tree_including_links_and_exec(self):
        with tempfile.TemporaryDirectory() as temp:
            p=Path(temp);(p/'sdk/sub').mkdir(parents=True);(p/'sdk/plain').write_bytes(b'plain\x00');(p/'sdk/sub/run').write_text('run');(p/'sdk/sub/run').chmod(0o755);(p/'sdk/link').symlink_to('plain');
            for c in [('init','-q'),('add','sdk')]:subprocess.run(['git','-C',str(p),*c],env={'HOME':temp,'PATH':os.environ['PATH'],'GIT_CONFIG_NOSYSTEM':'1'},check=True)
            tree=subprocess.check_output(['git','-C',str(p),'write-tree'],text=True).strip();oid=subprocess.check_output(['git','-C',str(p),'rev-parse',tree+':sdk'],text=True).strip();self.assertEqual(sdk_tree(p/'sdk').hex(),oid);(p/'sdk/sub/run').chmod(0o644);self.assertNotEqual(sdk_tree(p/'sdk').hex(),oid)
    def simulate(self,cache_result=0,fail=None,gecko=False):
        actual=shape(); events=[];old=Path.cwd();secrets=('Z_FAKE_406', 'static-only:'+SHA)
        with tempfile.TemporaryDirectory() as td,contextlib.ExitStack() as st:
            root=Path(td);p=root/'src/ios/Configs';p.mkdir(parents=True);(p/'ProviderCustomization.xcconfig.example').write_text('test');(root/'scripts').mkdir();(root/'scripts/cm406_xcrun.sh').write_text(':');os.chdir(td);st.callback(os.chdir,old)
            st.enter_context(mock.patch.dict(os.environ,{'PATH':'/usr/bin:/bin','HOME':td,'CM_BUILD_DIR':td,'CM_TRIGGER_SOURCE':'api','CM_COMMIT':SHA,'CM_REPO_SLUG':d.REPO,'CM_BRANCH':d.BRANCH,'MINIS_GECKO_COMPAT_BUILD':'1',d.TOKEN:secrets[0],d.APPROVE:secrets[1]},clear=True));st.enter_context(mock.patch.object(d.platform,'system',return_value='Darwin'));st.enter_context(mock.patch.object(d.platform,'machine',return_value='x86_64'))
            def input_gate(root,head):
                if fail=='exact-inputs':raise ValueError('simulated exact input mismatch')
                return 0
            st.enter_context(mock.patch('verify_gecko_build_inputs_20261205.verify',side_effect=input_gate))  # Actual Git verifier has separate real-tree tests.
            st.enter_context(mock.patch('gecko_compat_ipa_profile.enabled',return_value=gecko))
            for k,v in [('git',SHA),('read',None),('save',None)]:st.enter_context(mock.patch.object(d.base,k,return_value=v))
            for k,v in [('read_steps',actual),('device_sdk',root/'sdk'),('go_bin','/tmp/fake-go')]:st.enter_context(mock.patch.object(d,k,return_value=v))
            # SDK selection itself is tested against native-tool/metadata fixtures separately.
            def stock(env):
                self.assertEqual(env['MINIS_IOS_SDK'],str(root/'sdk'));self.assertNotIn(d.TOKEN,env)
                if fail=='stock-sdk':events.append(('stock-sdk',));raise ValueError('simulated stock selection failure')
                return {'DEVELOPER_DIR':'/stock/Developer','MINIS_IOS_SDK':'/stock/iPhoneOS26.0.sdk'}
            st.enter_context(mock.patch('cm406_effective_sdk.stock_overrides',side_effect=stock))
            def host_output(args,**kw):
                if args[0]=='/usr/bin/sw_vers':return {'-productVersion':'15.7','-buildVersion':'24G222'}[args[1]]
                if args[0]=='/usr/bin/xcodebuild':return 'Xcode 26.0.1\nBuild version 17A400'
                if args==['git','submodule','status','--recursive']:
                    # Independent reviewed Git metadata, never the table under test.
                    return '\n'.join(' '+oid+' '+path for path,oid in INDEPENDENT_PINS.items())
                if args[0]=='brew':return '/tmp/fakebrew'
                self.fail('unexpected host probe: '+args[0])
            st.enter_context(mock.patch('cm406_tools.brew_identity',return_value='tool-hash'));st.enter_context(mock.patch.object(d.subprocess,'check_output',side_effect=host_output))
            def step(*args,env,check=True):
                a=tuple(map(str,args));secret_step='scripts/cm406_private_delivery.py' in a
                self.assertEqual(d.TOKEN in env,secret_step);self.assertEqual(d.APPROVE in env,secret_step);events.append(a)
                if any(x in a for x in ['scripts/cm406_early_ios15.py','scripts/cm406_sdk_probe.py']):self.assertEqual(env['MINIS_IOS_SDK'],str(root/'sdk'))
                if 'scripts/cm406_nio155.py' in a:
                    self.assertIn(a[-1],('restore-upstream','verify-upstream'));self.assertEqual(env['MINIS_IOS_SDK'],'/stock/iPhoneOS26.0.sdk')
                self.assertNotIn('scripts/cm406_xcode_sdk.py',a)
                if 'scripts/app_release_validation.py' in a:Path(env['GITHUB_ENV']).write_text('APP_MODE=build\nAPP_BUILD=424\nAPP_IPA=Minis-1.16-build424-iOS15.5.ipa\nAPP_PUBLISH_ALLOWED=0\n')
                if fail and fail in a:raise ValueError('simulated step failure')
                return mock.Mock(returncode=cache_result if a[-1]=='restore' else 0)
            def shell(body,env):
                self.assertNotIn(d.TOKEN,env);tag=next((s['name'] for j in actual.values() for s in j if s['run']==body),d.PACKAGE);
                orig=next(x['run'] for x in actual['build'] if x['name']==d.COMPILE)
                from cm406_effective_sdk import commands
                probe,compile_body=commands(orig)
                if body in (probe,compile_body):
                    self.assertEqual(env['XCBUILD_SKIP_RUN_DESTINATION_OVERRIDE'],'YES');self.assertEqual(env['MINIS_IOS_SDK'],'/stock/iPhoneOS26.0.sdk');tag='effective-sdk' if body==probe else d.COMPILE
                events.append((tag,));
                if fail==tag:raise ValueError('simulated shell failure')
            st.enter_context(mock.patch.object(d,'run',side_effect=step));st.enter_context(mock.patch.object(d,'shell',side_effect=shell));st.enter_context(contextlib.redirect_stdout(io.StringIO()));
            if fail or cache_result not in (0,3):
                with self.assertRaises(ValueError):d.main()
            else:d.main()
        return [s[-1] for s in events]
    def test_new_pin_preflight_failure_stops_before_download_or_build(self):
        events=self.simulate(fail='scripts/test_cm406_submodules.py')
        self.assertIn('--require-checkout',events)
        self.assertNotIn('--recursive',events)
        self.assertNotIn(d.COMPILE,events);self.assertNotIn('upload',events)
        with mock.patch.object(d,'MODULE_PINS',{**INDEPENDENT_PINS,'deps/proot':'0'*40}):
            with self.assertRaisesRegex(ValueError,'wrong locked submodule revision: deps/proot'):
                self.simulate()

    def test_exact_input_failure_stops_before_any_network_or_build(self):
        self.assertEqual(self.simulate(fail='exact-inputs'),[])
    def test_hot_skips_brew_and_all_five_native_builds(self):
        e=self.simulate();self.assertIn('restore',e);self.assertNotIn('store',e);self.assertFalse(any(s.startswith('deps/') for s in e));self.assertEqual(e.count(d.COMPILE),1);self.assertEqual(e.count('upload'),1)
    def test_nio_checks_precede_work_and_surround_compile(self):
        e=self.simulate();self.assertEqual(e.count('restore-upstream'),1);self.assertEqual(e.count('verify-upstream'),2)
        self.assertNotIn('prepare',e);self.assertNotIn('verify',e)
        self.assertLess(e.index('restore-upstream'),e.index('scripts/cm406_early_ios15.py'));self.assertLess(e.index('verify-upstream'),e.index(d.COMPILE));self.assertGreater(len(e)-1-e[::-1].index('verify-upstream'),e.index(d.COMPILE));self.assertLess(len(e)-1-e[::-1].index('verify-upstream'),e.index(d.PACKAGE))
    def test_cold_builds_then_saves_once(self):
        e=self.simulate(3);self.assertEqual(sum(s.startswith('deps/') for s in e),5);self.assertLess(e.index('store'),e.index(d.COMPILE));self.assertEqual(e.count('upload'),1)
    def test_preflight_source_cache_compile_and_sign_failure_stop(self):
        for phase in ('check','scripts/cm406_history.py','effective-sdk','stock-sdk','scripts/cm406_sdk_probe.py','restore-upstream','verify-upstream','scripts/cm406_early_ios15.py',d.UPDATE,d.BROWSER,'Verify fixed source (never fetch or re-port upstream)','deps/build_ffmpeg.sh',d.COMPILE,d.PACKAGE):
            with self.subTest(phase=phase):
                e=self.simulate(3,phase);self.assertEqual(e.count(phase),1);self.assertNotIn('upload',e)
        e=self.simulate(1);self.assertNotIn(d.COMPILE,e)
if __name__=='__main__':unittest.main(verbosity=2)
