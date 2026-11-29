#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#include <stdint.h>
#include <assert.h>
#define MINISIGHT_BRIDGE_IO_H
static NSMutableDictionary *disk;
static NSUInteger writes,posts,reads;
static uint64_t fakeNow=10000;
static uint64_t MSPSNow(void){return fakeNow;}
static NSDictionary *MSBridgeRead(NSString *c,NSString *n,NSUInteger max){(void)c;(void)max;return disk[n];}
static BOOL MSBridgeWrite(NSString *c,NSString *n,NSDictionary *v){(void)c;disk[n]=[v copy];writes++;return YES;}
static void MSBridgePost(NSString *n){(void)n;posts++;}
static void MSDiagEvent(NSString *a,NSString *b,NSString *c,NSDictionary *d){(void)a;(void)b;(void)c;(void)d;}
#define MSPetSongReceipt_h_IGNORED 1
// Dependency seam only: no native MR calls, networking or device effects.
static BOOL MSPSReceiptAvailable(void){return YES;}
static void MSPSReadReceipt(NSString *b,BOOL(^current)(void),void(^done)(NSDictionary *)) {(void)b;if(current())done(@{});}
#import "MSPetSongMetadata.h"
#import "MSPetSongSamplePolicy.h"
#define MSPS_RELAY_LOCK_DEPENDENCY 1
static BOOL MSPSRelayLocked(NSString *container,void (^body)(void)){(void)container;body();return YES;}
// PRODUCTION_RELAY_BODY
int main(void){@autoreleasepool{
 disk=[NSMutableDictionary dictionary];
 NSString *nonce=NSUUID.UUID.UUIDString;
 NSDictionary *request=@{@"schema":@1,@"request":nonce,@"issued":@(fakeNow),@"bundle":@"com.tencent.QQMusic",@"probe":@YES};
 disk[@"song-sample-request.json"]=request;
 __block BOOL on=YES;BOOL (^eligible)(void)=^BOOL{return on;};
 BOOL (^canRead)(void)=^BOOL{return YES;};
 __block void (^pending)(NSDictionary *);
 __block BOOL (^pendingCurrent)(void);
 void (^reader)(NSString *,BOOL(^)(void),void(^)(NSDictionary *))=^(NSString *b,BOOL(^current)(void),void(^done)(NSDictionary *)) {
  assert([b isEqual:@"com.tencent.QQMusic"]);assert(current());reads++;pending=done;pendingCurrent=current;
 };
 MSPSRelayServeWithReader(@"private",eligible,canRead,reader);
 assert(reads==0);assert([disk[@"song-sample-response.json"][@"request"] isEqual:nonce]);
 assert([disk[@"song-sample-response.json"][@"available"] boolValue]);
 NSUInteger before=writes;MSPSRelayServeWithReader(@"private",eligible,canRead,reader);assert(writes==before);
 NSMutableDictionary *r=[request mutableCopy];r[@"probe"]=@NO;r[@"request"]=NSUUID.UUID.UUIDString;disk[@"song-sample-request.json"]=r;
 MSPSRelayServeWithReader(@"private",eligible,canRead,reader);assert(reads==1);
 void (^old)(NSDictionary *)=pending;
 NSMutableDictionary *r2=[r mutableCopy];r2[@"request"]=NSUUID.UUID.UUIDString;disk[@"song-sample-request.json"]=r2;
 MSPSRelayServeWithReader(@"private",eligible,canRead,reader);assert(reads==2);
 before=writes;old(@{@"title":@"old"});assert(writes==before);
 on=NO;pending(@{@"title":@"locked"});assert(writes==before);on=YES;
 fakeNow+=1501;pending(@{@"title":@"late"});assert(writes==before);
 fakeNow=10000;MSPSRelayClear(@"private",r2[@"request"]);assert(!pendingCurrent());
 before=writes;pending(@{@"title":@"cancelled"});assert(writes==before);
 r[@"issued"]=@1;disk[@"song-sample-request.json"]=r;
 MSPSRelayServeWithReader(@"private",eligible,canRead,reader);assert(writes==before);
 r[@"issued"]=@(fakeNow);r[@"bundle"]=@"com.bad";disk[@"song-sample-request.json"]=r;
 MSPSRelayServeWithReader(@"private",eligible,canRead,reader);assert(writes==before);
 r[@"bundle"]=@"com.tencent.QQMusic";r[@"request"]=@"bad-id";disk[@"song-sample-request.json"]=r;
 MSPSRelayServeWithReader(@"private",eligible,canRead,reader);assert(writes==before);
 puts("NATIVE PASS: actual passive relay server claims once; old owner/lock/stale/bad request rejected; MR/disk are fixtures");return 0;
}}
