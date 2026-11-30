#import "MiniSightRhythmClient.h"
#import "MiniSightMusicProgressPolicy.h"
#import "MiniSightRhythmReceivePolicy.h"
#import "MiniSightRhythmTransportHealth.h"
#import "MiniSightRhythmCaptureHealth.h"
#import "MSMusicFailurePolicy.h"
#import "MiniSightPet.h"
#import "MiniSightLog.h"
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>
#include <arpa/inet.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <unistd.h>
#include <errno.h>
#ifndef MINISIGHT_ENABLE_RHYTHM_TRANSPORT
#define MINISIGHT_ENABLE_RHYTHM_TRANSPORT 0
#endif
#if MINISIGHT_ENABLE_RHYTHM_TRANSPORT != 0 && MINISIGHT_ENABLE_RHYTHM_TRANSPORT != 1
#error MINISIGHT_ENABLE_RHYTHM_TRANSPORT_must_be_0_or_1
#endif
#if MINISIGHT_ENABLE_RHYTHM_TRANSPORT && (!MINISIGHT_ENABLE_RHYTHM_CAPTURE || !MINISIGHT_RHYTHM_LIVE_BUILD)
#error LIVE_transport_requires_paired_capture_and_explicit_LIVE_build
#endif
BOOL MiniSightRhythmLiveTransportCompiled(void) { return MINISIGHT_ENABLE_RHYTHM_TRANSPORT != 0; }
@interface MiniSightRhythmClient () {
    int _socket;
    uint64_t _session,_requestSequence,_server;
    double _renewAt, _captureHealthAt, _captureHealthUntil;
    uint64_t _captureHealthSequence;
    MSRhythmReceiveState _received;
    NSTimer *_timer;
    BOOL _cleared;
    double _startedAt;
    unsigned _datagrams, _decoded, _updates, _ioErrors;
    BOOL _hasUpdate;
    MSRhythmFrame _lastUpdate;
    MSRhythmHealthLimiter _healthLimiter;
    MSMusicDiagnosticBudget _captureDiagnosticBudget;
    MSRhythmCaptureHealth _lastCaptureHealth;
}
- (void)drain;
- (void)reportHealth:(MSRhythmHealthCode)code now:(double)now;
@property(nonatomic,copy) BOOL (^eligibilityHandler)(void);
@end
@implementation MiniSightRhythmClient
- (instancetype)init { if((self=[super init]))_socket=-1;return self; }
- (void)clearOnce { if(!_cleared){_cleared=YES;if(_clearHandler)_clearHandler();} }
- (void)reportHealth:(MSRhythmHealthCode)code now:(double)now {
    if(!MSRhythmHealthShouldLog(&_healthLimiter,code,now))return;
    MSDiagEvent(@"pet",@"state",@"ok",@{
        @"source":([NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]?@"plugin":@"app"),
        @"reason":[NSString stringWithUTF8String:MSRhythmHealthReason(code)],
        @"input_mode":@(code),@"input_ready":@NO,@"valid":@(!_ioErrors),
        @"count":@(_datagrams),@"samples":@(_updates),@"code":@(_ioErrors),
        @"duration_ms":@(fmax(0.,now-_startedAt)*1000.)});
}
- (void)reportCaptureEvent:(unsigned)slot reason:(NSString *)reason valid:(BOOL)valid {
    if (!MSMusicDiagnosticAllow(&_captureDiagnosticBudget, slot, CACurrentMediaTime())) return;
    MSDiagEvent(@"pet", @"state", valid ? @"ok" : @"skipped", @{
        @"source":([NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]?@"plugin":@"app"),
        @"reason":reason, @"valid":@(valid), @"input_ready":@NO,
        @"generation":@(_requestSequence), @"present":@(_server != 0)});
}
- (void)sendLease:(BOOL)subscribe {
    if(_socket<0)return;
    uint8_t packet[40];size_t length=MSRhythmRequest(packet,sizeof(packet),subscribe,_session,_server,++_requestSequence);
    struct sockaddr_in a={0};a.sin_len=sizeof(a);a.sin_family=AF_INET;a.sin_port=htons(MS_RHYTHM_PORT);a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    BOOL sent = length && sendto(_socket,packet,length,0,(const struct sockaddr*)&a,sizeof(a))==(ssize_t)length;
    [self reportCaptureEvent:subscribe ? 0u : 1u reason:subscribe ? @"rhythm_lease_sent" : @"rhythm_lease_cancelled" valid:sent];
    if(!sent){
        MSRhythmHealthIncrement(&_ioErrors);
        if(subscribe)[self reportHealth:MSRhythmHealthSendError now:CACurrentMediaTime()];
    }
}
- (void)requestCaptureHealthAt:(double)now {
    if (!_server || now < _captureHealthAt || _socket < 0) return;
    _captureHealthAt = now + 30.; _captureHealthUntil = now + 2.;
    uint8_t packet[MS_RHYTHM_HEADER];
    size_t n = MSCaptureHealthRequest(packet,sizeof(packet),_session,_server,++_requestSequence);
    struct sockaddr_in a={0};a.sin_len=sizeof(a);a.sin_family=AF_INET;
    a.sin_port=htons(MS_RHYTHM_PORT);a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    BOOL sent = n && sendto(_socket,packet,n,0,(const struct sockaddr *)&a,sizeof(a))==(ssize_t)n;
    if (!sent) _captureHealthUntil = 0;
    [self reportCaptureEvent:sent ? 2u : 3u reason:sent ? @"rhythm_health_requested" : @"rhythm_health_send_error" valid:sent];
}
- (void)configureEnabled:(BOOL)enabled {
    NSAssert(NSThread.isMainThread,@"rhythm receiver must be main-thread");
    // No sockets, subscription, or audio service demand in the default candidate.
    if(!enabled||!MiniSightRhythmLiveTransportCompiled()){[self stop];return;}
    if(_timer)return;
    _startedAt=CACurrentMediaTime();_datagrams=_decoded=_updates=_ioErrors=0;_hasUpdate=NO;
    memset(&_lastUpdate,0,sizeof(_lastUpdate));memset(&_healthLimiter,0,sizeof(_healthLimiter));
    _socket=socket(AF_INET,SOCK_DGRAM,IPPROTO_UDP);
    if(_socket<0){MSRhythmHealthIncrement(&_ioErrors);[self reportHealth:MSRhythmHealthSocketError now:_startedAt];[self clearOnce];return;}
    int flags=fcntl(_socket,F_GETFL,0);
    struct sockaddr_in a={0};a.sin_len=sizeof(a);a.sin_family=AF_INET;a.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    if(flags<0||fcntl(_socket,F_SETFL,flags|O_NONBLOCK)<0||bind(_socket,(const struct sockaddr*)&a,sizeof(a))<0){MSRhythmHealthIncrement(&_ioErrors);[self reportHealth:MSRhythmHealthSocketError now:_startedAt];[self stop];return;}
    arc4random_buf(&_session,sizeof(_session));if(!_session)_session=1;
    _requestSequence=_server=0;_renewAt=_captureHealthAt=_captureHealthUntil=0;_captureHealthSequence=0;_cleared=NO;MSRhythmReceiveResetState(&_received);
    __weak typeof(self) weakSelf=self;
    _timer=[NSTimer timerWithTimeInterval:1./60. repeats:YES block:^(NSTimer*t){(void)t;[weakSelf drain];}];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
    [self drain];
}
- (void)drain {
    if(_socket<0)return;
    if(_eligibilityHandler && !_eligibilityHandler()){[self stop];return;}
    double now=CACurrentMediaTime();
    if (_captureHealthUntil > 0 && now > _captureHealthUntil) {
        _captureHealthUntil = 0;
        [self reportCaptureEvent:4u reason:@"rhythm_health_timeout" valid:NO];
    }
    if(now>=_renewAt){[self sendLease:YES];_renewAt=now+5.;}
    MSRhythmFrame latest={0};BOOL have=NO;
    for(unsigned count=0;count<16;++count){
        uint8_t data[1025];struct sockaddr_in a={0};socklen_t len=sizeof(a);
        ssize_t n=recvfrom(_socket,data,sizeof(data),0,(struct sockaddr*)&a,&len);
        if(n<0){if(errno==EINTR)continue;if(errno!=EAGAIN&&errno!=EWOULDBLOCK){MSRhythmHealthIncrement(&_ioErrors);[self reportHealth:MSRhythmHealthReceiveError now:now];}break;}
        MSRhythmHealthIncrement(&_datagrams);
        if(len!=sizeof(a)||a.sin_family!=AF_INET||a.sin_addr.s_addr!=htonl(INADDR_LOOPBACK)||a.sin_port!=htons(MS_RHYTHM_PORT))continue;
        MSRhythmCaptureHealth health={0};
        if (_captureHealthUntil > 0 && now <= _captureHealthUntil &&
            MSCaptureHealthDecode(data,(size_t)n,_session,_server,_captureHealthSequence,&health)) {
            _captureHealthUntil=0; _captureHealthSequence=health.sequence;
            _lastCaptureHealth = health;
            // Process-lifetime counters are evidence only, NEVER fresh audio.
            const unsigned stages[]={0,2,3,5,9,10,12,16,17}; unsigned stage=0;
            while(stage<sizeof(stages)/sizeof(stages[0]) && health.counts[stages[stage]])++stage;
            MSDiagEvent(@"pet",@"state",@"ok",@{
                @"source":([NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]?@"plugin":@"app"),
                @"reason":@"rhythm_capture_health",@"read_stage":@(stage),@"code":@(health.flags),
                @"count":@(health.counts[3]),@"samples":@(health.counts[12]),
                @"value":@(health.counts[16]),@"input_ready":@NO,
                @"capture_clients":@(health.clients), @"candidate_rejected":@(health.counts[4]),
                @"format_query_rejected":@(health.counts[6]), @"format_rejected":@(health.counts[7]),
                @"quantum_rejected":@(health.counts[8]), @"render_errors":@(health.counts[11]),
                @"invalid_buffers":@(health.counts[13]), @"ring_full":@(health.counts[14]),
                @"publish_failed":@(health.counts[18])});
            continue;
        }
        if (_captureHealthUntil > 0 && n >= 8 && !memcmp(data,"MSH2",4) && MSRRead16(data+4)==5) {
            [self reportCaptureEvent:5u reason:@"rhythm_health_rejected" valid:NO];
            continue; // Rejected health can never enter the feature-frame path.
        }
        MSRhythmEnvelope envelope={0};MSRhythmFrame frame={0};
        if(!MSRhythmDecodePacket(data,(size_t)n,_session,&envelope,&frame))continue;
        int decision=MSRhythmReceive(&_received,&envelope,&frame,now);
        if(decision==MSRhythmReceiveReject)continue;
        if(_server!=envelope.server){
            _server = envelope.server;
            [self reportCaptureEvent:6u reason:@"rhythm_service_bound" valid:YES];
            memset(&_lastCaptureHealth,0,sizeof(_lastCaptureHealth));
            _captureHealthSequence=0;_captureHealthAt=_captureHealthUntil=0;
            uint64_t owner=0;arc4random_buf(&owner,sizeof(owner));if(!owner)owner=1;
            if(_sessionHandler)_sessionHandler(owner);
        }
        MSRhythmHealthIncrement(&_decoded);
        _server=envelope.server;
        if(decision==MSRhythmReceiveReset){_hasUpdate=NO;have=NO;[self clearOnce];continue;}
        // Latest-value mailbox: buffered beats never become a burst of actions.
        MSRhythmHealthIncrement(&_updates);_lastUpdate=frame;_hasUpdate=YES;
        latest=frame;have=YES;
    }
    [self requestCaptureHealthAt:now];
    if(have){
        _cleared=NO;
        if(_updateHandler){_updateHandler(latest,now);[self reportCaptureEvent:7u reason:@"rhythm_frame_forwarded" valid:YES];}
    }
    else if(!MSRhythmReceiveFresh(&_received,now))[self clearOnce];
    MSRhythmHealthSample sample={now,_startedAt,_datagrams,_decoded,
        MSRhythmReceiveFresh(&_received,now),_hasUpdate,_lastUpdate};
    [self reportHealth:MSRhythmHealthClassify(sample) now:now];
}
- (void)stop {
    [_timer invalidate];_timer=nil;
    if(_socket>=0){[self sendLease:NO];close(_socket);_socket=-1;}
    _session=_server=_requestSequence=0;
    _captureHealthUntil=_captureHealthAt=0;_captureHealthSequence=0;
    memset(&_lastCaptureHealth,0,sizeof(_lastCaptureHealth));
    MSRhythmReceiveResetState(&_received);[self clearOnce];
}
- (void)dealloc { [_timer invalidate];if(_socket>=0)close(_socket); }
@end
@interface MSRhythmPetBinding : NSObject
@property(nonatomic,weak) MiniSightPetView *pet;
@property(nonatomic,strong) MiniSightRhythmClient *client;
@property(nonatomic) NSUInteger token;
@property(nonatomic) BOOL enabled;
@property(nonatomic) MSMusicProgressFence progress;
@property(nonatomic) NSUInteger inputEvidenceMode;
@property(nonatomic) BOOL inputEvidenceSeen;
@property(nonatomic) MSMusicDiagnosticBudget applicationBudget;
@end
@implementation MSRhythmPetBinding
- (void)dealloc { [_client stop]; }
@end
static char MSRhythmPetBindingKey;
static BOOL MSRhythmPetInputEligible(MiniSightPetView *pet) {
    // Keep existing owner vetoes until parent separates daily and music owners.
    // Lyrics text itself is never tested; lyricsSuppressed is the attention gate.
    return pet && pet.musicPlaying && pet.window && !pet.window.hidden &&
        !pet.hidden && pet.alpha > .01 && pet.roamPace > 0 && !pet.roamingPaused &&
        !pet.interactionActive && !pet.activityActive && !pet.lyricsSuppressed &&
        !UIAccessibilityIsReduceMotionEnabled();
}
void MiniSightRhythmConfigurePet(MiniSightPetView *pet,BOOL enabled,NSUInteger token) {
    // Compatibility entry has NO measured position. Never infer seeks from
    // interpolated/default-zero musicPosition or metadata tick clocks.
    MiniSightRhythmConfigurePetWithPosition(pet,enabled,token,NAN);
}
void MiniSightRhythmConfigurePetWithPosition(MiniSightPetView *pet,BOOL enabled,NSUInteger token,double position) {
    // Legacy callers do not supply a sampling date: no seek proof is inferred.
    (void)position;
    MiniSightRhythmConfigurePetWithEvidence(pet,enabled,token,NAN,NAN,NAN);
}
void MiniSightRhythmConfigurePetWithEvidence(MiniSightPetView *pet,BOOL enabled,NSUInteger token,double position,double rate,double sampleWall) {
    NSCAssert(NSThread.isMainThread,@"rhythm host wiring must be main-thread");
    if(!pet)return;
    MSRhythmPetBinding *binding=objc_getAssociatedObject(pet,&MSRhythmPetBindingKey);
    if(!binding){
        binding=[MSRhythmPetBinding new];binding.pet=pet;binding.client=[MiniSightRhythmClient new];
        __weak MSRhythmPetBinding *weakBinding=binding;
        binding.client.eligibilityHandler=^BOOL {
            MSRhythmPetBinding *current=weakBinding;
            return current.enabled && MSRhythmPetInputEligible(current.pet);
        };
        binding.client.updateHandler=^(MSRhythmFrame frame,double receivedAt){
            MSRhythmPetBinding *current=weakBinding;
            if (!current) return;
            BOOL admitted = current.enabled && MSRhythmPetInputEligible(current.pet);
            if (admitted) [current.pet applyRhythmFrame:frame receivedAt:receivedAt];
            else [current.pet clearRhythm];
            MSMusicDiagnosticBudget budget = current.applicationBudget;
            if (MSMusicDiagnosticAllow(&budget, admitted ? 0u : 1u, receivedAt)) {
                MSDiagEvent(@"pet", @"apply", admitted ? @"ok" : @"skipped", @{
                    @"source":([NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"]?@"plugin":@"app"),
                    @"reason": admitted ? @"rhythm_apply_invoked" : @"rhythm_apply_blocked",
                    @"generation":@(current.token), @"valid":@(admitted), @"input_ready":@NO});
                current.applicationBudget = budget;
            }
        };
        binding.client.clearHandler=^{[weakBinding.pet clearRhythm];};
        binding.client.sessionHandler=^(uint64_t owner){[weakBinding.pet resetRhythmForSession:owner];};
        objc_setAssociatedObject(pet,&MSRhythmPetBindingKey,binding,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    // Host eligibility is rechecked independently of metadata availability.
    enabled = enabled && token > 0 && MSRhythmPetInputEligible(pet);
    NSUInteger inputMode = enabled ? (MiniSightRhythmLiveTransportCompiled() ? 2u : 1u) : 0u;
    if (!binding.inputEvidenceSeen || binding.inputEvidenceMode != inputMode) {
        binding.inputEvidenceSeen = YES;
        binding.inputEvidenceMode = inputMode;
        MSDiagEvent(@"pet", @"state", @"ok", @{@"source": ([NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"] ? @"plugin" : @"app"), @"reason": @"rhythm_transport_mode",
            @"input_mode": @(inputMode), @"input_ready": @NO, @"enabled": @(enabled),
            @"active": @(MiniSightRhythmLiveTransportCompiled())});
    }
    double now=CACurrentMediaTime();
    MSMusicProgressFence progress=binding.progress;
    BOOL wasReady=progress.valid;
    MSMusicProgressDecision decision=MSMusicProgressObserve(&progress,enabled,token,
        position,rate,sampleWall,NSDate.date.timeIntervalSince1970,now);
    binding.progress=progress;
    BOOL seekReset = decision.reset && decision.ready && wasReady;
    if(binding.token!=token||binding.enabled!=enabled||seekReset){[binding.client stop];[pet clearRhythm];}
    if (wasReady != decision.ready || decision.reset) {
        MSDiagEvent(@"pet", @"state", @"ok", @{@"source": ([NSProcessInfo.processInfo.processName isEqualToString:@"SpringBoard"] ? @"plugin" : @"app"),
            @"reason": @"rhythm_progress_evidence", @"valid": @(decision.ready), @"code": @(decision.reset)});
    }
    binding.token=token;binding.enabled=enabled;
    pet.rhythmFollowing=YES; // Only audio features can animate a beat.
    [binding.client configureEnabled:enabled];
}
