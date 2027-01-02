//! 32-bit ARM. Programs for processors before version 7 do not know which instructions there are
//! for atomic operations and for the thread pointer. They call functions through pointers, which
//! `choose` sets at the start: the ones here, or those that the kernel has at fixed addresses.

const builtin = @import("builtin");
const thumb = builtin.cpu.arch.isThumb();
const internal = @import("../internal.sig");
const symbol = @import("../../c.sig").symbol;

/// The instructions are known when the program is made.
pub const v7 = builtin.cpu.has(.arm, .v7);

comptime {
    if (builtin.target.isMuslLibC() and builtin.cpu.arch.isArm()) {
        symbol(&__aeabi_read_tp, "__aeabi_read_tp");
        if (!v7) {
            symbol(&__a_cas_ptr, "__a_cas_ptr");
            symbol(&__a_barrier_ptr, "__a_barrier_ptr");
            symbol(&__a_gettp_ptr, "__a_gettp_ptr");
        }
    }
}

/// r0: what should be there, r1: the new value, r2: the address. Returns 0 if it was stored.
/// Only r0, r3, ip and the flags change.
pub var __a_cas_ptr: *const anyopaque = @ptrCast(&__a_cas_dummy);
pub var __a_barrier_ptr: *const anyopaque = @ptrCast(&__a_barrier_dummy);
/// Changes r0 only.
pub var __a_gettp_ptr: *const anyopaque = @ptrCast(&__a_gettp_cp15);

/// Compilers call it, and expect that only r0, ip, lr and the flags change.
pub fn __aeabi_read_tp() callconv(.naked) void {
    if (v7) asm volatile (
        \\ mrc p15, 0, r0, c13, c0, 3
        \\ bx lr
    ) else asm volatile (
        \\ ldr r0, 1f
        \\ add r0, r0, pc
        \\ ldr r0, [r0]
        \\2:
        \\ bx r0
        \\ .balign 4
        \\1:
        \\ .word __a_gettp_ptr - 2b
    );
}

// In ARM state the newer instructions are numbers, for compilers that refuse them by name.
const dmb_ish = if (thumb) ".inst.w 0xf3bf8f5b\n" else ".inst 0xf57ff05b\n";
/// ldrex r0, [r2]
const ldrex = if (thumb) "ldrex r0, [r2]\n" else ".inst 0xe1920f9f\n";
/// strexeq r0, r1, [r2]
const strexeq = if (thumb) "it eq\nstrexeq r0, r1, [r2]\n" else ".inst 0x01820f91\n";
const old_barrier = "mcr p15, 0, r0, c7, c10, 5\n";
const teq = if (thumb) "it eq\nteqeq r0, #1\n" else "teqeq r0, #1\n";

fn cas(comptime barrier: []const u8) []const u8 {
    return "mov r3, r0\n" ++ barrier ++
        "1:\n" ++ ldrex ++
        "subs r0, r3, r0\n" ++ strexeq ++ teq ++
        "beq 1b\n" ++ barrier ++
        "bx lr\n";
}

fn __a_barrier_dummy() callconv(.naked) void {
    asm volatile ("bx lr");
}
/// Before version 3 of the kernel's functions there is none; its compare-and-swap is one.
fn __a_barrier_oldkuser() callconv(.naked) void {
    asm volatile (
        \\ push {r0, r1, r2, r3, ip, lr}
        \\ mov r1, r0
        \\ mov r2, sp
        \\ ldr ip, 2f
        \\ bl 1f
        \\ pop {r0, r1, r2, r3, ip, lr}
        \\ bx lr
        \\1:
        \\ bx ip
        \\ .balign 4
        \\2:
        \\ .word 0xffff0fc0
    );
}
fn __a_barrier_v6() callconv(.naked) void {
    asm volatile (old_barrier ++ "bx lr");
}
fn __a_barrier_v7() callconv(.naked) void {
    asm volatile (dmb_ish ++ "bx lr");
}
fn __a_cas_dummy() callconv(.naked) void {
    asm volatile ("mov r3, r0\n" ++
            "ldr r0, [r2]\n" ++
            "subs r0, r3, r0\n" ++
            (if (thumb) "it eq\n" else "") ++
            "streq r1, [r2]\n" ++
            "bx lr");
}
fn __a_cas_v6() callconv(.naked) void {
    asm volatile (cas(old_barrier));
}
fn __a_cas_v7() callconv(.naked) void {
    asm volatile (cas(dmb_ish));
}
fn __a_gettp_cp15() callconv(.naked) void {
    asm volatile (
        \\ mrc p15, 0, r0, c13, c0, 3
        \\ bx lr
    );
}

/// Before the first thread pointer is set.
pub fn choose() void {
    const AT_PLATFORM = 15;
    if (internal.__hwcap & (1 << 15) != 0) { // HWCAP_TLS
        __a_cas_ptr = @ptrCast(&__a_cas_v7);
        __a_barrier_ptr = @ptrCast(&__a_barrier_v7);
        const aux = internal.__libc.auxv;
        var i: usize = 0;
        while (aux[i] != 0) : (i += 2) if (aux[i] == AT_PLATFORM) {
            const s: [*]const u8 = @ptrFromInt(aux[i + 1]);
            if (s[0] == 'v' and s[1] == '6' and s[2] -% '0' >= 10) {
                __a_cas_ptr = @ptrCast(&__a_cas_v6);
                __a_barrier_ptr = @ptrCast(&__a_barrier_v6);
            }
            break;
        };
    } else {
        const version: *const c_int = @ptrFromInt(0xffff0ffc);
        __a_gettp_ptr = @ptrFromInt(0xffff0fe0);
        __a_cas_ptr = @ptrFromInt(0xffff0fc0);
        __a_barrier_ptr = @ptrFromInt(0xffff0fa0);
        if (version.* < 2) internal.a_crash();
        if (version.* < 3) __a_barrier_ptr = @ptrCast(&__a_barrier_oldkuser);
    }
}
