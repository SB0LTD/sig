//! 32-bit x86: relocations, the relaxation of accesses to the global offset table and to thread
//! locals, and the procedure linkage table. The numbers and code sequences are those of the System V
//! ABI's Intel386 supplement.

pub const Scan = enum {
    unknown,
    none,
    /// A pointer; the dynamic linker can complete it.
    pointer,
    /// An address that has to be known when linking.
    absolute,
    pc_relative,
    /// Needs an entry in the global offset table.
    got,
    /// The table itself.
    got_base,
    /// The distance of the symbol from the table.
    got_offset,
    plt,
    tls_general_dynamic,
    tls_local_dynamic,
    tls_initial_exec,
    /// The same through an address that has to be known when linking.
    tls_initial_exec_absolute,
    tls_local_exec,
    tls_descriptor,
};

/// What the relocation needs from the synthetic sections.
pub fn scan(r_type: elf.R_386) Scan {
    return switch (r_type) {
        .NONE, .SIZE32, .TLS_LDO_32, .TLS_DESC_CALL => .none,
        .@"32" => .pointer,
        .@"16", .@"8" => .absolute,
        .PC32, .PC16, .PC8 => .pc_relative,
        .GOT32, .GOT32X => .got,
        .GOTPC => .got_base,
        .GOTOFF => .got_offset,
        .PLT32 => .plt,
        .TLS_GD => .tls_general_dynamic,
        .TLS_LDM => .tls_local_dynamic,
        .TLS_GOTIE => .tls_initial_exec,
        .TLS_IE => .tls_initial_exec_absolute,
        .TLS_LE, .TLS_LE_32 => .tls_local_exec,
        .TLS_GOTDESC => .tls_descriptor,
        else => .unknown,
    };
}

/// The addend that `bytes` hold at the place of a relocation. null: the place is not inside them.
pub fn implicitAddend(r_type: elf.R_386, bytes: []const u8, at: u64) ?i64 {
    const n = width(r_type);
    if (n == 0) return 0;
    if (at > bytes.len or bytes.len - at < n) return null;
    const b = bytes[@intCast(at)..];
    return switch (n) {
        1 => @as(i8, @bitCast(b[0])),
        2 => mem.readInt(i16, b[0..2], .little),
        else => mem.readInt(i32, b[0..4], .little),
    };
}

/// The opposite of `implicitAddend`; the place is inside `bytes`.
pub fn writeAddend(r_type: elf.R_386, bytes: []u8, at: usize, addend: i64) error{Overflow}!void {
    switch (width(r_type)) {
        0 => if (addend != 0) return error.Overflow,
        1 => bytes[at] = @bitCast(math.cast(i8, addend) orelse return error.Overflow),
        2 => mem.writeInt(i16, bytes[at..][0..2], math.cast(i16, addend) orelse return error.Overflow, .little),
        else => mem.writeInt(u32, bytes[at..][0..4], try class32.wrap(addend), .little),
    }
}

fn width(r_type: elf.R_386) usize {
    return switch (r_type) {
        .NONE, .TLS_DESC_CALL => 0,
        .@"8", .PC8 => 1,
        .@"16", .PC16 => 2,
        else => 4,
    };
}

pub const Values = struct {
    /// The symbol and the addend.
    S: i64,
    A: i64,
    /// The place.
    P: i64,
    /// The global offset table, and the entry of the symbol in it.
    GOT: i64,
    got_entry: i64,
    /// The thread pointer and the start of the thread-local storage.
    TP: i64,
    DTP: i64,
    size: i64,
};

