//! DLLs that are loaded when the program first calls a function of them (`-delayload`). For each such
//! function the linker makes a call of `__delayLoadHelper2` with the import slot to fill.
//!
//! Follows mingw-w64's delayimp.c, which is in the public domain. That is derived from Microsoft's
//! delayhlp.cpp, which is free for users to modify and derive.

const std = @import("std");
const builtin = @import("builtin");
const symbol = @import("../../c.sig").symbol;
const Image = @import("start.sig").Image;

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&__delayLoadHelper2, "__delayLoadHelper2");
        symbol(&__FUnloadDelayLoadedDLL2, "__FUnloadDelayLoadedDLL2");
        symbol(&__HrLoadAllImportsForDll, "__HrLoadAllImportsForDll");
        symbol(&first_loaded, "__puiHead");
        symbol(&no_hooks.notify, "__pfnDliNotifyHook2");
        symbol(&no_hooks.failure, "__pfnDliFailureHook2");
    }
}

const Proc = *const fn () callconv(.winapi) isize;

/// `ImgDelayDescr`. All addresses are from the start of the image.
const Descriptor = extern struct {
    attributes: u32,
    name: u32,
    module: u32,
    slots: u32,
    names: u32,
    bound_slots: u32,
    /// The first values of `slots`, if the DLL can be unloaded.
    unload_slots: u32,
    time_stamp: u32,

    /// Else the descriptor is one of before Visual C++ 7, which has pointers.
    const has_addresses = 1;
};

/// `DelayLoadInfo`, for the hooks.
const Info = extern struct {
    size: u32,
    descriptor: *const Descriptor,
    slot: *?Proc,
    library: [*:0]const u8,
    is_by_name: c_int,
    proc: extern union { name: [*:0]const u8, ordinal: u32 },
    module: ?*anyopaque,
    result: ?Proc,
    last_error: u32,
};

const Event = enum(c_uint) {
    start_processing,
    pre_load_library,
    pre_get_proc_address,
    fail_load_library,
    fail_get_proc,
    end_processing,
};
const Hook = *const fn (event: Event, info: *Info) callconv(.winapi) ?Proc;

const no_hooks = struct {
    var notify: ?Hook = null;
    var failure: ?Hook = null;
};
/// A program defines its own.
const hooks = struct {
    extern var __pfnDliNotifyHook2: ?Hook;
    extern var __pfnDliFailureHook2: ?Hook;
};

/// `UnloadInfo`: a DLL that can be unloaded.
const Loaded = extern struct {
    next: ?*Loaded,
    descriptor: *const Descriptor,
};
var first_loaded: ?*Loaded = null;

