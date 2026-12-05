"""Three existing macOS native fixtures, once each, with bounded private diagnostics.
No retries, debug relaunch, skip switches, network, publishing or production changes.
"""
from pathlib import Path
import hashlib,json,os,platform,re,resource,selectors,shutil,signal,subprocess,sys,tempfile,time
from native_test_diagnostics import MAX_LOG,scrub_line,collect_crash,write_json,preserve_symbols
CASES={
 'native_foundation':(
 'initial_input_only_expected_types','direct_method_without_current_connection_rejected',
 'concurrent_cancel_exactly_one_notification','dropped_owner_ends_request','timed_out_request_cannot_reopen',
 'completion_cross_cancel_without_transport_queue_deadlock','native_same_process_typed_endpoint_roundtrip',
 'cancelled_before_start','wrong_nonce_denied'),
 'binding_order_native':(
 'order_real_xpc_bind_before_request_after_resume','order_real_xpc_request_before_owner_bind',
 'order_cancel_pending_no_late_bind','order_pending_original_deadline','order_duplicate_does_not_replace_pending',
 'order_same_pid_different_connection_rejected','order_wrong_credentials_cannot_occupy_wait_slot',
 'order_release_pending_owner_drains_reply','order_bind_cancel_race_single_reply'),
 'transport_native':(
 'transport_real_control_then_data_roundtrip','transport_lease_survives_original_owner_release',
 'transport_host_waits_for_receiver_install_ack','transport_cancel_install_late_success_cannot_publish',
 'transport_wrong_ticket_refused','transport_installer_failure_closes_lease','transport_installer_exception_closes_lease',
 'transport_requires_host_opt_in','transport_duplicate_handoff_no_replay','transport_close_prevents_unclaimed_data_operation',
 'transport_request_cancel_closes_transferred_data_not_aux','transport_system_aux_cannot_be_adopted',
 'transport_observed_old_error_blocks_adoption','transport_inflight_old_handler_reaches_new_owner',
 'transport_absolute_deadline_blocks_late_installer','transport_no_data_before_install_and_control_confirmation',
 'transport_installer_forwards_long_lived_receiver_failure','transport_same_pid_other_control_cannot_prepare_or_confirm')}
INPUTS=tuple('Sources/'+n for n in ('MGBHandshake.m','MGBHandshake.h','MGBHandshakeCore.h','MGBBindingOrder.h','MGBTransportLease.m','MGBTransportLease.h','MGBTransportLeaseInternal.h','MGBTransportCore.h','MGBConnectionEvents.m','MGBConnectionEvents.h'))+('Tests/MGBNativeTestTrace.h',)+tuple('Tests/'+n+'.m' for n in CASES)
FLAGS=('-fobjc-arc','-fblocks','-Wall','-Wextra','-Werror','-O1','-g')
COMPILE_SECONDS=120
RUN_SECONDS=180
_CANCEL_SIGNAL=0
def pending_cancel():
 return Cancelled(_CANCEL_SIGNAL) if _CANCEL_SIGNAL else None
class Cancelled(BaseException):
 def __init__(self,signum):self.signum=signum

def emit(kind,**fields):
 print('MGB_NATIVE_RECEIPT '+json.dumps({'event':kind,**fields},ensure_ascii=True,sort_keys=True,separators=(',',':')),flush=True)

def expected_trace(program,pid):
 lines=[f'MGB_NATIVE_PROGRAM_BEGIN {program} {pid}']
 for name in CASES[program]:lines.extend((f'MGB_NATIVE_CASE_BEGIN {program} {name}','PASS '+name,f'MGB_NATIVE_CASE_END {program} {name}'))
 lines.extend((f'MGB_NATIVE_POOL_END {program} outer',f'MGB_NATIVE_PROGRAM_END {program} normal'))
 return lines

def validate_trace(program,pid,lines):
 # Extra/duplicated/out-of-order/foreign traces and partial final pool cleanup all fail.
 actual=[s for s in lines if s.startswith(('MGB_NATIVE_','PASS '))]
 return actual==expected_trace(program,pid) and not any(s.startswith(('SKIP','NOT_RUN','FAIL','Assertion failed','Assertion `')) for s in lines)

def clean_line(raw,program,pid):
 line=raw.decode('utf-8','replace').rstrip('\r\n')
 # Only exact program/PID/case allow-list bypasses broad secret redaction.
 allowed=expected_trace(program,pid)
 if line in allowed:return line
 if re.fullmatch(r'MGB_NATIVE_FIXTURE_FAILURE '+re.escape(program)+r' (?:bridge_prepared_allocation|bridge_prepared_missing|pair_prepared_missing)',line):return line
 if line.startswith(('MGB_NATIVE_','PASS ','SKIP','NOT_RUN','FAIL','Assertion failed','Assertion `')):return 'MGB_NATIVE_INVALID_TRACE'
 return scrub_line(line)

