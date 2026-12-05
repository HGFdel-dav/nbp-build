"""Offline real subprocess/fake compiler and synthetic crash tests; NOT Apple NSXPC.
No network, account, debugger, iOS build or real host diagnostic directories are accessed.
"""
from pathlib import Path
import contextlib,datetime,io,json,os,re,resource,signal,subprocess,sys,tempfile,time,unittest
from unittest import mock
ROOT=Path(__file__).resolve().parents[1];sys.path.insert(0,str(ROOT/'Tools'))
import native_test_driver as d
import native_test_diagnostics as g
resource.setrlimit(resource.RLIMIT_CORE,(0,0))
class Traces(unittest.TestCase):
 def test_all_original36_labels_and_case_order_match_source(self):
  self.assertEqual(list(d.CASES),['native_foundation','binding_order_native','transport_native'])
  self.assertEqual([len(x) for x in d.CASES.values()],[9,9,18])
  for program,labels in d.CASES.items():
   text=(ROOT/'Tests'/(program+'.m')).read_text()
   self.assertEqual(re.findall(r'MGB_NATIVE_CASE\("([a-z_]+)",',text),list(labels))
   self.assertEqual(set(re.findall(r'"PASS ([a-z_]+)"',text)),set(labels))
   self.assertEqual(text.count('MGBNativeBegin();'),1);self.assertEqual(text.count('MGBNativeEnd();'),1)
   self.assertIn('}MGBNativeEnd();return 0;',text)
 def test_exact_trace_only_after_outer_pool_and_end(self):
  lines=d.expected_trace('native_foundation',123)
  self.assertTrue(d.validate_trace('native_foundation',123,lines))
  for bad in (lines[:-1],lines[:-2],lines+lines[-1:],lines[1:],lines[::-1],lines+['MGB_NATIVE_INVALID_TRACE']):self.assertFalse(d.validate_trace('native_foundation',123,bad))
  self.assertFalse(d.validate_trace('native_foundation',124,lines))
 def test_unknown_trace_not_allowed_even_with_all_passes(self):
  self.assertEqual(d.clean_line(b'PASS injected_secret','native_foundation',12),'MGB_NATIVE_INVALID_TRACE')
  self.assertEqual(d.clean_line(b'MGB_NATIVE_PROGRAM_BEGIN native_foundation 999','native_foundation',12),'MGB_NATIVE_INVALID_TRACE')
 def test_only_fixed_labels_bypass_scrubber(self):
  fixed=b'PASS wrong_nonce_denied';self.assertEqual(d.clean_line(fixed,'native_foundation',12),fixed.decode())
  for text in ('token=fake-only','https://invalid.example/fake','cookie: fake','nonce=value','ticket=value','AA'*60,'private-key=fake'):
   self.assertEqual(g.scrub_line(text),'<withheld-diagnostic-line>')
  self.assertNotIn('/Users/',g.scrub_line('/Users/builder/file.m:12 error: fixture'))
  self.assertNotIn('0x12345678',g.scrub_line('at 0x12345678'))
 def test_bridge_initialization_guard_and_completion_remain(self):
  text=(ROOT/'Tests/transport_native.m').read_text();bridge=text.split('@implementation TBridge\n',1)[1].split('@end',1)[0]
  self.assertEqual(bridge.count('_prepared=dispatch_semaphore_create(0);'),1)
  self.assertIn('MGBNativeRequire(_prepared!=NULL,"bridge_prepared_allocation");',bridge)
  body=bridge.split('- (void)mgbPrepareTransport:',1)[1].split('- (void)mgbConfirmTransport:',1)[0]
  self.assertLess(body.index('prepared=self.prepared'),body.index('MGBNativeRequire(prepared!=NULL'))
  self.assertLess(body.index('MGBNativeRequire(prepared!=NULL'),body.index('[self.host mgbPrepareTransport'))
  self.assertIn('dispatch_semaphore_signal(prepared);',body);self.assertNotIn('signal(self.prepared)',body)
  self.assertNotIn('self.',body.split('dispatch_semaphore_signal(prepared);',1)[1])
  self.assertEqual(text.count('_delegate.bridge.prepared=dispatch_semaphore_create'),0)
  self.assertIn('TWait(done);TWait(prepared);',text)
  self.assertIn('assert(!ticket && s==MGBWrongIdentity)',text)
 def test_compile_flags_original_plus_debug_only(self):
  self.assertEqual(d.FLAGS,('-fobjc-arc','-fblocks','-Wall','-Wextra','-Werror','-O1','-g'))
  args=d.command_for(ROOT,Path('/tmp/example'),'native_foundation','xcrun')
  self.assertEqual(args[:3],['xcrun','--sdk','macosx']);self.assertNotIn('lldb',args);self.assertNotIn('-fsanitize=address',args)
 def test_cli_cannot_be_enabled_on_linux_or_with_args(self):
  with mock.patch.object(d.platform,'system',return_value='Linux'),mock.patch.object(sys,'argv',['test']),mock.patch.object(d,'run_suite',side_effect=AssertionError('must not run')),contextlib.redirect_stdout(io.StringIO()):self.assertEqual(d.main(),2)
  with mock.patch.object(sys,'argv',['test','--skip']),contextlib.redirect_stdout(io.StringIO()):self.assertEqual(d.main(),2)

 def test_skips_and_failure_text_cannot_hide_behind_redaction(self):
  for text in (b'SKIP secret',b'FAIL token',b'NOT_RUN no compiler',b'Assertion failed: ticket'):
   redacted=d.clean_line(text,'native_foundation',123)
   self.assertEqual(redacted,'MGB_NATIVE_INVALID_TRACE');self.assertFalse(d.validate_trace('native_foundation',123,d.expected_trace('native_foundation',123)+[redacted]))
 def test_metadata_path_never_exposed_and_identity_exact(self):
  binary=Path('/private/var/folders/'+'x'*60+'/native_foundation');uuid='11111111-2222-3333-4444-555555555555'
  good=('UUID: '+uuid+' (arm64) '+str(binary)).encode()
  self.assertEqual(d.clean_metadata(good,binary),'UUID: '+uuid+' (arm64)')
  self.assertEqual(d.clean_metadata(good,Path('/wrong')),'MGB_NATIVE_METADATA_INVALID')
  self.assertEqual(d.clean_metadata(b'uuid=token=hidden',binary),'MGB_NATIVE_METADATA_INVALID')

