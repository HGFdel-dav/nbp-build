"""Behavioral tests of actual packaging/build selectors; mocks never sign or build.
Default WK checks remain, Gecko needs a separate exact-commit approval.
"""
import ast,contextlib,io,json,os,shutil,subprocess,sys,tempfile,unittest,venv
from pathlib import Path
from unittest import mock
import cm406_driver as d
import test_cm406_manual as old
SHA=old.SHA
class CompatibleBuildTests(unittest.TestCase):
 def simulate(self,approved=True,fail=None,publish=False,cancel=None):
  events=[];root=old.ROOT;self.last_events=events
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
     new=any(n in paths for n in ['scripts/prepare_gecko_engine.py','scripts/prepare_gecko_browser.py','scripts/verify_gecko_engine.py','scripts/test_gecko_compat_20261204.py','scripts/test_gecko_browser_20261202.py','scripts/test_cm406_private_delivery.py','scripts/test_cm406_pat_compat_20261205.py','scripts/test_gecko_cache_boundary_20261205.py','scripts/test_gecko_full_build_20261204.py','scripts/test_gecko_host_tools.py']) or (paths and paths[0]=='gem')
     if new:
      self.assertNotIn(d.TOKEN,env);self.assertNotIn(d.APPROVE,env)
      if 'scripts/test_gecko_full_build_20261204.py' in paths:
       self.assertEqual(paths[0],str(Path(env['RUNNER_TEMP'])/'openminis-workflow-tools/bin/python'))
       self.assertTrue(check)
       self.assertEqual([x[0] for x in events if '-m' in x and 'pip' in x],[paths[0]])
      if cancel and cancel in paths:raise KeyboardInterrupt('offline cancellation')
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
  for n in ['scripts/test_gecko_compat_20261204.py','scripts/prepare_gecko_engine.py','scripts/prepare_gecko_browser.py','scripts/verify_gecko_engine.py','scripts/test_cm406_private_delivery.py','scripts/test_cm406_pat_compat_20261205.py','scripts/test_gecko_cache_boundary_20261205.py','scripts/test_gecko_full_build_20261204.py','scripts/test_gecko_host_tools.py']:self.assertEqual(flat.count(n),1)
  self.assertEqual(flat.count('upload'),1)
 def test_missing_exact_approval_stops_before_build(self):self.assertEqual(self.simulate(approved=False),[])
 def test_no_new_implicit_publish_grant(self):self.assertEqual(self.simulate(publish=True),[])
 def test_actual_new_stage_failure_never_uploads(self):
  for phase in ['scripts/test_gecko_compat_20261204.py','scripts/prepare_gecko_engine.py','scripts/prepare_gecko_browser.py','scripts/verify_gecko_engine.py','scripts/test_cm406_private_delivery.py','scripts/test_cm406_pat_compat_20261205.py','scripts/test_gecko_cache_boundary_20261205.py','scripts/test_gecko_full_build_20261204.py','scripts/test_gecko_host_tools.py']:
   with self.subTest(phase=phase):
    e=self.simulate(fail=phase);self.assertFalse(any('upload' in row or 'publish' in row for row in e))
 def test_full_build_test_cancel_stops_without_engine_or_upload(self):
  for phase in ('scripts/test_gecko_full_build_20261204.py','scripts/test_gecko_host_tools.py'):
   with self.subTest(phase=phase):
    with self.assertRaises(KeyboardInterrupt):self.simulate(cancel=phase)
    flat=[x for row in self.last_events for x in row]
    self.assertEqual(flat.count(phase),1)
    for later in ('scripts/prepare_gecko_engine.py',d.COMPILE,'upload','publish'):self.assertNotIn(later,flat)
 def test_full_build_test_failure_stops_before_engine(self):
  phase='scripts/test_gecko_full_build_20261204.py';events=self.simulate(fail=phase)
  flat=[x for row in events for x in row];self.assertEqual(flat.count(phase),1)
  for later in ('scripts/prepare_gecko_engine.py',d.COMPILE,'upload','publish'):self.assertNotIn(later,flat)

