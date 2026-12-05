"""Static production handoff contracts, NOT a substitute for Foundation execution."""
from pathlib import Path
import unittest
C=Path(__file__).resolve().parents[1];S=C/'Sources'
h=(S/'MGBHandshake.m').read_text();l=(S/'MGBTransportLease.m').read_text();e=(S/'MGBConnectionEvents.m').read_text();header=(S/'MGBHandshake.h').read_text()
class TransportContracts(unittest.TestCase):
 def test_control_declared_typed_and_separate(self):
  p=header.split('@protocol MGBTransportControlHost',1)[1].split('@end',1)[0]
  self.assertIn('<MGBAuxiliaryHost>',p)
  for n in ['NSUUID *','NSData *','mgbPrepareTransport','mgbConfirmTransport']:self.assertIn(n,p)
  self.assertNotIn('NSXPCConnection *',p);self.assertNotIn('NSDictionary',p)
 def test_host_optin_before_request(self):
  p=h.split('- (BOOL)enableTransportHandoff',1)[1].split('- (void)mgbPrepareTransport',1)[0]
  self.assertIn('self->_state.stage!=MGBWaiting',p);self.assertIn('self->_order.requestSeen',p);self.assertIn('self->_handoffEnabled',p)
 def test_prepare_and_confirm_original_stack_identity(self):
  for a,b in [('- (void)mgbPrepareTransport:','- (void)mgbConfirmTransport:'),('- (void)mgbConfirmTransport:','- (void)cancel')]:
   p=h.split(a,1)[1].split(b,1)[0]
   self.assertLess(p.index('NSXPCConnection.currentConnection'),p.index('[self serial:'))
   for n in ['caller!=self->_aux','[self auxStillBound]','MGBMatch(r,n,self->_request,self->_nonce)']:self.assertIn(n,p)
 def test_ticket_not_initial_payload(self):
  p=h.split('- (NSArray<NSExtensionItem *> *)initialItems',1)[1].split('- (BOOL)bindTrusted',1)[0]
  self.assertNotIn('handoffTicket',p)
  self.assertIn('MGBBytesEqual(ticket.bytes,self->_handoffTicket.bytes,32)',h)
  self.assertIn('self->_handoffConfirmed=YES',h);self.assertIn('self->_handoffTicket=nil',h)
 def test_child_commit_then_prepare_then_install_then_confirm(self):
  p=h.split('- (void)handoffOnQueue:',1)[1]
  self.assertIn('self->_state.stage!=MGBReady',p)
  self.assertIn('[proxy mgbPrepareTransport:',p)
  install=p.index('[lease mgb_installOnQueue:');confirm=p.index('[proxy mgbConfirmTransport:')
  self.assertLess(install,confirm)
  self.assertIn('if(status!=MGBOK || [l mgb_status]!=MGBOK)',p)
 def test_confirmation_is_not_on_data_proxy(self):
  p=h.split('- (void)installHandoffWithTicket:',1)[1]
  self.assertIn('[c->_aux remoteObjectProxyWithErrorHandler:',p)
  self.assertNotIn('[_owned remoteObjectProxy',p)
  self.assertNotIn('[_pendingLease remoteObjectProxy',p)
 def test_borrowed_system_control_never_mutated(self):
  for txt in [h,l,e]:
   for n in ['[_aux invalidate]','[_aux resume]','[_control invalidate]','[_control resume]','_control.exportedObject','_control.exportedInterface','_control.remoteObjectInterface']:self.assertNotIn(n,txt)
  self.assertIn('connection==control',l)
 def test_no_private_bridge_or_security_bypass(self):
  for txt in [h,l,e]:
   for n in ['method_setImplementation','NSXPCDecoder','_xpcConnection','objc_msgSend','dlsym(','NSClassFromString','xpc_connection_resume','xpc_connection_activate']:self.assertNotIn(n,txt)
 def test_same_event_relay_installed_before_resume(self):
  self.assertEqual(h.count('initWithConnection:connection'),2)
  self.assertIn('self->_dataEvents=[[MGBConnectionEvents alloc] initWithConnection:connection]',h)
  self.assertNotIn('_data.interruptionHandler=lost',l)
  self.assertIn('MGBConnectionEvents *events=self;',e)
  self.assertIn('if(first)_status=',e)
  self.assertLess(e.index('if(first)_status='),e.index('if(first)[self notifyCurrent]'))
 def test_late_old_handler_is_not_ignored(self):
  self.assertIn('MGBStatus event=_events.status;',l)
  self.assertIn('if(event!=MGBOK)return MGBTransportStop',l)
  self.assertIn('events.connection!=connection || events.status!=MGBOK',l)
  self.assertIn('if(ended && observer)[self notifyCurrent]',e)
 def test_absolute_owner_deadline_propagated(self):
  self.assertIn('role:MGBTransportChild deadline:_handoffDeadline events:_dataEvents',h)
  self.assertIn('MGBTransportInitUntil(&_state,role,peer,now,deadline)',l)
  self.assertNotIn('MGBTransportTimeout',l)
  self.assertIn('deadline>now?deadline-now:0',l)
 def test_operation_and_installer_claim_on_execution(self):
  self.assertIn('dispatch_async(queue,^{',l)
  for n in ['status=MGBTransportBeginInstall','MGBTransportInstalledResult','status=MGBTransportMayUse','if(!data)']:self.assertIn(n,l)
  p=l.split('- (void)performDataOperationOnQueue:',1)[1]
  self.assertLess(p.index('dispatch_async(queue'),p.index('[self serial:'))
  self.assertLess(p.index('[self serial:'),p.index('operation(data)'))
 def test_transfer_moves_resources_before_publication(self):
  self.assertIn('self->_owned=nil;self->_listener=nil;self->_dataEvents=nil',h)
  self.assertIn('_pendingLease=lease;_handoffLease=lease;_owned=nil;_dataEvents=nil',h)
  self.assertIn('if(!_handoffConfirmed)',h);self.assertIn('if(!_handoffPublished)',h)
 def test_close_once_separate_from_completion(self):
  self.assertIn('if(self->_cleanupTaken)return',l)
  self.assertIn('closed=self->_closed;self->_closed=nil',l)
  self.assertIn('if(installed)installed(terminal);if(closed)closed(terminal)',l)
  self.assertIn('[_handoffDelivery resolveLease:nil status:_state.terminal]',h)
 def test_native_regressions_for_audit_findings_present(self):
  t=(C/'Tests/transport_native.m').read_text()
  for n in ['oldEventBeforeAdoption','oldEventAfterAdoption','absoluteInstallDeadline','queuedDataClose','wrongTicket','noAuxLease','TDeathTracker']:self.assertIn(n,t)
 def test_original_native_tests_preserved(self):
  # Keep the exact original bodies/assertions and ordered calls, allowing only
  # the explicitly reversed test-only trace include, wrappers and output helper.
  from source_contracts import Contracts
  Contracts(methodName='test_old_protocol_core_and_proof_preserved').test_old_protocol_core_and_proof_preserved()
if __name__=='__main__':unittest.main(verbosity=2)
