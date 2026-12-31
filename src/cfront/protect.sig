//! `-fstack-protector`, `-strong` and `-all` for C and C++: where this target has the value of its
//! own, in the words of the assembler. Which functions need it, and the code, are `opt.protect`.

const std = @import("std");
const opt = @import("sig_opt");
const canary = @import("canary.sig");
const machine = @import("machine.sig");
const Module = @import("Module.sig");
const cabi = opt.cabi;
const Loc = opt.ir.Loc;

pub const Level = enum {
    none,
    /// Functions with an array of characters that has at least `ssp-buffer-size` bytes, or `alloca`.
    basic,
    /// And those with any array, or with a variable whose address is used.
    strong,
    all,

    /// The macro that says so.
    pub fn macro(x: Level) ?[2][]const u8 {
        return switch (x) {
            .none => null,
            .basic => .{ "__SSP__", "1" },
            .strong => .{ "__SSP_STRONG__", "2" },
            .all => .{ "__SSP_ALL__", "3" },
        };
    }
};

/// Fills in `m.protect`.
pub fn set(m: *Module, target: *const std.Target) Module.Error!void {
    if (m.o.protector == .none) return;
    const c = machine.clobbers(m.arch, m.abi);
    const failure = canary.failure(target);
    var x: opt.protect.Source = .{
        .which = switch (m.o.protector) {
            .none, .basic => .buffers,
            .strong => .strong,
            .all => .all,
        },
        .buffer = m.o.protector_buffer,
        .guard = switch (canary.place(target)) {
            .symbol => |name| .{ .variable = .{
                .link = try m.linkName(name),
                .indirect = !canary.isOwn(target) and (m.format == .macho or m.o.pic or m.o.pie),
            } },
            .thread => |off| .{ .code = .{
                .text = try thread(m, off),
                .ret = Loc.gp(machine.first(m.arch)),
                .gp_clobber = @as(u32, 1) << @intCast(machine.first(m.arch)),
            } },
        },
        .mixed = canary.mixed(target),
        .fail = .{ .link = try m.linkName(failure.name) },
        .argument = switch (failure.argument) {
            .none => .none,
            .value => .value,
            .text => .text,
        },
        .gp_clobber = c.gp,
        .sse_clobber = c.sse,
    };
    if (x.argument == .value and m.arch == .x86) {
        // The only one that takes its argument in ecx.
        x.fail.link = "@__security_check_cookie@4";
        x.loc = Loc.gp(1);
    } else {
        var s: cabi.State = if (m.arch == .loongarch64) .loongarch(m.abi) else .init(m.abi, false);
        const w = machine.word(m.arch);
        if (x.argument != .none) x.loc = s.arg(.{ .size = w, .alignment = w, .leaves = &.{.{ .off = 0, .size = w, .kind = .int }} }, true).parts[0].loc;
        x.stack = std.mem.alignForward(u32, s.stack, m.abi.stackAlign());
    }
    if (machine.isWasm(m.arch)) try m.sign(try m.quoted(x.fail.link), .{ .params = &.{} });
    m.protect = x;
}

/// The word at `off` from the thread pointer, in the first register.
fn thread(m: *Module, off: i32) Module.Error![]const u8 {
    return switch (m.arch) {
        .x86_64 => m.fmtText("\tmovq %fs:{d}, %rax\n", .{off}),
        .x86 => m.fmtText("\tmovl %gs:{d}, %eax\n", .{off}),
        .aarch64 => m.fmtText("\tmrs x0, tpidr_el0\n\t{s} x0, [x0, #{d}]\n", .{ if (off < 0) "ldur" else "ldr", off }),
        .riscv64 => m.fmtText("\tld a0, {d}(tp)\n", .{off}),
        .powerpc64, .powerpc64le => m.fmtText("\tld 3, {d}(13)\n", .{off}),
        .powerpc => m.fmtText("\tlwz 3, {d}(2)\n", .{off}),
        .s390x => m.fmtText("\tear %r2, %a0\n\tsllg %r2, %r2, 32\n\tear %r2, %a1\n\tlg %r2, {d}(%r2)\n", .{off}),
        .sparc64 => m.fmtText("\tldx [%g7+{d}], %o0\n", .{off}),
        .sparc => m.fmtText("\tld [%g7+{d}], %o0\n", .{off}),
        // `canary.place` names no other processor.
        else => error.Unsupported,
    };
}
