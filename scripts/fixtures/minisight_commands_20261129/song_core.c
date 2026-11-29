#include "MSPetSongCore.h"
#include <assert.h>
#define CHECK(x) do{assert(x);++n;}while(0)
int main(void){unsigned n=0;char url[80];
 CHECK(MSPSNeteaseURL("347230",url,sizeof(url)));CHECK(!strcmp(url,"orpheus://song/347230"));
 const char *bad[]={"","0","01","-1","1?auto=1","1/2","1e3","12.0","12345678901234567"};
 for(unsigned i=0;i<sizeof(bad)/sizeof(*bad);i++)CHECK(!MSPSNeteaseURL(bad[i],url,sizeof(url)));
 CHECK(!MSPSNeteaseURL("123",url,5));
 MSPSMachine m={0};MSPSBegin(&m,100);uint64_t g=m.generation;
 CHECK(MSPSActive(&m));CHECK(!MSPSResolved(&m,g+1,200,1));
 CHECK(MSPSResolved(&m,g,200,2));CHECK(!MSPSChoose(&m,g,300,0));CHECK(!MSPSChoose(&m,g,300,3));
 CHECK(MSPSChoose(&m,g,300,1));CHECK(!MSPSChoose(&m,g,301,1));
 CHECK(MSPSAccepted(&m,g,310,1));CHECK(m.state==MSPSWaiting);CHECK(!MSPSAccepted(&m,g,311,1));
 MSPSWanted w={"com.netease.cloudmusic","song","artist","album","123",200,1000};
 MSPSEvidence e={.bundle=w.bundle,.title=w.title,.artist=w.artist,.album=w.album,
 .duration=200,.elapsed=20,.rate=1,.wall_stamp=1000.3,.read_started=400,.sampled=450,.playing=1,.source_coherent=1};
 CHECK(MSPSEvidenceGrade(&w,&e,300,500,1000.5)==1);
 CHECK(!MSPSObserve(&m,g,500,1000.5,&w,&e));
 e.sampled=950;e.read_started=900;e.elapsed=20.5;e.wall_stamp=1000.8;
 CHECK(MSPSObserve(&m,g,1000,1001,&w,&e)==1);CHECK(m.state==MSPSObserved);CHECK(m.state!=MSPSVerified);
 CHECK(!MSPSObserve(&m,g,1001,1001,&w,&e));
 MSPSEvidence good=e;
 #define REJECT(field,value) do{e=good;e.field=value;CHECK(!MSPSEvidenceGrade(&w,&e,300,1000,1001));}while(0)
 REJECT(bundle,"wrong");REJECT(title,"other");REJECT(artist,"");REJECT(album,NULL);
 REJECT(duration,201.01);REJECT(duration,NAN);REJECT(elapsed,-1);REJECT(elapsed,201);
 REJECT(rate,0);REJECT(rate,4.01);REJECT(wall_stamp,999);REJECT(wall_stamp,1002);
 REJECT(read_started,299);REJECT(sampled,1001);REJECT(playing,0);
 e=good;e.source_coherent=0;CHECK(MSPSEvidenceGrade(&w,&e,300,1000,1001)==3);
 e.catalog_namespace="netease";e.catalog_id="123";CHECK(MSPSEvidenceGrade(&w,&e,300,1000,1001)==3);
 e=good;e.catalog_namespace="netease";e.catalog_id="wrong";CHECK(!MSPSEvidenceGrade(&w,&e,300,1000,1001));
 e.catalog_id="123";CHECK(MSPSEvidenceGrade(&w,&e,300,1000,1001)==2);
 e.catalog_namespace="opaque";CHECK(MSPSEvidenceGrade(&w,&e,300,1000,1001)==1);
 MSPSBegin(&m,100);g=m.generation;CHECK(MSPSResolved(&m,g,101,1));CHECK(MSPSChoose(&m,g,300,1));CHECK(MSPSAccepted(&m,g,310,1));
 e=good;e.source_coherent=0;e.read_started=400;e.sampled=450;e.elapsed=20;e.wall_stamp=1000.3;
 CHECK(!MSPSObserve(&m,g,500,1000.5,&w,&e));
 e.read_started=900;e.sampled=950;e.elapsed=20.5;e.wall_stamp=1000.8;
 CHECK(MSPSObserve(&m,g,1000,1001,&w,&e)==3);CHECK(m.state==MSPSGlobalObserved);CHECK(m.state!=MSPSObserved&&m.state!=MSPSVerified);
 MSPSBegin(&m,0);g=m.generation;CHECK(MSPSResolved(&m,g,10,1));
 CHECK(MSPSCurrent(&m,g,60009));CHECK(!MSPSChoose(&m,g,60010,1));
 CHECK(!MSPSActive(&m));CHECK(MSPSTimeoutNeedsFinish(&m,0));CHECK(!MSPSTimeoutNeedsFinish(&m,1));
 MSPSBegin(&m,2000);CHECK(m.generation!=g);g=m.generation;MSPSCancel(&m);CHECK(m.state==MSPSCancelled);
 CHECK(!MSPSResolved(&m,g,2100,1));CHECK(!MSPSChoose(&m,g,2100,1));
 MSPSBegin(&m,3000);g=m.generation;CHECK(MSPSTick(&m,13000));CHECK(m.state==MSPSTimedOut);
 CHECK(!MSPSResolved(&m,g,13001,1));
 MSPSBegin(&m,14000);g=m.generation;CHECK(!MSPSResolved(&m,g,14100,6));CHECK(m.state==MSPSFailed);
 MSPSBegin(&m,15000);g=m.generation;CHECK(MSPSResolved(&m,g,15001,1));CHECK(MSPSChoose(&m,g,15002,1));
 CHECK(MSPSAccepted(&m,g,15003,0));CHECK(m.state==MSPSFailed);
 CHECK(MSPSReportedPosition(10,1,1000,1005,200)==15);
 CHECK(MSPSReportedPosition(10,2,1000,1005,200)==20);
 CHECK(isnan(MSPSReportedPosition(10,1,1000,999,200)));
 CHECK(isnan(MSPSReportedPosition(NAN,1,1000,1005,200)));
 CHECK(isnan(MSPSReportedPosition(10,0,1000,1005,200)));
 CHECK(isnan(MSPSReportedPosition(10,1,0,1005,200)));
 CHECK(isnan(MSPSReportedPosition(199,2,1000,1005,200)));
 CHECK(isnan(MSPSReportedPosition(0,1,1000,1300,200)));
 CHECK(MSPSDeadline(UINT64_MAX-1,10)==UINT64_MAX);
 printf("PASS %u actual song state/url/receipt/cancel assertions; NOT playback on device\n",n);return 0;
}
