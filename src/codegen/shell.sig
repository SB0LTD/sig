//! Functions with a calling convention that differs from C's only in who saves the registers and
//! in how the function is left: interrupt handlers, `preserve_most`, ARM64's `vfabi`.
//!
//! Such a function is an ordinary one of C with a few instructions in front, its shell: they save
//! what C lets a function change, call what is behind them, bring everything back and leave the
//! way the convention wants. The call goes to the end of the shell, so the linker is not asked
//! for anything, and the compiler's backends translate the function as they do any other.
//!
//! Whoever calls such a function calls it like one of C: it changes less than it may.

const std = @import("std");
const InternPool = @import("../InternPool.sig");
const Type = @import("../Type.sig");
const Module = @import("../Module.sig");
const Zcu = @import("../Zcu.sig");
const Cc = std.lang.CallingConvention;

/// Whether the function gets a shell. AVR's conventions of this kind are the backend's own; to an
/// ARM microcontroller a handler is an ordinary function.
pub fn needed(target: *const std.Target, cc: Cc.Tag) bool {
    return switch (cc) {
        .x86_64_interrupt,
        .x86_64_preserve_most,
        .x86_interrupt,
        .aarch64_vfabi,
        .aarch64_preserve_most,
        .riscv64_interrupt,
        .riscv32_interrupt,
        .riscv64_preserve_most,
        .riscv32_preserve_most,
        .mips_interrupt,
        .m68k_interrupt,
        => true,
        .arm_interrupt => !target.cpu.has(.arm, .mclass),
        else => false,
    };
}

/// The convention of the function in the shell, which is also the one for its callers.
pub fn inside(target: *const std.Target, cc: Cc) Cc {
    return if (needed(target, cc)) target.cCallingConvention() orelse cc else cc;
}

/// The type of the function in the shell.
pub fn insideType(pt: Zcu.PerThread, target: *const std.Target, fn_ty: InternPool.Index) std.mem.Allocator.Error!InternPool.Index {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const info = zcu.typeToFunc(.fromInterned(fn_ty)).?;
    if (!needed(target, info.cc)) return fn_ty;
    const params = try zcu.gpa.dupe(InternPool.Index, info.param_types.get(ip));
    defer zcu.gpa.free(params);
    return (try pt.funcType(.{
        .param_types = params,
        .return_type = info.return_type,
        .noalias_bits = info.noalias_bits,
        .cc = inside(target, info.cc),
        .is_var_args = info.is_var_args,
        .is_noinline = info.is_noinline,
    })).toIntern();
}

/// What keeps a function of this type from having a shell here, if it needs one.
pub fn refusal(zcu: *Zcu, target: *const std.Target, fn_ty: InternPool.Index) ?[]const u8 {
    const info = zcu.typeToFunc(.fromInterned(fn_ty)).?;
    if (!needed(target, info.cc)) return null;
    const cpu = &target.cpu;
    switch (info.cc) {
        .x86_64_interrupt, .x86_interrupt => if (cpu.has(.x86, .avx512f))
            return "an interrupt handler for a processor with AVX-512, whose registers it would have to save: compile it with -avx512f",
        .riscv64_interrupt, .riscv32_interrupt => if (cpu.has(.riscv, .v))
            return "an interrupt handler for a processor with the extension V, whose registers it would have to save: compile it without",
        .mips_interrupt => {
            if (!cpu.has(.mips, .mips32r2)) return "an interrupt handler for a processor before MIPS32r2";
            if (zcu.comp.config.pic) return "an interrupt handler in position-independent code";
        },
        .x86_64_preserve_most => if (target.ptrBitWidth() != 64) return "this calling convention with addresses of 32 bits",
        else => {},
    }
    switch (info.cc) {
        .x86_64_preserve_most, .aarch64_vfabi, .aarch64_preserve_most, .riscv64_preserve_most, .riscv32_preserve_most => {},
        else => return null,
    }
    // The shell stands between the function and what is on the stack for it.
    if (info.is_var_args) return "variable arguments of a function with this calling convention";
    const word: u64 = target.ptrBitWidth() / 8;
    const win = info.cc == .x86_64_preserve_most and (target.os.tag == .windows or target.os.tag == .uefi);
    const max: struct { ints: u64, floats: u64 } = switch (info.cc) {
        .x86_64_preserve_most => if (win) .{ .ints = 4, .floats = 4 } else .{ .ints = 6, .floats = 8 },
        else => .{ .ints = 8, .floats = 8 },
    };
    const ret: Type = .fromInterned(info.return_type);
    var ints: u64 = 0;
    var floats: u64 = 0;
    if (inMemory(ret, zcu)) ints += 1;
    for (info.param_types.get(&zcu.intern_pool)) |p| {
        const ty: Type = .fromInterned(p);
        if (!ty.hasRuntimeBits(zcu)) continue;
        switch (ty.zigTypeTag(zcu)) {
            .float, .vector => {
                // Those of the x87 are on the stack.
                if (ty.abiSize(zcu) > 16 or (ty.zigTypeTag(zcu) == .float and ty.floatBits(target) == 80)) return "such an argument of a function with this calling convention";
                floats += 1;
                // RISC-V without registers for them.
                if (target.cpu.arch.isRiscv()) ints += std.mem.alignForward(u64, ty.abiSize(zcu), word) / word;
            },
            else => {
                // What is larger comes by its address or on the stack, depending on the processor.
                if (ty.abiSize(zcu) > 2 * word) return "a large argument of a function with this calling convention";
                // One of two words may skip a register.
                ints += if (ty.abiSize(zcu) > word) 3 else 1;
                floats += if (isAggregate(ty, zcu)) 4 else 0;
            },
        }
    }
    if (ints > max.ints or floats > max.floats or (win and ints + floats > 4))
        return "so many arguments of a function with this calling convention";
    // rax and rdx come back as they were, unless the result is there.
    if (info.cc == .x86_64_preserve_most and isAggregate(ret, zcu))
        return "a result of several parts from a function with this calling convention";
    return null;
}
fn isAggregate(ty: Type, zcu: *Zcu) bool {
    return switch (ty.zigTypeTag(zcu)) {
        .@"struct", .@"union", .array => ty.hasRuntimeBits(zcu),
        else => false,
    };
}
fn inMemory(ty: Type, zcu: *Zcu) bool {
    if (ty.isNoReturn(zcu) or !ty.hasRuntimeBits(zcu)) return false;
    return isAggregate(ty, zcu) or ty.abiSize(zcu) > 16;
}

