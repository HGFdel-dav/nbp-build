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
static inline NSString *MSLaunchCanonicalName(NSString *name) {
    // ICU transform, not a list of application aliases or command keywords.
    return [[name precomposedStringWithCanonicalMapping]
        stringByApplyingTransform:@"Traditional-Simplified" reverse:NO] ?: name;
}
static inline NSDictionary *MSLaunchResult(NSString *status, NSString *message, BOOL accepted) {
    return @{@"status": status, @"message": message, @"accepted": @(accepted), @"foreground_verified": @NO};
}
static inline NSDictionary *MSLaunchInstalledResult(NSString *name) {
    if (![name isKindOfClass:NSString.class] || !name.length || name.length > 128 ||
        [name rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].location != NSNotFound ||
        [name rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"/:\\;|&$`"]].location != NSNotFound)
        return MSLaunchResult(@"invalid_name", @"应用名称无效，未打开。", NO);
    @try {
        NSString *canonical = MSLaunchCanonicalName(name);
        id ws = MSLaunchGet(NSClassFromString(@"LSApplicationWorkspace"), @"defaultWorkspace");
        NSArray *apps = MSLaunchGet(ws,@"allInstalledApplications");
        if (![apps isKindOfClass:NSArray.class]) apps = MSLaunchGet(ws,@"allApplications");
        if (![apps isKindOfClass:NSArray.class])
            return MSLaunchResult(@"unavailable", @"无法读取本机应用清单，未打开。", NO);
        NSMutableSet *ids = [NSMutableSet set];
        for (id p in apps) {
            NSString *label = MSLaunchGet(p,@"localizedName");
            if (![label isKindOfClass:NSString.class] || [MSLaunchCanonicalName(label) caseInsensitiveCompare:canonical] != NSOrderedSame) continue;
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
        if (!ids.count) return MSLaunchResult(@"not_found", @"没有找到可启动的同名应用；请核对主屏幕上的名称。", NO);
        if (ids.count != 1) return MSLaunchResult(@"ambiguous", @"有多个同名应用，未打开。请在主屏幕手动选择。", NO);
        SEL s = NSSelectorFromString(@"openApplicationWithBundleID:");
        BOOL accepted = MSLaunchABI(ws,s,@encode(BOOL),YES) && ((BOOL(*)(id,SEL,id))objc_msgSend)(ws,s,ids.anyObject);
        return MSLaunchResult(accepted ? @"accepted" : @"rejected",
            accepted ? [NSString stringWithFormat:@"系统已受理打开「%@」的请求，尚未验证前台显示。", MSLaunchCanonicalName(name)] : @"系统未受理打开请求。", accepted);
    } @catch (__unused NSException *e) {
        return MSLaunchResult(@"uncertain", @"无法确认系统启动结果，不会重试。", NO);
    }
}
static inline NSString *MSLaunchInstalledName(NSString *name) {
    return MSLaunchInstalledResult(name)[@"message"];
}
