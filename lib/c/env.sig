//! The environment, and what happens before `main`.
//!
//! `__init_libc` and what it calls run before there is a thread pointer. They must not use
//! `errno`, locks, or anything else of `__pthread_self`.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const std = @import("std");
const Phdr = std.elf.Phdr;

const symbol = @import("../c.sig").symbol;
const internal = @import("internal.sig");
const sys = @import("sys/call.sig");
const create = @import("thread/create.sig");
const libc = &internal.__libc;
const __syscall = internal.__syscall;
const struct_pthread = internal.struct_pthread;
const pthread_t = internal.pthread_t;
const TLS_ABOVE_TP = internal.TLS_ABOVE_TP;
const DTP_OFFSET = internal.DTP_OFFSET;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&__environ, "__environ");
        symbol(&__environ, "___environ");
        symbol(&__environ, "_environ");
        symbol(&__environ, "environ");
        symbol(&getenv, "getenv");
        symbol(&secure_getenv, "secure_getenv");
        symbol(&setenv, "setenv");
        symbol(&putenv, "putenv");
        symbol(&unsetenv, "unsetenv");
        symbol(&clearenv, "clearenv");
        symbol(&__putenv, "__putenv");
        symbol(&__env_rm_add, "__env_rm_add");

        symbol(&__libc_start_main, "__libc_start_main");
        symbol(&__libc_start_init, "__libc_start_init");
        symbol(&__init_libc, "__init_libc");
        symbol(&__init_tls, "__init_tls");
        symbol(&__init_tp, "__init_tp");
        symbol(&__copy_tls, "__copy_tls");
        symbol(&__reset_tls, "__reset_tls");
        symbol(&__init_ssp, "__init_ssp");
        symbol(&__stack_chk_guard, "__stack_chk_guard");
        symbol(&__stack_chk_fail, "__stack_chk_fail");
        symbol(&__stack_chk_fail, "__stack_chk_fail_local");
    }
}

// ------------------------------------------------------------------------- The environment

const Env = ?[*:null]?[*:0]u8;
pub var __environ: Env = null;

extern "c" fn malloc(size: usize) ?*anyopaque;
extern "c" fn realloc(p: ?*anyopaque, size: usize) ?*anyopaque;
extern "c" fn free(p: ?*anyopaque) void;

/// Length up to the first `=`, or to the end.
fn nameLength(s: [*:0]const u8) usize {
    var l: usize = 0;
    while (s[l] != 0 and s[l] != '=') l += 1;
    return l;
}
/// Whether `entry` begins with `name` and `=`.
fn hasName(entry: [*:0]const u8, name: []const u8) bool {
    for (name, 0..) |ch, i| if (entry[i] != ch) return false;
    return entry[name.len] == '=';
}

pub fn getenv(name: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    const l = nameLength(name);
    if (l == 0 or name[l] != 0) return null;
    var e = __environ orelse return null;
    while (e[0]) |entry| : (e += 1) if (hasName(entry, name[0..l])) return entry + l + 1;
    return null;
}
fn secure_getenv(name: [*:0]const u8) callconv(.c) ?[*:0]u8 {
    return if (libc.secure != 0) null else getenv(name);
}

/// The strings that `setenv` made. Only these may be freed.
var env_alloced: ?[*]?[*:0]u8 = null;
var env_alloced_n: usize = 0;

/// `old` is not used any more, and `new` is.
fn __env_rm_add(old: ?[*:0]u8, given: ?[*:0]u8) callconv(.c) void {
    var new = given;
    if (env_alloced) |list| for (list[0..env_alloced_n]) |*place| {
        if (place.* == old) {
            place.* = new;
            free(old);
            return;
        } else if (place.* == null and new != null) {
            place.* = new;
            new = null;
        }
    };
    if (new == null) return;
    const longer: [*]?[*:0]u8 = @ptrCast(@alignCast(realloc(@ptrCast(env_alloced), @sizeOf(usize) * (env_alloced_n + 1)) orelse return));
    env_alloced = longer;
    longer[env_alloced_n] = new;
    env_alloced_n += 1;
}

