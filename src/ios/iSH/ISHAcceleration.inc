// Included by ISHKernel.m: no separate PBX Sources entry is needed.
// Native backend is authoritative; weak imports keep the normal 427 path usable.
#include <dlfcn.h>
#include "ISHAccelerationPolicy.h"
extern int jit_runtime_built(void) __attribute__((weak_import));
extern int jit_runtime_phase(void) __attribute__((weak_import));
extern int jit_aot_images_built(void) __attribute__((weak_import));
extern int jit_control(const char *, size_t) __attribute__((weak_import));
extern size_t jit_describe(char *, size_t) __attribute__((weak_import));
NSNotificationName const ISHAccelerationDidChangeNotification = @"ISHAccelerationDidChange";
static NSString *const RuntimeJITEnabledDefaultsKey = @"ISHRuntimeJITEnabled";
static NSString *const AOJITEnabledDefaultsKey = @"AOJITEnabled";
static BOOL accelerationPrepared, accelerationLaunchAllowed;
static int accelerationEnvironmentRC;
static int accelerationAOJITRC = -1;

@interface ISHRuntimeJITState ()
@property (nonatomic) BOOL built, requested, authorized, active, needsRelaunch;
@property (nonatomic, copy) NSString *status, *detail, *engineReport;
@end
@implementation ISHRuntimeJITState
@end

// Query this process at runtime, not a bundled entitlements file/signing label.
static BOOL accelerationAuthorized(NSString **reason) {
    typedef int (*CSOps)(pid_t, unsigned int, void *, size_t);
    CSOps cs = (CSOps)dlsym(RTLD_DEFAULT, "csops");
    uint32_t flags = 0;
    if (!cs || cs(getpid(), 0 /* CS_OPS_STATUS */, &flags, sizeof flags)) {
        *reason = @"Signing status unavailable; executable memory is not requested.";
        return NO;
    }
    if (flags & 0x10000000u /* CS_DEBUGGED */) {
        *reason = @"Debugger attached";
        return YES;
    }
    typedef CFTypeRef (*TaskCreate)(CFAllocatorRef);
    typedef CFTypeRef (*TaskValue)(CFTypeRef, CFStringRef, CFErrorRef *);
    TaskCreate create = (TaskCreate)dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
    TaskValue value = (TaskValue)dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    CFTypeRef task = create ? create(kCFAllocatorDefault) : NULL;
    CFTypeRef entitlement = task && value ? value(task, CFSTR("dynamic-codesigning"), NULL) : NULL;
    BOOL dynamic = entitlement && CFGetTypeID(entitlement) == CFBooleanGetTypeID()
        && CFBooleanGetValue((CFBooleanRef)entitlement) && (flags & 1u /* CS_VALID */);
    if (entitlement) CFRelease(entitlement);
    if (task) CFRelease(task);
    *reason = dynamic ? @"dynamic-codesigning entitlement (validated signing status)"
                      : @"No runtime JIT permission; AOJIT or the normal interpreter remains available.";
    return dynamic;
}
static void accelerationNotify(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:ISHAccelerationDidChangeNotification object:nil];
    });
}

