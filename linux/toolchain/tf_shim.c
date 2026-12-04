/* RV32 soft-float IEEE-754 quad (TF) <-> double (DF) bridge + fp_env stubs */
#include <stdint.h>

int __fe_getround(void) { return 0; }
int __fe_raise_inexact(void) { return 0; }

typedef union { long double ld; struct { uint64_t lo; uint64_t hi; } u; } tf_u;
typedef union { double d; uint64_t u; } df_u;

double __trunctfdf2(long double a) {
    tf_u x; x.ld = a;
    uint64_t sign = (x.u.hi >> 63) & 1ULL;
    int32_t  exp  = (int32_t)((x.u.hi >> 48) & 0x7FFFU);
    uint64_t frac = ((x.u.hi & 0x0000FFFFFFFFFFFFULL) << 4) | (x.u.lo >> 60);
    df_u out;
    if (exp == 0) { out.u = sign << 63; return out.d; }
    if (exp == 0x7FFF) { out.u = (sign << 63) | (0x7FFULL << 52) | frac; return out.d; }
    int32_t dexp = exp - 16383 + 1023;
    if (dexp <= 0) { out.u = sign << 63; return out.d; }
    if (dexp >= 0x7FF) { out.u = (sign << 63) | (0x7FFULL << 52); return out.d; }
    out.u = (sign << 63) | ((uint64_t)dexp << 52) | frac;
    return out.d;
}

long double __extenddftf2(double a) {
    df_u x; x.d = a;
    uint64_t sign = (x.u >> 63) & 1ULL;
    int32_t  exp  = (int32_t)((x.u >> 52) & 0x7FFU);
    uint64_t frac = x.u & 0x000FFFFFFFFFFFFFULL;
    tf_u out;
    if (exp == 0) { out.u.hi = sign << 63; out.u.lo = 0; return out.ld; }
    if (exp == 0x7FF) {
        out.u.hi = (sign << 63) | (0x7FFFULL << 48) | (frac >> 4);
        out.u.lo = frac << 60;
        return out.ld;
    }
    uint64_t qexp = (uint64_t)(exp - 1023 + 16383);
    out.u.hi = (sign << 63) | (qexp << 48) | (frac >> 4);
    out.u.lo = frac << 60;
    return out.ld;
}

long double __extendsftf2(float a) { return __extenddftf2((double)a); }
float       __trunctfsf2(long double a) { return (float)__trunctfdf2(a); }

long double __addtf3(long double a, long double b) { return __extenddftf2(__trunctfdf2(a) + __trunctfdf2(b)); }
long double __subtf3(long double a, long double b) { return __extenddftf2(__trunctfdf2(a) - __trunctfdf2(b)); }
long double __multf3(long double a, long double b) { return __extenddftf2(__trunctfdf2(a) * __trunctfdf2(b)); }
long double __divtf3(long double a, long double b) { return __extenddftf2(__trunctfdf2(a) / __trunctfdf2(b)); }

int __eqtf2(long double a, long double b) { double x = __trunctfdf2(a), y = __trunctfdf2(b); return (x == y) ? 0 : 1; }
int __netf2(long double a, long double b) { double x = __trunctfdf2(a), y = __trunctfdf2(b); return (x == y) ? 0 : 1; }
int __lttf2(long double a, long double b) { double x = __trunctfdf2(a), y = __trunctfdf2(b); return (x < y) ? -1 : 0; }
int __letf2(long double a, long double b) { double x = __trunctfdf2(a), y = __trunctfdf2(b); return (x < y) ? -1 : (x == y ? 0 : 1); }
int __gttf2(long double a, long double b) { double x = __trunctfdf2(a), y = __trunctfdf2(b); return (x > y) ? 1 : 0; }
int __getf2(long double a, long double b) { double x = __trunctfdf2(a), y = __trunctfdf2(b); return (x > y) ? 1 : (x == y ? 0 : -1); }

long double __floatsitf(int32_t a)   { return __extenddftf2((double)a); }
long double __floatunsitf(uint32_t a){ return __extenddftf2((double)a); }
long double __floatditf(int64_t a)   { return __extenddftf2((double)a); }
long double __floatunditf(uint64_t a){ return __extenddftf2((double)a); }
int32_t     __fixtfsi(long double a) { return (int32_t)__trunctfdf2(a); }
uint32_t    __fixunstfsi(long double a){ return (uint32_t)__trunctfdf2(a); }
int64_t     __fixtfdi(long double a) { return (int64_t)__trunctfdf2(a); }
uint64_t    __fixunstfdi(long double a){ return (uint64_t)__trunctfdf2(a); }
