#pragma once
#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <stdio.h>
#include <math.h>

/* Portable production policy. All times are monotonic milliseconds, except
 * wall_stamp/request_wall (Unix seconds). No title-only success path. */
typedef enum { MSPSIdle, MSPSResolving, MSPSChoosing, MSPSDispatching,
 MSPSWaiting, MSPSObserved, MSPSVerified, MSPSGlobalObserved, MSPSFailed, MSPSCancelled, MSPSTimedOut } MSPSState;
typedef struct {
 MSPSState state; uint64_t generation, deadline, dispatched;
 uint64_t previous_sample; double previous_elapsed, previous_stamp;
 unsigned candidates; int url_accepted, previous_grade;
} MSPSMachine;
static inline int MSPSActive(const MSPSMachine *m) {
 return m && m->state >= MSPSResolving && m->state <= MSPSWaiting;
}
static inline uint64_t MSPSDeadline(uint64_t now, uint64_t span) {
 return UINT64_MAX-now < span ? UINT64_MAX : now+span;
}
static inline int MSPSTimeoutNeedsFinish(const MSPSMachine *m,int finalized) {
 return m && m->state==MSPSTimedOut && !finalized;
}
static inline void MSPSBegin(MSPSMachine *m, uint64_t now) {
 uint64_t g = m->generation + 1; memset(m,0,sizeof(*m));
 m->generation = g ? g : 1; m->state=MSPSResolving; m->deadline=MSPSDeadline(now,10000);
}
static inline int MSPSTick(MSPSMachine *m, uint64_t now) {
 if (MSPSActive(m) && now >= m->deadline) { m->state=MSPSTimedOut; return 1; } return 0;
}
static inline int MSPSCurrent(MSPSMachine *m, uint64_t g, uint64_t now) {
 if(m->generation != g)return 0;
 MSPSTick(m,now); return MSPSActive(m);
}
static inline void MSPSCancel(MSPSMachine *m) { if(MSPSActive(m)) m->state=MSPSCancelled; }
static inline int MSPSResolved(MSPSMachine *m,uint64_t g,uint64_t now,unsigned count) {
 if(!MSPSCurrent(m,g,now)||m->state!=MSPSResolving) return 0;
 if(!count || count>5) {m->state=MSPSFailed;return 0;}
 m->candidates=count; m->state=MSPSChoosing; m->deadline=MSPSDeadline(now,60000);return 1;
}
static inline int MSPSChoose(MSPSMachine *m,uint64_t g,uint64_t now,unsigned index) {
 if(!MSPSCurrent(m,g,now)||m->state!=MSPSChoosing||!index||index>m->candidates)return 0;
 m->state=MSPSDispatching;m->dispatched=now;m->deadline=MSPSDeadline(now,4000);return 1;
}
static inline int MSPSAccepted(MSPSMachine *m,uint64_t g,uint64_t now,int accepted) {
 if(!MSPSCurrent(m,g,now)||m->state!=MSPSDispatching)return 0;
 m->url_accepted=!!accepted;m->state=accepted?MSPSWaiting:MSPSFailed;
 if(accepted)m->deadline=MSPSDeadline(now,15000);
 return 1;
}
/* Official mobile site's song resource builder; never use a user URL or
 * Windows base64 command. No unsubstantiated autoplay/switch parameters. */
static inline int MSPSDecimalID(const char *id) {
 if(!id||!*id||*id=='0')return 0;
 size_t n=strlen(id);if(n>16)return 0;
 for(size_t i=0;i<n;i++) { if(id[i]<'0'||id[i]>'9')return 0; }
 return 1;
}
static inline int MSPSNeteaseURL(const char *id,char *out,size_t capacity) {
 if(!MSPSDecimalID(id)||!out||!capacity)return 0;
 int n=snprintf(out,capacity,"orpheus://song/%s",id);
 if(n<0||(size_t)n>=capacity){out[0]=0;return 0;}return 1;
}
/* MediaRemote elapsed is anchored at its timestamp, which may stay unchanged
 * during normal playback. Normalize ONCE inside a fresh coherent MR callback,
 * never on a UI timer. This is reported playback, not decoded-audio proof. */
