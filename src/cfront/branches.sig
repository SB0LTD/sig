//! `-fcf-protection` and `-mbranch-protection`: every place that an indirect branch may reach begins
//! with an instruction that says so (`endbr64`, `bti`), and ARM64 signs return addresses. The
//! instructions are the optimizer's; here are the options, their macros, and the note that tells the
//! linker that this object keeps the promise.

const std = @import("std");
const machine = @import("machine.sig");
const Module = @import("Module.sig");
const eql = std.mem.eql;

pub const Branches = struct {
    /// `endbr32`, `endbr64` or `bti` at the targets of indirect branches.
    landing: bool = false,
    /// x86: the code works with a shadow stack. It always does: only the note says it.
    shadow: bool = false,
    /// ARM64: return addresses are signed, where they are stored or always.
    sign: Sign = .none,
    /// With the second key.
    key_b: bool = false,

    pub const Sign = enum { none, stored, all };
    pub const Error = error{
        /// Not one of the values the option has.
        Value,
        /// This processor has nothing like it.
        Processor,
        /// There is no way to tell the unwinder.
        Format,
    };

    /// Whether `arg` was one of these options.
    pub fn read(b: *Branches, target: *const std.Target, arg: []const u8) Error!bool {
        if (cut(arg, "-fcf-protection")) |rest| {
            var new: Branches = .{};
            const value = if (rest.len == 0) "full" else cut(rest, "=") orelse return false;
            if (eql(u8, value, "full") or eql(u8, value, "branch")) new.landing = true;
            if (eql(u8, value, "full") or eql(u8, value, "return")) new.shadow = true;
            if (!new.landing and !new.shadow and !eql(u8, value, "none")) return error.Value;
            if ((new.landing or new.shadow) and !target.cpu.arch.isX86()) return error.Processor;
            if (target.cpu.arch.isX86()) b.* = new;
            return true;
        }
        if (eql(u8, arg, "-fno-cf-protection")) {
            if (target.cpu.arch.isX86()) b.* = .{};
            return true;
        }
        var new: Branches = .{};
        if (cut(arg, "-mbranch-protection=")) |list| {
            var it = std.mem.splitScalar(u8, list, '+');
            var last: enum { other, pac } = .other;
            var n: u32 = 0;
            while (it.next()) |x| : (n += 1) {
                if (eql(u8, x, "none") or eql(u8, x, "standard")) {
                    if (n != 0 or it.peek() != null) return error.Value;
                    if (x[0] == 's') new = .{ .landing = true, .sign = .stored };
                } else if (eql(u8, x, "bti")) {
                    new.landing = true;
                    last = .other;
                } else if (eql(u8, x, "pac-ret")) {
                    new.sign = .stored;
                    last = .pac;
                } else if (last == .pac and eql(u8, x, "leaf")) {
                    new.sign = .all;
                } else if (last == .pac and eql(u8, x, "b-key")) {
                    new.key_b = true;
                } else return error.Value;
            }
        } else if (cut(arg, "-msign-return-address=")) |value| {
            new = b.*;
            new.sign = if (eql(u8, value, "none")) .none else if (eql(u8, value, "non-leaf")) .stored else if (eql(u8, value, "all")) .all else return error.Value;
        } else return false;
        const arm64 = target.cpu.arch == .aarch64 or target.cpu.arch == .aarch64_be;
        if ((new.landing or new.sign != .none) and !arm64) return error.Processor;
        if (new.sign != .none and target.ofmt != .elf) return error.Format;
        if (arm64) b.* = new;
        return true;
    }

    /// Names and values; `room` holds them.
    pub fn macros(b: Branches, arch: std.Target.Cpu.Arch, room: *[2][2][]const u8) []const [2][]const u8 {
        var n: usize = 0;
        if (arch.isX86()) {
            if (!b.landing and !b.shadow) return room[0..0];
            room[0] = .{ "__CET__", if (!b.shadow) "1" else if (!b.landing) "2" else "3" };
            return room[0..1];
        }
        if (b.landing) {
            room[n] = .{ "__ARM_FEATURE_BTI_DEFAULT", "1" };
            n += 1;
        }
        if (b.sign != .none) {
            // The key, and 4 if functions that call nothing do it too.
            room[n] = .{ "__ARM_FEATURE_PAC_DEFAULT", switch (b.sign) {
                .none => unreachable,
                .stored => if (b.key_b) "2" else "1",
                .all => if (b.key_b) "6" else "5",
            } };
            n += 1;
        }
        return room[0..n];
    }
};

