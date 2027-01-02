//! What a program without a dynamic linker has of `dlfcn.h` and `link.h`. All libraries are in the
//! program, so nothing can be opened or found.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const std = @import("std");
const Phdr = std.elf.Phdr;

const symbol = @import("../c.sig").symbol;
const internal = @import("internal.sig");
const sys = @import("sys/call.sig");

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&dlopen, "dlopen");
        symbol(&dlsym, "dlsym");
        symbol(&__dlsym, "__dlsym");
        if (internal.redir_time64) {
            symbol(&dlsym, "__dlsym_time64");
            symbol(&__dlsym, "__dlsym_redir_time64");
        }
        symbol(&dlclose, "dlclose");
        symbol(&dlinfo, "dlinfo");
        symbol(&dladdr, "dladdr");
        symbol(&dlerror, "dlerror");
        symbol(&__dl_seterr, "__dl_seterr");
        symbol(&__dl_vseterr, "__dl_vseterr");
        symbol(&__dl_invalid_handle, "__dl_invalid_handle");
        symbol(&__dl_thread_cleanup, "__dl_thread_cleanup");
        symbol(&dl_iterate_phdr, "dl_iterate_phdr");
        if (arch.isArm()) symbol(&__gnu_Unwind_Find_exidx, "__gnu_Unwind_Find_exidx");
        symbol(&__tlsdesc_static, "__tlsdesc_static");
        symbol(&__tlsdesc_dynamic, "__tlsdesc_dynamic");
    }
}

// ---------------------------------------------------------------------------------- Errors

extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn free(p: ?*anyopaque) void;
extern "c" fn vsnprintf(buf: ?[*]u8, size: usize, format: [*:0]const u8, ap: sys.VaArg) c_int;

/// `dlerror_buf` when there was no memory for a message.
const no_memory: usize = ~@as(usize, 0);

/// Messages of threads that have ended, linked by their first bytes. Such a thread cannot free
/// memory any more, and cannot take a lock.
var freebuf_queue: ?*anyopaque = null;

fn dlerror() callconv(.c) ?[*:0]const u8 {
    const self = internal.__pthread_self();
    if (!self.flags.dlerror_flag) return null;
    self.flags.dlerror_flag = false;
    if (@intFromPtr(self.dlerror_buf) == no_memory)
        return "Dynamic linker failed to allocate memory for error message";
    return self.dlerror_buf;
}

pub fn __dl_thread_cleanup() callconv(.c) void {
    const buf = internal.__pthread_self().dlerror_buf;
    if (buf == null or @intFromPtr(buf) == no_memory) return;
    const link: *?*anyopaque = @ptrCast(@alignCast(buf));
    while (true) {
        const first = internal.loadPtr(&freebuf_queue);
        link.* = first;
        if (internal.a_cas_p(&freebuf_queue, first, @ptrCast(link)) == first) return;
    }
}

fn setMessage(buf: ?*anyopaque) void {
    while (true) {
        var q = internal.loadPtr(&freebuf_queue);
        if (q != null and internal.a_cas_p(&freebuf_queue, q, null) != q) continue;
        while (q) |p| {
            q = @as(*?*anyopaque, @ptrCast(@alignCast(p))).*;
            free(p);
        }
        break;
    }
    const self = internal.__pthread_self();
    if (@intFromPtr(self.dlerror_buf) != no_memory) free(self.dlerror_buf);
    self.dlerror_buf = @ptrFromInt(if (buf) |b| @intFromPtr(b) else no_memory);
    self.flags.dlerror_flag = true;
}

fn __dl_vseterr(format: [*:0]const u8, given: sys.VaArg) callconv(.c) void {
    var ap = if (@TypeOf(given) == *std.lang.VaList) given.* else given;
    var counting = @cVaCopy(&ap);
    const r = vsnprintf(null, 0, format, sys.vaArg(&counting));
    @cVaEnd(&counting);
    // The link above needs the size of a pointer.
    const len: usize = @max(@as(usize, @intCast(@max(r, 0))), @sizeOf(usize));
    const buf = malloc(len + 1);
    if (buf) |b| _ = vsnprintf(@ptrCast(b), len + 1, format, sys.vaArg(&ap));
    setMessage(buf);
}
fn __dl_seterr(format: [*:0]const u8, ...) callconv(.c) void {
    var ap = @cVaStart();
    __dl_vseterr(format, sys.vaArg(&ap));
    @cVaEnd(&ap);
}

// ------------------------------------------------------------------------------- Libraries

