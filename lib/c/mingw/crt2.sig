//! `crt2.obj`: what Windows starts of a program. `crt2w.sig` makes the same for programs with `wmain`
//! or `wWinMain` (`-municode`). An object of its own, not a part of `c.sig`.
//!
//! The linker takes `WinMainCRTStartup` as the entry point of programs with windows. `main` is then
//! that of the library, which calls `WinMain` (`crt.sig`).

const std = @import("std");
const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const start = @import("start.sig");
const shared = start.shared;

pub const panic = std.debug.no_panic;

/// `crt2w.sig` is the root and declares that.
const is_wide = @hasDecl(@import("root"), "is_unicode");

comptime {
    @export(&mainCRTStartup, .{ .name = "mainCRTStartup" });
    @export(&WinMainCRTStartup, .{ .name = "WinMainCRTStartup" });
    @export(&atexit, .{ .name = "atexit" });
    @export(&is_dll, .{ .name = "__mingw_module_is_dll" });
}

const Char = if (is_wide) u16 else u8;
const Strings = [*:null]?[*:0]Char;
const StartupInfo = extern struct { new_mode: c_int };

/// Not in the root, where `std.start` would take `main` for one in Sig.
const program = if (is_wide) struct {
    extern fn wmain(c_int, ?Strings, ?Strings) callconv(.c) c_int;
    extern "c" fn _wsetargv() callconv(.c) c_int;
    extern "c" fn __wgetmainargs(*c_int, *?Strings, *?Strings, c_int, *const StartupInfo) callconv(.c) c_int;
    extern "c" fn __p___winitenv() callconv(.c) *?Strings;

    const mainFunction = wmain;
    const setArguments = _wsetargv;
    const getArguments = __wgetmainargs;
    const initialEnvironment = __p___winitenv;
} else struct {
    extern fn main(c_int, ?Strings, ?Strings) callconv(.c) c_int;
    extern "c" fn _setargv() callconv(.c) c_int;
    extern "c" fn __getmainargs(*c_int, *?Strings, *?Strings, c_int, *const StartupInfo) callconv(.c) c_int;
    extern "c" fn __p___initenv() callconv(.c) *?Strings;

    const mainFunction = main;
    const setArguments = _setargv;
    const getArguments = __getmainargs;
    const initialEnvironment = __p___initenv;
};

/// Variables of the library with which a program can change what happens here.
const settings = struct {
    extern var _fmode: c_int;
    extern var _commode: c_int;
    extern var _newmode: c_int;
    extern var _dowildcard: c_int;
    extern var __globallocalestatus: c_int;
    extern var _MINGW_INSTALL_DEBUG_MATHERR: c_int;
};

const FILE = opaque {};
extern "c" fn __acrt_iob_func(number: c_uint) callconv(.c) *FILE;
extern "c" fn setvbuf(file: *FILE, buffer: ?[*]u8, mode: c_int, size: usize) callconv(.c) c_int;
extern "c" fn fflush(file: ?*FILE) callconv(.c) c_int;
extern "c" fn _crt_atexit(function: ?start.Function) callconv(.c) c_int;
extern "c" fn abort() callconv(.c) noreturn;
extern "c" fn exit(code: c_int) callconv(.c) noreturn;
extern "c" fn _cexit() callconv(.c) void;
extern "c" fn malloc(size: usize) callconv(.c) ?*anyopaque;
extern "c" fn _set_invalid_parameter_handler(handler: ?*const InvalidParameterHandler) callconv(.c) ?*const InvalidParameterHandler;
extern "c" fn _fpreset() callconv(.c) void;
extern "c" fn __set_app_type(kind: c_int) callconv(.c) void;
extern "c" fn __p__fmode() callconv(.c) *c_int;
extern "c" fn __p__commode() callconv(.c) *c_int;
extern "c" fn _configthreadlocale(mode: c_int) callconv(.c) c_int;
extern "c" fn _matherr(exception: ?*anyopaque) callconv(.c) c_int;
/// As the C headers have it: this one also serves the library's own functions.
extern "c" fn __mingw_setusermatherr(handler: *const fn (?*anyopaque) callconv(.c) c_int) callconv(.c) void;
extern "kernel32" fn SetUnhandledExceptionFilter(filter: ?*const ExceptionFilter) callconv(.winapi) ?*const ExceptionFilter;

