#ifndef MINIS_ISH_ACCELERATION_POLICY_H
#define MINIS_ISH_ACCELERATION_POLICY_H
/* Shared with the host-only C test. Permission is not evidence of execution. */
enum minis_jit_status { MINIS_JIT_MISSING, MINIS_JIT_OFF, MINIS_JIT_DENIED,
    MINIS_JIT_WAITING, MINIS_JIT_STARTING, MINIS_JIT_ACTIVE,
    MINIS_JIT_RELAUNCH, MINIS_JIT_FALLBACK };
static inline enum minis_jit_status minis_jit_status_for(int built, int requested,
        int authorized, int phase, int native_active, int prepared, int launch_allowed) {
    if (!built) return MINIS_JIT_MISSING;
    if (phase == 2 && native_active) return MINIS_JIT_ACTIVE;
    if (!requested) return MINIS_JIT_OFF;
    if (!authorized) return MINIS_JIT_DENIED;
    if (phase == 2 && prepared && !launch_allowed) return MINIS_JIT_RELAUNCH;
    if (phase == 2) return MINIS_JIT_FALLBACK;
    return phase == 1 ? MINIS_JIT_STARTING : MINIS_JIT_WAITING;
}
static inline int minis_jit_needs_relaunch(int phase, int prepared,
        int launch_allowed, int desired_allowed) {
    return phase != 0 && prepared && launch_allowed != desired_allowed;
}
#endif
