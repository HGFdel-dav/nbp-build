#ifndef MS_MUSIC_FAILURE_POLICY_H
#define MS_MUSIC_FAILURE_POLICY_H
#include <stdint.h>
#include <math.h>
/* Pure production policy. State 0 is unknown; only 2 is a confirmed pause.
 * Enumeration yielding no clients can NEVER establish playback state. */
static inline const char *MSMusicScopedEmptyReason(unsigned seen, unsigned admitted) {
    return !seen ? "no_clients" : (!admitted ? "no_admitted_client" : "no_playing");
}
static inline const char *MSMusicScopedStateReason(uint32_t state) {
    switch (state) {
        case 1: return "ok";
        case 2: return "paused";
        case 3: return "stopped";
        case 4: return "interrupted";
        case 5: return "seeking";
        default: return "state_error";
    }
}
/* Evidence-only rate budget. A fixed enum slot per reason prevents retry floods.
 * 60s repeat interval, maximum 24 events per fixed 60-second window. */
typedef struct { double at[32], window; unsigned count; uint32_t seen; } MSMusicDiagnosticBudget;
static inline int MSMusicDiagnosticAllow(MSMusicDiagnosticBudget *b, unsigned slot, double now) {
    if (!b || slot >= 32 || !isfinite(now) || !(now >= 0.)) return 0;
    if (now < b->window) return 0;
    if (now - b->window >= 60.) { b->window = now; b->count = 0; }
    uint32_t bit = UINT32_C(1) << slot;
    if (b->count >= 24 || ((b->seen & bit) && now - b->at[slot] < 60.)) return 0;
    b->seen |= bit; b->at[slot] = now; ++b->count; return 1;
}
#endif
