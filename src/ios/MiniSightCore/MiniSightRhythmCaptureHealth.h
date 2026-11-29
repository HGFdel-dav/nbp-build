#ifndef MINISIGHT_RHYTHM_CAPTURE_HEALTH_H
#define MINISIGHT_RHYTHM_CAPTURE_HEALTH_H
#include "MiniSightRhythmWire.h"
#define MS_CAPTURE_HEALTH_COUNTS 20u
#define MS_CAPTURE_HEALTH_BYTES (MS_RHYTHM_HEADER+12u+4u*MS_CAPTURE_HEALTH_COUNTS)
typedef struct { uint64_t sequence; uint32_t clients, flags, counts[MS_CAPTURE_HEALTH_COUNTS]; } MSRhythmCaptureHealth;
// Optional type4/5 diagnostics share the existing authenticated subscription.
// No feature frames, epochs, beat clocks, capture state or leases are modified.
static inline size_t MSCaptureHealthRequest(uint8_t *p,size_t n,uint64_t session,uint64_t server,uint64_t seq) {
 if(!p||n<MS_RHYTHM_HEADER||!session||!server||!seq)return 0;
 memset(p,0,MS_RHYTHM_HEADER);memcpy(p,"MSH2",4);MSRWrite16(p+4,4);
 MSRWrite64(p+8,session);MSRWrite64(p+16,server);MSRWrite64(p+24,seq);return MS_RHYTHM_HEADER;
}
static inline bool MSCaptureHealthDecode(const uint8_t *p,size_t n,uint64_t session,uint64_t server,uint64_t previous,MSRhythmCaptureHealth *out) {
 if(!p||!out||!session||!server||n!=MS_CAPTURE_HEALTH_BYTES||memcmp(p,"MSH2",4)||
 MSRRead16(p+4)!=5||MSRRead16(p+6)!=MS_CAPTURE_HEALTH_BYTES-MS_RHYTHM_HEADER||
 MSRRead64(p+8)!=session||MSRRead64(p+16)!=server||!MSRRead64(p+24)||MSRRead64(p+24)<=previous)return false;
 const uint8_t *q=p+MS_RHYTHM_HEADER;
 if(MSRRead32(q)!=1||MSRRead32(q+4)>32||(MSRRead32(q+8)&~7u))return false;
 MSRhythmCaptureHealth h={0};h.sequence=MSRRead64(p+24);h.clients=MSRRead32(q+4);h.flags=MSRRead32(q+8);
 for(unsigned i=0;i<MS_CAPTURE_HEALTH_COUNTS;i++)h.counts[i]=MSRRead32(q+12+4*i);
 *out=h;return true;
}
#endif
