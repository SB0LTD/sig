//! Native executable regression for aarch64-sb0 error unions of optionals (`error{..}!?T`),
//! optionals of error unions (`?(error{..}!T)`) and the values that merge them.
//!
//! RAMSQL's executor returns `Error!?List` (`List` is two `u32`) from an if-expression that mixes
//! `null` and an error:
//!
//!     self.groupAdd(p, &ctx, &groups) catch |err| return if (groups.full) null else err;
//!     return self.groupsRows(p, &groups, outer) catch |err| if (err == error.WorkspaceCapacity) null else err;
//!
//! The merged value is a block result whose parts are the registers of the return value
//! (x0 = bytes 0..8, x1 = bytes 8..14), while each operand of the merge (a constant `null`, a
//! wrapped error, a wrapped payload) is split by its type: payload, has-value flag, error. The second
//! register covers the flag, the padding after it and the error, which is no single part of the
//! operand, and the compiler stopped with `Value.FieldPartIterator.only(error{...}!?List)`.
//!
//! Every shape below is instantiated for payloads of 1 to 24 bytes (so the error union is returned in
//! one register, in two, or through memory) and run for every outcome: a payload, each error, null.
//! The payload, the has-value flag and the error are all checked, with sentinels around stored values.
//!
//! The probe also covers the two other faults that RAMSQL's SB0 images met behind that error: a value
//! returned whole in one register while a later read takes one of its parts (`earlyReturn`), and
//! optionals and structs passed by reference (`joinFrom`, see "values passed by reference").
//!
//! Build with -target aarch64-sb0 --script test/sb0_runner.ld and boot on QEMU virt.
//! Success is the runtime marker SB0-EU-OPT-PASS; every mismatch prints
//! SB0-EU-OPT-FAIL <payload> <shape> and the PASS marker is then withheld.
const builtin = @import("builtin");
pub const panic = @import("std").debug.no_panic;
comptime {
    if (builtin.mode == .safe) {
        @export(&testMemcpy, .{ .name = "memcpy" });
        @export(&testMemset, .{ .name = "memset" });
    }
}
fn testMemcpy(destination: [*]u8, source: [*]const u8, count: usize) callconv(.c) [*]u8 {
    const out: [*]volatile u8 = @ptrCast(destination);
    const input: [*]const volatile u8 = @ptrCast(source);
    var index: usize = 0;
    while (index < count) : (index += 1) out[index] = input[index];
    // x2 is caller-clobbered: callers must not depend on it surviving the call.
    asm volatile ("mov x2, #0x1357" ::: .{ .x2 = true });
    return destination;
}
fn testMemset(destination: [*]u8, value: c_int, count: usize) callconv(.c) [*]u8 {
    const out: [*]volatile u8 = @ptrCast(destination);
    var index: usize = 0;
    while (index < count) : (index += 1) out[index] = @truncate(@as(c_uint, @bitCast(value)));
    asm volatile ("mov x2, #0x1357" ::: .{ .x2 = true });
    return destination;
}

extern var __bss_start: u8;
extern var __bss_end: u8;
fn write(bytes: []const u8) void {
    const flags: *volatile u32 = @ptrFromInt(0x09000018);
    const data: *volatile u32 = @ptrFromInt(0x09000000);
    for (bytes) |byte| {
        while (flags.* & 32 != 0) {}
        data.* = byte;
    }
}
fn park() noreturn {
    while (true) asm volatile ("wfe");
}
var failures: u32 = 0;
/// Report one mismatch and keep going, so a run lists every failing case (the first 48 by name).
noinline fn fail(name: []const u8) void {
    failures += 1;
    if (failures > 48) return;
    write("SB0-EU-OPT-FAIL ");
    write(name);
    write("\n");
}

const Error = error{ A, B };
const Kind = enum(u8) { some, err_a, err_b, none };

/// What a source does for `sel`: 0 and 3 give a payload, 1 gives error.A, 2 gives error.B.
/// Sources that can return null return it for 3.
fn kindOf(sel: u32, null_for_three: bool) Kind {
    return switch (sel & 3) {
        0 => .some,
        1 => .err_a,
        2 => .err_b,
        else => if (null_for_three) .none else .some,
    };
}
/// The outcome of `source catch |err| if (full) null else err`.
fn orNull(kind: Kind, full: bool) Kind {
    return switch (kind) {
        .err_a, .err_b => if (full) .none else kind,
        .some, .none => kind,
    };
}

