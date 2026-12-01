#include <assert.h>
#include "MiniSightBlipPolicy.h"
typedef struct {MSBlipSession s; int other, fail, change, n, cfg, created, prepared, played;} F;
static bool other(void*p){return ((F*)p)->other;}
static MSBlipSession state(void*p){return ((F*)p)->s;}
static bool cfg(void*p){F*f=p;f->cfg++;if(f->fail==1)return false;f->s=MSBlipAmbient;return true;}
static bool create(void*p){F*f=p;f->created++;if(f->change==1)f->other=1;if(f->change==3)f->s=MSBlipUnsafe;return f->fail!=2;}
static bool prepare(void*p){F*f=p;f->prepared++;if(f->change==2)f->other=1;if(f->change==4)f->s=MSBlipUnsafe;return f->fail!=3;}
static bool play(void*p){F*f=p;f->played++;return f->fail!=4;}
static MSBlipResult run(F*f){MSBlipOperations o={f,other,state,cfg,create,prepare,play};return MSBlipRun(&o);}
int main(void){
 assert(MSBlipRun(NULL)==MSBlipUnsafeSession);
 for(int k=0;k<1000;k++){
 F a={.s=MSBlipIdleSolo,.other=1};assert(run(&a)==MSBlipOtherAudio);assert(!a.cfg&&!a.created&&!a.played);
 F b={.s=MSBlipUnsafe};assert(run(&b)==MSBlipUnsafeSession);assert(!b.cfg&&!b.created);
 F c={.s=MSBlipIdleSolo};assert(run(&c)==MSBlipPlayed);assert(c.cfg==1&&c.played==1);
 for(int j=1;j<=4;j++){F f={.s=MSBlipIdleSolo,.fail=j};assert(run(&f)==(MSBlipResult)(MSBlipConfigureFailed+j-1));}
 for(int j=1;j<=4;j++){F f={.s=MSBlipAmbient,.change=j};assert(run(&f)==(j<3?MSBlipOtherAudio:MSBlipUnsafeSession));assert(f.played==0);}
 }
 return 0;
}