const InvalidParameterHandler = fn (?[*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, c_uint, usize) callconv(.c) void;
const ExceptionFilter = fn (*start.ExceptionPointers) callconv(.winapi) c_long;

var argc: c_int = 0;
var argv: ?Strings = null;
var envp: ?Strings = null;
var is_managed = false;
/// The common language runtime had already initialized the C runtime.
var was_initialized = false;
var is_dll: u8 = 0;

fn WinMainCRTStartup() callconv(.c) c_int {
    shared.__mingw_app_type = 1;
    return enter();
}

fn mainCRTStartup() callconv(.c) c_int {
    shared.__mingw_app_type = 0;
    return enter();
}

/// Runs the program so that `__mingw_SEH_error_handler` gets its exceptions: that calls the handlers
/// of `signal`.
inline fn enter() c_int {
    return switch (arch) {
        .x86 => registered(),
        // The handler stands in the unwind information of this function (`crt.sig`).
        .x86_64, .aarch64 => guard.__mingw_run_with_handler(&run),
        else => run(),
    };
}

const guard = struct {
    extern fn __mingw_run_with_handler(function: *const fn () callconv(.c) c_int) callconv(.c) c_int;
    extern fn __mingw_SEH_error_handler(?*anyopaque, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) c_int;
};

/// `EXCEPTION_REGISTRATION_RECORD`: 32-bit x86 has a list of handlers, whose records are in the frames
/// of functions.
const Registration = extern struct {
    next: usize,
    handler: *const @TypeOf(guard.__mingw_SEH_error_handler),

    fn first() usize {
        return asm volatile ("movl %%fs:0, %[x]"
            : [x] "=r" (-> usize),
        );
    }
    fn setFirst(x: usize) void {
        asm volatile ("movl %[x], %%fs:0"
            :
            : [x] "r" (x),
            : .{ .memory = true });
    }
};

noinline fn registered() callconv(start.c_realigned) c_int {
    var record: Registration = .{
        .next = Registration.first(),
        .handler = &guard.__mingw_SEH_error_handler,
    };
    Registration.setFirst(@intFromPtr(&record));
    const result = run();
    // Not reached if the program ended.
    Registration.setFirst(@as(*volatile Registration, &record).next);
    return result;
}

fn run() callconv(.c) c_int {
    const nested = start.lock();
    switch (shared.__native_startup_state) {
        .initializing => start._amsg_exit(31),
        .uninitialized => initialize(),
        else => was_initialized = true,
    }
    start.unlock(nested);

    if (shared.__dyn_tls_init_callback) |callback| callback(null, start.Reason.thread_attach, null);

    program.initialEnvironment().* = envp;
    const result = program.mainFunction(argc, argv, envp);
    if (!is_managed) exit(result);
    if (!was_initialized) _cexit();
    return result;
}

fn initialize() void {
    const space_arguments = 8; // _RT_SPACEARG
    const abort_code = 10; // _RT_ABORT

    shared.__native_startup_state = .initializing;

    // The C standard wants no full buffering of stderr, not even into a pipe, and Windows' runtime
    // knows no buffering by lines.
    const unbuffered = 4;
    _ = setvbuf(__acrt_iob_func(2), null, unbuffered, 0);

    // Windows' runtime flushes its files when it is unloaded. Other DLLs can end the process before.
    if (_crt_atexit(&flush) != 0) abort();

    start._pei386_runtime_relocator();
    _ = _set_invalid_parameter_handler(&ignoreInvalidParameter);
    _fpreset();

    is_managed = isManaged();
    const console = 1;
    const windows = 2;
    __set_app_type(if (shared.__mingw_app_type != 0) windows else console);

    __p__fmode().* = settings._fmode;
    __p__commode().* = settings._commode;

    if (program.setArguments() < 0) start._amsg_exit(space_arguments);
    if (settings._MINGW_INSTALL_DEBUG_MATHERR == 1) __mingw_setusermatherr(&_matherr);
    if (settings.__globallocalestatus == -1) _ = _configthreadlocale(-1);

    if (start._initterm_e(&shared.__xi_a, &shared.__xi_z) != 0) start._amsg_exit(abort_code);

    const info: StartupInfo = .{ .new_mode = settings._newmode };
    if (program.getArguments(&argc, &argv, &envp, settings._dowildcard, &info) < 0) start._amsg_exit(space_arguments);
    if (!copyArguments()) start._amsg_exit(space_arguments);

    _ = SetUnhandledExceptionFilter(&filterException);
    start._initterm(&shared.__xc_a, &shared.__xc_z);
    // Constructors of GCC.
    start.__main();

    shared.__native_startup_state = .initialized;
}

/// Programs may write to `argv`. That does not change what Windows' runtime has.
fn copyArguments() bool {
    const count: usize = @intCast(argc);
    const copies: [*]?[*:0]Char = @ptrCast(@alignCast(malloc((count + 1) * @sizeOf(usize)) orelse return false));
    for (0..count) |i| {
        const argument = argv.?[i].?;
        const size = (std.mem.len(argument) + 1) * @sizeOf(Char);
        const copy: [*]u8 = @ptrCast(malloc(size) orelse return false);
        @memcpy(copy[0..size], @as([*]const u8, @ptrCast(argument))[0..size]);
        copies[i] = @ptrCast(@alignCast(copy));
    }
    copies[count] = null;
    argv = @ptrCast(copies);
    return true;
}

fn flush() callconv(.c) void {
    _ = fflush(null);
}

/// Without it, Windows' runtime ends the program when a function gets a bad argument.
fn ignoreInvalidParameter(
    _: ?[*:0]const u16,
    _: ?[*:0]const u16,
    _: ?[*:0]const u16,
    _: c_uint,
    _: usize,
) callconv(.c) void {}

/// GCC throws C++ exceptions with `RaiseException`, and expects it to return if nobody catches them, so
/// that `std::terminate` is called.
fn filterException(exception: *start.ExceptionPointers) callconv(start.winapi_realigned) c_long {
    const Record = start.ExceptionRecord;
    const gcc_magic = ('G' << 16) | ('C' << 8) | 'C' | (1 << 29);
    const is_gcc = exception.record.code & 0x20ff_ffff == gcc_magic;
    return if (is_gcc and exception.record.flags & Record.noncontinuable == 0)
        start.continue_execution
    else
        start.continue_search;
}

/// Whether the program has code for the common language runtime, which then ends it.
fn isManaged() bool {
    const image: start.Image = .own();
    if (!image.isValid()) return false;
    const directory = image.directory(start.Image.Directory.com_descriptor) orelse return false;
    return directory.address != 0;
}

fn atexit(function: ?start.Function) callconv(.c) c_int {
    return _crt_atexit(function);
}
