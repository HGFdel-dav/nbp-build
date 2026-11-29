#pragma once
#import <Foundation/Foundation.h>
static inline BOOL MSPetSongCommandLike(NSString *input) {
    NSString *s=[input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    for(NSString *p in @[@"帮我",@"请"]) if([s hasPrefix:p]) {s=[s substringFromIndex:p.length];break;}
    return [s hasPrefix:@"打开"] && [s containsString:@"并播放"];
}
static inline NSInteger MSPetSongSelection(NSString *input) {
    if (![input hasPrefix:@"选歌"]) return -1;
    NSString *n=[[input substringFromIndex:2] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSArray *spoken=@[@"一",@"二",@"三",@"四",@"五"];
    NSUInteger index=[spoken indexOfObject:n]; if(index!=NSNotFound)return (NSInteger)index+1;
    if ([n rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"0123456789"].invertedSet].location!=NSNotFound) return -1;
    return n.length==1 && [n characterAtIndex:0]>='1' && [n characterAtIndex:0]<='5' ? n.integerValue : 0;
}
// Only explicit compound play commands; never infer actions from ordinary chat.
static inline NSDictionary<NSString *, NSString *> *MSPetSongIntent(NSString *input) {
    NSString *s = [input stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    for (NSString *prefix in @[@"帮我", @"请"]) if ([s hasPrefix:prefix]) { s = [s substringFromIndex:prefix.length]; break; }
    if (![s hasPrefix:@"打开"]) return nil;
    NSRange split = [s rangeOfString:@"并播放"];
    if (split.location == NSNotFound) return nil;
    NSString *app = [[s substringWithRange:NSMakeRange(2, split.location - 2)] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@" ，,"]];
    NSString *song = [[s substringFromIndex:NSMaxRange(split)] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if ([song hasPrefix:@"一首"]) song = [song substringFromIndex:2];
    if ([song hasPrefix:@"《"] && [song hasSuffix:@"》"] && song.length > 2) song = [song substringWithRange:NSMakeRange(1, song.length - 2)];
    if (!app.length || app.length > 80 || !song.length || song.length > 200) return nil;
    if ([s rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound) return nil;
    return @{@"app":app, @"song":song};
}