fn dlopen(_: ?[*:0]const u8, _: c_int) callconv(.c) ?*anyopaque {
    __dl_seterr("Dynamic loading not supported");
    return null;
}
/// A dynamic linker needs to know who calls, for RTLD_NEXT. Here that does not matter, so this is
/// a normal function on every processor.
fn dlsym(noalias handle: ?*anyopaque, noalias name: [*:0]const u8) callconv(.c) ?*anyopaque {
    return __dlsym(handle, name, null);
}
fn __dlsym(noalias _: ?*anyopaque, noalias name: [*:0]const u8, noalias _: ?*anyopaque) callconv(.c) ?*anyopaque {
    __dl_seterr("Symbol not found: %s", name);
    return null;
}
fn __dl_invalid_handle(handle: ?*anyopaque) callconv(.c) c_int {
    __dl_seterr("Invalid library handle %p", handle);
    return 1;
}
fn dlclose(handle: ?*anyopaque) callconv(.c) c_int {
    return __dl_invalid_handle(handle);
}
fn dlinfo(handle: ?*anyopaque, req: c_int, res: *?*anyopaque) callconv(.c) c_int {
    const RTLD_DI_LINKMAP = 2;
    if (__dl_invalid_handle(handle) != 0) return -1;
    if (req != RTLD_DI_LINKMAP) {
        __dl_seterr("Unsupported request %d", req);
        return -1;
    }
    res.* = handle;
    return 0;
}
fn dladdr(_: ?*const anyopaque, _: *anyopaque) callconv(.c) c_int {
    return 0;
}

// --------------------------------------------------------------------------------- Headers

const dl_phdr_info = extern struct {
    dlpi_addr: usize,
    dlpi_name: [*:0]const u8,
    dlpi_phdr: ?[*]const Phdr,
    dlpi_phnum: c_ushort,
    dlpi_adds: c_ulonglong,
    dlpi_subs: c_ulonglong,
    dlpi_tls_modid: usize,
    dlpi_tls_data: ?*anyopaque,
};

/// Unwinders find the tables of the program with this.
fn dl_iterate_phdr(callback: *const fn (*dl_phdr_info, usize, ?*anyopaque) callconv(.c) c_int, data: ?*anyopaque) callconv(.c) c_int {
    const AT_PHDR = 3;
    const AT_PHNUM = 5;
    const env = @import("env.sig");
    const aux = env.readAux(internal.__libc.auxv);
    const program: env.Program = .read(&aux);
    var index = [2]internal.tls_mod_off_t{ 1, 0 };
    var info: dl_phdr_info = .{
        .dlpi_addr = program.base,
        .dlpi_name = "/proc/self/exe",
        .dlpi_phdr = @ptrFromInt(aux[AT_PHDR]),
        .dlpi_phnum = @truncate(aux[AT_PHNUM]),
        .dlpi_adds = 0,
        .dlpi_subs = 0,
        .dlpi_tls_modid = @intFromBool(program.tls != null),
        .dlpi_tls_data = if (program.tls != null) @import("thread/arch.sig").__tls_get_addr(&index) else null,
    };
    return callback(&info, @sizeOf(dl_phdr_info), data);
}

const Exidx = struct { pc: usize, start: usize, len: usize };

fn findExidx(info: *dl_phdr_info, _: usize, data: ?*anyopaque) callconv(.c) c_int {
    const PT_ARM_EXIDX = 0x70000001;
    const found: *Exidx = @ptrCast(@alignCast(data));
    var match: c_int = 0;
    found.start = 0;
    found.len = 0;
    for (info.dlpi_phdr.?[0..info.dlpi_phnum]) |*phdr| {
        const addr = info.dlpi_addr +% phdr.vaddr;
        if (phdr.type == .LOAD) {
            if (found.pc >= addr and found.pc < addr +% phdr.memsz) match = 1;
        } else if (@backingInt(phdr.type) == PT_ARM_EXIDX) {
            found.start = addr;
            found.len = phdr.memsz;
        }
    }
    return match;
}
fn __gnu_Unwind_Find_exidx(pc: usize, count: *c_int) callconv(.c) usize {
    var found: Exidx = .{ .pc = pc, .start = 0, .len = 0 };
    if (dl_iterate_phdr(&findExidx, &found) <= 0) return 0;
    count.* = @intCast(found.len / 8);
    return found.start;
}

// ------------------------------------------------------------------------- TLS descriptors

// The linker has removed all descriptors from a static program. These are for a linker that leaves
// them. They get the address of a descriptor in the register of the result, return the distance of
// a variable from the thread pointer, and preserve all other registers.