def clean_metadata(raw,binary):
 line=raw.decode('utf-8','replace').rstrip('\r\n')
 m=re.fullmatch(r'UUID: ([A-Fa-f0-9]{8}(?:-[A-Fa-f0-9]{4}){3}-[A-Fa-f0-9]{12}) \((arm64|arm64e|x86_64|x86_64h)\) (.+)',line)
 if not m or m[3]!=str(binary):return 'MGB_NATIVE_METADATA_INVALID'
 return 'UUID: '+m[1]+' ('+m[2]+')'

def process_once(argv,env,cwd,log,program,phase,timeout,limit=MAX_LOG):
 """Actual single child, no shell. Bounded merged output, exact signal and reaping."""
 start=time.time();mono=time.monotonic();p=None;lines=[];reason=None;total=0;buffer=b'';cancel=None
 def terminate():
  if p is None:return
  try:os.killpg(p.pid,signal.SIGTERM)
  except ProcessLookupError:pass
  try:p.wait(timeout=2)
  except subprocess.TimeoutExpired:
   try:os.killpg(p.pid,signal.SIGKILL)
   except ProcessLookupError:pass
   p.wait(timeout=2)
  # Even after the root exits, a child may still hold a pipe/session open.
  try:os.killpg(p.pid,signal.SIGKILL)
  except ProcessLookupError:pass
 fd=os.open(log,os.O_WRONLY|os.O_CREAT|os.O_EXCL|os.O_NOFOLLOW,0o600)
 with os.fdopen(fd,'w') as out:
  def record(raw):
   if phase=='run':text=clean_line(raw,program,p.pid)
   elif phase=='metadata':text=clean_metadata(raw,argv[-1])
   else:text=scrub_line(raw.decode('utf-8','replace').rstrip('\r\n'))
   lines.append(text);out.write(text+'\n');out.flush();print(text,flush=True)
  try:
   if pending_cancel():raise pending_cancel()
   p=subprocess.Popen(list(map(str,argv)),cwd=cwd,env=env,stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,start_new_session=True)
   emit(phase+'_start',program=program,pid=p.pid)
   if pending_cancel():raise pending_cancel()
   os.set_blocking(p.stdout.fileno(),False)
   with selectors.DefaultSelector() as sel:
    sel.register(p.stdout,selectors.EVENT_READ);eof=False
    while not eof or p.poll() is None:
     if pending_cancel():raise pending_cancel()
     if time.monotonic()-mono>=timeout:reason='timeout';break
     for key,_ in sel.select(min(0.1,max(0,timeout-(time.monotonic()-mono)))):
      chunk=os.read(key.fd,8192)
      if not chunk:eof=True;sel.unregister(p.stdout);continue
      total+=len(chunk);buffer+=chunk
      if total>limit:reason='output_limit';break
      while b'\n' in buffer:
       line,buffer=buffer.split(b'\n',1)
       if len(line)>8192:reason='line_limit';break
       record(line)
       if len(lines)>=4096:reason='line_count_limit';break
      if len(buffer)>8192:reason='line_limit'
     if len(lines)>=4096:reason='line_count_limit';break
     if reason:break
    if reason:terminate()
    else:p.wait(timeout=2)
   if buffer and not reason:record(buffer)
  except (KeyboardInterrupt,Cancelled) as e:
   reason='cancelled';cancel=e;terminate()
  except (OSError,ValueError,subprocess.TimeoutExpired):reason='supervisor_error';terminate()
  finally:
   if p and p.poll() is None:terminate()
   if p and p.stdout:p.stdout.close()
 end=time.time();rc=p.returncode if p else None
 if pending_cancel() and cancel is None:cancel=pending_cancel();reason='cancelled'
 result={'program':program,'phase':phase,'pid':p.pid if p else None,'returncode':rc,'signal':-rc if rc is not None and rc<0 else None,'started':start,'ended':end,'reason':reason or ('ok' if rc==0 else 'child_failed'),'output_bytes':total,'log':Path(log).name,'launches':int(p is not None)}
 emit(phase+'_end',**result)
 # Caller saves the failure before propagating cancellation. No second child launch.
 return result,lines,cancel

def command_for(root,work,program,xcrun):
 return [xcrun,'--sdk','macosx','clang',*FLAGS,'-I',str(root/'Sources'),str(root/'Sources/MGBHandshake.m'),str(root/'Sources/MGBTransportLease.m'),str(root/'Sources/MGBConnectionEvents.m'),str(root/'Tests'/(program+'.m')),'-framework','Foundation','-framework','Security','-o',str(work/program)]