/// The property of an ELF object. A linker keeps it for the program only if every object has it.
pub fn note(m: *Module) Module.Error!void {
    const b = m.o.branches;
    if (m.format != .elf) return;
    const x86 = machine.isX86(m.arch);
    const what = @as(u32, @intFromBool(b.landing)) | (if (x86) @as(u32, @intFromBool(b.shadow)) << 1 else @as(u32, @intFromBool(b.sign != .none)) << 1);
    if (what == 0) return;
    const wide = machine.word(m.arch) == 8;
    // Sizes of the name and of what follows it, NT_GNU_PROPERTY_TYPE_0, "GNU"; then the property.
    try m.print(
        "\t.section .note.gnu.property,\"a\",{c}note\n\t.p2align {d}\n\t.long 4\n\t.long {d}\n\t.long 5\n\t.long 0x554e47\n\t.long 0x{x}\n\t.long 4\n\t.long {d}\n",
        .{ m.sigil(), @as(u32, if (wide) 3 else 2), @as(u32, if (wide) 16 else 12), @as(u32, if (x86) 0xc0000002 else 0xc0000000), what },
    );
    if (wide) try m.print("\t.long 0\n", .{});
}

fn cut(text: []const u8, start: []const u8) ?[]const u8 {
    return if (std.mem.startsWith(u8, text, start)) text[start.len..] else null;
}

test "options that protect branches" {
    const Case = struct { []const u8, []const u8, Branches.Error!Branches };
    for ([_]Case{
        .{ "x86_64-linux-gnu", "-fcf-protection", .{ .landing = true, .shadow = true } },
        .{ "x86-linux-gnu", "-fcf-protection=branch", .{ .landing = true } },
        .{ "x86_64-linux-gnu", "-fcf-protection=return", .{ .shadow = true } },
        .{ "x86_64-linux-gnu", "-fcf-protection=none", .{} },
        .{ "x86_64-linux-gnu", "-fcf-protection=some", error.Value },
        .{ "aarch64-linux-gnu", "-fcf-protection=full", error.Processor },
        .{ "aarch64-linux-gnu", "-fcf-protection=none", .{} },
        .{ "aarch64-linux-gnu", "-mbranch-protection=standard", .{ .landing = true, .sign = .stored } },
        .{ "aarch64-linux-gnu", "-mbranch-protection=pac-ret+leaf+b-key+bti", .{ .landing = true, .sign = .all, .key_b = true } },
        .{ "aarch64-linux-gnu", "-mbranch-protection=none", .{} },
        .{ "aarch64-linux-gnu", "-mbranch-protection=bti+leaf", error.Value },
        .{ "aarch64-linux-gnu", "-mbranch-protection=pac-ret+pc", error.Value },
        .{ "aarch64-windows-gnu", "-mbranch-protection=bti", .{ .landing = true } },
        .{ "aarch64-windows-gnu", "-mbranch-protection=standard", error.Format },
        .{ "riscv64-linux-gnu", "-mbranch-protection=bti", error.Processor },
        .{ "aarch64-linux-gnu", "-msign-return-address=all", .{ .sign = .all } },
    }) |c| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        var diags: std.sig.system.ResolveTargetDiagnostics = .none;
        const t = try std.sig.system.resolveTargetQuery(std.testing.io, arena.allocator(), try .parse(.{ .arch_os_abi = c[0] }), &diags);
        var b: Branches = .{};
        if (c[2]) |want| {
            try std.testing.expect(try b.read(&t, c[1]));
            try std.testing.expectEqual(want, b);
        } else |e| try std.testing.expectError(e, b.read(&t, c[1]));
    }
}