extern "kernel32" fn GetLastError() callconv(.winapi) u32;
extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn FreeLibrary(module: ?*anyopaque) callconv(.winapi) c_int;
/// The name can be a number.
extern "kernel32" fn GetProcAddress(module: ?*anyopaque, name: usize) callconv(.winapi) ?Proc;
extern "kernel32" fn LocalAlloc(flags: c_uint, size: usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn LocalFree(memory: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn RaiseException(code: u32, flags: u32, count: u32, arguments: *const [1]usize) callconv(.winapi) void;

const ERROR_INVALID_PARAMETER = 87;
const ERROR_MOD_NOT_FOUND = 126;
const ERROR_PROC_NOT_FOUND = 127;

/// What is at `rva` in the image with this code.
fn at(comptime Pointer: type, rva: u32) Pointer {
    return @ptrCast(@alignCast(@constCast(Image.own().bytes + rva)));
}

/// An exception of Visual C++ that the program can handle, and then go on.
fn raise(code: u32, info: *Info) void {
    const severity_error = 0xc000_0000;
    const facility = 0x6d << 16;
    RaiseException(severity_error | facility | code, 0, 1, &.{@intFromPtr(info)});
}

fn notify(event: Event, info: *Info) ?Proc {
    const hook = hooks.__pfnDliNotifyHook2 orelse return null;
    return hook(event, info);
}

fn askForHelp(event: Event, info: *Info) ?Proc {
    info.last_error = GetLastError();
    const hook = hooks.__pfnDliFailureHook2 orelse return null;
    return hook(event, info);
}

fn __delayLoadHelper2(descriptor: *const Descriptor, slot: *?Proc) callconv(.winapi) ?Proc {
    var info: Info = .{
        .size = @sizeOf(Info),
        .descriptor = descriptor,
        .slot = slot,
        .library = at([*:0]const u8, descriptor.name),
        .is_by_name = 0,
        .proc = .{ .ordinal = 0 },
        .module = null,
        .result = null,
        .last_error = 0,
    };
    if (descriptor.attributes & Descriptor.has_addresses == 0) {
        raise(ERROR_INVALID_PARAMETER, &info);
        return null;
    }

    const index = (@intFromPtr(slot) - @intFromPtr(at([*]?Proc, descriptor.slots))) / @sizeOf(usize);
    const name = at([*]const usize, descriptor.names)[index];
    const proc_name = decodeName(name);
    switch (proc_name) {
        .ordinal => |ordinal| info.proc = .{ .ordinal = ordinal },
        .rva => |rva| {
            info.is_by_name = 1;
            // Before the name is a `u16`, a guess of its index in the DLL.
            info.proc = .{ .name = at([*:0]const u8, rva + 2) };
        },
    }

    const module_slot = at(*?*anyopaque, descriptor.module);
    var module = module_slot.*;
    var result = notify(.start_processing, &info);
    if (result == null) {
        if (module == null) {
            module = load(&info) orelse return info.result;
            const old = @atomicRmw(?*anyopaque, module_slot, .Xchg, module, .seq_cst);
            if (old == module) {
                // Another thread was faster. The DLL counts how often it was loaded.
                _ = FreeLibrary(module);
            } else if (descriptor.unload_slots != 0) {
                remember(descriptor);
            }
        }
        info.module = module;
        result = notify(.pre_get_proc_address, &info) orelse
            boundSlot(descriptor, module.?, index) orelse
            GetProcAddress(module, switch (proc_name) {
                .ordinal => |ordinal| ordinal,
                .rva => @intFromPtr(info.proc.name),
            }) orelse
            askForHelp(.fail_get_proc, &info);
        if (result == null) {
            raise(ERROR_PROC_NOT_FOUND, &info);
            // Who handled the exception may have put a function there.
            result = info.result;
        }
        slot.* = result;
    }

    info.last_error = 0;
    info.module = module;
    info.result = result;
    _ = notify(.end_processing, &info);
    return result;
}

/// Null if that failed, and a handler of the exception may have set `info.result`.
fn load(info: *Info) ?*anyopaque {
    if (notify(.pre_load_library, info)) |module| return @ptrFromInt(@intFromPtr(module));
    if (LoadLibraryA(info.library)) |module| return module;
    if (askForHelp(.fail_load_library, info)) |module| return @ptrFromInt(@intFromPtr(module));
    raise(ERROR_MOD_NOT_FOUND, info);
    return null;
}

/// An entry of the table of names.
const ProcName = union(enum) { ordinal: u16, rva: u32 };

fn decodeName(name: usize) ProcName {
    const is_ordinal = name >> (@bitSizeOf(usize) - 1) != 0;
    return if (is_ordinal) .{ .ordinal = @truncate(name) } else .{ .rva = @truncate(name) };
}

/// The address that a tool stored in advance, if the DLL is still the same and is where it was then.
fn boundSlot(descriptor: *const Descriptor, module: *anyopaque, index: usize) ?Proc {
    if (descriptor.bound_slots == 0 or descriptor.time_stamp == 0) return null;
    const image: Image = .{ .bytes = @ptrCast(module) };
    if (!image.isValid() or
        image.timeStamp() != descriptor.time_stamp or
        image.preferredAddress() != @intFromPtr(module)) return null;
    return at([*]const ?Proc, descriptor.bound_slots)[index];
}

fn remember(descriptor: *const Descriptor) void {
    const zeroed = 0x40; // LPTR
    const new: *Loaded = @ptrCast(@alignCast(LocalAlloc(zeroed, @sizeOf(Loaded)) orelse return));
    new.* = .{ .next = first_loaded, .descriptor = descriptor };
    first_loaded = new;
}

fn isNamed(descriptor: *const Descriptor, name: [*:0]const u8) bool {
    return std.mem.orderZ(u8, at([*:0]const u8, descriptor.name), name) == .eq;
}

fn countSlots(slots: [*]const ?Proc) usize {
    var count: usize = 0;
    while (slots[count] != null) count += 1;
    return count;
}

/// Unloads a DLL that a call loaded. The next call loads it again.
fn __FUnloadDelayLoadedDLL2(name: [*:0]const u8) callconv(.winapi) c_int {
    var link = &first_loaded;
    const entry = while (link.*) |loaded| : (link = &loaded.next) {
        if (isNamed(loaded.descriptor, name)) break loaded;
    } else return 0;
    const descriptor = entry.descriptor;
    if (descriptor.unload_slots == 0) return 0;

    const slots = at([*]?Proc, descriptor.slots);
    const count = countSlots(slots);
    @memcpy(slots[0..count], at([*]const ?Proc, descriptor.unload_slots)[0..count]);
    const module = at(*?*anyopaque, descriptor.module);
    _ = FreeLibrary(module.*);
    module.* = null;
    // The DLL may have unloaded others when it went.
    link = &first_loaded;
    while (link.*) |other| : (link = &other.next) {
        if (other != entry) continue;
        link.* = entry.next;
        break;
    }
    _ = LocalFree(entry);
    return 1;
}

/// Fills all import slots of a DLL.
fn __HrLoadAllImportsForDll(name: [*:0]const u8) callconv(.winapi) c_long {
    const not_found: c_long = @bitCast(@as(c_ulong, 0x8007_0000 | ERROR_MOD_NOT_FOUND));
    const directory = Image.own().directory(Image.Directory.delay_import) orelse return not_found;
    if (directory.size == 0) return not_found;
    var descriptor = at([*]const Descriptor, directory.address);
    while (descriptor[0].name != 0) : (descriptor += 1) {
        if (!isNamed(&descriptor[0], name)) continue;
        const slots = at([*]?Proc, descriptor[0].slots);
        for (slots[0..countSlots(slots)]) |*slot| _ = __delayLoadHelper2(&descriptor[0], slot);
        return 0;
    }
    return not_found;
}

test decodeName {
    const ordinal_bit = @as(usize, 1) << (@bitSizeOf(usize) - 1);
    try std.testing.expectEqual(ProcName{ .ordinal = 17 }, decodeName(ordinal_bit | 17));
    try std.testing.expectEqual(ProcName{ .rva = 0x12345 }, decodeName(0x12345));
}