/// Applies a relocation that has nothing to do with thread locals, except for local-exec ones.
/// `code` is the whole section.
pub fn apply(r_type: elf.R_386, v: Values, code: []u8, at: usize) error{Overflow}!void {
    const width_ = width(r_type);
    if (at > code.len or code.len - at < width_) return error.Overflow;
    const value = switch (r_type) {
        .NONE => return,
        .@"32", .@"16", .@"8" => v.S + v.A,
        .PC32, .PC16, .PC8, .PLT32 => v.S + v.A - v.P,
        .GOTPC => v.GOT + v.A - v.P,
        .GOTOFF => v.S + v.A - v.GOT,
        .SIZE32 => v.size + v.A,
        .TLS_LE => v.S + v.A - v.TP,
        .TLS_LE_32 => v.TP - v.S - v.A,
        .TLS_LDO_32 => v.S + v.A - v.DTP,
        .GOT32, .GOT32X => if (hasBase(code, at)) v.got_entry + v.A - v.GOT else v.got_entry + v.A,
        .TLS_GOTIE => v.got_entry + v.A - v.GOT,
        .TLS_IE => v.got_entry + v.A,
        else => unreachable,
    };
    switch (width_) {
        1 => code[at] = switch (r_type) {
            .PC8 => @bitCast(math.cast(i8, value) orelse return error.Overflow),
            else => try either(u8, value),
        },
        2 => mem.writeInt(u16, code[at..][0..2], switch (r_type) {
            // A jump of 16-bit code goes around at 64 KiB.
            .PC16 => @truncate(@as(u64, @bitCast(value))),
            else => try either(u16, value),
        }, .little),
        else => mem.writeInt(u32, code[at..][0..4], @truncate(@as(u64, @bitCast(value))), .little),
    }
}

fn either(comptime U: type, value: i64) error{Overflow}!U {
    if (math.cast(U, value)) |x| return x;
    return @bitCast(math.cast(@Int(.signed, @bitSizeOf(U)), value) orelse return error.Overflow);
}

/// Whether the instruction whose displacement is at `at` adds a register to it. Without one the
/// displacement is an address.
pub fn hasBase(code: []const u8, at: usize) bool {
    return at == 0 or code[at - 1] & 0xc7 != 0x05;
}

/// `mov x@GOT(%reg), %reg` becomes `lea x@GOTOFF(%reg), %reg`: no memory access.
/// Returns false if it is another instruction.
pub fn relaxGot(v: Values, code: []u8, at: usize) bool {
    if (at < 2 or code.len - at < 4 or code[at - 2] != 0x8b) return false;
    // Only a register and a displacement of 32 bits; `%esp` would need another byte.
    if (code[at - 1] & 0xc0 != 0x80 or code[at - 1] & 7 == 4) return false;
    code[at - 2] = 0x8d;
    mem.writeInt(u32, code[at..][0..4], @truncate(@as(u64, @bitCast(v.S + v.A - v.GOT))), .little);
    return true;
}

/// The call of `___tls_get_addr` with the instruction before it, 11 or 12 bytes. Returns where it starts.
fn tlsCall(code: []u8, at: usize) ?struct { usize, usize } {
    // lea x@tlsgd(,%ebx,1), %eax; call: 7 + 5 bytes
    if (at >= 3 and code[at - 3] == 0x8d and code[at - 2] == 0x04) {
        if (code.len - at < 9 or code[at + 4] != 0xe8) return null;
        return .{ at - 3, 12 };
    }
    // lea x@tlsgd(%reg), %eax; call and nop or call through the table: 6 + 6 bytes, or 6 + 5
    if (at >= 2 and code[at - 2] == 0x8d and code[at - 1] & 0xf8 == 0x80) {
        if (code.len - at < 9) return null;
        if (code[at + 4] == 0xe8) return .{ at - 2, if (code.len - at > 9 and code[at + 9] == 0x90) 12 else 11 };
        if (code[at + 4] == 0xff and code.len - at >= 10) return .{ at - 2, 12 };
    }
    return null;
}

/// General dynamic to local exec. `offset`: of the symbol from the thread pointer.
pub fn relaxGdToLe(code: []u8, at: usize, offset: i64) error{ Overflow, RelaxFailure }!void {
    const start, const len = tlsCall(code, at) orelse return error.RelaxFailure;
    if (len != 12) return error.RelaxFailure;
    const b = code[start..][0..12];
    b.* = .{
        0x65, 0xa1, 0, 0, 0, 0, // mov %gs:0, %eax
        0x81, 0xc0, 0, 0, 0, 0, // add $offset, %eax
    };
    mem.writeInt(u32, b[8..12], try class32.wrap(offset), .little);
}

