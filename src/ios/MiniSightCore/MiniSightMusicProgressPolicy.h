#ifndef MINISIGHT_MUSIC_PROGRESS_POLICY_H
#define MINISIGHT_MUSIC_PROGRESS_POLICY_H
/* Real MediaRemote position evidence, NOT a beat generator. No UI clock may
 * renew sampleWall. Wall time is used only to bound the cross-process lease;
 * owner mono time fences clock reversals. No metadata/lyrics prerequisite. */
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#define MS_MUSIC_PROGRESS_LEASE 6.
static inline bool MSMusicMeasuredProgress(double elapsed, double rate,
    double mediaAge, double duration) {
    double limit = isfinite(duration) && duration > 0. ? duration : 3600.;
    return limit > 0. && limit <= 3600. && isfinite(elapsed) && elapsed >= 0. &&
        elapsed <= limit && isfinite(rate) && rate > 0. && rate <= 4. &&
        isfinite(mediaAge) && mediaAge >= -3. && mediaAge <= limit + 3. &&
        elapsed + fmax(0., mediaAge) * rate <= limit + .1;
}
typedef struct {
    uint64_t token;
    bool valid, hasSample, hasClock;
    double position, rate, sampleWall, lastMono;
} MSMusicProgressFence;
typedef struct { bool ready, reset; } MSMusicProgressDecision;
static inline bool MSMusicProgressFresh(double sampleWall, double nowWall) {
    return isfinite(sampleWall) && sampleWall > 0. && isfinite(nowWall) &&
        nowWall >= sampleWall && nowWall - sampleWall <= MS_MUSIC_PROGRESS_LEASE;
}
static inline MSMusicProgressDecision MSMusicProgressObserve(MSMusicProgressFence *s,
    bool enabled, uint64_t token, double position, double rate,
    double sampleWall, double nowWall, double nowMono) {
    MSMusicProgressDecision d = {false, false};
    if (!s) return d;
    bool sameToken = token == s->token;
    bool ready = enabled && token && MSMusicProgressFresh(sampleWall, nowWall) &&
        isfinite(nowMono) && (!s->hasClock || nowMono >= s->lastMono) &&
        isfinite(position) && position >= 0. && position <= 3600. &&
        isfinite(rate) && rate > 0. && rate <= 4.;
    if (ready && s->hasSample && sameToken) {
        double delta = sampleWall - s->sampleWall;
        if (delta < 0. || (delta == 0. && (position != s->position || rate != s->rate))) ready = false;
        else if (delta > 0.)
            d.reset = fabs(position - (s->position + delta * s->rate)) > .8 || rate != s->rate;
    }
    d.reset = d.reset || ready != s->valid || (ready && token != s->token);
    d.ready = ready;
    if (!sameToken) s->hasSample = false;
    s->valid = ready; s->token = token;
    if (isfinite(nowMono) && (!s->hasClock || nowMono >= s->lastMono)) {
        s->lastMono = nowMono; s->hasClock = true;
    }
    if (ready) { s->position = position; s->rate = rate; s->sampleWall = sampleWall; s->hasSample = true; }
    return d;
}
#endif
