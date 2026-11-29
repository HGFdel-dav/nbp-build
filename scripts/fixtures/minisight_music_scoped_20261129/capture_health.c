#include "MiniSightRhythmCaptureHealth.h"
#include <assert.h>
#include <stdio.h>
int main(void){
 uint8_t p[MS_CAPTURE_HEALTH_BYTES]={0},copy[MS_CAPTURE_HEALTH_BYTES];
 memcpy(p,"MSH2",4);MSRWrite16(p+4,5);MSRWrite16(p+6,MS_CAPTURE_HEALTH_BYTES-MS_RHYTHM_HEADER);
 MSRWrite64(p+8,17);MSRWrite64(p+16,29);MSRWrite64(p+24,31);
 MSRWrite32(p+32,1);MSRWrite32(p+36,2);MSRWrite32(p+40,3);
 for(unsigned i=0;i<MS_CAPTURE_HEALTH_COUNTS;i++)MSRWrite32(p+44+4*i,100+i);
 MSRhythmCaptureHealth h={0};
 assert(MSCaptureHealthDecode(p,sizeof(p),17,29,30,&h));
 assert(h.sequence==31&&h.flags==3&&h.clients==2);
 for(unsigned i=0;i<MS_CAPTURE_HEALTH_COUNTS;i++)assert(h.counts[i]==100+i);
 for(size_t n=0;n<sizeof(p);n++)assert(!MSCaptureHealthDecode(p,n,17,29,30,&h));
 for(unsigned byte=0;byte<MS_RHYTHM_HEADER;byte++){
  memcpy(copy,p,sizeof(p));copy[byte]^=1;
  if(byte>=24)continue; // Sequence may increase legitimately.
  assert(!MSCaptureHealthDecode(copy,sizeof(p),17,29,30,&h));
 }
 assert(!MSCaptureHealthDecode(p,sizeof(p),0,29,30,&h));
 assert(!MSCaptureHealthDecode(p,sizeof(p),17,0,30,&h));
 assert(!MSCaptureHealthDecode(p,sizeof(p),17,29,31,&h));
 assert(!MSCaptureHealthDecode(p,sizeof(p),17,29,32,&h));
 MSRWrite32(p+32,2);assert(!MSCaptureHealthDecode(p,sizeof(p),17,29,30,&h));MSRWrite32(p+32,1);
 MSRWrite32(p+36,32);assert(MSCaptureHealthDecode(p,sizeof(p),17,29,30,&h));
 MSRWrite32(p+36,33);assert(!MSCaptureHealthDecode(p,sizeof(p),17,29,30,&h));MSRWrite32(p+36,1);
 MSRWrite32(p+40,8);assert(!MSCaptureHealthDecode(p,sizeof(p),17,29,30,&h));
 uint8_t request[32]={0};assert(MSCaptureHealthRequest(request,sizeof(request),17,29,7)==32);
 assert(MSRRead16(request+4)==4&&MSRRead16(request+6)==0&&MSRRead64(request+24)==7);
 assert(!MSCaptureHealthRequest(request,31,17,29,7));
 assert(!MSCaptureHealthRequest(request,32,17,0,7));
 assert(!MSCaptureHealthRequest(request,32,17,29,0));
 puts("HEALTH_WIRE_PASS: fixed lengths, enums, identity, replay, saturation payload, optional request; no audio generated");return 0;
}
