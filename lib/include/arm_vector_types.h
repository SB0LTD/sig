/* arm_vector_types.h: the types of arm_neon.h and arm_sve.h. */
#ifndef __ARM_NEON_TYPES_H
#define __ARM_NEON_TYPES_H

#include <stdint.h>
#if defined(__aarch64__) || defined(__arm64ec__)
#include <arm_bf16.h>
#endif

typedef float float32_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef double float64_t;
typedef __fp16 float16_t;
typedef uint8_t poly8_t;
typedef uint16_t poly16_t;
typedef uint64_t poly64_t;
typedef __uint128_t poly128_t;
/* A float of 8 bits, whose format a register says: nothing can be done with it but to have it in memory. */
typedef struct __mfp8 { unsigned char __bits; } mfloat8_t;
#else
typedef int8_t poly8_t;
typedef int16_t poly16_t;
typedef int64_t poly64_t;
#endif

typedef __attribute__((neon_vector_type(8))) int8_t int8x8_t;
typedef __attribute__((neon_vector_type(16))) int8_t int8x16_t;
typedef __attribute__((neon_vector_type(4))) int16_t int16x4_t;
typedef __attribute__((neon_vector_type(8))) int16_t int16x8_t;
typedef __attribute__((neon_vector_type(2))) int32_t int32x2_t;
typedef __attribute__((neon_vector_type(4))) int32_t int32x4_t;
typedef __attribute__((neon_vector_type(8))) uint8_t uint8x8_t;
typedef __attribute__((neon_vector_type(16))) uint8_t uint8x16_t;
typedef __attribute__((neon_vector_type(4))) uint16_t uint16x4_t;
typedef __attribute__((neon_vector_type(8))) uint16_t uint16x8_t;
typedef __attribute__((neon_vector_type(2))) uint32_t uint32x2_t;
typedef __attribute__((neon_vector_type(4))) uint32_t uint32x4_t;
typedef __attribute__((neon_vector_type(1))) int64_t int64x1_t;
typedef __attribute__((neon_vector_type(2))) int64_t int64x2_t;
typedef __attribute__((neon_vector_type(1))) uint64_t uint64x1_t;
typedef __attribute__((neon_vector_type(2))) uint64_t uint64x2_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef __attribute__((neon_vector_type(4))) float16_t float16x4_t;
typedef __attribute__((neon_vector_type(8))) float16_t float16x8_t;
#endif
typedef __attribute__((neon_vector_type(2))) float32_t float32x2_t;
typedef __attribute__((neon_vector_type(4))) float32_t float32x4_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef __attribute__((neon_vector_type(1))) float64_t float64x1_t;
typedef __attribute__((neon_vector_type(2))) float64_t float64x2_t;
#endif
typedef __attribute__((neon_polyvector_type(8))) poly8_t poly8x8_t;
typedef __attribute__((neon_polyvector_type(16))) poly8_t poly8x16_t;
typedef __attribute__((neon_polyvector_type(4))) poly16_t poly16x4_t;
typedef __attribute__((neon_polyvector_type(8))) poly16_t poly16x8_t;
typedef __attribute__((neon_polyvector_type(1))) poly64_t poly64x1_t;
typedef __attribute__((neon_polyvector_type(2))) poly64_t poly64x2_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef __attribute__((neon_vector_type(4))) bfloat16_t bfloat16x4_t;
typedef __attribute__((neon_vector_type(8))) bfloat16_t bfloat16x8_t;
#endif

