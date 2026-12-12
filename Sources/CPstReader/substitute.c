//
//  substitute.c
//

#include "CPstReader.h"

#if defined(__ARM_NEON)
#include <arm_neon.h>
#endif

void cpstreader_substitute(const uint8_t *table, const uint8_t *source, uint8_t *destination, size_t count) {
#if defined(__ARM_NEON) && defined(__aarch64__)
    // Each lookup covers 64 entries: vqtbl4q gives 0 for an index past them, and vqtbx4q leaves the lane alone,
    // so subtracting 64 before each of the next three lookups fills in every lane exactly once.
    const uint8x16x4_t t0 = vld1q_u8_x4(table), t1 = vld1q_u8_x4(table + 64);
    const uint8x16x4_t t2 = vld1q_u8_x4(table + 128), t3 = vld1q_u8_x4(table + 192);
    const uint8x16_t step = vdupq_n_u8(64);
    while (count >= 16) {
        uint8x16_t index = vld1q_u8(source);
        uint8x16_t result = vqtbl4q_u8(t0, index);
        index = vsubq_u8(index, step);
        result = vqtbx4q_u8(result, t1, index);
        index = vsubq_u8(index, step);
        result = vqtbx4q_u8(result, t2, index);
        index = vsubq_u8(index, step);
        result = vqtbx4q_u8(result, t3, index);
        vst1q_u8(destination, result);
        source += 16;
        destination += 16;
        count -= 16;
    }
#endif
    while (count > 0) {
        *destination++ = table[*source++];
        count--;
    }
}
