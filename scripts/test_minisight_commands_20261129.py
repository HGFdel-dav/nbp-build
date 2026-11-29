"""Real production C, Foundation parsers on Apple; no requests/openURL/MR.
--require-native fails on a host without Foundation execution, never skips to green.
"""
from pathlib import Path
import argparse,platform,shutil,subprocess,tempfile,unittest
ROOT=Path(__file__).resolve().parents[1]
CORE=ROOT/'src/ios/MiniSightCore' if (ROOT/'src/ios/MiniSightCore').is_dir() else ROOT
FIX=ROOT/'scripts/fixtures/minisight_commands_20261129'
REQUIRE_NATIVE=False
class CommandPortableTests(unittest.TestCase):
 def test_actual_production_c_core_voice_and_qq(self):
  cc=shutil.which('cc');self.assertIsNotNone(cc)
  with tempfile.TemporaryDirectory(prefix='minisight-commands-') as t:
   for name in ['song_core','voice_policy','qq','sample_policy']:
    out=Path(t)/name
    p=subprocess.run([cc,'-std=c11','-Wall','-Wextra','-Werror','-pedantic','-I'+str(CORE),'-I'+str(FIX),str(FIX/(name+'.c')),'-lm','-o',str(out)],capture_output=True,text=True,timeout=90)
    self.assertEqual(p.returncode,0,p.stderr)
    r=subprocess.run([str(out)],capture_output=True,text=True,timeout=30)
    self.assertEqual(r.returncode,0,r.stderr);self.assertIn('PASS',r.stdout);print(r.stdout.strip(),flush=True)
 def test_actual_panel_voice_and_two_adapters(self):
  s=(CORE/'MiniSightChatPanel.m').read_text();a=(CORE/'MSPetSongAction.h').read_text();r=(CORE/'MSPetSongResolver.h').read_text()
  for v in ['MSLaunchName(submitted)','MSPetSongIntent(submitted)','MSPetVoiceCommandMayDispatch(',
   'panel.voiceGeneration != voiceGeneration','panel.lifecycleGeneration != lifecycleGeneration',
   'panel.requestGeneration != requestGeneration','[panel sendTapped]','[self.songAction cancel:YES]']:
   self.assertIn(v,s)
  for v in ['com.tencent.QQMusic','com.netease.cloudmusic','MSPSReadReceipt(bundle,','MSPQQBuildSongURL(MSPQQSongMID','![provider isEqual:self.provider]']:
   self.assertIn(v,a)
  for v in ['c.HTTPCookieStorage=nil;c.HTTPShouldSetCookies=NO','session==self.session && task==self.task','self.buffer.length+data.length>262144']:
   self.assertIn(v,r)
class CommandNativeTests(unittest.TestCase):
 def test_actual_foundation_parser_and_intent(self):
  if platform.system()!='Darwin' or not shutil.which('xcrun'):
   if REQUIRE_NATIVE:self.fail('Foundation command parser runtime NOTRUN')
   self.skipTest('Foundation command parser runtime NOTRUN; C tests are not native parser execution')
  cc=subprocess.check_output(['xcrun','--find','clang'],text=True).strip()
  sdk=subprocess.check_output(['xcrun','--sdk','macosx','--show-sdk-path'],text=True).strip()
  with tempfile.TemporaryDirectory(prefix='minisight-native-commands-') as t:
   for name in ['parser','intent','relay','scoped_receipt']:
    out=Path(t)/name
    src=FIX/(name+'.m')
    if name=='relay':
     code=(CORE/'MSPetSongSampleRelay.h').read_text()
     server='static inline BOOL MSPSSampleFlag'+code.split('static inline BOOL MSPSSampleFlag',1)[1].split('static inline void MSPSRelayPoll',1)[0]+'static NSString *MSPSRelayOwner;'+code.split('static NSString *MSPSRelayOwner;',1)[1]
     src=Path(t)/'relay.m'
     src.write_text((FIX/'relay.m').read_text().replace('// PRODUCTION_RELAY_BODY','static void MSPSSampleLog(NSInteger c){(void)c;}\n'+server))
    p=subprocess.run([cc,'-fobjc-arc','-fblocks','-isysroot',sdk,'-I'+str(CORE),str(src),'-framework','Foundation','-o',str(out)],capture_output=True,text=True,timeout=120)
    self.assertEqual(p.returncode,0,p.stderr)
    r=subprocess.run([str(out)],capture_output=True,text=True,timeout=30);self.assertEqual(r.returncode,0,r.stderr)
if __name__=='__main__':
 p=argparse.ArgumentParser();p.add_argument('--require-native',action='store_true');o,rest=p.parse_known_args();REQUIRE_NATIVE=o.require_native
 unittest.main(argv=[__file__]+rest,verbosity=2)
