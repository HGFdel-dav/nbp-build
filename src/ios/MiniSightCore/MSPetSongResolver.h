#pragma once
#import <Foundation/Foundation.h>
#import "MSPetSongCore.h"
#import "MSPQQCandidateResolver.h"

#import "MSPetSongMetadata.h"
static inline NSArray<NSDictionary *> *MSPSParseCandidates(NSData *data, BOOL detail) {
 if (data.length>262144) return @[];
 id root=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
 if (![root isKindOfClass:NSDictionary.class] || ![root[@"code"] isKindOfClass:NSNumber.class] || [root[@"code"] intValue]!=200)return @[];
 id result=root[@"result"];
 id songs=detail?root[@"songs"]:([result isKindOfClass:NSDictionary.class]?result[@"songs"]:nil);
 if (![songs isKindOfClass:NSArray.class] || [songs count]>100) return @[];
 NSMutableArray *list=[NSMutableArray array]; NSMutableSet *ids=[NSMutableSet set];
 for(id raw in songs) {
  if (![raw isKindOfClass:NSDictionary.class])continue;
  id rawID=raw[@"id"];
  if ([rawID isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)rawID)==CFBooleanGetTypeID()) continue;
  NSString *sid=[rawID isKindOfClass:NSNumber.class]?[rawID stringValue]:rawID;
  if (![sid isKindOfClass:NSString.class]||!MSPSDecimalID([sid UTF8String])||[ids containsObject:sid])continue;
  NSString *title=MSPSSafeText(raw[@"name"]); id album=raw[@"album"]?:raw[@"al"];
  NSString *albumName=[album isKindOfClass:NSDictionary.class]?MSPSSafeText(album[@"name"]):nil;
  id artists=raw[@"artists"]?:raw[@"ar"]; NSMutableArray *names=[NSMutableArray array];
  if (![artists isKindOfClass:NSArray.class]||[artists count]>16)continue;
  BOOL valid=YES;
  for(id a in artists) {NSString *name=[a isKindOfClass:NSDictionary.class]?MSPSSafeText(a[@"name"]):nil;
   if(!name.length){valid=NO;break;} [names addObject:name];}
  NSString *artist=MSPSSafeText([names componentsJoinedByString:@"/"]);
  double duration=MSPSNumber(raw[@"duration"]?:raw[@"dt"])/1000.;
  if (!valid||!title.length||!albumName.length||!artist.length||!isfinite(duration)||duration<=0||duration>7200)continue;
  [ids addObject:sid]; [list addObject:@{@"id":sid,@"title":title,@"artist":artist,@"album":albumName,@"duration":@(duration)}];
  if(list.count==5)break;
 }
 return list;
}
/* A separate ephemeral no-cookie, no-cache, bounded transport. Public metadata
 * only; no login, audio URLs, third-party proxy, account or cookie scraping. */
