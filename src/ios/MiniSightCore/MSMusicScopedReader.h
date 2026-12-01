#ifndef MSMusicScopedReader_h
#define MSMusicScopedReader_h
#include <stdint.h>
#include "MSMusicFailurePolicy.h"
enum { MSMusicScopedMaxClients = 8 };
// Shared executable host policy: 0 stale, 1 drain-only, 2 expired, 3 deliver.
static inline int MSMusicScopedGate(int physical, int logical, uint64_t gen, uint64_t ticket,
    unsigned long stage, uint64_t g, uint64_t t, unsigned long s, double now, double deadline) {
    if (!physical || gen != g || ticket != t) return 0;
    if (!logical || stage != s) return 1;
    return now >= deadline ? 2 : 3;
}
// -1 unknown state (cannot establish uniqueness); -2 multiple playing.
static inline int MSMusicScopedCount(unsigned count, uint32_t state) {
    if (state < 1 || state > 5) return -1;
    count += state == 1;
    return count >= 2 ? -2 : (int)count;
}
#ifdef __OBJC__
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>

// Get results are borrowed; pathCreate follows Create (+1). No opaque-pointer use.
typedef struct {
    void (*clients)(dispatch_queue_t, void (^)(CFArrayRef, CFErrorRef));
    CFTypeRef (*origin)(void);
    id (*bundle)(CFTypeRef);
    int (*pid)(CFTypeRef);
    CFTypeRef (*pathCreate)(CFTypeRef, CFTypeRef, CFTypeRef);
    void (*info)(CFTypeRef, Boolean, dispatch_queue_t, void (^)(CFDictionaryRef, void *));
    void (*state)(CFTypeRef, dispatch_queue_t, void (^)(uint32_t));
    NSDictionary *(^copyInfo)(CFDictionaryRef); // Optional; immutable independent snapshot, callback queue.
    BOOL (^admitBundle)(NSString *);             // Required exact whitelist, main queue.
} MSMusicScopedFunctions;
typedef void (^MSMusicScopedCompletion)(NSDictionary *first, NSDictionary *last,
    uint32_t state, NSString *bundle, int pid, NSString *reason);

// Main-thread confined. Keep ONE persistent reader; busy includes physical orphan slot.
@interface MSMusicScopedReader : NSObject
- (instancetype)initWithFunctions:(MSMusicScopedFunctions)functions;
@property(nonatomic, readonly) BOOL busy;
@property(nonatomic, readonly) NSString *health;
// Numeric/fixed-enum evidence only; retained across finish until next start.
@property(nonatomic, readonly) NSDictionary *diagnostics;
// Optional current cancellation/lease predicate; copied, main-thread only.
// NO ends this logical read as cancelled; never frees a pending physical slot.
// Set before each start; cleared on every logical terminal completion.
@property(nonatomic, copy) BOOL (^eligibilityHandler)(void);
- (void)start:(MSMusicScopedCompletion)completion;
- (void)cancel;
@end

