#ifndef MINISIGHT_AUTONOMOUS_VARIANT_POLICY_H
#define MINISIGHT_AUTONOMOUS_VARIANT_POLICY_H
#include <stdbool.h>
#include <stddef.h>
/* Selection only; no timer, motion, role invention or audio admission. */
static inline bool MSPetVariantFresh(bool seen, bool previous, size_t available) {
    return available > 0 && !seen && !(previous && available > 1);
}
static inline bool MSPetVariantEligible(bool seen, bool previous,
                                      size_t available, size_t fresh) {
    if (fresh > 0) return MSPetVariantFresh(seen, previous, available);
    return available > 0 && !(previous && available > 1);
}
#endif
