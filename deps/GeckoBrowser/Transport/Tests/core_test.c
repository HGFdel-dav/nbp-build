#include "MGBHandshakeCore.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
static unsigned checks;
#define CHECK(x) do {checks++;assert(x);}while(0)
static MGBPeer good={101,501,501,33};
static void stages(void) {
 for(unsigned stage=MGBWaiting;stage<=MGBStopped;stage++)for(unsigned event=MGBIssue;event<=MGBCommit;event++)for(unsigned auth=0;auth<2;auth++) {
  MGBState s;CHECK(MGBInit(&s,100,80));CHECK(MGBBind(&s,good,101)==MGBOK);
  s.stage=(MGBStage)stage;if(stage==MGBStopped)s.terminal=MGBCancelled;
  MGBState before=s;MGBStatus r=MGBStep(&s,(MGBEvent)event,good,auth!=0,110);
  if(stage==MGBStopped){CHECK(r==MGBCancelled);CHECK(s.stage==MGBStopped);}
  else if(!auth){CHECK(r==MGBWrongIdentity);CHECK(s.stage==before.stage);}
  else if(stage==event){CHECK(r==MGBOK);CHECK(s.stage==stage+1);}
  else {CHECK(r==MGBWrongStage);CHECK(s.stage==before.stage);}
 }
}
static void lifecycle(void) {
 MGBState s;CHECK(!MGBInit(&s,UINT64_MAX,2));CHECK(!MGBInit(&s,1,0));
 CHECK(MGBInit(&s,10,80));CHECK(MGBStep(&s,MGBIssue,good,true,12)==MGBWrongIdentity);
 CHECK(MGBBind(&s,good,12)==MGBOK);CHECK(MGBBind(&s,good,12)==MGBWrongStage);
 for(unsigned event=MGBIssue;event<=MGBCommit;event++)CHECK(MGBStep(&s,(MGBEvent)event,good,true,15+event)==MGBOK);
 CHECK(s.stage==MGBReady);CHECK(MGBTick(&s,1000)==MGBOK);
 CHECK(MGBStop(&s,MGBCancelled)==MGBCancelled);CHECK(MGBStop(&s,MGBTransportError)==MGBCancelled);
 CHECK(MGBStep(&s,MGBIssue,good,true,30)==MGBCancelled);
 for(unsigned stage=MGBWaiting;stage<MGBReady;stage++) {
  CHECK(MGBInit(&s,10,80));CHECK(MGBBind(&s,good,11)==MGBOK);s.stage=(MGBStage)stage;
  CHECK(MGBTick(&s,89)==MGBOK);CHECK(MGBTick(&s,90)==MGBExpired);CHECK(s.stage==MGBStopped);
  CHECK(MGBStep(&s,MGBCommit,good,true,91)==MGBExpired);
 }
 for(unsigned stage=MGBWaiting;stage<=MGBReady;stage++)for(unsigned event=MGBIssue;event<=MGBCommit;event++) {
  CHECK(MGBInit(&s,0,80));CHECK(MGBBind(&s,good,1)==MGBOK);s.stage=(MGBStage)stage;
  CHECK(MGBStop(&s,MGBCancelled)==MGBCancelled);CHECK(MGBStep(&s,(MGBEvent)event,good,true,2)==MGBCancelled);
 }
}
static void identities(void) {
 for(unsigned field=0;field<4;field++) {
  MGBPeer bad=good;
  if(field==0)bad.pid++;if(field==1)bad.uid++;if(field==2)bad.gid++;if(field==3)bad.asid++;
  CHECK(!MGBPeerEqual(good,bad));MGBState s;CHECK(MGBInit(&s,1,80));CHECK(MGBBind(&s,good,2)==MGBOK);
  CHECK(MGBStep(&s,MGBIssue,bad,true,3)==MGBWrongIdentity);CHECK(s.stage==MGBWaiting);
 }
 MGBPeer absent={0};CHECK(!MGBPeerEqual(absent,absent));MGBState s;CHECK(MGBInit(&s,1,80));CHECK(MGBBind(&s,absent,2)==MGBWrongIdentity);CHECK(!s.peerBound);
 uint8_t a[32],b[32];memset(a,0x91,32);memcpy(b,a,32);CHECK(MGBBytesEqual(a,b,32));
 for(unsigned i=0;i<32;i++){b[i]^=1;CHECK(!MGBBytesEqual(a,b,32));b[i]^=1;}
 CHECK(!MGBBytesEqual(NULL,a,32));CHECK(!MGBBytesEqual(a,b,31));
}
static void interleave(void) {
 MGBState first,second;CHECK(MGBInit(&first,10,80));CHECK(MGBInit(&second,10,80));CHECK(MGBBind(&first,good,11)==MGBOK);
 MGBPeer other=good;other.pid++;CHECK(MGBBind(&second,other,11)==MGBOK);
 CHECK(MGBStep(&first,MGBIssue,other,true,12)==MGBWrongIdentity);CHECK(MGBStep(&second,MGBIssue,good,true,12)==MGBWrongIdentity);
 for(unsigned e=MGBIssue;e<=MGBCommit;e++)CHECK(MGBStep(&first,(MGBEvent)e,good,true,20+e)==MGBOK);
 MGBStop(&first,MGBCancelled);CHECK(second.stage==MGBWaiting);
 for(unsigned e=MGBIssue;e<=MGBCommit;e++)CHECK(MGBStep(&second,(MGBEvent)e,other,true,30+e)==MGBOK);
 CHECK(second.stage==MGBReady);
}
int main(void){stages();lifecycle();identities();interleave();printf("PASS production state checks=%u\n",checks);return 0;}
