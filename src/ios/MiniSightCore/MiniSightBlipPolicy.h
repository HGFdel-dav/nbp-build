#ifndef MINISIGHT_BLIP_POLICY_H
#define MINISIGHT_BLIP_POLICY_H
#include <stdbool.h>
#include <stddef.h>
/* Reconstructed from retained adapter interface, not a claim of byte-identical recovery. */
typedef enum { MSBlipUnsafe, MSBlipIdleSolo, MSBlipAmbient } MSBlipSession;
typedef enum { MSBlipPlayed, MSBlipOtherAudio, MSBlipUnsafeSession,
 MSBlipConfigureFailed, MSBlipCreateFailed, MSBlipPrepareFailed, MSBlipPlayFailed } MSBlipResult;
typedef struct {
 void *context;
 bool (*hasOtherAudio)(void *);
 MSBlipSession (*sessionState)(void *);
 bool (*configureAmbient)(void *);
 bool (*create)(void *);
 bool (*prepare)(void *);
 bool (*play)(void *);
} MSBlipOperations;
static inline MSBlipResult MSBlipCheck(const MSBlipOperations *o) {
 if(o->hasOtherAudio(o->context)) return MSBlipOtherAudio;
 if(o->sessionState(o->context)!=MSBlipAmbient) return MSBlipUnsafeSession;
 return MSBlipPlayed;
}
static inline MSBlipResult MSBlipRun(const MSBlipOperations *o) {
 if(!o || !o->hasOtherAudio || !o->sessionState || !o->configureAmbient ||
    !o->create || !o->prepare || !o->play) return MSBlipUnsafeSession;
 if(o->hasOtherAudio(o->context)) return MSBlipOtherAudio;
 MSBlipSession s=o->sessionState(o->context);
 if(s==MSBlipUnsafe) return MSBlipUnsafeSession;
 if(s!=MSBlipAmbient) {
  if(s!=MSBlipIdleSolo) return MSBlipUnsafeSession;
  if(!o->configureAmbient(o->context)) return MSBlipConfigureFailed;
 }
 MSBlipResult r=MSBlipCheck(o); if(r!=MSBlipPlayed) return r;
 if(!o->create(o->context)) return MSBlipCreateFailed;
 r=MSBlipCheck(o); if(r!=MSBlipPlayed) return r;
 if(!o->prepare(o->context)) return MSBlipPrepareFailed;
 r=MSBlipCheck(o); if(r!=MSBlipPlayed) return r;
 return o->play(o->context)?MSBlipPlayed:MSBlipPlayFailed;
}
#endif
