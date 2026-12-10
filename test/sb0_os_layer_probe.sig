//! Native executable regression for the SB0 layer of `lib/sig/os.sig`, threads and thread-local storage on
//! aarch64-sb0 (built with `-fno-single-threaded`, the `sig` module as `sig`).
//!
//! The probe installs its own EL1 vector table whose synchronous entry is a small SB0 system: it takes
//! `svc #0` traps with the SB0 v0 ABI (x8 opcode, x0..x2 arguments, x0 value and x1 status back) and
//! implements `debug_print` (into a capture buffer), `time_now`, `thread_create`, `thread_join` (runs the
//! thread to its end on its own stack and TLS block, switching register frames), `thread_exit`,
//! `thread_yield` and `process_exit` (which prints the verdict). Anything else is a fault.
//!
//! Covered: `writeFd` on stdout/stderr (chunked `debug_print`, more than `debug_print_max` bytes),
//! `clockMonotonicNs` (the generic timer), `threadSpawn`/`threadJoin` (`ThreadParams` layout, the entry
//! wrapper, `thread_exit`), `MutexImpl`, `exitProcess`, the pinned-register inline assembly of
//! `sb0.trap` (outputs in x0..x2, inputs in x0..x2 and x8), and `threadlocal` variables: local-exec
//! TLS through TPIDR_EL0 with initialized (template) and zero-filled variables, a fresh block per
//! thread built from `__sb0_tls_start`, `__sb0_tls_template_size` and `__sb0_tls_bss_size`.
//!
//! Success is the marker SB0-OSLAYER-PASS (printed by the `process_exit` trap); a failed check prints
//! SB0-OSLAYER-FAIL <case>.
const std = @import("std");
const sig = @import("sig");
const os = sig.os;

pub const panic = std.debug.no_panic;

const uart_data: *volatile u32 = @ptrFromInt(0x0900_0000);
const uart_flags: *volatile u32 = @ptrFromInt(0x0900_0018);

fn write(bytes: []const u8) void {
    for (bytes) |byte| {
        while (uart_flags.* & 32 != 0) {}
        uart_data.* = byte;
    }
}

comptime {
    _ = @import("sb0_probe_boot.sig");
}

fn writeHex(label: []const u8, value: u64) void {
    write(label);
    var digits: [16]u8 = undefined;
    for (0..16) |i| {
        const d: u8 = @truncate((value >> @intCast(60 - 4 * i)) & 0xf);
        digits[i] = if (d < 10) '0' + d else 'a' + d - 10;
    }
    write(&digits);
    write("\n");
}

var failed_cases: u32 = 0;

fn check(comptime name: []const u8, ok: bool) void {
    if (ok) return;
    failed_cases += 1;
    write("SB0-OSLAYER-FAIL " ++ name ++ "\n");
}

// ---- thread-local storage --------------------------------------------------------------------------
threadlocal var tls_counter: u64 = 41;
threadlocal var tls_name: [12]u8 = "main-thread!".*;
threadlocal var tls_zero: [64]u32 = @splat(0);

extern const __sb0_tls_start: u8;
extern const __sb0_tls_template_size: u8;
extern const __sb0_tls_bss_size: u8;

/// A TLS block as SB0 builds one: the template, then zeroes. Returns its address (TPIDR_EL0).
fn initTlsBlock(block: []align(16) u8) u64 {
    const template: [*]const u8 = @ptrCast(&__sb0_tls_start);
    const template_size = @intFromPtr(&__sb0_tls_template_size);
    const total = template_size + @intFromPtr(&__sb0_tls_bss_size);
    if (total == 0 or total > block.len) return 0;
    for (0..template_size) |i| block[i] = template[i];
    for (template_size..total) |i| block[i] = 0xa5 ^ 0xa5;
    return @intFromPtr(block.ptr);
}

var main_tls: [1024]u8 align(16) = undefined;
var thread_tls: [1024]u8 align(16) = undefined;
var thread_stack: [64 * 1024]u8 align(16) = undefined;

// ---- the SB0 system --------------------------------------------------------------------------------
/// The registers of a trapped context: x0..x30, ELR_EL1, SPSR_EL1 and TPIDR_EL0 (288 bytes).
const Frame = extern struct {
    x: [31]u64,
    elr: u64,
    spsr: u64,
    tpidr: u64,
    pad: [2]u64,
};

comptime {
    std.debug.assert(@sizeOf(Frame) == 288);
}

extern fn sb0ProbeFault(vector: u64) callconv(.c) noreturn;

var capture: [8192]u8 = undefined;
var capture_len: usize = 0;
var debug_print_traps: u32 = 0;
var yields: u32 = 0;

const ThreadState = struct {
    params: os.sb0.ThreadParams = .{ .entry = 0, .arg = 0 },
    created: bool = false,
    finished: bool = false,
    joiner: ?*Frame = null,
};
var thread: ThreadState = .{};

fn verdict(code: u64) noreturn {
    if (code != 0) check("exit code", false);
    write(if (failed_cases == 0) "SB0-OSLAYER-PASS\n" else "SB0-OSLAYER-FAIL\n");
    while (true) asm volatile ("wfe");
}