/// The instructions.
pub const Shell = struct {
    buf: [1024]u8 = undefined,
    /// All of them.
    n: u32 = 0,
    /// The first of the call. When it is reached, the frame is `cfa` bytes below what was there
    /// before the function, from the frame pointer.
    call: u32 = 0,
    cfa: u32 = 0,
    endian: std.lang.Endian = .little,

    pub fn bytes(s: *const Shell) []const u8 {
        return s.buf[0..s.n];
    }
    fn put(s: *Shell, x: []const u8) void {
        @memcpy(s.buf[s.n..][0..x.len], x);
        s.n += @intCast(x.len);
    }
    fn half(s: *Shell, x: u16) void {
        std.mem.writeInt(u16, s.buf[s.n..][0..2], x, s.endian);
        s.n += 2;
    }
    fn halves(s: *Shell, xs: []const u16) void {
        for (xs) |x| s.half(x);
    }
    fn word(s: *Shell, x: u32) void {
        std.mem.writeInt(u32, s.buf[s.n..][0..4], x, s.endian);
        s.n += 4;
    }
    fn words(s: *Shell, xs: []const u32) void {
        for (xs) |x| s.word(x);
    }
    /// A word that depends on where the end is.
    fn setWord(s: *Shell, at: u32, x: u32) void {
        std.mem.writeInt(u32, s.buf[at..][0..4], x, s.endian);
    }
};

/// The shell of a function that needs one. `body`: its code, or null when it is not known yet.
pub fn make(zcu: *Zcu, mod: *const Module, fn_ty: InternPool.Index, body: ?[]const u8) Shell {
    const info = zcu.typeToFunc(.fromInterned(fn_ty)).?;
    const target = &mod.resolved_target.result;
    const cpu = &target.cpu;
    var s: Shell = .{ .endian = cpu.arch.endian() };
    // `-fcf-protection`: the processor comes here for an interrupt or through an address.
    if (mod.branches().landing) switch (cpu.arch) {
        .x86_64 => s.put(&.{ 0xf3, 0x0f, 0x1e, 0xfa }), // endbr64
        .x86 => s.put(&.{ 0xf3, 0x0f, 0x1e, 0xfb }), // endbr32
        else => {},
    };
    const marks = Aarch64Marks.of(mod);
    switch (info.cc) {
        .x86_64_interrupt => x86_64Interrupt(&s, .{
            .code = info.param_types.len > 1,
            .win = target.os.tag == .windows or target.os.tag == .uefi,
            .vectors = if (cpu.has(.x86, .avx)) 32 else if (cpu.has(.x86, .sse)) 16 else 0,
        }),
        .x86_interrupt => x86Interrupt(&s, .{
            .code = info.param_types.len > 1,
            .win = false,
            .vectors = if (cpu.has(.x86, .avx)) 32 else if (cpu.has(.x86, .sse)) 16 else 0,
        }),
        .x86_64_preserve_most => {
            const ret: Type = .fromInterned(info.return_type);
            const back = !ret.isNoReturn(zcu) and ret.hasRuntimeBits(zcu);
            const int = back and switch (ret.zigTypeTag(zcu)) {
                .float, .vector => false,
                else => true,
            };
            x86_64PreserveMost(&s, .{
                .rax = !int and !(back and ret.abiSize(zcu) > 16),
                .rdx = !(int and ret.abiSize(zcu) > 8),
                .win = target.os.tag == .windows or target.os.tag == .uefi,
            });
        },
        .aarch64_preserve_most => {
            s.endian = .little;
            aarch64PreserveMost(&s, marks);
        },
        .aarch64_vfabi => {
            s.endian = .little;
            aarch64Vectors(&s, marks);
        },
        .riscv64_interrupt, .riscv32_interrupt => |o| riscvInterrupt(&s, .{
            .wide = target.ptrBitWidth() == 64,
            .few = cpu.has(.riscv, .e),
            .float = if (body != null and !riscvFloats(body.?, target.ptrBitWidth() == 32)) 0 else if (cpu.has(.riscv, .d)) 8 else if (cpu.has(.riscv, .f)) 4 else 0,
            .leave = switch (o.mode) {
                .supervisor => 0x1020_0073, // sret
                .machine => 0x3020_0073, // mret
            },
        }),
        .riscv64_preserve_most, .riscv32_preserve_most => riscvPreserveMost(&s, target.ptrBitWidth() == 64),
        .arm_interrupt => |o| {
            const x: Arm = .{
                // Where lr is behind the instruction to go on with.
                .behind = switch (o.type) {
                    .generic, .irq, .fiq, .abort => 4,
                    .swi, .undef => 0,
                },
                .floats = cpu.has(.arm, .vfp2sp) and (cpu.arch.isThumb() or body == null or armFloats(body.?)),
                .high = cpu.has(.arm, .d32),
            };
            if (cpu.arch.isThumb()) thumbInterrupt(&s, x) else armInterrupt(&s, x);
        },
        .mips_interrupt => |o| mipsInterrupt(&s, o.mode, cpu.has(.mips, .mips32r6), target.abi.float() != .soft),
        .m68k_interrupt => m68kInterrupt(&s, @import("m68k/opt.sig").hasFloat(target)),
        else => unreachable,
    }
    return s;
}