var counter: u32 = 0;
noinline fn add(sel: u32) Error!void {
    if (sel & 3 == 1) return error.A;
    if (sel & 3 == 2) return error.B;
    counter +%= 1;
}

const pre_sentinel: u32 = 0x1122_3344;
const post_sentinel: u32 = 0x5566_7788;

fn Shapes(comptime P: type) type {
    return struct {
        const T = P.T;
        const Wrapped = struct { pre: u32, r: Error!?T, post: u32 };
        const Small = struct { r: ?T, tail: u32 };
        var slot: Error!?T = null;
        var opt_slot: ?Error!T = null;

        // ---- sources: plain statements, every value comes back through the call ABI ----
        noinline fn rows(sel: u32) Error!T {
            if (sel & 3 == 1) return error.A;
            if (sel & 3 == 2) return error.B;
            return P.make(sel);
        }
        noinline fn rowsOpt(sel: u32) Error!?T {
            if (sel & 3 == 1) return error.A;
            if (sel & 3 == 2) return error.B;
            if (sel & 3 == 3) return null;
            return P.make(sel);
        }
        noinline fn identity(value: Error!?T) Error!?T {
            return value;
        }

        // ---- error!?T built by an expression that mixes null, an error and a payload ----
        /// RAMSQL spelling 1.
        noinline fn catchReturnIf(sel: u32, full: bool) Error!?T {
            add(sel) catch |err| return if (full) null else err;
            return P.make(sel);
        }
        /// RAMSQL spelling 2.
        noinline fn returnCatchIf(sel: u32) Error!?T {
            return rows(sel) catch |err| if (err == error.A) null else err;
        }
        /// Spelling 1 in a loop, as `classOrdered` and `sinkGroup` have it.
        noinline fn loopCatch(sel: u32, full: bool) Error!?T {
            var index: u32 = 0;
            while (index < 3) : (index += 1) {
                add(if (index == 2) sel else 0) catch |err| return if (full) null else err;
            }
            return P.make(sel);
        }
        /// Null is also a success.
        noinline fn nullSuccess(sel: u32, full: bool) Error!?T {
            add(sel) catch |err| return if (full) null else err;
            if (sel & 3 == 3) return null;
            return P.make(sel);
        }
        /// The payload comes from a call.
        noinline fn payloadCall(sel: u32, full: bool) Error!?T {
            add(sel) catch |err| return if (full) null else err;
            return try rows(sel);
        }
        /// The if is inside a catch block that returns.
        noinline fn catchBlock(sel: u32, full: bool) Error!?T {
            const value = rows(sel) catch |err| {
                counter +%= 1;
                return if (full) null else err;
            };
            return value;
        }
        /// A switch instead of an if.
        noinline fn switchForm(sel: u32) Error!?T {
            return rows(sel) catch |err| switch (err) {
                error.A => null,
                error.B => err,
            };
        }
        /// A switch that yields all three.
        noinline fn switchAll(sel: u32) Error!?T {
            return switch (sel & 3) {
                0 => P.make(sel),
                1 => error.A,
                2 => error.B,
                else => null,
            };
        }
        /// The error union comes back through a `try` in the caller.
        noinline fn throughTry(sel: u32) Error!?T {
            const value = try returnCatchIf(sel);
            return value;
        }
        /// The source already returns error!?T.
        noinline fn forwardOpt(sel: u32, full: bool) Error!?T {
            return rowsOpt(sel) catch |err| if (full) null else err;
        }
        /// The merged value is a local that is returned.
        noinline fn localConst(sel: u32, full: bool) Error!?T {
            const value: Error!?T = if (full) null else if (sel & 3 == 1) error.A else if (sel & 3 == 2) error.B else P.make(sel);
            return value;
        }
        /// The merged value is assigned to a variable.
        noinline fn localVar(sel: u32, full: bool) Error!?T {
            var value: Error!?T = P.make(sel +% 4);
            _ = &value;
            value = rows(sel) catch |err| if (full) null else err;
            return value;
        }
        /// The merged value is a call argument.
        noinline fn argPass(sel: u32, full: bool) Error!?T {
            return identity(rows(sel) catch |err| if (full) null else err);
        }
        /// The merged value is stored to a global and loaded back.
        noinline fn slotStore(sel: u32, full: bool) Error!?T {
            slot = rows(sel) catch |err| if (full) null else err;
            return slot;
        }
        /// The merged value is read (error, flag) before it is returned.
        noinline fn inspect(sel: u32, full: bool) Error!?T {
            const value: Error!?T = rows(sel) catch |err| if (full) null else err;
            if (value) |optional| {
                counter +%= if (optional != null) 1 else 2;
            } else |_| {
                counter +%= 3;
            }
            return value;
        }
        /// The merged value is returned early and read by its type further down. Instructions are
        /// selected last to first, so the read splits the value (payload, flag, error) before the
        /// `ret` asks for the return registers.
        noinline fn earlyReturn(sel: u32, full: bool) Error!?T {
            const value: Error!?T = rows(sel) catch |err| if (full) null else err;
            if (sel & 8 == 0) return value;
            if (value) |optional| {
                counter +%= if (optional != null) 1 else 2;
            } else |_| {
                counter +%= 3;
            }
            return error.B;
        }
        /// A merged value is merged again into the returned value and read by its type afterwards:
        /// the copy into the return registers finds its source already split by type.
        noinline fn mergeTwice(sel: u32, full: bool) Error!?T {
            const first: Error!?T = rows(sel) catch |err| if (full) null else err;
            const second: Error!?T = if (sel & 8 == 0) first else rowsOpt(sel +% 1);
            if (first) |optional| {
                counter +%= if (optional != null) 1 else 2;
            } else |_| {
                counter +%= 3;
            }
            return second;
        }
        /// The merged value is carried around a loop in a variable.
        noinline fn loopCarried(sel: u32, full: bool) Error!?T {
            var result: Error!?T = null;
            var index: u32 = 0;
            while (index < 2) : (index += 1) {
                result = rows(sel +% index *% 4) catch |err| if (full) null else err;
            }
            return result;
        }
        /// An optional field of a small struct that comes back by value.
        noinline fn makeSmall(sel: u32, full: bool) Small {
            return .{ .r = if (full) null else P.make(sel), .tail = sel ^ 0x5a5a_5a5a };
        }
        noinline fn smallField(sel: u32, full: bool) ?T {
            const small = makeSmall(sel, full);
            if (small.tail != sel ^ 0x5a5a_5a5a) fail(P.name ++ " smallField tail");
            return small.r;
        }
        /// The same field read from the call result itself, not from a copy in memory.
        noinline fn smallFieldDirect(sel: u32, full: bool) ?T {
            return makeSmall(sel, full).r;
        }
        noinline fn smallTailDirect(sel: u32, full: bool) u32 {
            return makeSmall(sel, full).tail;
        }
        /// The merged value is consumed where it is made: no return, no argument.
        noinline fn consumeLocal(sel: u32, full: bool) u32 {
            const value: Error!?T = rows(sel) catch |err| if (full) null else err;
            if (value) |optional| {
                if (optional) |payload| return if (P.eql(payload, P.make(sel))) 100 else 101;
                return 1;
            } else |err| return switch (err) {
                error.A => 10,
                error.B => 20,
            };
        }
        /// The merged value is written through a pointer.
        noinline fn outParam(out: *Error!?T, sel: u32, full: bool) void {
            out.* = rows(sel) catch |err| if (full) null else err;
        }
        /// The merged value is a field between two others.
        noinline fn fieldStore(wrapped: *Wrapped, sel: u32, full: bool) void {
            wrapped.r = forwardOpt(sel, full) catch |err| if (err == error.B) null else err;
        }

        // ---- ?(error!T), ?T and error!T merged the same way ----
        noinline fn optOfErrorUnion(sel: u32, full: bool) ?Error!T {
            return if (full) null else rows(sel);
        }
        noinline fn optOfErrorUnionMixed(sel: u32) ?Error!T {
            return if (sel & 3 == 3) null else if (sel & 3 == 1) error.A else if (sel & 3 == 2) error.B else P.make(sel);
        }
        noinline fn optOfErrorUnionSlot(sel: u32, full: bool) ?Error!T {
            opt_slot = if (full) null else rows(sel);
            return opt_slot;
        }
        noinline fn optionalIf(sel: u32, full: bool) ?T {
            return if (full) null else P.make(sel);
        }
        noinline fn optionalCatch(sel: u32) ?T {
            return rows(sel) catch null;
        }
        noinline fn errorUnionIf(sel: u32, full: bool) Error!T {
            return if (full) error.B else rows(sel) catch |err| if (err == error.A) P.make(sel +% 8) else err;
        }

        // ---- checks ----
        noinline fn expectEu(comptime name: []const u8, actual: Error!?T, kind: Kind, sel: u32) void {
            const ok = if (actual) |optional|
                (if (optional) |payload| kind == .some and P.eql(payload, P.make(sel)) else kind == .none)
            else |err| switch (err) {
                error.A => kind == .err_a,
                error.B => kind == .err_b,
            };
            if (!ok) fail(P.name ++ " " ++ name);
        }
        noinline fn expectOptEu(comptime name: []const u8, actual: ?Error!T, kind: Kind, sel: u32) void {
            const ok = if (actual) |error_union|
                (if (error_union) |payload| kind == .some and P.eql(payload, P.make(sel)) else |err| switch (err) {
                    error.A => kind == .err_a,
                    error.B => kind == .err_b,
                })
            else
                kind == .none;
            if (!ok) fail(P.name ++ " " ++ name);
        }

        fn check(sel: u32, full: bool) void {
            const plain = kindOf(sel, false);
            const with_null = kindOf(sel, true);
            expectEu("rowsOpt", rowsOpt(sel), with_null, sel);
            expectEu("identity", identity(rowsOpt(sel)), with_null, sel);
            expectEu("catchReturnIf", catchReturnIf(sel, full), orNull(plain, full), sel);
            expectEu("returnCatchIf", returnCatchIf(sel), if (plain == .err_a) .none else plain, sel);
            expectEu("loopCatch", loopCatch(sel, full), orNull(plain, full), sel);
            expectEu("nullSuccess", nullSuccess(sel, full), orNull(with_null, full), sel);
            expectEu("payloadCall", payloadCall(sel, full), orNull(plain, full), sel);
            expectEu("catchBlock", catchBlock(sel, full), orNull(plain, full), sel);
            expectEu("switchForm", switchForm(sel), if (plain == .err_a) .none else plain, sel);
            expectEu("switchAll", switchAll(sel), with_null, sel);
            expectEu("throughTry", throughTry(sel), if (plain == .err_a) .none else plain, sel);
            expectEu("forwardOpt", forwardOpt(sel, full), orNull(with_null, full), sel);
            expectEu("localConst", localConst(sel, full), if (full) .none else plain, sel);
            expectEu("localVar", localVar(sel, full), orNull(plain, full), sel);
            expectEu("argPass", argPass(sel, full), orNull(plain, full), sel);
            expectEu("slotStore", slotStore(sel, full), orNull(plain, full), sel);
            expectEu("slotStore slot", slot, orNull(plain, full), sel);
            expectEu("inspect", inspect(sel, full), orNull(plain, full), sel);
            expectEu("earlyReturn", earlyReturn(sel, full), if (sel & 8 == 0) orNull(plain, full) else .err_b, sel);
            if (sel & 8 == 0)
                expectEu("mergeTwice", mergeTwice(sel, full), orNull(plain, full), sel)
            else
                expectEu("mergeTwice other", mergeTwice(sel, full), kindOf(sel +% 1, true), sel +% 1);
            expectEu("loopCarried", loopCarried(sel, full), orNull(plain, full), sel +% 4);
            if (smallField(sel, full)) |payload| {
                if (full or !P.eql(payload, P.make(sel))) fail(P.name ++ " smallField");
            } else if (!full) fail(P.name ++ " smallField null");
            if (smallFieldDirect(sel, full)) |payload| {
                if (full or !P.eql(payload, P.make(sel))) fail(P.name ++ " smallFieldDirect");
            } else if (!full) fail(P.name ++ " smallFieldDirect null");
            if (smallTailDirect(sel, full) != sel ^ 0x5a5a_5a5a) fail(P.name ++ " smallTailDirect");
            const consumed: u32 = switch (orNull(plain, full)) {
                .some => 100,
                .none => 1,
                .err_a => 10,
                .err_b => 20,
            };
            if (consumeLocal(sel, full) != consumed) fail(P.name ++ " consumeLocal");

            var out: Error!?T = error.B;
            outParam(&out, sel, full);
            expectEu("outParam", out, orNull(plain, full), sel);

            var wrapped: Wrapped = .{ .pre = pre_sentinel, .r = error.A, .post = post_sentinel };
            fieldStore(&wrapped, sel, full);
            const stored = orNull(with_null, full);
            expectEu("fieldStore", wrapped.r, if (stored == .err_b) .none else stored, sel);
            if (wrapped.pre != pre_sentinel or wrapped.post != post_sentinel) fail(P.name ++ " fieldStore sentinels");

            expectOptEu("optOfErrorUnion", optOfErrorUnion(sel, full), if (full) .none else plain, sel);
            expectOptEu("optOfErrorUnionMixed", optOfErrorUnionMixed(sel), with_null, sel);
            expectOptEu("optOfErrorUnionSlot", optOfErrorUnionSlot(sel, full), if (full) .none else plain, sel);
            expectOptEu("optOfErrorUnionSlot slot", opt_slot, if (full) .none else plain, sel);

            if (optionalIf(sel, full)) |payload| {
                if (full or !P.eql(payload, P.make(sel))) fail(P.name ++ " optionalIf");
            } else if (!full) fail(P.name ++ " optionalIf null");
            if (optionalCatch(sel)) |payload| {
                if (plain != .some or !P.eql(payload, P.make(sel))) fail(P.name ++ " optionalCatch");
            } else if (plain == .some) fail(P.name ++ " optionalCatch null");
            if (errorUnionIf(sel, full)) |payload| {
                const expected = if (plain == .err_a) P.make(sel +% 8) else P.make(sel);
                if (full or plain == .err_b or !P.eql(payload, expected)) fail(P.name ++ " errorUnionIf");
            } else |err| {
                if (err != error.B or !(full or plain == .err_b)) fail(P.name ++ " errorUnionIf error");
            }
        }
    };
}

