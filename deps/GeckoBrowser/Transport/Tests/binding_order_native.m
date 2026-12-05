// Native Apple Foundation fixture. Real same-process anonymous XPC; NOT iOS extension wiring.
#import "MGBHandshake.h"
#define MGB_NATIVE_PROGRAM "binding_order_native"
#include "MGBNativeTestTrace.h"
#import <Foundation/Foundation.h>
#include <assert.h>
@protocol MGBOrderAux <MGBAuxiliaryHost>
- (void)warmup:(void (^)(void))reply;
@end
static void OWait(dispatch_semaphore_t s){assert(dispatch_semaphore_wait(s,dispatch_time(DISPATCH_TIME_NOW,12*NSEC_PER_SEC))==0);}
@interface MGBOrderReceipt : NSObject
@property(nonatomic,strong) dispatch_semaphore_t signal;
- (void)record:(NSXPCListenerEndpoint *)endpoint status:(NSInteger)status;
- (NSUInteger)count;
- (NSInteger)status;
- (NSXPCListenerEndpoint *)endpoint;
@end
@implementation MGBOrderReceipt {
 NSUInteger _count;NSInteger _status;NSXPCListenerEndpoint *_endpoint;
}
- (instancetype)init { if((self=[super init]))_signal=dispatch_semaphore_create(0);return self; }
- (void)record:(NSXPCListenerEndpoint *)endpoint status:(NSInteger)status {
 @synchronized(self){_count++;assert(_count==1);_status=status;_endpoint=endpoint;}
 dispatch_semaphore_signal(_signal);
}
- (NSUInteger)count {@synchronized(self){return _count;}}
- (NSInteger)status {@synchronized(self){return _status;}}
- (NSXPCListenerEndpoint *)endpoint {@synchronized(self){return _endpoint;}}
@end
@interface MGBOrderBridge : NSObject<MGBOrderAux>
@property(nonatomic,weak) MGBHost *host;
@property(nonatomic,strong) dispatch_semaphore_t forwarded;
@end
@implementation MGBOrderBridge
- (void)warmup:(void (^)(void))reply { reply(); }
- (void)mgbRequestEndpoint:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSXPCListenerEndpoint *,NSInteger))reply {
 MGBHost *h=self.host;
 if(h)[h mgbRequestEndpoint:r nonce:n reply:reply];else reply(nil,MGBCancelled);
 // Signals only AFTER actual Host method returned (no client-side delivery assumption).
 dispatch_semaphore_signal(self.forwarded);
}
@end
@interface MGBOrderListener : NSObject<NSXPCListenerDelegate>
@property(nonatomic,weak) MGBHost *host;
@property(nonatomic,strong) NSXPCConnection *accepted;
@property(nonatomic,strong) dispatch_semaphore_t forwarded;
@end
@implementation MGBOrderListener
- (BOOL)listener:(NSXPCListener *)l shouldAcceptNewConnection:(NSXPCConnection *)c {
 (void)l;if(self.accepted)return NO;self.accepted=c;
 MGBOrderBridge *b=[MGBOrderBridge new];b.host=self.host;b.forwarded=self.forwarded;
 c.exportedInterface=[NSXPCInterface interfaceWithProtocol:@protocol(MGBOrderAux)];c.exportedObject=b;
 // Exact hazard order: transport resumes WITHOUT binding the Host first.
 [c resume];return YES;
}
@end
@interface MGBOrderFixture : NSObject
@property(nonatomic,strong) NSXPCListener *listener;
@property(nonatomic,strong) MGBOrderListener *delegate;
@property(nonatomic,strong) NSXPCConnection *aux;
@property(nonatomic,strong) id<MGBOrderAux> proxy;
@property(nonatomic,copy) NSArray *items;
- (instancetype)initWithHost:(MGBHost *)host;
- (void)send:(MGBOrderReceipt *)receipt nonceOverride:(NSData *)nonce;
- (void)warmup;
- (void)close;
@end
@implementation MGBOrderFixture
- (instancetype)initWithHost:(MGBHost *)host {
 if(!(self=[super init]))return nil;
 _items=host.initialItems;_delegate=[MGBOrderListener new];_delegate.host=host;_delegate.forwarded=dispatch_semaphore_create(0);
 _listener=[NSXPCListener anonymousListener];_listener.delegate=_delegate;[_listener resume];
 _aux=[[NSXPCConnection alloc] initWithListenerEndpoint:_listener.endpoint];
 _aux.remoteObjectInterface=[NSXPCInterface interfaceWithProtocol:@protocol(MGBOrderAux)];[_aux resume];
 _proxy=[_aux remoteObjectProxyWithErrorHandler:^(NSError *e){(void)e;abort();}];
 [self warmup];assert(_delegate.accepted && _aux.processIdentifier>0);return self;
}
- (void)warmup {
 dispatch_semaphore_t done=dispatch_semaphore_create(0);[_proxy warmup:^{dispatch_semaphore_signal(done);}];OWait(done);
}
- (void)send:(MGBOrderReceipt *)receipt nonceOverride:(NSData *)nonce {
 NSUUID *r=nil;NSData *n=nil;assert(MGBDecodeInitialItems(_items,&r,&n));
 [_proxy mgbRequestEndpoint:r nonce:nonce?:n reply:^(NSXPCListenerEndpoint *e,NSInteger s){[receipt record:e status:s];}];
 OWait(_delegate.forwarded);
}
- (void)close {[_aux invalidate];[_delegate.accepted invalidate];[_listener invalidate];_delegate.accepted=nil;}
- (void)dealloc {[_aux invalidate];[_delegate.accepted invalidate];[_listener invalidate];}
@end
static MGBHost *OHost(MGBOrderReceipt *receipt) {
 MGBHost *h=[[MGBHost alloc] initWithCompletion:^(MGBStatus s){[receipt record:nil status:s];}];assert(h);return h;
}
static void fullOrder(BOOL requestFirst) {
 MGBOrderReceipt *hd=[MGBOrderReceipt new],*cd=[MGBOrderReceipt new];MGBHost *h=OHost(hd);
 MGBOrderFixture *f=[[MGBOrderFixture alloc] initWithHost:h];
 if(!requestFirst)assert([h bindTrustedAuxiliaryConnection:f.delegate.accepted]);
 MGBClient *client=[[MGBClient alloc] initWithInitialItems:f.items trustedAuxiliaryConnection:f.aux completion:^(MGBStatus s){[cd record:nil status:s];}];assert(client);
 [client start];OWait(f.delegate.forwarded);
 if(requestFirst){assert(cd.count==0 && hd.count==0);assert([h bindTrustedAuxiliaryConnection:f.delegate.accepted]);}
 OWait(cd.signal);OWait(hd.signal);assert(cd.status==MGBOK && hd.status==MGBOK && cd.count==1 && hd.count==1);
 [client cancel];[h cancel];[f warmup];[f close];
 MGBNativePass(requestFirst?"PASS order_real_xpc_request_before_owner_bind":"PASS order_real_xpc_bind_before_request_after_resume");
}
static void cancelPending(BOOL timeout) {
 MGBOrderReceipt *hd=[MGBOrderReceipt new],*reply=[MGBOrderReceipt new];MGBHost *h=OHost(hd);
 MGBOrderFixture *f=[[MGBOrderFixture alloc] initWithHost:h];[f send:reply nonceOverride:nil];assert(reply.count==0);
 if(!timeout)[h cancel];
 OWait(reply.signal);OWait(hd.signal);NSInteger wanted=timeout?MGBExpired:MGBCancelled;
 assert(reply.status==wanted && hd.status==wanted && !reply.endpoint);
 assert(![h bindTrustedAuxiliaryConnection:f.delegate.accepted]);[h cancel];assert(reply.count==1 && hd.count==1);
 [f warmup];[f close];MGBNativePass(timeout?"PASS order_pending_original_deadline":"PASS order_cancel_pending_no_late_bind");
}
static void duplicatePending(void) {
 MGBOrderReceipt *hd=[MGBOrderReceipt new],*first=[MGBOrderReceipt new],*second=[MGBOrderReceipt new];MGBHost *h=OHost(hd);
 MGBOrderFixture *f=[[MGBOrderFixture alloc] initWithHost:h];[f send:first nonceOverride:nil];[f send:second nonceOverride:nil];
 OWait(second.signal);assert(second.status==MGBWrongStage && !second.endpoint && first.count==0);
 assert([h bindTrustedAuxiliaryConnection:f.delegate.accepted]);OWait(first.signal);assert(first.status==MGBOK && first.endpoint);
 [h cancel];OWait(hd.signal);assert(first.count==1 && second.count==1);[f warmup];[f close];MGBNativePass("PASS order_duplicate_does_not_replace_pending");
}
static void differentConnection(void) {
 MGBOrderReceipt *hd=[MGBOrderReceipt new],*reply=[MGBOrderReceipt new];MGBHost *h=OHost(hd);
 MGBOrderFixture *f=[[MGBOrderFixture alloc] initWithHost:h],*other=[[MGBOrderFixture alloc] initWithHost:h];
 NSXPCConnection *a=f.delegate.accepted,*b=other.delegate.accepted;
 assert(a!=b && a.processIdentifier==b.processIdentifier && a.effectiveUserIdentifier==b.effectiveUserIdentifier && a.effectiveGroupIdentifier==b.effectiveGroupIdentifier && a.auditSessionIdentifier==b.auditSessionIdentifier);
 [f send:reply nonceOverride:nil];assert(reply.count==0);
 // All peer fields equal: only actual connection-object identity can reject this.
 assert(![h bindTrustedAuxiliaryConnection:b]);OWait(reply.signal);OWait(hd.signal);
 assert(reply.status==MGBWrongIdentity && hd.status==MGBWrongIdentity && !reply.endpoint);
 assert(![h bindTrustedAuxiliaryConnection:a]);[f warmup];[other warmup];[f close];[other close];MGBNativePass("PASS order_same_pid_different_connection_rejected");
}
static void badCredentialsBeforeBinding(void) {
 MGBOrderReceipt *hd=[MGBOrderReceipt new],*bad=[MGBOrderReceipt new],*good=[MGBOrderReceipt new];MGBHost *h=OHost(hd);
 MGBOrderFixture *f=[[MGBOrderFixture alloc] initWithHost:h];NSUUID *r=nil;NSData *n=nil;assert(MGBDecodeInitialItems(f.items,&r,&n));
 NSMutableData *wrong=[n mutableCopy];((uint8_t *)wrong.mutableBytes)[0]^=1;
 [f send:bad nonceOverride:wrong];OWait(bad.signal);assert(bad.status==MGBWrongIdentity && !bad.endpoint);
 [f send:good nonceOverride:nil];assert(good.count==0);assert([h bindTrustedAuxiliaryConnection:f.delegate.accepted]);
 OWait(good.signal);assert(good.status==MGBOK && good.endpoint);[h cancel];OWait(hd.signal);[f close];MGBNativePass("PASS order_wrong_credentials_cannot_occupy_wait_slot");
}
static void releasePendingOwner(void) {
 MGBOrderReceipt *hd=[MGBOrderReceipt new],*reply=[MGBOrderReceipt new];MGBOrderFixture *f=nil;__weak MGBHost *weak=nil;
 @autoreleasepool {MGBHost *h=OHost(hd);weak=h;f=[[MGBOrderFixture alloc] initWithHost:h];[f send:reply nonceOverride:nil];assert(reply.count==0);h=nil;}
 OWait(reply.signal);OWait(hd.signal);assert(!weak && !reply.endpoint && reply.status==MGBCancelled && hd.status==MGBCancelled);
 [f warmup];[f close];MGBNativePass("PASS order_release_pending_owner_drains_reply");
}
static void bindCancelRace(void) {
 for(unsigned i=0;i<8;i++)@autoreleasepool {
  MGBOrderReceipt *hd=[MGBOrderReceipt new],*reply=[MGBOrderReceipt new];MGBHost *h=OHost(hd);MGBOrderFixture *f=[[MGBOrderFixture alloc] initWithHost:h];
  [f send:reply nonceOverride:nil];assert(reply.count==0);
  dispatch_group_t g=dispatch_group_create();dispatch_queue_t q=dispatch_get_global_queue(QOS_CLASS_DEFAULT,0);
  dispatch_group_async(g,q,^{[h bindTrustedAuxiliaryConnection:f.delegate.accepted];});dispatch_group_async(g,q,^{[h cancel];});
  assert(dispatch_group_wait(g,dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC))==0);OWait(reply.signal);OWait(hd.signal);
  assert(hd.status==MGBCancelled && reply.count==1 && hd.count==1);
  assert(reply.status==MGBOK || reply.status==MGBCancelled);if(reply.status!=MGBOK)assert(!reply.endpoint);
  assert(![h bindTrustedAuxiliaryConnection:f.delegate.accepted]);[f warmup];[f close];
 }
 MGBNativePass("PASS order_bind_cancel_race_single_reply");
}
int main(void){MGBNativeBegin();@autoreleasepool{
 MGB_NATIVE_CASE("order_real_xpc_bind_before_request_after_resume",fullOrder(NO));
 MGB_NATIVE_CASE("order_real_xpc_request_before_owner_bind",fullOrder(YES));
 MGB_NATIVE_CASE("order_cancel_pending_no_late_bind",cancelPending(NO));
 MGB_NATIVE_CASE("order_pending_original_deadline",cancelPending(YES));
 MGB_NATIVE_CASE("order_duplicate_does_not_replace_pending",duplicatePending());
 MGB_NATIVE_CASE("order_same_pid_different_connection_rejected",differentConnection());
 MGB_NATIVE_CASE("order_wrong_credentials_cannot_occupy_wait_slot",badCredentialsBeforeBinding());
 MGB_NATIVE_CASE("order_release_pending_owner_drains_reply",releasePendingOwner());
 MGB_NATIVE_CASE("order_bind_cancel_race_single_reply",bindCancelRace());
 }MGBNativeEnd();return 0;}
