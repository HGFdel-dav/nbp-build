"""Behavioral tests of actual packaging/build selectors; mocks never sign or build.
Default WK checks remain, Gecko needs a separate exact-commit approval.
"""
import contextlib,io,os,unittest
from pathlib import Path
from unittest import mock
import cm406_driver as d
import test_cm406_manual as old
SHA=old.SHA
class CompatibleBuildTests(unittest.TestCase):
 def simulate(self,approved=True,fail=None,publish=False):
  events=[];root=old.ROOT
  original_patch=mock.patch.dict
  # Reuse the existing REAL driver simulation; augment only new exact inputs.
  def patch_dict(mapping,values=(),*args,**kw):
   if mapping is os.environ and isinstance(values,dict) and values.get('CM_COMMIT')==SHA:
    values={**values,'MINIS_GECKO_COMPAT_BUILD':'1','MINIS_GECKO_COMPAT_APPROVAL':('build:'+SHA if approved else 'wrong')}
    if publish:values[d.APPROVE]='publish-407-beta-latest:'+SHA
   return original_patch(mapping,values,*args,**kw)
  original_run=d.run; original_check=d.subprocess.check_output
  # The old harness mocks these inside its stack, so capture new calls by a
  # narrow wrapper around mock.patch.object installed by that same harness.
  original_patch_object=mock.patch.object
  def patched(target,attribute,*args,**kw):
   if target is d and attribute=='run' and 'side_effect' in kw:
    fn=kw['side_effect']
    def run(*argv,env,check=True):
     paths=tuple(map(str,argv));events.append(paths)
     new=any(n in paths for n in ['scripts/prepare_gecko_engine.py','scripts/prepare_gecko_browser.py','scripts/verify_gecko_engine.py','scripts/test_gecko_compat_20261204.py','scripts/test_gecko_browser_20261202.py','scripts/test_cm406_private_delivery.py','scripts/test_cm406_pat_compat_20261205.py','scripts/test_gecko_cache_boundary_20261205.py']) or (paths and paths[0]=='gem')
     if new:
      self.assertNotIn(d.TOKEN,env);self.assertNotIn(d.APPROVE,env)
      if fail and fail in paths:raise ValueError('simulated compatible failure')
      if 'scripts/prepare_gecko_engine.py' in paths:self.assertEqual(env['MINIS_GECKO_CI_BUILD_APPROVED'],'1');self.assertIn('/stock/iPhoneOS26.0.sdk',paths)
      return mock.Mock(returncode=0)
     return fn(*argv,env=env,check=check)
    kw['side_effect']=run
   elif target is d.subprocess and attribute=='check_output' and 'side_effect' in kw:
    fn=kw['side_effect']
    def output(argv,**options):
     if argv==['/usr/bin/xcrun','--sdk','iphoneos','--show-sdk-path']:return '/stock/iPhoneOS26.0.sdk\n'
     return fn(argv,**options)
    kw['side_effect']=output
   return original_patch_object(target,attribute,*args,**kw)
  with mock.patch('unittest.mock.patch.dict',side_effect=patch_dict),mock.patch('unittest.mock.patch.object',side_effect=patched):
   case=old.Contracts(methodName='test_hot_skips_brew_and_all_five_native_builds')
   if not approved or publish or fail:
    with self.assertRaises(ValueError):case.simulate(gecko=True)
   else:case.simulate(gecko=True)
  return events
 def test_approved_full_build_has_one_engine_and_original_package(self):
  e=self.simulate();flat=[x for row in e for x in row]
  for n in ['scripts/test_gecko_compat_20261204.py','scripts/prepare_gecko_engine.py','scripts/prepare_gecko_browser.py','scripts/verify_gecko_engine.py','scripts/test_cm406_private_delivery.py','scripts/test_cm406_pat_compat_20261205.py','scripts/test_gecko_cache_boundary_20261205.py']:self.assertEqual(flat.count(n),1)
  self.assertEqual(flat.count('upload'),1)
 def test_missing_exact_approval_stops_before_build(self):self.assertEqual(self.simulate(approved=False),[])
 def test_no_new_implicit_publish_grant(self):self.assertEqual(self.simulate(publish=True),[])
 def test_actual_new_stage_failure_never_uploads(self):
  for phase in ['scripts/test_gecko_compat_20261204.py','scripts/prepare_gecko_engine.py','scripts/prepare_gecko_browser.py','scripts/verify_gecko_engine.py','scripts/test_cm406_private_delivery.py','scripts/test_cm406_pat_compat_20261205.py','scripts/test_gecko_cache_boundary_20261205.py']:
   with self.subTest(phase=phase):
    e=self.simulate(fail=phase);self.assertFalse(any('upload' in row or 'publish' in row for row in e))
if __name__=='__main__':unittest.main(verbosity=2)
