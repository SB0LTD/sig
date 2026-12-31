/* arm_acle.h: the functions of the Arm C Language Extensions that are not about vectors.
 *
 * What C can say is in C, the rest is one instruction of assembly; the checksums and the roundings
 * of 64-bit ARM are declarations whose label is the instruction, as in arm_neon.h.
 *
 * Not here, so an unknown name: the guarded control stack (__gcs...), 128-bit system registers,
 * the system registers of 32-bit ARM (use __arm_mrc) and the prefetches of a range.
 */
#ifndef __ARM_ACLE_H
#define __ARM_ACLE_H

#if !defined(__arm__) && !defined(__aarch64__) && !defined(__arm64ec__)
#error "arm_acle.h: only for ARM"
#endif

#ifndef __ARM_ACLE
#define __ARM_ACLE 202420
#endif

#include <stdint.h>

#if defined(__cplusplus)
extern "C" {
#endif

#define __acle static __inline__ __attribute__((__always_inline__, __unused__))

/* Barriers and hints. The kind of a barrier has to be a constant. */
#define __dmb(__kind) __extension__({ __asm__ __volatile__("dmb %0" : : "i"(__kind) : "memory"); })
#define __dsb(__kind) __extension__({ __asm__ __volatile__("dsb %0" : : "i"(__kind) : "memory"); })
#define __isb(__kind) __extension__({ (void)(__kind); __asm__ __volatile__("isb" : : : "memory"); })

__acle void __wfi(void) { __asm__ __volatile__("wfi" : : : "memory"); }
__acle void __wfe(void) { __asm__ __volatile__("wfe" : : : "memory"); }
__acle void __sev(void) { __asm__ __volatile__("sev" : : : "memory"); }
__acle void __sevl(void) { __asm__ __volatile__("sevl" : : : "memory"); }
__acle void __yield(void) { __asm__ __volatile__("yield" : : : "memory"); }
#if !defined(_MSC_VER) || defined(__arm__)
__acle void __nop(void) { __asm__ __volatile__("nop"); }
#endif
#ifdef __arm__
#define __dbg(__n) __extension__({ __asm__ __volatile__("dbg %0" : : "i"(__n)); })
#endif
#if defined(__aarch64__) || defined(__arm64ec__)
/* The features asked for that are on. */
__acle uint64_t __chkfeat(uint64_t __features) {
  register uint64_t __x __asm__("x16") = __features;
  __asm__ __volatile__("chkfeat x16" : "+r"(__x));
  return __x ^ __features;
}
#endif

__acle uint32_t __swp(uint32_t __x, volatile uint32_t *__p) {
  return __atomic_exchange_n(__p, __x, __ATOMIC_RELAXED);
}

/* Prefetches: a hint, of which the processor may do nothing. */
#define __pld(__address) __builtin_prefetch((const void *)(__address), 0, 3)
#define __pldx(__access, __level, __policy, __address) \
  __builtin_prefetch((const void *)(__address), __access, (__policy) ? 0 : 3 - (__level))
#define __pli(__address) __plix(0, 0, __address)
#define __plix(__level, __policy, __address) __builtin_prefetch((const void *)(__address), 0, 3)

/* Bits. A turn by more than the width goes around. */
__acle uint32_t __ror(uint32_t __x, uint32_t __y) {
  __y &= 31;
  return (__x >> __y) | (__x << ((32 - __y) & 31));
}
__acle uint64_t __rorll(uint64_t __x, uint32_t __y) {
  __y &= 63;
  return (__x >> __y) | (__x << ((64 - __y) & 63));
}
__acle unsigned int __clz(uint32_t __t) { return __t ? (unsigned int)__builtin_clz(__t) : 32; }
__acle unsigned int __clzll(uint64_t __t) { return __t ? (unsigned int)__builtin_clzll(__t) : 64; }
__acle unsigned int __cls(uint32_t __t) { return __clz(__t ^ (uint32_t)((int32_t)__t >> 31)) - 1; }
__acle unsigned int __clsll(uint64_t __t) { return __clzll(__t ^ (uint64_t)((int64_t)__t >> 63)) - 1; }
__acle uint32_t __rev(uint32_t __t) { return __builtin_bswap32(__t); }
__acle uint64_t __revll(uint64_t __t) { return __builtin_bswap64(__t); }
__acle uint32_t __rev16(uint32_t __t) { return ((__t & 0xff00ff00u) >> 8) | ((__t & 0x00ff00ffu) << 8); }
__acle uint64_t __rev16ll(uint64_t __t) {
  return ((__t & 0xff00ff00ff00ff00ull) >> 8) | ((__t & 0x00ff00ff00ff00ffull) << 8);
}
__acle int16_t __revsh(int16_t __t) { return (int16_t)__builtin_bswap16((uint16_t)__t); }
__acle uint32_t __rbit(uint32_t __t) {
  __t = ((__t >> 1) & 0x55555555u) | ((__t & 0x55555555u) << 1);
  __t = ((__t >> 2) & 0x33333333u) | ((__t & 0x33333333u) << 2);
  __t = ((__t >> 4) & 0x0f0f0f0fu) | ((__t & 0x0f0f0f0fu) << 4);
  return __builtin_bswap32(__t);
}
__acle uint64_t __rbitll(uint64_t __t) {
  return ((uint64_t)__rbit((uint32_t)__t) << 32) | __rbit((uint32_t)(__t >> 32));
}
#if __SIZEOF_LONG__ == 4
__acle unsigned long __rorl(unsigned long __x, uint32_t __y) { return __ror(__x, __y); }
__acle unsigned int __clzl(unsigned long __t) { return __clz((uint32_t)__t); }
__acle unsigned int __clsl(unsigned long __t) { return __cls((uint32_t)__t); }
__acle unsigned long __revl(unsigned long __t) { return __rev((uint32_t)__t); }
__acle unsigned long __rev16l(unsigned long __t) { return __rev16((uint32_t)__t); }
__acle unsigned long __rbitl(unsigned long __t) { return __rbit((uint32_t)__t); }
#else
__acle unsigned long __rorl(unsigned long __x, uint32_t __y) { return __rorll(__x, __y); }
__acle unsigned int __clzl(unsigned long __t) { return __clzll(__t); }
__acle unsigned int __clsl(unsigned long __t) { return __clsll(__t); }
__acle unsigned long __revl(unsigned long __t) { return __revll(__t); }
__acle unsigned long __rev16l(unsigned long __t) { return __rev16ll(__t); }
__acle unsigned long __rbitl(unsigned long __t) { return __rbitll(__t); }
#endif

#ifdef __arm__
/* Products of halves: b the lower, t the upper one; w: 32 by 16 bits, of which the upper 32. */
#define __acle_b(__x) ((int32_t)(int16_t)(__x))
#define __acle_t(__x) ((int32_t)(__x) >> 16)
__acle int32_t __smulbb(int32_t __a, int32_t __b) { return __acle_b(__a) * __acle_b(__b); }
__acle int32_t __smulbt(int32_t __a, int32_t __b) { return __acle_b(__a) * __acle_t(__b); }
__acle int32_t __smultb(int32_t __a, int32_t __b) { return __acle_t(__a) * __acle_b(__b); }
__acle int32_t __smultt(int32_t __a, int32_t __b) { return __acle_t(__a) * __acle_t(__b); }
__acle int32_t __smulwb(int32_t __a, int32_t __b) { return (int32_t)(((int64_t)__a * __acle_b(__b)) >> 16); }
__acle int32_t __smulwt(int32_t __a, int32_t __b) { return (int32_t)(((int64_t)__a * __acle_t(__b)) >> 16); }

/* These set the flag Q where they saturate or overflow. */
#if defined(__ARM_FEATURE_DSP) && __ARM_FEATURE_DSP
__acle int32_t __smlabb(int32_t __a, int32_t __b, int32_t __c) {
  int32_t __r;
  __asm__("smlabb %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __smlabt(int32_t __a, int32_t __b, int32_t __c) {
  int32_t __r;
  __asm__("smlabt %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __smlatb(int32_t __a, int32_t __b, int32_t __c) {
  int32_t __r;
  __asm__("smlatb %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __smlatt(int32_t __a, int32_t __b, int32_t __c) {
  int32_t __r;
  __asm__("smlatt %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __smlawb(int32_t __a, int32_t __b, int32_t __c) {
  int32_t __r;
  __asm__("smlawb %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __smlawt(int32_t __a, int32_t __b, int32_t __c) {
  int32_t __r;
  __asm__("smlawt %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __qadd(int32_t __a, int32_t __b) {
  int32_t __r;
  __asm__("qadd %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int32_t __qsub(int32_t __a, int32_t __b) {
  int32_t __r;
  __asm__("qsub %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int32_t __qdbl(int32_t __t) { return __qadd(__t, __t); }
#endif
#if defined(__ARM_FEATURE_SAT) && __ARM_FEATURE_SAT
#define __ssat(__x, __bits) \
  __extension__({ int32_t __r; __asm__("ssat %0, %1, %2" : "=r"(__r) : "i"(__bits), "r"((int32_t)(__x))); __r; })
#define __usat(__x, __bits) \
  __extension__({ uint32_t __r; __asm__("usat %0, %1, %2" : "=r"(__r) : "i"(__bits), "r"((int32_t)(__x))); __r; })
#endif

#if defined(__ARM_FEATURE_SIMD32) && __ARM_FEATURE_SIMD32
typedef int32_t int8x4_t;
typedef int32_t int16x2_t;
typedef uint32_t uint8x4_t;
typedef uint32_t uint16x2_t;

#define __ssat16(__x, __bits) \
  __extension__({ int16x2_t __r; __asm__("ssat16 %0, %1, %2" : "=r"(__r) : "i"(__bits), "r"((int16x2_t)(__x))); __r; })
#define __usat16(__x, __bits) \
  __extension__({ uint16x2_t __r; __asm__("usat16 %0, %1, %2" : "=r"(__r) : "i"(__bits), "r"((int16x2_t)(__x))); __r; })

/* Four bytes or two halves at once. s and u also set the flags GE, which __sel reads: the
 * assembly is volatile so that they stay in their order. */
__acle uint8x4_t __sel(uint8x4_t __a, uint8x4_t __b) {
  uint8x4_t __r;
  __asm__ __volatile__("sel %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int8x4_t __sadd8(int8x4_t __a, int8x4_t __b) {
  int8x4_t __r;
  __asm__ __volatile__("sadd8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int8x4_t __ssub8(int8x4_t __a, int8x4_t __b) {
  int8x4_t __r;
  __asm__ __volatile__("ssub8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __sadd16(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("sadd16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __ssub16(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("ssub16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __sasx(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("sasx %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __ssax(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("ssax %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int8x4_t __qadd8(int8x4_t __a, int8x4_t __b) {
  int8x4_t __r;
  __asm__ __volatile__("qadd8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int8x4_t __qsub8(int8x4_t __a, int8x4_t __b) {
  int8x4_t __r;
  __asm__ __volatile__("qsub8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __qadd16(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("qadd16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __qsub16(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("qsub16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __qasx(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("qasx %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __qsax(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("qsax %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int8x4_t __shadd8(int8x4_t __a, int8x4_t __b) {
  int8x4_t __r;
  __asm__ __volatile__("shadd8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int8x4_t __shsub8(int8x4_t __a, int8x4_t __b) {
  int8x4_t __r;
  __asm__ __volatile__("shsub8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __shadd16(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("shadd16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __shsub16(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("shsub16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __shasx(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("shasx %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __shsax(int16x2_t __a, int16x2_t __b) {
  int16x2_t __r;
  __asm__ __volatile__("shsax %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint8x4_t __uadd8(uint8x4_t __a, uint8x4_t __b) {
  uint8x4_t __r;
  __asm__ __volatile__("uadd8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint8x4_t __usub8(uint8x4_t __a, uint8x4_t __b) {
  uint8x4_t __r;
  __asm__ __volatile__("usub8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __uadd16(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("uadd16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __usub16(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("usub16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __uasx(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("uasx %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __usax(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("usax %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint8x4_t __uqadd8(uint8x4_t __a, uint8x4_t __b) {
  uint8x4_t __r;
  __asm__ __volatile__("uqadd8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint8x4_t __uqsub8(uint8x4_t __a, uint8x4_t __b) {
  uint8x4_t __r;
  __asm__ __volatile__("uqsub8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __uqadd16(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("uqadd16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __uqsub16(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("uqsub16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __uqasx(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("uqasx %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __uqsax(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("uqsax %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint8x4_t __uhadd8(uint8x4_t __a, uint8x4_t __b) {
  uint8x4_t __r;
  __asm__ __volatile__("uhadd8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint8x4_t __uhsub8(uint8x4_t __a, uint8x4_t __b) {
  uint8x4_t __r;
  __asm__ __volatile__("uhsub8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __uhadd16(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("uhadd16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __uhsub16(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("uhsub16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __uhasx(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("uhasx %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint16x2_t __uhsax(uint16x2_t __a, uint16x2_t __b) {
  uint16x2_t __r;
  __asm__ __volatile__("uhsax %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __sxtb16(int8x4_t __a) {
  int16x2_t __r;
  __asm__("sxtb16 %0, %1" : "=r"(__r) : "r"(__a));
  return __r;
}
__acle int16x2_t __uxtb16(int8x4_t __a) {
  int16x2_t __r;
  __asm__("uxtb16 %0, %1" : "=r"(__r) : "r"(__a));
  return __r;
}
__acle int16x2_t __sxtab16(int16x2_t __a, int8x4_t __b) {
  int16x2_t __r;
  __asm__("sxtab16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int16x2_t __uxtab16(int16x2_t __a, int8x4_t __b) {
  int16x2_t __r;
  __asm__("uxtab16 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint32_t __usad8(uint8x4_t __a, uint8x4_t __b) {
  uint32_t __r;
  __asm__("usad8 %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle uint32_t __usada8(uint8x4_t __a, uint8x4_t __b, uint32_t __c) {
  uint32_t __r;
  __asm__("usada8 %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __smlad(int16x2_t __a, int16x2_t __b, int32_t __c) {
  int32_t __r;
  __asm__("smlad %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __smladx(int16x2_t __a, int16x2_t __b, int32_t __c) {
  int32_t __r;
  __asm__("smladx %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __smlsd(int16x2_t __a, int16x2_t __b, int32_t __c) {
  int32_t __r;
  __asm__("smlsd %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __smlsdx(int16x2_t __a, int16x2_t __b, int32_t __c) {
  int32_t __r;
  __asm__("smlsdx %0, %1, %2, %3" : "=r"(__r) : "r"(__a), "r"(__b), "r"(__c));
  return __r;
}
__acle int32_t __smuad(int16x2_t __a, int16x2_t __b) {
  int32_t __r;
  __asm__("smuad %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int32_t __smuadx(int16x2_t __a, int16x2_t __b) {
  int32_t __r;
  __asm__("smuadx %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int32_t __smusd(int16x2_t __a, int16x2_t __b) {
  int32_t __r;
  __asm__("smusd %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int32_t __smusdx(int16x2_t __a, int16x2_t __b) {
  int32_t __r;
  __asm__("smusdx %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b));
  return __r;
}
__acle int64_t __smlald(int16x2_t __a, int16x2_t __b, int64_t __c) {
  uint32_t __lo = (uint32_t)__c, __hi = (uint32_t)((uint64_t)__c >> 32);
  __asm__("smlald %0, %1, %2, %3" : "+r"(__lo), "+r"(__hi) : "r"(__a), "r"(__b));
  return (int64_t)(((uint64_t)__hi << 32) | __lo);
}
__acle int64_t __smlaldx(int16x2_t __a, int16x2_t __b, int64_t __c) {
  uint32_t __lo = (uint32_t)__c, __hi = (uint32_t)((uint64_t)__c >> 32);
  __asm__("smlaldx %0, %1, %2, %3" : "+r"(__lo), "+r"(__hi) : "r"(__a), "r"(__b));
  return (int64_t)(((uint64_t)__hi << 32) | __lo);
}
__acle int64_t __smlsld(int16x2_t __a, int16x2_t __b, int64_t __c) {
  uint32_t __lo = (uint32_t)__c, __hi = (uint32_t)((uint64_t)__c >> 32);
  __asm__("smlsld %0, %1, %2, %3" : "+r"(__lo), "+r"(__hi) : "r"(__a), "r"(__b));
  return (int64_t)(((uint64_t)__hi << 32) | __lo);
}
__acle int64_t __smlsldx(int16x2_t __a, int16x2_t __b, int64_t __c) {
  uint32_t __lo = (uint32_t)__c, __hi = (uint32_t)((uint64_t)__c >> 32);
  __asm__("smlsldx %0, %1, %2, %3" : "+r"(__lo), "+r"(__hi) : "r"(__a), "r"(__b));
  return (int64_t)(((uint64_t)__hi << 32) | __lo);
}
#endif

/* Coprocessors: every number has to be written as one. */
#define __acle_text(__x) #__x
#define __arm_mcr(__cp, __op1, __value, __crn, __crm, __op2) \
  __extension__({ __asm__ __volatile__("mcr p" __acle_text(__cp) ", " __acle_text(__op1) ", %0, c" __acle_text(__crn) ", c" __acle_text(__crm) ", " __acle_text(__op2) : : "r"((uint32_t)(__value))); })
#define __arm_mrc(__cp, __op1, __crn, __crm, __op2) \
  __extension__({ uint32_t __r; __asm__ __volatile__("mrc p" __acle_text(__cp) ", " __acle_text(__op1) ", %0, c" __acle_text(__crn) ", c" __acle_text(__crm) ", " __acle_text(__op2) : "=r"(__r)); __r; })
#define __arm_mcrr(__cp, __op1, __value, __crm) \
  __extension__({ uint64_t __v = (__value); __asm__ __volatile__("mcrr p" __acle_text(__cp) ", " __acle_text(__op1) ", %0, %1, c" __acle_text(__crm) : : "r"((uint32_t)__v), "r"((uint32_t)(__v >> 32))); })
#define __arm_mrrc(__cp, __op1, __crm) \
  __extension__({ uint32_t __lo, __hi; __asm__ __volatile__("mrrc p" __acle_text(__cp) ", " __acle_text(__op1) ", %0, %1, c" __acle_text(__crm) : "=r"(__lo), "=r"(__hi)); ((uint64_t)__hi << 32) | __lo; })
#endif /* __arm__ */

/* Checksums. */
#if defined(__aarch64__) || defined(__arm64ec__)
extern uint32_t __crc32b(uint32_t, uint8_t) __asm__("sig:crc32b.w 0 1");
extern uint32_t __crc32h(uint32_t, uint16_t) __asm__("sig:crc32h.w 0 1");
extern uint32_t __crc32w(uint32_t, uint32_t) __asm__("sig:crc32w.w 0 1");
extern uint32_t __crc32d(uint32_t, uint64_t) __asm__("sig:crc32x.x 0 1");
extern uint32_t __crc32cb(uint32_t, uint8_t) __asm__("sig:crc32cb.w 0 1");
extern uint32_t __crc32ch(uint32_t, uint16_t) __asm__("sig:crc32ch.w 0 1");
extern uint32_t __crc32cw(uint32_t, uint32_t) __asm__("sig:crc32cw.w 0 1");
extern uint32_t __crc32cd(uint32_t, uint64_t) __asm__("sig:crc32cx.x 0 1");
#elif defined(__ARM_FEATURE_CRC32) && __ARM_FEATURE_CRC32
__acle uint32_t __crc32b(uint32_t __a, uint8_t __b) {
  uint32_t __r;
  __asm__("crc32b %0, %1, %2" : "=r"(__r) : "r"(__a), "r"((uint32_t)__b));
  return __r;
}
__acle uint32_t __crc32h(uint32_t __a, uint16_t __b) {
  uint32_t __r;
  __asm__("crc32h %0, %1, %2" : "=r"(__r) : "r"(__a), "r"((uint32_t)__b));
  return __r;
}
__acle uint32_t __crc32w(uint32_t __a, uint32_t __b) {
  uint32_t __r;
  __asm__("crc32w %0, %1, %2" : "=r"(__r) : "r"(__a), "r"((uint32_t)__b));
  return __r;
}
__acle uint32_t __crc32d(uint32_t __a, uint64_t __b) {
  return __crc32w(__crc32w(__a, (uint32_t)__b), (uint32_t)(__b >> 32));
}
__acle uint32_t __crc32cb(uint32_t __a, uint8_t __b) {
  uint32_t __r;
  __asm__("crc32cb %0, %1, %2" : "=r"(__r) : "r"(__a), "r"((uint32_t)__b));
  return __r;
}
__acle uint32_t __crc32ch(uint32_t __a, uint16_t __b) {
  uint32_t __r;
  __asm__("crc32ch %0, %1, %2" : "=r"(__r) : "r"(__a), "r"((uint32_t)__b));
  return __r;
}
__acle uint32_t __crc32cw(uint32_t __a, uint32_t __b) {
  uint32_t __r;
  __asm__("crc32cw %0, %1, %2" : "=r"(__r) : "r"(__a), "r"((uint32_t)__b));
  return __r;
}
__acle uint32_t __crc32cd(uint32_t __a, uint64_t __b) {
  return __crc32cw(__crc32cw(__a, (uint32_t)__b), (uint32_t)(__b >> 32));
}
#endif

#if defined(__aarch64__) || defined(__arm64ec__)
/* Roundings; those to 32 and 64 bits need FEAT_FRINTTS, __jcvt needs FEAT_JSCVT. */
extern double __rintn(double) __asm__("sig:frintn_s.d 0");
extern float __rintnf(float) __asm__("sig:frintn_s.s 0");
extern double __rint32z(double) __asm__("sig:frint32z_s.d 0");
extern float __rint32zf(float) __asm__("sig:frint32z_s.s 0");
extern double __rint64z(double) __asm__("sig:frint64z_s.d 0");
extern float __rint64zf(float) __asm__("sig:frint64z_s.s 0");
extern double __rint32x(double) __asm__("sig:frint32x_s.d 0");
extern float __rint32xf(float) __asm__("sig:frint32x_s.s 0");
extern double __rint64x(double) __asm__("sig:frint64x_s.d 0");
extern float __rint64xf(float) __asm__("sig:frint64x_s.s 0");
__acle int32_t __jcvt(double __a) {
  int32_t __r;
  __asm__("fjcvtzs %w0, %d1" : "=r"(__r) : "w"(__a) : "cc");
  return __r;
}

/* 64 bytes in one access. */
typedef struct {
  uint64_t val[8];
} data512_t;

__acle data512_t __arm_ld64b(const void *__address) {
  data512_t __value;
  __asm__ __volatile__(
      "ld64b x0, [%1]\n\tstp x0, x1, [%0]\n\tstp x2, x3, [%0, #16]\n\tstp x4, x5, [%0, #32]\n\tstp x6, x7, [%0, #48]"
      : : "r"(&__value), "r"(__address) : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "memory");
  return __value;
}
__acle void __arm_st64b(void *__address, data512_t __value) {
  __asm__ __volatile__(
      "ldp x0, x1, [%0]\n\tldp x2, x3, [%0, #16]\n\tldp x4, x5, [%0, #32]\n\tldp x6, x7, [%0, #48]\n\tst64b x0, [%1]"
      : : "r"(&__value), "r"(__address) : "x0", "x1", "x2", "x3", "x4", "x5", "x6", "x7", "memory");
}

/* Random numbers: 0 when there is one. */
__acle int __rndr(uint64_t *__p) {
  uint64_t __v;
  int __failed;
  __asm__ __volatile__("mrs %0, s3_3_c2_c4_0\n\tcset %w1, eq" : "=r"(__v), "=r"(__failed) : : "cc");
  *__p = __v;
  return __failed;
}
__acle int __rndrrs(uint64_t *__p) {
  uint64_t __v;
  int __failed;
  __asm__ __volatile__("mrs %0, s3_3_c2_c4_1\n\tcset %w1, eq" : "=r"(__v), "=r"(__failed) : : "cc");
  *__p = __v;
  return __failed;
}

/* System registers, by the name of the assembler in quotes. */
#define __arm_rsr64(__register) \
  __extension__({ uint64_t __r; __asm__ __volatile__("mrs %0, " __register : "=r"(__r)); __r; })
#define __arm_wsr64(__register, __value) \
  __extension__({ __asm__ __volatile__("msr " __register ", %0" : : "r"((uint64_t)(__value))); })
#define __arm_rsr(__register) ((uint32_t)__arm_rsr64(__register))
#define __arm_wsr(__register, __value) __arm_wsr64(__register, (uint32_t)(__value))
#define __arm_rsrp(__register) ((void *)__arm_rsr64(__register))
#define __arm_wsrp(__register, __value) __arm_wsr64(__register, (uint64_t)(__value))

__acle float __acle_float(uint32_t __x) {
  union { uint32_t __i; float __f; } __u;
  __u.__i = __x;
  return __u.__f;
}
__acle double __acle_double(uint64_t __x) {
  union { uint64_t __i; double __f; } __u;
  __u.__i = __x;
  return __u.__f;
}
__acle uint32_t __acle_bits(float __x) {
  union { uint32_t __i; float __f; } __u;
  __u.__f = __x;
  return __u.__i;
}
__acle uint64_t __acle_bits64(double __x) {
  union { uint64_t __i; double __f; } __u;
  __u.__f = __x;
  return __u.__i;
}
#define __arm_rsrf(__register) __acle_float(__arm_rsr(__register))
#define __arm_rsrf64(__register) __acle_double(__arm_rsr64(__register))
#define __arm_wsrf(__register, __value) __arm_wsr(__register, __acle_bits(__value))
#define __arm_wsrf64(__register, __value) __arm_wsr64(__register, __acle_bits64(__value))

/* Tags of memory (FEAT_MTE). */
#define __arm_mte_create_random_tag(__p, __mask) \
  __extension__({ __typeof__((__p) + 0) __r; __asm__ __volatile__("irg %0, %1, %2" : "=r"(__r) : "r"(__p), "r"((uint64_t)(__mask))); __r; })
#define __arm_mte_increment_tag(__p, __offset) \
  __extension__({ __typeof__((__p) + 0) __r; __asm__("addg %0, %1, #0, %2" : "=r"(__r) : "r"(__p), "i"(__offset)); __r; })
#define __arm_mte_exclude_tag(__p, __excluded) \
  __extension__({ uint64_t __r; __asm__("gmi %0, %1, %2" : "=r"(__r) : "r"(__p), "r"((uint64_t)(__excluded))); __r; })
#define __arm_mte_get_tag(__p) \
  __extension__({ __typeof__((__p) + 0) __r = (__p); __asm__ __volatile__("ldg %0, [%0]" : "+r"(__r) : : "memory"); __r; })
#define __arm_mte_set_tag(__p) \
  __extension__({ __asm__ __volatile__("stg %0, [%0]" : : "r"(__p) : "memory"); })
#define __arm_mte_ptrdiff(__a, __b) \
  __extension__({ int64_t __r; __asm__("subp %0, %1, %2" : "=r"(__r) : "r"(__a), "r"(__b)); __r; })
#endif

#undef __acle

#if defined(__cplusplus)
}
#endif

#endif
