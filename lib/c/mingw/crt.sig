//! The parts of the startup code of mingw-w64 that are in the library: its variables, TLS callbacks,
//! handlers of exceptions, pseudo relocations, `main` for programs with `WinMain`, and what
//! `ucrtbase.dll` lacks of the older C runtimes. See also `crt2.sig`, `dllcrt2.sig` and `delay.sig`.
//!
//! The runtime of mingw-w64 is in the public domain. TLS support: written by Kai Tietz. Pseudo
//! relocations: contributed by Egor Duda, version 2 by Kai Tietz, not copyrighted.
//!
//! Functions and variables that a program can replace are used by their symbols here too, not directly.

const std = @import("std");
const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const symbol = @import("../../c.sig").symbol;
const start = @import("start.sig");
const shared = start.shared;
const Reason = start.Reason;
const Image = start.Image;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&variables._newmode, "_newmode");
        symbol(&variables._dowildcard, "_dowildcard");
        symbol(&variables._commode, "_commode");
        symbol(&variables._fmode, "_fmode");
        symbol(&variables.__globallocalestatus, "__globallocalestatus");
        symbol(&variables.__mingw_app_type, "__mingw_app_type");
        symbol(&variables._MINGW_INSTALL_DEBUG_MATHERR, "_MINGW_INSTALL_DEBUG_MATHERR");
        symbol(&variables._CRT_MT, "_CRT_MT");
        symbol(&variables._CRT_MT_OLD, "_CRT_MT_OLD");
        symbol(&variables.__native_dllmain_reason, "__native_dllmain_reason");
        symbol(&variables.__native_vcclrit_reason, "__native_vcclrit_reason");
        symbol(&variables.__native_startup_state, "__native_startup_state");
        symbol(&variables.__native_startup_lock, "__native_startup_lock");

        symbol(&lists.__xi_a, "__xi_a");
        symbol(&lists.__xi_z, "__xi_z");
        symbol(&lists.__xc_a, "__xc_a");
        symbol(&lists.__xc_z, "__xc_z");
        symbol(&lists.__xl_a, "__xl_a");
        symbol(&lists.__xl_c, "__xl_c");
        symbol(&lists.__xl_d, "__xl_d");
        symbol(&lists.__xl_z, "__xl_z");
        symbol(&lists._tls_index, "_tls_index");
        symbol(&lists._tls_start, "_tls_start");
        symbol(&lists._tls_end, "_tls_end");
        symbol(&lists._tls_used, "_tls_used");
        symbol(&lists.__dyn_tls_init_callback, "__dyn_tls_init_callback");

        symbol(&__dyn_tls_init, "__dyn_tls_init");
        symbol(&__dyn_tls_dtor, "__dyn_tls_dtor");
        symbol(&__tlregdtor, "__tlregdtor");
        symbol(&thread_keys.callback, "__mingw_TLScallback");
        symbol(&thread_keys.add, "___w64_mingwthr_add_key_dtor");
        symbol(&thread_keys.addOptional, "__mingwthr_key_dtor");
        symbol(&thread_keys.remove, "___w64_mingwthr_remove_key_dtor");
        symbol(&thread_keys.remove, "__mingwthr_remove_key_dtor");

        symbol(&destructors.add, "__cxa_atexit");
        symbol(&destructors.add, "__mingw_cxa_atexit");
        symbol(&destructors.addOfThread, "__cxa_thread_atexit");
        symbol(&destructors.addOfThread, "__mingw_cxa_thread_atexit");
        symbol(&destructors.callback, "__mingw_tls_atexit");
        asm (conditional_data);

        symbol(&__mingw_SEH_error_handler, "__mingw_SEH_error_handler");
        if (guarded_call.len != 0) asm (guarded_call);

        symbol(&__do_global_ctors, "__do_global_ctors");
        symbol(&__do_global_dtors, "__do_global_dtors");
        symbol(&__main, "__main");
        symbol(&_pei386_runtime_relocator, "_pei386_runtime_relocator");

        symbol(&leaveArguments, "_setargv");
        symbol(&leaveArguments, "_wsetargv");
        symbol(&expandArguments, "__setargv");
        symbol(&expandArguments, "__wsetargv");
        symbol(&WindowsProgram(u8).main, "main");
        symbol(&WindowsProgram(u16).main, "wmain");

        symbol(&_ValidateImageBase, "_ValidateImageBase");
        symbol(&_FindPESection, "_FindPESection");
        symbol(&_FindPESectionByName, "_FindPESectionByName");
        symbol(&_FindPESectionExec, "_FindPESectionExec");
        symbol(&__mingw_GetSectionForAddress, "__mingw_GetSectionForAddress");
        symbol(&__mingw_GetSectionCount, "__mingw_GetSectionCount");
        symbol(&_GetPEImageBase, "_GetPEImageBase");
        symbol(&_IsNonwritableInCurrentImage, "_IsNonwritableInCurrentImage");
        symbol(&__mingw_enum_import_library_names, "__mingw_enum_import_library_names");

        symbol(&_matherr, "_matherr");
        symbol(&__mingw_raise_matherr, "__mingw_raise_matherr");
        symbol(&__mingw_setusermatherr, "__mingw_setusermatherr");
        if (arch.isX86()) {
            symbol(&_fpreset, "_fpreset");
            symbol(&_fpreset, "fpreset");
        }

        symbol(&RtlSecureZeroMemory, "RtlSecureZeroMemory");
        symbol(&guard_flow.check_pointer, "__guard_check_icall_fptr");
        if (arch == .x86_64) symbol(&guard_flow.dispatch_pointer, "__guard_dispatch_icall_fptr");

        symbol(&mingw_getsp, "mingw_getsp");
        switch (arch) {
            .thumb, .aarch64 => {
                symbol(&__mingw_setjmp, "__mingw_setjmp");
                symbol(&__mingw_longjmp, "__mingw_longjmp");
            },
            else => {},
        }

        symbol(&DllMain, "DllMain");
        symbol(&environments.narrow_pointer, start.import_prefix ++ "__initenv");
        symbol(&environments.wide_pointer, start.import_prefix ++ "__winitenv");
        symbolAndImport(&__p___initenv, "__p___initenv");
        symbolAndImport(&__p___winitenv, "__p___winitenv");
        symbolAndImport(&_onexit, "_onexit");
        symbolAndImport(&_onexit, "onexit");
        symbolAndImport(&__getmainargs, "__getmainargs");
        symbolAndImport(&__wgetmainargs, "__wgetmainargs");
        symbolAndImport(&_amsg_exit, "_amsg_exit");
        symbolAndImport(&at_quick_exit, "at_quick_exit");
        symbolAndImport(&_assert, "_assert");
    }
}

