"""Runs the real portable state core; iOS Objective-C is syntax-only. Native is separate."""
from pathlib import Path
import subprocess,json,tempfile,shutil,os,resource,sys
resource.setrlimit(resource.RLIMIT_CORE,(0,0))
D=Path(__file__).resolve().parents[2];C=D/'candidate';O=D/'checks';O.mkdir(exist_ok=True)
results=[]
def run(label,args,expect=0):
 with (O/(label+'.log')).open('w') as f:p=subprocess.run(args,stdout=f,stderr=subprocess.STDOUT,timeout=50)
 row={'name':label,'exit':p.returncode,'expected':expect,'ok':p.returncode==expect};results.append(row);print(row,flush=True);return p.returncode
with tempfile.TemporaryDirectory() as temp:
 t=Path(temp)
 for test in ['core','binding_order','transport']:
  for optimization in ['-O0','-O2']:
   name=test+optimization[1:];binary=t/name
   if run(name+'-compile',['clang','-std=c11','-Wall','-Wextra','-Werror',optimization,'-I',str(C/'Sources'),str(C/('Tests/'+test+'_test.c')),'-o',str(binary)])==0:run(name,[str(binary)])
 old=(C/'Sources/MGBHandshakeCore.h').read_text()
 mutants=[('peer_checks','if(!identity || !s->peerBound || !MGBPeerEqual(s->peer,peer))','if(!identity || !s->peerBound || (peer.pid<0))'),('deadline','now>=s->deadline','now>s->deadline'),('duplicate_stage','if(s->stage!=expected)return MGBWrongStage;','if(s->stage==MGBStopped && expected==MGBStopped)return MGBWrongStage;'),('nonce_compare','return diff==0;','return diff<=1;'),('cancel_terminal','if(s->stage==MGBStopped)return s->terminal;','if(s->stage==MGBStopped)s->stage=MGBWaiting;')]
 for name,a,b in mutants:
  assert a in old
  m=t/name;m.mkdir();(m/'MGBHandshakeCore.h').write_text(old.replace(a,b));binary=m/'test'
  rc=run('mutant-'+name+'-compile',['clang','-std=c11','-Wall','-Wextra','-Werror','-O0','-I',str(m),str(C/'Tests/core_test.c'),'-o',str(binary)])
  if rc:continue
  with (O/('mutant-'+name+'.log')).open('w') as f:p=subprocess.run([str(binary)],stdout=f,stderr=subprocess.STDOUT,timeout=15)
  results.append({'name':'mutant-'+name,'exit':p.returncode,'ok':p.returncode!=0,'compiled_then_rejected':p.returncode!=0});print(name,'rejected',p.returncode!=0,flush=True)
 order=(C/'Sources/MGBBindingOrder.h').read_text()
 order_mutants=[
  ('wrong_connection','o->requestKey!=trustedKey || ',' '),
  ('peer_snapshot','!MGBPeerEqual(o->requestPeer,peer)','(peer.pid<=0)'),
  ('receive_authenticates','o->waiting=true;return MGBOrderResultMake(MGBOK,MGBOrderWait);','o->waiting=true;s->peer=caller;s->peerBound=true;return MGBOrderResultMake(MGBOK,MGBOrderWait);'),
  ('replace_waiter','s->stage!=MGBWaiting || o->requestSeen','s->stage!=MGBWaiting'),
  ('extend_deadline','o->trustedKey=trustedKey;','o->trustedKey=trustedKey;s->deadline=now+80;'),
  ('cancel_keeps_waiter','o->waiting=false;o->trustedKey=0;','o->waiting=true;o->trustedKey=0;'),
  ('issue_without_request','if(!o->requestSeen)return MGBOrderResultMake(MGBOK,MGBOrderBound);','if(!o->requestSeen)return MGBOrderResultMake(MGBOK,MGBOrderIssue);')]
 for name,a,b in order_mutants:
  assert order.count(a)==1,name
  m=t/('order-'+name);m.mkdir();(m/'MGBHandshakeCore.h').write_text(old);(m/'MGBBindingOrder.h').write_text(order.replace(a,b));binary=m/'test'
  rc=run('order-mutant-'+name+'-compile',['clang','-std=c11','-Wall','-Wextra','-Werror','-O0','-I',str(m),str(C/'Tests/binding_order_test.c'),'-o',str(binary)])
  if rc:continue
  with (O/('order-mutant-'+name+'.log')).open('w') as f:p=subprocess.run([str(binary)],stdout=f,stderr=subprocess.STDOUT,timeout=15)
  results.append({'name':'order-mutant-'+name,'exit':p.returncode,'ok':p.returncode!=0,'compiled_then_rejected':p.returncode!=0});print('order',name,'rejected',p.returncode!=0,flush=True)
 transport=(C/'Sources/MGBTransportCore.h').read_text()
 transport_mutants=[
  ('reset_absolute_deadline','.deadline=deadline','.deadline=now+80'),
  ('ignore_peer','if(!MGBPeerEqual(s->peer,peer))','if(peer.pid<0)'),
  ('allow_early_operation','s->phase==MGBTransportUsable?MGBOK:MGBWrongStage','s->phase!=MGBTransportClosed?MGBOK:MGBWrongStage'),
  ('skip_installed_stage','s->role==MGBTransportHost?MGBTransportHeld:MGBTransportInstalled','s->role==MGBTransportHost?MGBTransportHeld:MGBTransportHeld'),
  ('accept_install_failure','if(!success)return MGBTransportStop(s,MGBTransportError);','if(!success && s->phase==MGBTransportClosed)return MGBTransportStop(s,MGBTransportError);'),
  ('accept_bad_proof','if(!proof)return MGBTransportStop(s,MGBWrongIdentity);','if(!proof && s->phase==MGBTransportClosed)return MGBTransportStop(s,MGBWrongIdentity);'),
  ('late_at_deadline','now>=s->deadline','now>s->deadline'),
  ('reopen_after_cancel','if(s->phase==MGBTransportClosed)return s->terminal;','if(s->phase==MGBTransportClosed)s->phase=MGBTransportHeld;')]
 for name,a,b in transport_mutants:
  assert transport.count(a)==1,name
  m=t/('transport-'+name);m.mkdir();(m/'MGBHandshakeCore.h').write_text(old);(m/'MGBTransportCore.h').write_text(transport.replace(a,b));binary=m/'test'
  rc=run('transport-mutant-'+name+'-compile',['clang','-std=c11','-Wall','-Wextra','-Werror','-O0','-I',str(m),str(C/'Tests/transport_test.c'),'-o',str(binary)])
  if rc:continue
  with (O/('transport-mutant-'+name+'.log')).open('w') as f:p=subprocess.run([str(binary)],stdout=f,stderr=subprocess.STDOUT,timeout=15)
  results.append({'name':'transport-mutant-'+name,'exit':p.returncode,'ok':p.returncode!=0,'compiled_then_rejected':p.returncode!=0});print('transport',name,'rejected',p.returncode!=0,flush=True)
sdk='/opt/theos/sdks/iPhoneOS15.5.sdk'
base=['clang','-fsyntax-only','-x','objective-c','-target','arm64e-apple-ios15.5','-fobjc-arc','-fblocks','-Wall','-Wextra','-Werror','-isysroot',sdk,'-I',str(C/'Sources')]
for f in ['Sources/MGBHandshake.m','Sources/MGBTransportLease.m','Sources/MGBConnectionEvents.m','Tests/native_foundation.m','Tests/binding_order_native.m','Tests/transport_native.m']:run('objc-'+Path(f).stem,base+[str(C/f)])
run('source-contracts',[sys.executable,'-B',str(C/'Tests/source_contracts.py')])
run('transport-contracts',[sys.executable,'-B',str(C/'Tests/transport_contracts.py')])
run('native-required',['sh',str(C/'Tools/test_native.sh')],2)
run('shell-syntax',['sh','-n',str(C/'Tools/test_native.sh')])
(O/'TEST-RESULTS.json').write_text(json.dumps({'results':results,'ios_machine_code_generated':False,'apple_native_executed':False},indent=2)+'\n')
raise SystemExit(0 if all(x['ok'] for x in results) else 1)
