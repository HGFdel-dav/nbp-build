"""Portable policy and real Foundation reader fixture; no device APIs are loaded."""
from pathlib import Path
import platform,shutil,subprocess,tempfile,unittest
ROOT=Path(__file__).resolve().parents[1]
CORE=ROOT/'src/ios/MiniSightCore' if (ROOT/'src/ios/MiniSightCore').is_dir() else ROOT
FIX=ROOT/'scripts/fixtures/minisight_music_scoped_20261129'
REQUIRE_NATIVE=False
class ScopedReaderPortableTests(unittest.TestCase):
 def test_production_reader_has_one_linked_implementation(self):
  implementation=(CORE/'MSMusicScopedReader.m').read_text()
  self.assertEqual(implementation.count('#define MSMUSIC_SCOPED_READER_IMPLEMENTATION'),1)
  self.assertNotIn('#define MSMUSIC_SCOPED_READER_IMPLEMENTATION',(CORE/'MiniSightMusicMonitor.m').read_text())
  if (ROOT/'src/ios').is_dir():
   pbx=(ROOT/'src/ios/Minis.xcodeproj/project.pbxproj').read_text()
   for a in ['/* MSMusicScopedReader.m in Sources */ = {isa = PBXBuildFile;', 'path = MSMusicScopedReader.m;', '/* MSMusicScopedReader.m */,','/* MSMusicScopedReader.m in Sources */,']:self.assertEqual(pbx.count(a),1)
  else:
   line=next(x for x in (ROOT/'Makefile').read_text().splitlines() if x.startswith('MiniSight_FILES = '))
   self.assertEqual(line.split().count('MSMusicScopedReader.m'),1)
 def test_capture_health_decode_without_feature_refresh(self):
  with tempfile.TemporaryDirectory(prefix='capture-health-') as d:
   exe=Path(d)/'health'
   r=subprocess.run(['cc','-std=c11','-Wall','-Wextra','-Werror','-pedantic','-Wno-misleading-indentation','-I'+str(CORE),str(FIX/'capture_health.c'),'-lm','-o',str(exe)],capture_output=True,text=True,timeout=90)
   self.assertEqual(r.returncode,0,r.stdout+r.stderr)
   r=subprocess.run([str(exe)],capture_output=True,text=True,timeout=15)
   self.assertEqual(r.returncode,0,r.stdout+r.stderr);self.assertIn('HEALTH_WIRE_PASS',r.stdout);print(r.stdout)
  s=(CORE/'MiniSightRhythmClient.m').read_text()
  health=s.split('MSRhythmCaptureHealth health={0};',1)[1].split('MSRhythmEnvelope envelope=',1)[0]
  for forbidden in ['_updateHandler','MSRhythmReceive(', '_lastUpdate=', '_received=', 'MSRhythmReceiveResetState']:self.assertNotIn(forbidden,health)
  for required in ['now <= _captureHealthUntil','_captureHealthUntil=0','@"input_ready":@NO','continue;']:self.assertIn(required,health)
  self.assertIn('_captureHealthAt = now + 30.',s)
 def test_actual_production_gate_and_count(self):
  with tempfile.TemporaryDirectory(prefix='scoped-gate-') as d:
   exe=Path(d)/'policy'
   r=subprocess.run(['cc','-std=c11','-Wall','-Wextra','-Werror','-pedantic','-I'+str(CORE),str(FIX/'test_policy.c'),'-o',str(exe)],capture_output=True,text=True,timeout=90)
   self.assertEqual(r.returncode,0,r.stdout+r.stderr)
   r=subprocess.run([str(exe)],capture_output=True,text=True,timeout=15)
   self.assertEqual(r.returncode,0,r.stdout+r.stderr);self.assertIn('HOST_C_POLICY_PASS',r.stdout);print(r.stdout)
 def test_eligibility_is_current_and_cleared_before_completion(self):
  s=(CORE/'MSMusicScopedReader.h').read_text()
  self.assertIn('@property(nonatomic, copy) BOOL (^eligibilityHandler)(void);',s)
  finish=s.split('- (void)finish:',1)[1].split('- (void)cancel',1)[0]
  self.assertLess(finish.index('_eligibilityHandler = nil'),finish.index('if (done) done('))
  accept=s.split('- (BOOL)accept:',1)[1].split('- (BOOL)ready',1)[0]
  self.assertLess(accept.index('_physical = NO'),accept.index('return [self ready]'))
  ready=s.split('- (BOOL)ready {',1)[1].split('- (BOOL)identity:',1)[0]
  for token in ['BOOL (^eligible)(void) = _eligibilityHandler','eligible()', 'generation != _gen', '[self finish:@"cancelled" last:nil]']:
   self.assertIn(token,ready)
  fixture=(FIX/'FakeScopedReader.m').read_text()
  for token in ['CheckStartEligibility()', 'CheckEligibility(kind)', 'eligible = NO', 'false lease prevents next native call', 'weakOwner == nil']:
   self.assertIn(token,fixture)
 def test_scoped_sample_uses_existing_admission_not_global(self):
  s=(CORE/'MiniSightMusicMonitor.m').read_text()
  body=s.split('- (void)pollScopedAt:',1)[1].split('- (void)pollAt:',1)[0]
  for a in ['_scopedReader.busy','[_scopedReader start:', 'request != self->_readGeneration', 'state != 1', 'pid <= 0', 'MSMusicTrackIdentityCompatible(first, last, player)', 'MSMusicResolvedInfo(first, last, player)', '[self applyInfo:resolved playing:1 player:player]']:
   self.assertIn(a,body)
  for a in ['MSMusicPID(', 'MSMusicInfo(', 'MSMusicIsPlaying(', 'MSMusicResolvePlayer(', 'MSMusicPIDPlayer(']:self.assertNotIn(a,body)
  self.assertIn('if (_scopedReader) { [self pollScopedAt:now]; return; }',s)
  self.assertIn('if (!self->_scopedReader && !MSMusicPID',s)
  for name in ['MRMediaRemoteGetNowPlayingClients','MRMediaRemoteGetLocalOrigin','MRNowPlayingClientGetBundleIdentifier','MRNowPlayingClientGetProcessIdentifier','MRNowPlayingPlayerPathCreate','MRMediaRemoteGetNowPlayingInfoForPlayer','MRMediaRemoteGetPlaybackStateForPlayer']:
   self.assertIn('MSMusicSymbol(MSMusicHandle, "'+name+'", YES)',s)