// ---- payloads ----
fn mix(sel: u32, salt: u64) u64 {
    return (@as(u64, sel) +% salt) *% 0x9e37_79b9_7f4a_7c15 +% 0x0123_4567_89ab_cdef;
}
fn Int(comptime I: type, comptime label: []const u8) type {
    return struct {
        const name = label;
        const T = I;
        fn make(sel: u32) T {
            return @truncate(mix(sel, 1) >> 13);
        }
        fn eql(a: T, b: T) bool {
            return a == b;
        }
    };
}
const Bool = struct {
    const name = "bool";
    const T = bool;
    fn make(sel: u32) T {
        return sel & 4 != 0;
    }
    fn eql(a: T, b: T) bool {
        return a == b;
    }
};
/// RAMSQL's `List`: 8 bytes, `error!?List` is 16 bytes in x0 and x1.
const List = struct {
    const name = "List";
    const T = struct { start: u32 = 0, count: u32 = 0 };
    fn make(sel: u32) T {
        return .{ .start = @truncate(mix(sel, 2)), .count = @truncate(mix(sel, 3) >> 20) };
    }
    fn eql(a: T, b: T) bool {
        return a.start == b.start and a.count == b.count;
    }
};
/// 3 bytes, alignment 1: the error comes first in the error union.
const Bytes3 = struct {
    const name = "Bytes3";
    const T = struct { a: u8, b: u8, c: u8 };
    fn make(sel: u32) T {
        return .{ .a = @truncate(mix(sel, 4)), .b = @truncate(mix(sel, 5) >> 9), .c = @truncate(mix(sel, 6) >> 17) };
    }
    fn eql(a: T, b: T) bool {
        return a.a == b.a and a.b == b.b and a.c == b.c;
    }
};
/// 4 bytes: `error!?Pair16` is 8 bytes, one register.
const Pair16 = struct {
    const name = "Pair16";
    const T = struct { a: u16, b: u16 };
    fn make(sel: u32) T {
        return .{ .a = @truncate(mix(sel, 7)), .b = @truncate(mix(sel, 8) >> 11) };
    }
    fn eql(a: T, b: T) bool {
        return a.a == b.a and a.b == b.b;
    }
};
/// 8 bytes with padding after the last field.
const Padded = struct {
    const name = "Padded";
    const T = struct { a: u32, b: u8 };
    fn make(sel: u32) T {
        return .{ .a = @truncate(mix(sel, 9)), .b = @truncate(mix(sel, 10) >> 5) };
    }
    fn eql(a: T, b: T) bool {
        return a.a == b.a and a.b == b.b;
    }
};
/// 12 bytes: `?Triple` is 16 bytes with the flag at byte 12, `error!?Triple` is 20 bytes in memory.
const Triple = struct {
    const name = "Triple";
    const T = struct { a: u32, b: u32, c: u32 };
    fn make(sel: u32) T {
        return .{ .a = @truncate(mix(sel, 11)), .b = @truncate(mix(sel, 12) >> 7), .c = @truncate(mix(sel, 13) >> 19) };
    }
    fn eql(a: T, b: T) bool {
        return a.a == b.a and a.b == b.b and a.c == b.c;
    }
};
/// Two machine words: `?Words` is 24 bytes, `error!?Words` is 32 bytes in memory.
const Words = struct {
    const name = "Words";
    const T = struct { start: u64, count: u64 };
    fn make(sel: u32) T {
        return .{ .start = mix(sel, 14), .count = mix(sel, 15) };
    }
    fn eql(a: T, b: T) bool {
        return a.start == b.start and a.count == b.count;
    }
};
/// Three machine words.
const Words3 = struct {
    const name = "Words3";
    const T = struct { a: u64, b: u64, c: u64 };
    fn make(sel: u32) T {
        return .{ .a = mix(sel, 16), .b = mix(sel, 17), .c = mix(sel, 18) };
    }
    fn eql(a: T, b: T) bool {
        return a.a == b.a and a.b == b.b and a.c == b.c;
    }
};
/// 8 bytes, alignment 2: `?Quad16` is 10 bytes, `error!?Quad16` is 12 bytes in x0 and x1.
const Quad16 = struct {
    const name = "Quad16";
    const T = struct { a: u16, b: u16, c: u16, d: u16 };
    fn make(sel: u32) T {
        return .{ .a = @truncate(mix(sel, 19)), .b = @truncate(mix(sel, 20) >> 9), .c = @truncate(mix(sel, 21) >> 18), .d = @truncate(mix(sel, 22) >> 27) };
    }
    fn eql(a: T, b: T) bool {
        return a.a == b.a and a.b == b.b and a.c == b.c and a.d == b.d;
    }
};
/// 6 bytes, alignment 2: `?Six` is 8 bytes, `error!?Six` is 10 bytes in x0 and x1.
const Six = struct {
    const name = "Six";
    const T = struct { a: u16, b: u16, c: u16 };
    fn make(sel: u32) T {
        return .{ .a = @truncate(mix(sel, 23)), .b = @truncate(mix(sel, 24) >> 9), .c = @truncate(mix(sel, 25) >> 18) };
    }
    fn eql(a: T, b: T) bool {
        return a.a == b.a and a.b == b.b and a.c == b.c;
    }
};
/// Byte arrays have alignment 1, so the error comes first and the payload starts at byte 2:
/// `error!?[7]u8` is 10 bytes and `error!?[8]u8` is 11, and the payload crosses from x0 into x1.
fn Bytes(comptime len: usize, comptime label: []const u8) type {
    return struct {
        const name = label;
        const T = [len]u8;
        fn make(sel: u32) T {
            var out: T = undefined;
            for (&out, 0..) |*byte, index| byte.* = @truncate(mix(sel, 26 + index) >> 11);
            return out;
        }
        fn eql(a: T, b: T) bool {
            for (a, b) |x, y| if (x != y) return false;
            return true;
        }
    };
}
/// A tagged union of 8 bytes.
const Tagged = struct {
    const name = "Tagged";
    const T = union(enum) { a: u32, b: u16 };
    fn make(sel: u32) T {
        return if (sel & 4 != 0) .{ .a = @truncate(mix(sel, 40)) } else .{ .b = @truncate(mix(sel, 41) >> 7) };
    }
    fn eql(a: T, b: T) bool {
        return switch (a) {
            .a => |x| b == .a and b.a == x,
            .b => |x| b == .b and b.b == x,
        };
    }
};
fn Float(comptime F: type, comptime label: []const u8) type {
    return struct {
        const name = label;
        const T = F;
        const Bits = if (F == f32) u32 else u64;
        fn make(sel: u32) T {
            return @bitCast(@as(Bits, @truncate(mix(sel, 42) >> 3)));
        }
        fn eql(a: T, b: T) bool {
            return @as(Bits, @bitCast(a)) == @as(Bits, @bitCast(b));
        }
    };
}
const text = "0123456789abcdefghijklmnopqrstuv";
/// A slice: the optional is the pointer being null.
const Slice = struct {
    const name = "Slice";
    const T = []const u8;
    fn make(sel: u32) T {
        const start = (sel >> 2) & 7;
        return text[start .. start + 1 + ((sel >> 5) & 15)];
    }
    fn eql(a: T, b: T) bool {
        return a.ptr == b.ptr and a.len == b.len;
    }
};
const cells = [_]u32{ 11, 22, 33, 44 };
/// A pointer: the optional is the pointer being null.
const Pointer = struct {
    const name = "Pointer";
    const T = *const u32;
    fn make(sel: u32) T {
        return &cells[(sel >> 2) & 3];
    }
    fn eql(a: T, b: T) bool {
        return a == b;
    }
};
const Color = struct {
    const name = "Color";
    const T = enum(u8) { red = 3, green = 40, blue = 200, black = 255 };
    fn make(sel: u32) T {
        return switch ((sel >> 2) & 3) {
            0 => .red,
            1 => .green,
            2 => .blue,
            else => .black,
        };
    }
    fn eql(a: T, b: T) bool {
        return a == b;
    }
};

