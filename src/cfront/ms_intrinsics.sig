//! The functions that Visual C++ knows itself: `_Interlocked...` and the like. The headers declare
//! them as functions without a body, or nobody declares them; a call of one becomes its
//! instructions here. What `_acq`, `_rel` and `_nf` relax stays as strict as without them.
//! For C++ the same is in zpm, src/cxx/ms_intrinsics.sig.

const std = @import("std");
const aro = @import("aro");
const opt = @import("sig_opt");
const Lower = @import("Lower.sig");
const builtins = @import("builtins.sig");

const V = opt.ir.V;
const Ty = opt.ir.Ty;
const Op = opt.ir.Op;
const Loc = opt.ir.Loc;
const none = opt.ir.none;
const Node = aro.Tree.Node;
const Error = Lower.Error;
const Value = Lower.Value;
const cut = std.mem.cutPrefix;
const eql = std.mem.eql;

/// The call of `name` with these arguments and a result of type `qt`; null: it is a function like others.
pub fn code(l: *Lower, name: []const u8, node: Node.Index, args: []const Node.Index, qt: aro.QualType) Error!?Value {
    if (l.m.format != .coff) return null;
    switch (l.m.arch) {
        .x86_64, .x86, .aarch64 => {},
        else => return null,
    }
    if (name.len < 3 or name[0] != '_' or args.len > 5) return null;
    var c: Call = .{ .l = l, .args = args, .node = node };
    const v = (try c.any(name)) orelse return null;
    if (v != .v) return v;
    return try builtins.result(l, qt, v.v, l.f.typeOf(v.v));
}