fn zeroOffset() callconv(.c) isize {
    return 0;
}
const __tlsdesc_static = switch (arch) {
    .x86, .x86_64, .aarch64, .aarch64be, .arm, .armeb, .thumb, .thumbeb, .riscv64 => descStatic,
    else => zeroOffset,
};
const __tlsdesc_dynamic = switch (arch) {
    .x86, .x86_64, .aarch64, .aarch64be, .arm, .armeb, .thumb, .thumbeb, .riscv64 => descDynamic,
    else => zeroOffset,
};

fn descStatic() callconv(.naked) void {
    switch (arch) {
        .x86 => asm volatile (
            \\ movl 4(%%eax), %%eax
            \\ retl
        ),
        .x86_64 => asm volatile (if (internal.is_x32)
                " endbr64\n movl 4(%%rax), %%eax\n retq"
            else
                " endbr64\n movq 8(%%rax), %%rax\n retq"),
        .aarch64, .aarch64be => asm volatile (
            \\ hint #34
            \\ ldr x0, [x0, #8]
            \\ ret
        ),
        .arm, .armeb, .thumb, .thumbeb => asm volatile (
            \\ ldr r0, [r0]
            \\ bx lr
        ),
        .riscv64 => asm volatile (
            \\ ld a0, 8(a0)
            \\ jr t0
        ),
        else => comptime unreachable,
    }
}

fn descDynamic() callconv(.naked) void {
    switch (arch) {
        .x86 => asm volatile (
            \\ movl 4(%%eax), %%eax
            \\ pushl %%edx
            \\ movl %%gs:4, %%edx
            \\ pushl %%ecx
            \\ movl (%%eax), %%ecx
            \\ movl 4(%%eax), %%eax
            \\ addl (%%edx,%%ecx,4), %%eax
            \\ popl %%ecx
            \\ subl %%gs:0, %%eax
            \\ popl %%edx
            \\ retl
        ),
        // On x32 the numbers of modules and offsets have 64 bits, and addresses 32.
        .x86_64 => asm volatile (if (internal.is_x32)
                \\ endbr64
                \\ movl 4(%%rax), %%eax
                \\ pushq %%rdx
                \\ movl %%fs:4, %%edx
                \\ pushq %%rcx
                \\ movl (%%rax), %%ecx
                \\ movl 8(%%rax), %%eax
                \\ addl (%%rdx,%%rcx,4), %%eax
                \\ popq %%rcx
                \\ subl %%fs:0, %%eax
                \\ popq %%rdx
                \\ retq
            else
                \\ endbr64
                \\ movq 8(%%rax), %%rax
                \\ pushq %%rdx
                \\ movq %%fs:8, %%rdx
                \\ pushq %%rcx
                \\ movq (%%rax), %%rcx
                \\ movq 8(%%rax), %%rax
                \\ addq (%%rdx,%%rcx,8), %%rax
                \\ popq %%rcx
                \\ subq %%fs:0, %%rax
                \\ popq %%rdx
                \\ retq
        ),
        .aarch64, .aarch64be => asm volatile (
            \\ hint #34
            \\ stp x1, x2, [sp, #-16]!
            \\ mrs x1, tpidr_el0
            \\ ldr x0, [x0, #8]
            \\ ldp x0, x2, [x0]
            \\ sub x2, x2, x1
            \\ ldr x1, [x1, #-8]
            \\ ldr x1, [x1, x0, lsl #3]
            \\ add x0, x1, x2
            \\ ldp x1, x2, [sp], #16
            \\ ret
        ),
        // `__aeabi_read_tp` only changes r0 and what a call does.
        .arm, .armeb, .thumb, .thumbeb => asm volatile (
            \\ push {r2, r3, ip, lr}
            \\ ldr r1, [r0]
            \\ ldr r2, [r1, #4]
            \\ ldr r1, [r1]
            \\ bl %[read_tp]
            \\ ldr r3, [r0, #-4]
            \\ ldr ip, [r3, r1, lsl #2]
            \\ sub r0, ip, r0
            \\ add r0, r0, r2
            \\ pop {r2, r3, ip, pc}
            :
            : [read_tp] "X" (&@import("thread/arm.sig").__aeabi_read_tp),
        ),
        .riscv64 => asm volatile (
            \\ addi sp, sp, -16
            \\ sd t1, 0(sp)
            \\ sd t2, 8(sp)
            \\ ld t2, -8(tp)
            \\ ld a0, 8(a0)
            \\ ld t1, 8(a0)
            \\ ld a0, 0(a0)
            \\ slli a0, a0, 3
            \\ add a0, a0, t2
            \\ ld a0, 0(a0)
            \\ add a0, a0, t1
            \\ sub a0, a0, tp
            \\ ld t1, 0(sp)
            \\ ld t2, 8(sp)
            \\ addi sp, sp, 16
            \\ jr t0
        ),
        else => comptime unreachable,
    }
}