/// Puts the shell in front of `mir`, which has its code in `code` or `bytes`, and places in the
/// code in fields `at`. How the frame is undone is not said of it: callers end there.
pub fn wrap(zcu: *Zcu, mod: *const Module, fn_ty: InternPool.Index, mir: anytype) std.mem.Allocator.Error!void {
    const gpa = zcu.gpa;
    const Mir = @TypeOf(mir.*);
    if (!needed(&mod.resolved_target.result, zcu.typeToFunc(.fromInterned(fn_ty)).?.cc)) return;
    const name = if (@hasField(Mir, "code")) "code" else "bytes";
    const shell = make(zcu, mod, fn_ty, @field(mir, name));
    const all = try std.mem.concat(gpa, u8, &.{ shell.bytes(), @field(mir, name) });
    gpa.free(@field(mir, name));
    @field(mir, name) = all;
    inline for (.{ "refs", "relocs", "lines", "steps", "data" }) |list| if (@hasField(Mir, list)) {
        // The memory is the `Mir`'s own.
        for (@constCast(@field(mir, list))) |*x| {
            x.at += shell.n;
            // RISC-V: where the other half of the address is.
            if (@hasField(@TypeOf(x.*), "hi")) x.hi += shell.n;
        }
    };
    if (@hasField(Mir, "points")) for (@constCast(mir.points)) |*x| {
        x.* += shell.n;
    };
    if (@typeInfo(@TypeOf(mir.frame)) == .optional) {
        mir.frame = null;
    } else {
        gpa.free(mir.frame);
        mir.frame = &.{};
    }
    if (@hasField(Mir, "framed")) mir.framed = false;
    if (@hasField(Mir, "naked")) mir.naked = true;
}

// x86

const X86 = struct {
    /// The processor has pushed an error code too.
    code: bool,
    win: bool,
    /// Bytes of a vector register.
    vectors: u32,
};

/// movups or vmovups between vector register `i` and `[sp + off]`
fn x86Vector(s: *Shell, size: u32, i: u8, off: u32, load: bool) void {
    const op: u8 = if (load) 0x10 else 0x11;
    if (size == 32) {
        s.put(&.{ 0xc5, if (i < 8) 0xfc else 0x7c, op });
    } else {
        if (i >= 8) s.put(&.{0x44});
        s.put(&.{ 0x0f, op });
    }
    s.put(&.{ 0x84 | ((i & 7) << 3), 0x24 });
    s.word(off);
}

