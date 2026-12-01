#import "MiniSightBlip.h"
#import "MiniSightBlipPolicy.h"
#import "MiniSightLog.h"
#import <AVFoundation/AVFoundation.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

static AVAudioPlayer *gPlayer;
static CFTimeInterval gLast;

static bool MSBlipHasOtherAudio(void *context) {
    (void)context;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    return session.isOtherAudioPlaying || session.secondaryAudioShouldBeSilencedHint;
}
static MSBlipSession MSBlipSessionState(void *context) {
    (void)context;
    AVAudioSession *session = AVAudioSession.sharedInstance;
    if (![session.mode isEqualToString:AVAudioSessionModeDefault]) return MSBlipUnsafe;
    AVAudioSessionCategoryOptions options = session.categoryOptions;
    if ([session.category isEqualToString:AVAudioSessionCategoryAmbient] &&
        (options & ~AVAudioSessionCategoryOptionMixWithOthers) == 0) return MSBlipAmbient;
    if ([session.category isEqualToString:AVAudioSessionCategorySoloAmbient] && options == 0)
        return MSBlipIdleSolo;
    // Playback, capture, voice chat, ducking, unknown profiles belong to the host.
    return MSBlipUnsafe;
}
static bool MSBlipConfigureAmbient(void *context) {
    // Recheck immediately before mutation, never restore/deactivate somebody's session.
    if (MSBlipHasOtherAudio(context)) return false;
    MSBlipSession state = MSBlipSessionState(context);
    if (state == MSBlipAmbient) return true;
    if (state != MSBlipIdleSolo) return false;
    NSError *error = nil;
    // Ambient mixes automatically. Explicit MixWithOthers is not valid here.
    BOOL ok = [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryAmbient
                                                   mode:AVAudioSessionModeDefault
                                                options:0 error:&error];
    return ok && error == nil;
}
static bool MSBlipCreate(void *context) {
    (void)context;
    if (gPlayer) return true;
    const int rate = 22050, frames = 900; // ~41 ms, original PCM/volume unchanged
    NSMutableData *wav = [NSMutableData data];
    uint32_t chunk = 36 + frames * 2, dataLen = frames * 2, sr = rate, br = rate * 2, fmtLen = 16;
    uint16_t pcm = 1, ch = 1, align = 2, bits = 16;
    [wav appendBytes:"RIFF" length:4]; [wav appendBytes:&chunk length:4];
    [wav appendBytes:"WAVEfmt " length:8]; [wav appendBytes:&fmtLen length:4];
    [wav appendBytes:&pcm length:2]; [wav appendBytes:&ch length:2];
    [wav appendBytes:&sr length:4]; [wav appendBytes:&br length:4];
    [wav appendBytes:&align length:2]; [wav appendBytes:&bits length:2];
    [wav appendBytes:"data" length:4]; [wav appendBytes:&dataLen length:4];
    for (int i = 0; i < frames; i++) {
        double t = (double)i / rate;
        double envelope = exp(-t * 55.0);
        double tone = sin(2.0 * M_PI * 760.0 * t) * 0.80
                    + sin(2.0 * M_PI * 1140.0 * t) * 0.20;
        int16_t v = (int16_t)(8200.0 * envelope * tone);
        [wav appendBytes:&v length:2];
    }
    NSError *error = nil;
    gPlayer = [[AVAudioPlayer alloc] initWithData:wav error:&error];
    if (!gPlayer || error) { gPlayer = nil; return false; }
    gPlayer.volume = 0.24f;
    return true;
}
static bool MSBlipPrepare(void *context) {
    (void)context;
    return [gPlayer prepareToPlay];
}
static bool MSBlipPlay(void *context) {
    (void)context;
    gPlayer.currentTime = 0;
    return [gPlayer play];
}
@implementation MiniSightBlip
+ (void)playIfEnabled:(BOOL)enabled {
    // Gestures are main-thread callers. Drop unexpected off-main calls instead
    // of queuing stale sounds after cancellation or host ownership changes.
    if (!enabled || !NSThread.isMainThread) return;
    CFTimeInterval now = CACurrentMediaTime();
    if (now - gLast < 0.10) return;
    gLast = now;
    const MSBlipOperations operations = { NULL, MSBlipHasOtherAudio, MSBlipSessionState,
        MSBlipConfigureAmbient, MSBlipCreate, MSBlipPrepare, MSBlipPlay };
    MSBlipResult result = MSBlipRun(&operations);
    if (result != MSBlipPlayed) {
        [gPlayer stop]; // only our 41ms effect, never a host player/session
        if (result >= MSBlipCreateFailed) gPlayer = nil;
    }
    // Existing bounded/sanitized diagnostics; fixed numeric codes, no NSError
    // strings, device routes, app identities or audio content. At most one/5s.
    static CFTimeInterval lastDiagnostic;
    if (lastDiagnostic == 0 || now - lastDiagnostic >= 5.0) {
        lastDiagnostic = now;
        MSDiagEvent(@"runtime", @"sample", result == MSBlipPlayed ? @"ok" : @"skipped",
                    @{ @"reason": result == MSBlipPlayed ? @"allow" : @"gate_closed", @"code": @(2400 + result) });
    }
}
@end
