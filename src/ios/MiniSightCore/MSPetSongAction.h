#pragma once
#import <UIKit/UIKit.h>
#import "MSPetSongReceipt.h"
#import "MSPetSongResolver.h"
#import "MSPetSongSampleRelay.h"
#import "MiniSightLog.h"

/* Codes survive the existing diagnostic allowlist. Never log app/song names,
 * IDs, URLs, response bodies, credentials or NSError descriptions. */
static inline void MSPSDiag(NSString *stage,NSString *result,NSInteger code,uint64_t generation,NSUInteger count) {
 MSDiagEvent(@"music",stage,result,@{@"code":@(code),@"generation":@(generation),@"count":@(count),@"route":@"controller"});
}
static inline NSInteger MSPSInstalledTarget(NSString *name, NSString * __autoreleasing *providerOut) {
 @try {
  id ws=MSLaunchGet(NSClassFromString(@"LSApplicationWorkspace"),@"defaultWorkspace");
  id apps=MSLaunchGet(ws,@"allInstalledApplications");
  if(![apps isKindOfClass:NSArray.class])apps=MSLaunchGet(ws,@"allApplications");
  if(![apps isKindOfClass:NSArray.class])return 7201;
  NSMutableSet *matches=[NSMutableSet set],*owners=[NSMutableSet set],*qqOwners=[NSMutableSet set];
  for(id p in apps) {
   NSString *bid=MSLaunchGet(p,@"applicationIdentifier");NSURL *url=MSLaunchGet(p,@"bundleURL");
   if(![bid isKindOfClass:NSString.class]||!bid.length||![url isKindOfClass:NSURL.class]||!url.isFileURL)continue;
   NSDictionary *info=[NSBundle bundleWithURL:url].infoDictionary;
   if(![info[@"CFBundlePackageType"] isEqual:@"APPL"]||![info[@"CFBundleIdentifier"] isEqual:bid])continue;
   id types=info[@"CFBundleURLTypes"];
   if([types isKindOfClass:NSArray.class])for(id type in types) {
    id schemes=[type isKindOfClass:NSDictionary.class]?type[@"CFBundleURLSchemes"]:nil;
    if([schemes isKindOfClass:NSArray.class])for(id scheme in schemes) {
     if([scheme isKindOfClass:NSString.class]&&[scheme caseInsensitiveCompare:@"orpheus"]==NSOrderedSame)[owners addObject:bid];
     if([scheme isKindOfClass:NSString.class]&&[scheme caseInsensitiveCompare:@"qqmusic"]==NSOrderedSame)[qqOwners addObject:bid];
    }
   }
   NSString *label=MSLaunchGet(p,@"localizedName");
   if(![label isKindOfClass:NSString.class]||[label caseInsensitiveCompare:name]!=NSOrderedSame)continue;
   if(MSLaunchBlocked(p,@"isLaunchProhibited",YES)||MSLaunchBlocked(p,@"isRestricted",NO)||
     MSLaunchBlocked(p,@"isPlaceholder",NO)||[info[@"SBInternalApp"] boolValue]||
     [info[@"SBAppTags"] containsObject:@"hidden"]||[MSLaunchGet(p,@"appTags") containsObject:@"hidden"])continue;
   [matches addObject:bid];
  }
  if(!matches.count)return 7202;if(matches.count!=1)return 7203;
  NSString *bid=matches.anyObject;
  if([bid isEqual:@"com.netease.cloudmusic"]) {
   if(owners.count!=1||![owners containsObject:bid])return 7205;
   if(providerOut)*providerOut=@"netease";return 0;
  }
  if([bid isEqual:@"com.tencent.QQMusic"]) {
   if(qqOwners.count!=1||![qqOwners containsObject:bid])return 7205;
   if(providerOut)*providerOut=@"qqmusic";return 0;
  }
  return 7204;
 } @catch(__unused NSException *e){return 7201;}
}
@interface MSPetSongAction : NSObject {
 MSPSMachine _machine;
}
@property(nonatomic,strong) MSPetSongResolver *resolver;
@property(nonatomic,strong) NSTimer *timer;
@property(nonatomic,copy) NSArray<NSDictionary *> *candidates;
@property(nonatomic,copy) NSDictionary *selected;
@property(nonatomic,copy) NSString *appName;
@property(nonatomic,copy) NSString *provider;
@property(nonatomic,copy) NSString *containerPath;
@property(nonatomic,copy) void (^update)(NSString *notice,BOOL busy,BOOL terminal);
@property(nonatomic) double requestedWall;
@property(nonatomic) BOOL reading;
@property(nonatomic,readonly) BOOL active;
@property(nonatomic,readonly) BOOL choosing;
@property(nonatomic,readonly) BOOL awaitingReceipt;
@property(nonatomic) UIBackgroundTaskIdentifier backgroundReceiptTask;
@property(nonatomic) BOOL finalized;
@property(nonatomic) NSInteger lastResultCode;
@property(nonatomic,copy) NSString *relayNonce;
- (void)start:(NSDictionary *)intent;
- (void)choose:(NSUInteger)index;
- (void)cancel:(BOOL)notify;
@end
@implementation MSPetSongAction
- (instancetype)init { if((self=[super init]))_backgroundReceiptTask=UIBackgroundTaskInvalid;return self; }
- (BOOL)awaitingReceipt { return _machine.state==MSPSDispatching || _machine.state==MSPSWaiting; }
- (void)beginFiniteReceiptTask {
 if(![NSBundle.mainBundle.bundleIdentifier isEqual:@"com.openminis.app"] || self.backgroundReceiptTask!=UIBackgroundTaskInvalid)return;
 __weak typeof(self) weak=self;uint64_t generation=_machine.generation;
 __block UIBackgroundTaskIdentifier task=UIBackgroundTaskInvalid;
 task=[UIApplication.sharedApplication beginBackgroundTaskWithName:@"MiniSightSongReceipt" expirationHandler:^{
  dispatch_async(dispatch_get_main_queue(),^{
   MSPetSongAction *s=weak;
   if(!s||s.backgroundReceiptTask!=task)return; // Already ended by cleanup/dealloc, or a different task now owns it.
   [UIApplication.sharedApplication endBackgroundTask:task];s.backgroundReceiptTask=UIBackgroundTaskInvalid;
   if(s->_machine.generation!=generation||s.finalized)return;
   s->_machine.state=MSPSTimedOut;
   [s finish:@"系统结束了有限回执等待；已提交的点歌请求不能撤回，尚未确认播对，不会重试。" code:7304];
  });
 }];
 self.backgroundReceiptTask=task;
}
- (BOOL)active {return MSPSActive(&_machine);}
- (BOOL)choosing {return _machine.state==MSPSChoosing;}
- (void)cleanup {
 if(self.relayNonce.length){MSPSRelayClear(self.containerPath,self.relayNonce);self.relayNonce=nil;}
 if(self.backgroundReceiptTask!=UIBackgroundTaskInvalid) {
  [UIApplication.sharedApplication endBackgroundTask:self.backgroundReceiptTask];self.backgroundReceiptTask=UIBackgroundTaskInvalid;
 }
 [self.timer invalidate];self.timer=nil;[self.resolver cancel];self.resolver=nil;
 self.candidates=nil;self.selected=nil;self.appName=nil;self.reading=NO;
}
- (void)finish:(NSString *)notice code:(NSInteger)code {
 if(self.finalized)return;self.finalized=YES;self.lastResultCode=code;
 MSPSDiag(@"finish",_machine.state==MSPSObserved||_machine.state==MSPSVerified?@"ok":@"failed",code,_machine.generation,0);
 [self cleanup];if(self.update)self.update(notice,NO,YES);
}
- (void)cancel:(BOOL)notify {
 if(self.finalized){[self cleanup];return;}
 if(!self.active && _machine.state!=MSPSTimedOut){[self cleanup];return;}
 BOOL submitted=_machine.state==MSPSDispatching||_machine.state==MSPSWaiting;
 MSPSCancel(&_machine);self.finalized=YES;MSPSDiag(@"cancel",@"cancelled",submitted?7302:7301,_machine.generation,0);[self cleanup];
 if(notify&&self.update)self.update(submitted?@"已停止等待点歌回执。已送交系统的请求不能撤回；没有向播放器发送停止命令。":@"已取消点歌；没有发送播放请求。",NO,YES);
}
- (BOOL)current:(uint64_t)g {
 if(g!=_machine.generation||self.finalized)return NO;
 if(MSPSTimeoutNeedsFinish(&_machine,self.finalized) || MSPSTick(&_machine,MSPSNow())) {
  BOOL sent=_machine.dispatched!=0;
  [self finish:sent?@"点歌请求已超时，未取得足够的新鲜播放证据，不能确认播对；不会自动重试。":@"点歌查询或选择已超时；没有发送播放请求。" code:7303];return NO;
 }
 return self.active;
}
- (void)readSampleProbe:(BOOL)probe current:(BOOL (^)(void))current done:(void (^)(BOOL,NSDictionary *))done {
 NSString *bundle=[self.provider isEqual:@"qqmusic"]?@"com.tencent.QQMusic":@"com.netease.cloudmusic";
 if(MSPSReceiptAvailable()) {
  if(probe){if(current())done(YES,nil);return;}
  MSPSReadReceipt(bundle,current,^(NSDictionary *sample){done(YES,sample);});
 } else self.relayNonce=MSPSRelaySample(self.containerPath,bundle,probe,current,done);
}
- (void)start:(NSDictionary *)intent {
 NSCAssert(NSThread.isMainThread,@"song action main-thread only");[self cancel:NO];
 MSPSBegin(&_machine,MSPSNow());self.finalized=NO;self.appName=intent[@"app"];
 MSPSDiag(@"request",@"pending",7100,_machine.generation,0);
 NSString *provider=nil; NSInteger gate=MSPSInstalledTarget(self.appName,&provider);
 if(gate){_machine.state=MSPSFailed;
  NSString *message=gate==7204?@"这个播放器尚无经过核对的点歌适配；未打开、未播放。":
    gate==7203?@"有多个可启动的同名应用，无法确认点歌目标；未打开、未播放。":
    gate==7202?@"未找到可启动的同名应用；请核对主屏幕名称。未打开、未播放。":
    @"无法确认已安装播放器及其唯一协议归属；未打开、未播放。";
  [self finish:message code:gate];return;
 }
 self.provider=provider;
 if(!MSPSReceiptAvailable()&&!self.containerPath.length){_machine.state=MSPSFailed;[self finish:@"当前宿主没有可用的播放回执路径；没有打开应用或发送播放请求。" code:7206];return;}
 __weak typeof(self) weak=self;
 self.timer=[NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(__unused NSTimer *t){[weak tick];}];
 [NSRunLoop.mainRunLoop addTimer:self.timer forMode:NSRunLoopCommonModes];
 uint64_t g=_machine.generation;
 if(self.update)self.update(@"正在检查播放回执通路；尚未查询或请求播放。",YES,NO);
 [self readSampleProbe:YES current:^BOOL{MSPetSongAction *s=weak;return s&&[s current:g];} done:^(BOOL available,__unused NSDictionary *sample){
  MSPetSongAction *s=weak;if(!s||![s current:g])return;
  if(!available){s->_machine.state=MSPSFailed;[s finish:@"播放回执通路不可用或设备已锁定；没有打开应用或请求播放。" code:7206];return;}
  [s resolveIntent:intent generation:g];
 }];
}
- (void)resolveIntent:(NSDictionary *)intent generation:(uint64_t)g {
 __weak typeof(self) weak=self;
 if(self.update)self.update(@"正在匿名查询公开歌曲候选；不会自动选择或开始播放。",YES,NO);
 self.resolver=[MSPetSongResolver new];
 [self.resolver search:intent[@"song"] provider:self.provider completion:^(NSArray *rows,NSInteger code){
  MSPetSongAction *s=weak;if(!s||![s current:g]||s->_machine.state!=MSPSResolving)return;
  MSPSDiag(@"parse",code?@"failed":@"ok",code?:7101,g,rows.count);
  if(!MSPSResolved(&s->_machine,g,MSPSNow(),(unsigned)rows.count)){[s finish:@"公开查询没有返回可核验候选（可能网络失败或无结果）；未打开、未播放。" code:code?:7107];return;}
  s.candidates=rows;NSMutableString *text=[NSMutableString stringWithString:@"请选择确切版本（候选并非完整曲库）：\n"];
  [rows enumerateObjectsUsingBlock:^(NSDictionary *r,NSUInteger i,__unused BOOL *stop){
   [text appendFormat:@"%lu. %@ — %@ · %@ · %.0f秒 · ID:%@\n",(unsigned long)i+1,r[@"title"],r[@"artist"],r[@"album"],[r[@"duration"] doubleValue],r[@"id"]];
  }];
  [text appendString:@"发送“选歌 1”（替换序号）才会请求播放；或发送“取消点歌”。60秒内有效。即使只有一个候选也需确认。"];
  MSPSDiag(@"picker",@"pending",7102,g,rows.count);if(s.update)s.update(text,NO,NO);
 }];
}
- (void)choose:(NSUInteger)index {
 NSCAssert(NSThread.isMainThread,@"song selection main-thread only");
 uint64_t g=_machine.generation;if(![self current:g])return;
 if(!self.choosing||!index||index>self.candidates.count){MSPSDiag(@"picker",@"skipped",7207,g,0);if(self.update)self.update(@"序号无效；请使用当前候选中的序号，或发送“取消点歌”。",NO,NO);return;}
 // Revalidate installation/ownership after the human-selection delay.
 NSString *provider=nil; NSInteger gate=MSPSInstalledTarget(self.appName,&provider);
 if(gate||![provider isEqual:self.provider]){_machine.state=MSPSFailed;[self finish:@"播放器安装或协议归属已变化；没有发送播放请求。" code:gate?:7205];return;}
 self.selected=self.candidates[index-1];char bytes[2048];
 BOOL qq=[self.provider isEqual:@"qqmusic"];
 BOOL urlOK=qq ? MSPQQBuildSongURL(MSPQQSongMID,[self.selected[@"songmid"] UTF8String],0,bytes,sizeof(bytes)) :
  MSPSNeteaseURL([self.selected[@"id"] UTF8String],bytes,sizeof(bytes));
 if(!urlOK){_machine.state=MSPSFailed;[self finish:@"歌曲ID或命名空间无效；没有发送播放请求。" code:7208];return;}
 if(!MSPSChoose(&_machine,g,MSPSNow(),(unsigned)index)){[self current:g];return;}
 [self beginFiniteReceiptTask];
 if(![self current:g])return;
 self.requestedWall=NSDate.date.timeIntervalSince1970;
 NSURL *url=[NSURL URLWithString:[NSString stringWithUTF8String:bytes]];
 MSPSDiag(@"send",@"pending",7400,g,0);
 if(self.update)self.update(@"正在向所选播放器提交指定歌曲请求；系统受理不等于开始播放。",YES,NO);
 __weak typeof(self) weak=self;
 [UIApplication.sharedApplication openURL:url options:@{} completionHandler:^(BOOL accepted){
  dispatch_async(dispatch_get_main_queue(), ^{
   MSPetSongAction *s=weak;if(!s||![s current:g])return;
   if(!MSPSAccepted(&s->_machine,g,MSPSNow(),accepted)){[s current:g];return;}
   MSPSDiag(@"callback",accepted?@"pending":@"failed",accepted?7401:7402,g,0);
   if(!accepted)[s finish:@"系统未受理指定歌曲链接；不能确认播放，不会自动重试。" code:7402];
   else if(s.update)s.update(@"系统已受理点歌链接，正在核验实际播放器状态；尚未确认播放。",YES,NO);
  });
 }];
}
- (void)tick {
 uint64_t g=_machine.generation;if(![self current:g]||_machine.state!=MSPSWaiting||self.reading)return;
 self.reading=YES;__weak typeof(self) weak=self;
 NSString *bundle=[self.provider isEqual:@"qqmusic"]?@"com.tencent.QQMusic":@"com.netease.cloudmusic";
 [self readSampleProbe:NO current:^BOOL{MSPetSongAction *s=weak;return s&&[s current:g]&&s->_machine.state==MSPSWaiting;} done:^(__unused BOOL available,NSDictionary *d){
  MSPetSongAction *s=weak;if(!s||![s current:g])return;s.reading=NO;
  NSDictionary *r=s.selected;
  d=MSPSValidatedReceipt(d);
  MSPSWanted wanted={bundle.UTF8String,[r[@"title"] UTF8String],[r[@"artist"] UTF8String],
   [r[@"album"] UTF8String],[r[@"id"] UTF8String],[r[@"duration"] doubleValue],s.requestedWall};
  MSPSEvidence e={.bundle=[d[@"bundle"] UTF8String],.title=[d[@"title"] UTF8String],
   .artist=[d[@"artist"] UTF8String],.album=[d[@"album"] UTF8String],
   .duration=[d[@"duration"] doubleValue],.elapsed=[d[@"elapsed"] doubleValue],.rate=[d[@"rate"] doubleValue],
   .wall_stamp=[d[@"wall_stamp"] doubleValue],.read_started=[d[@"read_started"] unsignedLongLongValue],
   .sampled=[d[@"sampled"] unsignedLongLongValue],.playing=[d[@"playing"] boolValue],.source_coherent=[d[@"source_coherent"] boolValue]};
  int outcome=MSPSObserve(&s->_machine,g,MSPSNow(),NSDate.date.timeIntervalSince1970,&wanted,&e);
  if(s->_machine.state==MSPSTimedOut){[s current:g];return;}
  MSPSDiag(@"sample",outcome==3?@"source":(outcome?@"ok":@"pending"),outcome==3?7503:(outcome?7501:7500),g,0);
  // Native MR provider intentionally supplies no catalog ID. A metadata match
  // is observable playback, NOT proof of the selected provider ID or causation.
  if(outcome==3)[s finish:@"系统全局音乐信息与所选歌名、歌手、专辑和时长相符，且报告播放位置前进；但无法证明来自所选播放器，也没有曲库ID回执，不能确认播对。不会自动重试。" code:7503];
  else if(outcome==1)[s finish:@"观察到所选播放器报告的歌名、歌手、专辑、总时长相符，且两次新鲜播放状态和对应位置前进；系统没有提供可核验的曲库歌曲ID，因此不能确认就是所点ID，也不能证明由本次请求触发。" code:7501];
  else if(outcome==2)[s finish:@"已取得来源、歌曲ID及连续播放进度一致的回执；确认所选歌曲当前正在播放（不证明由本次请求触发）。" code:7502];
 }];
}
- (void)dealloc {
 [_timer invalidate];[_resolver cancel];
 if(_backgroundReceiptTask!=UIBackgroundTaskInvalid)[UIApplication.sharedApplication endBackgroundTask:_backgroundReceiptTask];
}
@end
