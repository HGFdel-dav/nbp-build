#import "MGBTransportLeaseInternal.h"
#include <time.h>
static const void *MGBTransportQueueKey=&MGBTransportQueueKey;
static uint64_t MGBTransportNow(void){struct timespec t;if(clock_gettime(CLOCK_MONOTONIC,&t)!=0)return UINT64_MAX;return(uint64_t)t.tv_sec*NSEC_PER_SEC+(uint64_t)t.tv_nsec;}
static MGBPeer MGBTransportPeer(NSXPCConnection *c){return c?(MGBPeer){c.processIdentifier,c.effectiveUserIdentifier,c.effectiveGroupIdentifier,(uint32_t)c.auditSessionIdentifier}:(MGBPeer){0};}
@implementation MGBTransportLease {
 dispatch_queue_t _queue, _notifications;
 MGBTransportState _state;
 NSXPCConnection *_data;
 NSXPCListener *_listener;
 MGBConnectionEvents *_events;
 __weak NSXPCConnection *_control;
 MGBTransportTermination _closed;
 void (^_installed)(MGBStatus);
 BOOL _cleanupTaken;
}
- (instancetype)initAdoptingConnection:(NSXPCConnection *)connection listener:(NSXPCListener *)listener control:(NSXPCConnection *)control peer:(MGBPeer)peer role:(MGBTransportRole)role deadline:(uint64_t)deadline events:(MGBConnectionEvents *)events closed:(MGBTransportTermination)closed {
 if(!(self=[super init]))return nil;
 uint64_t now=MGBTransportNow();
 // Do not acquire/invalidate input resources on init failure. The termination
 // latch is installed at connection creation, never replaced at handoff.
 if(!connection || !control || connection==control || !closed || !events || events.connection!=connection || events.status!=MGBOK ||
    !MGBPeerEqual(peer,MGBTransportPeer(connection)) || !MGBPeerEqual(peer,MGBTransportPeer(control)) ||
    !MGBTransportInitUntil(&_state,role,peer,now,deadline))return nil;
 _queue=dispatch_queue_create("com.openminis.gecko.transport.state",DISPATCH_QUEUE_SERIAL);
 _notifications=dispatch_queue_create("com.openminis.gecko.transport.notifications",DISPATCH_QUEUE_SERIAL);
 dispatch_queue_set_specific(_queue,MGBTransportQueueKey,(__bridge void *)self,NULL);
 _data=connection;_listener=listener;_control=control;_closed=[closed copy];_events=events;
 // Both belong to this request's data transport, NEVER the borrowed control channel.
 _listener.delegate=nil;_data.exportedObject=nil;
 __weak typeof(self) weak=self;
 [_events setObserver:^(MGBStatus why){[weak mgb_closeWithStatus:why];}];
 // Same absolute deadline as the owner, not another8seconds after a slow reply.
 now=MGBTransportNow();uint64_t remaining=deadline>now?deadline-now:0;
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)remaining),_queue,^{
  MGBTransportLease *s=weak;if(!s)return;
  if(s->_state.phase!=MGBTransportUsable)[s mgb_closeWithStatus:MGBExpired];
 });
 return self;
}
- (void)serial:(dispatch_block_t)block {
 if(dispatch_get_specific(MGBTransportQueueKey)==(__bridge void *)self)block();else dispatch_sync(_queue,block);
}
- (MGBStatus)checkLocked {
 MGBStatus event=_events.status;
 if(event!=MGBOK)return MGBTransportStop(&_state,event);
 MGBStatus r=MGBTransportCheck(&_state,MGBTransportPeer(_data),MGBTransportNow());
 if(r==MGBOK && (!_control || !MGBPeerEqual(_state.peer,MGBTransportPeer(_control))))r=MGBTransportStop(&_state,MGBWrongIdentity);
 return r;
}
- (MGBStatus)mgb_status {
 __block MGBStatus r;[self serial:^{r=[self checkLocked];}];
 if(r!=MGBOK)[self mgb_closeWithStatus:r];return r;
}
- (BOOL)isReady {
 __block BOOL ready=NO;__block MGBStatus r;
 [self serial:^{r=[self checkLocked];ready=r==MGBOK && self->_state.phase==MGBTransportUsable;}];
 if(r!=MGBOK)[self mgb_closeWithStatus:r];return ready;
}
- (MGBStatus)mgb_confirmPeerReceiver {
 __block MGBStatus r;
 [self serial:^{r=[self checkLocked];if(r==MGBOK)r=MGBTransportConfirm(&self->_state,MGBTransportPeer(self->_data),YES,MGBTransportNow());}];
 if(r!=MGBOK && r!=MGBWrongStage)[self mgb_closeWithStatus:r];return r;
}
- (void)mgb_closeWithStatus:(MGBStatus)reason {
 __block NSXPCConnection *data=nil;__block NSXPCListener *listener=nil;
 __block MGBTransportTermination closed=nil;__block void (^installed)(MGBStatus)=nil;__block MGBStatus terminal;
 [self serial:^{
  terminal=MGBTransportStop(&self->_state,reason);
  if(self->_cleanupTaken)return;
  self->_cleanupTaken=YES;data=self->_data;self->_data=nil;listener=self->_listener;self->_listener=nil;self->_control=nil;
  [_events observe:terminal];[_events setObserver:nil];
  closed=self->_closed;self->_closed=nil;installed=self->_installed;self->_installed=nil;
 }];
 data.interruptionHandler=nil;data.invalidationHandler=nil;data.exportedObject=nil;
 [data invalidate];listener.delegate=nil;[listener invalidate];
 if(closed || installed)dispatch_async(_notifications,^{if(installed)installed(terminal);if(closed)closed(terminal);});
}
- (void)close { [self mgb_closeWithStatus:MGBCancelled]; }
- (void)mgb_installOnQueue:(dispatch_queue_t)queue installer:(MGBReceiverInstaller)installer completion:(void (^)(MGBStatus))completion {
 if(!queue || !installer || !completion){if(completion)completion(MGBBadInput);return;}
 __block MGBStatus status;
 [self serial:^{
  status=[self checkLocked];
  if(status==MGBOK)status=MGBTransportBeginInstall(&self->_state,MGBTransportPeer(self->_data),MGBTransportNow());
  if(status==MGBOK)self->_installed=[completion copy];
 }];
 if(status!=MGBOK){dispatch_async(_notifications,^{completion(status);});if(status!=MGBWrongStage)[self mgb_closeWithStatus:status];return;}
 // The installation block cannot deadlock the lease by synchronously reporting
 // completion or termination: it is NEVER called on the state queue.
 dispatch_async(queue,^{
  __block NSXPCConnection *data=nil;__block MGBStatus s;
  [self serial:^{s=[self checkLocked];if(s==MGBOK && self->_state.phase==MGBTransportInstalling)data=self->_data;}];
  if(!data){[self mgb_closeWithStatus:s==MGBOK?MGBWrongStage:s];return;}
  __weak MGBTransportLease *weak=self;
  void (^installed)(BOOL)=^(BOOL ok){
   MGBTransportLease *lease=weak;if(!lease)return;
   __block void (^done)(MGBStatus)=nil;__block MGBStatus r=MGBWrongStage;
   [lease serial:^{
    if(!lease->_installed || lease->_state.phase!=MGBTransportInstalling)return;
    r=[lease checkLocked];
    if(r==MGBOK)r=MGBTransportInstalledResult(&lease->_state,ok,MGBTransportPeer(lease->_data),MGBTransportNow());
    if(r==MGBOK){done=lease->_installed;lease->_installed=nil;}
   }];
   if(done)dispatch_async(lease->_notifications,^{done(MGBOK);});
   else if(r!=MGBWrongStage)[lease mgb_closeWithStatus:r];
  };
  MGBConnectionEvents *events=self->_events;
  MGBTransportTermination ended=^(MGBStatus why){[events observe:why==MGBOK?MGBTransportError:why];};
  @try { installer(data,installed,ended); }
  @catch(NSException *exception){(void)exception;[self mgb_closeWithStatus:MGBTransportError];}
 });
}
- (void)performDataOperationOnQueue:(dispatch_queue_t)queue operation:(void (^)(NSXPCConnection *))operation completion:(void (^)(MGBStatus))completion {
 if(!queue || !operation || !completion){if(completion)completion(MGBBadInput);return;}
 // Do not capture the connection when queuing: a close before execution must
 // deny queued operations. A concurrent close after claim may invalidate it.
 dispatch_async(queue,^{
  __block NSXPCConnection *data=nil;__block MGBStatus status;
  [self serial:^{status=[self checkLocked];if(status==MGBOK)status=MGBTransportMayUse(&self->_state,MGBTransportPeer(self->_data),MGBTransportNow());if(status==MGBOK)data=self->_data;}];
  if(!data){completion(status);if(status!=MGBWrongStage)[self mgb_closeWithStatus:status];return;}
  @try {operation(data);status=[self mgb_status];}
  @catch(NSException *exception){(void)exception;status=MGBTransportError;[self mgb_closeWithStatus:status];}
  completion(status); // This is local invocation status, not remote operation success.
 });
}
- (void)dealloc {
 // No queued self-retain. Dropping the final lease is a definitive close.
 [_events observe:MGBCancelled];[_events setObserver:nil];
 NSXPCConnection *data=_data;NSXPCListener *listener=_listener;
 data.interruptionHandler=nil;data.invalidationHandler=nil;data.exportedObject=nil;
 [data invalidate];listener.delegate=nil;[listener invalidate];
 MGBTransportTermination closed=_closed;void (^installed)(MGBStatus)=_installed;
 if(closed || installed)dispatch_async(_notifications,^{if(installed)installed(MGBCancelled);if(closed)closed(MGBCancelled);});
}
@end