class CleanPythonEnvironment(unittest.TestCase):
 """Real CPython venv + actual PyYAML pure sources, no pip/network/Apple build.
 Only the child test selector is added to avoid recursively running this class.
 Dependency placement is an offline fixture, NOT a wheel/pip installer test.
 """
 @classmethod
 def setUpClass(cls):
  cls.temp=tempfile.TemporaryDirectory(prefix='gecko-python-env-');cls.addClassCleanup(cls.temp.cleanup);cls.root=Path(cls.temp.name)
  cls.env={'PATH':os.defpath,'HOME':str(cls.root),'PYTHONNOUSERSITE':'1','PYTHONDONTWRITEBYTECODE':'1','PYTHONMALLOC':'malloc','GIT_CONFIG_NOSYSTEM':'1','GIT_CONFIG_GLOBAL':os.devnull,'GIT_NO_LAZY_FETCH':'1','GIT_ALLOW_PROTOCOL':'','GIT_TERMINAL_PROMPT':'0'}
  cls.host_root=cls.root/'host';cls.tools_root=cls.root/'tools';cls.empty_root=cls.root/'empty-tools'
  for root in (cls.host_root,cls.tools_root,cls.empty_root):
   venv.EnvBuilder(with_pip=False,system_site_packages=False,symlinks=True).create(root)
   assert 'include-system-site-packages = false' in (root/'pyvenv.cfg').read_text()
  cls.host=cls.host_root/'bin/python';cls.tools=cls.tools_root/'bin/python';cls.empty=cls.empty_root/'bin/python'
  for exe in (cls.host,cls.tools,cls.empty):
   r=cls.child(exe,'-c',"import importlib.util; assert importlib.util.find_spec('yaml') is None; assert importlib.util.find_spec('PIL') is None")
   assert r.returncode==0,r.stderr
  # Use the SAME actual locked PyYAML already installed by the driver, not a stub
  # or host PYTHONPATH. Copy Python modules only; optional libyaml is not required.
  assert old.yaml.__version__=='6.0.3','offline isolation requires the existing pinned PyYAML6.0.3'
  r=cls.child(cls.tools,'-c',"import sysconfig; print(sysconfig.get_paths()['purelib'])");assert r.returncode==0,r.stderr
  dest=Path(r.stdout.strip())/'yaml';assert dest.is_relative_to(cls.tools_root);dest.mkdir()
  src=Path(old.yaml.__file__).parent;count=0
  for p in src.rglob('*.py'):
   assert not p.is_symlink();q=dest/p.relative_to(src);q.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(p,q);assert q.read_bytes()==p.read_bytes();count+=1
  assert count>=10
  cls.script=Path(__file__).resolve();cls.candidate=Path(d.__file__).resolve()
 @classmethod
 def child(cls,exe,*args,cwd=None):
  return subprocess.run([str(exe),'-B',*map(str,args)],cwd=cwd or cls.root,env=cls.env,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True,timeout=180)
 def selected_command(self,tools=None):
  # Evaluate the ACTUAL single production call, not a retyped interpreter choice.
  tree=ast.parse(self.candidate.read_text());name='scripts/test_gecko_full_build_20261204.py'
  calls=[n for n in ast.walk(tree) if isinstance(n,ast.Call) and isinstance(n.func,ast.Name) and n.func.id=='run' and any(isinstance(a,ast.Constant) and a.value==name for a in n.args)]
  self.assertEqual(len(calls),1);seen=[]
  def capture(*args,env,check=True):seen.append((tuple(map(str,args)),env,check))
  from types import SimpleNamespace
  eval(compile(ast.Expression(calls[0]),str(self.candidate),'eval'),{'run':capture,'vp':tools or self.tools,'sys':SimpleNamespace(executable=str(self.host)),'env':self.env})
  self.assertEqual(len(seen),1);args,env,checked=seen[0];self.assertEqual(args[1:],(name,));self.assertIs(env,self.env);self.assertTrue(checked)
  return args
 def test_host_has_no_yaml_and_reproduces_old_import_failure(self):
  r=self.child(self.host,self.script,'CompatibleBuildTests')
  self.assertEqual(r.returncode,1);self.assertIn("ModuleNotFoundError: No module named 'yaml'",r.stderr);self.assertNotIn('Ran 6 tests',r.stderr)
 def test_dependencies_exist_only_in_tools_env(self):
  r=self.child(self.tools,'-c',"import yaml,sys; from pathlib import Path; assert yaml.__version__=='6.0.3'; assert Path(yaml.__file__).is_relative_to(Path(sys.prefix)); assert yaml.safe_load('answer: 42')['answer']==42")
  self.assertEqual(r.returncode,0,r.stderr)
  for exe in (self.host,self.empty):
   r=self.child(exe,'-c',"import importlib.util; assert importlib.util.find_spec('yaml') is None")
   self.assertEqual(r.returncode,0,r.stderr)
 def test_production_dispatch_runs_actual_tests_in_prepared_env(self):
  args=self.selected_command();self.assertEqual(args[0],str(self.tools))
  r=self.child(args[0],self.script,'CompatibleBuildTests')
  self.assertEqual(r.returncode,0,r.stdout+r.stderr);self.assertIn('Ran 6 tests',r.stderr);self.assertIn('\nOK\n',r.stderr)
 def test_missing_dependency_has_no_host_fallback(self):
  args=self.selected_command(tools=self.empty);self.assertEqual(args[0],str(self.empty))
  r=self.child(args[0],self.script,'CompatibleBuildTests')
  self.assertEqual(r.returncode,1);self.assertIn("No module named 'yaml'",r.stderr)
 def test_driver_run_propagates_real_child_failure(self):
  with self.assertRaises(subprocess.CalledProcessError):
   d.run(self.empty,'-c','raise SystemExit(7)',env=self.env)
 def test_stdlib_neighbours_import_without_yaml_or_pillow(self):
  scripts=str(self.script.parent)
  code="import sys; sys.path.insert(0,sys.argv[1]); import cm406_driver,cm406_tools,cm406_test_base,cm406_private_delivery,test_cm406_private_delivery,test_cm406_pat_compat_20261205,verify_gecko_build_inputs_20261205,test_gecko_build_inputs_20261205,test_gecko_cache_boundary_20261205,gecko_compat_ipa_profile,test_gecko_compat_20261204,test_gecko_prompts_20261204; import importlib.util; assert importlib.util.find_spec('yaml') is None; assert importlib.util.find_spec('PIL') is None"
  r=self.child(self.host,'-c',code,scripts)
  self.assertEqual(r.returncode,0,r.stderr)

if __name__=='__main__':unittest.main(verbosity=2)
