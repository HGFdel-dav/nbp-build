#pragma once
#import "MSPetSongSymbol.h"
#import "MSPetSongMetadata.h"
#import "MSPetSongCore.h"
#import "MiniSightLocalLaunch.h"
#import "MSMusicScopedReader.h"

static inline uint64_t MSPSNow(void) { return (uint64_t)(NSProcessInfo.processInfo.systemUptime*1000.); }
// One compiled implementation: Tweak and chat panel share the same physical
// receipt reader instead of each instantiating header-local state/code.
FOUNDATION_EXPORT BOOL MSPSReceiptAvailable(void);
FOUNDATION_EXPORT void MSPSReadReceipt(NSString *expectedBundle, BOOL (^current)(void),void (^done)(NSDictionary *));
#ifdef MSPS_RECEIPT_IMPLEMENTATION
static inline NSString *MSPSPIDBundle(int pid) {
 if(pid<=0)return nil;
 @try {
  id controller=MSLaunchGet(NSClassFromString(@"SBApplicationController"),@"sharedInstance");
  SEL sel=NSSelectorFromString(@"applicationWithPid:");
  NSMethodSignature *s=[controller methodSignatureForSelector:sel];
  if(![controller respondsToSelector:sel]||s.numberOfArguments!=3||strcmp(s.methodReturnType,"@")||
     strcmp([s getArgumentTypeAtIndex:0],"@")||strcmp([s getArgumentTypeAtIndex:1],":"))return nil;
  const char *t=[s getArgumentTypeAtIndex:2];id app=nil;
  if(!strcmp(t,"i"))app=((id(*)(id,SEL,int))objc_msgSend)(controller,sel,pid);
  else if(!strcmp(t,@encode(NSInteger)))app=((id(*)(id,SEL,NSInteger))objc_msgSend)(controller,sel,(NSInteger)pid);
  return MSPSSafeText(MSLaunchGet(app,@"bundleIdentifier"));
 } @catch(__unused NSException *e){return nil;}
}
typedef void (*MSPSInfoFn)(dispatch_queue_t,void (^)(CFDictionaryRef));
typedef void (*MSPSPIDFn)(dispatch_queue_t,void (^)(int));
typedef void (*MSPSPlayingFn)(dispatch_queue_t,void (^)(Boolean));
static void *MSPSMRHandle;
static MSPSInfoFn MSPSMRInfo;
static MSPSPIDFn MSPSMRPID;
static MSPSPlayingFn MSPSMRPlaying;
static MSMusicScopedReader *MSPSScopedReceiptReader;
static inline NSDictionary *MSPSMRFields(CFDictionaryRef raw);
BOOL MSPSReceiptAvailable(void) {
 static dispatch_once_t once;
 dispatch_once(&once, ^{
  MSPSMRHandle=dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote",RTLD_LAZY|RTLD_LOCAL);
  MSPSMRInfo=(MSPSInfoFn)MSPSSymbol(MSPSMRHandle,"MRMediaRemoteGetNowPlayingInfo",YES);
  MSPSMRPID=(MSPSPIDFn)MSPSSymbol(MSPSMRHandle,"MRMediaRemoteGetNowPlayingApplicationPID",YES);
  MSPSMRPlaying=(MSPSPlayingFn)MSPSSymbol(MSPSMRHandle,"MRMediaRemoteGetNowPlayingApplicationIsPlaying",YES);
  if(NSClassFromString(@"SBApplicationController")) {
   MSMusicScopedFunctions f={0};
   f.clients=(__typeof__(f.clients))MSPSSymbol(MSPSMRHandle,"MRMediaRemoteGetNowPlayingClients",YES);
   f.origin=(__typeof__(f.origin))MSPSSymbol(MSPSMRHandle,"MRMediaRemoteGetLocalOrigin",YES);
   f.bundle=(__typeof__(f.bundle))MSPSSymbol(MSPSMRHandle,"MRNowPlayingClientGetBundleIdentifier",YES);
   f.pid=(__typeof__(f.pid))MSPSSymbol(MSPSMRHandle,"MRNowPlayingClientGetProcessIdentifier",YES);
   f.pathCreate=(__typeof__(f.pathCreate))MSPSSymbol(MSPSMRHandle,"MRNowPlayingPlayerPathCreate",YES);
   f.info=(__typeof__(f.info))MSPSSymbol(MSPSMRHandle,"MRMediaRemoteGetNowPlayingInfoForPlayer",YES);
   f.state=(__typeof__(f.state))MSPSSymbol(MSPSMRHandle,"MRMediaRemoteGetPlaybackStateForPlayer",YES);
   f.copyInfo=^NSDictionary *(CFDictionaryRef raw){return MSPSMRFields(raw);};
   f.admitBundle=^BOOL(NSString *b){return [b isEqual:@"com.netease.cloudmusic"]||[b isEqual:@"com.tencent.QQMusic"];};
   if(f.clients&&f.origin&&f.bundle&&f.pid&&f.pathCreate&&f.info&&f.state)
    MSPSScopedReceiptReader=[[MSMusicScopedReader alloc]initWithFunctions:f];
  }
 });
 // App sandbox cannot map SB PID ownership: fail closed, never use a bridge
 // snapshot's published time or a foreground App name as identity evidence.
 return MSPSScopedReceiptReader || (MSPSMRInfo&&MSPSMRPID&&MSPSMRPlaying&&NSClassFromString(@"SBApplicationController"));
}
static inline id MSPSMRField(NSDictionary *d,const char *name) {
 CFStringRef *p=(CFStringRef *)MSPSSymbol(MSPSMRHandle,name,NO);CFStringRef k=p?*p:NULL;
 return k&&CFGetTypeID(k)==CFStringGetTypeID()?d[(__bridge NSString *)k]:nil;
}
static inline NSDictionary *MSPSMRFields(CFDictionaryRef raw) {
 if(!raw||CFGetTypeID(raw)!=CFDictionaryGetTypeID())return nil;
 NSDictionary *d=(__bridge NSDictionary *)raw;
 NSString *title=MSPSSafeText(MSPSMRField(d,"kMRMediaRemoteNowPlayingInfoTitle"));
 NSString *artist=MSPSSafeText(MSPSMRField(d,"kMRMediaRemoteNowPlayingInfoArtist"));
 NSString *album=MSPSSafeText(MSPSMRField(d,"kMRMediaRemoteNowPlayingInfoAlbum"));
 double duration=MSPSNumber(MSPSMRField(d,"kMRMediaRemoteNowPlayingInfoDuration"));
 double elapsed=MSPSNumber(MSPSMRField(d,"kMRMediaRemoteNowPlayingInfoElapsedTime"));
 double rate=MSPSNumber(MSPSMRField(d,"kMRMediaRemoteNowPlayingInfoPlaybackRate"));
 id stamp=MSPSMRField(d,"kMRMediaRemoteNowPlayingInfoTimestamp");
 id opaque=MSPSMRField(d,"kMRMediaRemoteNowPlayingInfoUniqueIdentifier");
 if([opaque isKindOfClass:NSNumber.class])opaque=[opaque stringValue];
 opaque=MSPSSafeText(opaque)?:@"";
 if(!title.length||!artist.length||!album.length||!isfinite(duration)||!isfinite(elapsed)||!isfinite(rate)||
 ![stamp isKindOfClass:NSDate.class])return nil;
 return @{@"title":title,@"artist":artist,@"album":album,@"duration":@(duration),
 @"elapsed":@(elapsed),@"rate":@(rate),@"wall_stamp":@([stamp timeIntervalSince1970]),@"opaque":opaque};
}
/* Every callback is requested on main. current() fences cancellation, deadline
 * and generation BEFORE any next native read. No UI-derived elapsed evidence.
 * PID / metadata / playing / metadata / PID / playing sandwich. Its elapsed
 * anchor is normalized once at this real callback, never on UI redraw. */
