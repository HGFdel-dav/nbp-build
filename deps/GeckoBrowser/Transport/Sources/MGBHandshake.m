#import "MGBHandshake.h"
#import "MGBBindingOrder.h"
#import "MGBTransportLeaseInternal.h"
#import <Security/SecRandom.h>
#include <time.h>
static const uint64_t MGBTimeout = 8ULL * NSEC_PER_SEC;
static const void *MGBQueueKey = &MGBQueueKey;
static uint64_t MGBNow(void) { struct timespec t; if(clock_gettime(CLOCK_MONOTONIC,&t)!=0)return UINT64_MAX;return (uint64_t)t.tv_sec*NSEC_PER_SEC+(uint64_t)t.tv_nsec; }
static MGBPeer MGBIdentity(NSXPCConnection *c) {
 if(!c)return (MGBPeer){0};
 return (MGBPeer){c.processIdentifier,c.effectiveUserIdentifier,c.effectiveGroupIdentifier,(uint32_t)c.auditSessionIdentifier};
}
static BOOL MGBMatch(NSUUID *a,NSData *b,NSUUID *request,NSData *nonce) {
 return [a isKindOfClass:NSUUID.class] && [b isKindOfClass:NSData.class] && b.length==32 && nonce.length==32 && [a isEqual:request] && MGBBytesEqual(b.bytes,nonce.bytes,32);
}
NSXPCInterface *MGBAuxiliaryInterface(void) {
 NSXPCInterface *i=[NSXPCInterface interfaceWithProtocol:@protocol(MGBAuxiliaryHost)];
 SEL s=@selector(mgbRequestEndpoint:nonce:reply:);
 [i setClasses:[NSSet setWithObject:NSUUID.class] forSelector:s argumentIndex:0 ofReply:NO];
 [i setClasses:[NSSet setWithObject:NSData.class] forSelector:s argumentIndex:1 ofReply:NO];
 [i setClasses:[NSSet setWithObject:NSXPCListenerEndpoint.class] forSelector:s argumentIndex:0 ofReply:YES];
 return i;
}
NSXPCInterface *MGBTransportControlInterface(void) {
 NSXPCInterface *i=[NSXPCInterface interfaceWithProtocol:@protocol(MGBTransportControlHost)];
 for(NSString *name in @[@"mgbRequestEndpoint:nonce:reply:",@"mgbPrepareTransport:nonce:reply:",@"mgbConfirmTransport:nonce:ticket:reply:"]){
  SEL s=NSSelectorFromString(name);
  [i setClasses:[NSSet setWithObject:NSUUID.class] forSelector:s argumentIndex:0 ofReply:NO];
  [i setClasses:[NSSet setWithObject:NSData.class] forSelector:s argumentIndex:1 ofReply:NO];
 }
 [i setClasses:[NSSet setWithObject:NSXPCListenerEndpoint.class] forSelector:@selector(mgbRequestEndpoint:nonce:reply:) argumentIndex:0 ofReply:YES];
 [i setClasses:[NSSet setWithObject:NSData.class] forSelector:@selector(mgbPrepareTransport:nonce:reply:) argumentIndex:0 ofReply:YES];
 [i setClasses:[NSSet setWithObject:NSData.class] forSelector:@selector(mgbConfirmTransport:nonce:ticket:reply:) argumentIndex:2 ofReply:NO];
 return i;
}
NSXPCInterface *MGBProofInterface(void) {
 NSXPCInterface *i=[NSXPCInterface interfaceWithProtocol:@protocol(MGBProofHost)];
 for(NSString *name in @[@"mgbProve:nonce:reply:",@"mgbCommit:nonce:reply:"]) {
  SEL s=NSSelectorFromString(name);
  [i setClasses:[NSSet setWithObject:NSUUID.class] forSelector:s argumentIndex:0 ofReply:NO];
  [i setClasses:[NSSet setWithObject:NSData.class] forSelector:s argumentIndex:1 ofReply:NO];
 }
 return i;
}
BOOL MGBDecodeInitialItems(NSArray *items, NSUUID **request, NSData **nonce) {
 *request=nil;*nonce=nil;
 if(![items isKindOfClass:NSArray.class] || items.count!=1 || ![items[0] isKindOfClass:NSExtensionItem.class])return NO;
 NSDictionary *u=[(NSExtensionItem *)items[0] userInfo];
 if(![u isKindOfClass:NSDictionary.class] || u.count!=3)return NO;
 NSNumber *v=u[@"mgb.version"];NSUUID *r=u[@"mgb.request"];NSData *n=u[@"mgb.nonce"];
 if(![v isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)v)==CFBooleanGetTypeID() || ![v isEqualToNumber:@1] || ![r isKindOfClass:NSUUID.class] || ![n isKindOfClass:NSData.class] || n.length!=32)return NO;
 *request=[r copy];*nonce=[n copy];return YES;
}
// Deliver user callbacks outside transport queues. Cancellation may replace queued
// success before delivery is claimed; after claim it is one completed local event.
@interface MGBCompletionBox : NSObject
- (instancetype)initWithBlock:(MGBCompletion)block;
- (void)resolve:(MGBStatus)status;
@end
@implementation MGBCompletionBox {
 NSLock *_lock;
 dispatch_queue_t _deliveryQueue;
 MGBCompletion _block;
 MGBStatus _pending;
 BOOL _scheduled,_delivered;
}
- (instancetype)initWithBlock:(MGBCompletion)block {
 if((self=[super init])){_lock=[NSLock new];_block=[block copy];_deliveryQueue=dispatch_queue_create("com.openminis.gecko.handshake.callback",DISPATCH_QUEUE_SERIAL);}return self;
}
- (void)resolve:(MGBStatus)status {
 [_lock lock];
 if(_delivered){[_lock unlock];return;}
 BOOL schedule=!_scheduled;
 if(schedule){_scheduled=YES;_pending=status;}
 else if(_pending==MGBOK && status!=MGBOK)_pending=status;
 [_lock unlock];
 if(schedule)dispatch_async(_deliveryQueue,^{
  [self->_lock lock];MGBCompletion done=self->_block;MGBStatus result=self->_pending;
  self->_delivered=YES;self->_block=nil;[self->_lock unlock];
  if(done)done(result);
 });
}
@end
// Connection does not retain the Host; dropping/cancelling its owner tears it down.
@interface MGBProofExport : NSObject<MGBProofHost>
@property(nonatomic,weak) MGBHost *host;
@end
@implementation MGBProofExport
- (void)mgbProve:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSInteger))reply { MGBHost *h=self.host;if(h)[h mgbProve:r nonce:n reply:reply];else reply(MGBCancelled); }
- (void)mgbCommit:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSInteger))reply { MGBHost *h=self.host;if(h)[h mgbCommit:r nonce:n reply:reply];else reply(MGBCancelled); }
@end
// One reply box per received endpoint request. Queued success can be cancelled
// before delivery is claimed; never invoke an XPC/user reply while on the state queue.
typedef void (^MGBEndpointReply)(NSXPCListenerEndpoint * _Nullable, NSInteger);
@interface MGBEndpointReplyBox : NSObject
- (instancetype)initWithReply:(MGBEndpointReply)reply;
- (void)resolve:(NSXPCListenerEndpoint * _Nullable)endpoint status:(MGBStatus)status;
@end
@implementation MGBEndpointReplyBox {
 NSLock *_lock;
 dispatch_queue_t _deliveryQueue;
 MGBEndpointReply _reply;
 NSXPCListenerEndpoint *_endpoint;
 MGBStatus _status;
 BOOL _scheduled, _delivered;
}
- (instancetype)initWithReply:(MGBEndpointReply)reply {
 if((self=[super init])){_lock=[NSLock new];_reply=[reply copy];_deliveryQueue=dispatch_queue_create("com.openminis.gecko.handshake.endpoint-reply",DISPATCH_QUEUE_SERIAL);}return self;
}
- (void)resolve:(NSXPCListenerEndpoint *)endpoint status:(MGBStatus)status {
 [_lock lock];
 if(_delivered){[_lock unlock];return;}
 BOOL schedule=!_scheduled;
 if(schedule){_scheduled=YES;_endpoint=status==MGBOK?endpoint:nil;_status=status;}
 else if(_status==MGBOK && status!=MGBOK){_status=status;_endpoint=nil;}
 [_lock unlock];
 if(schedule)dispatch_async(_deliveryQueue,^{
  [self->_lock lock];MGBEndpointReply reply=self->_reply;
  NSXPCListenerEndpoint *endpoint=self->_endpoint;MGBStatus status=self->_status;
  self->_delivered=YES;self->_reply=nil;self->_endpoint=nil;[self->_lock unlock];
  if(reply)reply(endpoint,status);
 });
}
@end
// Separate delivery from transport state; a queued success may be replaced by
// cancellation until claimed. No owner is retained by the delivery queue.
@interface MGBLeaseDelivery : NSObject
- (instancetype)initWithCompletion:(MGBTransportCompletion)completion;
- (void)resolveLease:(MGBTransportLease * _Nullable)lease status:(MGBStatus)status;
@end
@implementation MGBLeaseDelivery {
 NSLock *_lock;dispatch_queue_t _deliveryQueue;MGBTransportCompletion _block;
 MGBTransportLease *_value;MGBStatus _status;BOOL _scheduled,_claimed;
}
- (instancetype)initWithCompletion:(MGBTransportCompletion)completion {
 if((self=[super init])){_lock=[NSLock new];_block=[completion copy];_deliveryQueue=dispatch_queue_create("com.openminis.gecko.handoff.delivery",DISPATCH_QUEUE_SERIAL);}return self;
}
- (void)resolveLease:(MGBTransportLease *)lease status:(MGBStatus)status {
 [_lock lock];if(_claimed){[_lock unlock];return;}
 BOOL schedule=!_scheduled;
 if(schedule){_scheduled=YES;_status=status;_value=status==MGBOK?lease:nil;}
 else if(_status==MGBOK && status!=MGBOK){_status=status;_value=nil;}
 [_lock unlock];
 if(schedule)dispatch_async(_deliveryQueue,^{
  [self->_lock lock];MGBTransportCompletion call=self->_block;MGBTransportLease *value=self->_value;MGBStatus status=self->_status;
  self->_claimed=YES;self->_block=nil;self->_value=nil;[self->_lock unlock];
  if(status==MGBOK && (!value || !value.ready)){status=value?[value mgb_status]:MGBTransportError;if(status==MGBOK)status=MGBWrongStage;value=nil;}
  if(call)call(value,status);
 });
}
@end
static uintptr_t MGBConnectionKey(NSXPCConnection *c) { return (uintptr_t)(__bridge void *)c; }
@implementation MGBHost {
 dispatch_queue_t _queue;
 MGBState _state;
 MGBOrder _order;
 NSXPCConnection *_pendingCaller;
 MGBEndpointReplyBox *_endpointReply;
 NSUUID *_request;
 NSData *_nonce;
 __weak NSXPCConnection *_aux;
 NSXPCListener *_listener;
 NSXPCConnection *_owned;
 MGBConnectionEvents *_dataEvents;
 MGBCompletionBox *_completion;
 BOOL _handoffEnabled,_handoffStarted,_handoffConfirmed;
 NSData *_handoffTicket;
 MGBTransportLease *_pendingLease;
 __weak MGBTransportLease *_handoffLease;
 MGBLeaseDelivery *_handoffDelivery;
 MGBTransportTermination _handoffTermination;
}
- (instancetype)initWithCompletion:(MGBCompletion)completion {
 if(!(self=[super init]))return nil;
 uint8_t random[32];
 if(!completion || SecRandomCopyBytes(kSecRandomDefault,sizeof(random),random)!=errSecSuccess || !MGBInit(&_state,MGBNow(),MGBTimeout))return nil;
 _nonce=[NSData dataWithBytes:random length:sizeof(random)];memset(random,0,sizeof(random));_request=[NSUUID UUID];_completion=[[MGBCompletionBox alloc] initWithBlock:completion];
 _queue=dispatch_queue_create("com.openminis.gecko.handshake.host",DISPATCH_QUEUE_SERIAL);
 dispatch_queue_set_specific(_queue,MGBQueueKey,(__bridge void *)self,NULL);
 __weak typeof(self) weak=self;
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)MGBTimeout),_queue,^{MGBHost *h=weak;if(h && h->_state.stage!=MGBReady)[h stop:MGBExpired];});
 return self;
}
- (void)serial:(dispatch_block_t)block {
 if(dispatch_get_specific(MGBQueueKey)==(__bridge void *)self)block();else dispatch_sync(_queue,block);
}
- (void)finish:(MGBStatus)status { [_completion resolve:status]; }
- (void)stop:(MGBStatus)status {
 MGBOrderEnd(&_state,&_order,status);
 MGBTransportLease *lease=_pendingLease?:_handoffLease;_pendingLease=nil;_handoffTicket=nil;
 [lease mgb_closeWithStatus:_state.terminal];[_handoffDelivery resolveLease:nil status:_state.terminal];
 // Detach the sole waiting request before scheduling its result. Never invalidate
 // _pendingCaller or _aux: both are borrowed from the system context.
 MGBEndpointReplyBox *waiting=_endpointReply;_endpointReply=nil;_pendingCaller=nil;
 [waiting resolve:nil status:_state.terminal];
 NSXPCConnection *connection=_owned;_owned=nil;
 [_dataEvents observe:_state.terminal];[_dataEvents setObserver:nil];_dataEvents=nil;
 connection.interruptionHandler=nil;connection.invalidationHandler=nil;connection.exportedObject=nil;
 [connection invalidate];_listener.delegate=nil;[_listener invalidate];_listener=nil;_aux=nil;_nonce=nil;
 [self finish:_state.terminal];
}
- (BOOL)checkTime {
 MGBStatus s=MGBTick(&_state,MGBNow());
 if(s==MGBOK && _owned && _dataEvents.status!=MGBOK)s=_dataEvents.status;
 if(s!=MGBOK){[self stop:s];return NO;}return YES;
}
- (NSArray<NSExtensionItem *> *)initialItems {
 __block NSArray *items=@[];
 [self serial:^{if(self->_nonce){NSExtensionItem *i=[NSExtensionItem new];i.userInfo=@{@"mgb.version":@1,@"mgb.request":self->_request,@"mgb.nonce":self->_nonce};items=@[i];}}];return items;
}
- (BOOL)bindTrustedAuxiliaryConnection:(NSXPCConnection *)c {
 __block BOOL ok=NO;
 [self serial:^{
  if(![self checkTime])return;
  MGBPeer peer=MGBIdentity(c);
  // Retaining the exact pending object prevents pointer-address reuse. A later
  // owner notification must name THAT object and retain the same OS peer identity.
  if(self->_order.waiting && (!self->_pendingCaller || self->_pendingCaller!=c ||
     !MGBPeerEqual(self->_order.requestPeer,MGBIdentity(self->_pendingCaller)))) {
   [self stop:MGBWrongIdentity];return;
  }
  MGBOrderResult r=MGBOrderBind(&self->_state,&self->_order,MGBConnectionKey(c),peer,MGBNow());
  if(r.action==MGBOrderTerminate){[self stop:r.status];return;}
  if(r.action!=MGBOrderBound && r.action!=MGBOrderIssue)return;
  self->_aux=c;self->_pendingCaller=nil;ok=YES;
  if(r.action==MGBOrderIssue)ok=[self issueEndpoint];
 }];return ok;
}
- (BOOL)auxStillBound { NSXPCConnection *a=_aux;return a && MGBPeerEqual(_state.peer,MGBIdentity(a)); }
- (BOOL)issueEndpoint {
 // Called solely on the state queue after BOTH a trusted binding and a request.
 if(![self checkTime])return NO;
 if(_state.stage!=MGBEndpointIssued || !_endpointReply || _listener || ![self auxStillBound] ||
    _order.trustedKey!=MGBConnectionKey(_aux) || _order.requestKey!=_order.trustedKey) {
  [self stop:MGBWrongIdentity];return NO;
 }
 @try {
  _listener=[NSXPCListener anonymousListener];_listener.delegate=self;
  if(!_listener || !_listener.endpoint){[self stop:MGBTransportError];return NO;}
  [_listener resume];[_endpointReply resolve:_listener.endpoint status:MGBOK];return YES;
 } @catch(NSException *exception) { (void)exception;[self stop:MGBTransportError];return NO; }
}
- (void)mgbRequestEndpoint:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSXPCListenerEndpoint *,NSInteger))reply {
 // Capture while still on the original exported-method stack. This is only an
 // untrusted candidate until the context owner supplies its trusted connection.
 NSXPCConnection *caller=NSXPCConnection.currentConnection;
 MGBPeer peer=MGBIdentity(caller);
 MGBEndpointReplyBox *box=[[MGBEndpointReplyBox alloc] initWithReply:reply];
 [self serial:^{
  BOOL requestOK=MGBMatch(r,n,self->_request,self->_nonce);
  BOOL boundOK=!self->_state.peerBound || (caller==self->_aux && [self auxStillBound]);
  MGBOrderResult result=MGBOrderReceive(&self->_state,&self->_order,MGBConnectionKey(caller),peer,requestOK && boundOK,MGBNow());
  if(result.action==MGBOrderReject){[box resolve:nil status:result.status];return;}
  if(result.action==MGBOrderTerminate){[box resolve:nil status:result.status];[self stop:result.status];return;}
  self->_endpointReply=box;
  if(result.action==MGBOrderWait){self->_pendingCaller=caller;return;}
  [self issueEndpoint];
 }];
}
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
 __block BOOL accept=NO;
 [self serial:^{
  if(![self checkTime] || listener!=self->_listener || self->_owned || ![self auxStillBound])return;
  if(MGBStep(&self->_state,MGBAccept,MGBIdentity(connection),YES,MGBNow())!=MGBOK)return;
  self->_owned=connection;MGBProofExport *export=[MGBProofExport new];export.host=self;
  connection.exportedInterface=MGBProofInterface();connection.exportedObject=export;
  __weak typeof(self) weak=self;__weak NSXPCConnection *candidate=connection;
  self->_dataEvents=[[MGBConnectionEvents alloc] initWithConnection:connection];
  [self->_dataEvents setObserver:^(MGBStatus why){MGBHost *h=weak;NSXPCConnection *c=candidate;if(!h)return;[h serial:^{if(c && h->_owned==c)[h stop:why];}];}];
  [connection resume];accept=YES;
 }];return accept;
}
- (void)proof:(NSUUID *)r nonce:(NSData *)n event:(MGBEvent)event caller:(NSXPCConnection *)caller reply:(void (^)(NSInteger))reply {
 __block MGBStatus status=MGBWrongIdentity;
 [self serial:^{
  if(![self checkTime]){status=self->_state.terminal;return;}
  BOOL valid=caller && caller==self->_owned && [self auxStillBound] && MGBMatch(r,n,self->_request,self->_nonce);
  status=MGBStep(&self->_state,event,MGBIdentity(caller),valid,MGBNow());
  if(!valid && caller && caller==self->_owned)[self stop:MGBWrongIdentity];
 }];
 reply(status);
 // Queue the wire reply before the local success notification. Still not a receipt guarantee.
 if(status==MGBOK && event==MGBCommit){__weak typeof(self) weak=self;dispatch_async(_queue,^{MGBHost *h=weak;if(h && h->_state.stage==MGBReady)[h finish:MGBOK];});}
}
- (void)mgbProve:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSInteger))reply { [self proof:r nonce:n event:MGBProve caller:NSXPCConnection.currentConnection reply:reply]; }
- (void)mgbCommit:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSInteger))reply { [self proof:r nonce:n event:MGBCommit caller:NSXPCConnection.currentConnection reply:reply]; }
- (BOOL)enableTransportHandoffWithCompletion:(MGBTransportCompletion)completion termination:(MGBTransportTermination)termination {
 if(!completion || !termination)return NO;
 __block BOOL accepted=NO;
 [self serial:^{
  if(![self checkTime] || self->_state.stage!=MGBWaiting || self->_order.requestSeen || self->_handoffEnabled)return;
  self->_handoffEnabled=YES;self->_handoffDelivery=[[MGBLeaseDelivery alloc] initWithCompletion:completion];
  self->_handoffTermination=[termination copy];accepted=YES;
 }];return accepted;
}
- (void)mgbPrepareTransport:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSData *,NSInteger))reply {
 NSXPCConnection *caller=NSXPCConnection.currentConnection;
 __block NSData *ticket=nil;__block MGBStatus status=MGBWrongIdentity;
 [self serial:^{
  if(![self checkTime]){status=self->_state.terminal;return;}
  if(!caller || caller!=self->_aux || ![self auxStillBound] || !MGBMatch(r,n,self->_request,self->_nonce))return;
  if(!self->_handoffEnabled || self->_handoffStarted || self->_state.stage!=MGBReady || !self->_owned){status=MGBWrongStage;return;}
  uint8_t random[32];
  if(SecRandomCopyBytes(kSecRandomDefault,sizeof(random),random)!=errSecSuccess){status=MGBTransportError;[self stop:status];return;}
  ticket=[NSData dataWithBytes:random length:sizeof(random)];memset(random,0,sizeof(random));
  self->_handoffStarted=YES;
  uint64_t now=MGBNow();if(now>UINT64_MAX-MGBTimeout){ticket=nil;status=MGBExpired;[self stop:status];return;}
  uint64_t deadline=now+MGBTimeout;
  __weak MGBHost *weak=self;MGBTransportTermination ended=self->_handoffTermination;
  MGBTransportLease *lease=[[MGBTransportLease alloc] initAdoptingConnection:self->_owned listener:self->_listener control:caller peer:self->_state.peer role:MGBTransportHost deadline:deadline events:self->_dataEvents closed:^(MGBStatus why){
   MGBHost *h=weak;if(h)[h serial:^{[h stop:why];}];if(ended)ended(why);
  }];
  if(!lease){ticket=nil;status=MGBTransportError;[self stop:status];return;}
  // Transfer under the SAME owner state queue. Dealloc no longer sees a data
  // connection to invalidate after successful delivery of the lease.
  self->_pendingLease=lease;self->_handoffLease=lease;self->_owned=nil;self->_listener=nil;self->_dataEvents=nil;
  self->_handoffTicket=ticket;self->_handoffTermination=nil;status=MGBOK;
 }];reply(ticket,status);
}
- (void)mgbConfirmTransport:(NSUUID *)r nonce:(NSData *)n ticket:(NSData *)ticket reply:(void (^)(NSInteger))reply {
 NSXPCConnection *caller=NSXPCConnection.currentConnection;
 __block MGBStatus status=MGBWrongIdentity;__block MGBTransportLease *ready=nil;
 [self serial:^{
  if(![self checkTime]){status=self->_state.terminal;return;}
  if(!caller || caller!=self->_aux || ![self auxStillBound] || !MGBMatch(r,n,self->_request,self->_nonce))return;
  if(!self->_handoffEnabled || !self->_handoffStarted || self->_handoffConfirmed || !self->_pendingLease){status=MGBWrongStage;return;}
  if(![ticket isKindOfClass:NSData.class] || ticket.length!=32 || self->_handoffTicket.length!=32 ||
     !MGBBytesEqual(ticket.bytes,self->_handoffTicket.bytes,32)){[self stop:MGBWrongIdentity];return;}
  status=[self->_pendingLease mgb_confirmPeerReceiver];
  if(status!=MGBOK){[self stop:status];return;}
  self->_handoffConfirmed=YES;ready=self->_pendingLease;self->_pendingLease=nil;self->_handoffTicket=nil;
 }];
 reply(status); // Control remains Foundation; data may now have a different receiver.
 if(ready)[_handoffDelivery resolveLease:ready status:MGBOK];
}
- (void)cancel { [self serial:^{[self stop:MGBCancelled];}]; }
- (void)dealloc {
 if(!_handoffConfirmed){[_pendingLease close];[_handoffDelivery resolveLease:nil status:MGBCancelled];}
 [_endpointReply resolve:nil status:MGBCancelled];[_completion resolve:MGBCancelled];
 _owned.interruptionHandler=nil;_owned.invalidationHandler=nil;_owned.exportedObject=nil;[_owned invalidate];_listener.delegate=nil;[_listener invalidate];
}
@end