/// The synchronous exception handler: returns the frame to resume.
export fn osProbeSvc(frame: *Frame) callconv(.c) *Frame {
    const esr = asm volatile ("mrs %[r], s3_0_c5_c2_0"
        : [r] "=r" (-> u64),
    );
    if (esr >> 26 != 0x15) sb0ProbeFault(0x200);
    const op = frame.x[8];
    const a0 = frame.x[0];
    const a1 = frame.x[1];
    frame.x[1] = 0;
    switch (op) {
        0x0f00 => { // debug_print
            debug_print_traps += 1;
            if (a1 > os.sb0.debug_print_max or capture_len + a1 > capture.len) {
                frame.x[1] = 1;
                return frame;
            }
            const bytes: [*]const u8 = @ptrFromInt(a0);
            for (0..a1) |i| capture[capture_len + i] = bytes[i];
            capture_len += a1;
            frame.x[0] = a1;
        },
        0x0800 => frame.x[0] = 1, // time_now
        0x0400 => { // thread_create
            if (thread.created) {
                frame.x[1] = 1;
                return frame;
            }
            const params: *const os.sb0.ThreadParams = @ptrFromInt(a0);
            thread.params = params.*;
            thread.created = true;
            frame.x[0] = 7;
        },
        0x0402 => { // thread_join: run the thread to its end now
            if (a0 != 7 or !thread.created) {
                frame.x[1] = 1;
                return frame;
            }
            if (thread.finished) {
                frame.x[0] = 0;
                return frame;
            }
            thread.joiner = frame;
            const top = @intFromPtr(&thread_stack) + thread_stack.len;
            const start: *Frame = @ptrFromInt(top - @sizeOf(Frame));
            start.* = std.mem.zeroes(Frame);
            start.x[0] = thread.params.arg;
            start.elr = thread.params.entry;
            start.spsr = frame.spsr;
            start.tpidr = initTlsBlock(&thread_tls);
            return start;
        },
        0x0401 => { // thread_exit
            const joiner = thread.joiner orelse sb0ProbeFault(0x401);
            thread.finished = true;
            thread.joiner = null;
            joiner.x[0] = 0;
            joiner.x[1] = 0;
            return joiner;
        },
        0x0403 => yields += 1,
        0x0000 => verdict(a0),
        else => sb0ProbeFault(0x800 + op),
    }
    return frame;
}

