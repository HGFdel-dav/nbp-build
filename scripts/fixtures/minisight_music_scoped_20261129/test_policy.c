#include "MSMusicScopedReader.h"
#include <assert.h>
#include <stdio.h>

static unsigned checks;
#define CHECK(x) do { ++checks; assert(x); } while (0)
int main(void) {
    CHECK(MSMusicScopedMaxClients == 8);
    for (uint32_t state = 0; state <= 8; ++state) {
        int expected = state < 1 || state > 5 ? -1 : (state == 1 ? 1 : 0);
        CHECK(MSMusicScopedCount(0, state) == expected);
        CHECK(MSMusicScopedCount(1, state) == (state == 1 ? -2 : (state < 1 || state > 5 ? -1 : 1)));
    }
    CHECK(MSMusicScopedCount(0, UINT32_MAX) == -1);
    for (int physical = 0; physical <= 1; ++physical)
    for (int logical = 0; logical <= 1; ++logical)
    for (uint64_t g = 6; g <= 8; ++g)
    for (uint64_t t = 10; t <= 12; ++t)
    for (unsigned long s = 0; s <= 5; ++s)
    for (int tick = 0; tick <= 2; ++tick) {
        double now = 102.0 + tick;
        int expected = !physical || g != 7 || t != 11 ? 0 :
            (!logical || s != 3 ? 1 : (now >= 103.0 ? 2 : 3));
        CHECK(MSMusicScopedGate(physical, logical, 7, 11, 3, g, t, s, now, 103.0) == expected);
    }
    // Logical timeout/cancel leaves physical slot; late matching callback drains only.
    CHECK(MSMusicScopedGate(1, 0, 7, 11, 3, 7, 11, 3, 999, 103) == 1);
    // Old generation/ticket or duplicate callback cannot clear current physical slot.
    CHECK(MSMusicScopedGate(1, 1, 8, 12, 4, 7, 11, 3, 101, 103) == 0);
    CHECK(MSMusicScopedGate(0, 1, 8, 12, 4, 8, 12, 4, 101, 103) == 0);
    CHECK(MSMusicScopedGate(1, 1, 8, 12, 4, 8, 12, 4, 103, 103) == 2);
    CHECK(MSMusicScopedGate(1, 1, 8, 12, 4, 8, 12, 4, 102.999, 103) == 3);
    printf("HOST_C_POLICY_PASS checks=%u; no Objective-C runtime executed\n", checks);
    return 0;
}