@implementation ISHKernel (Acceleration)
+ (BOOL)isRuntimeJITBuilt { return jit_runtime_built && jit_runtime_built() != 0; }
+ (BOOL)isAOJITBuilt { return jit_control && jit_describe && jit_aot_images_built && jit_aot_images_built() != 0; }
+ (BOOL)isRuntimeJITEnabled {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d objectForKey:RuntimeJITEnabledDefaultsKey] == nil || [d boolForKey:RuntimeJITEnabledDefaultsKey];
}
+ (BOOL)isAOJITEnabled {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    return [d objectForKey:AOJITEnabledDefaultsKey] == nil || [d boolForKey:AOJITEnabledDefaultsKey];
}
+ (void)setRuntimeJITEnabled:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:RuntimeJITEnabledDefaultsKey];
    [self applyRuntimeJITEnvironment];
    accelerationNotify();
}
+ (void)setAOJITEnabled:(BOOL)enabled {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:AOJITEnabledDefaultsKey];
    [self applyAOJIT];
    accelerationNotify();
}
+ (void)applyRuntimeJITEnvironment {
    @synchronized (ISHKernel.class) {
        // The upstream engine's init is pthread_once: never pretend a late env
        // change recompiled existing blocks. A changed choice needs a relaunch.
        if (jit_runtime_phase && jit_runtime_phase() != 0) return;
        NSString *reason;
        BOOL allowed = [self isRuntimeJITBuilt] && [self isRuntimeJITEnabled]
            && accelerationAuthorized(&reason);
        int rc = setenv("MINIS_ISH_RUNTIME_ALLOWED", allowed ? "1" : "0", 1);
        rc |= setenv("ISH_JIT_AOT_ONLY", allowed ? "0" : "1", 1);
        rc |= setenv("ISH_JIT_PIC", "1", 1);
        accelerationEnvironmentRC = rc;
        accelerationLaunchAllowed = allowed && rc == 0;
        accelerationPrepared = YES;
        // The native permission gate defaults closed if no explicit "1".
        if (rc) setenv("MINIS_ISH_RUNTIME_ALLOWED", "0", 1);
        NSLog(@"ISHKernel: [RuntimeJIT] startup allowed=%d envRC=%d (not proof of execution)",
              accelerationLaunchAllowed, rc);
    }
}
+ (void)applyAOJIT {
    const char *cmd = [self isAOJITEnabled] ? "on" : "off";
    @synchronized (ISHKernel.class) {
        accelerationAOJITRC = jit_control ? jit_control(cmd, strlen(cmd)) : -1;
        NSLog(@"ISHKernel: [AOJIT] requested=%s rc=%d; existing blocks are unchanged", cmd, accelerationAOJITRC);
    }
}
+ (NSString *)aojitStatusReport {
    if (!jit_describe) return @"backend: unavailable (normal interpreter)\n";
    int phase = jit_runtime_phase ? jit_runtime_phase() : -1;
    if (phase == 0) return @"backend: waiting for first guest block; no execution claimed\n";
    if (phase == 1) return @"backend: initializing; no execution claimed\n";
    // jit_describe returns the capacity on truncation. Preserve length and grow;
    // never read past the buffer or turn a truncated report into a valid one.
    for (size_t cap = 16384; cap <= 1048576; cap *= 2) {
        char *buf = calloc(cap, 1);
        if (!buf) return @"backend: report allocation failed\n";
        size_t n = jit_describe(buf, cap);
        NSString *text = n < cap ? [[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding] : nil;
        free(buf);
        if (n < cap) return text ?: @"backend: invalid UTF-8 report\n";
    }
    return @"backend: report exceeded safe limit (not a valid runtime snapshot)\n";
}
+ (ISHRuntimeJITState *)currentRuntimeJITState {
    ISHRuntimeJITState *s = [ISHRuntimeJITState new];
    s.built = [self isRuntimeJITBuilt]; s.requested = [self isRuntimeJITEnabled];
    NSString *permission;
    s.authorized = accelerationAuthorized(&permission);
    s.engineReport = [self aojitStatusReport];
    int phase = jit_runtime_phase ? jit_runtime_phase() : -1;
    BOOL nativeActive = [s.engineReport hasPrefix:@"mode: JIT\n"]
        || [s.engineReport hasPrefix:@"mode: JIT, position-independent\n"];
    BOOL prepared, launchAllowed; int envRC, aoRC;
    @synchronized (ISHKernel.class) {
        prepared = accelerationPrepared; launchAllowed = accelerationLaunchAllowed;
        envRC = accelerationEnvironmentRC; aoRC = accelerationAOJITRC;
    }
    enum minis_jit_status status = minis_jit_status_for(s.built, s.requested, s.authorized,
        phase, nativeActive, prepared, launchAllowed);
    s.active = status == MINIS_JIT_ACTIVE;
    s.needsRelaunch = minis_jit_needs_relaunch(phase, prepared, launchAllowed,
        s.built && s.requested && s.authorized);
    NSArray *names = @[@"Not built", @"Off (saved preference)", @"Unavailable (no permission)",
        @"Waiting for first guest block", @"Initializing", @"On (native backend reports JIT)",
        @"Saved for next launch", @"Fallback (native backend is not running JIT)"];
    s.status = names[status];
    s.detail = [NSString stringWithFormat:@"%@. Runtime choice applies before the first guest block; AOJIT affects new blocks only. envRC=%d; AOJIT applyRC=%d.%@",
        permission, envRC, aoRC, s.needsRelaunch ? @" Relaunch required; this screen does not relaunch the app." : @""];
    return s;
}
@end