static inline void MSPSReadScopedReceipt(NSString *expectedBundle,BOOL (^current)(void),void (^done)(NSDictionary *)) {
 if(MSPSScopedReceiptReader.busy){done(nil);return;}
 uint64_t started=MSPSNow();
 // The predicate is checked BEFORE every next native operation, including
 // the App relay's revocable lease. Logical cancel retains native orphan slot.
 MSPSScopedReceiptReader.eligibilityHandler=current;
 [MSPSScopedReceiptReader start:^(NSDictionary *first,NSDictionary *last,uint32_t state,
  NSString *source,int pid,NSString *reason){
  if(!current())return;
  if(![reason isEqual:@"ok"]||state!=1||pid<=0||![source isEqual:expectedBundle]||
     MSPSNow()-started>1000){done(nil);return;}
  for(NSString *key in @[@"title",@"artist",@"album",@"opaque"])
   if(![first[key] isEqual:last[key]]){done(nil);return;}
  if(fabs([first[@"duration"]doubleValue]-[last[@"duration"]doubleValue])>1.){done(nil);return;}
  double wall=NSDate.date.timeIntervalSince1970;
  double position=MSPSReportedPosition([last[@"elapsed"]doubleValue],[last[@"rate"]doubleValue],
   [last[@"wall_stamp"]doubleValue],wall,[last[@"duration"]doubleValue]);
  if(!isfinite(position)){done(nil);return;}
  NSMutableDictionary *e=[last mutableCopy];e[@"bundle"]=source;e[@"playing"]=@YES;
  e[@"source_coherent"]=@YES;e[@"read_started"]=@(started);e[@"sampled"]=@(MSPSNow());
  e[@"media_anchor"]=e[@"wall_stamp"];e[@"wall_stamp"]=@(wall);e[@"elapsed"]=@(position);
  // Same-path ownership is proven by the reader, not a global PID sandwich.
  // Opaque item IDs still have NO verified QQ/NetEase catalog namespace.
  [e removeObjectForKey:@"opaque"];done(e);
 }];
}
void MSPSReadReceipt(NSString *expectedBundle, BOOL (^current)(void),void (^done)(NSDictionary *)) {
 NSCAssert(NSThread.isMainThread,@"song receipt main-thread only");
 if(!current())return;
 if(!MSPSReceiptAvailable()){done(nil);return;}
 if(MSPSScopedReceiptReader){MSPSReadScopedReceipt(expectedBundle,current,done);return;}
 uint64_t started=MSPSNow();
 MSPSMRPID(dispatch_get_main_queue(),^(int p1){
  if(!current())return;NSString *source=MSPSPIDBundle(p1);
  if(![source isEqual:expectedBundle]){done(nil);return;}
  MSPSMRInfo(dispatch_get_main_queue(),^(CFDictionaryRef raw1){
   if(!current())return;NSDictionary *first=MSPSMRFields(raw1);
   if(!first){done(nil);return;}
   MSPSMRPlaying(dispatch_get_main_queue(),^(Boolean playing1){
    if(!current())return;if(!playing1){done(nil);return;}
    MSPSMRInfo(dispatch_get_main_queue(),^(CFDictionaryRef raw2){
     if(!current())return;NSDictionary *last=MSPSMRFields(raw2);
     for(NSString *key in @[@"title",@"artist",@"album",@"opaque"])
      if(![first[key] isEqual:last[key]]){done(nil);return;}
     if(fabs([first[@"duration"] doubleValue]-[last[@"duration"] doubleValue])>1.){done(nil);return;}
     MSPSMRPID(dispatch_get_main_queue(),^(int p2){
      if(!current())return;
      if(p1!=p2||![source isEqual:MSPSPIDBundle(p2)]){done(nil);return;}
      MSPSMRPlaying(dispatch_get_main_queue(),^(Boolean playing2){
       if(!current())return;
       if(!playing2||MSPSNow()-started>1000){done(nil);return;}
       double sampledWall=NSDate.date.timeIntervalSince1970;
       double reported=MSPSReportedPosition([last[@"elapsed"] doubleValue],[last[@"rate"] doubleValue],
        [last[@"wall_stamp"] doubleValue],sampledWall,[last[@"duration"] doubleValue]);
       if(!isfinite(reported)){done(nil);return;}
       NSMutableDictionary *e=[last mutableCopy];e[@"bundle"]=source;e[@"playing"]=@YES;
       e[@"media_anchor"]=e[@"wall_stamp"];e[@"wall_stamp"]=@(sampledWall);e[@"elapsed"]=@(reported);
       // Global MR has no atomic PID+metadata binding. A->B->A may pass the
       // sandwich, so PID is observation only, NEVER coherent source proof.
       e[@"source_coherent"]=@NO;e[@"read_started"]=@(started);e[@"sampled"]=@(MSPSNow());
       // UniqueIdentifier has no documented Netease catalog namespace. Omit it.
       [e removeObjectForKey:@"opaque"];done(e);
      });
     });
    });
   });
  });
 });
}
#endif // MSPS_RECEIPT_IMPLEMENTATION
