//! A C program that calls every function of a header with recipes once, made from the header.

const std = @import("std");

/// 32-bit ARM: every function with every instruction set, calling convention, level and version of the
/// processor. False: each of these at least once, in a third of the time.
pub const every_combination = true;

pub const Made = struct { source: []const u8, count: usize };

/// `text`: of `arm_neon.h`, `arm_fp16.h` or `wasm_simd128.h`: a line `__neon(result, name, (arguments),
/// "recipe")` each, or `__v128_function(` and the same. `__neon64(`: only for ARM64, which has all.
pub fn calls(arena: std.mem.Allocator, header: []const u8, text: []const u8) !Made {
    return callsOf(arena, header, text, &.{ "__neon(", "__neon2(", "__neon_v8(", "__neon_fma(", "__neon64(", "__v128_function(" });
}
/// The functions of `arm_neon.h` that 32-bit ARM has from ARMv8 on.
pub fn calls32(arena: std.mem.Allocator, text: []const u8, v8: bool) !Made {
    const all = [_][]const u8{ "__neon(", "__neon2(", "__neon_fma(", "__neon_v8(" };
    return callsOf(arena, "arm_neon.h", text, if (v8) &all else all[0..3]);
}
fn callsOf(arena: std.mem.Allocator, header: []const u8, text: []const u8, starts: []const []const u8) !Made {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try w.print("#include <{s}>\n", .{header});
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const start = for (starts) |x| {
            if (std.mem.startsWith(u8, line, x)) break x;
        } else continue;
        const a = std.mem.find(u8, line, ", ") orelse return error.BadLine;
        const b = std.mem.findPos(u8, line, a + 2, ", (") orelse return error.BadLine;
        const c = std.mem.findPos(u8, line, b, "), \"") orelse return error.BadLine;
        const result = line[start.len..a];
        const name = line[a + 2 .. b];
        const args = line[b + 3 .. c];
        // Lanes count from 0, of which every vector has one; shifts to the right from 1.
        const number = if (std.mem.find(u8, name, "lane") != null or std.mem.find(u8, name, "vext") != null) "0" else "1";
        try w.print("{s} test_{s}(", .{ result, name });
        var it = std.mem.splitSequence(u8, args, ", ");
        var n: usize = 0;
        while (it.next()) |t| : (n += 1) try w.print("{s}{s} a{d}", .{ if (n > 0) ", " else "", t, n });
        try w.print(") {{ {s}{s}(", .{ if (std.mem.eql(u8, result, "void")) "" else "return ", name });
        it.reset();
        n = 0;
        while (it.next()) |t| : (n += 1) {
            if (n > 0) try w.writeAll(", ");
            if (std.mem.eql(u8, t, "int")) try w.writeAll(number) else try w.print("a{d}", .{n});
        }
        try w.writeAll("); }\n");
        count += 1;
    }
    return .{ .source = out.written(), .count = count };
}

/// What real programs do with them.
pub const program =
    \\#include <arm_neon.h>
    \\#include <arm_acle.h>
    \\float dot(const float *a, const float *b, int n) {
    \\    float32x4_t s = vdupq_n_f32(0);
    \\    for (; n >= 4; n -= 4, a += 4, b += 4) s = vfmaq_f32(s, vld1q_f32(a), vld1q_f32(b));
    \\    return vaddvq_f32(s);
    \\}
    \\void gray(uint8_t *out, const uint8_t *rgb, int n) {
    \\    const uint8x8_t r = vdup_n_u8(77), g = vdup_n_u8(150), b = vdup_n_u8(29);
    \\    for (; n >= 8; n -= 8, rgb += 24, out += 8) {
    \\        uint8x8x3_t p = vld3_u8(rgb);
    \\        uint16x8_t s = vmull_u8(p.val[0], r);
    \\        s = vmlal_u8(s, p.val[1], g);
    \\        s = vmlal_u8(s, p.val[2], b);
    \\        vst1_u8(out, vrshrn_n_u16(s, 8));
    \\    }
    \\}
    \\uint8x16_t aes(uint8x16_t x, const uint8x16_t *k) {
    \\    for (int i = 0; i < 9; i++) x = vaesmcq_u8(vaeseq_u8(x, k[i]));
    \\    return veorq_u8(vaeseq_u8(x, k[9]), k[10]);
    \\}
    \\int32x4_t operators(int32x4_t a, int32x4_t b) { a[1] = 7; return (a + b) * a - (b & a) + (int32x4_t)(a > b); }
    \\int32x4_t braces(int x) { int32x4_t v = { 1, 2, x, 4 }; int8x8x2_t t = { { vdup_n_s8(1), vdup_n_s8(2) } }; return vaddw_s16(v, vreinterpret_s16_s8(t.val[1])); }
    \\float16_t half(float16x4_t v) { return vget_lane_f16(vadd_f16(v, vdup_n_f16(1.0f)), 2); }
    \\uint32_t sum(uint32_t c, const uint8_t *p, int n) { while (n--) c = __crc32cb(c, *p++); return c ^ __clz(c) ^ __rbit(c); }
    \\void wait(void) { __dmb(11); __isb(15); __yield(); __nop(); }
    \\uint64_t clock_(void) { return __arm_rsr64("cntvct_el0"); }
    \\
;

