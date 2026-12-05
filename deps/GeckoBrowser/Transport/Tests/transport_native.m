// Foundation-native fixture. Real same-process XPC; installer is a test receiver,
// NOT Gecko/libxpc and NOT an iOS extension. No private APIs or introspection.
#import "MGBHandshake.h"
#define MGB_NATIVE_PROGRAM "transport_native"
#include "MGBNativeTestTrace.h"
#import "MGBTransportLeaseInternal.h"
#import <Foundation/Foundation.h>
#include <assert.h>
#include <time.h>
static uint64_t TNow(void){struct timespec t;assert(clock_gettime(CLOCK_MONOTONIC,&t)==0);return(uint64_t)t.tv_sec*NSEC_PER_SEC+t.tv_nsec;}
static void TWait(dispatch_semaphore_t s){assert(dispatch_semaphore_wait(s,dispatch_time(DISPATCH_TIME_NOW,12*NSEC_PER_SEC))==0);}
@interface TReceipt:NSObject
@property(nonatomic,strong) dispatch_semaphore_t signal;
@property(nonatomic,readonly) NSUInteger count;
@property(nonatomic,readonly) MGBStatus status;
@property(nonatomic,readonly) MGBTransportLease *lease;
- (void)record:(MGBTransportLease *)lease status:(MGBStatus)status;
- (void)releaseLease;
@end
@implementation TReceipt{NSLock *_lock;NSUInteger _count;MGBStatus _status;MGBTransportLease *_lease;}
- (instancetype)init{if((self=[super init])){_lock=[NSLock new];_signal=dispatch_semaphore_create(0);}return self;}
- (void)record:(MGBTransportLease *)lease status:(MGBStatus)s{[_lock lock];_count++;assert(_count==1);_lease=lease;_status=s;[_lock unlock];dispatch_semaphore_signal(_signal);}
- (NSUInteger)count{[_lock lock];NSUInteger c=_count;[_lock unlock];return c;}
- (MGBStatus)status{[_lock lock];MGBStatus s=_status;[_lock unlock];return s;}
- (MGBTransportLease *)lease{[_lock lock];MGBTransportLease *l=_lease;[_lock unlock];return l;}
- (void)releaseLease{[_lock lock];_lease=nil;[_lock unlock];}
@end
@protocol TControl<MGBTransportControlHost>
- (void)warmup:(void (^)(void))reply;
@end
@protocol TData<NSObject>
- (void)echo:(NSNumber *)n reply:(void (^)(NSNumber *value))reply;
@end
@interface TReceiver:NSObject<TData>@end
@implementation TReceiver
- (void)echo:(NSNumber *)n reply:(void (^)(NSNumber *))reply{reply(n);}
@end
@interface TBridge:NSObject<TControl>
@property(nonatomic,weak) MGBHost *host;
@property(nonatomic) BOOL corruptTicket;
@property(nonatomic,strong) dispatch_semaphore_t prepared;
@end
@implementation TBridge
- (instancetype)init{
 if((self=[super init])){
  _prepared=dispatch_semaphore_create(0);
  MGBNativeRequire(_prepared!=NULL,"bridge_prepared_allocation");
 }
 return self;
}
- (void)warmup:(void (^)(void))reply{reply();}
- (void)mgbRequestEndpoint:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSXPCListenerEndpoint *,NSInteger))reply{[self.host mgbRequestEndpoint:r nonce:n reply:reply];}
- (void)mgbPrepareTransport:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSData *,NSInteger))reply{
 dispatch_semaphore_t prepared=self.prepared;
 MGBNativeRequire(prepared!=NULL,"bridge_prepared_missing");
 [self.host mgbPrepareTransport:r nonce:n reply:^(NSData *ticket,NSInteger s){
  if(self.corruptTicket && ticket){NSMutableData *bad=[ticket mutableCopy];((uint8_t *)bad.mutableBytes)[0]^=1;reply(bad,s);}else reply(ticket,s);
  dispatch_semaphore_signal(prepared);
 }];
}
- (void)mgbConfirmTransport:(NSUUID *)r nonce:(NSData *)n ticket:(NSData *)ticket reply:(void (^)(NSInteger))reply{[self.host mgbConfirmTransport:r nonce:n ticket:ticket reply:reply];}
@end
@interface TListener:NSObject<NSXPCListenerDelegate>
@property(nonatomic,weak) MGBHost *host;
@property(nonatomic,strong) NSXPCConnection *accepted;
@property(nonatomic,strong) TBridge *bridge;
@property(nonatomic) BOOL bindToHost;
@end
@implementation TListener
- (BOOL)listener:(NSXPCListener *)l shouldAcceptNewConnection:(NSXPCConnection *)c{
 (void)l;if(self.accepted)return NO;self.accepted=c;
 if(self.bindToHost && ![self.host bindTrustedAuxiliaryConnection:c])return NO;
 c.exportedInterface=[NSXPCInterface interfaceWithProtocol:@protocol(TControl)];c.exportedObject=self.bridge;[c resume];return YES;
}
@end
// Tracker is released in ivar destruction, after superclass dealloc code ran.
@interface TDeathTracker:NSObject
@property(nonatomic,strong) dispatch_semaphore_t destroyed;
@end
@implementation TDeathTracker
- (void)dealloc{dispatch_semaphore_signal(_destroyed);}
@end
@interface TTrackedHost:MGBHost
@property(nonatomic,strong) TDeathTracker *tracker;
@end
@implementation TTrackedHost @end
@interface TTrackedClient:MGBClient
@property(nonatomic,strong) TDeathTracker *tracker;
@end
@implementation TTrackedClient @end
@interface TFixture:NSObject
@property(nonatomic,strong) MGBHost *host;
@property(nonatomic,strong) MGBClient *client;
@property(nonatomic,strong) NSXPCListener *listener;
@property(nonatomic,strong) NSXPCConnection *aux;
@property(nonatomic,strong) TListener *delegate;
@property(nonatomic,strong) TReceipt *hostReady,*clientReady,*hostTransfer,*clientTransfer,*hostEnd,*clientEnd;
@property(nonatomic,copy) NSArray *items;
- (instancetype)initOptIn:(BOOL)optIn;
- (void)warmup;
- (void)close;
@end
@implementation TFixture
- (instancetype)initOptIn:(BOOL)optIn{
 if(!(self=[super init]))return nil;
 _hostReady=[TReceipt new];_clientReady=[TReceipt new];_hostTransfer=[TReceipt new];_clientTransfer=[TReceipt new];_hostEnd=[TReceipt new];_clientEnd=[TReceipt new];
 TReceipt *hr=_hostReady,*cr=_clientReady,*ht=_hostTransfer,*he=_hostEnd;
 _host=[[TTrackedHost alloc]initWithCompletion:^(MGBStatus s){[hr record:nil status:s];}];assert(_host);
 if(optIn)assert([_host enableTransportHandoffWithCompletion:^(MGBTransportLease *l,MGBStatus s){[ht record:l status:s];} termination:^(MGBStatus s){[he record:nil status:s];}]);
 _items=_host.initialItems;_delegate=[TListener new];_delegate.host=_host;_delegate.bindToHost=YES;_delegate.bridge=[TBridge new];_delegate.bridge.host=_host;assert(_delegate.bridge.prepared);
 _listener=[NSXPCListener anonymousListener];_listener.delegate=_delegate;[_listener resume];
 _aux=[[NSXPCConnection alloc]initWithListenerEndpoint:_listener.endpoint];_aux.remoteObjectInterface=[NSXPCInterface interfaceWithProtocol:@protocol(TControl)];[_aux resume];[self warmup];
 _client=[[TTrackedClient alloc]initWithInitialItems:_items trustedAuxiliaryConnection:_aux completion:^(MGBStatus s){[cr record:nil status:s];}];assert(_client);[_client start];TWait(cr.signal);TWait(hr.signal);assert(cr.status==MGBOK && hr.status==MGBOK);return self;
}
- (void)warmup{dispatch_semaphore_t done=dispatch_semaphore_create(0);id<TControl> proxy=[_aux remoteObjectProxyWithErrorHandler:^(NSError *e){(void)e;abort();}];[proxy warmup:^{dispatch_semaphore_signal(done);}];TWait(done);}
- (void)close{[_client cancel];[_host cancel];[_clientTransfer.lease close];[_hostTransfer.lease close];[_aux invalidate];[_delegate.accepted invalidate];[_listener invalidate];_delegate.accepted=nil;}
- (void)dealloc{[_client cancel];[_host cancel];[_clientTransfer.lease close];[_hostTransfer.lease close];[_aux invalidate];[_delegate.accepted invalidate];[_listener invalidate];}
@end
static MGBReceiverInstaller installTestReceiver(void){return ^(NSXPCConnection *data,void (^installed)(BOOL),MGBTransportTermination ended){(void)ended;data.exportedInterface=[NSXPCInterface interfaceWithProtocol:@protocol(TData)];data.exportedObject=[TReceiver new];installed(YES);};}
static void startHandoff(TFixture *f,MGBReceiverInstaller installer,dispatch_queue_t queue){TReceipt *ready=f.clientTransfer,*end=f.clientEnd;[f.client handoffOnQueue:queue installer:installer completion:^(MGBTransportLease *l,MGBStatus s){[ready record:l status:s];} termination:^(MGBStatus s){[end record:nil status:s];}];}
static void echo(TFixture *f){
 dispatch_semaphore_t remote=dispatch_semaphore_create(0),issued=dispatch_semaphore_create(0);
 [f.hostTransfer.lease performDataOperationOnQueue:dispatch_get_global_queue(QOS_CLASS_DEFAULT,0) operation:^(NSXPCConnection *data){
  data.remoteObjectInterface=[NSXPCInterface interfaceWithProtocol:@protocol(TData)];id<TData> p=[data remoteObjectProxyWithErrorHandler:^(NSError *error){(void)error;abort();}];[p echo:@73 reply:^(NSNumber *value){assert([value isEqualToNumber:@73]);dispatch_semaphore_signal(remote);}];
 } completion:^(MGBStatus s){assert(s==MGBOK);dispatch_semaphore_signal(issued);}];TWait(issued);TWait(remote);
}
static void completeThenUse(BOOL dropOwners){
 TFixture *f=[[TFixture alloc]initOptIn:YES];assert(f.hostTransfer.count==0 && f.clientTransfer.count==0);
 startHandoff(f,installTestReceiver(),dispatch_get_global_queue(QOS_CLASS_DEFAULT,0));TWait(f.clientTransfer.signal);TWait(f.hostTransfer.signal);
 assert(f.hostTransfer.status==MGBOK && f.clientTransfer.status==MGBOK);assert(f.hostTransfer.lease.ready && f.clientTransfer.lease.ready);
 if(dropOwners){
  dispatch_semaphore_t hd=dispatch_semaphore_create(0),cd=dispatch_semaphore_create(0);
  @autoreleasepool {
   TDeathTracker *h=[TDeathTracker new],*c=[TDeathTracker new];h.destroyed=hd;c.destroyed=cd;
   ((TTrackedHost *)f.host).tracker=h;((TTrackedClient *)f.client).tracker=c;
  }
  __weak MGBHost *oldHost=f.host;__weak MGBClient *oldClient=f.client;
  @autoreleasepool {f.host=nil;f.client=nil;}
  TWait(hd);TWait(cd);assert(!oldHost && !oldClient);
 }
 echo(f);[f warmup];assert(f.hostTransfer.count==1 && f.clientTransfer.count==1);[f close];
 MGBNativePass(dropOwners?"PASS transport_lease_survives_original_owner_release":"PASS transport_real_control_then_data_roundtrip");
}
static void deferredInstall(BOOL cancel){
 TFixture *f=[[TFixture alloc]initOptIn:YES];dispatch_semaphore_t entered=dispatch_semaphore_create(0);__block void (^finish)(BOOL)=nil;
 startHandoff(f,^(NSXPCConnection *data,void (^done)(BOOL),MGBTransportTermination ended){(void)ended;data.exportedInterface=[NSXPCInterface interfaceWithProtocol:@protocol(TData)];data.exportedObject=[TReceiver new];finish=[done copy];dispatch_semaphore_signal(entered);},dispatch_get_global_queue(QOS_CLASS_DEFAULT,0));
 TWait(entered);assert(f.hostTransfer.count==0 && f.clientTransfer.count==0); // Host handshake Ready was NOT data Ready.
 if(cancel){[f.client cancel];TWait(f.clientTransfer.signal);assert(f.clientTransfer.status==MGBCancelled && !f.clientTransfer.lease);}
 finish(YES);finish(YES);finish=nil;
 if(!cancel){TWait(f.clientTransfer.signal);TWait(f.hostTransfer.signal);assert(f.hostTransfer.status==MGBOK && f.clientTransfer.status==MGBOK);echo(f);}
 [f warmup];[f close];MGBNativePass(cancel?"PASS transport_cancel_install_late_success_cannot_publish":"PASS transport_host_waits_for_receiver_install_ack");
}
static void wrongTicket(void){
 TFixture *f=[[TFixture alloc]initOptIn:YES];f.delegate.bridge.corruptTicket=YES;
 startHandoff(f,installTestReceiver(),dispatch_get_global_queue(QOS_CLASS_DEFAULT,0));TWait(f.hostTransfer.signal);TWait(f.clientTransfer.signal);
 assert(f.hostTransfer.status==MGBWrongIdentity && f.clientTransfer.status!=MGBOK);assert(!f.hostTransfer.lease && !f.clientTransfer.lease);[f warmup];[f close];MGBNativePass("PASS transport_wrong_ticket_refused");
}
static void installerFailure(BOOL throwing){
 TFixture *f=[[TFixture alloc]initOptIn:YES];
 startHandoff(f,^(NSXPCConnection *data,void (^done)(BOOL),MGBTransportTermination ended){(void)data;(void)ended;if(throwing)@throw [NSException exceptionWithName:@"FixtureInstallFailure" reason:@"fixture" userInfo:nil];done(NO);},dispatch_get_global_queue(QOS_CLASS_DEFAULT,0));
 TWait(f.clientTransfer.signal);TWait(f.hostTransfer.signal);assert(f.clientTransfer.status!=MGBOK && f.hostTransfer.status!=MGBOK);[f warmup];[f close];MGBNativePass(throwing?"PASS transport_installer_exception_closes_lease":"PASS transport_installer_failure_closes_lease");
}
static void requireOptInAndPeer(void){
 TFixture *f=[[TFixture alloc]initOptIn:NO];TReceipt *rejected=[TReceipt new];
 [f.client handoffOnQueue:dispatch_get_global_queue(QOS_CLASS_DEFAULT,0) installer:installTestReceiver() completion:^(MGBTransportLease *l,MGBStatus s){[rejected record:l status:s];} termination:^(MGBStatus s){(void)s;}];
 TWait(rejected.signal);assert(rejected.status!=MGBOK && !rejected.lease);assert(f.hostTransfer.count==0);[f warmup];[f close];MGBNativePass("PASS transport_requires_host_opt_in");
}
static void duplicateHandoff(void){
 TFixture *f=[[TFixture alloc]initOptIn:YES];startHandoff(f,installTestReceiver(),dispatch_get_global_queue(QOS_CLASS_DEFAULT,0));TWait(f.clientTransfer.signal);TWait(f.hostTransfer.signal);
 TReceipt *duplicate=[TReceipt new];[f.client handoffOnQueue:dispatch_get_global_queue(QOS_CLASS_DEFAULT,0) installer:installTestReceiver() completion:^(MGBTransportLease *l,MGBStatus s){[duplicate record:l status:s];} termination:^(MGBStatus s){(void)s;}];
 TWait(duplicate.signal);assert(duplicate.status==MGBWrongStage && !duplicate.lease);echo(f);[f close];MGBNativePass("PASS transport_duplicate_handoff_no_replay");
}
static void queuedDataClose(void){
 TFixture *f=[[TFixture alloc]initOptIn:YES];startHandoff(f,installTestReceiver(),dispatch_get_global_queue(QOS_CLASS_DEFAULT,0));TWait(f.clientTransfer.signal);TWait(f.hostTransfer.signal);
 dispatch_queue_t q=dispatch_queue_create("fixture.data.operation.blocked",DISPATCH_QUEUE_SERIAL);dispatch_suspend(q);dispatch_semaphore_t done=dispatch_semaphore_create(0);__block BOOL ran=NO;
 [f.hostTransfer.lease performDataOperationOnQueue:q operation:^(NSXPCConnection *data){(void)data;ran=YES;} completion:^(MGBStatus s){assert(s!=MGBOK);dispatch_semaphore_signal(done);}];
 [f.hostTransfer.lease close];dispatch_resume(q);TWait(done);assert(!ran);[f warmup];[f close];MGBNativePass("PASS transport_close_prevents_unclaimed_data_operation");
}
static void confirmedThenRequestCancel(void){
 TFixture *f=[[TFixture alloc]initOptIn:YES];startHandoff(f,installTestReceiver(),dispatch_get_global_queue(QOS_CLASS_DEFAULT,0));TWait(f.clientTransfer.signal);TWait(f.hostTransfer.signal);
 [f.host cancel];TWait(f.hostEnd.signal);assert(!f.hostTransfer.lease.ready);[f warmup];[f close];MGBNativePass("PASS transport_request_cancel_closes_transferred_data_not_aux");
}
// Test-only direct lease harness. These are real NSXPC objects, but explicitly
// invoking a saved Foundation handler simulates a selected/in-flight callback.
@interface TPair:NSObject
@property(nonatomic,strong) NSXPCListener *listener;
@property(nonatomic,strong) TListener *delegate;
@property(nonatomic,strong) NSXPCConnection *connection;
@property(nonatomic,strong) MGBConnectionEvents *events;
@end
@implementation TPair
- (instancetype)init{
 if(!(self=[super init]))return nil;
 _delegate=[TListener new];_delegate.bridge=[TBridge new];_delegate.bindToHost=NO;
 _listener=[NSXPCListener anonymousListener];_listener.delegate=_delegate;[_listener resume];
 _connection=[[NSXPCConnection alloc]initWithListenerEndpoint:_listener.endpoint];_connection.remoteObjectInterface=[NSXPCInterface interfaceWithProtocol:@protocol(TControl)];
 _events=[[MGBConnectionEvents alloc]initWithConnection:_connection];[_connection resume];
 dispatch_semaphore_t done=dispatch_semaphore_create(0);id<TControl> proxy=[_connection remoteObjectProxyWithErrorHandler:^(NSError *e){(void)e;abort();}];[proxy warmup:^{dispatch_semaphore_signal(done);}];TWait(done);return self;
}
- (void)dealloc{[_events setObserver:nil];[_connection invalidate];[_delegate.accepted invalidate];[_listener invalidate];}
@end
static MGBPeer TPeer(NSXPCConnection *c){return(MGBPeer){c.processIdentifier,c.effectiveUserIdentifier,c.effectiveGroupIdentifier,(uint32_t)c.auditSessionIdentifier};}
static void noAuxLease(void){
 TPair *control=[TPair new];TReceipt *end=[TReceipt new];
 MGBTransportLease *l=[[MGBTransportLease alloc]initAdoptingConnection:control.connection listener:nil control:control.connection peer:TPeer(control.connection) role:MGBTransportHost deadline:TNow()+NSEC_PER_SEC events:control.events closed:^(MGBStatus s){[end record:nil status:s];}];
 assert(!l && end.count==0);MGBNativePass("PASS transport_system_aux_cannot_be_adopted");
}
static void oldEventBeforeAdoption(void){
 TPair *data=[TPair new],*control=[TPair new];dispatch_semaphore_t entered=dispatch_semaphore_create(0),release=dispatch_semaphore_create(0),finished=dispatch_semaphore_create(0);
 [data.events setObserver:^(MGBStatus reason){assert(reason==MGBTransportError);dispatch_semaphore_signal(entered);TWait(release);dispatch_semaphore_signal(finished);}];
 dispatch_block_t oldHandler=[data.connection.invalidationHandler copy];assert(oldHandler);oldHandler();TWait(entered);
 // Observer waits elsewhere; the death latch MUST already be visible synchronously.
 MGBTransportLease *l=[[MGBTransportLease alloc]initAdoptingConnection:data.connection listener:nil control:control.connection peer:TPeer(data.connection) role:MGBTransportHost deadline:TNow()+NSEC_PER_SEC events:data.events closed:^(MGBStatus s){(void)s;abort();}];
 assert(!l);dispatch_semaphore_signal(release);TWait(finished);[data.events setObserver:nil];MGBNativePass("PASS transport_observed_old_error_blocks_adoption");
}
static void oldEventAfterAdoption(void){
 TPair *data=[TPair new],*control=[TPair new];TReceipt *end=[TReceipt new];dispatch_block_t saved=[data.connection.invalidationHandler copy];assert(saved);
 MGBTransportLease *l=[[MGBTransportLease alloc]initAdoptingConnection:data.connection listener:nil control:control.connection peer:TPeer(data.connection) role:MGBTransportHost deadline:TNow()+NSEC_PER_SEC events:data.events closed:^(MGBStatus s){[end record:nil status:s];}];assert(l);
 assert(!l.ready);assert([l mgb_confirmPeerReceiver]==MGBOK);saved(); // A handler selected before handoff now executes.
 TWait(end.signal);assert(end.status==MGBTransportError && !l.ready && end.count==1);saved();[l close];assert(end.count==1);MGBNativePass("PASS transport_inflight_old_handler_reaches_new_owner");
}
static void absoluteInstallDeadline(void){
 TPair *data=[TPair new],*control=[TPair new];TReceipt *end=[TReceipt new];dispatch_queue_t q=dispatch_queue_create("fixture.late.installer",DISPATCH_QUEUE_SERIAL);dispatch_suspend(q);
 uint64_t deadline=TNow()+250*NSEC_PER_MSEC;
 MGBTransportLease *l=[[MGBTransportLease alloc]initAdoptingConnection:data.connection listener:nil control:control.connection peer:TPeer(data.connection) role:MGBTransportChild deadline:deadline events:data.events closed:^(MGBStatus s){[end record:nil status:s];}];assert(l);
 dispatch_semaphore_t afterDeadline=dispatch_semaphore_create(0),done=dispatch_semaphore_create(0),drained=dispatch_semaphore_create(0);__block BOOL installed=NO;
 [l mgb_installOnQueue:q installer:^(NSXPCConnection *c,void(^ack)(BOOL),MGBTransportTermination ended){(void)c;(void)ended;installed=YES;ack(YES);} completion:^(MGBStatus s){assert(s==MGBExpired);dispatch_semaphore_signal(done);}];
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,400*NSEC_PER_MSEC),dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{dispatch_semaphore_signal(afterDeadline);});TWait(afterDeadline);
 assert(TNow()>=deadline);dispatch_resume(q);dispatch_async(q,^{dispatch_semaphore_signal(drained);});TWait(drained);TWait(done);TWait(end.signal);assert(!installed && !l.ready);MGBNativePass("PASS transport_absolute_deadline_blocks_late_installer");
}
static void directPrematureUse(void){
 TPair *data=[TPair new],*control=[TPair new];TReceipt *end=[TReceipt new];
 MGBTransportLease *l=[[MGBTransportLease alloc]initAdoptingConnection:data.connection listener:nil control:control.connection peer:TPeer(data.connection) role:MGBTransportChild deadline:TNow()+NSEC_PER_SEC events:data.events closed:^(MGBStatus s){[end record:nil status:s];}];assert(l);
 assert([l mgb_confirmPeerReceiver]==MGBWrongStage);dispatch_semaphore_t done=dispatch_semaphore_create(0);__block BOOL ran=NO;
 [l performDataOperationOnQueue:dispatch_get_global_queue(QOS_CLASS_DEFAULT,0) operation:^(NSXPCConnection *c){(void)c;ran=YES;} completion:^(MGBStatus s){assert(s==MGBWrongStage);dispatch_semaphore_signal(done);}];TWait(done);assert(!ran);[l close];TWait(end.signal);MGBNativePass("PASS transport_no_data_before_install_and_control_confirmation");
}
static void receiverEndsAfterReady(void){
 TFixture *f=[[TFixture alloc]initOptIn:YES];__block MGBTransportTermination receiverEnded=nil;
 startHandoff(f,^(NSXPCConnection *data,void(^done)(BOOL),MGBTransportTermination ended){receiverEnded=[ended copy];data.exportedInterface=[NSXPCInterface interfaceWithProtocol:@protocol(TData)];data.exportedObject=[TReceiver new];done(YES);},dispatch_get_global_queue(QOS_CLASS_DEFAULT,0));
 TWait(f.hostTransfer.signal);TWait(f.clientTransfer.signal);echo(f);assert(receiverEnded);
 receiverEnded(MGBTransportError);TWait(f.clientEnd.signal);assert(!f.clientTransfer.lease.ready && f.clientEnd.status==MGBTransportError);receiverEnded(MGBTransportError);receiverEnded=nil;
 [f warmup];[f close];assert(f.clientEnd.count==1);MGBNativePass("PASS transport_installer_forwards_long_lived_receiver_failure");
}
static void wrongControlIdentity(void){
 TFixture *f=[[TFixture alloc]initOptIn:YES];TPair *other=[TPair new];other.delegate.bridge.host=f.host;
 dispatch_semaphore_t prepared=other.delegate.bridge.prepared;
 MGBNativeRequire(prepared!=NULL,"pair_prepared_missing");
 assert(prepared==other.delegate.bridge.prepared);
 assert(other.delegate.accepted!=f.delegate.accepted && other.delegate.accepted.processIdentifier==f.delegate.accepted.processIdentifier);
 NSUUID *request=nil;NSData *nonce=nil;assert(MGBDecodeInitialItems(f.items,&request,&nonce));dispatch_semaphore_t done=dispatch_semaphore_create(0);
 id<TControl> proxy=[other.connection remoteObjectProxyWithErrorHandler:^(NSError *error){(void)error;abort();}];
 [proxy mgbPrepareTransport:request nonce:nonce reply:^(NSData *ticket,NSInteger s){assert(!ticket && s==MGBWrongIdentity);dispatch_semaphore_signal(done);}];TWait(done);TWait(prepared);
 [proxy mgbConfirmTransport:request nonce:nonce ticket:[NSMutableData dataWithLength:32] reply:^(NSInteger s){assert(s==MGBWrongIdentity);dispatch_semaphore_signal(done);}];TWait(done);
 assert(f.hostTransfer.count==0);startHandoff(f,installTestReceiver(),dispatch_get_global_queue(QOS_CLASS_DEFAULT,0));TWait(f.clientTransfer.signal);TWait(f.hostTransfer.signal);echo(f);[f close];MGBNativePass("PASS transport_same_pid_other_control_cannot_prepare_or_confirm");
}
int main(void){MGBNativeBegin();@autoreleasepool{
 MGB_NATIVE_CASE("transport_real_control_then_data_roundtrip",completeThenUse(NO));
 MGB_NATIVE_CASE("transport_lease_survives_original_owner_release",completeThenUse(YES));
 MGB_NATIVE_CASE("transport_host_waits_for_receiver_install_ack",deferredInstall(NO));
 MGB_NATIVE_CASE("transport_cancel_install_late_success_cannot_publish",deferredInstall(YES));
 MGB_NATIVE_CASE("transport_wrong_ticket_refused",wrongTicket());
 MGB_NATIVE_CASE("transport_installer_failure_closes_lease",installerFailure(NO));
 MGB_NATIVE_CASE("transport_installer_exception_closes_lease",installerFailure(YES));
 MGB_NATIVE_CASE("transport_requires_host_opt_in",requireOptInAndPeer());
 MGB_NATIVE_CASE("transport_duplicate_handoff_no_replay",duplicateHandoff());
 MGB_NATIVE_CASE("transport_close_prevents_unclaimed_data_operation",queuedDataClose());
 MGB_NATIVE_CASE("transport_request_cancel_closes_transferred_data_not_aux",confirmedThenRequestCancel());
 MGB_NATIVE_CASE("transport_system_aux_cannot_be_adopted",noAuxLease());
 MGB_NATIVE_CASE("transport_observed_old_error_blocks_adoption",oldEventBeforeAdoption());
 MGB_NATIVE_CASE("transport_inflight_old_handler_reaches_new_owner",oldEventAfterAdoption());
 MGB_NATIVE_CASE("transport_absolute_deadline_blocks_late_installer",absoluteInstallDeadline());
 MGB_NATIVE_CASE("transport_no_data_before_install_and_control_confirmation",directPrematureUse());
 MGB_NATIVE_CASE("transport_installer_forwards_long_lived_receiver_failure",receiverEndsAfterReady());
 MGB_NATIVE_CASE("transport_same_pid_other_control_cannot_prepare_or_confirm",wrongControlIdentity());
 }MGBNativeEnd();return 0;}