fn x86_64Interrupt(s: *Shell, o: X86) void {
    const skip: u8 = if (o.code) 8 else 0;
    s.put(&.{ 0x55, 0x48, 0x89, 0xe5 }); // push rbp; mov rbp, rsp
    s.put(&.{ 0x50, 0x51, 0x52, 0x56, 0x57, 0x41, 0x50, 0x41, 0x51, 0x41, 0x52, 0x41, 0x53 }); // push rax, rcx, rdx, rsi, rdi, r8 to r11
    s.put(&.{ 0x48, 0x83, 0xe4, if (o.vectors == 32) 0xe0 else 0xf0 }); // and rsp, -16
    const home: u32 = if (o.win) 32 else 0;
    const room = home + 16 * o.vectors;
    if (room != 0) {
        s.put(&.{ 0x48, 0x81, 0xec }); // sub rsp, room
        s.word(room);
    }
    if (o.vectors != 0) for (0..16) |i| x86Vector(s, o.vectors, @intCast(i), home + @as(u32, @intCast(i)) * o.vectors, false);
    s.put(&.{0xfc}); // cld
    s.put(&.{ 0x48, 0x8d, if (o.win) 0x4d else 0x7d, 8 + skip }); // lea rcx or rdi, [rbp + 8]
    if (o.code) s.put(&.{ 0x48, 0x8b, if (o.win) 0x55 else 0x75, 8 }); // mov rdx or rsi, [rbp + 8]
    s.call = s.n;
    s.cfa = 16 + @as(u32, skip);
    s.put(&.{0xe8});
    const at = s.n;
    s.word(0);
    if (o.vectors != 0) for (0..16) |i| x86Vector(s, o.vectors, @intCast(i), home + @as(u32, @intCast(i)) * o.vectors, true);
    s.put(&.{ 0x48, 0x8d, 0x65, 0xb8 }); // lea rsp, [rbp - 72]
    s.put(&.{ 0x41, 0x5b, 0x41, 0x5a, 0x41, 0x59, 0x41, 0x58, 0x5f, 0x5e, 0x5a, 0x59, 0x58, 0x5d }); // pop
    if (o.code) s.put(&.{ 0x48, 0x83, 0xc4, 0x08 }); // add rsp, 8
    s.put(&.{ 0x48, 0xcf }); // iretq
    s.setWord(at, s.n - (at + 4));
}

fn x86Interrupt(s: *Shell, o: X86) void {
    const skip: u8 = if (o.code) 4 else 0;
    s.put(&.{ 0x55, 0x89, 0xe5, 0x50, 0x51, 0x52 }); // push ebp; mov ebp, esp; push eax, ecx, edx
    s.put(&.{ 0x83, 0xe4, if (o.vectors == 32) 0xe0 else 0xf0 }); // and esp, -16
    // The arguments are at the bottom.
    const room = 32 + 8 * o.vectors;
    s.put(&.{ 0x81, 0xec }); // sub esp, room
    s.word(room);
    if (o.vectors != 0) for (0..8) |i| x86Vector(s, o.vectors, @intCast(i), 32 + @as(u32, @intCast(i)) * o.vectors, false);
    s.put(&.{0xfc}); // cld
    s.put(&.{ 0x8d, 0x45, 4 + skip, 0x89, 0x04, 0x24 }); // lea eax, [ebp + 4]; mov [esp], eax
    if (o.code) s.put(&.{ 0x8b, 0x45, 0x04, 0x89, 0x44, 0x24, 0x04 }); // mov eax, [ebp + 4]; mov [esp + 4], eax
    s.call = s.n;
    s.cfa = 8 + @as(u32, skip);
    s.put(&.{0xe8});
    const at = s.n;
    s.word(0);
    if (o.vectors != 0) for (0..8) |i| x86Vector(s, o.vectors, @intCast(i), 32 + @as(u32, @intCast(i)) * o.vectors, true);
    s.put(&.{ 0x8d, 0x65, 0xf4, 0x5a, 0x59, 0x58, 0x5d }); // lea esp, [ebp - 12]; pop edx, ecx, eax, ebp
    if (o.code) s.put(&.{ 0x83, 0xc4, 0x04 }); // add esp, 4
    s.put(&.{0xcf}); // iretd
    s.setWord(at, s.n - (at + 4));
}

/// Everything but r11 and the vectors stays as it was. `rax`, `rdx`: also these, no result is there.
fn x86_64PreserveMost(s: *Shell, o: struct { rax: bool, rdx: bool, win: bool }) void {
    s.put(&.{ 0x55, 0x48, 0x89, 0xe5 }); // push rbp; mov rbp, rsp
    s.put(&.{ 0x50, 0x52, 0x51, 0x56, 0x57, 0x41, 0x50, 0x41, 0x51, 0x41, 0x52 }); // push rax, rdx, rcx, rsi, rdi, r8, r9, r10
    if (o.win) s.put(&.{ 0x48, 0x83, 0xec, 0x20 }); // sub rsp, 32
    s.call = s.n;
    s.cfa = 16;
    s.put(&.{0xe8});
    const at = s.n;
    s.word(0);
    if (o.win) s.put(&.{ 0x48, 0x83, 0xc4, 0x20 });
    s.put(&.{ 0x41, 0x5a, 0x41, 0x59, 0x41, 0x58, 0x5f, 0x5e, 0x59 }); // pop r10, r9, r8, rdi, rsi, rcx
    if (o.rdx) s.put(&.{0x5a}) else s.put(&.{ 0x48, 0x83, 0xc4, 0x08 });
    if (o.rax) s.put(&.{0x58}) else s.put(&.{ 0x48, 0x83, 0xc4, 0x08 });
    s.put(&.{ 0x5d, 0xc3 }); // pop rbp; ret
    s.setWord(at, s.n - (at + 4));
}

// ARM64