/// The array that this file made, if `__environ` was not replaced since.
var oldenv: Env = null;

/// Puts `s` there, whose name has the length `l`. `r` is `s` if it may be freed later, or null.
fn __putenv(s: [*:0]u8, l: usize, r: ?[*:0]u8) callconv(.c) c_int {
    var i: usize = 0;
    if (__environ) |e| while (e[i]) |entry| : (i += 1) if (hasName(entry, s[0..l])) {
        e[i] = s;
        __env_rm_add(entry, r);
        return 0;
    };
    const size = @sizeOf(usize) * (i + 2);
    const same = __environ == oldenv;
    const memory = (if (same) realloc(@ptrCast(oldenv), size) else malloc(size)) orelse {
        free(r);
        return -1;
    };
    const newenv: [*]?[*:0]u8 = @ptrCast(@alignCast(memory));
    if (!same) {
        if (i != 0) @memcpy(newenv[0..i], __environ.?[0..i]);
        free(@ptrCast(oldenv));
    }
    newenv[i] = s;
    newenv[i + 1] = null;
    oldenv = @ptrCast(newenv);
    __environ = oldenv;
    if (r != null) __env_rm_add(null, r);
    return 0;
}

fn putenv(s: [*:0]u8) callconv(.c) c_int {
    const l = nameLength(s);
    return if (l == 0 or s[l] == 0) unsetenv(s) else __putenv(s, l, null);
}

fn setenv(name: ?[*:0]const u8, value: [*:0]const u8, overwrite: c_int) callconv(.c) c_int {
    const given = name orelse return internal.fail(.INVAL);
    const l1 = nameLength(given);
    if (l1 == 0 or given[l1] != 0) return internal.fail(.INVAL);
    if (overwrite == 0 and getenv(given) != null) return 0;

    const l2 = std.mem.len(value);
    const s: [*]u8 = @ptrCast(malloc(l1 + l2 + 2) orelse return -1);
    @memcpy(s[0..l1], given[0..l1]);
    s[l1] = '=';
    @memcpy(s[l1 + 1 ..][0..l2], value[0..l2]);
    s[l1 + 1 + l2] = 0;
    return __putenv(@ptrCast(s), l1, @ptrCast(s));
}

fn unsetenv(name: [*:0]const u8) callconv(.c) c_int {
    const l = nameLength(name);
    if (l == 0 or name[l] != 0) return internal.fail(.INVAL);
    if (__environ) |env| {
        var to: usize = 0;
        var from: usize = 0;
        while (env[from]) |entry| : (from += 1) {
            if (hasName(entry, name[0..l])) {
                __env_rm_add(entry, null);
            } else {
                // Without a change nothing is written.
                if (to != from) env[to] = entry;
                to += 1;
            }
        }
        if (to != from) env[to] = null;
    }
    return 0;
}

fn clearenv() callconv(.c) c_int {
    const env = __environ;
    __environ = null;
    var e = env orelse return 0;
    while (e[0]) |entry| : (e += 1) __env_rm_add(entry, null);
    return 0;
}

// ---------------------------------------------------------------- Thread-local variables

/// Describes the first thread, whose thread pointer this sets.
pub fn __init_tp(p: *anyopaque) callconv(.c) c_int {
    const td: pthread_t = @ptrCast(@alignCast(p));
    td.self = td;
    const r = @import("thread/arch.sig").__set_thread_area(@ptrFromInt(td.tp()));
    if (r < 0) return -1;
    if (r == 0) libc.can_do_threads = 1;
    td.detach_state = internal.DT_JOINABLE;
    td.tid = @intCast(__syscall(.set_tid_address, .{&create.__thread_list_lock}));
    td.locale = &libc.global_locale;
    td.robust_list.head = @ptrCast(&td.robust_list.head);
    td.sysinfo = @intFromPtr(internal.__sysinfo);
    td.next = td;
    td.prev = td;
    return 0;
}

