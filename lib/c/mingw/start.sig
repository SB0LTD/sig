//! What the startup code of programs (`crt2.sig`), that of DLLs (`dllcrt2.sig`) and the library
//! (`crt.sig`, `delay.sig`) have in common. Nothing here is exported.
//!
//! Like all startup code here, it follows the runtime of mingw-w64, which is in the public domain.

const std = @import("std");
const builtin = @import("builtin");
const arch = builtin.cpu.arch;

/// Compilers and Windows itself keep the stack of 32-bit x86 aligned to 4 bytes only. What is called
/// from outside and calls C code that may use SSE has to align it to 16.
pub const c_realigned: std.lang.CallingConvention = if (arch == .x86) .withStackAlign(.c, 1) else .c;
pub const winapi_realigned: std.lang.CallingConvention = if (arch == .x86) .withStackAlign(.winapi, 1) else .winapi;

/// Before the name of a C symbol: the pointer to it that `dllimport` reads. 32-bit x86 puts one more
/// `_` before it.
pub const import_prefix = if (arch == .x86) "_imp__" else "__imp_";

/// `_PVFV` and `_PIFV`
pub const Function = *const fn () callconv(.c) void;
pub const InitFunction = *const fn () callconv(.c) c_int;
/// `PIMAGE_TLS_CALLBACK`
pub const TlsCallback = *const fn (?*anyopaque, u32, ?*anyopaque) callconv(.winapi) void;

/// Why Windows calls a DLL or a TLS callback.
pub const Reason = struct {
    pub const process_detach = 0;
    pub const process_attach = 1;
    pub const thread_attach = 2;
    pub const thread_detach = 3;
};

/// `__native_startup_state`
pub const State = enum(c_int) { uninitialized, initializing, initialized, _ };

/// The start of `EXCEPTION_RECORD`.
pub const ExceptionRecord = extern struct {
    code: u32,
    flags: u32,

    pub const noncontinuable = 1;
    pub const unwinding = 2;
};
/// `EXCEPTION_POINTERS`
pub const ExceptionPointers = extern struct {
    record: *ExceptionRecord,
    context: ?*anyopaque,
};
/// What a filter of exceptions returns.
pub const continue_execution = -1;
pub const continue_search = 0;

/// Variables of the library. A program may define its own.
pub const shared = struct {
    pub extern var __native_startup_lock: ?*anyopaque;
    pub extern var __native_startup_state: State;
    pub extern var __native_dllmain_reason: c_uint;
    pub extern var __mingw_app_type: c_int;
    pub extern const __dyn_tls_init_callback: ?TlsCallback;
    pub extern var __xi_a: ?InitFunction;
    pub extern var __xi_z: ?InitFunction;
    pub extern var __xc_a: ?Function;
    pub extern var __xc_z: ?Function;
};

pub extern "c" fn _amsg_exit(code: c_int) callconv(.c) noreturn;
pub extern "c" fn _initterm_e(first: *?InitFunction, last: *?InitFunction) callconv(.c) c_int;
pub extern "c" fn _initterm(first: *?Function, last: *?Function) callconv(.c) void;
pub extern fn _pei386_runtime_relocator() callconv(.c) void;
pub extern fn __main() callconv(.c) void;

extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;

/// Waits until no other thread starts or ends this program or DLL. Returns true if this thread is at
/// it already, which has to be given to `unlock`.
pub fn lock() bool {
    // Any number that only this thread has.
    const me: ?*anyopaque = std.os.windows.teb().NtTib.StackBase;
    while (@cmpxchgStrong(?*anyopaque, &shared.__native_startup_lock, null, me, .seq_cst, .seq_cst)) |owner| {
        if (owner == me) return true;
        Sleep(1000);
    }
    return false;
}

pub fn unlock(nested: bool) void {
    if (!nested) @atomicStore(?*anyopaque, &shared.__native_startup_lock, null, .seq_cst);
}

