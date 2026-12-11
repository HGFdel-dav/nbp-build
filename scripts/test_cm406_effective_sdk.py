from pathlib import Path
import unittest,tempfile,plistlib
from unittest import mock
from cm406_effective_sdk import commands,verify,verify_main_build,stock_overrides
class Test(unittest.TestCase):
 def test_effective_settings(self):
  with tempfile.TemporaryDirectory() as d:
   base=dict(SDKROOT=d,SDK_NAME='iphoneos26.0',SDK_VERSION='26.0',PLATFORM_NAME='iphoneos',CONFIGURATION='Release',IPHONEOS_DEPLOYMENT_TARGET='15.5'); row=lambda kw:{'target':'Minis','buildSettings':kw}; verify([row(base)],d)
   for k,v in [('SDKROOT','/'),('SDK_VERSION','15.5'),('SDK_VERSION','26.2'),('SDK_NAME','iphoneos15.5'),('IPHONEOS_DEPLOYMENT_TARGET','16.0'),('PLATFORM_NAME','iphonesimulator'),('CONFIGURATION','Debug')]:
    with self.subTest(k=k),self.assertRaises(ValueError):verify([row({**base,k:v})],d)
   for rows in [[],[row(base)]*2,[{'target':'NotMinis','buildSettings':base}]]:
    with self.assertRaises(ValueError):verify(rows,d)
 def test_formal_recipe(self):
  import textwrap
  w=Path('.github/workflows/openminis-app.yml').read_text();body=textwrap.dedent(w.split('name: Build fixed v64 repair source',1)[1].split('run: |\n',1)[1].split('      - name:',1)[0]);a,b=commands(body);self.assertEqual(a.split(' -showBuildSettings')[0],b.split(' build 2>&1')[0]);self.assertIn('SDKROOT="$APP_IOS_SDK"',a);self.assertIn('SDKROOT="$APP_IOS_SDK"',b);self.assertIn('generic/platform=iOS',a)
  with self.assertRaises(ValueError):commands(body.replace('build-v64r.log','unreviewed.log'))
 def test_main_binary_policy(self):
  good=dict(platform=2,minOS='15.5.0',SDK='26.0.0');verify_main_build(good)
  for field,value in [('SDK','15.5.0'),('SDK','26.2.0'),('SDK',''),('minOS','16.0.0'),('minOS','15.6.0'),('platform',7)]:
   with self.subTest(field=field,value=value),self.assertRaises(ValueError):verify_main_build({**good,field:value})
  for field in good:
   bad=dict(good);bad.pop(field)
   with self.assertRaises(ValueError):verify_main_build(bad)
 def test_stock_selection_uses_native_tools_and_keeps_regression_env(self):
  with tempfile.TemporaryDirectory() as d:
   dev=Path(d)/'Xcode.app/Contents/Developer';platform=dev/'Platforms/iPhoneOS.platform';sdk=platform/'Developer/SDKs/iPhoneOS26.0.sdk';sdk.mkdir(parents=True)
   meta=sdk/'SDKSettings.plist';meta.write_bytes(plistlib.dumps(dict(Version='26.0',CanonicalName='iphoneos26.0')))
   outputs={'-version':'Xcode 26.0.1\nBuild version 17A400','--show-sdk-path':str(sdk),'--show-sdk-platform-path':str(platform),'--show-sdk-version':'26.0'}
   env={'MINIS_IOS_SDK':'/fixed/iPhoneOS15.5.sdk','PATH':'/shim:/usr/bin'}
   def read(args,**kw):
    self.assertIn(args[0],('/usr/bin/xcrun','/usr/bin/xcodebuild'));self.assertEqual(kw['env'],env);return outputs[args[-1]]
   with mock.patch('cm406_effective_sdk.subprocess.check_output',side_effect=read):
    self.assertEqual(stock_overrides(env),{'DEVELOPER_DIR':str(dev),'MINIS_IOS_SDK':str(sdk)})
    self.assertEqual(env['MINIS_IOS_SDK'],'/fixed/iPhoneOS15.5.sdk')
    for key,value in [('-version','Xcode 26.3\nBuild version other'),('--show-sdk-version','15.5'),('--show-sdk-version','26.2'),('--show-sdk-path','relative/sdk')]:
     before=outputs[key];outputs[key]=value
     with self.subTest(key=key,value=value),self.assertRaises(ValueError):stock_overrides(env)
     outputs[key]=before
    meta.write_bytes(plistlib.dumps(dict(Version='15.5',CanonicalName='iphoneos15.5')))
    with self.assertRaises(ValueError):stock_overrides(env)
 def test_final_ipa_guard_remains_called(self):
  s=Path('scripts/ci_verify_lyrics_ipa.py').read_text();self.assertIn("if relative==info['CFBundleExecutable']:verify_main_build(b)",s)
  self.assertIn("codesign','--verify','--deep','--strict'",s);self.assertIn('tampered code page survived',s);self.assertIn("minimum<=(15,5,0)",s)
if __name__=='__main__':unittest.main()
