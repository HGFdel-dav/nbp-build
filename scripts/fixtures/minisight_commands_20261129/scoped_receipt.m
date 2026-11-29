// Actual receipt implementation with a fake scoped reader. No MR/dlopen/network
// is invoked: only MSPSReadScopedReceipt is entered, exactly as the wrapper does.
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#define MSMUSIC_SCOPED_READER_IMPLEMENTATION
#define MSPS_RECEIPT_IMPLEMENTATION
#import "MSPetSongReceipt.h"
@interface ReceiptFixtureReader : MSMusicScopedReader
@property BOOL occupied;
@property BOOL delayed;
@property NSUInteger starts;
@property(copy) NSDictionary *first;
@property(copy) NSDictionary *last;
@property(copy) NSString *source;
@property(copy) NSString *reason;
@property uint32_t state;
@property int pid;
@property(copy) MSMusicScopedCompletion pending;
- (void)deliver;
@end
@implementation ReceiptFixtureReader
@synthesize first=_fixtureFirst, state=_fixtureState;
- (BOOL)busy{return _occupied;}
- (void)start:(MSMusicScopedCompletion)done {
 ++_starts;_pending=[done copy];if(!_delayed)[self deliver];
}
- (void)deliver {
 MSMusicScopedCompletion done=_pending;_pending=nil;
 if(done)done(_fixtureFirst,_last,_fixtureState,_source,_pid,_reason);
}
@end
static NSDictionary *Track(void) {
 double wall=NSDate.date.timeIntervalSince1970;
 return @{ @"title":@"fixture",@"artist":@"fixture-artist",@"album":@"fixture-album",
 @"duration":@120,@"elapsed":@12,@"rate":@1,@"wall_stamp":@(wall-.1),@"opaque":@"UNMAPPED-ID" };
}
static ReceiptFixtureReader *Fresh(void) {
 ReceiptFixtureReader *r=[ReceiptFixtureReader new];r.first=Track();r.last=r.first;
 r.source=@"com.netease.cloudmusic";r.state=1;r.pid=123;r.reason=@"ok";
 MSPSScopedReceiptReader=r;return r;
}
int main(void){@autoreleasepool{
 ReceiptFixtureReader *r=Fresh();__block NSDictionary *sample=nil;__block NSUInteger calls=0;
 MSPSReadScopedReceipt(@"com.netease.cloudmusic",^BOOL{return YES;},^(NSDictionary *d){sample=d;++calls;});
 NSCAssert(calls==1 && [sample[@"source_coherent"]boolValue] && [sample[@"playing"]boolValue],@"scoped source proof");
 NSCAssert(sample[@"catalog_id"]==nil && sample[@"catalog_namespace"]==nil && sample[@"opaque"]==nil,@"no fabricated catalog proof");
 NSCAssert(MSPSValidatedReceipt(sample)!=nil && [sample[@"elapsed"]doubleValue]>=12,@"real receipt schema and progress");
 MSPSWanted w={"com.netease.cloudmusic","fixture","fixture-artist","fixture-album","347230",120,NSDate.date.timeIntervalSince1970-1};
 MSPSEvidence e={.bundle="com.netease.cloudmusic",.title="fixture",.artist="fixture-artist",.album="fixture-album",.duration=120,
 .elapsed=[sample[@"elapsed"]doubleValue],.rate=1,.wall_stamp=[sample[@"wall_stamp"]doubleValue],
 .read_started=[sample[@"read_started"]unsignedLongLongValue],.sampled=[sample[@"sampled"]unsignedLongLongValue],.playing=1,.source_coherent=1};
 NSCAssert(MSPSEvidenceGrade(&w,&e,e.read_started,MSPSNow(),NSDate.date.timeIntervalSince1970)==1,@"bound metadata grade not exact ID");
 for(int n=0;n<5;n++) {
  r=Fresh();calls=0;sample=nil;
  if(n==0)r.source=@"com.tencent.QQMusic";
  if(n==1)r.state=2;
  if(n==2)r.pid=0;
  if(n==3){NSMutableDictionary *d=[r.last mutableCopy];d[@"title"]=@"different";r.last=d;}
  if(n==4)r.reason=@"multiple_playing";
  MSPSReadScopedReceipt(@"com.netease.cloudmusic",^BOOL{return YES;},^(NSDictionary *d){++calls;sample=d;});
  NSCAssert(calls==1 && !sample,@"invalid scoped observation rejected");
 }
 r=Fresh();r.occupied=YES;calls=0;
 MSPSReadScopedReceipt(@"com.netease.cloudmusic",^BOOL{return YES;},^(NSDictionary *d){NSCAssert(!d,@"busy rejects");++calls;});
 NSCAssert(calls==1 && r.starts==0,@"no replacement or global fallback");
 r=Fresh();r.delayed=YES;calls=0;__block BOOL current=YES;
 MSPSReadScopedReceipt(@"com.netease.cloudmusic",^BOOL{return current;},^(NSDictionary *d){(void)d;++calls;});
 current=NO;[r deliver];NSCAssert(calls==0,@"late cancelled receipt cannot finish action");
 puts("RECEIPT_SCOPED_PASS: actual receipt normalization, bound-not-ID grading, mismatch, no-fallback, cancellation");
}return 0;}