/// Enough for a program with few thread-local variables.
const BuiltinTls = extern struct { c: u8, pt: struct_pthread, space: [16]?*anyopaque };
var builtin_tls: BuiltinTls = undefined;
const MIN_TLS_ALIGN = @offsetOf(BuiltinTls, "pt");

var main_tls: internal.struct_tls_module = .{};

/// Makes the variables of a new thread, and returns where its description is. `given` has
/// `libc.tls_size` bytes, which are 0.
pub fn __copy_tls(given: [*]u8) callconv(.c) *anyopaque {
    var mem = @intFromPtr(given);
    const mask = libc.tls_align -% 1;
    var dtv: [*]usize = undefined;
    var td: pthread_t = undefined;
    if (TLS_ABOVE_TP) {
        dtv = @ptrFromInt(mem + libc.tls_size - (libc.tls_cnt + 1) * @sizeOf(usize));
        mem += (0 -% (mem + @sizeOf(struct_pthread))) & mask;
        td = @ptrFromInt(mem);
        mem += @sizeOf(struct_pthread);
    } else {
        dtv = @ptrFromInt(mem);
        mem += libc.tls_size - @sizeOf(struct_pthread);
        mem -= mem & mask;
        td = @ptrFromInt(mem);
    }
    var i: usize = 1;
    var module = libc.tls_head;
    while (module) |p| : (module = p.next) {
        const block = if (TLS_ABOVE_TP) mem + p.offset else mem - p.offset;
        dtv[i] = block + DTP_OFFSET;
        if (p.len != 0) @memcpy(@as([*]u8, @ptrFromInt(block))[0..p.len], p.image.?[0..p.len]);
        i += 1;
    }
    dtv[0] = libc.tls_cnt;
    td.dtv().* = dtv;
    return td;
}

/// As at the start of the thread.
pub fn __reset_tls() callconv(.c) void {
    const dtv = internal.__pthread_self().dtv().*;
    var module = libc.tls_head;
    for (1..dtv[0] + 1) |i| {
        const p = module orelse break;
        const mem: [*]u8 = @ptrFromInt(dtv[i] - DTP_OFFSET);
        if (p.len != 0) @memcpy(mem[0..p.len], p.image.?[0..p.len]);
        @memset(mem[p.len..p.size], 0);
        module = p.next;
    }
}

const AT = struct {
    const PHDR = 3;
    const PHENT = 4;
    const PHNUM = 5;
    const PAGESZ = 6;
    const UID = 11;
    const EUID = 12;
    const GID = 13;
    const EGID = 14;
    const HWCAP = 16;
    const SECURE = 23;
    const RANDOM = 25;
    const EXECFN = 31;
    const SYSINFO = 32;
};
const AUX_CNT = 38;
pub const Aux = [AUX_CNT]usize;
pub fn readAux(auxv: [*]const usize) Aux {
    var aux: Aux = @splat(0);
    var i: usize = 0;
    while (auxv[i] != 0) : (i += 2) if (auxv[i] < AUX_CNT) {
        aux[auxv[i]] = auxv[i + 1];
    };
    return aux;
}

/// What the headers of the program say. The kernel has put them into memory.
pub const Program = struct {
    /// Where the address 0 of the file is.
    base: usize = 0,
    tls: ?*const Phdr = null,
    stack: usize = 0,

    pub fn read(aux: *const Aux) Program {
        const dynamic = @extern(?*const anyopaque, .{ .name = "_DYNAMIC", .linkage = .weak, .visibility = .hidden });
        var program: Program = .{};
        for (0..aux[AT.PHNUM]) |i| {
            const phdr: *const Phdr = @ptrFromInt(aux[AT.PHDR] + i * aux[AT.PHENT]);
            switch (phdr.type) {
                .PHDR => program.base = aux[AT.PHDR] -% phdr.vaddr,
                .DYNAMIC => if (dynamic) |d| {
                    program.base = @intFromPtr(d) -% phdr.vaddr;
                },
                .TLS => program.tls = phdr,
                .GNU_STACK => program.stack = phdr.memsz,
                else => {},
            }
        }
        return program;
    }
};