// ---- values passed by reference ------------------------------------------------------
// An optional of more than 8 bytes, or a struct of more than 16, is passed as a pointer. RAMSQL's
// `joinFrom(self, p, outer, start: ?Tuples)` reads the has-value flag of `start` through that
// pointer after calls and again inside its loop over the join's stages. The flag was loaded through
// a scratch register that the pointer was left assigned to after the scratch was freed, so the loop
// read it through the stage's `*Source` instead: a null `start` looked present, every stage was
// skipped and each join returned one empty tuple. The address also lost its offset, so a field or
// payload that does not start the value was read from the value's first bytes (`payloadOr`).
const Tuples = struct { start: u32, count: u32, width: u32 };
/// Every byte is nonzero, so a flag read through a pointer to it reads "present".
const Source = struct { a: u64 = 0x1111_1111_1111_1111, b: u32 = 0x2222_2222, weight: u32 = 0xffff_ff01, c: u64 = 0x3333_3333_3333_3333, d: u64 = 0x4444_4444_4444_4444 };
var stage_calls: u32 = 0;
noinline fn stageRows(stage: usize) u32 {
    stage_calls +%= 1;
    return @intCast(stage * 3 + 1);
}
noinline fn joinFrom(base: u32, sources: []const Source, start: ?Tuples) Tuples {
    stage_calls +%= stageRows(7);
    var current: Tuples = start orelse .{ .start = base, .count = 1, .width = 0 };
    for (sources, 0..) |*source, stage| {
        if (start != null and stage < 2) continue;
        current.count +%= stageRows(stage) +% source.weight;
        current.width += 1;
    }
    return current;
}
noinline fn join(base: u32, sources: []const Source) Tuples {
    return joinFrom(base, sources, null);
}
/// 56 bytes, passed by reference: fields of more than 8 bytes at offsets other than 0.
const Wide = struct { a: u64, b: u64, name: []const u8, tail: Tuples, maybe: ?Tuples };
noinline fn nameOf(wide: Wide) []const u8 {
    return wide.name;
}
noinline fn tailOf(wide: Wide) Tuples {
    return wide.tail;
}
noinline fn maybeOf(wide: Wide) ?Tuples {
    return wide.maybe;
}
noinline fn maybeCount(wide: Wide, sources: []const Source) u32 {
    var total: u32 = stageRows(1);
    for (sources, 0..) |*source, stage| {
        if (wide.maybe != null and stage == 0) continue;
        total +%= source.weight +% stageRows(stage);
    }
    return total;
}
/// 22 bytes, passed by reference, with the payload at byte 2 (a byte array has alignment 1, so the
/// error comes first). The address of the payload dropped its offset: the copy began at the error.
noinline fn payloadOr(value: Error![20]u8, fallback: u8) [20]u8 {
    return value catch @splat(fallback);
}
noinline fn hasTuples(value: ?Tuples) bool {
    return value != null;
}
noinline fn wrapTuples(value: ?Tuples, fail_with: ?Error) Error!?Tuples {
    if (fail_with) |err| return err;
    return value;
}
noinline fn elementOf(index: usize, array: [24]u8) u8 {
    return array[index];
}
fn checkByReference(base: u32) void {
    const sources = [_]Source{ .{}, .{ .weight = 5 }, .{ .weight = 7 }, .{ .weight = 11 } };
    var expected: Tuples = .{ .start = base, .count = 1, .width = 0 };
    for (sources, 0..) |source, stage| {
        expected.count +%= @as(u32, @intCast(stage * 3 + 1)) +% source.weight;
        expected.width += 1;
    }
    const all = join(base, &sources);
    if (all.start != expected.start or all.count != expected.count or all.width != expected.width) fail("joinFrom null start");
    const given: Tuples = .{ .start = base +% 9, .count = 40, .width = 2 };
    const rest = joinFrom(base, &sources, given);
    if (rest.start != base +% 9 or rest.count != 40 +% 7 +% 7 +% 10 +% 11 or rest.width != 4) fail("joinFrom given start");

    const wide: Wide = .{ .a = mix(base, 50), .b = mix(base, 51), .name = text[3..11], .tail = .{ .start = base, .count = ~base, .width = 77 }, .maybe = if (base & 16 != 0) given else null };
    const name = nameOf(wide);
    if (name.ptr != text[3..].ptr or name.len != 8) fail("by reference slice field");
    const tail = tailOf(wide);
    if (tail.start != base or tail.count != ~base or tail.width != 77) fail("by reference struct field");
    if (maybeOf(wide)) |maybe| {
        if (base & 16 == 0 or maybe.start != given.start or maybe.count != 40 or maybe.width != 2) fail("by reference optional field");
    } else if (base & 16 != 0) fail("by reference optional field null");
    var counted: u32 = 4;
    for (sources, 0..) |source, stage| {
        if (base & 16 != 0 and stage == 0) continue;
        counted +%= source.weight +% @as(u32, @intCast(stage * 3 + 1));
    }
    if (maybeCount(wide, &sources) != counted) fail("by reference optional flag in a loop");

    var bytes: [24]u8 = undefined;
    for (&bytes, 0..) |*byte, index| byte.* = @truncate(mix(base, 60 + index) >> 9);
    const payload: Error![20]u8 = if (base & 4 != 0) error.B else bytes[2..22].*;
    const unwrapped = payloadOr(payload, 0x5a);
    for (unwrapped, 0..) |byte, index| {
        if (byte != if (base & 4 != 0) 0x5a else bytes[2 + index]) {
            fail("by reference error union payload");
            break;
        }
    }
    if (hasTuples(wide.maybe) != (base & 16 != 0) or !hasTuples(given) or hasTuples(null)) fail("by reference optional flag");
    if (wrapTuples(wide.maybe, null)) |wrapped| {
        if (wrapped) |tuples| {
            if (base & 16 == 0 or tuples.start != given.start or tuples.count != 40 or tuples.width != 2) fail("by reference optional wrapped");
        } else if (base & 16 != 0) fail("by reference optional wrapped null");
    } else |_| fail("by reference optional wrapped error");
    if (wrapTuples(given, error.A)) |_| fail("by reference optional wrapped missing error") else |err| {
        if (err != error.A) fail("by reference optional wrapped wrong error");
    }
    if (elementOf(base & 15, bytes) != bytes[base & 15] or elementOf(23, bytes) != bytes[23]) fail("by reference array element");
}

