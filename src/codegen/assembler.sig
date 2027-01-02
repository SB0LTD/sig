//! What the compiler asks zpm's assembler (module `sig_asm`) for: the instructions of inline
//! assembly that a backend does not know itself, and the assembly outside of functions
//! (src/link/global_asm.sig).

const std = @import("std");
const Allocator = std.mem.Allocator;
const build_options = @import("build_options");

/// Whether this compiler was built with it.
pub const have = @hasDecl(build_options, "have_assembler") and build_options.have_assembler;
/// Not to be used unless `have`.
pub const lib = if (have) @import("sig_asm") else struct {};

pub const Message = struct {
    buf: [256]u8 = undefined,
    len: usize = 0,
    /// Of the source, from 1; 0: none.
    line: u32 = 0,

    pub fn text(m: *const Message) []const u8 {
        return m.buf[0..m.len];
    }
    pub fn set(m: *Message, comptime format: []const u8, args: anytype) void {
        const s = std.mem.print(&m.buf, format, args) catch {
            m.len = 0;
            return;
        };
        m.len = s.len;
        m.line = 0;
    }
    fn take(m: *Message, diag: *const lib.Diag) void {
        const s = diag.message();
        m.len = @min(s.len, m.buf.len);
        @memcpy(m.buf[0..m.len], s[0..m.len]);
        m.line = diag.line;
    }
};

pub const Error = error{ OutOfMemory, Refused };

/// Null: not one of its processors, or not one of its object formats.
pub fn targetOf(target: *const std.Target) ?lib.Target {
    return .{
        .arch = switch (target.cpu.arch) {
            .x86_64 => .x86_64,
            .x86 => .x86,
            .aarch64, .aarch64be => .aarch64,
            .riscv64, .riscv64be => .riscv64,
            .riscv32, .riscv32be => .riscv32,
            .s390x => .s390x,
            .mips, .mipsf32, .mipsf64, .mipsf64n8, .mipsn8, .mipsr6,
            => .mips,
            .mipsel, .mipsf32el, .mipsf64el, .mipsf64n8el, .mipsn8el, .mipsr6el,
            => .mipsel,
            .mips64, .mips64n8, .mips64r6,
            => .mips64,
            .mips64el, .mips64n8el, .mips64r6el,
            => .mips64el,
            .arm, .armeb => .arm,
            .thumb, .thumbeb => .thumb,
            .powerpc64le => .powerpc64le,
            .powerpc64 => .powerpc64,
            .powerpc => .powerpc,
            .powerpcle => .powerpcle,
            .sparc64 => .sparc64,
            .sparc => .sparc,
            .avr => .avr,
            .loongarch64 => .loongarch64,
            .loongarch32 => .loongarch32,
            .m68k => .m68k,
            .bpfel => .bpfel,
            .bpfeb => .bpfeb,
            else => return null,
        },
        .format = switch (target.ofmt) {
            .elf => .elf,
            .coff => .coff,
            .macho => .macho,
            // For the instructions in functions: these formats hold bytes as ELF's sections do.
            .raw, .hex => .elf,
            else => return null,
        },
        // The others that have both orders have an architecture for each.
        .big = switch (target.cpu.arch) {
            .aarch64be, .armeb, .thumbeb, .riscv64be, .riscv32be => true,
            else => false,
        },
        .thumb = if (!target.cpu.arch.isArm() or target.cpu.hasAny(.arm, &.{ .v7, .thumb2 })) .all else if (target.cpu.has(.arm, .v8m)) .v8m_base else .v6,
        .la32r = target.cpu.arch == .loongarch32 and !target.cpu.has(.loongarch, .@"32s"),
        .v8plus = target.cpu.arch == .sparc and target.cpu.has(.sparc, .v9),
        .bpf = if (target.os.tag != .solana) .kernel else switch (@import("../link.sig").bpf.solanaVersion(target) orelse 3) {
            0 => .sbpf0,
            1 => .sbpf1,
            2 => .sbpf2,
            3 => .sbpf3,
        },
        .release6 = target.cpu.arch.isMipsR6() or target.cpu.hasAny(.mips, &.{ .mips32r6, .mips64r6 }),
    };
}