static inline double MSPSReportedPosition(double elapsed,double rate,double anchor,
 double sampledWall,double duration) {
 if(!isfinite(elapsed)||!isfinite(rate)||!isfinite(anchor)||!isfinite(sampledWall)||
 !isfinite(duration)||elapsed<0||rate<=0||rate>4||duration<=0||duration>7200||
 anchor<=0||sampledWall<anchor||sampledWall-anchor>duration+3)return NAN;
 double p=elapsed+(sampledWall-anchor)*rate;
 return isfinite(p)&&p<=duration+.1?p:NAN;
}
typedef struct {
 const char *bundle,*title,*artist,*album,*catalog_id,*catalog_namespace;
 double duration,elapsed,rate,wall_stamp;
 uint64_t read_started,sampled; int playing,source_coherent;
} MSPSEvidence;
typedef struct { const char *bundle,*title,*artist,*album,*catalog_id; double duration,request_wall; } MSPSWanted;
static inline int MSPSEqual(const char *a,const char *b) {return a&&*a&&b&&!strcmp(a,b);}
/* 0 rejected, 1 bound metadata (NOT catalog identity), 2 bound namespaced ID,
 * 3 GLOBAL metadata only: source attribution is unavailable and cannot verify.
 * MR's opaque UniqueIdentifier is deliberately NEVER mapped to catalog_id. */
static inline int MSPSEvidenceGrade(const MSPSWanted *w,const MSPSEvidence *e,
 uint64_t dispatched,uint64_t now,double wall_now) {
 if(!w||!e||!dispatched||!e->playing||
 e->read_started<dispatched||e->sampled<e->read_started||now<e->sampled||
 now-e->read_started>2000||!isfinite(wall_now)||!isfinite(w->request_wall)||
 !isfinite(e->wall_stamp)||e->wall_stamp<w->request_wall||e->wall_stamp>wall_now||
 wall_now-e->wall_stamp>2.0||
 !MSPSEqual(w->title,e->title)||!MSPSEqual(w->artist,e->artist)||
 !MSPSEqual(w->album,e->album)||!isfinite(w->duration)||w->duration<=0||
 !isfinite(e->duration)||fabs(w->duration-e->duration)>1.0||
 !isfinite(e->elapsed)||e->elapsed<0||e->elapsed>e->duration||
 !isfinite(e->rate)||e->rate<=0||e->rate>4)return 0;
 if(!e->source_coherent)return 3;
 if(!MSPSEqual(w->bundle,e->bundle))return 0;
 if(MSPSEqual(e->catalog_namespace,"netease"))return MSPSEqual(w->catalog_id,e->catalog_id)?2:0;
 return 1;
}
static inline int MSPSObserve(MSPSMachine *m,uint64_t g,uint64_t now,double wall_now,
 const MSPSWanted *w,const MSPSEvidence *e) {
 if(!MSPSCurrent(m,g,now)||m->state!=MSPSWaiting||!m->url_accepted)return 0;
 int grade=MSPSEvidenceGrade(w,e,m->dispatched,now,wall_now);
 if(!grade){m->previous_sample=0;return 0;}
 if(m->previous_sample && e->sampled>m->previous_sample &&
 e->sampled-m->previous_sample>=250 && e->sampled-m->previous_sample<=2500 &&
 e->wall_stamp>m->previous_stamp && e->elapsed-m->previous_elapsed>=0.15 &&
 e->elapsed-m->previous_elapsed<=4.0*(e->sampled-m->previous_sample)/1000.0+0.5) {
  int outcome=(grade==3||m->previous_grade==3)?3:(grade==2&&m->previous_grade==2?2:1);
  m->state=outcome==3?MSPSGlobalObserved:(outcome==2?MSPSVerified:MSPSObserved);return outcome;
 }
 m->previous_sample=e->sampled;m->previous_elapsed=e->elapsed;m->previous_stamp=e->wall_stamp;m->previous_grade=grade;
 return 0;
}
