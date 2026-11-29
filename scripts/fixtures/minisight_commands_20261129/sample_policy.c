#include "MSPetSongSamplePolicy.h"
#include <assert.h>
#include <stdio.h>
int main(void){unsigned n=0;
 for(unsigned same=0;same<2;same++)for(unsigned live=0;live<2;live++)
  for(uint64_t now=98;now<=1602;now++) {
   bool expected=same&&live&&now>=100&&now<=1600;
   assert(MSPSSampleResponseCurrent(same,live,100,now)==expected);n++;
  }
 assert(!MSPSSampleRequestFresh(0,0));assert(!MSPSSampleRequestFresh(100,99));
 assert(MSPSSampleBundleAllowed("com.netease.cloudmusic"));assert(MSPSSampleBundleAllowed("com.tencent.QQMusic"));
 assert(!MSPSSampleBundleAllowed("com.tencent.QQMusic.evil"));assert(!MSPSSampleBundleAllowed(""));assert(!MSPSSampleBundleAllowed(NULL));
 printf("PASS %u real passive-sample age/nonce/generation combinations and 7 bundle/clock cases; no IPC or device\n",n);return 0;}