// Define in exactly ONE translation unit before importing this header.
#ifdef MSMUSIC_SCOPED_READER_IMPLEMENTATION
@interface MSMusicScopedReader () {
    MSMusicScopedFunctions _f;
    BOOL (^_eligibilityHandler)(void);
    MSMusicScopedCompletion _done;
    uint64_t _gen, _ticket;
    BOOL _logical, _physical;
    NSUInteger _index, _stage, _playing;
    NSArray *_clients;
    NSMutableArray *_candidates;
    NSDictionary *_selected, *_current, *_first;
    id _origin;
    uint32_t _state;
    NSTimeInterval _deadline;
    NSUInteger _seenClients, _filteredClients, _admittedClients;
    // Exclusive first-failing filter counts; no bundle/PID values are persisted.
    NSUInteger _missingBundleClients, _nonpositivePIDClients, _unsupportedBundleClients;
    NSUInteger _states[6]; // unknown, playing, paused, stopped, interrupted, seeking
    NSInteger _errorDomain, _errorCode; // 0 none, 1 POSIX, 2 Cocoa, 3 other
    NSString *_terminalReason;
}
@end
@implementation MSMusicScopedReader
- (instancetype)initWithFunctions:(MSMusicScopedFunctions)functions {
    if ((self = [super init])) { _f = functions; _f.copyInfo = [functions.copyInfo copy];
        _f.admitBundle = [functions.admitBundle copy]; }
    return self;
}
- (void)setEligibilityHandler:(BOOL (^)(void))handler {
    NSAssert([NSThread isMainThread], @"main only");
    _eligibilityHandler = [handler copy];
}
- (BOOL (^)(void))eligibilityHandler {
    NSAssert([NSThread isMainThread], @"main only");
    return _eligibilityHandler;
}
- (BOOL)busy { NSAssert([NSThread isMainThread], @"main only"); return _logical || _physical; }
- (NSString *)health {
    NSAssert([NSThread isMainThread], @"main only");
    return _logical ? @"in_flight" : (_physical ? @"awaiting_late_callback" : @"idle");
}
- (NSDictionary *)diagnostics {
    NSAssert([NSThread isMainThread], @"main only");
    return @{@"reader_health":self.health, @"read_stage":@(_stage), @"count":@(_seenClients),
        @"samples":@(_admittedClients), @"value":@(_filteredClients),
        @"filter_bundle_missing":@(_missingBundleClients),
        @"filter_pid_nonpositive":@(_nonpositivePIDClients),
        @"filter_bundle_unsupported":@(_unsupportedBundleClients),
        @"state":@(_state), @"state_unknown":@(_states[0]),
        @"state_playing":@(_states[1]), @"state_paused":@(_states[2]),
        @"state_stopped":@(_states[3]), @"state_interrupted":@(_states[4]),
        @"state_seeking":@(_states[5]), @"error_domain":@(_errorDomain),
        @"code":@(_errorCode), @"reason_detail":_terminalReason ?: @"in_flight"};
}
- (void)finish:(NSString *)reason last:(NSDictionary *)last {
    if (!_logical) return;
    _terminalReason = [reason copy];
    MSMusicScopedCompletion done = _done;
    NSDictionary *first = _first; NSDictionary *selected = _selected;
    _done = nil; _eligibilityHandler = nil; _logical = NO; _clients = nil; _candidates = nil;
    _current = nil; _selected = nil; _first = nil; _origin = nil;
    if (done) done(first, last, _state, selected[@"bundle"], [selected[@"pid"] intValue], reason);
}
- (void)cancel {
    NSAssert([NSThread isMainThread], @"main only");
    _eligibilityHandler = nil; [self finish:@"cancelled" last:nil];
}
- (BOOL)accept:(uint64_t)g ticket:(uint64_t)t stage:(NSUInteger)s {
    int gate = MSMusicScopedGate(_physical, _logical, _gen, _ticket, _stage,
        g, t, s, NSProcessInfo.processInfo.systemUptime, _deadline);
    if (!gate) return NO;
    _physical = NO;
    // Gate 1 only drains a cancelled physical slot; never calls client code.
    if (gate == 1) return NO;
    return [self ready];
}
- (BOOL)ready {
    NSAssert([NSThread isMainThread], @"main only");
    if (!_logical) return NO;
    BOOL (^eligible)(void) = _eligibilityHandler;
    uint64_t generation = _gen;
    BOOL allowed = !eligible || eligible();
    if (!_logical || generation != _gen) return NO;
    if (!allowed) { [self finish:@"cancelled" last:nil]; return NO; }
    if (NSProcessInfo.processInfo.systemUptime < _deadline) return YES;
    [self finish:@"timeout" last:nil]; return NO;
}
- (BOOL)identity:(NSDictionary *)c {
    if (![self ready]) return NO;
    id client = c[@"client"];
    id b = _f.bundle((__bridge CFTypeRef)client); // Get: hold before next call.
    id held = b;
    if (![self ready]) return NO;
    return [held isKindOfClass:[NSString class]] && [held isEqual:c[@"bundle"]] &&
        _f.pid((__bridge CFTypeRef)client) == [c[@"pid"] intValue];
}
- (void)start:(MSMusicScopedCompletion)completion {
    NSAssert([NSThread isMainThread], @"main only");
    if (self.busy) { if (completion) completion(nil,nil,0,nil,0,@"busy"); return; }
    _logical = YES; _done = [completion copy]; ++_gen; _stage = 0; _state = 0;
    _index = 0; _playing = 0;
    _seenClients = _filteredClients = _admittedClients = 0;
    _missingBundleClients = _nonpositivePIDClients = _unsupportedBundleClients = 0;
    for (unsigned i = 0; i < 6; ++i) _states[i] = 0;
    _errorDomain = _errorCode = 0; _terminalReason = nil;
    _deadline = NSProcessInfo.processInfo.systemUptime + 3.0;
    if (![self ready]) return;
    if (!_f.clients || !_f.origin || !_f.bundle || !_f.pid || !_f.pathCreate ||
        !_f.info || !_f.state || !_f.admitBundle) { [self finish:@"unavailable" last:nil]; return; }
    uint64_t g = _gen, t = ++_ticket; _physical = YES;
    // Strong self in each API block deliberately keeps orphan slot alive until callback.
    __weak MSMusicScopedReader *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        MSMusicScopedReader *r = weakSelf;
        if (r && r->_gen == g) [r ready];
    });
    _f.clients(dispatch_get_main_queue(), ^(CFArrayRef a, CFErrorRef e) {
        id heldArray = a ? CFBridgingRelease(CFRetain(a)) : nil;
        id heldError = e ? CFBridgingRelease(CFRetain(e)) : nil;
        NSArray *snapshot = [heldArray isKindOfClass:[NSArray class]] ? [heldArray copy] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self accept:g ticket:t stage:0]) return;
            if (heldError) {
                NSError *error = [heldError isKindOfClass:[NSError class]] ? heldError : nil;
                self->_errorDomain = error ? ([error.domain isEqualToString:NSPOSIXErrorDomain] ? 1 :
                    ([error.domain isEqualToString:NSCocoaErrorDomain] ? 2 : 3)) : 3;
                self->_errorCode = error ? MAX(-1000000, MIN(1000000, error.code)) : 0;
                // Only explicit standard-domain denial is named permission.
                // Unknown MR errors remain callback errors, never guessed permissions.
                BOOL denied = error && ((self->_errorDomain == 1 && (error.code == 1 || error.code == 13)) ||
                    (self->_errorDomain == 2 && error.code == NSFileReadNoPermissionError));
                [self finish:denied ? @"permission_denied" : @"clients_error" last:nil]; return;
            }
            if (!snapshot) { [self finish:@"clients_error" last:nil]; return; }
            self->_seenClients = MIN((NSUInteger)1000000, snapshot.count);
            self->_clients = snapshot; [self prepare];
        });
    });
}
- (void)prepare {
    if (![self ready]) return;
    CFTypeRef o = _f.origin();
    _origin = o ? CFBridgingRelease(CFRetain(o)) : nil;
    if (!_origin) { [self finish:@"no_origin" last:nil]; return; }
    _candidates = [NSMutableArray array];
    for (id client in _clients) {
        if (![self ready]) return;
        id b = _f.bundle((__bridge CFTypeRef)client);
        NSString *bundle = [b isKindOfClass:[NSString class]] ? [b copy] : nil;
        if (![self ready]) return;
        int pid = _f.pid((__bridge CFTypeRef)client);
        // Preserve the original short-circuit admission order and call count.
        NSUInteger *rejected = NULL;
        if (!bundle.length) rejected = &_missingBundleClients;
        else if (pid <= 0) rejected = &_nonpositivePIDClients;
        else if (!_f.admitBundle(bundle)) rejected = &_unsupportedBundleClients;
        if (rejected) {
            *rejected = MIN((NSUInteger)1000000, *rejected + 1);
            _filteredClients = MIN((NSUInteger)1000000, _filteredClients + 1); continue;
        }
        ++_admittedClients;
        if (_candidates.count == MSMusicScopedMaxClients) { [self finish:@"too_many_clients" last:nil]; return; }
        if (![self ready]) return;
        CFTypeRef p = _f.pathCreate((__bridge CFTypeRef)_origin, (__bridge CFTypeRef)client, NULL);
        id path = p ? CFBridgingRelease(p) : nil;
        if (!path) { [self finish:@"path_error" last:nil]; return; }
        [_candidates addObject:@{@"client":client,@"bundle":bundle,@"pid":@(pid),@"path":path}];
    }
    _clients = nil; [self scan];
}
- (void)scan {
    if (_index == _candidates.count) {
        if (_playing != 1) {
            // Empty/filtered enumeration has not sampled any playback state.
            const char *reason = MSMusicScopedEmptyReason((unsigned)_seenClients, (unsigned)_candidates.count);
            [self finish:[NSString stringWithUTF8String:reason] last:nil]; return;
        }
        _current = _selected; [self requestState:2]; return;
    }
    _current = _candidates[_index++]; [self requestState:1];
}
- (void)requestState:(NSUInteger)stage {
    if (![self ready]) return;
    uint64_t identityGeneration = _gen;
    if (![self identity:_current]) {
        if (_gen == identityGeneration) [self finish:@"identity_changed" last:nil];
        return;
    }
    if (![self ready]) return;
    _stage = stage; uint64_t g = _gen, t = ++_ticket; _physical = YES;
    id path = _current[@"path"]; // Captured strongly through callback, even after cancel.
    _f.state((__bridge CFTypeRef)path, dispatch_get_main_queue(), ^(uint32_t state) {
        dispatch_async(dispatch_get_main_queue(), ^{
            (void)path;
            if (![self accept:g ticket:t stage:stage]) return;
            if (![self identity:self->_current]) {
                if (self->_gen == g) [self finish:@"identity_changed" last:nil];
                return;
            }
            self->_state = state;
            ++self->_states[state <= 5 ? state : 0];
            if (stage == 1) {
                int count = MSMusicScopedCount((unsigned)self->_playing, state);
                if (count < 0) { [self finish:count == -2 ? @"multiple_playing" : @"state_error" last:nil]; return; }
                if (state == 1) self->_selected = self->_current;
                self->_playing = (NSUInteger)count;
                [self scan]; return;
            }
            if (state != 1) {
                [self finish:[NSString stringWithUTF8String:MSMusicScopedStateReason(state)] last:nil]; return;
            }
            [self requestInfo:stage == 2 ? 3 : 5];
        });
    });
}
- (void)requestInfo:(NSUInteger)stage {
    if (![self ready]) return;
    uint64_t identityGeneration = _gen;
    if (![self identity:_current]) {
        if (_gen == identityGeneration) [self finish:@"identity_changed" last:nil];
        return;
    }
    if (![self ready]) return;
    _stage = stage; uint64_t g = _gen, t = ++_ticket; _physical = YES;
    id path = _current[@"path"];
    NSDictionary *(^copier)(CFDictionaryRef) = _f.copyInfo;
    _f.info((__bridge CFTypeRef)path, false, dispatch_get_main_queue(), ^(CFDictionaryRef info, void *opaque) {
        (void)opaque; // ABI only; never retain, message, dereference, or log.
        id held = info ? CFBridgingRelease(CFRetain(info)) : nil;
        NSDictionary *snapshot = nil;
        if ([held isKindOfClass:[NSDictionary class]]) {
            snapshot = copier ? copier((__bridge CFDictionaryRef)held) :
                CFBridgingRelease(CFPropertyListCreateDeepCopy(kCFAllocatorDefault,
                    (__bridge CFPropertyListRef)held, kCFPropertyListImmutable));
            snapshot = [snapshot isKindOfClass:[NSDictionary class]] ? [snapshot copy] : nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            (void)path;
            if (![self accept:g ticket:t stage:stage]) return;
            if (![self identity:self->_current]) {
                if (self->_gen == g) [self finish:@"identity_changed" last:nil];
                return;
            }
            if (!snapshot.count) { [self finish:@"info_error" last:nil]; return; }
            if (stage == 3) { self->_first = snapshot; [self requestState:4]; }
            else [self finish:@"ok" last:snapshot];
        });
    });
}
@end
#endif // MSMUSIC_SCOPED_READER_IMPLEMENTATION
#endif // __OBJC__
#endif // MSMusicScopedReader_h