/// Also the pointer that code compiled with `dllimport` reads.
inline fn symbolAndImport(comptime function: anytype, comptime name: []const u8) void {
    symbol(function, name);
    symbol(&Import(@TypeOf(function), function).pointer, start.import_prefix ++ name);
}

fn Import(comptime Pointer: type, comptime function: Pointer) type {
    return struct {
        const pointer: Pointer = function;
    };
}

const FILE = opaque {};
extern "c" fn __acrt_iob_func(number: c_uint) callconv(.c) *FILE;
extern "c" fn fprintf(file: *FILE, format: [*:0]const u8, ...) callconv(.c) c_int;
extern "c" fn fflush(file: ?*FILE) callconv(.c) c_int;
extern "c" fn _fileno(file: *FILE) callconv(.c) c_int;
extern "c" fn _setmode(fd: c_int, mode: c_int) callconv(.c) c_int;
extern "c" fn abort() callconv(.c) noreturn;
extern "c" fn _exit(code: c_int) callconv(.c) noreturn;
extern "c" fn calloc(count: usize, size: usize) callconv(.c) ?*anyopaque;
extern "c" fn free(pointer: ?*anyopaque) callconv(.c) void;

extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn TlsAlloc() callconv(.winapi) u32;
extern "kernel32" fn TlsFree(key: u32) callconv(.winapi) c_int;
extern "kernel32" fn TlsGetValue(key: u32) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn TlsSetValue(key: u32, value: ?*anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn InitializeCriticalSection(section: *CriticalSection) callconv(.winapi) void;
extern "kernel32" fn EnterCriticalSection(section: *CriticalSection) callconv(.winapi) void;
extern "kernel32" fn LeaveCriticalSection(section: *CriticalSection) callconv(.winapi) void;
extern "kernel32" fn DeleteCriticalSection(section: *CriticalSection) callconv(.winapi) void;
const CriticalSection = std.os.windows.CRITICAL_SECTION;

fn stderr() *FILE {
    return __acrt_iob_func(2);
}

/// In `crt2.obj` and `dllcrt2.obj`.
const startup = struct {
    extern var __mingw_module_is_dll: u8;
    extern fn atexit(function: ?start.Function) callconv(.c) c_int;
};

// --------------------------------------------------------------------------- Variables

/// What programs set to change the startup code, and its state.
const variables = struct {
    /// Whether `malloc` calls the handler of `_set_new_handler`.
    var _newmode: c_int = 0;
    /// Whether `*` and `?` in arguments stand for files. A program turns it on with -1.
    var _dowildcard: c_int = 0;
    var _commode: c_int = 0;
    var _fmode: c_int = 0;
    /// -1: every thread has its own locale.
    var __globallocalestatus: c_int = -2;
    /// 1 for programs with windows.
    var __mingw_app_type: c_int = 0;
    /// 1: `_matherr` below tells about errors of mathematical functions.
    var _MINGW_INSTALL_DEBUG_MATHERR: c_int = -1;
    /// Who runs the destructors of threads: 1 a shared libgcc, 2 this library.
    var _CRT_MT: c_int = 2;
    var _CRT_MT_OLD: c_int = 1;
    var __native_dllmain_reason: c_uint = std.math.maxInt(c_uint);
    var __native_vcclrit_reason: c_uint = std.math.maxInt(c_uint);
    var __native_startup_state: start.State = .uninitialized;
    var __native_startup_lock: ?*anyopaque = null;
};

/// The linker sorts sections by what is behind the `$`. Between the first and the last section of a
/// list come those of other objects.
const lists = struct {
    // Initializers of C, then of C++.
    var __xi_a: ?start.InitFunction linksection(".CRT$XIA") = null;
    var __xi_z: ?start.InitFunction linksection(".CRT$XIZ") = null;
    var __xc_a: ?start.Function linksection(".CRT$XCA") = null;
    var __xc_z: ?start.Function linksection(".CRT$XCZ") = null;
    // Initializers of the variables of a thread.
    var __xd_a: ?start.Function linksection(".CRT$XDA") = null;
    var __xd_z: ?start.Function linksection(".CRT$XDZ") = null;
    // What Windows calls for threads. `conditional_data` has `.CRT$XLB`, winpthreads `.CRT$XLF`.
    var __xl_a: ?start.TlsCallback linksection(".CRT$XLA") = null;
    var __xl_c: ?start.TlsCallback linksection(".CRT$XLC") = &__dyn_tls_init;
    var __xl_d: ?start.TlsCallback linksection(".CRT$XLD") = &__dyn_tls_dtor;
    var __xl_z: ?start.TlsCallback linksection(".CRT$XLZ") = null;

    // The first values of the variables of a thread. Pointers, so that these are aligned like one.
    var _tls_start: ?*anyopaque linksection(".tls") = null;
    var _tls_end: ?*anyopaque linksection(".tls$ZZZ") = null;
    var _tls_index: u32 = 0;

    /// `IMAGE_TLS_DIRECTORY`. The linker puts its address into the headers, and stores the alignment.
    const _tls_used: TlsDirectory linksection(".rdata$T") = .{
        .first = &_tls_start,
        .end = &_tls_end,
        .index = &_tls_index,
        // The callbacks start after the null of `__xl_a`.
        .callbacks = @as([*:null]?start.TlsCallback, @ptrCast(&__xl_a)) + 1,
        .zeros = 0,
        .flags = 0,
    };

    /// Null in a program that defines it so: no initializers for the first thread.
    const __dyn_tls_init_callback: ?start.TlsCallback = &__dyn_tls_init;
};

const TlsDirectory = extern struct {
    first: *?*anyopaque,
    end: *?*anyopaque,
    index: *u32,
    callbacks: [*:null]?start.TlsCallback,
    zeros: u32,
    flags: u32,
};

// --------------------------------------------------------------------------- Assembly

/// In assembly, names have what the compiler adds to them elsewhere.
const u = if (arch == .x86) "_" else "";
const address = if (@sizeOf(usize) == 8) ".quad " else ".long ";
/// The linker leaves no room between the entries of a list only if they are aligned like a pointer.
const entry_start = if (@sizeOf(usize) == 8) ".balign 8\n.quad " else ".balign 4\n.long ";

/// Entries of lists that may only be there if something uses what they are for: the linker keeps an
/// associative section if it keeps the one with the symbol.
///
/// `__mingw_initcharmax`: <locale.h> refers to it where `char` is unsigned. Then `localeconv` says
/// 255 for what the locale leaves open, not 127.
///
/// `__dso_handle`: the destructors below use it.
const conditional_data =
    ".section \".data$" ++ u ++ "__mingw_initcharmax\",\"dw\",discard," ++ u ++ "__mingw_initcharmax\n" ++
    ".globl " ++ u ++ "__mingw_initcharmax\n" ++
    ".globl " ++ u ++ "_charmax\n" ++
    ".balign 4\n" ++
    u ++ "__mingw_initcharmax:\n.long 0\n" ++
    u ++ "_charmax:\n.long 255\n" ++
    ".section \".CRT$XIC\",\"dr\",associative," ++ u ++ "__mingw_initcharmax\n" ++
    entry_start ++ u ++ "__lconv_init\n" ++
    ".section \".data$" ++ u ++ "__dso_handle\",\"dw\",discard," ++ u ++ "__dso_handle\n" ++
    ".globl " ++ u ++ "__dso_handle\n" ++
    ".balign 8\n" ++
    u ++ "__dso_handle:\n" ++ address ++ "0\n" ++
    ".section \".CRT$XLB\",\"dr\",associative," ++ u ++ "__dso_handle\n" ++
    entry_start ++ u ++ "__mingw_tls_atexit" ++ (if (arch == .x86) "@12" else "") ++ "\n" ++
    ".text\n";

/// `int __mingw_run_with_handler(int (*function)(void))` calls the function. Its unwind information
/// names `__mingw_SEH_error_handler`, which so gets all exceptions that nothing in the function
/// handles. Sig has no way to say that of its own functions.
///
/// The `nop` is needed: Windows does not ask the handler if the call returns to an epilogue.
const guarded_call = switch (arch) {
    .x86_64 => guarded_call_start ++
        \\subq $40, %rsp
        \\.seh_stackalloc 40
        \\.seh_endprologue
        \\callq *%rcx
        \\nop
        \\addq $40, %rsp
        \\retq
        \\
    ++ guarded_call_end,
    .aarch64 => guarded_call_start ++
        \\stp x29, x30, [sp, #-16]!
        \\.seh_save_fplr_x 16
        \\mov x29, sp
        \\.seh_set_fp
        \\.seh_endprologue
        \\blr x0
        \\nop
        \\.seh_startepilogue
        \\ldp x29, x30, [sp], #16
        \\.seh_save_fplr_x 16
        \\.seh_endepilogue
        \\ret
        \\
    ++ guarded_call_end,
    else => "",
};
const guarded_call_start =
    \\.section ".text$__mingw_run_with_handler","xr",discard,__mingw_run_with_handler
    \\.globl __mingw_run_with_handler
    \\.def __mingw_run_with_handler
    \\.scl 2
    \\.type 32
    \\.endef
    \\.balign 16
    \\__mingw_run_with_handler:
    \\.seh_proc __mingw_run_with_handler
    \\.seh_handler __mingw_SEH_error_handler, @except
    \\
;
const guarded_call_end =
    \\.seh_endproc
    \\.text
    \\
;

// --------------------------------------------------------------------------- Exceptions

/// Lets Windows' C runtime call the handler that the program gave to `signal` for an exception.
fn __mingw_SEH_error_handler(
    record: *start.ExceptionRecord,
    _: ?*anyopaque,
    context: ?*anyopaque,
    _: ?*anyopaque,
) callconv(start.c_realigned) c_int {
    const exception_continue_execution = 0;
    const exception_continue_search = 1;
    if (record.flags & start.ExceptionRecord.unwinding != 0) return exception_continue_search;

    // It is made for a filter of `__except`, but calls the handler itself.
    var pointers: start.ExceptionPointers = .{ .record = record, .context = context };
    return switch (_XcptFilter(record.code, &pointers)) {
        start.continue_search => exception_continue_search,
        start.continue_execution => exception_continue_execution,
        // As the programs of Microsoft's compiler.
        else => _exit(@bitCast(record.code)),
    };
}
extern "c" fn _XcptFilter(code: c_ulong, pointers: *start.ExceptionPointers) callconv(.c) c_int;

// --------------------------------------------------------------------------- Threads

fn __dyn_tls_init(instance: ?*anyopaque, reason: u32, reserved: ?*anyopaque) callconv(.winapi) void {
    const linked = struct {
        extern var _CRT_MT: c_int;
    };
    if (linked._CRT_MT != 2) linked._CRT_MT = 2;

    switch (reason) {
        Reason.process_attach => _ = thread_keys.callback(instance, reason, reserved),
        Reason.thread_attach => {
            var at = @intFromPtr(&lists.__xd_a) + @sizeOf(usize);
            const end = @intFromPtr(&lists.__xd_z);
            while (at != end) : (at += @sizeOf(usize)) {
                if (@as(*const ?start.Function, @ptrFromInt(at)).*) |function| function();
            }
        },
        else => {},
    }
}

fn __dyn_tls_dtor(instance: ?*anyopaque, reason: u32, reserved: ?*anyopaque) callconv(.winapi) void {
    if (reason != Reason.thread_detach and reason != Reason.process_detach) return;
    _ = thread_keys.callback(instance, reason, reserved);
}

/// Of Microsoft's compiler, for destructors of a thread. mingw-w64 does not call them either.
fn __tlregdtor(_: ?start.Function) callconv(.c) c_int {
    return 0;
}

/// Destructors for the keys of `TlsAlloc`, which GCC's library uses.
const thread_keys = struct {
    const Destructor = *const fn (?*anyopaque) callconv(.c) void;
    const Key = extern struct {
        key: u32,
        destructor: Destructor,
        next: ?*Key,
    };

    var mutex: CriticalSection = undefined;
    var is_ready = false;
    var keys: ?*Key = null;

    fn add(key: u32, destructor: Destructor) callconv(.c) c_int {
        if (!@atomicLoad(bool, &is_ready, .acquire)) return 0;
        const new: *Key = @ptrCast(@alignCast(calloc(1, @sizeOf(Key)) orelse return -1));
        new.* = .{ .key = key, .destructor = destructor, .next = null };
        EnterCriticalSection(&mutex);
        defer LeaveCriticalSection(&mutex);
        new.next = keys;
        keys = new;
        return 0;
    }

    fn addOptional(key: u32, destructor: ?Destructor) callconv(.c) c_int {
        return add(key, destructor orelse return 0);
    }

    fn remove(key: u32) callconv(.c) c_int {
        if (!@atomicLoad(bool, &is_ready, .acquire)) return 0;
        EnterCriticalSection(&mutex);
        defer LeaveCriticalSection(&mutex);
        var link = &keys;
        while (link.*) |entry| : (link = &entry.next) {
            if (entry.key != key) continue;
            link.* = entry.next;
            free(entry);
            break;
        }
        return 0;
    }

    fn run() void {
        if (!@atomicLoad(bool, &is_ready, .acquire)) return;
        EnterCriticalSection(&mutex);
        defer LeaveCriticalSection(&mutex);
        var next = keys;
        while (next) |entry| : (next = entry.next) {
            const value = TlsGetValue(entry.key);
            if (GetLastError() != 0) continue;
            if (value != null) entry.destructor(value);
        }
    }

    fn callback(_: ?*anyopaque, reason: u32, _: ?*anyopaque) callconv(.c) c_int {
        switch (reason) {
            Reason.process_attach => {
                if (!is_ready) InitializeCriticalSection(&mutex);
                @atomicStore(bool, &is_ready, true, .release);
            },
            Reason.process_detach => {
                run();
                if (is_ready) {
                    while (keys) |entry| {
                        keys = entry.next;
                        free(entry);
                    }
                    @atomicStore(bool, &is_ready, false, .release);
                    DeleteCriticalSection(&mutex);
                }
            },
            Reason.thread_attach => resetFloats(),
            Reason.thread_detach => run(),
            else => {},
        }
        return 1;
    }

    fn resetFloats() void {
        const linked = struct {
            extern "c" fn _fpreset() callconv(.c) void;
        };
        linked._fpreset();
    }
};

/// Destructors of C++ objects, global ones and those of threads.
const destructors = struct {
    const thiscall: std.lang.CallingConvention = if (arch == .x86) .{ .x86_thiscall_mingw = .{} } else .c;
    const Function = *const fn (?*anyopaque) callconv(thiscall) void;
    const Entry = extern struct {
        function: Function,
        object: ?*anyopaque,
        next: ?*Entry,
    };

    /// In `conditional_data`.
    extern var __dso_handle: ?*anyopaque;
    const no_key = std.math.maxInt(u32);

    var mutex: CriticalSection = undefined;
    var is_ready = false;
    var global: ?*Entry = null;
    /// Of a pointer to the list of the thread.
    var key: u32 = no_key;

    fn create(function: Function, object: ?*anyopaque) ?*Entry {
        const entry: *Entry = @ptrCast(@alignCast(calloc(1, @sizeOf(Entry)) orelse return null));
        entry.* = .{ .function = function, .object = object, .next = null };
        return entry;
    }

    fn check(dso: ?*anyopaque) void {
        if (dso == null or dso == @as(?*anyopaque, @ptrCast(&__dso_handle))) return;
        const linked = struct {
            extern fn _assert(message: [*:0]const u8, file: [*:0]const u8, line: c_uint) callconv(.c) void;
        };
        linked._assert("!dso || dso == &__dso_handle", "crt.sig", @src().line);
    }

    fn add(function: Function, object: ?*anyopaque, dso: ?*anyopaque) callconv(.c) c_int {
        if (!is_ready) return 1;
        check(dso);
        const entry = create(function, object) orelse return 1;
        EnterCriticalSection(&mutex);
        defer LeaveCriticalSection(&mutex);
        entry.next = global;
        global = entry;
        return 0;
    }

    fn addOfThread(function: Function, object: ?*anyopaque, dso: ?*anyopaque) callconv(.c) c_int {
        if (!is_ready) return 1;
        check(dso);
        const list = ofThread() orelse new: {
            const memory = calloc(1, @sizeOf(?*Entry)) orelse return 1;
            _ = TlsSetValue(key, memory);
            break :new @as(*?*Entry, @ptrCast(@alignCast(memory)));
        };
        const entry = create(function, object) orelse return 1;
        entry.next = list.*;
        list.* = entry;
        return 0;
    }

    fn ofThread() ?*?*Entry {
        return @ptrCast(@alignCast(TlsGetValue(key)));
    }

    /// A destructor can add others.
    fn run(list: *?*Entry) void {
        while (list.*) |entry| {
            list.* = entry.next;
            entry.function(entry.object);
            free(entry);
        }
    }

    fn runOfThread() void {
        if (ofThread()) |list| {
            run(list);
            free(@ptrCast(list));
        }
        _ = TlsSetValue(key, null);
    }

    extern "c" fn _register_thread_local_exe_atexit_callback(function: start.TlsCallback) callconv(.c) void;

    /// `exit` of a program calls this before all functions of `atexit`.
    fn atExit(_: ?*anyopaque, reason: u32, _: ?*anyopaque) callconv(.winapi) void {
        if (reason != Reason.process_detach) return;
        runOfThread();
        _ = TlsFree(key);
        run(&global);
    }

    /// A DLL runs the destructors when it goes. In a program `atExit` does, so that `_exit` and
    /// `ExitProcess` do not run them. Nobody runs those of threads that are still there: threads with
    /// destructors in a DLL have to end before the DLL goes. Microsoft's runtime does the same.
    fn callback(instance: ?*anyopaque, reason: u32, _: ?*anyopaque) callconv(.winapi) void {
        const is_dll = startup.__mingw_module_is_dll != 0;
        switch (reason) {
            Reason.process_attach => {
                if (!is_ready) {
                    InitializeCriticalSection(&mutex);
                    __dso_handle = instance;
                    key = TlsAlloc();
                    // A second call in the same process would end it.
                    if (!is_dll) _register_thread_local_exe_atexit_callback(&atExit);
                }
                is_ready = true;
            },
            Reason.process_detach => {
                if (is_dll) {
                    runOfThread();
                    run(&global);
                    _ = TlsFree(key);
                }
                if (is_ready) {
                    is_ready = false;
                    DeleteCriticalSection(&mutex);
                }
            },
            Reason.thread_detach => runOfThread(),
            else => {},
        }
    }
};

// --------------------------------------------------------------------------- Constructors of GCC

/// By the linker: -1 or a count, then functions, then null.
const constructors = struct {
    extern const __CTOR_LIST__: usize;
    extern const __DTOR_LIST__: usize;

    fn of(list: *const usize) [*]const ?start.Function {
        return @ptrCast(@as([*]const usize, @ptrCast(list)) + 1);
    }

    var next_destructor: usize = 0;
    var is_done = false;
};

fn __do_global_dtors() callconv(.c) void {
    const functions = constructors.of(&constructors.__DTOR_LIST__);
    while (functions[constructors.next_destructor]) |function| {
        function();
        constructors.next_destructor += 1;
    }
}

fn __do_global_ctors() callconv(.c) void {
    const functions = constructors.of(&constructors.__CTOR_LIST__);
    var count: usize = @as(u32, @truncate(constructors.__CTOR_LIST__));
    if (count == std.math.maxInt(u32)) {
        count = 0;
        while (functions[count] != null) count += 1;
    }
    while (count > 0) {
        count -= 1;
        functions[count].?();
    }
    _ = startup.atexit(&__do_global_dtors);
}

/// GCC lets `main` call it too.
fn __main() callconv(.c) void {
    if (constructors.is_done) return;
    constructors.is_done = true;
    __do_global_ctors();
}

// --------------------------------------------------------------------------- Pseudo relocations

/// Data of a DLL that the program uses without `dllimport`: the linker puts the address of the import
/// slot where that of the data belongs, and makes a list of such places.
const pseudo = struct {
    // By the linker, like the list between them.
    extern const __RUNTIME_PSEUDO_RELOC_LIST__: u8;
    extern const __RUNTIME_PSEUDO_RELOC_LIST_END__: u8;

    /// `*(image + target) += addend`, for 32 bits.
    const Old = extern struct { addend: u32, target: u32 };
    /// `*(image + target) += *(image + slot) - (image + slot)`
    const Item = extern struct { slot: u32, target: u32, bits: u32 };
    /// Before the items, in lists that have it.
    const Header = extern struct { zero_1: u32, zero_2: u32, version: u32 };

    const page_readonly = 0x02;
    const page_readwrite = 0x04;
    const page_writecopy = 0x08;
    const page_execute_readwrite = 0x40;
    const page_execute_writecopy = 0x80;

    /// `MEMORY_BASIC_INFORMATION`
    const MemoryInfo = extern struct {
        base: ?*anyopaque,
        allocation_base: ?*anyopaque,
        allocation_protection: u32,
        size: usize,
        state: u32,
        protection: u32,
        type: u32,
    };
    extern "kernel32" fn VirtualQuery(at: ?*const anyopaque, info: *MemoryInfo, size: usize) callconv(.winapi) usize;
    extern "kernel32" fn VirtualProtect(at: ?*anyopaque, size: usize, new: u32, old: *u32) callconv(.winapi) c_int;

    /// A section that is writable now.
    const Open = struct {
        start: usize,
        size: usize,
        base: ?*anyopaque,
        region: usize,
        /// 0: it was writable before.
        old: u32,

        fn close(open: *const Open) void {
            if (open.old == 0) return;
            var ignored: u32 = undefined;
            _ = VirtualProtect(open.base, open.region, open.old, &ignored);
        }
    };

    const Memory = struct {
        sections: [32]Open = undefined,
        count: usize = 0,

        fn write(memory: *Memory, target: usize, bytes: []const u8) void {
            const known = for (memory.sections[0..memory.count]) |*section| {
                if (target >= section.start and target - section.start < section.size) break true;
            } else false;
            if (!known) {
                // For more sections than there is room for, one write at a time.
                if (memory.count == memory.sections.len) {
                    memory.count -= 1;
                    memory.sections[memory.count].close();
                }
                memory.sections[memory.count] = makeWritable(target);
                memory.count += 1;
            }
            @memcpy(@as([*]u8, @ptrFromInt(target))[0..bytes.len], bytes);
        }

        fn close(memory: *const Memory) void {
            for (memory.sections[0..memory.count]) |*section| section.close();
        }
    };

    fn makeWritable(target: usize) Open {
        const image: Image = .own();
        const section = image.sectionAt(target -% @intFromPtr(image.bytes)) orelse
            fail("Address %p has no image-section", .{@as(?*anyopaque, @ptrFromInt(target))});
        const first = image.bytes + section.virtual_address;
        var open: Open = .{
            .start = @intFromPtr(first),
            .size = section.virtual_size,
            .base = null,
            .region = 0,
            .old = 0,
        };
        var info: MemoryInfo = undefined;
        if (VirtualQuery(first, &info, @sizeOf(MemoryInfo)) == 0) fail(
            "  VirtualQuery failed for %d bytes at address %p",
            .{ @as(c_int, @bitCast(section.virtual_size)), @as(*const anyopaque, first) },
        );
        switch (info.protection) {
            page_execute_readwrite, page_readwrite, page_execute_writecopy, page_writecopy => return open,
            else => {},
        }
        const new: u32 = if (info.protection == page_readonly) page_readwrite else page_execute_readwrite;
        open.base = info.base;
        open.region = info.size;
        if (VirtualProtect(info.base, info.size, new, &open.old) == 0) fail(
            "  VirtualProtect failed with code 0x%x",
            .{GetLastError()},
        );
        return open;
    }

    fn fail(format: [*:0]const u8, args: anytype) noreturn {
        _ = fprintf(stderr(), "Mingw-w64 runtime failure:\n");
        _ = @call(.auto, fprintf, .{ stderr(), format } ++ args);
        abort();
    }

    fn apply(list: []const u8, image: usize) void {
        // The smallest list has one old item.
        if (list.len < @sizeOf(Old)) return;
        var memory: Memory = .{};
        defer memory.close();

        var at: usize = 0;
        if (list.len >= @sizeOf(Header)) {
            const header = itemAt(Header, list, 0);
            if (header.zero_1 == 0 and header.zero_2 == 0) switch (header.version) {
                // Old items.
                0 => at = @sizeOf(Header),
                1 => {
                    at = @sizeOf(Header);
                    while (at < list.len) : (at += @sizeOf(Item)) correct(&memory, itemAt(Item, list, at), image);
                    return;
                },
                else => |version| fail("  Unknown pseudo relocation protocol version %d.\n", .{version}),
            };
        }
        while (at < list.len) : (at += @sizeOf(Old)) {
            const item = itemAt(Old, list, at);
            const target = image + item.target;
            const value = @as(*align(1) const u32, @ptrFromInt(target)).* +% item.addend;
            memory.write(target, std.mem.asBytes(&value));
        }
    }

    fn itemAt(comptime T: type, list: []const u8, at: usize) T {
        return @as(*align(1) const T, @ptrCast(list[at..].ptr)).*;
    }

    fn correct(memory: *Memory, item: Item, image: usize) void {
        const target = image + item.target;
        const slot = image + item.slot;
        const import = @as(*align(1) const usize, @ptrFromInt(slot)).*;
        const bits = item.bits & 0xff;
        const old: isize = switch (bits) {
            8 => @as(*const i8, @ptrFromInt(target)).*,
            16 => @as(*align(1) const i16, @ptrFromInt(target)).*,
            32 => @as(*align(1) const i32, @ptrFromInt(target)).*,
            64 => if (@sizeOf(usize) == 8) @as(*align(1) const isize, @ptrFromInt(target)).* else failSize(bits),
            else => failSize(bits),
        };
        const new = old -% @as(isize, @bitCast(slot)) +% @as(isize, @bitCast(import));
        // The place may hold a distance or an address: any number that fits with or without a sign.
        if (bits < @bitSizeOf(usize)) {
            const limit = @as(isize, 1) << @intCast(bits - 1);
            if (new < -limit or @divFloor(new, 2) >= limit) fail(
                "%d bit pseudo relocation at %p out of range, targeting %p, yielding the value %p.\n",
                .{
                    bits,
                    @as(?*anyopaque, @ptrFromInt(target)),
                    @as(?*anyopaque, @ptrFromInt(import)),
                    @as(?*anyopaque, @ptrFromInt(@as(usize, @bitCast(new)))),
                },
            );
        }
        memory.write(target, std.mem.asBytes(&new)[0 .. bits / 8]);
    }

    fn failSize(bits: u32) noreturn {
        fail("  Unknown pseudo relocation bit size %d.\n", .{bits});
    }

    var is_done = false;
};

/// The name of this function tells the linker that it can make the list.
fn _pei386_runtime_relocator() callconv(.c) void {
    if (pseudo.is_done) return;
    pseudo.is_done = true;
    const list: [*]const u8 = @ptrCast(&pseudo.__RUNTIME_PSEUDO_RELOC_LIST__);
    const size = @intFromPtr(&pseudo.__RUNTIME_PSEUDO_RELOC_LIST_END__) - @intFromPtr(list);
    pseudo.apply(list[0..size], @intFromPtr(Image.own().bytes));
}

// --------------------------------------------------------------------------- Programs

/// A program that links an object of Microsoft's compiler named `setargv.obj` gets `__setargv`.
fn leaveArguments() callconv(.c) c_int {
    return 0;
}

fn expandArguments() callconv(.c) c_int {
    const linked = struct {
        extern var _dowildcard: c_int;
    };
    linked._dowildcard = 1;
    return 0;
}

/// `main` or `wmain` of programs that have `WinMain` or `wWinMain` instead.
fn WindowsProgram(comptime Char: type) type {
    return struct {
        fn main(_: c_int, _: ?*anyopaque, _: ?*anyopaque) callconv(.c) c_int {
            const instance = Image.own().bytes;
            const line = if (commandLine()) |all| skipName(Char, all, isLead) else &empty;

            const windows = std.os.windows;
            const show_default = 10; // SW_SHOWDEFAULT
            var info: windows.STARTUPINFOW = undefined;
            linked.GetStartupInfoW(&info);
            const show: c_int = if (info.dwFlags & windows.STARTF_USESHOWWINDOW != 0) info.wShowWindow else show_default;

            return if (Char == u16)
                linked.wWinMain(instance, null, line, show)
            else
                linked.WinMain(instance, null, line, show);
        }

        const empty = [_:0]Char{};

        fn commandLine() ?[*:0]const Char {
            return if (Char == u16) linked.__p__wcmdln().* else linked.__p__acmdln().*;
        }

        const linked = struct {
            extern fn WinMain(instance: *const anyopaque, previous: ?*anyopaque, line: [*:0]const u8, show: c_int) callconv(.winapi) c_int;
            extern fn wWinMain(instance: *const anyopaque, previous: ?*anyopaque, line: [*:0]const u16, show: c_int) callconv(.winapi) c_int;
            extern "c" fn __p__acmdln() callconv(.c) *?[*:0]const u8;
            extern "c" fn __p__wcmdln() callconv(.c) *?[*:0]const u16;
            extern "kernel32" fn GetStartupInfoW(info: *std.os.windows.STARTUPINFOW) callconv(.winapi) void;
            extern "kernel32" fn IsDBCSLeadByte(char: u8) callconv(.winapi) c_int;
        };

        fn isLead(char: u8) bool {
            return linked.IsDBCSLeadByte(char) != 0;
        }
    };
}

/// The arguments of a command line, without the name of the program.
fn skipName(comptime Char: type, line: [*:0]const Char, comptime isLeadByte: fn (u8) bool) [*:0]const Char {
    var rest = line;
    var is_quoted = false;
    while (rest[0] > ' ' or (rest[0] != 0 and is_quoted)) {
        if (rest[0] == '"') is_quoted = !is_quoted;
        // In some code pages the second byte of a character can look like a quotation mark.
        if (Char == u8 and isLeadByte(@intCast(rest[0])) and rest[1] != 0) rest += 1;
        rest += 1;
    }
    while (rest[0] != 0 and rest[0] <= ' ') rest += 1;
    return rest;
}

fn DllMain(_: ?*anyopaque, _: u32, _: ?*anyopaque) callconv(.winapi) c_int {
    return 1;
}

// --------------------------------------------------------------------------- Sections of the image

fn _ValidateImageBase(base: [*]const u8) callconv(.c) c_int {
    const image: Image = .{ .bytes = base };
    return @intFromBool(image.isValid() and (image.is64() orelse return 0) == (@sizeOf(usize) == 8));
}

fn ownImage() ?Image {
    const image: Image = .own();
    return if (_ValidateImageBase(image.bytes) != 0) image else null;
}

fn _FindPESection(base: [*]const u8, rva: usize) callconv(.c) ?*const Image.Section {
    const image: Image = .{ .bytes = base };
    return image.sectionAt(rva);
}

fn _FindPESectionByName(name: [*:0]const u8) callconv(.c) ?*const Image.Section {
    // Longer names are not in the header of the section.
    const wanted = std.mem.span(name);
    if (wanted.len > 8) return null;
    const image = ownImage() orelse return null;
    for (image.sections()) |*section| {
        if (std.mem.eql(u8, std.mem.sliceTo(&section.name, 0), wanted)) return section;
    }
    return null;
}

/// Number `index` of the sections with code.
fn _FindPESectionExec(index: usize) callconv(.c) ?*const Image.Section {
    const image = ownImage() orelse return null;
    var left = index;
    for (image.sections()) |*section| {
        if (section.flags & Image.Section.executable == 0) continue;
        if (left == 0) return section;
        left -= 1;
    }
    return null;
}

fn __mingw_GetSectionForAddress(pointer: usize) callconv(.c) ?*const Image.Section {
    const image = ownImage() orelse return null;
    return image.sectionAt(pointer -% @intFromPtr(image.bytes));
}

fn __mingw_GetSectionCount() callconv(.c) c_int {
    const image = ownImage() orelse return 0;
    return @intCast(image.sections().len);
}

fn _GetPEImageBase() callconv(.c) ?[*]const u8 {
    const image = ownImage() orelse return null;
    return image.bytes;
}

fn _IsNonwritableInCurrentImage(pointer: usize) callconv(.c) c_int {
    const section = __mingw_GetSectionForAddress(pointer) orelse return 0;
    return @intFromBool(section.flags & Image.Section.writable == 0);
}

/// The name of DLL number `index` that the image imports from.
fn __mingw_enum_import_library_names(index: c_int) callconv(.c) ?[*:0]const u8 {
    // IMAGE_IMPORT_DESCRIPTOR
    const Descriptor = extern struct { names: u32, time: u32, forwarder: u32, library: u32, slots: u32 };
    const image = ownImage() orelse return null;
    const directory = image.directory(Image.Directory.import) orelse return null;
    if (directory.address == 0 or image.sectionAt(directory.address) == null) return null;
    var import: [*]align(1) const Descriptor = @ptrCast(image.bytes + directory.address);
    var left = index;
    while (import[0].time != 0 or import[0].library != 0) : (import += 1) {
        if (left <= 0) return @ptrCast(image.bytes + import[0].library);
        left -= 1;
    }
    return null;
}

// --------------------------------------------------------------------------- Errors of mathematical functions

/// `struct _exception`
const MathError = extern struct {
    kind: c_int,
    name: ?[*:0]const u8,
    arg1: f64,
    arg2: f64,
    result: f64,
};
const MathHandler = *const fn (*MathError) callconv(.c) c_int;

fn _matherr(e: *MathError) callconv(.c) c_int {
    const kind: [*:0]const u8 = switch (e.kind) {
        1 => "Argument domain error (DOMAIN)",
        2 => "Argument singularity (SIGN)",
        3 => "Overflow range error (OVERFLOW)",
        4 => "The result is too small to be represented (UNDERFLOW)",
        5 => "Total loss of significance (TLOSS)",
        6 => "Partial loss of significance (PLOSS)",
        else => "Unknown error",
    };
    _ = fprintf(
        stderr(),
        "_matherr(): %s in %s(%g, %g)  (retval=%g)\n",
        kind,
        e.name,
        e.arg1,
        e.arg2,
        e.result,
    );
    return 0;
}

var math_handler: ?MathHandler = null;

/// For the mathematical functions of this library; Windows' runtime calls the handler for its own.
fn __mingw_raise_matherr(kind: c_int, name: ?[*:0]const u8, arg1: f64, arg2: f64, result: f64) callconv(.c) void {
    const handler = math_handler orelse return;
    var e: MathError = .{ .kind = kind, .name = name, .arg1 = arg1, .arg2 = arg2, .result = result };
    _ = handler(&e);
}

fn __mingw_setusermatherr(handler: ?MathHandler) callconv(.c) void {
    math_handler = handler;
    __setusermatherr(handler);
}
extern "c" fn __setusermatherr(handler: ?MathHandler) callconv(.c) void;

/// Windows' own sets the x87 to a mantissa of 53 bits, but `long double` has 64 here.
fn _fpreset() callconv(.c) void {
    asm volatile ("fninit");
}

// --------------------------------------------------------------------------- Small functions

/// The compiler may not leave it out, even if nobody reads the memory again.
fn RtlSecureZeroMemory(pointer: ?[*]u8, size: usize) callconv(.winapi) ?[*]u8 {
    if (size != 0) {
        @memset(pointer.?[0..size], 0);
        asm volatile (""
            :
            : [pointer] "r" (pointer),
            : .{ .memory = true });
    }
    return pointer;
}

/// Objects compiled with Control Flow Guard call these before, or instead of, a function whose address
/// they computed. Windows replaces the pointers in images that have it turned on. In assembly, as no
/// register may change.
const guard_flow = struct {
    fn check() callconv(.naked) void {
        asm volatile (switch (arch) {
                .thumb => "bx lr",
                else => "ret",
            });
    }
    /// The function is in `rax`.
    fn dispatch() callconv(.naked) void {
        asm volatile ("jmpq *%%rax");
    }
    const check_pointer: *const fn () callconv(.naked) void = &check;
    const dispatch_pointer: *const fn () callconv(.naked) void = &dispatch;
};

/// The stack pointer of the caller: the frame that `setjmp` of <setjmp.h> stores.
fn mingw_getsp() callconv(.naked) void {
    asm volatile (switch (arch) {
            .x86_64 =>
            \\ leaq 8(%%rsp), %%rax
            \\ retq
            ,
            .x86 =>
            \\ leal 4(%%esp), %%eax
            \\ retl
            ,
            .aarch64 =>
            \\ mov x0, sp
            \\ ret
            ,
            .thumb =>
            \\ mov r0, sp
            \\ bx lr
            ,
            else => unreachable,
        });
}

/// `setjmp` and `longjmp` of <setjmp.h> on ARM, where those of Windows need unwind information. The
/// first word of the `jmp_buf`, the frame, is 0: `longjmp` of Windows does not unwind then either.
fn __mingw_setjmp() callconv(.naked) void {
    asm volatile (if (arch == .aarch64)
            \\ str xzr, [x0]
            \\ stp x19, x20, [x0, #0x10]
            \\ stp x21, x22, [x0, #0x20]
            \\ stp x23, x24, [x0, #0x30]
            \\ stp x25, x26, [x0, #0x40]
            \\ stp x27, x28, [x0, #0x50]
            \\ stp x29, x30, [x0, #0x60]
            \\ mov x2, sp
            \\ str x2, [x0, #0x70]
            \\ mrs x2, fpcr
            \\ str w2, [x0, #0x78]
            \\ mrs x2, fpsr
            \\ str w2, [x0, #0x7c]
            \\ stp d8, d9, [x0, #0x80]
            \\ stp d10, d11, [x0, #0x90]
            \\ stp d12, d13, [x0, #0xa0]
            \\ stp d14, d15, [x0, #0xb0]
            \\ mov x0, #0
            \\ ret
        else
            \\ mov r1, #0
            \\ str r1, [r0]
            \\ str r4, [r0, #0x4]
            \\ str r5, [r0, #0x8]
            \\ str r6, [r0, #0xc]
            \\ str r7, [r0, #0x10]
            \\ str r8, [r0, #0x14]
            \\ str r9, [r0, #0x18]
            \\ str r10, [r0, #0x1c]
            \\ str r11, [r0, #0x20]
            \\ str sp, [r0, #0x24]
            \\ str lr, [r0, #0x28]
            \\ vmrs r2, fpscr
            \\ str r2, [r0, #0x2c]
            \\ vstr d8, [r0, #0x30]
            \\ vstr d9, [r0, #0x38]
            \\ vstr d10, [r0, #0x40]
            \\ vstr d11, [r0, #0x48]
            \\ vstr d12, [r0, #0x50]
            \\ vstr d13, [r0, #0x58]
            \\ vstr d14, [r0, #0x60]
            \\ vstr d15, [r0, #0x68]
            \\ mov r0, #0
            \\ bx lr
        );
}

fn __mingw_longjmp() callconv(.naked) void {
    asm volatile (if (arch == .aarch64)
            \\ ldp x19, x20, [x0, #0x10]
            \\ ldp x21, x22, [x0, #0x20]
            \\ ldp x23, x24, [x0, #0x30]
            \\ ldp x25, x26, [x0, #0x40]
            \\ ldp x27, x28, [x0, #0x50]
            \\ ldp x29, x30, [x0, #0x60]
            \\ ldr x2, [x0, #0x70]
            \\ mov sp, x2
            \\ ldr w2, [x0, #0x78]
            \\ msr fpcr, x2
            \\ ldr w2, [x0, #0x7c]
            \\ msr fpsr, x2
            \\ ldp d8, d9, [x0, #0x80]
            \\ ldp d10, d11, [x0, #0x90]
            \\ ldp d12, d13, [x0, #0xa0]
            \\ ldp d14, d15, [x0, #0xb0]
            \\ mov x0, x1
            \\ ret
        else
            \\ ldr r4, [r0, #0x4]
            \\ ldr r5, [r0, #0x8]
            \\ ldr r6, [r0, #0xc]
            \\ ldr r7, [r0, #0x10]
            \\ ldr r8, [r0, #0x14]
            \\ ldr r9, [r0, #0x18]
            \\ ldr r10, [r0, #0x1c]
            \\ ldr r11, [r0, #0x20]
            \\ ldr sp, [r0, #0x24]
            \\ ldr r2, [r0, #0x28]
            \\ ldr r3, [r0, #0x2c]
            \\ vmsr fpscr, r3
            \\ vldr d8, [r0, #0x30]
            \\ vldr d9, [r0, #0x38]
            \\ vldr d10, [r0, #0x40]
            \\ vldr d11, [r0, #0x48]
            \\ vldr d12, [r0, #0x50]
            \\ vldr d13, [r0, #0x58]
            \\ vldr d14, [r0, #0x60]
            \\ vldr d15, [r0, #0x68]
            \\ mov r0, r1
            \\ bx r2
        );
}

/// The environment that `main` got.
const environments = struct {
    var narrow: ?[*:null]?[*:0]u8 = null;
    var wide: ?[*:null]?[*:0]u16 = null;
    const narrow_pointer: *?[*:null]?[*:0]u8 = &narrow;
    const wide_pointer: *?[*:null]?[*:0]u16 = &wide;
};

fn __p___initenv() callconv(.c) *?[*:null]?[*:0]u8 {
    return &environments.narrow;
}

fn __p___winitenv() callconv(.c) *?[*:null]?[*:0]u16 {
    return &environments.wide;
}

/// Calls the `atexit` of the program or DLL.
fn _onexit(function: ?start.InitFunction) callconv(.c) ?start.InitFunction {
    return if (startup.atexit(@ptrCast(function)) == 0) function else null;
}

const arguments = struct {
    /// What `__getmainargs` gets: how `malloc` behaves.
    const Info = extern struct { new_mode: c_int };

    /// `_crt_argv_mode`
    fn mode(wildcards: c_int) c_int {
        const unexpanded = 1;
        const expanded = 2;
        return if (wildcards != 0) expanded else unexpanded;
    }

    extern "c" fn _initialize_narrow_environment() callconv(.c) c_int;
    extern "c" fn _initialize_wide_environment() callconv(.c) c_int;
    extern "c" fn _configure_narrow_argv(c_int) callconv(.c) c_int;
    extern "c" fn _configure_wide_argv(c_int) callconv(.c) c_int;
    extern "c" fn __p___argc() callconv(.c) *c_int;
    extern "c" fn __p___argv() callconv(.c) *?[*:null]?[*:0]u8;
    extern "c" fn __p___wargv() callconv(.c) *?[*:null]?[*:0]u16;
    extern "c" fn __p__environ() callconv(.c) *?[*:null]?[*:0]u8;
    extern "c" fn __p__wenviron() callconv(.c) *?[*:null]?[*:0]u16;
    extern "c" fn _set_new_mode(c_int) callconv(.c) c_int;
};

fn __getmainargs(
    argc: *c_int,
    argv: *?[*:null]?[*:0]u8,
    env: *?[*:null]?[*:0]u8,
    wildcards: c_int,
    info: *const arguments.Info,
) callconv(.c) c_int {
    _ = arguments._initialize_narrow_environment();
    _ = arguments._configure_narrow_argv(arguments.mode(wildcards));
    argc.* = arguments.__p___argc().*;
    argv.* = arguments.__p___argv().*;
    env.* = arguments.__p__environ().*;
    _ = arguments._set_new_mode(info.new_mode);
    return 0;
}

fn __wgetmainargs(
    argc: *c_int,
    argv: *?[*:null]?[*:0]u16,
    env: *?[*:null]?[*:0]u16,
    wildcards: c_int,
    info: *const arguments.Info,
) callconv(.c) c_int {
    _ = arguments._initialize_wide_environment();
    _ = arguments._configure_wide_argv(arguments.mode(wildcards));
    argc.* = arguments.__p___argc().*;
    argv.* = arguments.__p___wargv().*;
    env.* = arguments.__p__wenviron().*;
    _ = arguments._set_new_mode(info.new_mode);
    return 0;
}

fn _amsg_exit(code: c_int) callconv(.c) noreturn {
    _ = fprintf(stderr(), "runtime error %d\n", code);
    _exit(255);
}

/// A DLL cannot take the function back when it goes, so that it is never called there, as with
/// Microsoft's compiler.
fn at_quick_exit(function: ?start.Function) callconv(.c) c_int {
    const linked = struct {
        extern "c" fn _crt_at_quick_exit(function: ?start.Function) callconv(.c) c_int;
    };
    if (startup.__mingw_module_is_dll != 0) return 0;
    return linked._crt_at_quick_exit(function);
}

/// Windows' own writes nothing if stderr has one of the modes for Unicode. It can return: with
/// `_set_error_mode` it asks the user, who can ignore the error.
fn _assert(message: [*:0]const u8, file: [*:0]const u8, line: c_uint) callconv(.c) void {
    const Assert = fn ([*:0]const u8, [*:0]const u8, c_uint) callconv(.c) void;
    // The import library renames it.
    const original = @extern(*const *const Assert, .{ .name = start.import_prefix ++ "__msvcrt_assert" });
    const text = 0x4000; // _O_TEXT

    const stream = stderr();
    const fd = _fileno(stream);
    _ = fflush(stream);
    const old = _setmode(fd, text);
    original.*(message, file, line);
    _ = fflush(stream);
    if (_setmode(fd, old) != text) abort();
}

// --------------------------------------------------------------------------- Tests

test skipName {
    const isLead = struct {
        /// As in code page 932.
        fn isIt(char: u8) bool {
            return char >= 0x81 and char <= 0x9f;
        }
    }.isIt;
    const cases = [_][2][:0]const u8{
        .{ "", "" },
        .{ "program", "" },
        .{ "program.exe  a \"b c\" ", "a \"b c\" " },
        .{ "\"C:\\some where\\p.exe\" x", "x" },
        .{ "C:\\\"some where\"\\p.exe\t x", "x" },
        .{ "\"not closed x", "" },
        .{ "\x81\"a b", "b" },
        .{ "\xe9t\xe9 a", "a" },
    };
    for (cases) |case| {
        try std.testing.expectEqualStrings(case[1], std.mem.span(skipName(u8, case[0].ptr, isLead)));
    }
    const wide = std.unicode.utf8ToUtf16LeStringLiteral("\"a b\"  \u{e9} c");
    const rest = std.unicode.utf8ToUtf16LeStringLiteral("\u{e9} c");
    try std.testing.expectEqualSlices(u16, rest, std.mem.span(skipName(u16, wide, isLead)));
}
