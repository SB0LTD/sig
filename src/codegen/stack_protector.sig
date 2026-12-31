//! `-fstack-protector` in the self-hosted backends: which functions get a guard value between their
//! variables and the return address, checked before they return.
//!
//! The optimizer decides by what is left in memory, as LLVM's `sspstrong` does (`opt.protect`): any
//! array, or a variable whose address is used for anything but plain access. In the older backends a
//! function gets one if an array of at least `Module.stack_protector` bytes is on its stack, by
//! itself or inside of another variable.

const std = @import("std");
const Air = @import("../Air.sig");
const Module = @import("../Module.sig");
const Type = @import("../Type.sig");
const Zcu = @import("../Zcu.sig");
const canary = @import("../cfront/canary.sig");

pub const guard = canary.place;
pub const failure = canary.failure;
pub const fastFailure = canary.fastFailure;
pub const mixed = canary.mixed;

/// The register that `front.Sym.guard` leaves the value in, where instructions of the backend get it;
/// null: it is an ordinary variable for the optimizer.
pub fn register(target: *const std.Target) ?u8 {
    const own = target.cpu.arch == .x86_64 or target.cpu.arch.isAarch64();
    if (!own and guard(target) == .symbol) return null;
    return switch (target.cpu.arch) {
        .riscv64, .riscv64be => 10,
        .powerpc, .powerpc64, .powerpc64le => 3,
        .s390x => 2,
        .sparc, .sparc64 => 8,
        else => 0,
    };
}

/// Those instructions, for processors whose thread pointer is in a register of its own. They are as
/// long as `out` says.
pub fn code(target: *const std.Target, out: *[20]u8) ?[]const u8 {
    const off = switch (guard(target)) {
        .thread => |x| x,
        .symbol => return null,
    };
    const low: u32 = @as(u16, @bitCast(@as(i16, @intCast(off))));
    const word: u32 = switch (target.cpu.arch) {
        // ld a0, off(tp)
        .riscv64, .riscv64be => {
            std.mem.writeInt(u32, out[0..4], ((low & 0xfff) << 20) | 0x0002_3503, .little);
            return out[0..4];
        },
        // ld 3, off(13)
        .powerpc64, .powerpc64le => 0xe86d_0000 | low,
        // lwz 3, off(2)
        .powerpc => 0x8062_0000 | low,
        // ldx [%g7+off], %o0
        .sparc64 => 0xd059_e000 | (low & 0x1fff),
        // ld [%g7+off], %o0
        .sparc => 0xd001_e000 | (low & 0x1fff),
        .s390x => {
            out.* = .{
                0xb2, 0x4f, 0x00, 0x20, // ear %r2, %a0
                0xeb, 0x22, 0x00, 0x20, 0x00, 0x0d, // sllg %r2, %r2, 32
                0xb2, 0x4f, 0x00, 0x21, // ear %r2, %a1
                0xe3, 0x20, 0x20 | @as(u8, @intCast(low >> 8)), @truncate(low), 0x00, 0x04, // lg %r2, off(%r2)
            };
            return out;
        },
        else => return null,
    };
    std.mem.writeInt(u32, out[0..4], word, target.cpu.arch.endian());
    return out[0..4];
}

/// Whether `name`, a symbol that code generation refers to by name only, is a variable.
pub fn isVariable(name: []const u8) bool {
    for ([_][]const u8{ "__stack_chk_guard", "__guard_local", "__security_cookie", @import("coverage.sig").counters_name }) |variable| {
        if (std.mem.eql(u8, name, variable)) return true;
    }
    return false;
}

pub fn needed(zcu: *const Zcu, mod: *const Module, air: Air) bool {
    if (mod.stack_protector == 0) return false;
    return inBody(zcu, mod.stack_protector, &air, air.getMainBody());
}

