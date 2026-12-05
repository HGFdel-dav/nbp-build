/* Test-only, fixed-label diagnostics. No ObjC objects, new pools or production hooks. */
#ifndef MGB_NATIVE_TEST_TRACE_H
#define MGB_NATIVE_TEST_TRACE_H
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#ifndef MGB_NATIVE_PROGRAM
#error Define the fixed native fixture name before including this header
#endif
static inline void MGBNativeMark(const char *kind,const char *name) {
 fprintf(stderr,"MGB_NATIVE_%s %s %s\n",kind,MGB_NATIVE_PROGRAM,name);fflush(stderr);
}
static inline void MGBNativeBegin(void) {
 fprintf(stderr,"MGB_NATIVE_PROGRAM_BEGIN %s %ld\n",MGB_NATIVE_PROGRAM,(long)getpid());fflush(stderr);
}
static inline int MGBNativePass(const char *message) {
 int r=fprintf(stderr,"%s\n",message);fflush(stderr);return r;
}
static inline void MGBNativeRequire(int valid,const char *label) {
 if(!valid){MGBNativeMark("FIXTURE_FAILURE",label);abort();}
}
#define MGB_NATIVE_CASE(label,call) do { \
 MGBNativeMark("CASE_BEGIN",label); call; MGBNativeMark("CASE_END",label); \
} while(0)
static inline void MGBNativeEnd(void) {
 MGBNativeMark("POOL_END","outer");MGBNativeMark("PROGRAM_END","normal");
}
#endif