fn __init_tls(aux: *const Aux) callconv(.c) void {
    const program: Program = .read(aux);
    if (program.stack > create.__default_stacksize)
        create.__default_stacksize = @intCast(@min(program.stack, internal.DEFAULT_STACK_MAX));
    if (program.tls) |phdr| {
        main_tls.image = @ptrFromInt(program.base +% phdr.vaddr);
        main_tls.len = phdr.filesz;
        main_tls.size = phdr.memsz;
        main_tls.@"align" = phdr.@"align";
        libc.tls_cnt = 1;
        libc.tls_head = &main_tls;
    }

    // The linker has chosen the offsets so that the image's address fits the alignment.
    const image = @intFromPtr(main_tls.image);
    const mask = main_tls.@"align" -% 1;
    main_tls.size += (0 -% main_tls.size -% image) & mask;
    if (TLS_ABOVE_TP) {
        main_tls.offset = internal.GAP_ABOVE_TP +% ((image -% internal.GAP_ABOVE_TP) & mask);
    } else {
        main_tls.offset = main_tls.size;
    }
    if (main_tls.@"align" < MIN_TLS_ALIGN) main_tls.@"align" = MIN_TLS_ALIGN;

    libc.tls_align = main_tls.@"align";
    const needed = 2 * @sizeOf(usize) + @sizeOf(struct_pthread) +
        (if (TLS_ABOVE_TP) main_tls.offset else 0) + main_tls.size + main_tls.@"align";
    libc.tls_size = std.mem.alignForward(usize, needed, MIN_TLS_ALIGN);

    const mem: [*]u8 = if (libc.tls_size > @sizeOf(BuiltinTls))
        internal.mapMemory(libc.tls_size, true) orelse internal.a_crash()
    else
        @ptrCast(&builtin_tls);
    if (__init_tp(__copy_tls(mem)) < 0) internal.a_crash();
}

// ------------------------------------------------------------------------ Stack protection

/// Compiled code compares with this, or with the copy in the description of the thread.
var __stack_chk_guard: usize = 0;

fn __init_ssp(entropy: ?*const anyopaque) callconv(.c) void {
    if (entropy) |bytes|
        __stack_chk_guard = @as(*align(1) const usize, @ptrCast(bytes)).*
    else
        __stack_chk_guard = @intFromPtr(&__stack_chk_guard) *% 1103515245;
    // A string cannot go over it: a byte is 0. It is the second, so that one that is a single
    // byte too long is still seen.
    if (@sizeOf(usize) >= 8) @as([*]u8, @ptrCast(&__stack_chk_guard))[1] = 0;
    internal.__pthread_self().canary().* = __stack_chk_guard;
}
fn __stack_chk_fail() callconv(.c) void {
    internal.a_crash();
}

// ------------------------------------------------------------------------------- The start

const Main = *const fn (c_int, [*:null]?[*:0]u8, Env) callconv(.c) c_int;
const Function = *const fn () callconv(.c) void;

