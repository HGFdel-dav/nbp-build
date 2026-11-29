#pragma once
#include "MSPetSongCore.h"
/* Legacy title-only ABI retained for source compatibility, but it cannot prove
 * catalog identity, source coherence, artist/version or advancing playback.
 * All production callers must use MSPSEvidenceGrade + MSPSObserve instead. */
static inline int MSPetPlaybackVerified(uint64_t requested, uint64_t sampled,
 uint64_t now, const char *wantedApp, const char *actualApp,
 const char *wantedTitle, const char *actualTitle, int playing, int cancelled) {
 (void)requested;(void)sampled;(void)now;(void)wantedApp;(void)actualApp;
 (void)wantedTitle;(void)actualTitle;(void)playing;(void)cancelled;
 return 0;
}
