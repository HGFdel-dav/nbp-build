/* Production ordering coordinator. Only the owner-supplied Bind is trusted.
 * uintptr_t values are retained-object identity keys supplied by the ObjC adapter,
 * NOT PIDs or bearer credentials. All calls share the existing host serial queue.
 */
#ifndef MGB_BINDING_ORDER_H
#define MGB_BINDING_ORDER_H
#include "MGBHandshakeCore.h"
typedef enum { MGBOrderReject=0, MGBOrderWait, MGBOrderBound, MGBOrderIssue, MGBOrderTerminate } MGBOrderAction;
typedef struct { MGBStatus status; MGBOrderAction action; } MGBOrderResult;
typedef struct {
 uintptr_t trustedKey, requestKey;
 MGBPeer requestPeer;
 bool requestSeen, waiting;
} MGBOrder;
static inline MGBOrderResult MGBOrderResultMake(MGBStatus status,MGBOrderAction action) {
 return (MGBOrderResult){status,action};
}
static inline MGBOrderResult MGBOrderEnd(MGBState *s,MGBOrder *o,MGBStatus reason) {
 MGBStatus r=MGBStop(s,reason);o->waiting=false;o->trustedKey=0;o->requestKey=0;
 return MGBOrderResultMake(r,MGBOrderTerminate);
}
static inline MGBOrderResult MGBOrderReceive(MGBState *s,MGBOrder *o,uintptr_t callerKey,MGBPeer caller,bool credentialsMatch,uint64_t now) {
 MGBStatus r=MGBTick(s,now);
 if(r!=MGBOK)return MGBOrderEnd(s,o,r);
 if(!credentialsMatch || !callerKey || caller.pid<=0)return MGBOrderResultMake(MGBWrongIdentity,MGBOrderReject);
 if(s->stage!=MGBWaiting || o->requestSeen)return MGBOrderResultMake(MGBWrongStage,MGBOrderReject);
 if(s->peerBound && (callerKey!=o->trustedKey || !MGBPeerEqual(s->peer,caller)))
  return MGBOrderResultMake(MGBWrongIdentity,MGBOrderReject);
 o->requestSeen=true;o->requestKey=callerKey;o->requestPeer=caller;
 if(!s->peerBound) { o->waiting=true;return MGBOrderResultMake(MGBOK,MGBOrderWait); }
 o->waiting=false;
 r=MGBStep(s,MGBIssue,caller,true,now);
 if(r!=MGBOK)return MGBOrderEnd(s,o,r);
 return MGBOrderResultMake(MGBOK,MGBOrderIssue);
}
static inline MGBOrderResult MGBOrderBind(MGBState *s,MGBOrder *o,uintptr_t trustedKey,MGBPeer peer,uint64_t now) {
 MGBStatus r=MGBTick(s,now);
 if(r!=MGBOK)return MGBOrderEnd(s,o,r);
 if(s->stage!=MGBWaiting || s->peerBound || o->trustedKey)return MGBOrderResultMake(MGBWrongStage,MGBOrderReject);
 if(!trustedKey || peer.pid<=0)return MGBOrderEnd(s,o,MGBWrongIdentity);
 if(o->requestSeen && (o->requestKey!=trustedKey || !MGBPeerEqual(o->requestPeer,peer)))
  return MGBOrderEnd(s,o,MGBWrongIdentity);
 r=MGBBind(s,peer,now);
 if(r!=MGBOK)return MGBOrderEnd(s,o,r);
 o->trustedKey=trustedKey;
 if(!o->requestSeen)return MGBOrderResultMake(MGBOK,MGBOrderBound);
 o->waiting=false;
 r=MGBStep(s,MGBIssue,peer,true,now);
 if(r!=MGBOK)return MGBOrderEnd(s,o,r);
 return MGBOrderResultMake(MGBOK,MGBOrderIssue);
}
#endif