def hash_file(path):
 h=hashlib.sha256()
 with Path(path).open('rb') as f:
  for b in iter(lambda:f.read(8192),b''):h.update(b)
 return h.hexdigest()

def binary_uuid(binary,xcrun,env,evidence,program):
 # Read-only metadata with the SAME byte/time limits as other child commands.
 r,lines,cancel=process_once([xcrun,'dwarfdump','--uuid',str(binary)],env,binary.parent,evidence/(program+'-uuid.log'),program,'metadata',10,4096)
 write_json(evidence/(program+'-uuid.json'),r)
 if cancel:raise cancel
 if r['returncode']!=0 or r['reason']!='ok':raise ValueError('native metadata command failed')
 ids=re.findall(r'^UUID: ([A-Fa-f0-9-]{36}) \([a-zA-Z0-9_]+\)','\n'.join(lines),re.M)
 if len(ids)!=1 or len(lines)!=1:raise ValueError('native binary identity unavailable')
 return ids[0]

def failure_code(result,cancel):
 if cancel:return 128+(cancel.signum if isinstance(cancel,Cancelled) else signal.SIGINT)
 if result['reason']=='timeout':return 124
 rc=result['returncode']
 return 128-rc if rc is not None and rc<0 else (rc if isinstance(rc,int) and 0<rc<256 else 1)

def run_suite(root,work,evidence,xcrun,env,report_roots):
 """Internal runner. Tests substitute a fake compiler; CLI has an unskippable Darwin gate."""
 rows=[];failed=None;cancel=None;code=1;current=None;failure='incomplete'
 inputs={}
 try:
  for name in INPUTS:
   p=root/name
   if p.is_symlink() or not p.is_file() or p.stat().st_size>1024*1024:raise ValueError('invalid native input')
   inputs[name]=hash_file(p)
  input_record={'sha256':inputs,'flags':list(FLAGS),'sdk':'macosx','programs':list(CASES),'cases':36,'run_once':True,'Apple_result_not_assumed':True}
  write_json(evidence/'inputs.json',input_record)
  # Essential identity survives normal CI temporary-directory cleanup in official logs.
  emit('reviewed_inputs',**input_record)
  roots=[Path(root) for root in report_roots]
  emit('crash_report_capability',directories=[bool(not p.is_symlink() and p.is_dir() and os.access(p,os.R_OK|os.X_OK)) for p in roots],actual_report_not_proven=True)
  for program in CASES:
   current=program
   result,lines,cancel=process_once(command_for(root,work,program,xcrun),env,root,evidence/(program+'-compile.log'),program,'compile',COMPILE_SECONDS)
   rows.append(result);write_json(evidence/(program+'-compile.json'),result)
   if result['reason']!='ok' or result['returncode']!=0 or cancel:
    failed=result;code=failure_code(result,cancel);break
   binary=work/program
   if binary.is_symlink() or not binary.is_file() or binary.stat().st_size>64*1024*1024:raise ValueError('invalid test binary')
   # Never rerun the executable to get a stack. Metadata does not execute it.
   identity={'program':program,'bytes':binary.stat().st_size,'sha256':hash_file(binary),'uuid':None}
   identity['uuid']=binary_uuid(binary,xcrun,env,evidence,program)
   write_json(evidence/(program+'-binary.json'),identity);emit('binary_identity',**identity)
   result,lines,cancel=process_once([binary],env,root,evidence/(program+'-run.log'),program,'run',RUN_SECONDS)
   result['trace_complete']=validate_trace(program,result['pid'],lines) if result['pid'] else False
   rows.append(result);write_json(evidence/(program+'-run.json'),result)
   if result['reason']!='ok' or result['returncode']!=0 or not result['trace_complete'] or cancel:
    failed=result;code=failure_code(result,cancel)
    if result['signal'] and not cancel:
     report=collect_crash(report_roots,program,result['pid'],result['started'],result['ended'],binary,identity['uuid'])
     write_json(evidence/(program+'-crash.json'),report);emit('crash_report',**report)
    break
  if pending_cancel():raise pending_cancel()
  if failed is None:
   if len(rows)!=6:raise ValueError('incomplete native sequence')
   code=0;failure=None
  else:failure=failed['reason'] if failed['reason']!='ok' else 'incomplete_trace'
 except (KeyboardInterrupt,Cancelled) as e:
  cancel=e;code=128+(e.signum if isinstance(e,Cancelled) else signal.SIGINT);failure='cancelled'
 except Exception as error:
  code=code or 1;failure='supervisor_error'
  emit('supervisor_failure',error_type=type(error).__name__)
 finally:
  if pending_cancel():cancel=pending_cancel();code=128+cancel.signum;failure='cancelled'
  retained={'status':'not_needed'};keep_work=False
  # Preserve failure material BEFORE deleting any work. A failed copy keeps the original.
  if code:
   try:
    retained=preserve_symbols(work,evidence,current) if current else {'status':'no_program'}
    write_json(evidence/'retained-symbols.json',retained)
   except Exception:
    keep_work=True;retained={'status':'preservation_failed_original_work_kept','not_uploaded':True}
    emit('symbol_preservation',status='failed_original_work_kept')
  if not keep_work:
   try:shutil.rmtree(work)
   except OSError:keep_work=True;code=code or 1;failure=failure or 'work_cleanup_failed'
  if pending_cancel():cancel=pending_cancel();code=128+cancel.signum;failure='cancelled'
  summary={'status':'passed' if code==0 else 'failed','exit':code,'failure':failure,'completed_programs':sum(r['phase']=='run' and r['reason']=='ok' and r['returncode']==0 and r.get('trace_complete',False) for r in rows),'planned_programs':3,'planned_cases':36,'failed_program':current if code else None,'cancelled':cancel is not None,'attempts_per_program':1,'results':rows,'retained_symbols':retained,'original_work_kept':keep_work,'no_debugger_or_relaunch':True,'evidence_uploaded':False}
  try:write_json(evidence/'summary.json',summary)
  except Exception:code=code or 1;summary.update(status='failed',exit=code,failure='summary_write_failed')
  if not code:
   try:shutil.rmtree(evidence)
   except OSError:code=1;summary.update(status='failed',exit=code,failure='evidence_cleanup_failed')
  if pending_cancel():cancel=pending_cancel();code=128+cancel.signum;summary.update(status='failed',exit=code,cancelled=True,failure='cancelled')
  # Late cleanup/receipt errors may postdate summary.json. Keep an explicitly
  # authoritative terminal receipt as well; never overwrite a prior observation.
  if code and evidence.exists():
   try:write_json(evidence/'final-result.json',summary)
   except Exception:emit('terminal_receipt_failure',status='failed')
  emit('suite_end',**summary)
  if code:emit('evidence_retained',evidence_exists=evidence.exists(),original_work_kept=keep_work,scope='local_build_host_until_job_cleanup_not_uploaded')
 return code