/// General dynamic to initial exec. `disp`: of the symbol's entry from the table, which is in the
/// register that the first instruction uses.
pub fn relaxGdToIe(code: []u8, at: usize, disp: i64) error{ Overflow, RelaxFailure }!void {
    const start, const len = tlsCall(code, at) orelse return error.RelaxFailure;
    if (len != 12) return error.RelaxFailure;
    const reg = if (code[start + 1] == 0x04) (code[start + 2] >> 3) & 7 else code[start + 1] & 7;
    const b = code[start..][0..12];
    b.* = .{
        0x65, 0xa1, 0, 0, 0, 0, // mov %gs:0, %eax
        0x03, 0x80 | reg, 0, 0, 0, 0, // add x@gotntpoff(%reg), %eax
    };
    mem.writeInt(u32, b[8..12], try class32.wrap(disp), .little);
}

/// Local dynamic to local exec: `%eax` becomes the start of this program's thread-local storage.
/// `size`: the distance from there to the thread pointer.
pub fn relaxLdToLe(code: []u8, at: usize, size: i64) error{ Overflow, RelaxFailure }!void {
    const start, const len = tlsCall(code, at) orelse return error.RelaxFailure;
    const b = code[start..][0..len];
    b[0..7].* = .{
        0x65, 0xa1, 0, 0, 0, 0, // mov %gs:0, %eax
        0x2d, // sub $size, %eax
    };
    mem.writeInt(u32, b[7..11], try class32.wrap(size), .little);
    if (len == 12) b[11] = 0x90;
}

/// `lea x@tlsdesc(%ebx), %eax` becomes `lea offset, %eax`.
pub fn relaxDescToLe(code: []u8, at: usize, offset: i64) error{ Overflow, RelaxFailure }!void {
    if (at < 2 or code.len - at < 4 or code[at - 2] != 0x8d or code[at - 1] & 0xc0 != 0x80) return error.RelaxFailure;
    code[at - 1] = (code[at - 1] & 0x38) | 0x05;
    mem.writeInt(u32, code[at..][0..4], try class32.wrap(offset), .little);
}

/// `call *x@tlscall(%eax)` goes away.
pub fn relaxDescCall(code: []u8, at: usize) error{RelaxFailure}!void {
    if (code.len - at < 2 or code[at] != 0xff or code[at + 1] != 0x10) return error.RelaxFailure;
    code[at..][0..2].* = .{ 0x66, 0x90 };
}

pub const plt_preamble_size = 16;
pub const plt_entry_size = 16;
pub const plt_got_entry_size = 8;
/// Where the slot of an entry points until the function is bound.
pub const plt_lazy_offset = 6;

/// Position-independent code reaches the table through `%ebx`, which its callers have set.
/// `got_plt` is the address of `.got.plt`.
pub fn pltPreamble(got_plt: u32, pic: bool) [plt_preamble_size]u8 {
    var code: [plt_preamble_size]u8 = .{
        0xff, 0x35, 0, 0, 0, 0, // push GOT+4
        0xff, 0x25, 0, 0, 0, 0, // jmp *GOT+8
        0x90, 0x90, 0x90, 0x90,
    };
    if (pic) {
        code[1] = 0xb3;
        code[7] = 0xa3;
    }
    const base = if (pic) 0 else got_plt;
    mem.writeInt(u32, code[2..6], base +% 4, .little);
    mem.writeInt(u32, code[8..12], base +% 8, .little);
    return code;
}

