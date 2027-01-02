//! The data formats of DirectInput for a keyboard, a mouse and a joystick.
//!
//! The tables are those that Filip Navara wrote for mingw-w64; he put no warranty on them.

const std = @import("std");
const def = @import("../guid.sig");
const Guid = def.Guid;

/// DIOBJECTDATAFORMAT
const Object = extern struct {
    guid: ?*const Guid,
    offset: u32,
    type: u32,
    flags: u32 = 0,
};

/// DIDATAFORMAT
const Format = extern struct {
    size: u32 = @sizeOf(Format),
    object_size: u32 = @sizeOf(Object),
    flags: u32,
    data_size: u32,
    object_count: u32,
    objects: [*]const Object,

    fn init(flags: u32, data_size: u32, objects: []const Object) Format {
        return .{
            .flags = flags,
            .data_size = data_size,
            .object_count = objects.len,
            .objects = objects.ptr,
        };
    }
};

// DIDF
const ABSAXIS = 1;
const RELAXIS = 2;

// DIDFT
const axis_type = 0x0000_0003;
const button_type = 0x0000_000c;
const pov_type = 0x0000_0010;
const any_instance = 0x00ff_ff00;
const optional = 0x8000_0000;

/// The axes in the order of DIJOYSTATE. They are the identifiers GUID_XAxis and so on, which
/// DirectInput compares by value.
const axes = [_]Guid{
    x_axis,
    y_axis,
    z_axis,
    .init(0xa36d02f4, 0xc9f3, 0x11cf, 0xbfc7444553540000), // GUID_RxAxis
    .init(0xa36d02f5, 0xc9f3, 0x11cf, 0xbfc7444553540000), // GUID_RyAxis
    .init(0xa36d02e3, 0xc9f3, 0x11cf, 0xbfc7444553540000), // GUID_RzAxis
};
const x_axis: Guid = .init(0xa36d02e0, 0xc9f3, 0x11cf, 0xbfc7444553540000);
const y_axis: Guid = .init(0xa36d02e1, 0xc9f3, 0x11cf, 0xbfc7444553540000);
const z_axis: Guid = .init(0xa36d02e2, 0xc9f3, 0x11cf, 0xbfc7444553540000);
const slider: Guid = .init(0xa36d02e4, 0xc9f3, 0x11cf, 0xbfc7444553540000);
const key: Guid = .init(0x55728220, 0xd33c, 0x11cf, 0xbfc7444553540000);
const pov: Guid = .init(0xa36d02f2, 0xc9f3, 0x11cf, 0xbfc7444553540000);

const keyboard_objects = objects: {
    var objects: [256]Object = undefined;
    for (&objects, 0..) |*object, n| object.* = .{
        .guid = &key,
        .offset = n,
        .type = optional | button_type | (n << 8),
    };
    break :objects objects;
};

fn buttons(comptime count: usize, first_offset: u32, first_optional: usize) [count]Object {
    var objects: [count]Object = undefined;
    for (&objects, 0..) |*object, n| object.* = .{
        .guid = null,
        .offset = first_offset + @as(u32, @intCast(n)),
        .type = button_type | any_instance | @as(u32, if (n >= first_optional) optional else 0),
    };
    return objects;
}

/// The axes and sliders of a joystick. `aspect` is a DIDOI_ASPECT value.
fn joystickAxes(offset: u32, aspect: u32) [8]Object {
    var objects: [8]Object = undefined;
    for (&objects, 0..) |*object, n| object.* = .{
        .guid = if (n < axes.len) &axes[n] else &slider,
        // The sliders have the offset of the position for every aspect.
        .offset = (if (n < axes.len) offset else 0) + 4 * @as(u32, @intCast(n)),
        .type = optional | axis_type | any_instance,
        .flags = aspect,
    };
    return objects;
}

const povs = objects: {
    var objects: [4]Object = undefined;
    for (&objects, 0..) |*object, n| object.* = .{
        .guid = &pov,
        .offset = 0x20 + 4 * n,
        .type = optional | pov_type | any_instance,
    };
    break :objects objects;
};

const joystick_objects = joystickAxes(0, 0x100) ++ povs ++ buttons(32, 0x30, 0);

const joystick2_objects = joystickAxes(0, 0x100) ++ povs ++ buttons(128, 0x30, 0) ++
    joystickAxes(0xb0, 0x200) ++ joystickAxes(0xd0, 0x300) ++ joystickAxes(0xf0, 0x400);

const mouse_axes = [_]Object{
    .{ .guid = &x_axis, .offset = 0, .type = axis_type | any_instance },
    .{ .guid = &y_axis, .offset = 4, .type = axis_type | any_instance },
    .{ .guid = &z_axis, .offset = 8, .type = optional | axis_type | any_instance },
};
const mouse_objects = mouse_axes ++ buttons(4, 12, 2);
const mouse2_objects = mouse_axes ++ buttons(8, 12, 2);

const keyboard: Format = .init(RELAXIS, 256, &keyboard_objects);
const mouse: Format = .init(RELAXIS, 16, &mouse_objects);
const mouse2: Format = .init(RELAXIS, 20, &mouse2_objects);
const joystick: Format = .init(ABSAXIS, 80, &joystick_objects);
const joystick2: Format = .init(ABSAXIS, 272, &joystick2_objects);

comptime {
    @setEvalBranchQuota(10_000);
    def.data(&keyboard, "c_dfDIKeyboard");
    def.data(&mouse, "c_dfDIMouse");
    def.data(&mouse2, "c_dfDIMouse2");
    def.data(&joystick, "c_dfDIJoystick");
    def.data(&joystick2, "c_dfDIJoystick2");
}

test "data formats" {
    try std.testing.expectEqual(44, joystick.object_count);
    try std.testing.expectEqual(164, joystick2.object_count);
    try std.testing.expectEqual(0x80ff_ff0c, joystick_objects[43].type);
    try std.testing.expectEqual(0x4f, joystick_objects[43].offset);
    try std.testing.expectEqual(0x104, joystick2_objects[161].offset);
    try std.testing.expectEqual(0x1c, joystick2_objects[163].offset);
    try std.testing.expectEqual(0x8000_ff0c, keyboard_objects[255].type);
    try std.testing.expectEqual(0x00ff_ff0c, mouse_objects[4].type);
    try std.testing.expectEqual(0x80ff_ff0c, mouse_objects[5].type);
}