@implementation MGBClient {
 dispatch_queue_t _queue;
 MGBState _state;
 NSUUID *_request;
 NSData *_nonce;
 __weak NSXPCConnection *_aux;
 NSXPCConnection *_owned;
 MGBConnectionEvents *_dataEvents;
 MGBCompletionBox *_completion;
 BOOL _started;
 BOOL _handoffActive,_handoffPublished;
 uint64_t _handoffDeadline;
 MGBLeaseDelivery *_handoffDelivery;
 MGBTransportLease *_pendingLease;
 __weak MGBTransportLease *_handoffLease;
}
- (instancetype)initWithInitialItems:(NSArray *)items trustedAuxiliaryConnection:(NSXPCConnection *)c completion:(MGBCompletion)completion {
 if(!(self=[super init]))return nil;
 NSUUID *request=nil;NSData *nonce=nil;
 if(!completion || !MGBDecodeInitialItems(items,&request,&nonce) || !MGBInit(&_state,MGBNow(),MGBTimeout) || MGBBind(&_state,MGBIdentity(c),MGBNow())!=MGBOK)return nil;
 _request=request;_nonce=nonce;_aux=c;_completion=[[MGBCompletionBox alloc] initWithBlock:completion];
 _queue=dispatch_queue_create("com.openminis.gecko.handshake.client",DISPATCH_QUEUE_SERIAL);
 dispatch_queue_set_specific(_queue,MGBQueueKey,(__bridge void *)self,NULL);
 __weak typeof(self) weak=self;
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)MGBTimeout),_queue,^{MGBClient *v=weak;if(v && v->_state.stage!=MGBReady)[v stop:MGBExpired];});
 return self;
}
- (void)serial:(dispatch_block_t)b { if(dispatch_get_specific(MGBQueueKey)==(__bridge void *)self)b();else dispatch_sync(_queue,b); }
- (void)finish:(MGBStatus)s { [_completion resolve:s]; }
- (void)stop:(MGBStatus)s {
 MGBStop(&_state,s);
 MGBTransportLease *lease=_pendingLease?:_handoffLease;_pendingLease=nil;
 [lease mgb_closeWithStatus:_state.terminal];[_handoffDelivery resolveLease:nil status:_state.terminal];
 NSXPCConnection *c=_owned;_owned=nil;
 [_dataEvents observe:_state.terminal];[_dataEvents setObserver:nil];_dataEvents=nil;
 c.interruptionHandler=nil;c.invalidationHandler=nil;[c invalidate];_nonce=nil;_aux=nil;
 [self finish:_state.terminal];
}
- (BOOL)validTimeAndAux {
 MGBStatus s=MGBTick(&_state,MGBNow());
 if(s==MGBOK && _owned && _dataEvents.status!=MGBOK)s=_dataEvents.status;
 if(s!=MGBOK){[self stop:s];return NO;}
 if(!_aux || !MGBPeerEqual(_state.peer,MGBIdentity(_aux))){[self stop:MGBWrongIdentity];return NO;}return YES;
}
- (void)start {
 [self serial:^{
  if(self->_started || ![self validTimeAndAux])return;
  self->_started=YES;
  @try {
  if(MGBStep(&self->_state,MGBIssue,MGBIdentity(self->_aux),YES,MGBNow())!=MGBOK){[self stop:MGBWrongStage];return;}
  __weak typeof(self) weak=self;
  id<MGBAuxiliaryHost> proxy=[self->_aux remoteObjectProxyWithErrorHandler:^(NSError *error){(void)error;MGBClient *v=weak;if(v)[v serial:^{[v stop:MGBTransportError];}];}];
  if(!proxy){[self stop:MGBTransportError];return;}
  [proxy mgbRequestEndpoint:self->_request nonce:self->_nonce reply:^(NSXPCListenerEndpoint *endpoint,NSInteger status){
   MGBClient *v=weak;if(!v)return;
   [v serial:^{
    if(v->_state.stage!=MGBEndpointIssued || ![v validTimeAndAux])return;
    if(status!=MGBOK || ![endpoint isKindOfClass:NSXPCListenerEndpoint.class]){[v stop:MGBTransportError];return;}
    [v connectEndpoint:endpoint];
   }];
  }];
  } @catch(NSException *exception) { (void)exception; [self stop:MGBTransportError]; }
 }];
}
- (void)connectEndpoint:(NSXPCListenerEndpoint *)endpoint {
 if(_owned){[self stop:MGBWrongStage];return;}
 NSXPCConnection *connection=nil;
 @try { connection=[[NSXPCConnection alloc] initWithListenerEndpoint:endpoint]; }
 @catch(NSException *exception) { (void)exception; [self stop:MGBTransportError]; return; }
 if(!connection){[self stop:MGBTransportError];return;}
 _owned=connection;connection.remoteObjectInterface=MGBProofInterface();
 __weak typeof(self) weak=self;__weak NSXPCConnection *candidate=connection;
 _dataEvents=[[MGBConnectionEvents alloc] initWithConnection:connection];
 [_dataEvents setObserver:^(MGBStatus why){MGBClient *v=weak;NSXPCConnection *c=candidate;if(v)[v serial:^{if(c && v->_owned==c)[v stop:why];}];}];
 MGBConnectionEvents *events=_dataEvents;
 void (^lost)(void)=^{[events observe:MGBTransportError];};
 [connection resume];
 id<MGBProofHost> proxy=[connection remoteObjectProxyWithErrorHandler:^(NSError *error){(void)error;lost();}];
 if(!proxy){[self stop:MGBTransportError];return;}
 [proxy mgbProve:_request nonce:_nonce reply:^(NSInteger status){
  MGBClient *v=weak;NSXPCConnection *c=candidate;if(!v)return;
  [v serial:^{
   if(v->_state.stage!=MGBEndpointIssued || v->_owned!=c || ![v validTimeAndAux])return;
   if(status!=MGBOK || MGBStep(&v->_state,MGBAccept,MGBIdentity(c),YES,MGBNow())!=MGBOK || MGBStep(&v->_state,MGBProve,MGBIdentity(c),YES,MGBNow())!=MGBOK){[v stop:MGBWrongIdentity];return;}
   id<MGBProofHost> confirmed=nil;
   @try {
   confirmed=[c remoteObjectProxyWithErrorHandler:^(NSError *error){(void)error;lost();}];
   if(!confirmed){[v stop:MGBTransportError];return;}
   [confirmed mgbCommit:v->_request nonce:v->_nonce reply:^(NSInteger status2){
    MGBClient *u=weak;NSXPCConnection *d=candidate;if(!u)return;
    [u serial:^{
     if(u->_state.stage!=MGBProved || u->_owned!=d || ![u validTimeAndAux])return;
     if(status2!=MGBOK || MGBStep(&u->_state,MGBCommit,MGBIdentity(d),YES,MGBNow())!=MGBOK){[u stop:MGBTransportError];return;}
     [u finish:MGBOK];
    }];
   }];
   } @catch(NSException *exception) { (void)exception; [v stop:MGBTransportError]; }
  }];
 }];
}
- (BOOL)handoffCurrent {
 if(!_handoffActive || _handoffPublished || _state.stage!=MGBReady)return NO;
 if(MGBNow()>=_handoffDeadline){[self stop:MGBExpired];return NO;}
 return [self validTimeAndAux];
}
- (void)handoffOnQueue:(dispatch_queue_t)queue installer:(MGBReceiverInstaller)installer completion:(MGBTransportCompletion)completion termination:(MGBTransportTermination)termination {
 if(!queue || !installer || !completion || !termination){if(completion)completion(nil,MGBBadInput);return;}
 MGBLeaseDelivery *delivery=[[MGBLeaseDelivery alloc] initWithCompletion:completion];
 [self serial:^{
  if(self->_handoffActive || self->_state.stage!=MGBReady || !self->_owned || ![self validTimeAndAux]){[delivery resolveLease:nil status:MGBWrongStage];return;}
  uint64_t now=MGBNow();if(now>UINT64_MAX-MGBTimeout){[delivery resolveLease:nil status:MGBExpired];return;}
  self->_handoffActive=YES;self->_handoffDeadline=now+MGBTimeout;self->_handoffDelivery=delivery;
  __weak MGBClient *weak=self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)MGBTimeout),self->_queue,^{MGBClient *c=weak;if(c && c->_handoffActive && !c->_handoffPublished)[c stop:MGBExpired];});
  @try {
   id<MGBTransportControlHost> proxy=[self->_aux remoteObjectProxyWithErrorHandler:^(NSError *error){(void)error;MGBClient *c=weak;if(c)[c serial:^{if(!c->_handoffPublished)[c stop:MGBTransportError];}];}];
   if(!proxy){[self stop:MGBTransportError];return;}
   [proxy mgbPrepareTransport:self->_request nonce:self->_nonce reply:^(NSData *ticket,NSInteger status){
    MGBClient *c=weak;if(!c)return;
    [c serial:^{
     if(![c handoffCurrent])return;
     if(status!=MGBOK || ![ticket isKindOfClass:NSData.class] || ticket.length!=32 || c->_pendingLease){[c stop:MGBTransportError];return;}
     [c installHandoffWithTicket:[ticket copy] queue:queue installer:installer termination:termination];
    }];
   }];
  } @catch(NSException *exception){(void)exception;[self stop:MGBTransportError];}
 }];
}
- (void)installHandoffWithTicket:(NSData *)ticket queue:(dispatch_queue_t)queue installer:(MGBReceiverInstaller)installer termination:(MGBTransportTermination)termination {
 // Called only after this Client received commit, and then the Host's prepare ticket.
 __weak MGBClient *weak=self;
 MGBTransportLease *lease=[[MGBTransportLease alloc] initAdoptingConnection:_owned listener:nil control:_aux peer:_state.peer role:MGBTransportChild deadline:_handoffDeadline events:_dataEvents closed:^(MGBStatus why){
  MGBClient *c=weak;if(c)[c serial:^{[c stop:why];}];termination(why);
 }];
 if(!lease){[self stop:MGBTransportError];return;}
 _pendingLease=lease;_handoffLease=lease;_owned=nil;_dataEvents=nil;
 __weak MGBTransportLease *weakLease=lease;
 [lease mgb_installOnQueue:queue installer:installer completion:^(MGBStatus status){
  MGBClient *c=weak;MGBTransportLease *l=weakLease;
  if(!c){[l close];return;}
  [c serial:^{
   if(![c handoffCurrent] || c->_pendingLease!=l)return;
   if(status!=MGBOK || [l mgb_status]!=MGBOK){[c stop:status==MGBOK?MGBTransportError:status];return;}
   // Receiver installation has finished locally. Confirmation travels over the
   // still-Foundation CONTROL channel, never the switched data connection.
   @try {
    id<MGBTransportControlHost> proxy=[c->_aux remoteObjectProxyWithErrorHandler:^(NSError *error){(void)error;MGBClient *v=weak;if(v)[v serial:^{if(!v->_handoffPublished)[v stop:MGBTransportError];}];}];
    if(!proxy){[c stop:MGBTransportError];return;}
    [proxy mgbConfirmTransport:c->_request nonce:c->_nonce ticket:ticket reply:^(NSInteger answer){
     MGBClient *v=weak;MGBTransportLease *dataLease=weakLease;if(!v){[dataLease close];return;}
     [v serial:^{
      if(![v handoffCurrent] || v->_pendingLease!=dataLease)return;
      if(answer!=MGBOK){[v stop:MGBTransportError];return;}
      MGBStatus r=[dataLease mgb_confirmPeerReceiver];if(r!=MGBOK){[v stop:r];return;}
      v->_handoffPublished=YES;v->_pendingLease=nil;
      [v->_handoffDelivery resolveLease:dataLease status:MGBOK];
     }];
    }];
   } @catch(NSException *exception){(void)exception;[c stop:MGBTransportError];}
  }];
 }];
}
- (void)cancel { [self serial:^{[self stop:MGBCancelled];}]; }
- (void)dealloc {
 if(!_handoffPublished){[_pendingLease close];[_handoffDelivery resolveLease:nil status:MGBCancelled];}
 [_completion resolve:MGBCancelled];_owned.interruptionHandler=nil;_owned.invalidationHandler=nil;[_owned invalidate];
}
@end
