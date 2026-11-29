#pragma once
#import <Foundation/Foundation.h>
#import <math.h>
#import "MSPQQCandidateCore.h"
/* Public QQ parser and URL creation, reused by the bounded local resolver.
 * These pure helpers do not dispatch URLs or read accounts/MediaRemote.
 * Host behavioural tests exercise candidate_parser.py; this header is only
 * syntax-checked against the iOS SDK (no Foundation runtime on the host).
 */
typedef NS_ENUM(NSInteger, MSPQQResponseShape) { MSPQQSearchResponse, MSPQQDetailResponse };
static inline BOOL MSPQQJSONNumber(id x) {
 return [x isKindOfClass:NSNumber.class] && CFGetTypeID((__bridge CFTypeRef)x)!=CFBooleanGetTypeID();
}
static inline BOOL MSPQQJSONZero(id x) {
 return MSPQQJSONNumber(x) && !CFNumberIsFloatType((__bridge CFNumberRef)x) && [x longLongValue]==0;
}
static inline NSString *MSPQQText(id x) {
 if(![x isKindOfClass:NSString.class] || ![x length] || [x length]>240 ||
    [x rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound)return nil;
 NSString *s=[[x precomposedStringWithCanonicalMapping] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
 return s.length?s:nil;
}
static inline NSString *MSPQQIDText(id x) {
 if(MSPQQJSONNumber(x)) {
  if(CFNumberIsFloatType((__bridge CFNumberRef)x))return nil;
  x=[x stringValue];
 }
 return [x isKindOfClass:NSString.class] && MSPQQDecimalID([x UTF8String])?x:nil;
}
static inline NSArray<NSDictionary *> *MSPQQParseCandidates(NSData *data, MSPQQResponseShape shape) {
 if(![data isKindOfClass:NSData.class] || data.length>262144)return @[];
 id root=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
 if(![root isKindOfClass:NSDictionary.class] || !MSPQQJSONZero(root[@"code"]))return @[];
 id songs=nil;
 if(shape==MSPQQSearchResponse) {
  id d=root[@"data"],s=[d isKindOfClass:NSDictionary.class]?d[@"song"]:nil;
  songs=[s isKindOfClass:NSDictionary.class]?s[@"list"]:nil;
 } else if(shape==MSPQQDetailResponse) {
  id r=root[@"req_0"],d=[r isKindOfClass:NSDictionary.class]?r[@"data"]:nil;
  if(![r isKindOfClass:NSDictionary.class] || !MSPQQJSONZero(r[@"code"]))return @[];
  songs=[d isKindOfClass:NSDictionary.class]?d[@"tracks"]:nil;
 } else return @[];
 if(![songs isKindOfClass:NSArray.class] || [songs count]>100)return @[];
 NSMutableArray *rows=[NSMutableArray array];
 NSMutableDictionary *ids=[NSMutableDictionary dictionary],*mids=[NSMutableDictionary dictionary];
 for(id raw in songs) {
  if(![raw isKindOfClass:NSDictionary.class] || !MSPQQJSONZero(raw[@"type"]))continue;
  BOOL search=shape==MSPQQSearchResponse;
  NSString *sid=MSPQQIDText(raw[search?@"songid":@"id"]);
  id mid=raw[search?@"songmid":@"mid"];
  if(!sid || ![mid isKindOfClass:NSString.class] || !MSPQQSongMIDValid([mid UTF8String]))continue;
  NSString *title=MSPQQText(search?raw[@"songname"]:(raw[@"title"]?:raw[@"name"]));
  id a=raw[@"album"];
  NSString *album=MSPQQText(search?raw[@"albumname"]:([a isKindOfClass:NSDictionary.class]?(a[@"title"]?:a[@"name"]):nil));
  id singers=raw[@"singer"];
  if(![singers isKindOfClass:NSArray.class] || ![singers count] || [singers count]>16)continue;
  NSMutableArray *names=[NSMutableArray array]; BOOL valid=YES;
  for(id singer in singers) {
   NSString *name=[singer isKindOfClass:NSDictionary.class]?MSPQQText(singer[@"title"]?:singer[@"name"]):nil;
   if(!name){valid=NO;break;} [names addObject:name];
  }
  NSString *artist=MSPQQText([names componentsJoinedByString:@"/"]);
  double duration=MSPQQJSONNumber(raw[@"interval"])?[raw[@"interval"] doubleValue]:NAN;
  if(!valid || !title || !album || !artist || !isfinite(duration) || duration<=0 || duration>7200)continue;
  if((ids[sid] && ![ids[sid] isEqual:mid]) || (mids[mid] && ![mids[mid] isEqual:sid]))return @[];
  if(ids[sid])continue;
  ids[sid]=mid; mids[mid]=sid;
  if(rows.count<5)[rows addObject:@{@"provider":@"qqmusic",@"id":sid,@"songmid":mid,
   @"catalog_namespace":@"qqmusic.songmid",@"catalog_id":mid,@"track_type":@0,
   @"title":title,@"artist":artist,@"album":album,@"duration":@(duration)}];
 }
 return rows;
}
/* iOS JSON parser duplicate-key handling is Foundation-defined; the offline
 * Python oracle additionally rejects duplicate keys. Neither parser consumes
 * account data. Expected inputs are the public official response schemas. */
static inline NSURL *MSPQQPublicDetailURL(MSPQQIdentityKind kind, NSString *identity) {
 if(![identity isKindOfClass:NSString.class] || !MSPQQIdentityValid(kind,identity.UTF8String))return nil;
 id value=kind==MSPQQSongID?@([identity longLongValue]):identity;
 NSDictionary *body=@{@"comm":@{@"ct":@23,@"cv":@1},@"req_0":@{
  @"module":@"music.trackInfo.UniformRuleCtrl",@"method":@"CgiGetTrackInfo",@"param":@{
   @"singer_pmid":@1,(kind==MSPQQSongID?@"ids":@"mids"):@[value],@"types":@[@0]}}};
 NSData *d=[NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
 if(!d)return nil;
 NSURLComponents *u=[NSURLComponents componentsWithString:@"https://u.y.qq.com/cgi-bin/musicu.fcg"];
 u.queryItems=@[[NSURLQueryItem queryItemWithName:@"data" value:[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]]];
 return u.URL;
}
