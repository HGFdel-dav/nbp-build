#pragma once
#import "MSPetSongReceipt.h"
#import "MSPetSongSamplePolicy.h"
#import "MiniSightBridgeIO.h"
#import "MiniSightLog.h"
#import <sys/file.h>
#ifndef MSPS_RELAY_LOCK_DEPENDENCY
static inline BOOL MSPSRelayLocked(NSString *container,void (^body)(void)) {
 int dir=MSBridgeDirectory(container);if(dir<0)return NO;
 int fd=openat(dir,"song-sample.lock",O_RDWR|O_CREAT|O_NOFOLLOW|O_CLOEXEC,0600);close(dir);
 if(fd<0)return NO;struct stat st;
 if(fstat(fd,&st)||!S_ISREG(st.st_mode)||st.st_nlink!=1||flock(fd,LOCK_EX|LOCK_NB)){close(fd);return NO;}
 body();flock(fd,LOCK_UN);close(fd);return YES;
}
#endif
/* App -> SpringBoard read-only relay. Never carries a URL, query or action.
 * Both sides use the existing registered app container, not a request path.
 * Every reply is correlated, bounded, and untrusted until normal receipt checks.
 */
static inline void MSPSSampleLog(NSInteger code) {
 MSDiagEvent(@"music",@"readback",@"ok",@{@"code":@(code),@"route":@"controller"});
}
static inline BOOL MSPSSampleFlag(id value) {
 return [value isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)value)==CFBooleanGetTypeID() && [value boolValue];
}
static inline void MSPSRelayClear(NSString *container,NSString *nonce) {
 MSPSRelayLocked(container,^{
  for(NSString *name in @[@"song-sample-request.json",@"song-sample-response.json"]) {
   NSDictionary *owned=MSBridgeRead(container,name,8192);
   if([owned[@"request"] isEqual:nonce])MSBridgeWrite(container,name,@{});
  }
 });
}
static inline BOOL MSPSRelayLeaseLive(NSString *container,NSString *nonce,uint64_t issued) {
 __block BOOL live=NO;
 MSPSRelayLocked(container,^{
  NSDictionary *r=MSBridgeRead(container,@"song-sample-request.json",4096);
  live=[r[@"request"] isEqual:nonce] && MSPSNumber(r[@"issued"])==(double)issued;
 });
 return live&&MSPSSampleRequestFresh(issued,MSPSNow());
}
static inline void MSPSRelayPoll(NSString *container,NSString *nonce,uint64_t issued,
 BOOL (^current)(void),void (^done)(BOOL,NSDictionary *)) {
 if(!current()){MSPSRelayClear(container,nonce);return;}
 uint64_t now=MSPSNow();
 if(!MSPSSampleRequestFresh(issued,now)){MSPSSampleLog(7702);MSPSRelayClear(container,nonce);done(NO,nil);return;}
 __block NSDictionary *reply;
 MSPSRelayLocked(container,^{ reply=MSBridgeRead(container,@"song-sample-response.json",8192); });
 if(MSPSSampleResponseCurrent([reply[@"request"] isEqual:nonce],current(),issued,MSPSNow()) &&
    MSPSNumber(reply[@"schema"])==1 && MSPSNumber(reply[@"issued"])==(double)issued) {
  BOOL available=MSPSSampleFlag(reply[@"available"]);
  NSDictionary *sample=[reply[@"sample"] isKindOfClass:NSDictionary.class]?reply[@"sample"]:nil;
  MSPSRelayClear(container,nonce);MSPSSampleLog(available?7701:7703);done(available,sample);return;
 }
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(.1*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
  MSPSRelayPoll(container,nonce,issued,current,done);
 });
}
static inline NSString *MSPSRelaySample(NSString *container,NSString *bundle,BOOL probe,
 BOOL (^current)(void),void (^done)(BOOL,NSDictionary *)) {
 NSCAssert(NSThread.isMainThread,@"passive receipt relay main-thread only");
 if(!current())return nil;
 if(!container.length||!MSPSSampleBundleAllowed(bundle.UTF8String)){done(NO,nil);return nil;}
 NSString *nonce=NSUUID.UUID.UUIDString;uint64_t issued=MSPSNow();
 NSDictionary *request=@{@"schema":@1,@"request":nonce,@"issued":@(issued),@"bundle":bundle,@"probe":@(probe)};
 __block BOOL written=NO;
 MSPSRelayLocked(container,^{
  written=MSBridgeWrite(container,@"song-sample-request.json",request)&&
    [MSBridgeRead(container,@"song-sample-request.json",4096) isEqual:request];
 });
 if(!written){done(NO,nil);return nil;}
 MSBridgePost(@"com.openminis.minisight.song.sample");MSPSSampleLog(7700);
 // Main-queue polling is finite; no background keepalive or retry of playback.
 MSPSRelayPoll(container,nonce,issued,current,done);
 return nonce;
}
/* Called only by SpringBoard for its already-resolved Minis container. The
 * request stays a live cancellable lease. In-memory owner claims reject
 * duplicate notifications; every later MR read and publish rechecks the lease. */
