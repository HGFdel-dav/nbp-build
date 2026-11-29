#include "MSPQQCandidateCore.h"
#include "offline_vectors.h"
#include "MSPetSongCore.h"
#include <assert.h>
#include <math.h>
#include <stdlib.h>

static unsigned checks;
#define CHECK(x) do { assert(x); ++checks; } while (0)
static void valid(MSPQQIdentityKind kind, const char *id, const char *expected) {
    char b[2048];
    CHECK(MSPQQBuildSongURL(kind,id,0,b,sizeof b));
    CHECK(!strcmp(b,expected));
    CHECK(strstr(b,"qqmusic://qq.com/media/playSonglist?p=")==b);
    CHECK(strstr(b,"%22type%22%3A%220%22")!=NULL);
    CHECK(strstr(b,"&source=https%3A%2F%2Fi2.y.qq.com")!=NULL);
    CHECK(strstr(b,"cmd=")==NULL && strstr(b,"command=")==NULL);
    size_t n=strlen(expected);
    char exact[2048];
    CHECK(MSPQQBuildSongURL(kind,id,0,exact,n+1));
    CHECK(!strcmp(exact,expected));
    char canary[2050]; memset(canary,'Q',sizeof canary);
    CHECK(!MSPQQBuildSongURL(kind,id,0,canary+1,n));
    CHECK(canary[0]=='Q' && canary[n+1]=='Q' && canary[1]==0);
    for (size_t cap=1;cap<=n;++cap) {
        memset(canary,'Q',sizeof canary);
        CHECK(!MSPQQBuildSongURL(kind,id,0,canary+1,cap));
        CHECK(canary[0]=='Q' && canary[cap+1]=='Q' && canary[1]==0);
    }
}
static void rejected(MSPQQIdentityKind kind, const char *id, unsigned type) {
    char b[2048]="sentinel";
    CHECK(!MSPQQBuildSongURL(kind,id,type,b,sizeof b));
    CHECK(b[0]==0);
}
int main(void) {
    valid(MSPQQSongMID,"0039MnYb0qxYhV",EXPECT_MID);
    valid(MSPQQSongID,"97773",EXPECT_ID);
    valid(MSPQQSongMID,"004Fs2FP1EvZYc",EXPECT_LIVE);
    const char *badids[]={NULL,"","0","097773","-1","1.0","1e5","true","97773?x=1","97773&songmid=x","97773#x","12345678901234567","0039MnYb0qxYhV","９７７７３"};
    for(size_t i=0;i<sizeof badids/sizeof *badids;++i) rejected(MSPQQSongID,badids[i],0);
    const char *badmids[]={NULL,"","97773","12345678901234","0039MnYb0qxYh","0039MnYb0qxYhVV","0039MnYb0qxYh/","0039MnYb0qxYh&","0039MnYb0qxYh%","0039MnYb0qxYh\n","qqmusic://foo"};
    for(size_t i=0;i<sizeof badmids/sizeof *badmids;++i) rejected(MSPQQSongMID,badmids[i],0);
    rejected((MSPQQIdentityKind)0,"97773",0);
    rejected((MSPQQIdentityKind)3,"97773",0);
    rejected(MSPQQSongID,"97773",1);
    rejected(MSPQQSongMID,"0039MnYb0qxYhV",113);
    CHECK(!MSPQQBuildSongURL(MSPQQSongID,"97773",0,NULL,1));
    char b[8]="keep";
    CHECK(!MSPQQBuildSongURL(MSPQQSongID,"97773",0,b,0));
    CHECK(!strcmp(b,"keep"));
    CHECK(MSPQQDecimalID("97773")==MSPSDecimalID("97773"));
    /* QQ ID must not gain verified status through Netease's receipt namespace.
     * Complete fresh evidence can at most match metadata (grade 1). */
    MSPSWanted w={"unverified.qq.bundle","晴天","周杰伦","叶惠美","0039MnYb0qxYhV",269,1000};
    MSPSEvidence e={"unverified.qq.bundle","晴天","周杰伦","叶惠美","0039MnYb0qxYhV","qqmusic.songmid",269,3,1,1001,110,120,1,1};
    CHECK(MSPSEvidenceGrade(&w,&e,100,125,1001.5)==1);
    e.catalog_namespace="netease"; e.catalog_id="97773";
    CHECK(MSPSEvidenceGrade(&w,&e,100,125,1001.5)==0);
    printf("PASS: %u host C assertions; exact official-shape URL vectors, namespace/injection/buffer/type guards, no dispatch\n",checks);
    return 0;
}