/// Saves the trapped context on the current stack, calls `osProbeSvc` and resumes the frame it returns
/// (possibly on another stack: the thread switch).
export fn osProbeSvcEntry() callconv(.naked) noreturn {
    asm volatile (
        \\ sub sp, sp, #288
        \\ stp x0, x1, [sp, #0]
        \\ stp x2, x3, [sp, #16]
        \\ stp x4, x5, [sp, #32]
        \\ stp x6, x7, [sp, #48]
        \\ stp x8, x9, [sp, #64]
        \\ stp x10, x11, [sp, #80]
        \\ stp x12, x13, [sp, #96]
        \\ stp x14, x15, [sp, #112]
        \\ stp x16, x17, [sp, #128]
        \\ stp x18, x19, [sp, #144]
        \\ stp x20, x21, [sp, #160]
        \\ stp x22, x23, [sp, #176]
        \\ stp x24, x25, [sp, #192]
        \\ stp x26, x27, [sp, #208]
        \\ stp x28, x29, [sp, #224]
        \\ str x30, [sp, #240]
        \\ mrs x0, s3_0_c4_c0_1
        \\ str x0, [sp, #248]
        \\ mrs x0, s3_0_c4_c0_0
        \\ str x0, [sp, #256]
        \\ mrs x0, tpidr_el0
        \\ str x0, [sp, #264]
        \\ mov x0, sp
        \\ bl %[handler]
        \\ mov sp, x0
        \\ ldr x1, [sp, #248]
        \\ msr s3_0_c4_c0_1, x1
        \\ ldr x1, [sp, #256]
        \\ msr s3_0_c4_c0_0, x1
        \\ ldr x1, [sp, #264]
        \\ msr tpidr_el0, x1
        \\ ldp x0, x1, [sp, #0]
        \\ ldp x2, x3, [sp, #16]
        \\ ldp x4, x5, [sp, #32]
        \\ ldp x6, x7, [sp, #48]
        \\ ldp x8, x9, [sp, #64]
        \\ ldp x10, x11, [sp, #80]
        \\ ldp x12, x13, [sp, #96]
        \\ ldp x14, x15, [sp, #112]
        \\ ldp x16, x17, [sp, #128]
        \\ ldp x18, x19, [sp, #144]
        \\ ldp x20, x21, [sp, #160]
        \\ ldp x22, x23, [sp, #176]
        \\ ldp x24, x25, [sp, #192]
        \\ ldp x26, x27, [sp, #208]
        \\ ldp x28, x29, [sp, #224]
        \\ ldr x30, [sp, #240]
        \\ add sp, sp, #288
        \\ eret
        :
        : [handler] "S" (&osProbeSvc),
    );
}

/// Vectors: the synchronous exception from EL1 with SP_EL1 (offset 0x200) goes to the SB0 system,
/// every other one to the shared fault reporter.
const vector_table = table: {
    const hex = "0123456789abcdef";
    var text: []const u8 = "";
    for (0..16) |index| {
        const offset = index * 0x80;
        const digits = [_]u8{ hex[offset >> 8], hex[(offset >> 4) & 0xf], hex[offset & 0xf] };
        text = text ++ if (offset == 0x200)
            " b %[svc]\n" ++ (" nop\n" ** 31)
        else
            " movz x0, #0x" ++ digits ++ "\n" ++ " movz x1, #0x4110, lsl #16\n mov sp, x1\n b %[fault]\n" ++ (" nop\n" ** 28);
    }
    break :table text;
};

export fn osProbeVectors() align(2048) callconv(.naked) noreturn {
    asm volatile (vector_table
        :
        : [fault] "S" (&sb0ProbeFault),
          [svc] "S" (&osProbeSvcEntry),
    );
}

// ---- the checks ------------------------------------------------------------------------------------
var shared_mutex: os.MutexImpl = .{};
var shared_total: u64 = 0;
var thread_saw_counter: u64 = 0;
var thread_saw_name: [12]u8 = undefined;
var thread_saw_zero: u32 = 1;

fn threadMain(arg: ?*anyopaque) void {
    const step: *const u64 = @ptrCast(@alignCast(arg.?));
    // A fresh block: the initial values, not the main thread's.
    thread_saw_counter = tls_counter;
    thread_saw_name = tls_name;
    thread_saw_zero = tls_zero[63];
    tls_counter += step.*;
    tls_zero[63] = 99;
    shared_mutex.lock();
    shared_total += tls_counter;
    shared_mutex.unlock();
}

pub export fn mainNative() callconv(.c) noreturn {
    const bss_start: [*]u8 = @ptrCast(&__bss_start);
    const bss_count = @intFromPtr(&__bss_end) - @intFromPtr(&__bss_start);
    for (0..bss_count) |i| bss_start[i] = 0;
    asm volatile (
        \\ msr vbar_el1, %[vectors]
        \\ isb
        :
        : [vectors] "r" (@intFromPtr(&osProbeVectors)),
        : .{ .memory = true });
    const main_block = initTlsBlock(&main_tls);
    check("tls layout", main_block != 0 and @intFromPtr(&__sb0_tls_template_size) >= 8 + 12);
    if (main_block == 0) {
        writeHex("tls start ", @intFromPtr(&__sb0_tls_start));
        writeHex("tls template size ", @intFromPtr(&__sb0_tls_template_size));
        writeHex("tls bss size ", @intFromPtr(&__sb0_tls_bss_size));
    }
    asm volatile ("msr tpidr_el0, %[block]"
        :
        : [block] "r" (main_block),
        : .{ .memory = true });

    // threadlocal variables of the main thread
    check("tls initial", tls_counter == 41 and std.mem.eql(u8, &tls_name, "main-thread!") and tls_zero[5] == 0);
    tls_counter += 1;
    tls_zero[5] = 5;
    tls_name[0] = 'M';
    check("tls update", tls_counter == 42 and tls_zero[5] == 5 and tls_name[0] == 'M');
    check("tls address", @intFromPtr(&tls_counter) >= main_block and @intFromPtr(&tls_counter) < main_block + main_tls.len);

    // debug console
    check("write stdout", os.writeFd(os.stdoutFd(), "hello ", 6) == 6);
    check("write stderr", os.writeFd(os.stderrFd(), "world", 5) == 5);
    check("console bytes", std.mem.eql(u8, capture[0..capture_len], "hello world"));
    var long: [5000]u8 = undefined;
    for (&long, 0..) |*b, i| b.* = @truncate(i *% 7);
    const traps_before = debug_print_traps;
    check("write long", os.writeFd(os.stdoutFd(), &long, long.len) == long.len);
    check("write long chunks", debug_print_traps - traps_before == 2);
    check("write long bytes", std.mem.eql(u8, capture[11..capture_len], &long));

    // the generic timer
    const t0 = os.clockMonotonicNs();
    var spin: u32 = 0;
    while (spin < 100_000) : (spin += 1) asm volatile ("");
    const t1 = os.clockMonotonicNs();
    check("clock", t0 > 0 and t1 > t0);

    // no file system on SB0
    check("open", if (os.openRead("x")) |_| false else |err| err == error.Unsupported);

    // a thread with its own TLS block
    var step: u64 = 1000;
    const handle = os.threadSpawn(threadMain, &step);
    check("spawn", handle != null);
    if (handle) |h| os.threadJoin(h);
    check("thread ran", thread.finished);
    check("thread tls initial", thread_saw_counter == 41 and std.mem.eql(u8, &thread_saw_name, "main-thread!") and thread_saw_zero == 0);
    check("thread tls result", shared_total == 1041);
    check("main tls kept", tls_counter == 42 and tls_zero[63] == 0 and tls_zero[5] == 5 and tls_name[0] == 'M');

    os.exitProcess(0);
}

extern var __bss_start: u8;
extern var __bss_end: u8;
