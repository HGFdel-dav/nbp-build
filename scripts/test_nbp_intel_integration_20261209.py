"""Offline actual Intel integration boundaries; no executable download/build."""
import ast,contextlib,copy,io,json,os,socket,tempfile,unittest
from pathlib import Path
from unittest.mock import patch
import cm406_tools as tools
import cm406_driver as driver
import nbp_private_evidence as evidence
import test_nbp_private_evidence as fixture
import prepare_gecko_engine as engine

IMAGE={'os_version':'15.7.9','os_build':'24G830','image_version':'20260824.0482.1','xcode_version':'26.0.1','xcode_build':'17A400','developer_dir':'/Applications/Xcode_26.0.1.app/Contents/Developer'}
GO='65773dab2f8cc4cd23d93ba6d0a805de150ca0b78378879292be0b903b8cdd08'
class IntegratedIntel(unittest.TestCase):
 def setUp(self):
  for n in ('create_connection','getaddrinfo'):
   p=patch.object(socket,n,side_effect=AssertionError('offline only'));p.start();self.addCleanup(p.stop)
 def test_exact_go_version_arch_hash_and_phone_source_retained(self):
  self.assertEqual(tools.GO_VERSION,'go1.26.1');self.assertEqual(tools.GO_SHA,GO)
  text=Path(tools.__file__).read_text();self.assertNotIn('darwin-arm64',text);self.assertNotIn('darwin/arm64',text)
  source=Path(__file__).resolve().parents[1]
  self.assertIn('GOARCH=arm64',(source/'deps/build_rclone_ios.sh').read_text())
  self.assertIn("'target':'aarch64-apple-ios'",Path(engine.__file__).read_text())
 def test_go_native_hit_and_authenticated_intel_archive_hit(self):
  with tempfile.TemporaryDirectory() as td:
   root=Path(td);work=root/'work';work.mkdir();cache=root/'cache';archive=cache/'go-archive/go1.26.1-darwin-amd64.tar.gz';archive.parent.mkdir(parents=True);archive.write_bytes(b'fake authenticated archive')
   for host in ('go version go1.26.1 darwin/amd64','go version go1.26.1 darwin/arm64'):
    def version(args,**kw):return host if str(args[0])=='/native/go' else 'go version go1.26.1 darwin/amd64'
    with patch.object(tools.shutil,'which',return_value='/native/go'),patch.object(tools.subprocess,'check_output',side_effect=version),patch.object(tools.subprocess,'run') as run,patch.object(tools.urllib.request,'urlopen',side_effect=AssertionError('cache must avoid network')),patch.object(tools,'hashfile',return_value=bytes.fromhex(GO)):
     value=tools.go_bin(cache,work,{'PATH':'/usr/bin:/bin'})
     if host.endswith('amd64'):self.assertEqual(value,'/native');run.assert_not_called()
     else:self.assertEqual(value,str(work/'go/bin'));self.assertEqual(run.call_args.args[0],['/usr/bin/tar','-xzf',str(archive),'-C',str(work)])
 def test_wrong_go_download_hash_refuses_before_unpack(self):
  with tempfile.TemporaryDirectory() as td:
   root=Path(td);work=root/'work';work.mkdir();seen=[]
   def fetch(url,timeout):seen.append((url,timeout));return io.BytesIO(b'wrong archive')
   with patch.object(tools.shutil,'which',return_value=None),patch.object(tools.urllib.request,'urlopen',side_effect=fetch),patch.object(tools.subprocess,'run') as unpack:
    with self.assertRaisesRegex(ValueError,'Go archive hash mismatch'):tools.go_bin(root/'cache',work,{'PATH':'/usr/bin:/bin'})
   self.assertEqual(seen,[('https://go.dev/dl/go1.26.1.darwin-amd64.tar.gz',65)]);unpack.assert_not_called()
   self.assertEqual(list((root/'cache/go-archive').iterdir()),[])
 def test_engine_host_gate_is_intel_only_and_keeps_sdk_grant(self):
  for machine,approved,passed in [('x86_64','1',True),('arm64','1',False),('x86_64','0',False)]:
   with patch.object(engine.sys,'argv',['prepare','--build']),patch.object(engine.platform,'system',return_value='Darwin'),patch.object(engine.platform,'machine',return_value=machine),patch.dict(os.environ,{'CI':'true','MINIS_GECKO_CI_BUILD_APPROVED':approved},clear=True):
    with self.assertRaisesRegex(AssertionError if passed else SystemExit,'explicit SDK/work required' if passed else 'REFUSED'):engine.main()
 def test_existing_codemagic_m2_cannot_silently_run_new_intel_candidate(self):
  # Archived406/395 routes remain untouched; this candidate is GitHub Intel-only.
  with patch.object(driver.platform,'system',return_value='Darwin'),patch.object(driver.platform,'machine',return_value='arm64'),patch.object(driver.base,'git',side_effect=AssertionError('no source/network operation')):
   with self.assertRaisesRegex(ValueError,'only hosted Intel'):driver.main()
 def test_private_evidence_accepts_only_matching_intel_image(self):
  case=fixture.EvidenceTests('test_normal_exact_private_result_and_no_public_references')
  case.setUp();self.addCleanup(case.doCleanups)
  self.assertEqual(case.cfg['image'],IMAGE)
  good,_=evidence.context(str(case.context));self.assertEqual(good['image'],IMAGE)
  for changes in ({'os_version':'15.8.2'},{'os_build':'24H232'},{'image_version':'20261130.0572.1'},{'xcode_version':'26.0'},{'developer_dir':'/Applications/Xcode.app/Contents/Developer'}):
   case.cfg['image']={**IMAGE,**changes};case.save()
   with self.assertRaises(evidence.Refused):evidence.context(str(case.context))
if __name__=='__main__':unittest.main(verbosity=2)
