// Apple Foundation-only native checks. Anonymous XPC roundtrip, SAME PROCESS.
// Not the iOS extension runtime, not Gecko, not a cross-process identity proof.
#import "MGBHandshake.h"
#define MGB_NATIVE_PROGRAM "native_foundation"
#include "MGBNativeTestTrace.h"
#import <Foundation/Foundation.h>
#include <assert.h>
@protocol MGBTestAux <MGBAuxiliaryHost>
- (void)warmup:(void (^)(void))reply;
@end
@interface MGBTestBridge : NSObject<MGBTestAux>
@property(nonatomic,weak) MGBHost *host;
@end
@implementation MGBTestBridge
- (void)warmup:(void (^)(void))reply { reply(); }
- (void)mgbRequestEndpoint:(NSUUID *)r nonce:(NSData *)n reply:(void (^)(NSXPCListenerEndpoint *,NSInteger))reply {
 MGBHost *h=self.host;if(h)[h mgbRequestEndpoint:r nonce:n reply:reply];else reply(nil,MGBCancelled);
}
@end
@interface MGBTestListener : NSObject<NSXPCListenerDelegate>
@property(nonatomic,strong) MGBHost *host;
@property(nonatomic,strong) NSXPCConnection *accepted;
@end
@implementation MGBTestListener
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)c {
 (void)listener;
 if(self.accepted || ![self.host bindTrustedAuxiliaryConnection:c])return NO;
 self.accepted=c;MGBTestBridge *bridge=[MGBTestBridge new];bridge.host=self.host;
 // Reconstruct from the protocol only; stricter fixture, not proof of system behavior.
 c.exportedInterface=[NSXPCInterface interfaceWithProtocol:@protocol(MGBTestAux)];c.exportedObject=bridge;[c resume];return YES;
}
@end
static void waitFor(dispatch_semaphore_t s){assert(dispatch_semaphore_wait(s,dispatch_time(DISPATCH_TIME_NOW,12*NSEC_PER_SEC))==0);}
static void inputChecks(void) {
 MGBHost *h=[[MGBHost alloc] initWithCompletion:^(MGBStatus s){(void)s;}];assert(h);
 NSUUID *r=nil;NSData *n=nil;assert(MGBDecodeInitialItems(h.initialItems,&r,&n));assert(n.length==32);
 NSExtensionItem *bad=[NSExtensionItem new];NSMutableDictionary *u=[[h.initialItems[0] userInfo] mutableCopy];
 u[@"endpoint"]=[NSXPCListener anonymousListener].endpoint;bad.userInfo=u;assert(!MGBDecodeInitialItems(@[bad],&r,&n));
 [u removeObjectForKey:@"endpoint"];u[@"mgb.nonce"]=[NSMutableData dataWithLength:31];bad.userInfo=u;assert(!MGBDecodeInitialItems(@[bad],&r,&n));
 u[@"mgb.nonce"]=[[h.initialItems[0] userInfo][@"mgb.nonce"] copy];
 u[@"mgb.version"]=@YES;bad.userInfo=u;assert(!MGBDecodeInitialItems(@[bad],&r,&n));
 assert(!MGBDecodeInitialItems(@[],&r,&n));[h cancel];MGBNativePass("PASS initial_input_only_expected_types");
}
static void directCallRejected(void) {
 MGBHost *h=[[MGBHost alloc] initWithCompletion:^(MGBStatus s){(void)s;}];assert(h);
 NSUUID *r=nil;NSData *n=nil;assert(MGBDecodeInitialItems(h.initialItems,&r,&n));
 __block NSInteger result=-1;dispatch_semaphore_t replied=dispatch_semaphore_create(0);
 [h mgbRequestEndpoint:r nonce:n reply:^(NSXPCListenerEndpoint *e,NSInteger s){assert(!e);result=s;dispatch_semaphore_signal(replied);}];
 waitFor(replied);assert(result==MGBWrongIdentity);[h cancel];MGBNativePass("PASS direct_method_without_current_connection_rejected");
}
static void roundTrip(BOOL cancelBeforeStart, BOOL badNonce) {
 dispatch_semaphore_t hostDone=dispatch_semaphore_create(0),clientDone=dispatch_semaphore_create(0);
 __block NSInteger hs=-1,cs=-1;__block NSUInteger hc=0,cc=0;
 MGBHost *h=[[MGBHost alloc] initWithCompletion:^(MGBStatus s){hs=s;hc++;dispatch_semaphore_signal(hostDone);}];assert(h);
 MGBTestListener *dl=[MGBTestListener new];dl.host=h;NSXPCListener *listener=[NSXPCListener anonymousListener];listener.delegate=dl;[listener resume];
 NSXPCConnection *aux=[[NSXPCConnection alloc] initWithListenerEndpoint:listener.endpoint];
 aux.remoteObjectInterface=[NSXPCInterface interfaceWithProtocol:@protocol(MGBTestAux)];[aux resume];
 dispatch_semaphore_t warmed=dispatch_semaphore_create(0);
 id<MGBTestAux> bootstrap=[aux remoteObjectProxyWithErrorHandler:^(NSError *error){(void)error;abort();}];
 [bootstrap warmup:^{dispatch_semaphore_signal(warmed);}];waitFor(warmed);
 assert(aux.processIdentifier>0 && dl.accepted.processIdentifier>0);
 NSArray *items=h.initialItems;
 if(badNonce){NSExtensionItem *item=[NSExtensionItem new];NSMutableDictionary *u=[[items[0] userInfo] mutableCopy];NSMutableData *nonce=[u[@"mgb.nonce"] mutableCopy];((uint8_t *)nonce.mutableBytes)[0]^=1;u[@"mgb.nonce"]=[nonce copy];item.userInfo=u;items=@[item];}
 MGBClient *client=[[MGBClient alloc] initWithInitialItems:items trustedAuxiliaryConnection:aux completion:^(MGBStatus s){cs=s;cc++;dispatch_semaphore_signal(clientDone);}];assert(client);
 if(cancelBeforeStart)[client cancel];
 [client start];[client start]; // Duplicate start must not cause a second request/replay.
 waitFor(clientDone);
 if(cancelBeforeStart){assert(cs==MGBCancelled);[h cancel];}
 else if(badNonce){assert(cs!=MGBOK);[h cancel];}
 waitFor(hostDone);
 if(!cancelBeforeStart && !badNonce){assert(hs==MGBOK && cs==MGBOK);}
 assert(hc==1 && cc==1);
 [client cancel];[h cancel];[aux invalidate];[dl.accepted invalidate];[listener invalidate];dl.accepted=nil;dl.host=nil;
 MGBNativePass(cancelBeforeStart?"PASS cancelled_before_start":badNonce?"PASS wrong_nonce_denied":"PASS native_same_process_typed_endpoint_roundtrip");
}
static void concurrentCancel(void) {
 dispatch_semaphore_t done=dispatch_semaphore_create(0);dispatch_group_t group=dispatch_group_create();
 __block NSUInteger count=0;
 MGBHost *h=[[MGBHost alloc] initWithCompletion:^(MGBStatus s){assert(s==MGBCancelled);count++;dispatch_semaphore_signal(done);}];assert(h);
 for(unsigned i=0;i<64;i++)dispatch_group_async(group,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^{[h cancel];});
 assert(dispatch_group_wait(group,dispatch_time(DISPATCH_TIME_NOW,3*NSEC_PER_SEC))==0);waitFor(done);assert(count==1);
 MGBNativePass("PASS concurrent_cancel_exactly_one_notification");
}
static void droppedOwner(void) {
 dispatch_semaphore_t done=dispatch_semaphore_create(0);__weak MGBHost *weak=nil;
 @autoreleasepool { MGBHost *h=[[MGBHost alloc] initWithCompletion:^(MGBStatus s){assert(s==MGBCancelled);dispatch_semaphore_signal(done);}];weak=h;assert(h);h=nil; }
 waitFor(done);assert(!weak);MGBNativePass("PASS dropped_owner_ends_request");
}
static void pendingTimeout(void) {
 dispatch_semaphore_t done=dispatch_semaphore_create(0);__block NSUInteger count=0;
 MGBHost *h=[[MGBHost alloc] initWithCompletion:^(MGBStatus s){assert(s==MGBExpired);count++;dispatch_semaphore_signal(done);}];assert(h);
 NSArray *items=h.initialItems;waitFor(done);assert(count==1);
 NSUUID *r=nil;NSData *n=nil;assert(MGBDecodeInitialItems(items,&r,&n));
 __block NSInteger result=-1;dispatch_semaphore_t replied=dispatch_semaphore_create(0);
 [h mgbRequestEndpoint:r nonce:n reply:^(NSXPCListenerEndpoint *e,NSInteger s){assert(!e);result=s;dispatch_semaphore_signal(replied);}];
 waitFor(replied);assert(result==MGBExpired);[h cancel];MGBNativePass("PASS timed_out_request_cannot_reopen");
}
static void crossCancelFromCallback(void) {
 dispatch_semaphore_t done=dispatch_semaphore_create(0);__block __weak MGBHost *weakA=nil,*weakB=nil;
 MGBHost *a=[[MGBHost alloc] initWithCompletion:^(MGBStatus s){assert(s==MGBCancelled);[weakB cancel];dispatch_semaphore_signal(done);}];
 MGBHost *b=[[MGBHost alloc] initWithCompletion:^(MGBStatus s){assert(s==MGBCancelled);[weakA cancel];dispatch_semaphore_signal(done);}];
 assert(a && b);weakA=a;weakB=b;
 [a cancel];[b cancel];waitFor(done);waitFor(done);
 MGBNativePass("PASS completion_cross_cancel_without_transport_queue_deadlock");
}
int main(void) { MGBNativeBegin(); @autoreleasepool {
 MGB_NATIVE_CASE("initial_input_only_expected_types",inputChecks());
 MGB_NATIVE_CASE("direct_method_without_current_connection_rejected",directCallRejected());
 MGB_NATIVE_CASE("concurrent_cancel_exactly_one_notification",concurrentCancel());
 MGB_NATIVE_CASE("dropped_owner_ends_request",droppedOwner());
 MGB_NATIVE_CASE("timed_out_request_cannot_reopen",pendingTimeout());
 MGB_NATIVE_CASE("completion_cross_cancel_without_transport_queue_deadlock",crossCancelFromCallback());
 MGB_NATIVE_CASE("native_same_process_typed_endpoint_roundtrip",roundTrip(NO,NO));
 MGB_NATIVE_CASE("cancelled_before_start",roundTrip(YES,NO));
 MGB_NATIVE_CASE("wrong_nonce_denied",roundTrip(NO,YES));
 }MGBNativeEnd();return 0;}
