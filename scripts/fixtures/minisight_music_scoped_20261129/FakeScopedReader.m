#define MSMUSIC_SCOPED_READER_IMPLEMENTATION
#import "MSMusicScopedReader.h"

// Foundation fixture ONLY: compile syntax now; run later on an approved native host.
@interface FakeClient : NSObject
@property(nonatomic, copy) NSString *bundle;
@property(nonatomic) int pid;
@property(nonatomic) uint32_t state;
@end
@implementation FakeClient
@end
@interface FakePath : NSObject
@property(nonatomic, strong) id origin;
@property(nonatomic, strong) FakeClient *client;
@end
@implementation FakePath
@end
@interface FakeMR : NSObject
@property(nonatomic, strong) NSMutableArray *clients;
@property(nonatomic, strong) NSObject *origin;
@property(nonatomic, strong) NSMutableArray *trace;
@property(nonatomic, copy) NSString *holdKind;
@property(nonatomic, copy) dispatch_block_t pending;
@property(nonatomic, strong) dispatch_queue_t callbackQueue;
@property(nonatomic) int inFlight, maximum, infoCount, copyCount;
@property(nonatomic) BOOL mutatePID, mutateBundle, returnError, noOrigin, noPath, emptyInfo, duplicate;
@property(nonatomic, strong) FakePath *chosen;
@end
@implementation FakeMR
@end
static FakeMR *F;
static void MSScopedFixtureEnqueue(NSString *kind, dispatch_block_t body) {
    FakeMR *f = F;
    ++f.inFlight; f.maximum = MAX(f.maximum, f.inFlight); [f.trace addObject:kind];
    dispatch_block_t fire = ^{ --f.inFlight; body(); if (f.duplicate) body(); };
    if ([kind isEqual:f.holdKind]) { f.holdKind = nil; f.pending = fire; }
    else dispatch_async(f.callbackQueue ?: dispatch_get_main_queue(), fire);
}
static void Clients(dispatch_queue_t q, void (^cb)(CFArrayRef, CFErrorRef)) {
    (void)q; FakeMR *f = F;
    MSScopedFixtureEnqueue(@"clients", ^{
        NSMutableArray *borrowed = [f.clients mutableCopy];
        NSError *e = f.returnError ? [NSError errorWithDomain:@"fake" code:1 userInfo:nil] : nil;
        cb((__bridge CFArrayRef)borrowed, (__bridge CFErrorRef)e);
        [borrowed removeAllObjects]; // Array is borrowed and mutable across callback boundary.
    });
}
static CFTypeRef Origin(void) { return F.noOrigin ? NULL : (__bridge CFTypeRef)F.origin; }
static id Bundle(CFTypeRef c) { return [(__bridge FakeClient *)c bundle]; }
static int PID(CFTypeRef c) { return [(__bridge FakeClient *)c pid]; }
static CFTypeRef Path(CFTypeRef o, CFTypeRef c, CFTypeRef player) {
    NSCAssert(o && c && !player, @"explicit client path required");
    if (F.noPath) return NULL;
    FakePath *p = [FakePath new]; p.origin = (__bridge id)o; p.client = (__bridge id)c;
    return (__bridge_retained CFTypeRef)p;
}
static void State(CFTypeRef path, dispatch_queue_t q, void (^cb)(uint32_t)) {
    (void)q; FakePath *p = (__bridge FakePath *)path;
    MSScopedFixtureEnqueue(@"state", ^{ cb(p.client.state); });
}
static void Info(CFTypeRef path, Boolean flag, dispatch_queue_t q, void (^cb)(CFDictionaryRef, void *)) {
    (void)q; NSCAssert(!flag, @"Boolean ABI"); FakeMR *f = F;
    FakePath *p = (__bridge FakePath *)path;
    if (f.chosen) NSCAssert(f.chosen == p, @"one exact path through both info reads");
    f.chosen = p;
    MSScopedFixtureEnqueue(@"info", ^{
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        if (!f.emptyInfo) d[@"fixture"] = [NSMutableString stringWithString:@"stable"];
        ++f.infoCount; cb((__bridge CFDictionaryRef)d, (void *)(uintptr_t)1);
        [d[@"fixture"] appendString:@"mutated"]; [d removeAllObjects];
        if (f.mutatePID) ++p.client.pid;
        if (f.mutateBundle) p.client.bundle = @"not.admitted";
    });
}
static MSMusicScopedReader *Make(unsigned count) {
    F = [FakeMR new]; F.origin = [NSObject new]; F.clients = [NSMutableArray array];
    F.trace = [NSMutableArray array];
    for (unsigned i = 0; i < count; ++i) {
        FakeClient *c = [FakeClient new]; c.bundle = @"fixture.allowed";
        c.pid = (int)i + 1; c.state = i ? 2 : 1; [F.clients addObject:c];
    }
    MSMusicScopedFunctions f = {Clients, Origin, Bundle, PID, Path, Info, State, nil, nil};
    f.admitBundle = ^BOOL(NSString *b) { return [b isEqualToString:@"fixture.allowed"]; };
    f.copyInfo = ^NSDictionary *(CFDictionaryRef d) {
        ++F.copyCount;
        return CFBridgingRelease(CFPropertyListCreateDeepCopy(kCFAllocatorDefault, d, kCFPropertyListImmutable));
    };
    return [[MSMusicScopedReader alloc] initWithFunctions:f];
}
static void Spin(BOOL (^until)(void), NSTimeInterval budget) {
    NSTimeInterval end = NSProcessInfo.processInfo.systemUptime + budget;
    while (!until() && NSProcessInfo.processInfo.systemUptime < end)
        [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
    NSCAssert(until(), @"fixture timed out");
}
static void Expect(MSMusicScopedReader *r, NSString *reason) {
    __block BOOL done = NO;
    [r start:^(NSDictionary *a, NSDictionary *b, uint32_t s, NSString *bundle, int pid, NSString *why) {
        NSCAssert([NSThread isMainThread] && !done, @"main completion exactly once");
        NSCAssert([why isEqual:reason], @"fixed reason mismatch: expected=%@ actual=%@", reason, why);
        if ([why isEqual:@"ok"]) {
            NSCAssert([a[@"fixture"] isEqual:@"stable"] && [b[@"fixture"] isEqual:@"stable"], @"independent snapshots");
            NSCAssert(s == 1 && pid > 0 && [bundle isEqual:@"fixture.allowed"], @"identity result");
        }
        done = YES;
    }];
    Spin(^BOOL{ return done; }, 3.5);
    NSCAssert(F.maximum <= 1, @"one physical call maximum");
}
static void CheckOrphan(BOOL timeout, NSString *kind) {
    MSMusicScopedReader *r = Make(1); F.holdKind = kind;
    __block int completions = 0;
    [r start:^(NSDictionary *a, NSDictionary *b, uint32_t s, NSString *bundle, int pid, NSString *why) {
        (void)a; (void)b; (void)s; (void)bundle; (void)pid;
        NSCAssert([why isEqual:timeout ? @"timeout" : @"cancelled"], @"logical outcome"); ++completions;
    }];
    Spin(^BOOL{ return F.pending != nil; }, 1);
    if (!timeout) { [r cancel]; [r cancel]; } // Duplicate cancel is idempotent.
    Spin(^BOOL{ return completions == 1; }, 3.5);
    NSCAssert(r.busy && [r.health isEqual:@"awaiting_late_callback"], @"not falsely healed");
    NSUInteger calls = F.trace.count; Expect(r, @"busy");
    NSCAssert(F.trace.count == calls, @"no overlapping replacement");
    dispatch_block_t late = F.pending; F.pending = nil; late();
    Spin(^BOOL{ return !r.busy; }, 1);
    NSCAssert(completions == 1 && [r.health isEqual:@"idle"], @"late only drains");
    F.chosen = nil;
    Expect(r, @"ok");
}
// Main-thread lease changes while a physical call is outstanding must be
// observed before any further native call; a predicate is never captured by MR.
static void CheckEligibility(NSString *kind) {
    MSMusicScopedReader *r = Make(1); F.holdKind = kind;
    __block BOOL eligible = YES; __block int completions = 0;
    __weak NSObject *weakOwner;
    // ObjC property/block temporaries can be autoreleased until the enclosing
    // pool drains. Isolate the fixture's ownership scope before asserting dealloc.
    @autoreleasepool {
    NSObject *owner = [NSObject new]; weakOwner = owner;
    r.eligibilityHandler = ^BOOL { NSCAssert([NSThread isMainThread], @"main lease"); (void)[owner class]; return eligible; };
    owner = nil;
    [r start:^(NSDictionary *a, NSDictionary *b, uint32_t state, NSString *bundle, int pid, NSString *why) {
        (void)a; (void)b; (void)state; (void)bundle; (void)pid;
        NSCAssert([why isEqual:@"cancelled"] && ++completions == 1, @"current lease cancels once");
        NSCAssert(r.eligibilityHandler == nil, @"handler cleared before completion");
    }];
    Spin(^BOOL{ return F.pending != nil; }, 1);
    NSUInteger calls = F.trace.count;
    eligible = NO; // During the held clients/state/info callback window.
    dispatch_block_t late = F.pending; F.pending = nil; late();
    Spin(^BOOL{ return completions == 1; }, 1);
    NSCAssert(F.trace.count == calls && !r.busy, @"false lease prevents next native call");
    }
    // Scope and autorelease temporaries are gone; the reader must not own it.
    Spin(^BOOL{ return weakOwner == nil; }, 1);
    NSCAssert(F.maximum <= 1, @"eligibility never overlaps physical calls");
}
static void CheckStartEligibility(void) {
    MSMusicScopedReader *r = Make(1); __block int completions = 0;
    r.eligibilityHandler = ^BOOL { return NO; };
    [r start:^(NSDictionary *a, NSDictionary *b, uint32_t state, NSString *bundle, int pid, NSString *why) {
        (void)a; (void)b; (void)state; (void)bundle; (void)pid;
        NSCAssert([why isEqual:@"cancelled"], @"start is gated"); ++completions;
    }];
    NSCAssert(completions == 1 && !F.trace.count && !r.busy && !r.eligibilityHandler, @"no first native call");
    [r cancel]; [r cancel]; NSCAssert(completions == 1, @"duplicate cancel after terminal");
}
int main(void) {
    @autoreleasepool {
        MSMusicScopedReader *r = Make(2); Expect(r, @"ok");
        NSCAssert((F.copyCount == 2 && [F.trace isEqual:@[@"clients",@"state",@"state",@"state",@"info",@"state",@"info"]]), @"scan then sandwich");
        r = Make(1); F.duplicate = YES; Expect(r, @"ok");
        r = Make(2); ((FakeClient *)F.clients[1]).state = 1; Expect(r, @"multiple_playing");
        r = Make(1); ((FakeClient *)F.clients[0]).state = 0; Expect(r, @"state_error");
        r = Make(1); ((FakeClient *)F.clients[0]).state = 2; Expect(r, @"no_playing");
        r = Make(9); Expect(r, @"too_many_clients"); NSCAssert(F.trace.count == 1, @"no truncated scan");
        r = Make(8); Expect(r, @"ok");
        r = Make(0); Expect(r, @"no_clients");
        NSCAssert([r.diagnostics[@"count"] unsignedIntegerValue] == 0 && F.trace.count == 1, @"empty enumeration never reads playback state");
        r = Make(1); ((FakeClient *)F.clients[0]).pid = 0; Expect(r, @"no_admitted_client");
        NSCAssert([r.diagnostics[@"filter_pid_nonpositive"] unsignedIntegerValue] == 1 && F.trace.count == 1, @"filtered nonpositive PID is not sampled no-playing evidence");
        r = Make(1); ((FakeClient *)F.clients[0]).bundle = @"not.admitted"; Expect(r, @"no_admitted_client");
        NSCAssert([r.diagnostics[@"filter_bundle_unsupported"] unsignedIntegerValue] == 1 && F.trace.count == 1, @"unsupported client is not sampled no-playing evidence");
        r = Make(1); F.mutatePID = YES; Expect(r, @"identity_changed");
        r = Make(1); F.mutateBundle = YES; Expect(r, @"identity_changed");
        r = Make(1); F.returnError = YES; Expect(r, @"clients_error");
        r = Make(1); F.noOrigin = YES; Expect(r, @"no_origin");
        r = Make(1); F.noPath = YES; Expect(r, @"path_error");
        r = Make(1); F.emptyInfo = YES; Expect(r, @"info_error");
        r = Make(1); F.callbackQueue = dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0); Expect(r, @"ok");
        for (NSString *kind in @[@"clients",@"state",@"info"]) { CheckOrphan(NO, kind); CheckOrphan(YES, kind); }
        CheckStartEligibility();
        for (NSString *kind in @[@"clients",@"state",@"info"]) CheckEligibility(kind);
        // Never-fired pending: cannot recover; reader and physical slot remain occupied.
        r = Make(1); F.holdKind = @"clients"; Expect(r, @"timeout"); Expect(r, @"busy");
        NSCAssert(r.busy && F.inFlight == 1, @"honest permanent orphan");
    }
    puts("FOUNDATION_READER_PASS: scoped callbacks, lifetime, ambiguity, cancel, timeout, late, orphan");
    return 0;
}