typedef struct int8x8x2_t { int8x8_t val[2]; } int8x8x2_t;
typedef struct int8x16x2_t { int8x16_t val[2]; } int8x16x2_t;
typedef struct int16x4x2_t { int16x4_t val[2]; } int16x4x2_t;
typedef struct int16x8x2_t { int16x8_t val[2]; } int16x8x2_t;
typedef struct int32x2x2_t { int32x2_t val[2]; } int32x2x2_t;
typedef struct int32x4x2_t { int32x4_t val[2]; } int32x4x2_t;
typedef struct uint8x8x2_t { uint8x8_t val[2]; } uint8x8x2_t;
typedef struct uint8x16x2_t { uint8x16_t val[2]; } uint8x16x2_t;
typedef struct uint16x4x2_t { uint16x4_t val[2]; } uint16x4x2_t;
typedef struct uint16x8x2_t { uint16x8_t val[2]; } uint16x8x2_t;
typedef struct uint32x2x2_t { uint32x2_t val[2]; } uint32x2x2_t;
typedef struct uint32x4x2_t { uint32x4_t val[2]; } uint32x4x2_t;
typedef struct int64x1x2_t { int64x1_t val[2]; } int64x1x2_t;
typedef struct int64x2x2_t { int64x2_t val[2]; } int64x2x2_t;
typedef struct uint64x1x2_t { uint64x1_t val[2]; } uint64x1x2_t;
typedef struct uint64x2x2_t { uint64x2_t val[2]; } uint64x2x2_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef struct float16x4x2_t { float16x4_t val[2]; } float16x4x2_t;
typedef struct float16x8x2_t { float16x8_t val[2]; } float16x8x2_t;
#endif
typedef struct float32x2x2_t { float32x2_t val[2]; } float32x2x2_t;
typedef struct float32x4x2_t { float32x4_t val[2]; } float32x4x2_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef struct float64x1x2_t { float64x1_t val[2]; } float64x1x2_t;
typedef struct float64x2x2_t { float64x2_t val[2]; } float64x2x2_t;
#endif
typedef struct poly8x8x2_t { poly8x8_t val[2]; } poly8x8x2_t;
typedef struct poly8x16x2_t { poly8x16_t val[2]; } poly8x16x2_t;
typedef struct poly16x4x2_t { poly16x4_t val[2]; } poly16x4x2_t;
typedef struct poly16x8x2_t { poly16x8_t val[2]; } poly16x8x2_t;
typedef struct poly64x1x2_t { poly64x1_t val[2]; } poly64x1x2_t;
typedef struct poly64x2x2_t { poly64x2_t val[2]; } poly64x2x2_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef struct bfloat16x4x2_t { bfloat16x4_t val[2]; } bfloat16x4x2_t;
typedef struct bfloat16x8x2_t { bfloat16x8_t val[2]; } bfloat16x8x2_t;
#endif
typedef struct int8x8x3_t { int8x8_t val[3]; } int8x8x3_t;
typedef struct int8x16x3_t { int8x16_t val[3]; } int8x16x3_t;
typedef struct int16x4x3_t { int16x4_t val[3]; } int16x4x3_t;
typedef struct int16x8x3_t { int16x8_t val[3]; } int16x8x3_t;
typedef struct int32x2x3_t { int32x2_t val[3]; } int32x2x3_t;
typedef struct int32x4x3_t { int32x4_t val[3]; } int32x4x3_t;
typedef struct uint8x8x3_t { uint8x8_t val[3]; } uint8x8x3_t;
typedef struct uint8x16x3_t { uint8x16_t val[3]; } uint8x16x3_t;
typedef struct uint16x4x3_t { uint16x4_t val[3]; } uint16x4x3_t;
typedef struct uint16x8x3_t { uint16x8_t val[3]; } uint16x8x3_t;
typedef struct uint32x2x3_t { uint32x2_t val[3]; } uint32x2x3_t;
typedef struct uint32x4x3_t { uint32x4_t val[3]; } uint32x4x3_t;
typedef struct int64x1x3_t { int64x1_t val[3]; } int64x1x3_t;
typedef struct int64x2x3_t { int64x2_t val[3]; } int64x2x3_t;
typedef struct uint64x1x3_t { uint64x1_t val[3]; } uint64x1x3_t;
typedef struct uint64x2x3_t { uint64x2_t val[3]; } uint64x2x3_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef struct float16x4x3_t { float16x4_t val[3]; } float16x4x3_t;
typedef struct float16x8x3_t { float16x8_t val[3]; } float16x8x3_t;
#endif
typedef struct float32x2x3_t { float32x2_t val[3]; } float32x2x3_t;
typedef struct float32x4x3_t { float32x4_t val[3]; } float32x4x3_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef struct float64x1x3_t { float64x1_t val[3]; } float64x1x3_t;
typedef struct float64x2x3_t { float64x2_t val[3]; } float64x2x3_t;
#endif
typedef struct poly8x8x3_t { poly8x8_t val[3]; } poly8x8x3_t;
typedef struct poly8x16x3_t { poly8x16_t val[3]; } poly8x16x3_t;
typedef struct poly16x4x3_t { poly16x4_t val[3]; } poly16x4x3_t;
typedef struct poly16x8x3_t { poly16x8_t val[3]; } poly16x8x3_t;
typedef struct poly64x1x3_t { poly64x1_t val[3]; } poly64x1x3_t;
typedef struct poly64x2x3_t { poly64x2_t val[3]; } poly64x2x3_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef struct bfloat16x4x3_t { bfloat16x4_t val[3]; } bfloat16x4x3_t;
typedef struct bfloat16x8x3_t { bfloat16x8_t val[3]; } bfloat16x8x3_t;
#endif
typedef struct int8x8x4_t { int8x8_t val[4]; } int8x8x4_t;
typedef struct int8x16x4_t { int8x16_t val[4]; } int8x16x4_t;
typedef struct int16x4x4_t { int16x4_t val[4]; } int16x4x4_t;
typedef struct int16x8x4_t { int16x8_t val[4]; } int16x8x4_t;
typedef struct int32x2x4_t { int32x2_t val[4]; } int32x2x4_t;
typedef struct int32x4x4_t { int32x4_t val[4]; } int32x4x4_t;
typedef struct uint8x8x4_t { uint8x8_t val[4]; } uint8x8x4_t;
typedef struct uint8x16x4_t { uint8x16_t val[4]; } uint8x16x4_t;
typedef struct uint16x4x4_t { uint16x4_t val[4]; } uint16x4x4_t;
typedef struct uint16x8x4_t { uint16x8_t val[4]; } uint16x8x4_t;
typedef struct uint32x2x4_t { uint32x2_t val[4]; } uint32x2x4_t;
typedef struct uint32x4x4_t { uint32x4_t val[4]; } uint32x4x4_t;
typedef struct int64x1x4_t { int64x1_t val[4]; } int64x1x4_t;
typedef struct int64x2x4_t { int64x2_t val[4]; } int64x2x4_t;
typedef struct uint64x1x4_t { uint64x1_t val[4]; } uint64x1x4_t;
typedef struct uint64x2x4_t { uint64x2_t val[4]; } uint64x2x4_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef struct float16x4x4_t { float16x4_t val[4]; } float16x4x4_t;
typedef struct float16x8x4_t { float16x8_t val[4]; } float16x8x4_t;
#endif
typedef struct float32x2x4_t { float32x2_t val[4]; } float32x2x4_t;
typedef struct float32x4x4_t { float32x4_t val[4]; } float32x4x4_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef struct float64x1x4_t { float64x1_t val[4]; } float64x1x4_t;
typedef struct float64x2x4_t { float64x2_t val[4]; } float64x2x4_t;
#endif
typedef struct poly8x8x4_t { poly8x8_t val[4]; } poly8x8x4_t;
typedef struct poly8x16x4_t { poly8x16_t val[4]; } poly8x16x4_t;
typedef struct poly16x4x4_t { poly16x4_t val[4]; } poly16x4x4_t;
typedef struct poly16x8x4_t { poly16x8_t val[4]; } poly16x8x4_t;
typedef struct poly64x1x4_t { poly64x1_t val[4]; } poly64x1x4_t;
typedef struct poly64x2x4_t { poly64x2_t val[4]; } poly64x2x4_t;
#if defined(__aarch64__) || defined(__arm64ec__)
typedef struct bfloat16x4x4_t { bfloat16x4_t val[4]; } bfloat16x4x4_t;
typedef struct bfloat16x8x4_t { bfloat16x8_t val[4]; } bfloat16x8x4_t;
#endif

