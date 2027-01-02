//! The stack protector, as systems have it: where the value is that only the program knows, and
//! what is called when the one in a frame has changed. For C and C++ (protect.sig) and for
//! Sig (codegen/stack_protector.sig); the pass itself is `opt.protect`.

const std = @import("std");

/// Where the value is that a function keeps in its frame.
pub const Place = union(enum) {
    /// So many bytes from the thread pointer: `fs` on x86-64, `gs` on 32-bit x86, `tpidr_el0`, `tp`,
    /// r13 or r2 on PowerPC, the access registers on z/Architecture, %g7 on SPARC.
    thread: i32,
    /// In a variable of the C library or of compiler_rt.
    symbol: [:0]const u8,
};

pub fn place(target: *const std.Target) Place {
    const android = target.abi.isAndroid();
    const wide = target.ptrBitWidth() == 64;
    switch (target.os.tag) {
        .linux => switch (target.cpu.arch) {
            .x86_64 => return .{ .thread = if (wide) 0x28 else 0x18 },
            .x86 => return .{ .thread = 0x14 },
            .aarch64, .aarch64be => if (android) return .{ .thread = 0x28 },
            // Below what the thread's variables begin at.
            .riscv64, .riscv64be => if (android) return .{ .thread = -0x18 },
            .powerpc64, .powerpc64le => return .{ .thread = -0x7010 },
            .powerpc, .powerpcle => return .{ .thread = -0x7008 },
            .s390x, .sparc64 => return .{ .thread = 0x28 },
            .sparc => return .{ .thread = 0x14 },
            else => {},
        },
        .fuchsia => switch (target.cpu.arch) {
            .x86_64 => return .{ .thread = 0x10 },
            .aarch64, .riscv64 => return .{ .thread = -0x10 },
            else => {},
        },
        .openbsd => return .{ .symbol = "__guard_local" },
        .windows => if (target.abi == .msvc) return .{ .symbol = "__security_cookie" },
        else => {},
    }
    return .{ .symbol = "__stack_chk_guard" };
}
/// The value in the frame is that one mixed with the address of the frame.
pub fn mixed(target: *const std.Target) bool {
    return target.os.tag == .windows and target.abi == .msvc;
}
/// Every program and every library has a variable of its own: no table leads to it.
pub fn isOwn(target: *const std.Target) bool {
    return target.os.tag == .openbsd or target.ofmt == .coff or target.cpu.arch.isWasm();
}

/// Microsoft's check for 32-bit x86 takes the value in ecx (register 1), as fastcall functions do:
/// its name in object files. Null: an ordinary C function.
pub fn fastFailure(target: *const std.Target) ?[:0]const u8 {
    return if (target.cpu.arch == .x86 and mixed(target)) "@__security_check_cookie@4" else null;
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

test "where the value is" {
    const Case = struct { []const u8, Place };
    for ([_]Case{
        .{ "x86_64-linux-gnu", .{ .thread = 0x28 } },
        .{ "x86_64-linux-gnux32", .{ .thread = 0x18 } },
        .{ "x86-linux-musl", .{ .thread = 0x14 } },
        .{ "aarch64-linux-android", .{ .thread = 0x28 } },
        .{ "aarch64-linux-musl", .{ .symbol = "__stack_chk_guard" } },
        .{ "powerpc64le-linux-gnu", .{ .thread = -0x7010 } },
        .{ "s390x-linux-gnu", .{ .thread = 0x28 } },
        .{ "sparc-linux-gnu", .{ .thread = 0x14 } },
        .{ "arm-linux-gnueabihf", .{ .symbol = "__stack_chk_guard" } },
        .{ "x86_64-windows-msvc", .{ .symbol = "__security_cookie" } },
        .{ "x86_64-windows-gnu", .{ .symbol = "__stack_chk_guard" } },
        .{ "x86_64-openbsd", .{ .symbol = "__guard_local" } },
    }) |c| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var diags: std.sig.system.ResolveTargetDiagnostics = .none;
        const t = try std.sig.system.resolveTargetQuery(std.testing.io, arena.allocator(), try .parse(.{ .arch_os_abi = c[0] }), &diags);
        try std.testing.expectEqualDeep(c[1], place(&t));
    }
}
