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
#endif
