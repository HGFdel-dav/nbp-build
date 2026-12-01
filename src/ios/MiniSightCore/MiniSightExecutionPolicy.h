#ifndef MINISIGHT_EXECUTION_POLICY_H
#define MINISIGHT_EXECUTION_POLICY_H
#include <stddef.h>
#include <string.h>
/* One operation per accepted chat generation. No retries, no parallel batch.
 * Only an active interactive owner can authorize dispatch. Message sending and
 * other destructive operations are NOT in this whitelist. */
typedef struct { unsigned long generation; unsigned dispatched; } MSExecPolicy;
static inline void MSExecBegin(MSExecPolicy *p, unsigned long generation) {
    p->generation = generation; p->dispatched = 0;
}
static inline int MSExecSupportedTool(const char *name) {
    return name && (strcmp(name, "launch_app") == 0 ||
                    strcmp(name, "play_music") == 0 ||
                    strcmp(name, "choose_music") == 0);
}
static inline int MSExecMayDispatch(MSExecPolicy *p, unsigned long generation,
                                    int current, int approved, size_t callCount) {
    if (!current || !approved || callCount != 1 || p->generation != generation || p->dispatched) return 0;
    p->dispatched = 1; /* Consume BEFORE crossing the native execution boundary. */
    return 1;
}
/* A provider selects the tool semantically; this is a conservative last-mile
 * grounding check, not an app alias table. Require the current turn's target
 * and an actual opening request. Questions/quoted/negative prose stay inert. */
static inline int MSExecContainsAny(const char *text, const char *const *terms, size_t count) {
    if (!text) return 0;
    for (size_t i = 0; i < count; ++i) if (strstr(text, terms[i])) return 1;
    return 0;
}
static inline int MSExecLaunchGrounded(const char *turn, const char *app) {
    if (!turn || !app || !*app || !strstr(turn, app)) return 0;
    const char *veto[] = {"不要", "不用", "别打开", "別打開", "不打开", "别启动", "别帮", "別幫", "不想", "不能", "不允许", "假如", "假设", "如果", "怎么", "如何", "为什么", "什么意思", "说过", "说了", "说的是", "这句话", "这句", "翻译", "引用", "例如", "昨天", "刚才", "已经", "曾经", "之后", "稍后", "明天", "don't", "do not", "not now", "how to", "how do", "what if", "quote", "translate"};
    if (MSExecContainsAny(turn, veto, sizeof(veto)/sizeof(veto[0]))) return 0;
    /* Quoted commands are data. A quoted app name alone remains valid.
     * Tool selection supplies intent classification; do not require one of a
     * fixed list of verbs (e.g. "去抖音看看" is also a valid opening goal). */
    const char *quoted[] = {"“打开", "「打开", "\"打开", "‘打开", "'open ", "\"open ", "“帮我", "「帮我", "\"帮我"};
    return !MSExecContainsAny(turn, quoted, sizeof(quoted)/sizeof(quoted[0]));
}
#endif
