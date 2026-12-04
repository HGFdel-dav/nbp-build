#import "MinisGeckoLifecycle.h"
#import <objc/message.h>
#import <objc/runtime.h>

// A real upstream AppShellDelegate receives Gecko's thermal/memory/scene
// lifecycle notifications. SwiftUI keeps UIApplication.shared.delegate and all
// original Minis AppDelegate/SceneDelegate routing, including iSH and sharing.
static id<UIApplicationDelegate> engineDelegate;
static NSMutableArray<id> *lifecycleObservers;

// Queried by the framework only in the main App, on the main queue. The Helper
// does not call UIApplication.sharedApplication or hold foreground scenes.
__attribute__((visibility("default"))) BOOL MinisGeckoHasForegroundScene(void) {
    if (!NSThread.isMainThread) return NO;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState == UISceneActivationStateForegroundActive ||
            scene.activationState == UISceneActivationStateForegroundInactive) return YES;
    }
    return NO;
}

BOOL MinisGeckoPrepareLifecycle(void) {
    if (![NSThread isMainThread]) return NO;
    if (engineDelegate) return YES;
    Class cls = NSClassFromString(@"AppShellDelegate");
    if (!cls || !class_conformsToProtocol(cls, @protocol(UIApplicationDelegate))) return NO;
    engineDelegate = [[cls alloc] init];
    return engineDelegate != nil;
}

BOOL MinisGeckoDidFinishLaunching(UIApplication *app, NSDictionary *options) {
    if (!MinisGeckoPrepareLifecycle()) return NO;
    static BOOL launched = NO;
    if (launched) return YES;
    launched = YES;
    BOOL accepted = YES;
    if ([engineDelegate respondsToSelector:@selector(application:didFinishLaunchingWithOptions:)]) {
        accepted = [engineDelegate application:app didFinishLaunchingWithOptions:options];
    }
    if (!accepted) return NO;
    lifecycleObservers = [NSMutableArray array];
    NSDictionary<NSNotificationName, NSString *> *routes = @{
        UIApplicationDidBecomeActiveNotification: @"applicationDidBecomeActive:",
        UIApplicationWillResignActiveNotification: @"applicationWillResignActive:",
        UIApplicationDidEnterBackgroundNotification: @"applicationDidEnterBackground:",
        UIApplicationWillEnterForegroundNotification: @"applicationWillEnterForeground:",
        UIApplicationDidReceiveMemoryWarningNotification: @"applicationDidReceiveMemoryWarning:",
        UIApplicationWillTerminateNotification: @"applicationWillTerminate:",
        UIApplicationSignificantTimeChangeNotification: @"applicationSignificantTimeChange:",
        UIApplicationProtectedDataWillBecomeUnavailable: @"applicationProtectedDataWillBecomeUnavailable:",
        UIApplicationProtectedDataDidBecomeAvailable: @"applicationProtectedDataDidBecomeAvailable:"
    };
    for (NSNotificationName name in routes) {
        SEL selector = NSSelectorFromString(routes[name]);
        id observer = [NSNotificationCenter.defaultCenter addObserverForName:name object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            (void)note;
            if ([engineDelegate respondsToSelector:selector]) {
                ((void (*)(id, SEL, UIApplication *))objc_msgSend)(engineDelegate, selector, app);
            }
        }];
        [lifecycleObservers addObject:observer];
    }
    return YES;
}
