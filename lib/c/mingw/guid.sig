//! The identifiers of Windows' interfaces, classes, devices and properties (GUID and PROPERTYKEY),
//! and the data formats of DirectInput: what mingw-w64 has in libuuid, libdxguid, libstrmiids and
//! similar libraries.
//!
//! This is the root of a library of its own. `lib/c.sig` does not import it, so that the thousands of
//! names are only compiled for a program that asks for one of them.
//!
//! The values come from the headers and the C files of mingw-w64, which are in the public domain. The
//! comments in `guid/` name the C file that had the identifier.

const std = @import("std");

/// The library holds no code. This keeps the safety checks out of it.
pub const panic = std.debug.no_panic;

comptime {
    _ = @import("guid/device.sig");
    _ = @import("guid/dinput.sig");
    _ = @import("guid/directshow.sig");
    _ = @import("guid/directx.sig");
    _ = @import("guid/ksuser.sig");
    _ = @import("guid/mediafoundation.sig");
    _ = @import("guid/ole.sig");
    _ = @import("guid/propkey.sig");
    _ = @import("guid/system.sig");
    _ = @import("guid/uuid.sig");
    _ = @import("guid/web.sig");
}

pub const Guid = extern struct {
    data1: u32,
    data2: u16,
    data3: u16,
    data4: [8]u8,

    /// `last` holds the last eight bytes in the order in which they are written.
    pub fn init(data1: u32, data2: u16, data3: u16, last: u64) Guid {
        return .{
            .data1 = data1,
            .data2 = data2,
            .data3 = data3,
            .data4 = @bitCast(std.mem.nativeToBig(u64, last)),
        };
    }
};

pub const PropertyKey = extern struct {
    fmtid: Guid,
    pid: u32,
};

/// Exports a GUID, IID, CLSID or FMTID.
pub inline fn guid(
    comptime name: []const u8,
    comptime data1: u32,
    comptime data2: u16,
    comptime data3: u16,
    comptime last: u64,
) void {
    data(&struct {
        const value: Guid = .init(data1, data2, data3, last);
    }.value, name);
}

/// Exports a PROPERTYKEY.
pub inline fn key(
    comptime name: []const u8,
    comptime data1: u32,
    comptime data2: u16,
    comptime data3: u16,
    comptime last: u64,
    comptime pid: u32,
) void {
    data(&struct {
        const value: PropertyKey = .{ .fmtid = .init(data1, data2, data3, last), .pid = pid };
    }.value, name);
}

/// Weak, because a program that defines INITGUID has the same identifiers itself.
pub inline fn data(comptime pointer: anytype, comptime name: []const u8) void {
    @export(pointer, .{ .name = name, .linkage = .weak, .visibility = .hidden });
}

test Guid {
    // {00000000-0000-0000-C000-000000000046}, the identifier of IUnknown.
    const unknown: Guid = .init(0, 0, 0, 0xc000000000000046);
    try std.testing.expectEqualSlices(u8, &.{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 }, &unknown.data4);
    try std.testing.expectEqual(16, @sizeOf(Guid));
    try std.testing.expectEqual(20, @sizeOf(PropertyKey));
}