/// Only what stands in a body counts: the list of instructions also keeps those that Sema gave up,
/// and nothing of them is defined.
fn inBody(zcu: *const Zcu, min_size: u32, air: *const Air, body: []const Air.Inst.Index) bool {
    const tags = air.instructions.items(.tag);
    const datas = air.instructions.items(.data);
    for (body) |inst| {
        const found = switch (tags[@backingInt(inst)]) {
            .alloc, .ret_ptr => holdsArray(datas[@backingInt(inst)].ty.childType(zcu), min_size, zcu),
            .block, .loop => inBody(zcu, min_size, air, air.unwrapBlock(inst).body),
            .dbg_inline_block => inBody(zcu, min_size, air, air.unwrapDbgBlock(inst).body),
            .@"try", .try_cold => inBody(zcu, min_size, air, air.unwrapTry(inst).else_body),
            .try_ptr, .try_ptr_cold => inBody(zcu, min_size, air, air.unwrapTryPtr(inst).else_body),
            .cond_br => found: {
                const x = air.unwrapCondBr(inst);
                break :found inBody(zcu, min_size, air, x.then_body) or inBody(zcu, min_size, air, x.else_body);
            },
            .switch_br, .loop_switch_br => found: {
                var it = air.unwrapSwitch(inst).iterateCases();
                while (it.next()) |case| if (inBody(zcu, min_size, air, case.body)) break :found true;
                break :found inBody(zcu, min_size, air, it.elseBody());
            },
            else => false,
        };
        if (found) return true;
    }
    return false;
}

pub const Holds = enum(u8) { value, array, buffer };
/// What of a variable a program may run over the end of; `large`: from this size on an array is a
/// `buffer`.
pub fn holds(ty: Type, large: u32, zcu: *const Zcu) Holds {
    if (holdsArray(ty, large, zcu)) return .buffer;
    return if (holdsArray(ty, 1, zcu)) .array else .value;
}

fn holdsArray(ty: Type, min_size: u32, zcu: *const Zcu) bool {
    switch (ty.zigTypeTag(zcu)) {
        .array => return ty.abiSize(zcu) >= min_size,
        .optional => return holdsArray(ty.optionalChild(zcu), min_size, zcu),
        .error_union => return holdsArray(ty.errorUnionPayload(zcu), min_size, zcu),
        .@"struct", .@"union" => {
            if (ty.abiSize(zcu) < min_size or ty.containerLayout(zcu) == .@"bitpack") return false;
            const ip = &zcu.intern_pool;
            const count = switch (ip.indexToKey(ty.toIntern())) {
                .union_type => ip.loadUnionType(ty.toIntern()).field_types.len,
                else => ty.structFieldCount(zcu),
            };
            for (0..count) |i| if (holdsArray(ty.fieldType(i, zcu), min_size, zcu)) return true;
            return false;
        },
        else => return false,
    }
}

test code {
    const Case = struct { []const u8, []const u8 };
    for ([_]Case{
        .{ "powerpc64le-linux-musl", "\xf0\x8f\x6d\xe8" },
        .{ "powerpc-linux-musl", "\x80\x62\x8f\xf8" },
        .{ "s390x-linux-musl", "\xb2\x4f\x00\x20\xeb\x22\x00\x20\x00\x0d\xb2\x4f\x00\x21\xe3\x20\x20\x28\x00\x04" },
        .{ "sparc64-linux-gnu", "\xd0\x59\xe0\x28" },
        .{ "sparc-linux-gnu", "\xd0\x01\xe0\x14" },
        .{ "riscv64-linux-android", "\x03\x35\x82\xfe" },
    }) |c| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var diags: std.sig.system.ResolveTargetDiagnostics = .none;
        const target = try std.sig.system.resolveTargetQuery(std.testing.io, arena.allocator(), try .parse(.{ .arch_os_abi = c[0] }), &diags);
        var buf: [20]u8 = undefined;
        try std.testing.expectEqualStrings(c[1], code(&target, &buf).?);
    }
}
