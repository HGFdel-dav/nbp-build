#pragma once
#import <Foundation/Foundation.h>
#import <math.h>
static inline NSString *MSPSSafeText(id value) {
 if (![value isKindOfClass:NSString.class] || ![value length] || [value length]>240 ||
     [value rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location!=NSNotFound) return nil;
 return [[value precomposedStringWithCanonicalMapping] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}
static inline double MSPSNumber(id value) {
 if (![value isKindOfClass:NSNumber.class] || CFGetTypeID((__bridge CFTypeRef)value)==CFBooleanGetTypeID())return NAN;
 return [value doubleValue];
}
static inline NSDictionary *MSPSValidatedReceipt(id raw) {
 if(![raw isKindOfClass:NSDictionary.class])return nil;
 for(NSString *key in @[@"bundle",@"title",@"artist",@"album"])if(!MSPSSafeText(raw[key]).length)return nil;
 for(NSString *key in @[@"duration",@"elapsed",@"rate",@"wall_stamp",@"read_started",@"sampled"])
  if(!isfinite(MSPSNumber(raw[key])))return nil;
 for(NSString *key in @[@"playing",@"source_coherent"]) {
  id value=raw[key];
  if(![value isKindOfClass:NSNumber.class]||CFGetTypeID((__bridge CFTypeRef)value)!=CFBooleanGetTypeID())return nil;
 }
 for(NSString *key in @[@"read_started",@"sampled"]) {
  double value=MSPSNumber(raw[key]);
  if(value<1||value>9007199254740991.||floor(value)!=value)return nil;
 }
 return raw;
}
