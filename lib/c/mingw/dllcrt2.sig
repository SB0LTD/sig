//! `dllcrt2.obj`: what Windows calls of a DLL. An object of its own, not a part of `c.sig`.

const std = @import("std");
const start = @import("start.sig");
const shared = start.shared;
const Reason = start.Reason;

pub const panic = std.debug.no_panic;

comptime {
    @export(&DllMainCRTStartup, .{ .name = "DllMainCRTStartup" });
    @export(&_CRT_INIT, .{ .name = "_CRT_INIT" });
    @export(&atexit, .{ .name = "atexit" });
    @export(&is_dll, .{ .name = "__mingw_module_is_dll" });
}

/// Not in the root, where `std.start` would take `DllMain` for one in Sig.
const program = struct {
    extern fn DllMain(instance: ?*anyopaque, reason: u32, reserved: ?*anyopaque) callconv(.winapi) c_int;
};

/// `_onexit_table_t`
const ExitTable = extern struct { first: ?*anyopaque, last: ?*anyopaque, end: ?*anyopaque };
extern "c" fn _initialize_onexit_table(table: *ExitTable) callconv(.c) c_int;
extern "c" fn _register_onexit_function(table: *ExitTable, function: ?start.Function) callconv(.c) c_int;
extern "c" fn _execute_onexit_table(table: *ExitTable) callconv(.c) c_int;

var exit_table: ExitTable = .{ .first = null, .last = null, .end = null };
/// How often a process was attached and not yet detached.
var attached: c_int = 0;
var is_dll: u8 = 1;

fn _CRT_INIT(instance: ?*anyopaque, reason: u32, reserved: ?*anyopaque) callconv(.winapi) c_int {
    switch (reason) {
        Reason.process_attach => {
            const nested = start.lock();
            if (shared.__native_startup_state != .uninitialized) start._amsg_exit(31);
            const is_ready = initialize();
            start.unlock(nested);
            if (!is_ready) return 0;
            if (shared.__dyn_tls_init_callback) |callback| callback(instance, Reason.thread_attach, reserved);
            attached += 1;
        },
        Reason.process_detach => {
            if (attached <= 0) return 0;
            attached -= 1;
            const nested = start.lock();
            if (shared.__native_startup_state != .initialized) start._amsg_exit(31);
            _ = _execute_onexit_table(&exit_table);
            shared.__native_startup_state = .uninitialized;
            start.unlock(nested);
        },
        else => {},
    }
    return 1;
}

fn initialize() bool {
    shared.__native_startup_state = .initializing;
    start._pei386_runtime_relocator();
    if (_initialize_onexit_table(&exit_table) != 0) return false;
    if (start._initterm_e(&shared.__xi_a, &shared.__xi_z) != 0) return false;
    start._initterm(&shared.__xc_a, &shared.__xc_z);
    // Constructors of GCC.
    start.__main();
    shared.__native_startup_state = .initialized;
    return true;
}

fn DllMainCRTStartup(instance: ?*anyopaque, reason: u32, reserved: ?*anyopaque) callconv(start.winapi_realigned) c_int {
    if (reason == Reason.process_attach) shared.__mingw_app_type = 0;
    shared.__native_dllmain_reason = reason;
    const result = call(instance, reason, reserved);
    shared.__native_dllmain_reason = std.math.maxInt(c_uint);
    return result;
}

fn call(instance: ?*anyopaque, reason: u32, reserved: ?*anyopaque) c_int {
    if (reason == Reason.process_detach and attached <= 0) return 0;
    if (reason == Reason.process_attach or reason == Reason.thread_attach) {
        if (_CRT_INIT(instance, reason, reserved) == 0) return 0;
    }
    const result = program.DllMain(instance, reason, reserved);
    if (reason == Reason.process_attach and result == 0) {
        _ = program.DllMain(instance, Reason.process_detach, reserved);
        _ = _CRT_INIT(instance, Reason.process_detach, reserved);
    }
    if (reason == Reason.process_detach or reason == Reason.thread_detach) {
        return _CRT_INIT(instance, reason, reserved);
    }
    return result;
}

/// Not that of Windows' runtime, which would call the function after the DLL is gone.
fn atexit(function: ?start.Function) callconv(.c) c_int {
    return _register_onexit_function(&exit_table, function);
}