@interface MSPetSongResolver : NSObject <NSURLSessionDataDelegate>
@property(nonatomic,strong) NSURLSession *session;
@property(nonatomic,strong) NSURLSessionDataTask *task;
@property(nonatomic,strong) NSMutableData *buffer;
@property(nonatomic,copy) void (^completion)(NSArray *,NSInteger);
@property(nonatomic) BOOL detail;
@property(nonatomic,copy) NSString *provider;
@property(nonatomic,copy) NSString *expectedHost;
@property(nonatomic) NSInteger failure;
- (void)search:(NSString *)query provider:(NSString *)provider completion:(void (^)(NSArray *,NSInteger))completion;
- (void)cancel;
@end
@implementation MSPetSongResolver
- (void)search:(NSString *)query provider:(NSString *)provider completion:(void (^)(NSArray *,NSInteger))completion {
 [self cancel]; self.completion=completion; self.failure=0; self.provider=provider;
 if(![@[@"netease",@"qqmusic"] containsObject:provider] || !MSPSSafeText(query).length) {
  self.completion=nil;if(completion)completion(@[],7210);return;
 }
 BOOL qq=[provider isEqual:@"qqmusic"];
 BOOL mid=qq && [query hasPrefix:@"MID:"] && MSPQQSongMIDValid([[query substringFromIndex:4] UTF8String]);
 BOOL detail=mid || ([query hasPrefix:@"ID:"] && MSPSDecimalID([[query substringFromIndex:3] UTF8String]));
 self.detail=detail;
 NSURLComponents *u;
 if (qq) {
  if(detail)u=[NSURLComponents componentsWithURL:MSPQQPublicDetailURL(mid?MSPQQSongMID:MSPQQSongID,[query substringFromIndex:mid?4:3]) resolvingAgainstBaseURL:NO];
  else {
   u=[NSURLComponents componentsWithString:@"https://c.y.qq.com/soso/fcgi-bin/client_search_cp"];
   u.queryItems=@[[NSURLQueryItem queryItemWithName:@"format" value:@"json"],[NSURLQueryItem queryItemWithName:@"n" value:@"5"],
    [NSURLQueryItem queryItemWithName:@"p" value:@"1"],[NSURLQueryItem queryItemWithName:@"w" value:query],
    [NSURLQueryItem queryItemWithName:@"cr" value:@"1"],[NSURLQueryItem queryItemWithName:@"g_tk" value:@"5381"],[NSURLQueryItem queryItemWithName:@"t" value:@"0"]];
  }
 } else {
  u=[NSURLComponents componentsWithString:detail?@"https://music.163.com/api/song/detail/":@"https://music.163.com/api/search/get/web"];
  u.queryItems=detail?@[[NSURLQueryItem queryItemWithName:@"ids" value:[NSString stringWithFormat:@"[%@]",[query substringFromIndex:3]]]]:
   @[[NSURLQueryItem queryItemWithName:@"s" value:query],[NSURLQueryItem queryItemWithName:@"type" value:@"1"],
     [NSURLQueryItem queryItemWithName:@"limit" value:@"5"],[NSURLQueryItem queryItemWithName:@"offset" value:@"0"]];
 }
 self.expectedHost=u.host;
 NSURLSessionConfiguration *c=NSURLSessionConfiguration.ephemeralSessionConfiguration;
 c.HTTPCookieStorage=nil;c.HTTPShouldSetCookies=NO;c.URLCache=nil;c.URLCredentialStorage=nil;
 c.requestCachePolicy=NSURLRequestReloadIgnoringLocalCacheData;c.timeoutIntervalForRequest=8;c.timeoutIntervalForResource=9;
 self.session=[NSURLSession sessionWithConfiguration:c delegate:self delegateQueue:NSOperationQueue.mainQueue];
 self.buffer=[NSMutableData data]; self.task=[self.session dataTaskWithURL:u.URL];[self.task resume];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))handler {
 (void)response;(void)request;if(session==self.session && task==self.task)self.failure=7103;handler(nil);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition,NSURLCredential *))handler {
 (void)session;(void)task;
 if([challenge.protectionSpace.authenticationMethod isEqual:NSURLAuthenticationMethodServerTrust]) handler(NSURLSessionAuthChallengePerformDefaultHandling,nil);
 else handler(NSURLSessionAuthChallengeCancelAuthenticationChallenge,nil);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))handler {
 (void)session;if(task!=self.task){handler(NSURLSessionResponseCancel);return;}
 BOOL valid=[response isKindOfClass:NSHTTPURLResponse.class] && [(NSHTTPURLResponse *)response statusCode]==200 &&
 [response.URL.host isEqual:self.expectedHost] && [response.URL.scheme isEqual:@"https"] && response.expectedContentLength<=262144;
 if(!valid)self.failure=7104;handler(valid?NSURLSessionResponseAllow:NSURLSessionResponseCancel);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
 (void)session;if(task!=self.task)return;
 if(self.buffer.length+data.length>262144){self.failure=7105;[task cancel];return;}
 [self.buffer appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
 if(task!=self.task)return;
 NSInteger code=self.failure?: (error?7106:0);
 NSArray *rows=code?@[]:([self.provider isEqual:@"qqmusic"] ?
  MSPQQParseCandidates(self.buffer,self.detail?MSPQQDetailResponse:MSPQQSearchResponse) : MSPSParseCandidates(self.buffer,self.detail));
 if(!rows.count&&!code)code=7107;
 void (^done)(NSArray *,NSInteger)=self.completion;self.completion=nil;self.task=nil;self.buffer=nil;
 [session finishTasksAndInvalidate];self.session=nil;
 if(done)done(rows,code);
}
- (void)cancel {
 self.completion=nil;[self.task cancel];self.task=nil;[self.session invalidateAndCancel];self.session=nil;self.buffer=nil;
}
@end