var seed_cell: u32 = 0;
noinline fn seed(value: u32) u32 {
    const cell: *volatile u32 = &seed_cell;
    cell.* = value;
    return cell.*;
}

pub export fn mainNative() callconv(.c) noreturn {
    const bytes: [*]u8 = @ptrCast(&__bss_start);
    const count = @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start);
    for (0..count) |i| bytes[i] = 0;
    for ([_]u32{ 0x0000_0010, 0x7654_3218, 0xffff_fff0, 0x0000_a5ac }) |base| {
        checkByReference(seed(base));
        var outcome: u32 = 0;
        while (outcome < 4) : (outcome += 1) {
            const sel = seed(base | outcome);
            for ([_]bool{ false, true }) |full| {
                inline for (.{
                    List,              Words,             Words3,            Triple,
                    Padded,            Pair16,            Bytes3,            Quad16,
                    Six,               Bytes(5, "Bytes5"), Bytes(7, "Bytes7"), Bytes(8, "Bytes8"),
                    Int(u8, "u8"),     Int(u16, "u16"),   Int(u32, "u32"),   Int(u64, "u64"),
                    Bool,              Slice,             Pointer,           Color,
                    Tagged,            Float(f32, "f32"), Float(f64, "f64"),
                }) |P| Shapes(P).check(sel, seed(@intFromBool(full)) != 0);
            }
        }
    }
    if (failures == 0) write("SB0-EU-OPT-PASS\n") else write("SB0-EU-OPT-FAIL mismatches\n");
    park();
}
// `_start` (stack, FP access, exception vectors, MMU and caches) is shared by every probe.
comptime {
    _ = @import("sb0_probe_boot.sig");
}