def main():
 if sys.argv[1:]:print('NOT_RUN: no native test override arguments allowed');return 2
 if platform.system()!='Darwin':print('NOT_RUN: Apple Foundation host required; no native execution');return 2
 xcrun=shutil.which('xcrun')
 if not xcrun:print('NOT_RUN: Xcode tools absent');return 2
 root=Path(__file__).resolve().parents[1]
 # Exactly the current selected host tooling, without inheriting credentials.
 keys=('HOME','TMPDIR','PATH','USER','LOGNAME','DEVELOPER_DIR','MACOSX_DEPLOYMENT_TARGET','MINIS_IOS_SDK','LANG','LC_ALL','TZ')
 env={k:os.environ[k] for k in keys if k in os.environ};env.update(PYTHONDONTWRITEBYTECODE='1',PYTHONNOUSERSITE='1')
 resource.setrlimit(resource.RLIMIT_CORE,(0,0))
 evidence=Path(tempfile.mkdtemp(prefix='mgb-native-evidence-')).resolve(strict=True);evidence.chmod(0o700)
 work=Path(tempfile.mkdtemp(prefix='mgb-native-work-')).resolve(strict=True);work.chmod(0o700)
 roots=[Path.home()/'Library/Logs/DiagnosticReports',Path('/Library/Logs/DiagnosticReports')]
 previous={}
 global _CANCEL_SIGNAL
 _CANCEL_SIGNAL=0
 def stop(signum,_frame):
  global _CANCEL_SIGNAL
  if not _CANCEL_SIGNAL:_CANCEL_SIGNAL=signum
 for sig in (signal.SIGINT,signal.SIGTERM):previous[sig]=signal.signal(sig,stop)
 try:return run_suite(root,work,evidence,xcrun,env,roots)
 finally:
  for sig,handler in previous.items():signal.signal(sig,handler)

if __name__=='__main__':
 try:raise SystemExit(main())
 except (KeyboardInterrupt,Cancelled):print('MGB_NATIVE_STOP cancelled',flush=True);raise SystemExit(130)
 except Exception as error:
  print('MGB_NATIVE_STOP diagnostic_supervisor_error '+type(error).__name__,flush=True);raise SystemExit(1)
