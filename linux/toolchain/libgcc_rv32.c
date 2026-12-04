/* Minimal RV32IMA libgcc runtime helpers (64-bit div/mod/shift + bitops) */
#include <stdint.h>

uint64_t __udivmoddi4(uint64_t n, uint64_t d, uint64_t *rem) {
    uint64_t q = 0, r = 0;
    if (d == 0) { if (rem) *rem = 0; return 0; }
    for (int i = 63; i >= 0; i--) {
        r = (r << 1) | ((n >> i) & 1ULL);
        if (r >= d) {
            r -= d;
            q |= (1ULL << i);
        }
    }
    if (rem) *rem = r;
    return q;
}

uint64_t __udivdi3(uint64_t n, uint64_t d) { return __udivmoddi4(n, d, 0); }
uint64_t __umoddi3(uint64_t n, uint64_t d) { uint64_t r; __udivmoddi4(n, d, &r); return r; }

int64_t __divdi3(int64_t n, int64_t d) {
    int neg = 0;
    uint64_t un = (uint64_t)n, ud = (uint64_t)d;
    if (n < 0) { un = -un; neg ^= 1; }
    if (d < 0) { ud = -ud; neg ^= 1; }
    uint64_t q = __udivmoddi4(un, ud, 0);
    return neg ? -(int64_t)q : (int64_t)q;
}

int64_t __moddi3(int64_t n, int64_t d) {
    int neg = 0;
    uint64_t un = (uint64_t)n, ud = (uint64_t)d, r = 0;
    if (n < 0) { un = -un; neg = 1; }
    if (d < 0) { ud = -ud; }
    __udivmoddi4(un, ud, &r);
    return neg ? -(int64_t)r : (int64_t)r;
}

uint64_t __ashldi3(uint64_t a, int b) {
    uint32_t lo = (uint32_t)a, hi = (uint32_t)(a >> 32);
    if (b == 0) return a;
    if (b >= 32) return ((uint64_t)(lo << (b - 32))) << 32;
    return ((uint64_t)((hi << b) | (lo >> (32 - b))) << 32) | (lo << b);
}

uint64_t __lshrdi3(uint64_t a, int b) {
    uint32_t lo = (uint32_t)a, hi = (uint32_t)(a >> 32);
    if (b == 0) return a;
    if (b >= 32) return (uint64_t)(hi >> (b - 32));
    return ((uint64_t)(hi >> b) << 32) | ((lo >> b) | (hi << (32 - b)));
}

int64_t __ashrdi3(int64_t a, int b) {
    uint32_t lo = (uint32_t)a;
    int32_t  hi = (int32_t)(a >> 32);
    if (b == 0) return a;
    if (b >= 32) return (int64_t)(hi >> (b - 32));
    return ((int64_t)(hi >> b) << 32) | (uint32_t)((lo >> b) | ((uint32_t)hi << (32 - b)));
}

int __clzsi2(uint32_t x) {
    if (!x) return 32;
    int n = 0;
    if (!(x & 0xFFFF0000U)) { n += 16; x <<= 16; }
    if (!(x & 0xFF000000U)) { n += 8;  x <<= 8;  }
    if (!(x & 0xF0000000U)) { n += 4;  x <<= 4;  }
    if (!(x & 0xC0000000U)) { n += 2;  x <<= 2;  }
    if (!(x & 0x80000000U)) { n += 1; }
    return n;
}

int __ctzsi2(uint32_t x) {
    if (!x) return 32;
    int n = 0;
    if (!(x & 0x0000FFFFU)) { n += 16; x >>= 16; }
    if (!(x & 0x000000FFU)) { n += 8;  x >>= 8;  }
    if (!(x & 0x0000000FU)) { n += 4;  x >>= 4;  }
    if (!(x & 0x00000003U)) { n += 2;  x >>= 2;  }
    if (!(x & 0x00000001U)) { n += 1; }
    return n;
}

int __clzdi2(uint64_t x) {
    uint32_t hi = (uint32_t)(x >> 32);
    return hi ? __clzsi2(hi) : (32 + __clzsi2((uint32_t)x));
}

int __ctzdi2(uint64_t x) {
    uint32_t lo = (uint32_t)x;
    return lo ? __ctzsi2(lo) : (32 + __ctzsi2((uint32_t)(x >> 32)));
}

int __popcountsi2(uint32_t x) {
    int c = 0;
    while (x) { x &= x - 1; c++; }
    return c;
}

uint32_t __bswapsi2(uint32_t x) {
    return ((x & 0x000000FFU) << 24) | ((x & 0x0000FF00U) << 8) |
           ((x & 0x00FF0000U) >> 8)  | ((x & 0xFF000000U) >> 24);
}

uint64_t __bswapdi2(uint64_t x) {
    return ((uint64_t)__bswapsi2((uint32_t)x) << 32) | __bswapsi2((uint32_t)(x >> 32));
}

int __ffsdi2(uint64_t x) { return x ? (__ctzdi2(x) + 1) : 0; }
int __ffssi2(uint32_t x) { return x ? (__ctzsi2(x) + 1) : 0; }