pub const Code = struct {
    mem: []align(16) u8,
    out: lib.Output,

    pub fn deinit(c: *Code, gpa: Allocator) void {
        gpa.free(c.mem);
        c.* = undefined;
    }
};

const limit = 1 << 30;

/// All of a source file. `source` must stay as long as the result.
pub fn whole(gpa: Allocator, source: []const u8, target: lib.Target, message: *Message) Error!Code {
    var size: usize = lib.memoryFor(source.len);
    while (true) : (size *= 2) {
        const mem = try gpa.alignedAlloc(u8, .@"16", size);
        var diag: lib.Diag = .{};
        const out = lib.assemble(source, .{ .target = target }, mem, &diag) catch |err| {
            gpa.free(mem);
            switch (err) {
                error.NoSpace => {
                    if (size < limit) continue;
                    message.set("the assembly is too large", .{});
                },
                error.Invalid, error.Unsupported => message.take(&diag),
            }
            return error.Refused;
        };
        return .{ .mem = mem, .out = out };
    }
}

/// Instructions of inline assembly of Sig. Only section 0 has contents; nothing in it is visible
/// from outside.
pub fn inlined(gpa: Allocator, source: []const u8, operands: []const lib.inline_asm.Operand, target: lib.Target, message: *Message) Error!Code {
    var size: usize = (32 << 10) + (32 * source.len);
    while (true) : (size *= 2) {
        const mem = try gpa.alignedAlloc(u8, .@"16", size);
        var diag: lib.Diag = .{};
        const out = lib.inline_asm.assembleInline(source, operands, .{ .target = target, .style = .sig }, mem, &diag) catch |err| {
            gpa.free(mem);
            switch (err) {
                error.NoSpace => {
                    if (size < limit) continue;
                    message.set("the inline assembly is too large", .{});
                },
                error.Invalid, error.Unsupported => message.take(&diag),
            }
            return error.Refused;
        };
        var code: Code = .{ .mem = mem, .out = out };
        errdefer code.deinit(gpa);
        for (out.sections, 0..) |*s, i| if (i != 0 and s.size != 0) {
            message.set("inline assembly with a section of its own", .{});
            return error.Refused;
        };
        for (out.symbols) |*s| if (s.place == .undefined) {
            if (s.binding != .weak and s.visibility == .default) continue;
            message.set("inline assembly that declares the symbol '{s}'", .{s.name});
            return error.Refused;
        } else if (s.binding != .local) {
            message.set("inline assembly that defines the symbol '{s}'", .{s.name});
            return error.Refused;
        };
        return code;
    }
}

/// The object file of `code`, for the caller to free.
pub fn objectFile(gpa: Allocator, code: *const Code, target: lib.Target, message: *Message) Error![]u8 {
    var size: usize = code.mem.len;
    while (true) : (size *= 2) {
        const buffer = try gpa.alloc(u8, size);
        errdefer gpa.free(buffer);
        const bytes = lib.object.write(&code.out, target, buffer) catch |err| switch (err) {
            error.NoSpace => {
                if (size < limit) {
                    gpa.free(buffer);
                    continue;
                }
                message.set("the object file of the assembly is too large", .{});
                return error.Refused;
            },
            error.Invalid, error.Unsupported => {
                message.set("the object format cannot hold a relocation or section of the assembly", .{});
                return error.Refused;
            },
        };
        const result = try gpa.dupe(u8, bytes);
        gpa.free(buffer);
        return result;
    }
}

/// Text that only makes sense as a whole: it switches the syntax, repeats lines, or leaves some
/// of them out.
pub fn isWhole(source: []const u8) bool {
    for ([_][]const u8{
        ".intel_syntax", ".macro", ".rept", ".irp", ".if", ".pushsection", ".section", "/*",
    }) |x| if (std.mem.find(u8, source, x) != null) return true;
    return false;
}

test isWhole {
    try std.testing.expect(isWhole(" .rept 3\nnop\n.endr"));
    try std.testing.expect(!isWhole("nop\n .cfi_undefined %%rip"));
}