/// A program or DLL in memory.
pub const Image = struct {
    bytes: [*]const u8,

    /// `IMAGE_SECTION_HEADER`
    pub const Section = extern struct {
        name: [8]u8,
        virtual_size: u32,
        virtual_address: u32,
        raw_size: u32,
        raw_address: u32,
        relocations: u32,
        line_numbers: u32,
        relocation_count: u16,
        line_number_count: u16,
        flags: u32,

        pub const executable = 0x2000_0000;
        pub const writable = 0x8000_0000;
    };

    /// `IMAGE_DATA_DIRECTORY`
    pub const Directory = struct {
        address: u32,
        size: u32,

        pub const import = 1;
        pub const delay_import = 13;
        pub const com_descriptor = 14;
    };

    /// By the linker: the first byte of the image.
    extern const __ImageBase: u8;

    /// The one with this code.
    pub fn own() Image {
        return .{ .bytes = @ptrCast(&__ImageBase) };
    }

    fn read(image: Image, comptime T: type, offset: usize) T {
        return @as(*align(1) const T, @ptrCast(image.bytes + offset)).*;
    }

    fn headers(image: Image) usize {
        return image.read(u32, 0x3c);
    }

    /// Whether the headers have the right magic numbers.
    pub fn isValid(image: Image) bool {
        return image.read(u16, 0) == 0x5a4d and // MZ
            image.read(u32, image.headers()) == 0x4550; // PE
    }

    /// Whether the image is for processors with 64 bits; null for a damaged one.
    pub fn is64(image: Image) ?bool {
        return switch (image.read(u16, image.headers() + 24)) {
            0x10b => false,
            0x20b => true,
            else => null,
        };
    }

    pub fn directory(image: Image, index: u32) ?Directory {
        const base = image.headers() + 24 + @as(usize, if (image.is64() orelse return null) 108 else 92);
        if (image.read(u32, base) <= index) return null;
        const at = base + 4 + (8 * @as(usize, index));
        return .{ .address = image.read(u32, at), .size = image.read(u32, at + 4) };
    }

    pub fn timeStamp(image: Image) u32 {
        return image.read(u32, image.headers() + 8);
    }

    /// Where the linker wanted it. Once loaded, the header has the real address instead.
    pub fn preferredAddress(image: Image) usize {
        return image.read(usize, image.headers() + 24 + @as(usize, if (@sizeOf(usize) == 8) 24 else 28));
    }

    pub fn sections(image: Image) []const Section {
        const base = image.headers();
        const first: [*]const Section = @ptrCast(@alignCast(image.bytes + base + 24 + image.read(u16, base + 20)));
        return first[0..image.read(u16, base + 6)];
    }

    /// The section with the address `rva` from the start of the image.
    pub fn sectionAt(image: Image, rva: usize) ?*const Section {
        for (image.sections()) |*section| {
            if (rva >= section.virtual_address and rva - section.virtual_address < section.virtual_size) return section;
        }
        return null;
    }
};

test "headers of an image" {
    var bytes: [1024]u8 align(8) = @splat(0);
    const put = struct {
        fn write(to: []u8, comptime T: type, offset: usize, value: T) void {
            std.mem.writeInt(T, to[offset..][0..@sizeOf(T)], value, .little);
        }
    }.write;
    if (builtin.cpu.arch.endian() != .little) return error.SkipZigTest;
    put(&bytes, u16, 0, 0x5a4d);
    put(&bytes, u32, 0x3c, 0x80);
    const image: Image = .{ .bytes = &bytes };
    try std.testing.expect(!image.isValid());
    put(&bytes, u32, 0x80, 0x4550);
    try std.testing.expect(image.isValid());
    try std.testing.expectEqual(null, image.is64());
    put(&bytes, u16, 0x86, 2); // sections
    put(&bytes, u32, 0x88, 1234); // time
    put(&bytes, u16, 0x94, 240); // size of the optional header
    put(&bytes, u16, 0x98, 0x20b);
    put(&bytes, u32, 0x98 + 108, 2); // directories
    put(&bytes, u32, 0x98 + 112 + 8, 0x3000);
    put(&bytes, u32, 0x98 + 112 + 12, 0x28);
    try std.testing.expectEqual(true, image.is64());
    try std.testing.expectEqual(@as(u32, 1234), image.timeStamp());
    try std.testing.expectEqual(@as(u32, 0x3000), image.directory(Image.Directory.import).?.address);
    try std.testing.expectEqual(null, image.directory(2));
    const table = 0x98 + 240;
    put(&bytes, u32, table + 8, 0x10);
    put(&bytes, u32, table + 12, 0x1000);
    put(&bytes, u32, table + 40 + 8, 0x20);
    put(&bytes, u32, table + 40 + 12, 0x2000);
    try std.testing.expectEqual(@as(usize, 2), image.sections().len);
    try std.testing.expectEqual(&image.sections()[1], image.sectionAt(0x201f).?);
    try std.testing.expectEqual(null, image.sectionAt(0x2020));
    try std.testing.expectEqual(null, image.sectionAt(0x1010));
}