fn __init_libc(envp: [*:null]?[*:0]u8, name: ?[*:0]u8) callconv(.c) void {
    __environ = envp;
    var n: usize = 0;
    while (envp[n] != null) n += 1;
    libc.auxv = @ptrCast(envp + n + 1);
    const aux = readAux(libc.auxv);
    internal.__hwcap = aux[AT.HWCAP];
    if (aux[AT.SYSINFO] != 0) internal.__sysinfo = @ptrFromInt(aux[AT.SYSINFO]);
    libc.page_size = aux[AT.PAGESZ];

    const empty = struct {
        var text: [0:0]u8 = .{};
    };
    const path: [*:0]u8 = name orelse if (aux[AT.EXECFN] != 0) @ptrFromInt(aux[AT.EXECFN]) else &empty.text;
    internal.__progname_full = path;
    internal.__progname = path;
    n = 0;
    while (path[n] != 0) : (n += 1) if (path[n] == '/') {
        internal.__progname = path + n + 1;
    };

    __init_tls(&aux);
    __init_ssp(@ptrFromInt(aux[AT.RANDOM]));

    if (aux[AT.UID] == aux[AT.EUID] and aux[AT.GID] == aux[AT.EGID] and aux[AT.SECURE] == 0) return;

    // With more rights than who started it, the program must not open files as 0, 1 or 2.
    const POLLNVAL = 0x20;
    const PollFd = extern struct { fd: c_int, events: c_short = 0, revents: c_short = 0 };
    var pfd = [3]PollFd{ .{ .fd = 0 }, .{ .fd = 1 }, .{ .fd = 2 } };
    const r = if (comptime sys.has("poll"))
        __syscall(.poll, .{ &pfd, 3, 0 })
    else
        __syscall(comptime sys.first(&.{ "ppoll_time64", "ppoll" }), .{ &pfd, 3, &[2]i64{ 0, 0 }, null, internal.kernel_sigset_size });
    if (r < 0) internal.a_crash();
    for (&pfd) |*p| if (p.revents & POLLNVAL != 0) {
        const flags = sys.O.RDWR | sys.O.LARGEFILE;
        const fd = if (comptime sys.has("open"))
            __syscall(.open, .{ "/dev/null", flags, 0 })
        else
            __syscall(.openat, .{ sys.AT.FDCWD, "/dev/null", flags, 0 });
        if (fd < 0) internal.a_crash();
    };
    libc.secure = 1;
}

/// A symbol that the linker or the program defines, or nobody.
pub fn boundary(comptime name: []const u8) usize {
    return @intFromPtr(@extern(?*const anyopaque, .{ .name = name, .linkage = .weak, .visibility = .hidden }));
}

fn __libc_start_init() callconv(.c) void {
    if (@extern(?Function, .{ .name = "_init", .linkage = .weak })) |init| init();
    var a = boundary("__init_array_start");
    const end = boundary("__init_array_end");
    while (a < end) : (a += @sizeOf(Function)) @as(*const Function, @ptrFromInt(a)).*();
}

/// The last three are for older programs.
fn __libc_start_main(main: Main, argc: c_int, argv: [*:null]?[*:0]u8, _: ?*const anyopaque, _: ?*const anyopaque, _: ?*const anyopaque) callconv(.c) c_int {
    const envp: [*:null]?[*:0]u8 = @ptrCast(argv + @as(usize, @intCast(argc)) + 1);
    @call(.never_inline, __init_libc, .{ envp, argv[0] });
    // Nothing of the program, or that uses the thread pointer, may be moved before this.
    var second: *const fn (Main, c_int, [*:null]?[*:0]u8) callconv(.c) noreturn = &stage2;
    asm volatile (""
        :
        : [p] "r" (&second),
        : .{ .memory = true });
    second(main, argc, argv);
}
fn stage2(main: Main, argc: c_int, argv: [*:null]?[*:0]u8) callconv(.c) noreturn {
    const envp: [*:null]?[*:0]u8 = @ptrCast(argv + @as(usize, @intCast(argc)) + 1);
    __libc_start_init();
    @import("exit.sig").exit(main(argc, argv, envp));
}

test hasName {
    try std.testing.expect(hasName("PATH=/bin", "PATH"));
    try std.testing.expect(!hasName("PATHS=/bin", "PATH"));
    try std.testing.expect(!hasName("PA", "PATH"));
    try std.testing.expectEqual(@as(usize, 4), nameLength("PATH=/bin"));
    try std.testing.expectEqual(@as(usize, 3), nameLength("abc"));
}
test readAux {
    const aux = readAux(&[_]usize{ AT.PAGESZ, 4096, 1000, 1, AT.UID, 7, 0, 0 });
    try std.testing.expectEqual(@as(usize, 4096), aux[AT.PAGESZ]);
    try std.testing.expectEqual(@as(usize, 7), aux[AT.UID]);
}