/// stp or ldp of two registers at `[sp + off]`
fn aarch64Pair(op: u32, scale: u5, a: u32, off: u32) u32 {
    return op | ((off >> scale) << 15) | ((a + 1) << 10) | (31 << 5) | a;
}
/// `-mbranch-protection`: the first instruction, and the one in front of the return.
const Aarch64Marks = struct {
    first: ?u32 = null,
    last: ?u32 = null,

    fn of(mod: *const Module) Aarch64Marks {
        const b = mod.branches();
        // The shell always stores the return address. Signing is a landing place too.
        if (b.sign != .none) return if (b.key_b)
            .{ .first = 0xd503_237f, .last = 0xd503_23ff } // pacibsp, autibsp
        else
            .{ .first = 0xd503_233f, .last = 0xd503_23bf }; // paciasp, autiasp
        return if (b.landing) .{ .first = 0xd503_245f } else .{}; // bti c
    }
};
fn aarch64PreserveMost(s: *Shell, marks: Aarch64Marks) void {
    if (marks.first) |x| s.word(x);
    s.words(&.{ 0xa9bb_7bfd, 0x9100_03fd }); // stp x29, x30, [sp, #-80]!; mov x29, sp
    for ([_]u32{ 9, 11, 13 }, 0..) |r, i| s.word(aarch64Pair(0xa900_0000, 3, r, @intCast(16 + 16 * i)));
    s.word(0xf900_23ef); // str x15, [sp, #64]
    s.call = s.n;
    const at = s.n;
    s.word(0);
    for ([_]u32{ 9, 11, 13 }, 0..) |r, i| s.word(aarch64Pair(0xa940_0000, 3, r, @intCast(16 + 16 * i)));
    s.words(&.{ 0xf940_23ef, 0xa8c5_7bfd }); // ldr x15, [sp, #64]; ldp x29, x30, [sp], #80
    if (marks.last) |x| s.word(x);
    s.word(0xd65f_03c0); // ret
    s.setWord(at, 0x9400_0000 | ((s.n - at) / 4)); // bl
}
/// All of q8 to q23 stays as it was; a function of C keeps the lower halves of the first eight.
fn aarch64Vectors(s: *Shell, marks: Aarch64Marks) void {
    if (marks.first) |x| s.word(x);
    s.words(&.{ 0xa9af_7bfd, 0x9100_03fd }); // stp x29, x30, [sp, #-272]!; mov x29, sp
    for (0..8) |i| s.word(aarch64Pair(0xad00_0000, 4, @intCast(8 + 2 * i), @intCast(16 + 32 * i)));
    s.call = s.n;
    const at = s.n;
    s.word(0);
    for (0..8) |i| s.word(aarch64Pair(0xad40_0000, 4, @intCast(8 + 2 * i), @intCast(16 + 32 * i)));
    s.word(0xa8d1_7bfd); // ldp x29, x30, [sp], #272
    if (marks.last) |x| s.word(x);
    s.word(0xd65f_03c0); // ret
    s.setWord(at, 0x9400_0000 | ((s.n - at) / 4)); // bl
}

// RISC-V