/// `slot`: the address of the function's slot in `.got.plt`, or its distance from the table if `pic`.
/// `start`: of the entry from the start of `.plt`.
pub fn pltEntry(slot: u32, pic: bool, index: u32, start: u32) [plt_entry_size]u8 {
    var code: [plt_entry_size]u8 = .{
        0xff, 0x25, 0, 0, 0, 0, // jmp *slot
        0x68, 0, 0, 0, 0, // push $relocation
        0xe9, 0, 0, 0, 0, // jmp .plt
    };
    if (pic) code[1] = 0xa3;
    mem.writeInt(u32, code[2..6], slot, .little);
    mem.writeInt(u32, code[7..11], index * @sizeOf(elf.Elf32.Rel), .little);
    mem.writeInt(u32, code[12..16], 0 -% (start + plt_entry_size), .little);
    return code;
}

// The same for programs whose indirect branches only reach `endbr32`: a pointer to the function may
// lead to the start of an entry, and its slot leads to the second half until the function is bound.
pub const plt_marked_entry_size = 32;
pub const plt_marked_lazy_offset = 16;
pub const plt_got_marked_entry_size = 16;

pub fn pltMarkedEntry(slot: u32, pic: bool, index: u32, start: u32) [plt_marked_entry_size]u8 {
    var code: [plt_marked_entry_size]u8 = .{
        0xf3, 0x0f, 0x1e, 0xfb, // endbr32
        0xff, 0x25, 0, 0, 0, 0, // jmp *slot
        0x66, 0x0f, 0x1f, 0x44, 0, 0, // nop
        0xf3, 0x0f, 0x1e, 0xfb, // endbr32
        0x68, 0, 0, 0, 0, // push $relocation
        0xe9, 0, 0, 0, 0, // jmp .plt
        0x66, 0x90, // nop
    };
    if (pic) code[5] = 0xa3;
    mem.writeInt(u32, code[6..10], slot, .little);
    mem.writeInt(u32, code[21..25], index * @sizeOf(elf.Elf32.Rel), .little);
    mem.writeInt(u32, code[26..30], 0 -% (start + 30), .little);
    return code;
}

pub fn pltGotMarkedEntry(slot: u32, pic: bool) [plt_got_marked_entry_size]u8 {
    var code: [plt_got_marked_entry_size]u8 = .{
        0xf3, 0x0f, 0x1e, 0xfb, // endbr32
        0xff, 0x25, 0, 0, 0, 0, // jmp *slot
        0x66, 0x0f, 0x1f, 0x44, 0, 0, // nop
    };
    if (pic) code[5] = 0xa3;
    mem.writeInt(u32, code[6..10], slot, .little);
    return code;
}

pub fn pltGotEntry(slot: u32, pic: bool) [plt_got_entry_size]u8 {
    var code: [plt_got_entry_size]u8 = .{ 0xff, 0x25, 0, 0, 0, 0, 0x66, 0x90 };
    if (pic) code[1] = 0xa3;
    mem.writeInt(u32, code[2..6], slot, .little);
    return code;
}

const testing = std.testing;

const test_values: Values = .{
    .S = 0x8049000,
    .A = 0,
    .P = 0x8048100,
    .GOT = 0x804a000,
    .got_entry = 0x8049ff8,
    .TP = 0x804c010,
    .DTP = 0x804c000,
    .size = 12,
};

test "addends in place" {
    const bytes = [_]u8{ 0xe8, 0xfc, 0xff, 0xff, 0xff, 0x80 };
    try testing.expectEqual(-4, implicitAddend(.PC32, &bytes, 1).?);
    try testing.expectEqual(-128, implicitAddend(.PC8, &bytes, 5).?);
    try testing.expectEqual(null, implicitAddend(.@"32", &bytes, 3));
    var out: [4]u8 = undefined;
    try writeAddend(.PC32, &out, 0, -4);
    try testing.expectEqual(-4, implicitAddend(.PC32, &out, 0).?);
    try testing.expectError(error.Overflow, writeAddend(.@"8", &out, 0, 200));
}