static NSString *MSPSRelayOwner;
static inline void MSPSRelayServeWithReader(NSString *container,BOOL (^eligible)(void),
 BOOL (^canRead)(void),void (^read)(NSString *,BOOL (^)(void),void (^)(NSDictionary *))) {
 NSCAssert(NSThread.isMainThread,@"passive receipt server main-thread only");
 __block NSDictionary *r;
 MSPSRelayLocked(container,^{ r=MSBridgeRead(container,@"song-sample-request.json",4096); });
 NSString *nonce=[r[@"request"] isKindOfClass:NSString.class]?r[@"request"]:nil;
 NSString *bundle=[r[@"bundle"] isKindOfClass:NSString.class]?r[@"bundle"]:nil;
 double raw=MSPSNumber(r[@"issued"]);BOOL probe=MSPSSampleFlag(r[@"probe"]);
 if(MSPSNumber(r[@"schema"])!=1||nonce.length!=36||![[NSUUID alloc] initWithUUIDString:nonce]||!MSPSSampleBundleAllowed(bundle.UTF8String)||
  !isfinite(raw)||raw<1||raw>9007199254740991.||floor(raw)!=raw)return;
 uint64_t issued=(uint64_t)raw;
 if(!MSPSSampleRequestFresh(issued,MSPSNow()))return;
 if([MSPSRelayOwner isEqual:nonce]||!MSPSRelayLeaseLive(container,nonce,issued))return;
 MSPSRelayOwner=nonce; // Claim in memory; request remains a cancellable lease.
 BOOL available=eligible&&eligible()&&canRead();
 void (^publish)(NSDictionary *)=^(NSDictionary *sample){
  if(![MSPSRelayOwner isEqual:nonce]||!MSPSSampleRequestFresh(issued,MSPSNow())||(available&&!eligible()))return;
  NSDictionary *response=@{@"schema":@1,@"request":nonce,@"issued":@(issued),@"available":@(available),@"sample":sample?:@{}};
  MSPSRelayLocked(container,^{
   NSDictionary *pending=MSBridgeRead(container,@"song-sample-request.json",4096);
   if(![pending[@"request"] isEqual:nonce]||MSPSNumber(pending[@"issued"])!=(double)issued)return;
   if(MSBridgeWrite(container,@"song-sample-response.json",response)&&
    [MSBridgeRead(container,@"song-sample-response.json",8192) isEqual:response])MSPSSampleLog(7704);
  });
 };
 if(!available||probe){publish(nil);return;}
 dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(1.6*NSEC_PER_SEC)),dispatch_get_main_queue(),^{
  if(![MSPSRelayOwner isEqual:nonce])return;
  MSPSRelayOwner=nil;MSPSRelayClear(container,nonce);
 });
 read(bundle,^BOOL{return [MSPSRelayOwner isEqual:nonce]&&eligible()&&MSPSRelayLeaseLive(container,nonce,issued);},publish);
}
static inline void MSPSRelayServe(NSString *container,BOOL (^eligible)(void)) {
 MSPSRelayServeWithReader(container,eligible,^BOOL{return MSPSReceiptAvailable();},
  ^(NSString *bundle,BOOL (^current)(void),void (^done)(NSDictionary *)) { MSPSReadReceipt(bundle,current,done); });
}