fn riscvStore(op: u32, f3: u32, r: u32, off: u32) u32 {
    return ((off >> 5) << 25) | (r << 20) | (2 << 15) | (f3 << 12) | ((off & 31) << 7) | op;
}
fn riscvLoad(op: u32, f3: u32, r: u32, off: u32) u32 {
    return (off << 20) | (2 << 15) | (f3 << 12) | (r << 7) | op;
}
fn riscvStack(by: i32) u32 {
    return (@as(u32, @bitCast(by)) << 20) | (2 << 15) | (2 << 7) | 0x13; // addi sp, sp, by
}
/// `jal ra` over less than 2 KB
fn riscvCall(off: u32) u32 {
    return ((off >> 1) << 21) | (1 << 7) | 0x6f;
}
const Riscv = struct {
    wide: bool,
    few: bool,
    /// Bytes of a float register; 0: there are none, or nobody touches them.
    float: u32,
    leave: u32,
};
const riscv_ints = [_]u5{ 1, 5, 6, 7, 10, 11, 12, 13, 14, 15, 16, 17, 28, 29, 30, 31 };
const riscv_floats = [_]u5{ 0, 1, 2, 3, 4, 5, 6, 7, 10, 11, 12, 13, 14, 15, 16, 17, 28, 29, 30, 31 };
fn riscvInterrupt(s: *Shell, o: Riscv) void {
    s.endian = .little;
    const word: u32 = if (o.wide) 8 else 4;
    const f3: u32 = if (o.wide) 3 else 2;
    const ff3: u32 = if (o.float == 8) 3 else 2;
    const ints = riscv_ints[0..if (o.few) 10 else riscv_ints.len];
    // A place for fcsr, and the floats behind it at a multiple of 8.
    const floats_at = std.mem.alignForward(u32, @intCast(ints.len * word + 4), 8);
    const size = std.mem.alignForward(u32, floats_at + @as(u32, riscv_floats.len) * o.float, 16);
    s.word(riscvStack(-@as(i32, @intCast(size))));
    for (ints, 0..) |r, i| s.word(riscvStore(0x23, f3, r, @as(u32, @intCast(i)) * word));
    if (o.float != 0) {
        for (riscv_floats, 0..) |r, i| s.word(riscvStore(0x27, ff3, r, floats_at + @as(u32, @intCast(i)) * o.float));
        s.word(0x0030_22f3); // frcsr t0
        s.word(riscvStore(0x23, 2, 5, @intCast(ints.len * word))); // sw t0
    }
    s.call = s.n;
    const at = s.n;
    s.word(0);
    if (o.float != 0) {
        s.word(riscvLoad(0x03, 2, 5, @intCast(ints.len * word))); // lw t0
        s.word(0x0032_9073); // fscsr t0
        for (riscv_floats, 0..) |r, i| s.word(riscvLoad(0x07, ff3, r, floats_at + @as(u32, @intCast(i)) * o.float));
    }
    for (ints, 0..) |r, i| s.word(riscvLoad(0x03, f3, r, @as(u32, @intCast(i)) * word));
    s.word(riscvStack(@intCast(size)));
    s.word(o.leave);
    s.setWord(at, riscvCall(s.n - at));
}
/// t0 is the only one that does not stay as it was, besides those for arguments.
fn riscvPreserveMost(s: *Shell, wide: bool) void {
    s.endian = .little;
    const word: u32 = if (wide) 8 else 4;
    const f3: u32 = if (wide) 3 else 2;
    const kept = [_]u5{ 1, 6, 7, 28, 29, 30, 31 };
    const size = std.mem.alignForward(u32, @as(u32, kept.len) * word, 16);
    s.word(riscvStack(-@as(i32, @intCast(size))));
    for (kept, 0..) |r, i| s.word(riscvStore(0x23, f3, r, @as(u32, @intCast(i)) * word));
    s.call = s.n;
    const at = s.n;
    s.word(0);
    for (kept, 0..) |r, i| s.word(riscvLoad(0x03, f3, r, @as(u32, @intCast(i)) * word));
    s.words(&.{ riscvStack(@intCast(size)), 0x0000_8067 }); // ret
    s.setWord(at, riscvCall(s.n - at));
}
/// Whether the code may change float registers: itself, or in what it calls.
fn riscvFloats(code: []const u8, narrow: bool) bool {
    var at: usize = 0;
    while (at + 2 <= code.len) {
        const x = std.mem.readInt(u16, code[at..][0..2], .little);
        if (x & 3 == 3) {
            if (at + 4 > code.len) return true;
            const w = std.mem.readInt(u32, code[at..][0..4], .little);
            switch (w & 0x7f) {
                0x07, 0x27, 0x43, 0x47, 0x4b, 0x4f, 0x53 => return true,
                // jal and jalr that come back
                0x6f, 0x67 => if ((w >> 7) & 31 != 0) return true,
                else => {},
            }
            at += 4;
            continue;
        }
        const f3 = x >> 13;
        switch (x & 3) {
            0, 2 => {
                if (f3 == 1 or f3 == 5) return true;
                if (narrow and (f3 == 3 or f3 == 7)) return true;
                // c.jalr
                if (x & 3 == 2 and x & 0xf07f == 0x9002 and x != 0x9002) return true;
            },
            // c.jal
            else => if (narrow and f3 == 1) return true,
        }
        at += 2;
    }
    return false;
}

// ARM

