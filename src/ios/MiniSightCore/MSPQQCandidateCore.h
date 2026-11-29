#ifndef MSP_QQ_CANDIDATE_CORE_H
#define MSP_QQ_CANDIDATE_CORE_H
#include <stddef.h>
#include <stdio.h>
#include <string.h>

/* Audited official URL format adapted into the local song-request candidate.
 * No URL dispatch, networking or playback assertions in this pure builder.
 * Evidence: official-playsong.bundle.js functions N, wr, Er, kr; see SOURCE.md.
 * Supports only observed normal-track type 0; no free-listen/download branches.
 * ID and MID are distinct namespaces. A media_mid must never enter this API.
 */
typedef enum { MSPQQSongID = 1, MSPQQSongMID = 2 } MSPQQIdentityKind;
static inline int MSPQQDecimalID(const char *s) {
    if (!s || !*s || *s == '0') return 0;
    size_t n = strlen(s);
    if (n > 16) return 0; /* conservative bound, not a QQ API maximum claim */
    for (size_t i = 0; i < n; ++i) if (s[i] < '0' || s[i] > '9') return 0;
    return 1;
}
static inline int MSPQQSongMIDValid(const char *s) {
    /* Observed modern track MID: 14 case-sensitive ASCII alphanumerics.
     * Requiring a letter rejects accidental all-decimal ID/MID confusion.
     * This deliberately rejects unknown future/legacy MID formats. */
    if (!s || strlen(s) != 14) return 0;
    int letter = 0;
    for (size_t i = 0; i < 14; ++i) {
        unsigned char c = (unsigned char)s[i];
        if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')) letter = 1;
        else if (c < '0' || c > '9') return 0;
    }
    return letter;
}
static inline const char *MSPQQIdentityField(MSPQQIdentityKind kind) {
    return kind == MSPQQSongID ? "songid" : kind == MSPQQSongMID ? "songmid" : NULL;
}
static inline int MSPQQIdentityValid(MSPQQIdentityKind kind, const char *s) {
    return kind == MSPQQSongID ? MSPQQDecimalID(s) :
           kind == MSPQQSongMID ? MSPQQSongMIDValid(s) : 0;
}
/* Internal bounded encoder; all generated inputs are ASCII. */
static inline int MSPQQEncode(const char *s, char *out, size_t cap) {
    static const char hex[] = "0123456789ABCDEF";
    size_t p = 0;
    if (!s || !out || !cap) return 0;
    out[0] = 0;
    for (size_t i = 0; s[i]; ++i) {
        unsigned char c = (unsigned char)s[i];
        int plain = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                    (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~';
        size_t need = plain ? 1 : 3;
        if (cap - p <= need) { out[0] = 0; return 0; }
        if (plain) out[p++] = (char)c;
        else { out[p++] = '%'; out[p++] = hex[c >> 4]; out[p++] = hex[c & 15]; }
    }
    out[p] = 0;
    return 1;
}
/* Output must not alias input. Fixed official-source context, never a user URL.
 * Official wr() stringifies leaves: type must be JSON string "0", not number 0.
 * Source's ADTAG is the observed official "Other" browser tag, not a token.
 * Successful construction != App accepts URL != target track actually playing.
 */
static inline int MSPQQBuildSongURL(MSPQQIdentityKind kind, const char *identity,
                                  unsigned track_type, char *out, size_t cap) {
    if (!out || !cap) return 0;
    out[0] = 0;
    if (track_type != 0 || !MSPQQIdentityValid(kind, identity)) return 0;
    const char *field = MSPQQIdentityField(kind);
    char payload[256], source[320], ep[768], es[960];
    int n = snprintf(payload, sizeof payload,
        "{\"song\":[{\"%s\":\"%s\",\"type\":\"0\"}],\"action\":\"play\",\"hideLoading\":\"1\"}",
        field, identity);
    if (n < 0 || (size_t)n >= sizeof payload) return 0;
    n = snprintf(source, sizeof source,
        "https://i2.y.qq.com/n3/other/pages/playsong/index.html?songtype=0&%s=%s&ADTAG=yy_gnyy_qtqdfxy",
        field, identity);
    if (n < 0 || (size_t)n >= sizeof source || !MSPQQEncode(payload, ep, sizeof ep) ||
        !MSPQQEncode(source, es, sizeof es)) return 0;
    n = snprintf(out, cap, "qqmusic://qq.com/media/playSonglist?p=%s&source=%s", ep, es);
    if (n < 0 || (size_t)n >= cap) { out[0] = 0; return 0; }
    return 1;
}
#endif
