#pragma once
#include <stdint.h>
#include <stdbool.h>
#include <string.h>
/* Passive source sampling only. This bridge has NO launch/play/action opcode. */
static inline bool MSPSSampleRequestFresh(uint64_t issued,uint64_t now) {
 return issued>0 && now>=issued && now-issued<=1500;
}
static inline bool MSPSSampleBundleAllowed(const char *bundle) {
 return bundle && (!strcmp(bundle,"com.netease.cloudmusic") || !strcmp(bundle,"com.tencent.QQMusic"));
}
static inline bool MSPSSampleResponseCurrent(bool matched,bool generationLive,uint64_t issued,uint64_t now) {
 return matched && generationLive && MSPSSampleRequestFresh(issued,now);
}
