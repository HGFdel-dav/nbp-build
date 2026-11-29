#include "MSPetVoiceCommandPolicy.h"
#include <assert.h>
#include <stdio.h>
int main(void) {
 unsigned cases=0,allowed=0;
 for(unsigned mask=0;mask<128;mask++) {
  bool finished=mask&1,final=mask&2,failed=mask&4,empty=mask&8,command=mask&16,visible=mask&32,busy=mask&64;
  bool result=MSPetVoiceCommandMayDispatch(finished,final,failed,empty,command,visible,busy);
  bool expected=mask==(1+2+8+16+32);
  assert(result==expected);allowed+=result;++cases;
 }
 assert(allowed==1);
 printf("PASS %u real voice command gate combinations; ordinary/partial/cancelled speech never dispatches\n",cases);
}