test "relocations" {
    // call
    var call = [_]u8{ 0xe8, 0, 0, 0, 0 };
    var v = test_values;
    v.A = -4;
    try apply(.PLT32, v, &call, 1);
    try testing.expectEqual([_]u8{ 0xe8, 0xfc, 0x0e, 0, 0 }, call);
    // mov x@GOT(%ebx), %eax; mov x@GOT, %eax
    var load = [_]u8{ 0x8b, 0x83, 0, 0, 0, 0 };
    try apply(.GOT32X, test_values, &load, 2);
    try testing.expectEqual([_]u8{ 0x8b, 0x83, 0xf8, 0xff, 0xff, 0xff }, load);
    try testing.expect(relaxGot(test_values, &load, 2));
    try testing.expectEqual([_]u8{ 0x8d, 0x83, 0, 0xf0, 0xff, 0xff }, load);
    var direct = [_]u8{ 0x8b, 0x05, 0, 0, 0, 0 };
    try testing.expect(!relaxGot(test_values, &direct, 2));
    try apply(.GOT32X, test_values, &direct, 2);
    try testing.expectEqual([_]u8{ 0x8b, 0x05, 0xf8, 0x9f, 0x04, 0x08 }, direct);
    var short = [_]u8{ 0xeb, 0 };
    try testing.expectError(error.Overflow, apply(.PC8, test_values, &short, 1));
}

test "thread locals" {
    const gd = [_]u8{ 0x8d, 0x04, 0x1d, 0, 0, 0, 0, 0xe8, 0xfc, 0xff, 0xff, 0xff };
    var code = gd;
    try relaxGdToLe(&code, 3, -8);
    try testing.expectEqual([_]u8{ 0x65, 0xa1, 0, 0, 0, 0, 0x81, 0xc0, 0xf8, 0xff, 0xff, 0xff }, code);
    code = gd;
    try relaxGdToIe(&code, 3, -8);
    try testing.expectEqual([_]u8{ 0x65, 0xa1, 0, 0, 0, 0, 0x03, 0x83, 0xf8, 0xff, 0xff, 0xff }, code);
    var ld = [_]u8{ 0x8d, 0x83, 0, 0, 0, 0, 0xe8, 0xfc, 0xff, 0xff, 0xff };
    try relaxLdToLe(&ld, 2, 16);
    try testing.expectEqual([_]u8{ 0x65, 0xa1, 0, 0, 0, 0, 0x2d, 16, 0, 0, 0 }, ld);
    var other = [_]u8{ 0x89, 0x83, 0, 0, 0, 0, 0xe8, 0xfc, 0xff, 0xff, 0xff };
    try testing.expectError(error.RelaxFailure, relaxLdToLe(&other, 2, 16));
}

test "plt" {
    try testing.expectEqual([_]u8{
        0xff, 0x25, 0x0c, 0xa0, 0x04, 0x08, 0x68, 8, 0, 0, 0, 0xe9, 0xd0, 0xff, 0xff, 0xff,
    }, pltEntry(0x804a00c, false, 1, 32));
    try testing.expectEqual([_]u8{ 0xff, 0xa3, 0x0c, 0, 0, 0, 0x66, 0x90 }, pltGotEntry(12, true));
    try testing.expectEqual([_]u8{
        0xf3, 0x0f, 0x1e, 0xfb, 0xff, 0x25, 0x0c, 0xa0, 0x04, 0x08, 0x66, 0x0f, 0x1f, 0x44, 0, 0,
        0xf3, 0x0f, 0x1e, 0xfb, 0x68, 8,    0,    0,    0,    0xe9, 0xb2, 0xff, 0xff, 0xff, 0x66, 0x90,
    }, pltMarkedEntry(0x804a00c, false, 1, 48));
    try testing.expectEqual([_]u8{
        0xf3, 0x0f, 0x1e, 0xfb, 0xff, 0xa3, 0x0c, 0, 0, 0, 0x66, 0x0f, 0x1f, 0x44, 0, 0,
    }, pltGotMarkedEntry(12, true));
    try testing.expectEqual([_]u8{
        0xff, 0xb3, 4, 0, 0, 0, 0xff, 0xa3, 8, 0, 0, 0, 0x90, 0x90, 0x90, 0x90,
    }, pltPreamble(0x804a000, true));
}

const class32 = @import("class32.sig");
const elf = std.elf;
const math = std.math;
const mem = std.mem;
const std = @import("std");
