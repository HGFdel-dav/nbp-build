#include "MGBTransportCore.h"
#include <assert.h>
#include <stdio.h>
static unsigned count;
#define CHECK(x) do {count++;assert(x);}while(0)
static const MGBPeer peer={90,501,501,7};
static void init(MGBTransportState *s,MGBTransportRole role){CHECK(MGBTransportInitUntil(s,role,peer,100,180));}
static MGBStatus action(MGBTransportState *s,unsigned op,MGBPeer p,bool proof,uint64_t now){
 switch(op){case 0:return MGBTransportBeginInstall(s,p,now);case 1:return MGBTransportInstalledResult(s,proof,p,now);case 2:return MGBTransportConfirm(s,p,proof,now);default:return MGBTransportMayUse(s,p,now);}
}
static void transitions(void){
 for(unsigned role=0;role<2;role++)for(unsigned phase=0;phase<5;phase++)for(unsigned op=0;op<4;op++)for(unsigned proof=0;proof<2;proof++){
  MGBTransportState s;init(&s,(MGBTransportRole)role);s.phase=(MGBTransportPhase)phase;if(phase==MGBTransportClosed)s.terminal=MGBCancelled;
  MGBStatus r=action(&s,op,peer,proof,120);
  if(phase==MGBTransportClosed){CHECK(r==MGBCancelled);CHECK(s.phase==MGBTransportClosed);continue;}
  if(op==0){CHECK(r==((role==MGBTransportChild && phase==MGBTransportHeld)?MGBOK:MGBWrongStage));CHECK(s.phase==((r==MGBOK)?MGBTransportInstalling:phase));}
  if(op==1){
   if(role!=MGBTransportChild || phase!=MGBTransportInstalling){CHECK(r==MGBWrongStage);CHECK(s.phase==phase);}
   else {CHECK(r==(proof?MGBOK:MGBTransportError));CHECK(s.phase==(proof?MGBTransportInstalled:MGBTransportClosed));}
  }
  if(op==2){
   if(!proof){CHECK(r==MGBWrongIdentity);CHECK(s.phase==MGBTransportClosed);}
   else {bool valid=phase==(role==MGBTransportHost?MGBTransportHeld:MGBTransportInstalled);CHECK(r==(valid?MGBOK:MGBWrongStage));CHECK(s.phase==(valid?MGBTransportUsable:phase));}
  }
  if(op==3){CHECK(r==(phase==MGBTransportUsable?MGBOK:MGBWrongStage));CHECK(s.phase==phase);}
  CHECK(s.deadline==180);
 }
}
static void deadlines(void){
 MGBTransportState s;CHECK(!MGBTransportInitUntil(&s,MGBTransportChild,peer,180,180));CHECK(!MGBTransportInitUntil(&s,MGBTransportChild,peer,181,180));
 CHECK(!MGBTransportInitUntil(NULL,MGBTransportChild,peer,100,180));
 CHECK(!MGBTransportInitUntil(&s,(MGBTransportRole)2,peer,100,180));
 // Delayed prepare/adoption inherits the original absolute deadline.
 CHECK(MGBTransportInitUntil(&s,MGBTransportChild,peer,179,180));CHECK(s.deadline==180);
 CHECK(MGBTransportBeginInstall(&s,peer,180)==MGBExpired);CHECK(s.phase==MGBTransportClosed);
 for(unsigned role=0;role<2;role++)for(unsigned phase=0;phase<4;phase++)for(unsigned op=0;op<4;op++){
  init(&s,(MGBTransportRole)role);s.phase=(MGBTransportPhase)phase;
  MGBStatus r=action(&s,op,peer,true,180);
  if(phase!=MGBTransportUsable){CHECK(r==MGBExpired);CHECK(s.phase==MGBTransportClosed);}
  else {CHECK(r==((op==3)?MGBOK:MGBWrongStage));CHECK(s.phase==MGBTransportUsable);}
  CHECK(s.deadline==180);
 }
}
static void identity(void){
 for(unsigned phase=0;phase<4;phase++)for(unsigned field=0;field<5;field++)for(unsigned op=0;op<4;op++){
  MGBTransportState s;init(&s,MGBTransportChild);s.phase=(MGBTransportPhase)phase;MGBPeer bad=peer;
  if(field==0)bad.pid++;if(field==1)bad.uid++;if(field==2)bad.gid++;if(field==3)bad.asid++;if(field==4)bad.pid=0;
  CHECK(action(&s,op,bad,true,120)==MGBWrongIdentity);CHECK(s.phase==MGBTransportClosed);
  CHECK(action(&s,op,peer,true,121)==MGBWrongIdentity);
 }
}
static void lateAndStop(void){
 for(unsigned stage=0;stage<4;stage++)for(unsigned reason=1;reason<=6;reason++){
  MGBTransportState s;init(&s,MGBTransportChild);s.phase=(MGBTransportPhase)stage;
  CHECK(MGBTransportStop(&s,(MGBStatus)reason)==reason);
  for(unsigned op=0;op<4;op++){CHECK(action(&s,op,peer,true,120)==reason);CHECK(s.phase==MGBTransportClosed);}
  CHECK(MGBTransportStop(&s,MGBCancelled)==reason);
 }
 MGBTransportState host,child;init(&host,MGBTransportHost);init(&child,MGBTransportChild);
 CHECK(MGBTransportMayUse(&host,peer,101)==MGBWrongStage);CHECK(MGBTransportMayUse(&child,peer,101)==MGBWrongStage);
 CHECK(MGBTransportConfirm(&child,peer,true,102)==MGBWrongStage);
 CHECK(MGBTransportBeginInstall(&child,peer,103)==MGBOK);CHECK(MGBTransportInstalledResult(&child,true,peer,104)==MGBOK);
 CHECK(MGBTransportMayUse(&child,peer,105)==MGBWrongStage);
 CHECK(MGBTransportConfirm(&host,peer,true,106)==MGBOK);CHECK(MGBTransportMayUse(&host,peer,107)==MGBOK);
 CHECK(MGBTransportConfirm(&child,peer,true,108)==MGBOK);CHECK(MGBTransportMayUse(&child,peer,200)==MGBOK);
 CHECK(MGBTransportInstalledResult(&child,true,peer,201)==MGBWrongStage);
 CHECK(MGBTransportStop(&child,MGBOK)==MGBCancelled);CHECK(MGBTransportMayUse(&child,peer,202)==MGBCancelled);
}
int main(void){transitions();deadlines();identity();lateAndStop();printf("PASS production transport checks=%u\n",count);return 0;}