const Arm = struct {
    behind: u32,
    floats: bool,
    /// d16 to d31 exist.
    high: bool,
};
/// The stack may be at any multiple of 4: r4 keeps where it was.
fn armInterrupt(s: *Shell, o: Arm) void {
    s.endian = .little;
    if (o.behind != 0) s.word(0xe24e_e000 | o.behind); // sub lr, lr, #4
    s.words(&.{ 0xe92d_501f, 0xe1a0_400d, 0xe3cd_d007 }); // push {r0-r4, r12, lr}; mov r4, sp; bic sp, sp, #7
    if (o.floats) {
        s.word(0xed2d_0b10); // vpush {d0-d7}
        if (o.high) s.word(0xed6d_0b20); // vpush {d16-d31}
        s.words(&.{ 0xeef1_0a10, 0xe92d_0003 }); // vmrs r0, fpscr; push {r0, r1}
    }
    s.call = s.n;
    const at = s.n;
    s.word(0);
    if (o.floats) {
        s.words(&.{ 0xe8bd_0003, 0xeee1_0a10 }); // pop {r0, r1}; vmsr fpscr, r0
        if (o.high) s.word(0xecfd_0b20);
        s.word(0xecbd_0b10);
    }
    s.words(&.{ 0xe1a0_d004, 0xe8fd_901f }); // mov sp, r4; ldm sp!, {r0-r4, r12, pc}^
    s.setWord(at, 0xeb00_0000 | (((s.n - at - 8) / 4) & 0xff_ffff)); // bl
}
fn thumbInterrupt(s: *Shell, o: Arm) void {
    s.endian = .little;
    if (o.behind != 0) s.halves(&.{ 0xf1ae, @intCast(0x0e00 | o.behind) }); // sub.w lr, lr, #4
    s.halves(&.{ 0xe92d, 0x501f, 0x466c, 0xf024, 0x0c07, 0x46e5 }); // push.w {r0-r4, r12, lr}; mov r4, sp; bic.w r12, r4, #7; mov sp, r12
    if (o.floats) {
        s.halves(&.{ 0xed2d, 0x0b10 });
        if (o.high) s.halves(&.{ 0xed6d, 0x0b20 });
        s.halves(&.{ 0xeef1, 0x0a10, 0xb403 });
    }
    s.call = s.n;
    const at = s.n;
    s.halves(&.{ 0, 0 });
    if (o.floats) {
        s.halves(&.{ 0xbc03, 0xeee1, 0x0a10 });
        if (o.high) s.halves(&.{ 0xecfd, 0x0b20 });
        s.halves(&.{ 0xecbd, 0x0b10 });
    }
    s.halves(&.{ 0x46a5, 0xe8bd, 0x501f, 0xf3de, 0x8f00 }); // mov sp, r4; pop.w {r0-r4, r12, lr}; subs pc, lr, #0
    // Constants in the function count on that.
    if (s.n % 4 != 0) s.half(0xbf00);
    const end = s.n;
    s.n = at;
    s.halves(&.{ 0xf000, @intCast(0xf800 | ((end - at - 4) / 2)) }); // bl
    s.n = end;
}
fn armFloats(code: []const u8) bool {
    var at: usize = 0;
    while (at + 4 <= code.len) : (at += 4) {
        const w = std.mem.readInt(u32, code[at..][0..4], .little);
        // Loads, stores and operations of the coprocessors 10 and 11, and NEON.
        if (w & 0x0c00_0e00 == 0x0c00_0a00) return true;
        if (w & 0xfe00_0000 == 0xf200_0000 or w & 0xff10_0000 == 0xf400_0000) return true;
        // bl, blx
        if (w & 0x0f00_0000 == 0x0b00_0000 or w & 0xfe00_0000 == 0xfa00_0000 or w & 0x0fff_fff0 == 0x012f_ff30) return true;
    }
    return false;
}

// MIPS32r2 with o32

fn mipsInterrupt(s: *Shell, mode: Cc.MipsInterruptOptions.InterruptMode, r6: bool, fpu: bool) void {
    const k0 = 26;
    const k1 = 27;
    const S = struct {
        fn mem(op: u32, r: u32, off: u32) u32 {
            return op | (29 << 21) | (r << 16) | off;
        }
        fn cop(op: u32, r: u32, c: u32) u32 {
            return op | (r << 16) | (c << 11);
        }
        /// ins to, from, pos, size
        fn ins(to: u32, from: u32, pos: u32, size: u32) u32 {
            return 0x7c00_0004 | (from << 21) | (to << 16) | ((pos + size - 1) << 11) | (pos << 6);
        }
    };
    const sw = 0xac00_0000;
    const lw = 0x8c00_0000;
    const mfc0 = 0x4000_0000;
    const mtc0 = 0x4080_0000;
    const ehb = 0xc0;
    const cause = 13;
    const epc = 14;
    const status = 12;
    // Sixteen bytes at the bottom belong to the function that is called.
    const size = 112;
    const kept = [_]u32{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 24, 25, 31 };
    if (mode == .eic) s.words(&.{
        S.cop(mfc0, k0, cause),
        0x7c00_0000 | (k0 << 21) | (k0 << 16) | (5 << 11) | (10 << 6), // ext k0, k0, 10, 6
    });
    s.words(&.{
        S.cop(mfc0, k1, epc),
        0x27bd_0000 | (0x1_0000 - size), // addiu sp, sp, -size
        S.mem(sw, k1, size - 4),
        S.cop(mfc0, k1, status),
        S.mem(sw, k1, size - 8),
    });
    // Only more important interrupts from here on: by level, or by mask.
    s.word(switch (mode) {
        .eic => S.ins(k1, k0, 10, 6),
        else => S.ins(k1, 0, 8, @backingInt(mode)),
    });
    // Out of the exception level, into the kernel's mode.
    s.word(S.ins(k1, 0, 1, 4));
    // The registers for floats are not saved: they cannot be used.
    if (fpu) s.word(S.ins(k1, 0, 29, 1));
    s.words(&.{ S.cop(mtc0, k1, status), ehb });
    for (kept, 0..) |r, i| s.word(S.mem(sw, r, @intCast(16 + 4 * i)));
    if (!r6) s.words(&.{ 0x10 | (8 << 11), 0x12 | (9 << 11), S.mem(sw, 8, 88), S.mem(sw, 9, 92) }); // mfhi t0; mflo t1
    s.call = s.n;
    const at = s.n;
    s.words(&.{ 0, 0 });
    if (!r6) s.words(&.{ S.mem(lw, 8, 88), S.mem(lw, 9, 92), 0x11 | (8 << 21), 0x13 | (9 << 21) }); // mthi t0; mtlo t1
    for (kept, 0..) |r, i| s.word(S.mem(lw, r, @intCast(16 + 4 * i)));
    s.words(&.{
        0x4160_6000, // di
        ehb,
        S.mem(lw, k1, size - 4),
        S.cop(mtc0, k1, epc),
        S.mem(lw, k1, size - 8),
        0x27bd_0000 | size,
        S.cop(mtc0, k1, status),
        ehb,
        0x4200_0018, // eret
        0,
    });
    s.setWord(at, 0x0411_0000 | ((s.n - at - 4) / 4)); // bal
}

