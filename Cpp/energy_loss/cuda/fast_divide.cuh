#pragma once
// Division by a precomputed denominator, bitwise equal to IEEE division (CUDA_PORT_CODEX.md C11).
//
// FP64 division is the most expensive operation of several kernels on parts with slow FP64
// (__ddiv_rn ~ 7 multiply-add equivalents on sm_86). When the denominator d is fixed for many
// divisions, y = RN(1/d) is computed once and a / d becomes Markstein's correction:
//   q = RN(a * y),  r = a - d * q  (exact, one fma),  result = RN(q + r * y)  (one fma).
// With y the correctly rounded reciprocal and q within an ulp of a/d, the result is the
// correctly rounded quotient RN(a/d), i.e. exactly what __ddiv_rn and the CPU's a / d give
// (the same correction __ddiv_rn applies after its own reciprocal iteration). The theorem
// needs no underflow or overflow in q and r: a's exponent must be in [-900, 900] and d's in
// [-40, 40]; anything else (subnormals, inf, nan) falls back to __ddiv_rn, and a zero a gives the
// signed zero IEEE division gives (common: empty cells). Checked
// against __ddiv_rn on 3.4e10 random and edge-case pairs (all-ones and power-of-two mantissas).

#include "cuda_check.cuh"

namespace cr_cuda {

    // Biased exponent of x (0 for zeros and subnormals, 2047 for inf/nan).
    __device__ __forceinline__ int biased_exponent(double x) { return (__double2hiint(x) >> 20) & 0x7FF; }

    // RN(1/d) when d is in 2^[-40, 40] (positive or negative), else 0: divide() then divides.
    __device__ __forceinline__ double reciprocal_or_zero(double d) {
        const int e = biased_exponent(d);
        return e >= 1023 - 40 && e <= 1023 + 40 ? __drcp_rn(d) : 0.0;
    }

    // RN(a / d) given y = reciprocal_or_zero(d). Zeros: a zero a gives the signed zero IEEE
    // division gives without dividing (worth the test where zero dividends are common).
    template <bool Zeros = true>
    __device__ __forceinline__ double divide(double a, double d, double y) {
#ifdef CR_CUDA_PLAIN_DIVIDE
        (void)y;
        return __ddiv_rn(a, d); // -DCR_CUDA_PLAIN_DIVIDE: reference path for benchmarks
#endif
        const int e = biased_exponent(a);
        if (Zeros && e == 0 && a == 0.0 && y != 0.0) return y > 0.0 ? a : -a; // +-0 / d: sign of a XOR d, exactly
        if (y == 0.0 || e < 1023 - 900 || e > 1023 + 900) return __ddiv_rn(a, d);
        const double q = __dmul_rn(a, y);
        return __fma_rn(__fma_rn(-d, q, a), y, q);
    }

} // namespace cr_cuda
