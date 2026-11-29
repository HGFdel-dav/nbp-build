#pragma once
#include <stdint.h>
#include <string.h>
// Work on the private, packed decode buffer only. Never alter imported bytes.
static inline int MSWardrobeTrim(uint8_t *rgba,int w,int h,int *ow,int *oh){
 if(!rgba||!ow||!oh||w<=0||h<=0||w>192||h>192)return 0;
 int l=w,r=-1,t=h,b=-1;
 for(int y=0;y<h;y++)for(int x=0;x<w;x++)if(rgba[(y*w+x)*4+3]){
 if(x<l)l=x;
 if(x>r)r=x;
 if(y<t)t=y;
 if(y>b)b=y;
 }
 if(r<l)return 0;
 int dw=r-l+1,dh=b-t+1;
 for(int y=0;y<dh;y++)memmove(rgba+y*dw*4,rgba+((y+t)*w+l)*4,(size_t)dw*4);
 *ow=dw;*oh=dh;return 1;
}