const Call = struct {
    l: *Lower,
    args: []const Node.Index,
    node: Node.Index,

    fn any(c: *Call, name: []const u8) Error!?Value {
        if (cut(u8, name, "_Interlocked")) |rest| return c.interlocked(rest);
        if (cut(u8, name, "_interlockedbittestand")) |rest| return c.bitTest(rest, true);
        if (cut(u8, name, "_bittestand")) |rest| return c.bitTest(rest, false);
        if (cut(u8, name, "_bittest")) |rest| return c.bitTest(rest, false);
        if (cut(u8, name, "_BitScan")) |rest| return c.scan(rest);
        if (cut(u8, name, "_rot")) |rest| return c.rotate(rest);
        if (try c.ordered(name)) |v| return v;
        if (try c.counted(name)) |v| return v;
        if (try c.wide(name)) |v| return v;
        if (try c.segment(name)) |v| return v;
        return c.instruction(name);
    }
    /// Argument `n`: an address or an integer.
    fn arg(c: *Call, n: usize) Error!V {
        if (n >= c.args.len) return c.fail("this built-in function with so few arguments");
        const v = try c.l.expr(c.args[n]);
        return if (v == .v) v.v else c.fail("this argument of a built-in function");
    }
    fn fail(c: *Call, what: []const u8) Error {
        return c.l.no(c.node, what);
    }
    /// Argument `n`, an integer, with this size.
    fn as(c: *Call, n: usize, ty: Ty, signed: bool) Error!V {
        return c.sized(try c.arg(n), ty, signed);
    }
    fn sized(c: *Call, v: V, ty: Ty, signed: bool) Error!V {
        const from = c.l.f.typeOf(v);
        if (from == ty) return v;
        if (!from.isInt()) return c.fail("this argument of a built-in function");
        return c.l.conv(if (ty.size() < from.size()) .trunc else if (signed) .sext else .zext, ty, from, v);
    }
    /// The value of argument `n`, which is part of the instruction.
    fn number(c: *Call, n: usize) Error!u32 {
        if (n < c.args.len) if (c.l.intConst(c.args[n])) |v| if (std.math.cast(u32, v)) |x| return x;
        return c.fail("this built-in function without a constant");
    }
    fn is64(c: *const Call) bool {
        return c.l.ptr == .i64;
    }
    fn isArm(c: *const Call) bool {
        return c.l.m.arch == .aarch64;
    }

    // ---- what other threads see at once ----

    fn interlocked(c: *Call, rest_: []const u8) Error!?Value {
        const l = c.l;
        var rest = rest_;
        for ([_][]const u8{ "_acq", "_rel", "_nf", "_HLEAcquire", "_HLERelease", "_np" }) |x| if (std.mem.endsWith(u8, rest, x)) {
            rest = rest[0 .. rest.len - x.len];
            break;
        };
        const What = enum { exchange_add, compare_exchange, exchange, increment, decrement, add, @"and", @"or", xor };
        const Name = struct { []const u8, What };
        const what: What, const width: []const u8 = for ([_]Name{
            .{ "ExchangeAdd", .exchange_add }, .{ "CompareExchange", .compare_exchange }, .{ "Exchange", .exchange }, .{ "Increment", .increment },
            .{ "Decrement", .decrement },      .{ "Add", .add },                          .{ "And", .@"and" },        .{ "Or", .@"or" },
            .{ "Xor", .xor },
        }) |x| {
            if (cut(u8, rest, x[0])) |w| break .{ x[1], w };
        } else return null;
        if (what == .compare_exchange and eql(u8, width, "128")) return try c.compareExchange128();
        const ty: Ty = if (width.len == 0) .i32 else if (eql(u8, width, "Pointer")) l.ptr else sizeOf(width) orelse return null;
        const p = try c.arg(0);
        switch (what) {
            .exchange => return .{ .v = try builtins.modify(l, .swap, ty, p, try c.as(1, ty, true)) },
            .compare_exchange => {
                const new = try c.as(1, ty, true);
                return .{ .v = try c.swapIf(ty, p, try c.as(2, ty, true), new) };
            },
            .exchange_add, .add, .increment, .decrement => {
                const n = switch (what) {
                    .increment => try l.con(ty, 1),
                    .decrement => try l.con(ty, -1),
                    else => try c.as(1, ty, true),
                };
                const old = try l.add(.{ .op = .fetchadd, .ty = ty, .a = p, .c = n, .flags = .{ .ordered = true } });
                return .{ .v = if (what == .exchange_add) old else try l.bin(.add, ty, old, n) };
            },
            .@"and", .@"or", .xor => return .{ .v = try builtins.modify(l, switch (what) {
                .@"and" => .@"and",
                .@"or" => .@"or",
                else => .xor,
            }, ty, p, try c.as(1, ty, true)) },
        }
    }
    /// Puts `new` there if it finds `want`; gives what was there.
    fn swapIf(c: *Call, ty: Ty, p: V, want: V, new: V) Error!V {
        return c.l.add(.{ .op = .cas, .ty = ty, .a = p, .b = new, .c = want, .flags = .{ .ordered = true } });
    }
    /// The object, the upper and the lower half of the new value, and where the expected one is.
    fn compareExchange128(c: *Call) Error!Value {
        const l = c.l;
        const p = try c.arg(0);
        const high = try c.arg(1);
        const low = try c.arg(2);
        const want = try c.arg(3);
        const r = switch (l.m.arch) {
            .x86_64 => try l.blob("\tmovq (%r8), %rax\n\tmovq 8(%r8), %rdx\n\tlock cmpxchg16b (%r9)\n\tmovq %rax, (%r8)\n\tmovq %rdx, 8(%r8)\n\tsete %al\n", &.{
                .{ p, Loc.gp(9) }, .{ high, Loc.gp(1) }, .{ low, Loc.gp(3) }, .{ want, Loc.gp(8) },
            }, .{ .gp = 1 << 2, .ret = .{ .{ .ty = .i8, .loc = Loc.gp(0) }, .{} } }),
            // A pair is only read at once when the store succeeds as well.
            .aarch64 => try l.blob("\tldp x4, x5, [x3]\n1:\tldaxp x6, x7, [x0]\n\tcmp x6, x4\n\tccmp x7, x5, #0, eq\n\tb.ne 2f\n\tstlxp w8, x2, x1, [x0]\n\tcbnz w8, 1b\n\tdmb ish\n\tmov w0, #1\n\tb 3f\n2:\tstlxp w8, x6, x7, [x0]\n\tcbnz w8, 1b\n\tstp x6, x7, [x3]\n\tmov w0, #0\n3:\n", &.{
                .{ p, Loc.gp(0) }, .{ high, Loc.gp(1) }, .{ low, Loc.gp(2) }, .{ want, Loc.gp(3) },
            }, .{ .gp = 0x1f0, .ret = .{ .{ .ty = .i8, .loc = Loc.gp(0) }, .{} } }),
            else => return c.fail("an exchange of 16 bytes on this processor"),
        };
        return .{ .v = r[0] };
    }

    /// `Set`, `Reset`, `Complement` or nothing, and 64: the bit can be anywhere behind the address.
    fn bitTest(c: *Call, rest_: []const u8, atomic: bool) Error!?Value {
        const l = c.l;
        var rest = rest_;
        for ([_][]const u8{ "_acq", "_rel", "_nf", "_HLEAcquire", "_HLERelease" }) |x| if (std.mem.endsWith(u8, rest, x)) {
            rest = rest[0 .. rest.len - x.len];
            break;
        };
        const wide_ = std.mem.endsWith(u8, rest, "64");
        if (wide_) rest = rest[0 .. rest.len - 2];
        const op: ?Op = if (eql(u8, rest, "set")) .@"or" else if (eql(u8, rest, "reset")) .@"and" else if (eql(u8, rest, "complement")) .xor else if (rest.len == 0 and !atomic) null else return null;
        const ty: Ty = if (wide_) .i64 else .i32;
        const n = try c.arg(0 + 1);
        const word = try l.binc(.shl, l.ptr, try c.sized(try l.binc(.sar, ty, n, if (wide_) 6 else 5), l.ptr, true), if (wide_) 3 else 2);
        const p = try l.bin(.add, l.ptr, try c.arg(0), word);
        const bit = try l.binc(.@"and", ty, n, if (wide_) 63 else 31);
        const old = if (op) |o| blk: {
            const one = try l.bin(.shl, ty, try l.con(ty, 1), bit);
            const y = if (o == .@"and") try l.un(.not, ty, one) else one;
            if (atomic) break :blk try builtins.modify(l, if (o == .@"or") .@"or" else if (o == .@"and") .@"and" else .xor, ty, p, y);
            const v = try l.load(ty, .{ .p = p }, false);
            try l.store(ty, .{ .p = p }, try l.bin(o, ty, v, y), false);
            break :blk v;
        } else try l.load(ty, .{ .p = p }, false);
        return .{ .v = try c.sized(try l.binc(.@"and", ty, try l.bin(.shr, ty, old, bit), 1), .i8, false) };
    }

    /// Loads and stores that keep their order, and those that need not.
    fn ordered(c: *Call, name: []const u8) Error!?Value {
        const l = c.l;
        const How = struct { []const u8, bool, bool };
        for ([_]How{
            .{ "__iso_volatile_load", true, false },  .{ "__iso_volatile_store", false, false },
            .{ "__load_acquire", true, true },        .{ "__store_release", false, true },
            .{ "__ldapr", true, true },               .{ "__ldar", true, true },
            .{ "__stlr", false, true },
        }) |x| if (cut(u8, name, x[0])) |width| {
            const ty = sizeOf(width) orelse if (eql(u8, width, "32")) Ty.i32 else return null;
            const p = try c.arg(0);
            if (x[1]) return .{ .v = if (x[2]) try l.atomicLoadBits(ty, .{ .p = p }) else try l.load(ty, .{ .p = p }, true) };
            const v = try c.as(1, ty, false);
            if (x[2]) try l.atomicStoreBits(ty, .{ .p = p }, v, false) else try l.store(ty, .{ .p = p }, v, true);
            return .none;
        };
        const for_compiler = isOne(name, &.{ "_ReadWriteBarrier", "_ReadBarrier", "_WriteBarrier" });
        if (!for_compiler and !isOne(name, &.{ "_mm_mfence", "__faststorefence" })) return null;
        _ = try l.add(.{ .op = .fence, .imm = @intFromBool(!for_compiler) });
        return .none;
    }

    // ---- bits ----

    /// `Forward`, `Reverse`, and 64: the place of a bit goes to the first argument.
    fn scan(c: *Call, rest: []const u8) Error!?Value {
        const l = c.l;
        const forward = std.mem.startsWith(u8, rest, "Forward");
        const width = cut(u8, rest, if (forward) "Forward" else "Reverse") orelse return null;
        const ty: Ty = if (width.len == 0) .i32 else if (eql(u8, width, "64")) .i64 else return null;
        const to = try c.arg(0);
        const v = try c.as(1, ty, false);
        const n = if (forward) try l.un(.ctz, ty, v) else try l.bin(.sub, ty, try l.con(ty, ty.bits() - 1), try builtins.leading(l, ty, v));
        try l.store(.i32, .{ .p = to }, try c.sized(n, .i32, false), false);
        return .{ .v = try l.cmpc(.ne, ty, v, 0) };
    }
    fn counted(c: *Call, name: []const u8) Error!?Value {
        const l = c.l;
        const What = enum { ones, leading, trailing };
        const Name = struct { []const u8, What, Ty };
        for ([_]Name{
            .{ "__popcnt16", .ones, .i16 },             .{ "__popcnt", .ones, .i32 },               .{ "__popcnt64", .ones, .i64 },
            .{ "_CountOneBits", .ones, .i32 },          .{ "_CountOneBits64", .ones, .i64 },        .{ "_CountLeadingZeros", .leading, .i32 },
            .{ "_CountLeadingZeros64", .leading, .i64 }, .{ "_CountTrailingZeros", .trailing, .i32 }, .{ "_CountTrailingZeros64", .trailing, .i64 },
        }) |x| if (eql(u8, name, x[0])) {
            const ty: Ty = if (x[2] == .i16) .i32 else x[2];
            const v = try c.sized(try c.as(0, x[2], false), ty, false);
            const n = switch (x[1]) {
                .ones => try builtins.ones(l, ty, v),
                .leading => try l.un(.clz, ty, v),
                .trailing => try l.un(.ctz, ty, v),
            };
            // Those of ARM64 give 32 bits.
            return .{ .v = try c.sized(n, if (name[1] == 'C') .i32 else x[2], false) };
        };
        return null;
    }
    /// `l` or `r`, and the width.
    fn rotate(c: *Call, rest: []const u8) Error!?Value {
        const l = c.l;
        if (rest.len == 0 or (rest[0] != 'l' and rest[0] != 'r')) return null;
        const ty: Ty = if (rest.len == 1) .i32 else sizeOf(rest[1..]) orelse return null;
        const v = try c.as(0, ty, false);
        const s = try c.as(1, ty, false);
        const most = ty.bits() - 1;
        const a = try l.bin(if (rest[0] == 'l') .shl else .shr, ty, v, try l.binc(.@"and", ty, s, most));
        const b = try l.bin(if (rest[0] == 'l') .shr else .shl, ty, v, try l.binc(.@"and", ty, try l.un(.neg, ty, s), most));
        return .{ .v = try l.bin(.@"or", ty, a, b) };
    }

    // ---- numbers of twice the size ----

    fn wide(c: *Call, name: []const u8) Error!?Value {
        const l = c.l;
        if (isOne(name, &.{ "__emul", "__emulu" })) {
            const signed = name.len == 6;
            return .{ .v = try l.bin(.mul, .i64, try c.as(0, .i64, signed), try c.as(1, .i64, signed)) };
        }
        for ([_][]const u8{ "_addcarry_u", "_subborrow_u" }, 0..) |x, k| if (cut(u8, name, x)) |width| {
            const ty = sizeOf(width) orelse if (eql(u8, width, "32")) Ty.i32 else return null;
            const less = k == 1;
            const carry = try c.sized(try l.cmpc(.ne, .i8, try c.as(0, .i8, false), 0), ty, false);
            const a = try c.as(1, ty, false);
            const b = try c.as(2, ty, false);
            const first = try l.bin(if (less) .sub else .add, ty, a, b);
            const sum = try l.bin(if (less) .sub else .add, ty, first, carry);
            const one = try l.cmp(.ult, ty, if (less) a else first, if (less) b else a);
            const two = try l.cmp(.ult, ty, if (less) first else sum, if (less) carry else first);
            try l.store(ty, .{ .p = try c.arg(3) }, sum, false);
            return .{ .v = try l.bin(.@"or", .i8, one, two) };
        };
        if (!c.is64()) return null;
        if (isOne(name, &.{ "_umul128", "_mul128", "__umulh", "__mulh" })) {
            const a = try c.arg(0);
            const b = try c.arg(1);
            const high = try l.bin(if (std.mem.indexOfScalar(u8, name, 'u') == @as(usize, if (name[1] == '_') 2 else 1)) .mulhu else .mulhs, .i64, a, b);
            if (name[1] == '_') return .{ .v = high };
            try l.store(.i64, .{ .p = try c.arg(2) }, high, false);
            return .{ .v = try l.bin(.mul, .i64, a, b) };
        }
        if (isOne(name, &.{ "__shiftleft128", "__shiftright128" })) {
            const low = try c.arg(0);
            const high = try c.arg(1);
            const n = try l.binc(.@"and", .i64, try c.as(2, .i64, false), 63);
            // The bits from the other half: by 64 in two steps, since `n` can be 0.
            const back = try l.binc(.xor, .i64, n, 63);
            return .{ .v = if (name[7] == 'l')
                try l.bin(.@"or", .i64, try l.bin(.shl, .i64, high, n), try l.bin(.shr, .i64, try l.binc(.shr, .i64, low, 1), back))
            else
                try l.bin(.@"or", .i64, try l.bin(.shr, .i64, low, n), try l.bin(.shl, .i64, try l.binc(.shl, .i64, high, 1), back)) };
        }
        return null;
    }

    // ---- what belongs to the thread ----

    /// `__readgsqword` and its like: memory behind the start of a segment, or behind x18.
    fn segment(c: *Call, name: []const u8) Error!?Value {
        const l = c.l;
        const base_: []const u8 = switch (l.m.arch) {
            .x86_64 => "gs",
            .x86 => "fs",
            .aarch64 => "x18",
            else => return null,
        };
        const reads = std.mem.startsWith(u8, name, "__read");
        const after = cut(u8, name, if (reads) "__read" else "__write") orelse return null;
        const width = cut(u8, after, base_) orelse return null;
        const size: usize = for ([_][]const u8{ "byte", "word", "dword", "qword" }, 0..) |x, k| {
            if (eql(u8, width, x)) break k;
        } else return null;
        if (size == 3 and !c.is64()) return null;
        const ty: Ty = .int(@as(u32, 1) << @intCast(size));
        const at = try c.as(0, l.ptr, false);
        const v = if (reads) none else try c.as(1, ty, false);
        const wide_: u8 = if (c.is64()) 'r' else 'e';
        const text = if (c.isArm())
            (if (reads)
                [_][]const u8{ "\tldrb w0, [x18, x1]\n", "\tldrh w0, [x18, x1]\n", "\tldr w0, [x18, x1]\n", "\tldr x0, [x18, x1]\n" }
            else
                [_][]const u8{ "\tstrb w0, [x18, x1]\n", "\tstrh w0, [x18, x1]\n", "\tstr w0, [x18, x1]\n", "\tstr x0, [x18, x1]\n" })[size]
        else if (reads)
            try l.m.fmtText("\t{s} %{s}:(%{c}cx), {s}\n", .{ ([_][]const u8{ "movzbl", "movzwl", "movl", "movq" })[size], base_, wide_, if (size == 3) "%rax" else "%eax" })
        else
            try l.m.fmtText("\t{s} {s}, %{s}:(%{c}cx)\n", .{ ([_][]const u8{ "movb", "movw", "movl", "movq" })[size], ([_][]const u8{ "%al", "%ax", "%eax", "%rax" })[size], base_, wide_ });
        // On both the number is in register 1, and the value in register 0.
        if (reads) return .{ .v = (try l.blob(text, &.{.{ at, Loc.gp(1) }}, .{ .ret = .{ .{ .ty = ty, .loc = Loc.gp(0) }, .{} } }))[0] };
        _ = try l.blob(text, &.{ .{ v, Loc.gp(0) }, .{ at, Loc.gp(1) } }, .{});
        return .none;
    }

    // ---- single instructions ----

    fn instruction(c: *Call, name: []const u8) Error!?Value {
        const l = c.l;
        const Simple = struct { []const u8, []const u8 };
        const simple: []const Simple = if (c.isArm()) &.{
            .{ "__debugbreak", "\tbrk #0xf000\n" }, .{ "__yield", "\tyield\n" }, .{ "__nop", "\tnop\n" }, .{ "__wfe", "\twfe\n" },
            .{ "__wfi", "\twfi\n" },                .{ "__sev", "\tsev\n" },     .{ "__sevl", "\tsevl\n" },
        } else &.{
            .{ "__debugbreak", "\tint3\n" }, .{ "_mm_pause", "\tpause\n" },   .{ "__nop", "\tnop\n" },          .{ "_mm_lfence", "\tlfence\n" },
            .{ "_mm_sfence", "\tsfence\n" }, .{ "__int2c", "\tint $0x2c\n" }, .{ "__halt", "\thlt\n" },
        };
        for (simple) |x| if (eql(u8, name, x[0])) {
            _ = try l.blob(x[1], &.{}, .{});
            return .none;
        };
        if (eql(u8, name, "_ReturnAddress")) return .{ .v = try l.add(.{ .op = .frame, .ty = l.ptr, .imm = 0 }) };
        // On x86 msvc.sig knows it.
        if (eql(u8, name, "_AddressOfReturnAddress") and c.isArm()) return c.fail(name);
        if (eql(u8, name, "_alloca")) return .{ .v = try l.allocate(try c.as(0, l.ptr, false), 16) };
        if (eql(u8, name, "__ud2")) {
            try l.stop(.trap);
            return .none;
        }
        if (eql(u8, name, "__fastfail")) {
            const v = try c.as(0, .i32, false);
            _ = try l.blob(if (c.isArm()) "\tbrk #0xf003\n" else "\tint $0x29\n", &.{.{ v, Loc.gp(if (c.isArm()) 0 else 1) }}, .{ .noreturn_ = true });
            return .none;
        }
        return if (c.isArm()) c.ofArm(name) else c.ofX86(name);
    }
    fn ofX86(c: *Call, name: []const u8) Error!?Value {
        const l = c.l;
        if (isOne(name, &.{ "__rdtsc", "_xgetbv" })) {
            const what = if (name[2] == 'r') "\trdtsc\n" else "\txgetbv\n";
            // The result is in edx and eax.
            const text = if (c.is64()) try l.m.fmtText("{s}\tshlq $32, %rdx\n\torq %rdx, %rax\n", .{what}) else what;
            const o: Lower.Blob = .{ .gp = 1 << 2, .ret = .{ .{ .ty = .i64, .loc = Loc.gp(0) }, .{} } };
            if (name[2] == 'r') return .{ .v = (try l.blob(text, &.{}, o))[0] };
            return .{ .v = (try l.blob(text, &.{.{ try c.as(0, .i32, false), Loc.gp(1) }}, o))[0] };
        }
        if (isOne(name, &.{ "__cpuid", "__cpuidex" })) {
            const to = try c.arg(0);
            const leaf = try c.as(1, .i32, false);
            const part = if (name.len == 9) try c.as(2, .i32, false) else try l.con(.i32, 0);
            _ = try l.blob(if (c.is64()) "\tcpuid\n\tmovl %eax, (%rsi)\n\tmovl %ebx, 4(%rsi)\n\tmovl %ecx, 8(%rsi)\n\tmovl %edx, 12(%rsi)\n" else "\tcpuid\n\tmovl %eax, (%esi)\n\tmovl %ebx, 4(%esi)\n\tmovl %ecx, 8(%esi)\n\tmovl %edx, 12(%esi)\n", &.{ .{ to, Loc.gp(6) }, .{ leaf, Loc.gp(0) }, .{ part, Loc.gp(1) } }, .{ .gp = 0xf });
            l.touch(Loc.gp(3));
            return .none;
        }
        const letters = "bwdq";
        for ([_][]const u8{ "__movs", "__stos" }, 0..) |x, k| if (cut(u8, name, x)) |unit_| {
            const size = if (unit_.len == 1) std.mem.indexOfScalar(u8, letters, unit_[0]) orelse return null else return null;
            if (size == 3 and !c.is64()) return null;
            const to = try c.arg(0);
            const from = if (k == 0) try c.arg(1) else try c.as(1, .int(@as(u32, 1) << @intCast(size)), false);
            const n = try c.as(2, l.ptr, false);
            _ = try l.blob(try l.m.fmtText("\trep {s}{c}\n", .{ if (k == 0) "movs" else "stos", "bwlq"[size] }), &.{ .{ to, Loc.gp(7) }, .{ from, Loc.gp(if (k == 0) 6 else 0) }, .{ n, Loc.gp(1) } }, .{ .gp = (1 << 7) | (1 << 6) | (1 << 1) });
            l.touch(Loc.gp(6));
            return .none;
        };
        return null;
    }
    fn ofArm(c: *Call, name: []const u8) Error!?Value {
        const l = c.l;
        if (isOne(name, &.{ "__dmb", "__dsb", "__isb" })) {
            _ = try l.blob(try l.m.fmtText("\t{s} #{d}\n", .{ name[2..], try c.number(0) & 15 }), &.{}, .{});
            return .none;
        }
        if (eql(u8, name, "__prefetch")) {
            _ = try c.arg(0);
            return .none;
        }
        if (eql(u8, name, "__getReg")) {
            const n = try c.number(0);
            if (n > 31) return c.fail("a register of this number");
            const text = if (n == 31) "\tmov x0, sp\n" else try l.m.fmtText("\tmov x0, x{d}\n", .{n});
            return .{ .v = (try l.blob(text, &.{}, .{ .ret = .{ .{ .ty = .i64, .loc = Loc.gp(0) }, .{} } }))[0] };
        }
        const reads = eql(u8, name, "_ReadStatusReg");
        if (reads or eql(u8, name, "_WriteStatusReg")) {
            const n = try c.number(0);
            const reg = try l.m.fmtText("s{d}_{d}_c{d}_c{d}_{d}", .{ 2 | ((n >> 14) & 1), (n >> 11) & 7, (n >> 7) & 15, (n >> 3) & 15, n & 7 });
            if (reads) return .{ .v = (try l.blob(try l.m.fmtText("\tmrs x0, {s}\n", .{reg}), &.{}, .{ .ret = .{ .{ .ty = .i64, .loc = Loc.gp(0) }, .{} } }))[0] };
            _ = try l.blob(try l.m.fmtText("\tmsr {s}, x0\n", .{reg}), &.{.{ try c.as(1, .i64, true), Loc.gp(0) }}, .{});
            return .none;
        }
        return null;
    }
};

fn sizeOf(width: []const u8) ?Ty {
    return if (eql(u8, width, "8")) .i8 else if (eql(u8, width, "16")) .i16 else if (eql(u8, width, "64")) .i64 else null;
}
fn isOne(name: []const u8, list: []const []const u8) bool {
    for (list) |x| if (eql(u8, x, name)) return true;
    return false;
}
