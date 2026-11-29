#include "MSPetZip.h"
// Single read-only translation unit, no stdio, writer or zlib aliases.
#define MINIZ_NO_STDIO
#define MINIZ_NO_TIME
#define MINIZ_NO_ZLIB_APIS
#define MINIZ_NO_DEFLATE_APIS
#define MINIZ_NO_ARCHIVE_WRITING_APIS
#ifdef __clang__
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunused-function" // upstream helpers unused in reader-only mode
#endif
#include "MSPetMinizNamespace.h"
#include "vendor/miniz/miniz.c"
#include "vendor/miniz/miniz_tinfl.c"
#include "vendor/miniz/miniz_zip.c"

#ifdef __clang__
#pragma clang diagnostic pop
#endif

#define MiB (1024u*1024u)
static int suffix(const char *s,const char *tail) {
    size_t a=strlen(s), b=strlen(tail); return a>=b && !strcmp(s+a-b,tail);
}
static int safe_name(const char *s,int directory) {
    int n=0,depth=1;
    for (const char *p=s;;p++) {
        int c=*p;
        if (!c || c=='/') {
            if (!n || n>100 || (n==1 && p[-1]=='.') || (n==2 && !memcmp(p-2,"..",2))) return 0;
            if (!c || (directory && !p[1])) return 1;
            if (++depth>12) return 0;
            n=0;
        } else if ((c>='a' && c<='z') || (c>='A' && c<='Z') || (c>='0' && c<='9') || c=='_' || c=='-' || c=='.') n++;
        else return 0;
    }
}
// Reject large internal table allocations even before the central directory has been parsed.
static void *resize(void *ctx,void *ptr,size_t n,size_t s) {
    (void)ctx; if (!s || n>2*MiB/s) return NULL; return realloc(ptr,n*s);
}
static void *allocate(void *ctx,size_t n,size_t s) { return resize(ctx,NULL,n,s); }
static void release(void *ctx,void *ptr) { (void)ctx; free(ptr); }
int MSPetVisitZip(const void *bytes,size_t length,MSPetSink sink,void *ctx) {
    mz_zip_archive z={0}; z.m_pAlloc=allocate; z.m_pRealloc=resize; z.m_pFree=release;
    if (!bytes || !sink || length>24*MiB || !mz_zip_reader_init_mem(&z,bytes,length,0)) return 0;
    int ok=0; unsigned files=0; size_t total=0;
    if (!z.m_total_files || z.m_total_files>1200) goto done;
    for (unsigned i=0;i<z.m_total_files;i++) {
        mz_zip_archive_file_stat e;
        if (!mz_zip_reader_file_stat(&z,i,&e)) goto done;
        const char *p=e.m_filename; size_t n=strlen(p);
        if (!n || n>256 || n+1!=mz_zip_reader_get_filename(&z,i,NULL,0) || !safe_name(p,e.m_is_directory)) goto done;
        unsigned mode=e.m_external_attr>>16, type=mode&0170000;
        if ((type && type!=(e.m_is_directory?0040000:0100000)) || (e.m_external_attr&0x400) || e.m_is_encrypted || (e.m_bit_flag & ~0x80e) || (e.m_method!=0 && e.m_method!=8)) goto done;
        if (mz_zip_reader_locate_file(&z,p,NULL,0)!=(int)i || e.m_comp_size>4*MiB || e.m_uncomp_size>4*MiB || total+e.m_uncomp_size>32*MiB) goto done;
        total+=(size_t)e.m_uncomp_size;
        if (strncmp(p,"originals/",10) && strncmp(p,"live/",5) && strncmp(p,"__MACOSX/",9)) goto done;
        if (e.m_is_directory) { if (!suffix(p,"/") || e.m_uncomp_size) goto done; continue; }
        if (!strncmp(p,"__MACOSX/",9) || suffix(p,"/.DS_Store")) continue; // Never inflate metadata.
        int json=!strcmp(p,"originals/model.json") || !strcmp(p,"originals/figure.json") || !strcmp(p,"live/model.json");
        if ((!json && (strncmp(p,"originals/",10) || !suffix(p,".png"))) || (mode&0111) || ++files>512 || !e.m_uncomp_size || !e.m_comp_size || (json && e.m_uncomp_size>MiB) || (!e.m_method && e.m_comp_size!=e.m_uncomp_size)) goto done;
        if (!mz_zip_validate_file(&z,i,MZ_ZIP_FLAG_VALIDATE_HEADERS_ONLY)) goto done;
        size_t size=(size_t)e.m_uncomp_size; void *buf=malloc(size);
        if (!buf) goto done;
        int good=mz_zip_reader_extract_to_mem(&z,i,buf,size,0) && sink(ctx,p,buf,size);
        free(buf); if (!good) goto done;
    }
    ok=files>=4;
done:
    mz_zip_reader_end(&z); return ok;
}
