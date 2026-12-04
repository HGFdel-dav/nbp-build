/* Used by the ObjC lease. No runtime/I/O or optimistic readiness inference. */
#ifndef MGB_TRANSPORT_CORE_H
#define MGB_TRANSPORT_CORE_H
#include "MGBHandshakeCore.h"
typedef enum { MGBTransportHost=0, MGBTransportChild } MGBTransportRole;
typedef enum { MGBTransportHeld=0, MGBTransportInstalling, MGBTransportInstalled, MGBTransportUsable, MGBTransportClosed } MGBTransportPhase;
typedef struct { MGBTransportRole role; MGBTransportPhase phase; MGBStatus terminal; MGBPeer peer; uint64_t deadline; } MGBTransportState;
static inline MGBStatus MGBTransportStop(MGBTransportState *s,MGBStatus why) {
 if(s->phase!=MGBTransportClosed){s->phase=MGBTransportClosed;s->terminal=why==MGBOK?MGBCancelled:why;}
 return s->terminal;
}
static inline bool MGBTransportInitUntil(MGBTransportState *s,MGBTransportRole role,MGBPeer peer,uint64_t now,uint64_t deadline) {
 if(!s || peer.pid<=0 || (role!=MGBTransportHost && role!=MGBTransportChild) || now>=deadline)return false;
 *s=(MGBTransportState){.role=role,.phase=MGBTransportHeld,.terminal=MGBOK,.peer=peer,.deadline=deadline};return true;
}
static inline MGBStatus MGBTransportTick(MGBTransportState *s,uint64_t now) {
 if(s->phase==MGBTransportClosed)return s->terminal;
 if(s->phase!=MGBTransportUsable && now>=s->deadline)return MGBTransportStop(s,MGBExpired);
 return MGBOK;
}
static inline MGBStatus MGBTransportCheck(MGBTransportState *s,MGBPeer peer,uint64_t now) {
 MGBStatus r=MGBTransportTick(s,now);if(r!=MGBOK)return r;
 if(!MGBPeerEqual(s->peer,peer))return MGBTransportStop(s,MGBWrongIdentity);
 return MGBOK;
}
static inline MGBStatus MGBTransportBeginInstall(MGBTransportState *s,MGBPeer peer,uint64_t now) {
 MGBStatus r=MGBTransportCheck(s,peer,now);if(r!=MGBOK)return r;
 if(s->role!=MGBTransportChild || s->phase!=MGBTransportHeld)return MGBWrongStage;
 s->phase=MGBTransportInstalling;return MGBOK;
}
static inline MGBStatus MGBTransportInstalledResult(MGBTransportState *s,bool success,MGBPeer peer,uint64_t now) {
 MGBStatus r=MGBTransportCheck(s,peer,now);if(r!=MGBOK)return r;
 if(s->role!=MGBTransportChild || s->phase!=MGBTransportInstalling)return MGBWrongStage;
 if(!success)return MGBTransportStop(s,MGBTransportError);
 s->phase=MGBTransportInstalled;return MGBOK;
}
static inline MGBStatus MGBTransportConfirm(MGBTransportState *s,MGBPeer peer,bool proof,uint64_t now) {
 MGBStatus r=MGBTransportCheck(s,peer,now);if(r!=MGBOK)return r;
 if(!proof)return MGBTransportStop(s,MGBWrongIdentity);
 MGBTransportPhase expected=s->role==MGBTransportHost?MGBTransportHeld:MGBTransportInstalled;
 if(s->phase!=expected)return MGBWrongStage;
 s->phase=MGBTransportUsable;return MGBOK;
}
static inline MGBStatus MGBTransportMayUse(MGBTransportState *s,MGBPeer peer,uint64_t now) {
 MGBStatus r=MGBTransportCheck(s,peer,now);if(r!=MGBOK)return r;
 return s->phase==MGBTransportUsable?MGBOK:MGBWrongStage;
}
#endif
