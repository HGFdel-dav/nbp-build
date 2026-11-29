#pragma once
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <string.h>

// Narrow command namespace, so ordinary prose and general tool requests
// (including opening a file or URL) stay on their existing approval path.
#import "MSPetAppNameRange.h"
static inline NSString *MSLaunchName(NSString *text) {
    const char *bytes = text.UTF8String;
    if (!bytes || strlen(bytes) != [text lengthOfBytesUsingEncoding:NSUTF8StringEncoding]) return nil;
    size_t offset = 0, n = MSPetAppNameRange(bytes, &offset);
    return n ? [[NSString alloc] initWithBytes:bytes + offset length:n encoding:NSUTF8StringEncoding] : nil;
}
static inline BOOL MSLaunchFinalDraft(NSString *state, BOOL final, id reason, NSString *text) {
    return final && [state isEqual:@"finished"] && !reason && text.length > 0;
}
static inline NSString *MSLaunchChoose(NSString *name, NSSet *ids, BOOL (^open)(NSString *)) {
    if (!ids.count) return @"没有找到可启动的同名应用；请核对主屏幕上的名称。";
    if (ids.count != 1) return @"有多个应用叫这个名字，未打开。请在主屏幕手动选择。";
    return open(ids.anyObject) ? [NSString stringWithFormat:@"系统已受理打开「%@」的请求。", name]
                               : @"系统未受理打开请求。";
}
static inline BOOL MSLaunchABI(id obj, SEL sel, const char *ret, BOOL argument) {
    NSMethodSignature *s = [obj methodSignatureForSelector:sel];
    return [obj respondsToSelector:sel] && s.numberOfArguments == (argument ? 3u : 2u) &&
        !strcmp(s.methodReturnType,ret) && (!argument || !strcmp([s getArgumentTypeAtIndex:2],"@"));
}
static inline id MSLaunchGet(id obj, NSString *key) {
    SEL s = NSSelectorFromString(key);
    return MSLaunchABI(obj,s,"@",NO) ? ((id(*)(id,SEL))objc_msgSend)(obj,s) : nil;
}
static inline BOOL MSLaunchBlocked(id proxy, NSString *key, BOOL missing) {
    SEL s = NSSelectorFromString(key);
    if (![proxy respondsToSelector:s]) return missing;
    return !MSLaunchABI(proxy,s,@encode(BOOL),NO) || ((BOOL(*)(id,SEL))objc_msgSend)(proxy,s);
}
static inline NSString *MSLaunchInstalledName(NSString *name) {
    if (!name.length || name.length > 128 || [name rangeOfCharacterFromSet:
        [NSCharacterSet characterSetWithCharactersInString:@"/:\\;|&$`\n\r"]].location != NSNotFound)
        return @"请只发送“打开应用”加主屏幕上的应用名称。";
    @try {
        id ws = MSLaunchGet(NSClassFromString(@"LSApplicationWorkspace"), @"defaultWorkspace");
        NSArray *apps = MSLaunchGet(ws,@"allInstalledApplications");
        if (![apps isKindOfClass:NSArray.class]) apps = MSLaunchGet(ws,@"allApplications");
        if (![apps isKindOfClass:NSArray.class]) return @"无法读取本机应用清单，未打开。";
        NSMutableSet *ids = [NSMutableSet set];
        for (id p in apps) {
            NSString *label = MSLaunchGet(p,@"localizedName");
            if (![label isKindOfClass:NSString.class] || [label caseInsensitiveCompare:name] != NSOrderedSame) continue;
            NSString *bid = MSLaunchGet(p,@"applicationIdentifier");
            if (![bid isKindOfClass:NSString.class] || !bid.length || MSLaunchBlocked(p,@"isLaunchProhibited",YES) ||
                MSLaunchBlocked(p,@"isRestricted",NO) || MSLaunchBlocked(p,@"isPlaceholder",NO)) continue;
            NSURL *url = MSLaunchGet(p,@"bundleURL");
            if (![url isKindOfClass:NSURL.class] || !url.isFileURL) continue;
            NSDictionary *info = [NSBundle bundleWithURL:url].infoDictionary;
            if (![info[@"CFBundlePackageType"] isEqual:@"APPL"] || ![info[@"CFBundleIdentifier"] isEqual:bid] ||
                [info[@"SBInternalApp"] boolValue] || [info[@"SBAppTags"] containsObject:@"hidden"] ||
                [MSLaunchGet(p,@"appTags") containsObject:@"hidden"]) continue;
            [ids addObject:bid];
        }
        return MSLaunchChoose(name,ids,^BOOL(NSString *bid) {
            SEL s = NSSelectorFromString(@"openApplicationWithBundleID:");
            return MSLaunchABI(ws,s,@encode(BOOL),YES) && ((BOOL(*)(id,SEL,id))objc_msgSend)(ws,s,bid);
        });
    } @catch (__unused NSException *e) { return @"无法确认系统启动结果，不会重试。"; }
}
