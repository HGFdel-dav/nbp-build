/* Project-owned handshake state machine. No system/private API, I/O, allocation or callbacks. */
#ifndef MGB_HANDSHAKE_CORE_H
#define MGB_HANDSHAKE_CORE_H
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
typedef enum { MGBWaiting=0, MGBEndpointIssued, MGBConnected, MGBProved, MGBReady, MGBStopped } MGBStage;
typedef enum { MGBOK=0, MGBWrongIdentity, MGBWrongStage, MGBExpired, MGBCancelled, MGBTransportError, MGBBadInput } MGBStatus;
typedef enum { MGBIssue=0, MGBAccept, MGBProve, MGBCommit } MGBEvent;
typedef struct { int32_t pid; uint32_t uid,gid,asid; } MGBPeer;
typedef struct { MGBStage stage; MGBStatus terminal; uint64_t deadline; bool peerBound; MGBPeer peer; } MGBState;
static inline bool MGBPeerEqual(MGBPeer a,MGBPeer b) {
 return a.pid>0 && b.pid>0 && a.pid==b.pid && a.uid==b.uid && a.gid==b.gid && a.asid==b.asid;
}
static inline bool MGBBytesEqual(const void *left,const void *right,size_t n) {
 if(!left || !right || n!=32)return false;
 const uint8_t *a=left,*b=right;uint8_t diff=0;
 for(size_t i=0;i<n;i++)diff|=(uint8_t)(a[i]^b[i]);
 return diff==0;
}
static inline MGBStatus MGBStop(MGBState *s,MGBStatus why) {
 if(s->stage!=MGBStopped){s->stage=MGBStopped;s->terminal=why==MGBOK?MGBCancelled:why;}
 return s->terminal;
}
static inline bool MGBInit(MGBState *s,uint64_t now,uint64_t duration) {
 if(!s || duration==0 || UINT64_MAX-now<duration)return false;
 *s=(MGBState){.stage=MGBWaiting,.terminal=MGBOK,.deadline=now+duration};return true;
}
static inline MGBStatus MGBTick(MGBState *s,uint64_t now) {
 if(s->stage==MGBStopped)return s->terminal;
 if(s->stage!=MGBReady && now>=s->deadline)return MGBStop(s,MGBExpired);
 return MGBOK;
}
static inline MGBStatus MGBBind(MGBState *s,MGBPeer peer,uint64_t now) {
 MGBStatus r=MGBTick(s,now);if(r!=MGBOK)return r;
 if(s->stage!=MGBWaiting || s->peerBound)return MGBWrongStage;
 if(peer.pid<=0)return MGBWrongIdentity;
 s->peer=peer;s->peerBound=true;return MGBOK;
}
static inline MGBStatus MGBStep(MGBState *s,MGBEvent event,MGBPeer peer,bool identity,uint64_t now) {
 MGBStatus r=MGBTick(s,now);if(r!=MGBOK)return r;
 if(!identity || !s->peerBound || !MGBPeerEqual(s->peer,peer))return MGBWrongIdentity;
 MGBStage expected,next;
 switch(event){
  case MGBIssue:expected=MGBWaiting;next=MGBEndpointIssued;break;
  case MGBAccept:expected=MGBEndpointIssued;next=MGBConnected;break;
  case MGBProve:expected=MGBConnected;next=MGBProved;break;
  case MGBCommit:expected=MGBProved;next=MGBReady;break;
  default:return MGBBadInput;
 }
 if(s->stage!=expected)return MGBWrongStage;
 s->stage=next;return MGBOK;
}
#endif