class ScopedReaderNativeTests(unittest.TestCase):
 def test_real_reader_callback_lifetime(self):
  if platform.system()!='Darwin' or not shutil.which('xcrun'):
   if REQUIRE_NATIVE:self.fail('Foundation scoped reader runtime NOTRUN; host policy is not Objective-C lifecycle proof')
   self.skipTest('Foundation scoped reader runtime NOTRUN')
  clang=subprocess.check_output(['xcrun','--find','clang'],text=True).strip()
  sdk=subprocess.check_output(['xcrun','--sdk','macosx','--show-sdk-path'],text=True).strip()
  with tempfile.TemporaryDirectory(prefix='scoped-native-') as d:
   exe=Path(d)/'reader'
   r=subprocess.run([clang,'-isysroot',sdk,'-fobjc-arc','-fblocks','-Wall','-Wextra','-Werror','-Wno-deprecated-declarations','-I'+str(CORE),str(FIX/'FakeScopedReader.m'),'-framework','Foundation','-o',str(exe)],capture_output=True,text=True,timeout=90)
   self.assertEqual(r.returncode,0,r.stdout+r.stderr)
   r=subprocess.run([str(exe)],capture_output=True,text=True,timeout=120)
   self.assertEqual(r.returncode,0,r.stdout+r.stderr);self.assertIn('FOUNDATION_READER_PASS',r.stdout);print(r.stdout)
if __name__=='__main__':unittest.main(verbosity=2)
