"""No network: verify build-only preparation and publication refusal before host init."""
from pathlib import Path
import json,os,tempfile,subprocess,sys,unittest
import app_release_validation as gate
R=Path(__file__).resolve().parents[1]
class Tests(unittest.TestCase):
 def test_local_prepare_and_invalid_markers(self):
  with tempfile.TemporaryDirectory(prefix='build-only-') as d:
   root=Path(d);(root/'scripts').mkdir();env=root/'env'
   c={'build':433,'version':'1.16','notes':'candidate'}
   marker={'schema':1,'mode':'build-verify-only','build':433,'publication_allowed':False,'reason':'test'}
   (root/'scripts/app-release.json').write_text(json.dumps(c))
   f=root/'scripts/app-release-validation-only.json';f.write_text(json.dumps(marker))
   values=gate.prepare(root,env)
   self.assertEqual(values['APP_MODE'],'build');self.assertEqual(values['APP_PUBLISH_ALLOWED'],'0')
   self.assertIn('APP_BUILD=433\n',env.read_text())
   for key,value in [('publication_allowed',True),('build',432),('mode','publish')]:
    bad=dict(marker);bad[key]=value;f.write_text(json.dumps(bad));before=env.read_bytes()
    with self.assertRaises(RuntimeError):gate.prepare(root,env)
    self.assertEqual(env.read_bytes(),before)
 def test_439_current_candidate_and_signed_app_identity(self):
  import verify_compat429 as compat
  c=json.loads((R/'scripts/app-release.json').read_text())
  marker=json.loads((R/'scripts/app-release-validation-only.json').read_text())
  self.assertIs(type(c['build']),int);self.assertEqual(c['build'],439)
  self.assertEqual(marker['build'],439);self.assertIs(marker['publication_allowed'],False)
  with tempfile.TemporaryDirectory(prefix='build439-only-') as d:
   target=Path(d)/'env';values=gate.prepare(R,target)
   self.assertEqual(values,{'APP_MODE':'build','APP_BUILD':'439','APP_IPA':'Minis-1.16-build439-iOS15.5.ipa','APP_PUBLISH_ALLOWED':'0'})
  valid={'CFBundleIdentifier':'com.openminis.app','MinisBuildNumber':439}
  compat.check_app_identity(valid)
  compat.check_app_identity(dict(valid,MinisBuildNumber='439'))
  for value in [432,433,434,435,436,437,438,'438',440,True,439.0,'0439','439.0',None]:
   with self.subTest(build=value),self.assertRaises(ValueError):
    compat.check_app_identity(dict(valid,MinisBuildNumber=value))
  with self.assertRaises(ValueError):compat.check_app_identity(dict(valid,CFBundleIdentifier='different.app'))
 def test_terminal_source_requires_both_438_delta_and_old_pins(self):
  import verify_compat429 as compat
  from unittest.mock import patch
  self.assertEqual(set(compat.PINS)-set(compat.REVIEWED_438), {'src/ios/Minis.entitlements'})
  self.assertEqual(len(compat.REVIEWED_438),4)
  for name in compat.PINS:
   raw=(R/name).read_bytes()
   with self.subTest(path=name):
    compat.check_source(name,raw)
    with self.assertRaises(ValueError):compat.check_source(name,raw+b' ')
    with patch.dict(compat.PINS,{name:'0'*64}),self.assertRaises(ValueError):
     compat.check_source(name,raw)
    if name in compat.REVIEWED_438:
     lines=raw.splitlines(keepends=True)
     for first,_,_ in compat.REVIEWED_438[name][1]:
      altered=lines.copy();altered[first-1]=b' '+altered[first-1]
      with self.assertRaises(ValueError):compat.check_source(name,b''.join(altered))
 def test_publisher_and_resume_cannot_run_on_candidate(self):
  for action in ['prepare','publish','resume']:
   e={k:v for k,v in os.environ.items() if not k.startswith(('GITHUB','GH_TOKEN'))}
   p=subprocess.run([sys.executable,str(R/'scripts/app_release.py'),action],env=e,capture_output=True,text=True,timeout=15)
   self.assertEqual(p.returncode,1);self.assertIn('BUILD_VALIDATION_ONLY',p.stdout)
 def test_workflow_keeps_every_gate_and_has_no_publish_permission(self):
  from single_repo_legacy_projection import historical_text
  s=historical_text(R/'.github/workflows/openminis-app.yml')
  for token in ['contents: read','app_release_validation.py',"env.APP_PUBLISH_ALLOWED == '1'",'app_release.py prepare','app_release.py resume','app_release.py publish','steps.source_gate.outcome','codesign --verify --deep --strict','scripts/ci_verify_lyrics_ipa.py']:
   self.assertIn(token,s)
  src=(R/'scripts/app_release.py').read_text();main=src.split('def main():',1)[1]
  self.assertLess(main.index('policy.authorize(a.action)'),main.index('host = GitHub()'))
if __name__=='__main__':unittest.main(verbosity=2)