class Reports(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory(prefix='native-report-test-');self.addCleanup(self.tmp.cleanup);self.root=Path(self.tmp.name);self.program='transport_native';self.pid=543;self.start=1700000000.0;self.end=self.start+1;self.binary=self.root/self.program;self.uuid='11111111-2222-3333-4444-555555555555'
 def date(self,value):return datetime.datetime.fromtimestamp(value,datetime.timezone.utc).isoformat()
 def payload(self):
  return dict(procName=self.program,pid=self.pid,procPath=str(self.binary),procLaunch=self.date(self.start),captureTime=self.date(self.end),exception={'type':'EXC_BAD_ACCESS','signal':'SIGSEGV'},faultingThread=0,threads=[{'frames':[{'imageIndex':0,'imageOffset':16,'symbol':'dispatch_semaphore_signal'},{'imageIndex':0,'imageOffset':32,'symbol':'-[TBridge prepare]'}]}],usedImages=[{'name':self.program,'path':str(self.binary),'uuid':self.uuid}])
 def parse(self,p,header=False):
  raw=(('{}\n' if header else '')+json.dumps(p)).encode()
  return g.match_ips(raw,self.program,self.pid,self.start,self.end,self.binary,self.uuid)
 def test_single_and_two_json_exact_identity(self):
  for header in (False,True):
   r=self.parse(self.payload(),header);self.assertTrue(r['frames_available']);self.assertEqual(r['signal'],'SIGSEGV');self.assertEqual(len(r['frames']),2)
 def test_wrong_name_pid_path_launch_capture_uuid_rejected(self):
  for key,value in [('procName','other'),('pid',544),('pid',True),('procPath','/other'),('procLaunch',self.date(self.start-20)),('captureTime',self.date(self.end+20))]:
   p=self.payload();p[key]=value;self.assertIsNone(self.parse(p))
  p=self.payload();p['usedImages'][0]['uuid']='f'*36;self.assertIsNone(self.parse(p))
 def test_missing_times_or_invalid_thread_do_not_guess(self):
  for key in ('procLaunch','captureTime'):
   p=self.payload();p.pop(key)
   with self.assertRaises(ValueError):self.parse(p)
  for bad in (True,-1,5,'0'):
   p=self.payload();p['faultingThread']=bad;self.assertIsNone(self.parse(p))
 def test_sensitive_symbols_and_raw_report_fields_never_saved(self):
  p=self.payload();p['threads'][0]['frames'][0]['symbol']='secret-fake-key';p['environment']={'TOKEN':'fake-body'};r=self.parse(p);text=json.dumps(r)
  for s in ('secret-fake-key','fake-body','environment',str(self.binary)):self.assertNotIn(s,text)
  self.assertEqual(r['frames'][0]['symbol'],'<withheld>')
 def test_duplicate_or_multiple_extra_json_rejected(self):
  for raw in (b'{"pid":1,"pid":2}',b'{}\n{}\n{}',b'null',b'[]',b'{"a":NaN}'):
   with self.assertRaises(ValueError):g.decode_ips(raw)
 def test_frames_cap_and_bad_index(self):
  p=self.payload();p['threads'][0]['frames']*=50;self.assertEqual(len(self.parse(p)['frames']),g.MAX_FRAMES)
  p=self.payload();p['threads'][0]['frames']=[{'imageIndex':99,'imageOffset':1}];self.assertFalse(self.parse(p)['frames_available'])
 def report_file(self,name=None):
  p=self.root/(name or self.program+'-one.ips');p.write_text(json.dumps(self.payload()));os.utime(p,(self.end,self.end));return p
 def test_only_same_program_files_considered(self):
  self.report_file('other-one.ips');(self.root/(self.program+'-link.ips')).symlink_to(self.report_file('unrelated.ips'))
  r=g.collect_crash([self.root],self.program,self.pid,self.start,self.end,self.binary,self.uuid,wait_seconds=0)
  self.assertEqual(r['status'],'crash_report_missing');self.assertEqual(r['rejected_reports'],0)
 def test_delayed_matching_report_once_without_rerun(self):
  calls=[]
  def wait(_):calls.append(1);self.report_file()
  r=g.collect_crash([self.root],self.program,self.pid,self.start,self.end,self.binary,self.uuid,wait_seconds=1,waiter=wait)
  self.assertEqual(r['status'],'matched');self.assertEqual(r['polls'],2);self.assertEqual(len(calls),1)
 def test_wrong_pid_report_never_reused(self):
  p=self.payload();p['pid']+=1;f=self.report_file();f.write_text(json.dumps(p));os.utime(f,(self.end,self.end))
  r=g.collect_crash([self.root],self.program,self.pid,self.start,self.end,self.binary,self.uuid,wait_seconds=0)
  self.assertEqual(r['status'],'crash_report_missing');self.assertEqual(r['rejected_reports'],1)
 def test_report_capacity_and_symlink_limits(self):
  f=self.report_file();f.write_bytes(b'x'*(g.MAX_REPORT+1));os.utime(f,(self.end,self.end))
  with self.assertRaises(ValueError):g.read_regular(f,g.MAX_REPORT)
  link=self.root/'link';link.symlink_to(f)
  with self.assertRaises(OSError):g.read_regular(link,g.MAX_REPORT)
  with mock.patch.object(g,'MAX_ENTRIES',0):
   paths,caps,limited=g.report_candidates([self.root],self.program,self.start);self.assertTrue(limited);self.assertEqual(paths,[])
 def test_legacy_exact_identity_required(self):
  text=f'Process: {self.program} [{self.pid}]\nPath: {self.binary}\nLaunch Time: {self.date(self.start)}\nDate/Time: {self.date(self.end)}\nCrashed Thread: 0\nException Type: EXC_BAD_ACCESS (SIGSEGV)\n\nThread 0 Crashed:\n0 libdispatch.dylib 0x12345678 dispatch_semaphore_signal + 16\n\n'
  r=g.match_legacy(text.encode(),self.program,self.pid,self.start,self.end,self.binary)
  self.assertTrue(r['frames_available']);self.assertNotIn('0x12345678',json.dumps(r))
  self.assertIsNone(g.match_legacy(text.encode(),self.program,self.pid+1,self.start,self.end,self.binary))
  with self.assertRaises(ValueError):g.match_legacy(text.replace('Launch Time:','Unknown:').encode(),self.program,self.pid,self.start,self.end,self.binary)
 def test_symbols_preserve_before_remove_with_limits(self):
  work=self.root/'work';work.mkdir();(work/self.program).write_bytes(b'not-a-real-binary');e=self.root/'evidence';e.mkdir()
  r=g.preserve_symbols(work,e,self.program);self.assertEqual(r['files'],1);self.assertEqual((e/'symbols'/self.program).read_bytes(),b'not-a-real-binary');self.assertEqual((e/'symbols'/self.program).stat().st_mode&0o777,0o600)
  e2=self.root/'evidence2';e2.mkdir()
  with self.assertRaises(ValueError):g.preserve_symbols(work,e2,self.program,limit=1)
 def test_symbol_symlink_rejected(self):
  work=self.root/'work';work.mkdir();(work/self.program).symlink_to(self.report_file());e=self.root/'evidence';e.mkdir()
  with self.assertRaises(ValueError):g.preserve_symbols(work,e,self.program)

 def test_symbol_directory_overflow_refused_without_unbounded_copy(self):
  work=self.root/'work';work.mkdir();symbols=work/(self.program+'.dSYM');symbols.mkdir()
  for i in range(129):(symbols/('file-'+str(i))).write_bytes(b'x')
  e=self.root/'evidence';e.mkdir()
  with self.assertRaises(ValueError):g.preserve_symbols(work,e,self.program)
  self.assertFalse((e/'symbols').exists())
 def test_old_report_and_timezone_missing_refused(self):
  p=self.report_file();os.utime(p,(self.start-100,self.start-100))
  result=g.collect_crash([self.root],self.program,self.pid,self.start,self.end,self.binary,self.uuid,wait_seconds=0)
  self.assertEqual(result['status'],'crash_report_missing');self.assertEqual(result['rejected_reports'],0)
  payload=self.payload();payload['procLaunch']='2023-11-14T22:13:20'
  with self.assertRaises(ValueError):self.parse(payload)
 def test_output_receipt_never_overwrites_or_follows_link(self):
  p=self.root/'receipt.json';g.write_json(p,{'fixed':1})
  with self.assertRaises(FileExistsError):g.write_json(p,{'fixed':2})
  self.assertEqual(json.loads(p.read_text()),{'fixed':1});self.assertEqual(p.stat().st_mode&0o777,0o600)
  target=self.root/'link';target.symlink_to(p)
  with self.assertRaises(OSError):g.write_json(target,{'fixed':3})
  with self.assertRaises(ValueError):g.write_json(self.root/'large.json',{'huge':'x'*(256*1024)})

class Processes(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory(prefix='native-child-test-');self.addCleanup(self.tmp.cleanup);self.root=Path(self.tmp.name);self.env={'PATH':os.defpath,'HOME':str(self.root),'PYTHONDONTWRITEBYTECODE':'1','PYTHONMALLOC':'malloc'};self.i=0
 def run_child(self,code,timeout=3,limit=g.MAX_LOG):
  self.i+=1;log=self.root/(str(self.i)+'.log')
  with contextlib.redirect_stdout(io.StringIO()):r,lines,cancel=d.process_once([sys.executable,'-B','-c',code],self.env,self.root,log,'native_foundation','run',timeout,limit)
  return r,lines,cancel,log
 def test_actual_success_and_nonzero_exit(self):
  r,lines,c,log=self.run_child('print("normal")');self.assertEqual(r['returncode'],0);self.assertEqual(lines,['normal']);self.assertIsNone(c)
  r,_,_,_=self.run_child('raise SystemExit(7)');self.assertEqual(r['returncode'],7);self.assertEqual(d.failure_code(r,None),7)
 def test_plain_exit139_is_distinct_from_os_signal(self):
  r,_,_,_=self.run_child('raise SystemExit(139)')
  self.assertEqual(r['returncode'],139);self.assertIsNone(r['signal']);self.assertEqual(d.failure_code(r,None),139)
 def test_actual_signal_is_not_plain_exit139(self):
  r,_,_,_=self.run_child('import os,signal; os.kill(os.getpid(),signal.SIGSEGV)')
  self.assertEqual(r['returncode'],-signal.SIGSEGV);self.assertEqual(r['signal'],signal.SIGSEGV);self.assertEqual(d.failure_code(r,None),139)
 def test_timeout_stops_and_reaps_one_process(self):
  r,_,_,_=self.run_child('import threading; threading.Event().wait(20)',timeout=.15)
  self.assertEqual(r['reason'],'timeout');self.assertEqual(r['launches'],1);self.assertEqual(d.failure_code(r,None),124)
  with self.assertRaises(ProcessLookupError):os.kill(r['pid'],0)
 def test_output_overflow_and_unbounded_line_fail_closed(self):
  r,_,_,_=self.run_child('print("x"*4000)',limit=100);self.assertEqual(r['reason'],'output_limit')
  r,_,_,_=self.run_child('print("x"*9000)');self.assertEqual(r['reason'],'line_limit')
 def test_sensitive_output_not_stored_or_echoed(self):
  r,lines,_,log=self.run_child('print("token=FAKE_DO_NOT_PRINT");print("/Users/test/private/file.m:3 error")')
  text=log.read_text();self.assertNotIn('FAKE_DO_NOT_PRINT',text);self.assertNotIn('/Users/',text);self.assertEqual(r['returncode'],0)
 def test_missing_executable_is_failure_no_replay(self):
  with contextlib.redirect_stdout(io.StringIO()):r,_,_=d.process_once([str(self.root/'absent')],self.env,self.root,self.root/'missing.log','native_foundation','run',1)
  self.assertNotEqual(r['reason'],'ok');self.assertEqual(r['launches'],0);self.assertEqual(d.failure_code(r,None),1)
 def test_cancel_during_running_child_records_and_reaps(self):
  # A distinct supervisor receives SIGTERM from its own child. No signal reaches test parent.
  script=self.root/'supervisor.py';result=self.root/'result.json'
  code="import os,signal,threading; os.kill(os.getppid(),signal.SIGTERM); threading.Event().wait(20)"
  script.write_text('import sys,signal,json\nfrom pathlib import Path\nsys.path.insert(0,'+repr(str(ROOT/'Tools'))+')\nimport native_test_driver as d\ndef stop(s,f):d._CANCEL_SIGNAL=s\nsignal.signal(signal.SIGTERM,stop)\nr,lines,c=d.process_once([sys.executable,"-B","-c",'+repr(code)+'],'+repr(self.env)+',Path('+repr(str(self.root))+'),Path('+repr(str(self.root/'cancel.log'))+'),"native_foundation","run",5)\nPath('+repr(str(result))+').write_text(json.dumps({"result":r,"cancel":bool(c),"exit":d.failure_code(r,c)}))\n')
  p=subprocess.run([sys.executable,'-B',script],env=self.env,capture_output=True,timeout=15)
  self.assertEqual(p.returncode,0,p.stderr);r=json.loads(result.read_text());self.assertTrue(r['cancel']);self.assertEqual(r['exit'],143);self.assertEqual(r['result']['reason'],'cancelled')
  with self.assertRaises(ProcessLookupError):os.kill(r['result']['pid'],0)

 def test_line_count_limit_and_cancel_before_launch(self):
  r,lines,_,_=self.run_child('print("x\\n"*10000)')
  self.assertEqual(r['reason'],'line_count_limit');self.assertLessEqual(len(lines),4096)
  with mock.patch.object(d,'_CANCEL_SIGNAL',signal.SIGINT):r,_,cancel,_=self.run_child('raise SystemExit(0)')
  self.assertEqual(r['launches'],0);self.assertEqual(d.failure_code(r,cancel),130)
 def test_binary_metadata_actual_bounded_child_and_nonzero_refusal(self):
  binary=self.root/'native_foundation';binary.write_bytes(b'placeholder')
  uuid='11111111-2222-3333-4444-555555555555';tool=self.root/'dwarf-tool'
  tool.write_text('#!'+sys.executable+'\nprint('+repr('UUID: '+uuid+' (arm64) '+str(binary))+')\n');tool.chmod(0o700)
  out=self.root/'meta1';out.mkdir()
  with contextlib.redirect_stdout(io.StringIO()):result=d.binary_uuid(binary,str(tool),self.env,out,'native_foundation')
  self.assertEqual(result,uuid);self.assertNotIn(str(self.root),(out/'native_foundation-uuid.log').read_text())
  tool.write_text('#!'+sys.executable+'\nraise SystemExit(3)\n');tool.chmod(0o700);out2=self.root/'meta2';out2.mkdir()
  with contextlib.redirect_stdout(io.StringIO()),self.assertRaises(ValueError):d.binary_uuid(binary,str(tool),self.env,out2,'native_foundation')
 def test_metadata_cancel_or_ambiguous_uuid_refused(self):
  binary=self.root/'native_foundation';binary.write_bytes(b'x');tool=self.root/'tool';uuid='11111111-2222-3333-4444-555555555555'
  tool.write_text('#!'+sys.executable+'\nprint('+repr(('UUID: '+uuid+' (arm64) '+str(binary)+'\n')*2)+',end="")\n');tool.chmod(0o700);out=self.root/'ambiguous';out.mkdir()
  with contextlib.redirect_stdout(io.StringIO()),self.assertRaises(ValueError):d.binary_uuid(binary,str(tool),self.env,out,'native_foundation')

class Suite(unittest.TestCase):
 def setUp(self):
  self.tmp=tempfile.TemporaryDirectory(prefix='native-suite-test-');self.addCleanup(self.tmp.cleanup);self.home=Path(self.tmp.name);self.root=self.home/'Transport';self.root.mkdir();(self.root/'Sources').mkdir();(self.root/'Tests').mkdir()
  for n in d.INPUTS:(self.root/n).write_text('offline fake compiler/test input, NOT production or Apple code')
  self.calls=self.home/'calls.txt';self.compiler=self.home/'fake-xcrun';self.work=self.home/'work';self.work.mkdir();self.evidence=self.home/'evidence';self.evidence.mkdir(mode=0o700)
  self.env={'PATH':os.defpath,'HOME':str(self.home),'PYTHONDONTWRITEBYTECODE':'1','PYTHONMALLOC':'malloc'}
 def fake_compiler(self,mode):
  # Real helper subprocess creates real disposable executables; no Foundation or iOS compilation.
  self.compiler.write_text('#!'+sys.executable+'\nimport os,sys\nfrom pathlib import Path\nargs=sys.argv[1:]\nassert args[:3]==["--sdk","macosx","clang"]\nprogram=Path(args[-1]).name\nwith open('+repr(str(self.calls))+',"a") as f:f.write("compile "+program+"\\n")\nmode='+repr(mode)+'\nif mode=="compile_failure" and program=="binding_order_native":raise SystemExit(9)\ncode='+repr('#!'+sys.executable+'\nimport os,signal,sys,threading\nfrom pathlib import Path\nsys.path.insert(0,'+repr(str(ROOT/'Tools'))+')\nimport native_test_driver as d\np=Path(sys.argv[0]).name\nwith open('+repr(str(self.calls))+',"a") as f:f.write("run "+p+"\\n")\nmode=')+'+repr(mode)+"\\n"\ncode+='+repr('lines=d.expected_trace(p,os.getpid())\nif mode=="missing_pool" and p=="binding_order_native":lines=lines[:-2]\nfor l in lines:print(l,flush=True)\nif mode=="signal" and p=="binding_order_native":os.kill(os.getpid(),signal.SIGSEGV)\nif mode=="cancel" and p=="binding_order_native":os.kill(os.getppid(),signal.SIGTERM);threading.Event().wait(20)\nif mode=="timeout" and p=="binding_order_native":threading.Event().wait(20)\n')+'\np=Path(args[-1]);p.write_text(code);p.chmod(0o700)\n')
  text=self.compiler.read_text();marker='args=sys.argv[1:]\n'
  metadata='if args[:2]==["dwarfdump","--uuid"]:\n with open('+repr(str(self.calls))+',"a") as f:f.write("metadata "+Path(args[-1]).name+"\\n")\n print("UUID: 11111111-2222-3333-4444-555555555555 (arm64) "+args[-1])\n raise SystemExit(0)\n'
  self.assertEqual(text.count(marker),1);self.compiler.write_text(text.replace(marker,marker+metadata));self.compiler.chmod(0o700)
 def run_suite(self,mode):
  self.fake_compiler(mode)
  original_process=d.process_once
  def selected_process(argv,env,cwd,log,program,phase,timeout,limit=g.MAX_LOG):
   # Only the deliberately stalled SECOND fixture has a short test deadline.
   target=mode=='timeout' and program=='binding_order_native' and phase=='run'
   return original_process(argv,env,cwd,log,program,phase,1.5 if target else timeout,limit)
  with mock.patch.object(d,'process_once',side_effect=selected_process),mock.patch.object(d,'collect_crash',wraps=lambda *a,**kw:g.collect_crash(*a,**kw,wait_seconds=0)),contextlib.redirect_stdout(io.StringIO()) as out:
   code=d.run_suite(self.root,self.work,self.evidence,str(self.compiler),self.env,[self.home/'reports'])
  return code,out.getvalue()
 def test_all_three_once_and_cleanup_only_after_success(self):
  code,text=self.run_suite('success');self.assertEqual(code,0,text)
  self.assertEqual(self.calls.read_text().splitlines(),[x for p in d.CASES for x in ('compile '+p,'metadata '+p,'run '+p)])
  self.assertFalse(self.work.exists());self.assertFalse(self.evidence.exists());self.assertIn('"completed_programs":3',text)
 def test_compile_failure_stops_before_second_run_or_third_compile(self):
  code,text=self.run_suite('compile_failure');self.assertEqual(code,9,text)
  self.assertEqual(self.calls.read_text().splitlines(),['compile native_foundation','metadata native_foundation','run native_foundation','compile binding_order_native'])
  self.assertEqual(json.loads((self.evidence/'summary.json').read_text())['status'],'failed');self.assertFalse(self.work.exists())
 def test_sigsegv_after_all_prints_still_fails_and_retains_one_binary(self):
  code,text=self.run_suite('signal');self.assertEqual(code,139,text)
  summary=json.loads((self.evidence/'summary.json').read_text());self.assertEqual(summary['completed_programs'],1);self.assertEqual(summary['failed_program'],'binding_order_native')
  self.assertEqual(self.calls.read_text().count('run binding_order_native'),1);self.assertNotIn('transport_native',self.calls.read_text())
  self.assertTrue((self.evidence/'symbols/binding_order_native').is_file());self.assertFalse(self.work.exists())
  self.assertEqual(json.loads((self.evidence/'binding_order_native-crash.json').read_text())['status'],'crash_report_missing')
 def test_exit0_without_pool_end_is_not_success(self):
  code,text=self.run_suite('missing_pool');self.assertEqual(code,1,text)
  self.assertNotIn('transport_native',self.calls.read_text());self.assertFalse(json.loads((self.evidence/'binding_order_native-run.json').read_text())['trace_complete'])
 def test_timeout_stops_without_retry(self):
  code,text=self.run_suite('timeout');self.assertEqual(code,124,text);self.assertNotIn('transport_native',self.calls.read_text())
  row=json.loads((self.evidence/'binding_order_native-run.json').read_text());summary=json.loads((self.evidence/'summary.json').read_text())
  self.assertEqual(row['launches'],1);self.assertGreater(row['pid'],0);self.assertEqual(row['reason'],'timeout');self.assertEqual(summary['completed_programs'],1)
  self.assertEqual(summary['failed_program'],'binding_order_native');self.assertLessEqual(self.calls.read_text().count('run binding_order_native'),1)
 def test_cancel_before_first_launch_creates_failed_receipt(self):
  self.fake_compiler('success')
  with mock.patch.object(d,'_CANCEL_SIGNAL',signal.SIGTERM),contextlib.redirect_stdout(io.StringIO()):code=d.run_suite(self.root,self.work,self.evidence,str(self.compiler),self.env,[])
  self.assertEqual(code,143);self.assertFalse(self.calls.exists());self.assertTrue(json.loads((self.evidence/'summary.json').read_text())['cancelled'])
 def test_invalid_input_fails_before_compiler_and_cleans(self):
  (self.root/'Tests/MGBNativeTestTrace.h').unlink();code,text=self.run_suite('success');self.assertEqual(code,1,text);self.assertFalse(self.calls.exists());self.assertFalse(self.work.exists());self.assertTrue((self.evidence/'summary.json').exists())

 def test_preservation_failure_keeps_original_work_and_nonzero(self):
  with mock.patch.object(d,'preserve_symbols',side_effect=OSError('fake-secret-copy-error')):code,text=self.run_suite('signal')
  self.assertEqual(code,139);self.assertTrue(self.work.exists());summary=json.loads((self.evidence/'summary.json').read_text())
  self.assertTrue(summary['original_work_kept']);self.assertEqual(summary['retained_symbols']['status'],'preservation_failed_original_work_kept');self.assertNotIn('fake-secret',text)
 def test_unexpected_supervisor_error_never_passes(self):
  self.fake_compiler('success')
  with mock.patch.object(d,'hash_file',side_effect=RuntimeError('fake-secret-error')),contextlib.redirect_stdout(io.StringIO()) as out:code=d.run_suite(self.root,self.work,self.evidence,str(self.compiler),self.env,[])
  self.assertEqual(code,1);self.assertFalse(self.calls.exists());self.assertEqual(json.loads((self.evidence/'summary.json').read_text())['status'],'failed');self.assertNotIn('fake-secret',out.getvalue())
 def test_uuid_failure_stops_before_native_launch(self):
  self.fake_compiler('success')
  with mock.patch.object(d,'binary_uuid',side_effect=ValueError('identity absent')),contextlib.redirect_stdout(io.StringIO()):code=d.run_suite(self.root,self.work,self.evidence,str(self.compiler),self.env,[])
  self.assertEqual(code,1);self.assertEqual(self.calls.read_text().splitlines(),['compile native_foundation']);self.assertTrue((self.evidence/'symbols/native_foundation').is_file())
 def test_summary_write_failure_keeps_failure_evidence(self):
  original=g.write_json
  def fail_summary(path,value):
   if Path(path).name=='summary.json':raise OSError('fake-secret-disk')
   return original(path,value)
  with mock.patch.object(d,'write_json',side_effect=fail_summary):code,text=self.run_suite('success')
  self.assertEqual(code,1);self.assertTrue(self.evidence.exists());self.assertIn('summary_write_failed',text);self.assertNotIn('fake-secret',text)
 def test_cleanup_failure_cannot_report_success(self):
  original=d.shutil.rmtree
  def fail_work(path,*args,**kwargs):
   if Path(path)==self.work:raise OSError('fake-secret-remove')
   return original(path,*args,**kwargs)
  with mock.patch.object(d.shutil,'rmtree',side_effect=fail_work):code,text=self.run_suite('success')
  self.assertEqual(code,1);self.assertTrue(self.work.exists());self.assertTrue(self.evidence.exists());self.assertEqual(json.loads((self.evidence/'summary.json').read_text())['failure'],'work_cleanup_failed')
 def test_evidence_cleanup_failure_has_authoritative_failed_receipt(self):
  original=d.shutil.rmtree
  def fail_evidence(path,*args,**kwargs):
   if Path(path)==self.evidence:raise OSError('fake-secret-cleanup')
   return original(path,*args,**kwargs)
  with mock.patch.object(d.shutil,'rmtree',side_effect=fail_evidence):code,text=self.run_suite('success')
  self.assertEqual(code,1);self.assertTrue(self.evidence.exists());self.assertNotIn('fake-secret',text)
  final=json.loads((self.evidence/'final-result.json').read_text());self.assertEqual(final['status'],'failed');self.assertEqual(final['failure'],'evidence_cleanup_failed');self.assertEqual(final['exit'],1)
 def test_actual_suite_sigterm_stops_after_second_launch(self):
  self.fake_compiler('cancel');script=self.home/'suite-supervisor.py';result=self.home/'exit.json'
  code='import sys,signal,json\nfrom pathlib import Path\nsys.path.insert(0,'+repr(str(ROOT/'Tools'))+')\nimport native_test_driver as d\nfrom unittest import mock\ndef stop(s,f):d._CANCEL_SIGNAL=s\nsignal.signal(signal.SIGTERM,stop)\nvalue=d.run_suite(Path('+repr(str(self.root))+'),Path('+repr(str(self.work))+'),Path('+repr(str(self.evidence))+'),'+repr(str(self.compiler))+','+repr(self.env)+',[])\nPath('+repr(str(result))+').write_text(json.dumps({"exit":value}))\n'
  script.write_text(code);p=subprocess.run([sys.executable,'-B',script],env=self.env,capture_output=True,timeout=30)
  self.assertEqual(p.returncode,0,p.stderr);self.assertEqual(json.loads(result.read_text())['exit'],143)
  summary=json.loads((self.evidence/'summary.json').read_text());self.assertTrue(summary['cancelled']);self.assertEqual(summary['failed_program'],'binding_order_native');self.assertNotIn('transport_native',self.calls.read_text())
  row=json.loads((self.evidence/'binding_order_native-run.json').read_text());self.assertEqual(row['launches'],1)
  with self.assertRaises(ProcessLookupError):os.kill(row['pid'],0)

if __name__=='__main__':unittest.main(verbosity=2)
