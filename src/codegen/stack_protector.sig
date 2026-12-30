//! `-fstack-protector` in the self-hosted backends: which functions get a guard value between their
//! variables and the return address, checked before they return.
//!
//! A function gets one if an array of at least `Module.stack_protector` bytes is on its stack, by
//! itself or inside of another variable. (LLVM's `sspstrong` also takes every function where the
//! address of a variable is used for anything but plain access.)

const std = @import("std");
const Air = @import("../Air.sig");
const Module = @import("../Module.sig");
const Type = @import("../Type.sig");
const Zcu = @import("../Zcu.sig");

/// Where the value is that a function keeps in its frame.
pub const Guard = union(enum) {
    /// At this offset from the thread pointer (`fs` on x86-64, `gs` on 32-bit x86).
    thread: u12,
    /// In a variable of the C library or of compiler_rt.
    symbol: [:0]const u8,
};

pub fn guard(target: *const std.Target) Guard {
    return switch (target.os.tag) {
        .linux => if (target.cpu.arch == .x86) .{ .thread = 0x14 } else if (target.cpu.arch == .x86_64 or (target.cpu.arch == .aarch64 and target.abi.isAndroid())) .{ .thread = 0x28 } else .{ .symbol = "__stack_chk_guard" },
        .openbsd => .{ .symbol = "__guard_local" },
        .windows => if (target.abi == .msvc) .{ .symbol = "__security_cookie" } else .{ .symbol = "__stack_chk_guard" },
        else => .{ .symbol = "__stack_chk_guard" },
    };
}

/// Called when the value in the frame has changed. It does not return.
pub const Failure = struct {
    name: [:0]const u8,
    argument: enum {
        none,
        /// What was in the frame.
        value,
        /// A string for the message.
        text,
    } = .none,
};

pub fn failure(target: *const std.Target) Failure {
    return switch (target.os.tag) {
        .openbsd => .{ .name = "__stack_smash_handler", .argument = .text },
        .windows => if (target.abi == .msvc)
            .{ .name = "__security_check_cookie", .argument = .value }
        else
            .{ .name = "__stack_chk_fail" },
        else => .{ .name = "__stack_chk_fail" },
    };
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