/// The same for 32-bit ARM with NEON.
pub const program32 =
    \\#include <arm_neon.h>
    \\#include <arm_acle.h>
    \\#ifndef __ARM_NEON__
    \\#error "no NEON"
    \\#endif
    \\_Static_assert(sizeof(int8x16x4_t) == 64 && _Alignof(int8x16_t) == 8 && _Alignof(float32x2_t) == 8, "layout");
    \\float dot(const float *a, const float *b, int n) {
    \\    float32x4_t s = vdupq_n_f32(0);
    \\    for (; n >= 4; n -= 4, a += 4, b += 4) s = vmlaq_f32(s, vld1q_f32(a), vld1q_f32(b));
    \\    float32x2_t t = vadd_f32(vget_low_f32(s), vget_high_f32(s));
    \\    return vget_lane_f32(vpadd_f32(t, t), 0);
    \\}
    \\void gray(uint8_t *out, const uint8_t *rgb, int n) {
    \\    const uint8x8_t r = vdup_n_u8(77), g = vdup_n_u8(150), b = vdup_n_u8(29);
    \\    for (; n >= 8; n -= 8, rgb += 24, out += 8) {
    \\        uint8x8x3_t p = vld3_u8(rgb);
    \\        uint16x8_t s = vmull_u8(p.val[0], r);
    \\        s = vmlal_u8(s, p.val[1], g);
    \\        s = vmlal_u8(s, p.val[2], b);
    \\        vst1_u8(out, vrshrn_n_u16(s, 8));
    \\    }
    \\}
    \\int32x4_t operators(int32x4_t a, int32x4_t b) { a[1] = 7; return (a + b) * a - (b & a) + (int32x4_t)(a > b); }
    \\float32x4_t divided(float32x4_t a, float32x4_t b) { return a / b; }
    \\int64x2_t longs(int64x2_t a, int64x2_t b) { return (a + b) * a; }
    \\int32x4_t braces(int x) { int32x4_t v = { 1, 2, x, 4 }; int8x8x2_t t = { { vdup_n_s8(1), vdup_n_s8(2) } }; return vaddw_s16(v, vreinterpret_s16_s8(t.val[1])); }
    \\int8x16x4_t four(float f, int8x16x3_t a, int8x16x4_t b);
    \\int8x16x4_t through(int8x16x3_t a) { int8x16x4_t y = { { a.val[0], a.val[1], a.val[2], a.val[0] } }; int8x16x4_t x = four(1, a, four(2, a, y)); x.val[2] = a.val[1]; return x; }
    \\uint8x8x2_t two(uint8x8x2_t (*f)(int, uint8x8x2_t), uint8x8x2_t a) { return f(3, a); }
    \\int32x4_t kept(int32x4_t a) { int x = 1; __asm__ volatile("vmov.i32 q0, #0\n\tvmov.i32 q9, #0" : "+r"(x) : : "q0", "q9", "d30", "memory"); return vaddq_s32(a, vdupq_n_s32(x)); }
    \\int64_t last(int64x2_t v) { return vgetq_lane_s64(v, 1); }
    \\
;

/// The same for `wasm_simd128.h`.
pub const wasm_program =
    \\#include <wasm_simd128.h>
    \\float dot(const float *a, const float *b, int n) {
    \\    v128_t s = wasm_f32x4_const_splat(0);
    \\    for (; n >= 4; n -= 4, a += 4, b += 4) s = wasm_f32x4_add(s, wasm_f32x4_mul(wasm_v128_load(a), wasm_v128_load(b)));
    \\    s = wasm_f32x4_add(s, wasm_i32x4_shuffle(s, s, 2, 3, 0, 1));
    \\    return wasm_f32x4_extract_lane(s, 0) + wasm_f32x4_extract_lane(s, 1);
    \\}
    \\int length(const char *p) {
    \\    const char *q = p;
    \\    for (;; q += 16) { uint32_t m = wasm_i8x16_bitmask(wasm_i8x16_eq(wasm_v128_load(q), wasm_i8x16_const(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))); if (m) return (int)(q - p) + __builtin_ctz(m); }
    \\}
    \\v128_t pass(v128_t a, int n, v128_t b) { return wasm_v128_any_true(a) ? wasm_i32x4_shl(a, n) : wasm_i16x8_make(n, 1, 2, 3, 4, 5, 6, 7); }
    \\v128_t through(v128_t (*f)(v128_t, int, v128_t), v128_t a) { return f(a, 3, pass(a, 1, a)); }
    \\v128_t operators(v128_t a, v128_t b) { a[1] = 7; return (a + b) * a - (b & a) + (v128_t)(a > b); }
    \\void lanes(int64_t *p, v128_t v) { wasm_v128_store64_lane(p, wasm_v128_load32_lane(p + 2, v, 3), 1); }
    \\
;
pub const wasm_wrong = [_][2][]const u8{
    .{ "#include <wasm_simd128.h>\nint f(v128_t a, int n) { return wasm_i32x4_extract_lane(a, n); }\n", "no constant" },
    .{ "#include <wasm_simd128.h>\nint f(v128_t a) { return wasm_i32x4_extract_lane(a, 4); }\n", "cannot hold" },
    .{ "#include <wasm_simd128.h>\nv128_t (*f)(v128_t, v128_t) = wasm_i32x4_add;\n", "address" },
};

/// What has to be an error, each with a part of its message.
pub const wrong = [_][2][]const u8{
    .{ "#include <arm_neon.h>\nint32x4_t f(int32x4_t a, int n) { return vshlq_n_s32(a, n); }\n", "no constant" },
    .{ "#include <arm_neon.h>\nint32x4_t f(int32x4_t a) { return vshrq_n_s32(a, 33); }\n", "cannot hold" },
    .{ "#include <arm_neon.h>\nint f(int32x2_t a) { return vget_lane_s32(a, 2); }\n", "cannot hold" },
    .{ "#include <arm_neon.h>\nint32x4_t (*f)(int32x4_t, int32x4_t) = vaddq_s32;\n", "address" },
};
