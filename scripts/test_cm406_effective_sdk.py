from pathlib import Path
import unittest,tempfile
from cm406_effective_sdk import commands,verify
class Test(unittest.TestCase):
 def test_effective_settings(self):
  with tempfile.TemporaryDirectory() as d:
   base=dict(SDKROOT=d,SDK_NAME='iphoneos15.5',SDK_VERSION='15.5',PLATFORM_NAME='iphoneos',CONFIGURATION='Release',IPHONEOS_DEPLOYMENT_TARGET='15.5'); row=lambda kw:{'target':'Minis','buildSettings':kw}; verify([row(base)],d)
   for k,v in [('SDKROOT','/'),('SDK_VERSION','26.0'),('SDK_NAME','iphoneos26.0'),('IPHONEOS_DEPLOYMENT_TARGET','16.0'),('PLATFORM_NAME','iphonesimulator'),('CONFIGURATION','Debug')]:
    with self.subTest(k=k),self.assertRaises(ValueError):verify([row({**base,k:v})],d)
   for rows in [[],[row(base)]*2,[{'target':'NotMinis','buildSettings':base}]]:
    with self.assertRaises(ValueError):verify(rows,d)
 def test_formal_recipe(self):
  import textwrap
  w=Path('.github/workflows/openminis-app.yml').read_text();body=textwrap.dedent(w.split('name: Build fixed v64 repair source',1)[1].split('run: |\n',1)[1].split('      - name:',1)[0]);a,b=commands(body);self.assertEqual(a.split(' -showBuildSettings')[0],b.split(' build 2>&1')[0]);self.assertIn('SDKROOT="$MINIS_IOS_SDK"',a);self.assertIn('generic/platform=iOS',a)
  with self.assertRaises(ValueError):commands(body.replace('build-v64r.log','unreviewed.log'))
if __name__=='__main__':unittest.main()