#if defined(__aarch64__) || defined(__arm64ec__)
/* What the register FPMR says of 8-bit floats: a number whose parts these functions set. */
typedef uint64_t fpm_t;
enum __ARM_FPM_FORMAT { __ARM_FPM_E5M2, __ARM_FPM_E4M3 };
enum __ARM_FPM_OVERFLOW { __ARM_FPM_INFNAN, __ARM_FPM_SATURATE };
static __inline__ __attribute__((__always_inline__, __nodebug__)) fpm_t __arm_fpm_init(void) { return 0; }
#define __fpm_part(__name, __type, __at, __bits) \
  static __inline__ __attribute__((__always_inline__, __nodebug__)) fpm_t __arm_set_fpm_##__name(fpm_t __fpm, __type __x) { \
    const fpm_t __mask = (((fpm_t)1 << __bits) - 1) << __at; \
    return (__fpm & ~__mask) | (((fpm_t)__x << __at) & __mask); \
  }
__fpm_part(src1_format, enum __ARM_FPM_FORMAT, 0, 3)
__fpm_part(src2_format, enum __ARM_FPM_FORMAT, 3, 3)
__fpm_part(dst_format, enum __ARM_FPM_FORMAT, 6, 3)
__fpm_part(overflow_mul, enum __ARM_FPM_OVERFLOW, 14, 1)
__fpm_part(overflow_cvt, enum __ARM_FPM_OVERFLOW, 15, 1)
__fpm_part(lscale, uint64_t, 16, 7)
__fpm_part(nscale, int64_t, 24, 8)
__fpm_part(lscale2, uint64_t, 32, 6)
#undef __fpm_part
#endif

#endif
