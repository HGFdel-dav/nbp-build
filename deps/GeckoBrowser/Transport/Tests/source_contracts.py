"""Contract checks for actual source wiring; not native transport tests."""
from pathlib import Path
import unittest,re
C=Path(__file__).resolve().parents[1];S=C/'Sources';text=(S/'MGBHandshake.m').read_text();header=(S/'MGBHandshake.h').read_text()
class Contracts(unittest.TestCase):
 def test_initial_items_not_endpoint(self):
  body=text.split('- (NSArray<NSExtensionItem *> *)initialItems {',1)[1].split('- (BOOL)bindTrusted',1)[0]
  self.assertIn('@"mgb.version":@1',body);self.assertIn('@"mgb.request":self->_request',body);self.assertIn('@"mgb.nonce":self->_nonce',body);self.assertNotIn('Endpoint',body)
 def test_no_system_security_override(self):
  for x in ['method_setImplementation','NSXPCDecoder','_validateAllowedClass','dlopen','dlsym','objc_msgSend','NSClassFromString','_xpcConnection','NSKeyedUnarchiver','initWithMachServiceName:','initWithServiceName:','platform-application','no-sandbox']:
   self.assertNotIn(x,text)
 def test_no_network_or_secret_logs(self):
  for x in ['NSLog','syslog','printf(', 'writeToFile:', 'NSURLSession','socket(','getenv(','setenv(']:self.assertNotIn(x,text)
 def test_nonce_source_and_bounded_input(self):
  self.assertIn('SecRandomCopyBytes(kSecRandomDefault,sizeof(random),random)',text);self.assertIn('u.count!=3',text);self.assertIn('n.length!=32',text)
 def test_strong_protocol_args_not_collection(self):
  protocol=header.split('@protocol MGBAuxiliaryHost',1)[1].split('@end',1)[0]
  for x in ['NSUUID *','NSData *','NSXPCListenerEndpoint *']:self.assertIn(x,protocol)
  for x in ['NSDictionary','NSArray',' id ']:self.assertNotIn(x,protocol)
 def test_caller_captured_before_queue(self):
  body=text.split('- (void)mgbRequestEndpoint:(NSUUID *)r nonce:(NSData *)n reply:',1)[1]
  self.assertLess(body.index('NSXPCConnection.currentConnection'),body.index('[self serial:'))
  self.assertIn('caller==self->_aux',body);self.assertIn('MGBMatch(r,n,self->_request,self->_nonce)',body)
 def test_must_borrow_aux_without_reset(self):
  for x in ['_aux.exportedObject','_aux.exportedInterface','_aux.remoteObjectInterface','_aux.interruptionHandler','_aux.invalidationHandler','[_aux invalidate]','[_aux resume]']:
   self.assertNotIn(x,text)
 def test_weak_owned_export(self):
  self.assertIn('@property(nonatomic,weak) MGBHost *host;',text);self.assertIn('connection.exportedObject=export',text);self.assertNotIn('connection.exportedObject=self',text)
 def test_current_owned_connection_required(self):
  self.assertIn('caller==self->_owned',text);self.assertIn('v->_owned!=c',text);self.assertIn('u->_owned!=d',text)
 def test_no_sync_remote_proxy(self):self.assertNotIn('synchronousRemoteObjectProxy',text)
 def test_no_implicit_retry_loop(self):
  self.assertEqual(text.count('[proxy mgbRequestEndpoint:'),1);self.assertEqual(text.count('[proxy mgbProve:'),1);self.assertEqual(text.count('[confirmed mgbCommit:'),1)
 def test_late_phase_return(self):
  self.assertIn('v->_state.stage!=MGBEndpointIssued',text);self.assertIn('u->_state.stage!=MGBProved',text)
 def test_native_fixture_rederives_interface(self):
  fixture=(C/'Tests/native_foundation.m').read_text();self.assertGreaterEqual(fixture.count('interfaceWithProtocol:@protocol(MGBTestAux)'),2)
 def test_core_used_by_both_roles(self):
  self.assertIn('MGBOrderReceive(&self->_state',text);self.assertIn('MGBStep(s,MGBIssue', (S/'MGBBindingOrder.h').read_text());self.assertIn('MGBStep(&v->_state,MGBProve',text);self.assertIn('MGBStep(&u->_state,MGBCommit',text)
 def test_user_completion_not_on_transport_queue(self):
  self.assertIn('dispatch_async(_deliveryQueue',text)
  self.assertIn('self->_block=nil;[self->_lock unlock];',text)
  self.assertIn('else if(_pending==MGBOK && status!=MGBOK)_pending=status;',text)
  self.assertEqual(text.count('if(done)done('),1)
 def test_wire_reply_precedes_local_ready(self):
  body=text.split('- (void)proof:',1)[1].split('- (void)mgbProve:',1)[0]
  self.assertLess(body.index('reply(status);'),body.index('dispatch_async(_queue'))
 def test_original_artifact_and_device_tree_untouched(self):
  self.assertFalse((C/'Generated').exists());self.assertFalse((C/'Info.plist').exists());self.assertEqual(list(C.rglob('*.entitlements')),[])
 def test_waiter_never_establishes_trust(self):
  body=text.split('- (void)mgbRequestEndpoint:(NSUUID *)r nonce:(NSData *)n reply:',1)[1].split('- (BOOL)listener:',1)[0]
  self.assertIn('MGBOrderWait){self->_pendingCaller=caller;return;}',body)
  self.assertNotIn('self->_aux=',body);self.assertNotIn('bindTrustedAuxiliaryConnection',body)
  self.assertNotIn('anonymousListener',body)
 def test_held_connection_exact_object_and_live_peer(self):
  self.assertIn('NSXPCConnection *_pendingCaller;',text)
  self.assertIn('self->_pendingCaller!=c',text)
  self.assertIn('MGBPeerEqual(self->_order.requestPeer,MGBIdentity(self->_pendingCaller))',text)
 def test_stop_and_drop_resolve_waiting_reply(self):
  self.assertIn('MGBEndpointReplyBox *waiting=_endpointReply;_endpointReply=nil;_pendingCaller=nil;',text)
  self.assertIn('[waiting resolve:nil status:_state.terminal]',text)
  self.assertIn('[_endpointReply resolve:nil status:MGBCancelled]',text)
  for s in ['[_pendingCaller invalidate]','[_pendingCaller resume]','_pendingCaller.exportedObject']:
   self.assertNotIn(s,text)
 def test_one_deadline_no_polling_no_sleep(self):
  before=(C.parent/'baseline/Sources/MGBHandshake.m').read_text()
  self.assertEqual(text.count('dispatch_after('),before.count('dispatch_after(')+1) # one explicit new handoff deadline; old handshake timers unchanged
  self.assertIn('self->_handoffDeadline=now+MGBTimeout',text)
  for s in ['sleep(', 'dispatch_semaphore_wait(', 'dispatch_group_wait(', 'while(']:self.assertNotIn(s,text)
  self.assertIn('8ULL * NSEC_PER_SEC',text)
 def test_old_protocol_core_and_proof_preserved(self):
  before=(C.parent/'baseline/Sources/MGBHandshake.m').read_text()
  self.assertEqual((S/'MGBHandshakeCore.h').read_bytes(),(C.parent/'baseline/Sources/MGBHandshakeCore.h').read_bytes())
  self.assertEqual((S/'MGBBindingOrder.h').read_bytes(),(C.parent/'baseline/Sources/MGBBindingOrder.h').read_bytes())
  # The proof/commit method bodies themselves are unchanged. Only lifecycle/hand-off
  # integrations may change; the old all-Client byte equality no longer describes scope.
  start='- (void)proof:';end='- (void)mgbProve:'
  self.assertEqual(text.split(start,1)[1].split(end,1)[0],before.split(start,1)[1].split(end,1)[0])
  for n in ['core_test.c','binding_order_test.c']:
   self.assertEqual((C/'Tests'/n).read_bytes(),(C.parent/'baseline/Tests'/n).read_bytes())
  for n in ['native_foundation.m','binding_order_native.m']:
   current=(C/'Tests'/n).read_text();original=(C.parent/'baseline/Tests'/n).read_text()
   program=Path(n).stem
   include='#define MGB_NATIVE_PROGRAM "'+program+'"\n#include "MGBNativeTestTrace.h"\n'
   self.assertEqual(current.count(include),1)
   restored=current.replace(include,'',1).replace('MGBNativePass(','puts(')
   prior_body,prior_main=original.split('int main(void)',1);body,main=restored.split('int main(void)',1)
   self.assertEqual(body,prior_body)  # Every original assertion and test function is byte-identical.
   cases=re.findall(r'MGB_NATIVE_CASE\("([a-z_]+)",([^;\n]+)\);',main)
   self.assertEqual(len(cases),9);self.assertEqual(len({n for n,_ in cases}),9)
   stripped=re.sub(r'MGB_NATIVE_CASE\("[a-z_]+",([^;\n]+)\);',lambda m:m[1]+';',main)
   self.assertEqual(stripped.count('MGBNativeBegin();'),1);self.assertEqual(stripped.count('MGBNativeEnd();'),1)
   stripped=stripped.replace('MGBNativeBegin();','').replace('MGBNativeEnd();','')
   self.assertEqual(re.sub(r'\s+','',stripped),re.sub(r'\s+','',prior_main))
 def test_endpoint_box_resolves_outside_lock_and_queue(self):
  box=text.split('@implementation MGBEndpointReplyBox',1)[1].split('@end',1)[0]
  self.assertIn('if(_delivered){[_lock unlock];return;}',box)
  self.assertIn('else if(_status==MGBOK && status!=MGBOK)',box)
  self.assertIn('dispatch_async(_deliveryQueue',box)
  self.assertLess(box.index('self->_reply=nil;'),box.index('if(reply)reply(endpoint,status)'))
 def test_native_forces_early_request_without_prebind(self):
  fixture=(C/'Tests/binding_order_native.m').read_text()
  listen=fixture.split('@implementation MGBOrderListener',1)[1].split('@end',1)[0]
  self.assertIn('[c resume]',listen);self.assertNotIn('bindTrustedAuxiliaryConnection',listen)
  self.assertIn('OWait(f.delegate.forwarded)',fixture)
  self.assertIn('assert(cd.count==0 && hd.count==0)',fixture)
  for label in ['duplicatePending','differentConnection','cancelPending','releasePendingOwner','bindCancelRace']:
   self.assertIn(label,fixture)
if __name__=='__main__':unittest.main(verbosity=2)
