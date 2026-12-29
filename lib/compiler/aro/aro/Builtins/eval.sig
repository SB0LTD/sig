const std = @import("std");
const assert = std.debug.assert;

const backend = @import("../../backend.sig");
const Interner = backend.Interner;

const Builtins = @import("../Builtins.sig");
const Parser = @import("../Parser.sig");
const Tree = @import("../Tree.sig");
const TypeStore = @import("../TypeStore.sig");
const QualType = TypeStore.QualType;
const Type = TypeStore.Type;
const Value = @import("../Value.sig");

fn makeNan(comptime T: type, str: []const u8) T {
    const UnsignedSameSize = @Int(.unsigned, @bitSizeOf(T));
    const parsed = std.fmt.parseUnsigned(UnsignedSameSize, str[0 .. str.len - 1], 0) catch 0;
    const bits: switch (T) {
        f32 => u23,
        f64 => u52,
        f80 => u63,
        f128 => u112,
        else => @compileError("Invalid type for makeNan"),
    } = @truncate(parsed);
    return @bitCast(@as(UnsignedSameSize, bits) | @as(UnsignedSameSize, @bitCast(std.math.nan(T))));
}

pub fn eval(expanded: Builtins.Expanded, p: *Parser, args: []const Tree.Node.Index) !Value {
    if (!expanded.attributes.const_evaluable) return .{};
    switch (expanded.tag) {
        .common => |tag| switch (tag) {
            .__builtin_inff,
            .__builtin_inf,
            .__builtin_infl,
            .__builtin_inff128,
            .__builtin_huge_valf,
            .__builtin_huge_val,
            .__builtin_huge_vall,
            .__builtin_huge_valf128,
            => {
                const qt: QualType = switch (tag) {
                    .__builtin_inff, .__builtin_huge_valf => .float,
                    .__builtin_inf, .__builtin_huge_val => .double,
                    .__builtin_infl, .__builtin_huge_vall => .long_double,
                    .__builtin_inff128, .__builtin_huge_valf128 => .float128,
                    else => unreachable,
                };
                const f: Interner.Key.Float = switch (qt.bitSizeof(p.comp)) {
                    32 => .{ .f32 = std.math.inf(f32) },
                    64 => .{ .f64 = std.math.inf(f64) },
                    80 => .{ .f80 = std.math.inf(f80) },
                    128 => .{ .f128 = std.math.inf(f128) },
                    else => unreachable,
                };
                return Value.intern(p.comp, .{ .float = f });
            },
            .__builtin_isinf => blk: {
                assert(args.len == 1);
                const val = p.tree.value_map.get(args[0]) orelse break :blk;
                return Value.fromBool(val.isInf(p.comp));
            },
            .__builtin_isinf_sign => blk: {
                assert(args.len == 1);
                const val = p.tree.value_map.get(args[0]) orelse break :blk;
                switch (val.isInfSign(p.comp)) {
                    .unknown => {},
                    .finite => return Value.zero,
                    .positive => return Value.one,
                    .negative => return Value.int(@as(i64, -1), p.comp),
                }
            },
            .__builtin_isnan => blk: {
                assert(args.len == 1);
                const val = p.tree.value_map.get(args[0]) orelse break :blk;
                return Value.fromBool(val.isNan(p.comp));
            },
            .__builtin_nan, .__builtin_nanf, .__builtin_nanl, .__builtin_nanf128 => blk: {
                assert(args.len == 1);
                const val = p.getDecayedStringLiteral(args[0]) orelse break :blk;
                const bytes = p.comp.interner.get(val.ref()).bytes;

                const f: Interner.Key.Float = switch (@as(Type.Float, switch (tag) {
                    .__builtin_nanf => .float,
                    .__builtin_nanl => .long_double,
                    .__builtin_nanf128 => .float128,
                    else => .double,
                }).bits(p.comp)) {
                    32 => .{ .f32 = makeNan(f32, bytes) },
                    64 => .{ .f64 = makeNan(f64, bytes) },
                    80 => .{ .f80 = makeNan(f80, bytes) },
                    128 => .{ .f128 = makeNan(f128, bytes) },
                    else => unreachable,
                };
                return Value.intern(p.comp, .{ .float = f });
            },
            .__builtin_bswap16, .__builtin_bswap32, .__builtin_bswap64 => blk: {
                const x = constantInt(p, args) orelse break :blk;
                return switch (tag) {
                    .__builtin_bswap16 => Value.int(@byteSwap(@as(u16, @truncate(x))), p.comp),
                    .__builtin_bswap32 => Value.int(@byteSwap(@as(u32, @truncate(x))), p.comp),
                    else => Value.int(@byteSwap(x), p.comp),
                };
            },
            .__builtin_clz, .__builtin_clzl, .__builtin_clzll => blk: {
                const x = constantInt(p, args) orelse break :blk;
                // Nobody promises anything for 0.
                if (x == 0) break :blk;
                const bits: u8 = @intCast(args[0].qt(&p.tree).bitSizeof(p.comp));
                return Value.int(@as(u8, @clz(x)) - (64 - bits), p.comp);
            },
            .__builtin_ctz, .__builtin_ctzl, .__builtin_ctzll => blk: {
                const x = constantInt(p, args) orelse break :blk;
                if (x == 0) break :blk;
                return Value.int(@as(u8, @ctz(x)), p.comp);
            },
            .__builtin_popcount, .__builtin_popcountl, .__builtin_popcountll => blk: {
                const x = constantInt(p, args) orelse break :blk;
                return Value.int(@as(u8, @popCount(x)), p.comp);
            },
            .__builtin_ffs, .__builtin_ffsl, .__builtin_ffsll => blk: {
                const x = constantInt(p, args) orelse break :blk;
                return Value.int(if (x == 0) @as(u8, 0) else @as(u8, @ctz(x)) + 1, p.comp);
            },
            .__builtin_expect => return p.tree.value_map.get(args[0]) orelse .{},
            .__builtin_constant_p => {
                assert(args.len == 1);
                const arg = args[0];
                const val = p.tree.value_map.get(arg) orelse return Value.fromBool(p.isAddressOfStringLiteral(arg));
                return Value.fromBool(!val.isPointer(p.comp));
            },
            else => {},
        },
        else => {},
    }
    return .{};
}

/// The bits of the only argument, as wide as its type.
fn constantInt(p: *const Parser, args: []const Tree.Node.Index) ?u64 {
    if (args.len != 1) return null;
    const val = p.tree.value_map.get(args[0]) orelse return null;
    if (!val.is(.int, p.comp)) return null;
    const bits = args[0].qt(&p.tree).bitSizeof(p.comp);
    if (bits > 64) return null;
    const x: u64 = val.toInt(u64, p.comp) orelse @bitCast(val.toInt(i64, p.comp) orelse return null);
    return if (bits == 64) x else x & ((@as(u64, 1) << @intCast(bits)) - 1);
}