// 68020 and later

fn m68kInterrupt(s: *Shell, fpu: bool) void {
    s.halves(&.{ 0x48e7, 0xc0c0 }); // movem.l d0-d1/a0-a1, -(sp)
    if (fpu) s.halves(&.{ 0xf227, 0xe003 }); // fmovem.x fp0-fp1, -(sp)
    s.call = s.n;
    s.half(0x6100); // bsr.w
    const at = s.n;
    s.half(0);
    if (fpu) s.halves(&.{ 0xf21f, 0xd0c0 });
    s.halves(&.{ 0x4cdf, 0x0303, 0x4e73 }); // movem.l (sp)+, d0-d1/a0-a1; rte
    const end = s.n;
    s.n = at;
    s.half(@intCast(end - at));
    s.n = end;
}

const testing = std.testing;

test "x86-64" {
    var s: Shell = .{};
    x86_64Interrupt(&s, .{ .code = true, .win = false, .vectors = 0 });
    const x = s.bytes();
    // The call goes to the end.
    try testing.expectEqual(0xe8, x[s.call]);
    try testing.expectEqual(s.n - s.call - 5, std.mem.readInt(u32, x[s.call + 1 ..][0..4], .little));
    try testing.expectEqualSlices(u8, &.{ 0x48, 0x83, 0xc4, 0x08, 0x48, 0xcf }, x[x.len - 6 ..]);
    s = .{};
    x86_64Interrupt(&s, .{ .code = false, .win = true, .vectors = 32 });
    try testing.expect(s.n < s.buf.len);
}

test "ARM64" {
    var s: Shell = .{};
    aarch64Vectors(&s, .{});
    const x = s.bytes();
    try testing.expectEqual(0xad00_a7e8, std.mem.readInt(u32, x[8..12], .little)); // stp q8, q9, [sp, #16]
    try testing.expectEqual(0x9400_0000 + (s.n - s.call) / 4, std.mem.readInt(u32, x[s.call..][0..4], .little));
    s = .{};
    aarch64PreserveMost(&s, .{ .first = 0xd503_233f, .last = 0xd503_23bf });
    try testing.expectEqual(0xd503_233f, std.mem.readInt(u32, s.bytes()[0..4], .little));
    try testing.expectEqual(0xd503_23bf, std.mem.readInt(u32, s.bytes()[s.n - 8 ..][0..4], .little));
}

test "RISC-V" {
    try testing.expectEqual(0x0011_3023, riscvStore(0x23, 3, 1, 0)); // sd ra, 0(sp)
    try testing.expectEqual(0x0281_3503, riscvLoad(0x03, 3, 10, 40)); // ld a0, 40(sp)
    try testing.expectEqual(0xff01_0113, riscvStack(-16));
    try testing.expectEqual(0x0080_00ef, riscvCall(8));
    try testing.expect(!riscvFloats(&.{ 0x13, 0x01, 0x01, 0xff, 0x82, 0x80 }, false)); // addi, c.jr ra
    try testing.expect(riscvFloats(&.{ 0x02, 0x95 }, false)); // c.jalr a0
    var s: Shell = .{};
    riscvInterrupt(&s, .{ .wide = true, .few = false, .float = 8, .leave = 0x3020_0073 });
    try testing.expectEqual(0, s.n % 4);
    try testing.expectEqual(riscvCall(s.n - s.call), std.mem.readInt(u32, s.bytes()[s.call..][0..4], .little));
}

test "ARM, MIPS and 68k" {
    for ([_]bool{ false, true }) |floats| {
        var s: Shell = .{};
        armInterrupt(&s, .{ .behind = 4, .floats = floats, .high = true });
        try testing.expectEqual(0xe8fd_901f, std.mem.readInt(u32, s.bytes()[s.n - 4 ..][0..4], .little));
        s = .{};
        thumbInterrupt(&s, .{ .behind = 4, .floats = floats, .high = false });
        try testing.expectEqual(0, s.n % 4);
        s = .{ .endian = .big };
        m68kInterrupt(&s, floats);
        try testing.expectEqual(0x4e73, std.mem.readInt(u16, s.bytes()[s.n - 2 ..][0..2], .big));
        s = .{ .endian = .big };
        mipsInterrupt(&s, .hw0, floats, floats);
        try testing.expectEqual(0x4200_0018, std.mem.readInt(u32, s.bytes()[s.n - 8 ..][0..4], .big));
    }
}
