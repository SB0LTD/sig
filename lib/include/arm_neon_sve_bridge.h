/* arm_neon_sve_bridge.h: vectors of 128 bits as the first part of scalable ones. */
#ifndef __ARM_NEON_SVE_BRIDGE_H
#define __ARM_NEON_SVE_BRIDGE_H

#include <arm_neon.h>
#include <arm_sve.h>

/* What stands in the labels, arm_sve.h says. */
#define __sve2(__result, __name, __short, __arguments, __recipe) \
  extern __result __name __arguments __asm__(__recipe); \
  extern __attribute__((__overloadable__)) __result __short __arguments __asm__(__recipe);

__sve2(svint8_t, svset_neonq_s8, svset_neonq, (svint8_t, int8x16_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(int8x16_t, svget_neonq_s8, svget_neonq, (svint8_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svint8_t, svdup_neonq_s8, svdup_neonq, (int8x16_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svint16_t, svset_neonq_s16, svset_neonq, (svint16_t, int16x8_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(int16x8_t, svget_neonq_s16, svget_neonq, (svint16_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svint16_t, svdup_neonq_s16, svdup_neonq, (int16x8_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svint32_t, svset_neonq_s32, svset_neonq, (svint32_t, int32x4_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(int32x4_t, svget_neonq_s32, svget_neonq, (svint32_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svint32_t, svdup_neonq_s32, svdup_neonq, (int32x4_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svint64_t, svset_neonq_s64, svset_neonq, (svint64_t, int64x2_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(int64x2_t, svget_neonq_s64, svget_neonq, (svint64_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svint64_t, svdup_neonq_s64, svdup_neonq, (int64x2_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svuint8_t, svset_neonq_u8, svset_neonq, (svuint8_t, uint8x16_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(uint8x16_t, svget_neonq_u8, svget_neonq, (svuint8_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svuint8_t, svdup_neonq_u8, svdup_neonq, (uint8x16_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svuint16_t, svset_neonq_u16, svset_neonq, (svuint16_t, uint16x8_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(uint16x8_t, svget_neonq_u16, svget_neonq, (svuint16_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svuint16_t, svdup_neonq_u16, svdup_neonq, (uint16x8_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svuint32_t, svset_neonq_u32, svset_neonq, (svuint32_t, uint32x4_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(uint32x4_t, svget_neonq_u32, svget_neonq, (svuint32_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svuint32_t, svdup_neonq_u32, svdup_neonq, (uint32x4_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svuint64_t, svset_neonq_u64, svset_neonq, (svuint64_t, uint64x2_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(uint64x2_t, svget_neonq_u64, svget_neonq, (svuint64_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svuint64_t, svdup_neonq_u64, svdup_neonq, (uint64x2_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svfloat16_t, svset_neonq_f16, svset_neonq, (svfloat16_t, float16x8_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(float16x8_t, svget_neonq_f16, svget_neonq, (svfloat16_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svfloat16_t, svdup_neonq_f16, svdup_neonq, (float16x8_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svfloat32_t, svset_neonq_f32, svset_neonq, (svfloat32_t, float32x4_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(float32x4_t, svget_neonq_f32, svget_neonq, (svfloat32_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svfloat32_t, svdup_neonq_f32, svdup_neonq, (float32x4_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svfloat64_t, svset_neonq_f64, svset_neonq, (svfloat64_t, float64x2_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(float64x2_t, svget_neonq_f64, svget_neonq, (svfloat64_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svfloat64_t, svdup_neonq_f64, svdup_neonq, (float64x2_t), "sig:~|mov z%r.q,z%0.q[0]")
__sve2(svbfloat16_t, svset_neonq_bf16, svset_neonq, (svbfloat16_t, bfloat16x8_t), "sig:~|mov z%r.d,z%0.d;ptrue p15.d,#2;mov z%r.d,p15/m,z%1.d")
__sve2(bfloat16x8_t, svget_neonq_bf16, svget_neonq, (svbfloat16_t), "sig:~|mov z%r.d,z%0.d")
__sve2(svbfloat16_t, svdup_neonq_bf16, svdup_neonq, (bfloat16x8_t), "sig:~|mov z%r.q,z%0.q[0]")

#undef __sve2

#endif
