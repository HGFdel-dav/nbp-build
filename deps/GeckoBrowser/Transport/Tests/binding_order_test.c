#include "MGBBindingOrder.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>
static unsigned checks;
#define CHECK(x) do{checks++;assert(x);}while(0)
static MGBPeer peer={77,501,501,9};
static void setup(MGBState *s,MGBOrder *o){memset(o,0,sizeof(*o));CHECK(MGBInit(s,100,80));}
static void orders(void){
 for(unsigned first=0;first<2;first++){
  MGBState s;MGBOrder o;setup(&s,&o);MGBOrderResult r;
  if(first==0){r=MGBOrderReceive(&s,&o,0x123,peer,true,101);CHECK(r.action==MGBOrderWait);CHECK(!s.peerBound);CHECK(o.trustedKey==0);CHECK(s.stage==MGBWaiting);r=MGBOrderBind(&s,&o,0x123,peer,102);}
  else{r=MGBOrderBind(&s,&o,0x123,peer,101);CHECK(r.action==MGBOrderBound);CHECK(!o.requestSeen);CHECK(s.stage==MGBWaiting);r=MGBOrderReceive(&s,&o,0x123,peer,true,102);}
  CHECK(r.status==MGBOK && r.action==MGBOrderIssue);CHECK(s.peerBound && !o.waiting);CHECK(s.stage==MGBEndpointIssued);CHECK(s.deadline==180);
  CHECK(MGBOrderReceive(&s,&o,0x123,peer,true,103).action==MGBOrderReject);
  CHECK(MGBOrderBind(&s,&o,0x123,peer,103).action==MGBOrderReject);
  CHECK(MGBStep(&s,MGBAccept,peer,true,104)==MGBOK);CHECK(MGBStep(&s,MGBProve,peer,true,105)==MGBOK);CHECK(MGBStep(&s,MGBCommit,peer,true,106)==MGBOK);
  CHECK(MGBTick(&s,200)==MGBOK);CHECK(MGBOrderEnd(&s,&o,MGBCancelled).status==MGBCancelled);
 }
}
static void identities(void){
 for(unsigned variant=0;variant<7;variant++){
  MGBState s;MGBOrder o;setup(&s,&o);MGBPeer other=peer;uintptr_t key=0x123;
  CHECK(MGBOrderReceive(&s,&o,key,peer,true,101).action==MGBOrderWait);
  if(variant==0)key++;if(variant==1)other.pid++;if(variant==2)other.uid++;if(variant==3)other.gid++;if(variant==4)other.asid++;if(variant==5)key=0;if(variant==6)other.pid=0;
  MGBOrderResult r=MGBOrderBind(&s,&o,key,other,102);
  CHECK(r.action==MGBOrderTerminate && r.status==MGBWrongIdentity);CHECK(s.stage==MGBStopped);CHECK(!o.waiting && !o.trustedKey && !o.requestKey);
  CHECK(MGBOrderBind(&s,&o,0x123,peer,103).status==MGBWrongIdentity);CHECK(MGBOrderReceive(&s,&o,0x123,peer,true,103).status==MGBWrongIdentity);
 }
 for(unsigned variant=0;variant<7;variant++){
  MGBState s;MGBOrder o;setup(&s,&o);CHECK(MGBOrderBind(&s,&o,0x123,peer,101).action==MGBOrderBound);
  MGBPeer other=peer;uintptr_t key=0x123;bool token=true;
  if(variant==0)key++;if(variant==1)other.pid++;if(variant==2)other.uid++;if(variant==3)other.gid++;if(variant==4)other.asid++;if(variant==5)key=0;if(variant==6)token=false;
  CHECK(MGBOrderReceive(&s,&o,key,other,token,102).status==MGBWrongIdentity);CHECK(!o.requestSeen);
  CHECK(MGBOrderReceive(&s,&o,0x123,peer,true,103).action==MGBOrderIssue);
 }
}
static void duplicate_and_bad_input(void){
 MGBState s;MGBOrder o;setup(&s,&o);
 CHECK(MGBOrderReceive(&s,&o,0x123,peer,false,101).action==MGBOrderReject);CHECK(!o.requestSeen && !s.peerBound);
 CHECK(MGBOrderReceive(&s,&o,0,peer,true,101).action==MGBOrderReject);CHECK(!o.requestSeen);
 MGBPeer invalid={0};CHECK(MGBOrderReceive(&s,&o,0x123,invalid,true,101).action==MGBOrderReject);
 CHECK(MGBOrderReceive(&s,&o,0x123,peer,true,102).action==MGBOrderWait);
 for(unsigned i=0;i<64;i++){
  CHECK(MGBOrderReceive(&s,&o,(i&1)?0x123:0x456,peer,true,103+i).action==MGBOrderReject);
  CHECK(o.requestKey==0x123 && o.waiting && !s.peerBound && o.trustedKey==0);CHECK(s.deadline==180);
 }
 CHECK(MGBOrderBind(&s,&o,0x123,peer,170).action==MGBOrderIssue);CHECK(s.deadline==180);
}
static void timeout_cancel(void){
 for(unsigned first=0;first<3;first++)for(unsigned cancel=0;cancel<2;cancel++){
  MGBState s;MGBOrder o;setup(&s,&o);
  if(first==0)CHECK(MGBOrderReceive(&s,&o,0x123,peer,true,101).action==MGBOrderWait);
  if(first==1)CHECK(MGBOrderBind(&s,&o,0x123,peer,101).action==MGBOrderBound);
  if(cancel)CHECK(MGBOrderEnd(&s,&o,MGBCancelled).status==MGBCancelled);
  MGBStatus want=cancel?MGBCancelled:MGBExpired;
  CHECK(MGBOrderBind(&s,&o,0x123,peer,180).status==want);CHECK(!o.waiting);
  CHECK(MGBOrderReceive(&s,&o,0x123,peer,true,181).status==want);CHECK(s.stage==MGBStopped);
 }
 MGBState s;MGBOrder o;setup(&s,&o);CHECK(MGBOrderReceive(&s,&o,0x123,peer,true,179).action==MGBOrderWait);
 CHECK(MGBOrderBind(&s,&o,0x123,peer,180).status==MGBExpired);CHECK(s.deadline==180);
}
// All permutations of request, trusted bind, cancel, deadline. Model checks
// both required events precede any Issue, and terminal paths never reopen.
static void permutations(void){
 for(unsigned a=0;a<4;a++)for(unsigned b=0;b<4;b++)for(unsigned c=0;c<4;c++)for(unsigned d=0;d<4;d++){
  if(a==b || a==c || a==d || b==c || b==d || c==d)continue;
  for(unsigned mismatch=0;mismatch<2;mismatch++){
   MGBState s;MGBOrder o;setup(&s,&o);unsigned events[]={a,b,c,d},issues=0;bool requested=false,bound=false,ended=false;
   for(unsigned i=0;i<4;i++){
    MGBOrderResult r;uint64_t now=110+i;
    switch(events[i]){
     case 0:requested=true;r=MGBOrderReceive(&s,&o,0x123,peer,true,now);break;
     case 1:bound=true;r=MGBOrderBind(&s,&o,mismatch?0x456:0x123,peer,now);break;
     case 2:r=MGBOrderEnd(&s,&o,MGBCancelled);ended=true;break;
     default:r=MGBOrderBind(&s,&o,0x123,peer,180);ended=true;break;
    }
    if(r.action==MGBOrderIssue){issues++;CHECK(requested && bound && !ended && !mismatch);}
    CHECK(issues<=1);
    if(ended)CHECK(s.stage==MGBStopped);
   }
   CHECK(!o.waiting);CHECK(MGBOrderReceive(&s,&o,0x123,peer,true,120).action==MGBOrderTerminate);
  }
 }
}
int main(void){orders();identities();duplicate_and_bad_input();timeout_cancel();permutations();printf("PASS production binding-order checks=%u\n",checks);}
