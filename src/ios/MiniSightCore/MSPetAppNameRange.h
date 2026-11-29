#pragma once
#include <string.h>
#include <stddef.h>
/* UTF-8, exact imperative only. Returns a byte range; no dispatch here. */
static inline size_t MSPetAppNameRange(const char *s, size_t *offset) {
 if (!s || !offset || strlen(s)>512) return 0;
 const char *p=s; while (*p==' ') ++p;
 const char *pre[]={"请帮我打开","麻烦帮我打开","帮我打开","请打开","打开"};
 size_t i=0; for (;i<sizeof(pre)/sizeof(*pre);++i) if (!strncmp(p,pre[i],strlen(pre[i]))) { p+=strlen(pre[i]); break; }
 if (i==sizeof(pre)/sizeof(*pre)) return 0;
 while (*p==' ') ++p;
 if (!strncmp(p,"应用",strlen("应用")) && strncmp(p,"应用商店",strlen("应用商店"))) p+=strlen("应用");
 else if (!strncmp(p,"App ",4)||!strncmp(p,"APP ",4)) p+=4;
 while (*p==' ') ++p;
 size_t n=strlen(p); while(n && p[n-1]==' ') --n;
 if(n>=3 && !memcmp(p+n-3,"。",3)) n-=3;
 while(n && p[n-1]==' ') --n;
 if(!n || n>128) return 0;
 const char *bad[]={"？","?","，",",","；",";","：",":","/","\\","\n","\r","《","》","并播放","然后","再播放","并且","链接","文件夹","网址","怎么","吗","的意思"};
 for(i=0;i<sizeof(bad)/sizeof(*bad);++i) if(strstr(p,bad[i])) return 0;
 *offset=(size_t)(p-s); return n;
}
