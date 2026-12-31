//! Functions that an interrupt calls: x86 and RISC-V.
//!
//! The function itself is one like all others, under another name. What the processor jumps to is
//! assembly in front of it: it keeps every register that a function may write, says where the
//! processor put its own part, and leaves with the instruction for the end of an interrupt.
const std = @import("std");
const aro = @import("aro");
const Module = @import("Module.sig");
const Error = Module.Error;

/// Before the function is written: the name the processor knows, or null for an ordinary function.
pub fn before(m: *Module, g: *Module.Global, ty: aro.Type.Func) Error!?[]const u8 {
    if (!g.interrupt or m.arch == .avr) return null;
    // Cortex-M: the processor keeps the registers, and returns by an address like any other.
    if (m.arch == .thumb and !m.arm.thread_register) return null;
    switch (m.arch) {
        .x86_64, .x86 => {
            if (!m.o.general_only) return m.fail(g.tok, "a function that an interrupt calls needs -mgeneral-regs-only", .{});
            if (ty.params.len != 1 and ty.params.len != 2) return m.fail(g.tok, "a function that an interrupt calls has a pointer as its parameter, and the number of the error behind it if there is one", .{});
            if (ty.params[0].qt.get(m.comp, .pointer) == null) return m.fail(g.tok, "the first parameter of a function that an interrupt calls is a pointer", .{});
        },
        .riscv32, .riscv64 => if (ty.params.len != 0) return m.fail(g.tok, "a function that an interrupt calls has no parameters", .{}),
        else => return m.fail(g.tok, "functions that an interrupt calls are not supported on this processor", .{}),
    }
    if (!ty.return_type.is(m.comp, .void)) return m.fail(g.tok, "a function that an interrupt calls gives nothing back", .{});
    if (m.format != .elf) return m.fail(g.tok, "functions that an interrupt calls are known on ELF targets only", .{});
    const name = g.link;
    g.link = try m.fmtText("{s}.body", .{name});
    return name;
}

/// Behind the function, which has its own name back.
pub fn after(m: *Module, g: *const Module.Global, ty: aro.Type.Func) Error!void {
    const name = try m.quoted(g.link);
    const body = try m.quoted(try m.fmtText("{s}.body", .{g.link}));
    try m.section(g.section orelse "", .text, m.o.function_sections, g.link);
    try m.alignTo(@max(g.alignment, 16));
    try m.linkage(g, name);
    try m.print("\t.type {s},{c}function\n{s}:\n", .{ name, m.sigil(), name });
    const number = ty.params.len == 2;
    switch (m.arch) {
        .x86_64 => {
            const kept = [_][]const u8{ "rax", "rcx", "rdx", "rsi", "rdi", "r8", "r9", "r10", "r11" };
            for (kept) |r| try m.print("\tpushq %{s}\n", .{r});
            // The processor began at a multiple of 16, with five words, or six with the number.
            if (number)
                try m.print("\tmovq 72(%rsp), %rsi\n\tleaq 80(%rsp), %rdi\n\tsubq $8, %rsp\n", .{})
            else
                try m.print("\tleaq 72(%rsp), %rdi\n", .{});
            try m.print("\tcld\n\tcall {s}\n", .{body});
            if (number) try m.print("\taddq $8, %rsp\n", .{});
            var i = kept.len;
            while (i > 0) {
                i -= 1;
                try m.print("\tpopq %{s}\n", .{kept[i]});
            }
            if (number) try m.print("\taddq $8, %rsp\n", .{});
            try m.print("\tiretq\n", .{});
        },
        .x86 => {
            try m.print("\tpushl %eax\n\tpushl %ecx\n\tpushl %edx\n\tpushl %ebp\n\tmovl %esp, %ebp\n\tandl $-16, %esp\n\tsubl $16, %esp\n", .{});
            if (number)
                try m.print("\tmovl 16(%ebp), %eax\n\tmovl %eax, 4(%esp)\n\tleal 20(%ebp), %eax\n", .{})
            else
                try m.print("\tleal 16(%ebp), %eax\n", .{});
            try m.print("\tmovl %eax, (%esp)\n\tcld\n\tcall {s}\n\tmovl %ebp, %esp\n\tpopl %ebp\n\tpopl %edx\n\tpopl %ecx\n\tpopl %eax\n", .{body});
            if (number) try m.print("\taddl $4, %esp\n", .{});
            try m.print("\tiret\n", .{});
        },
        .riscv32, .riscv64 => {
            const w: u32 = if (m.arch == .riscv64) 8 else 4;
            const f: u32 = if (m.o.general_only) 0 else if (m.riscv.d) 8 else if (m.riscv.f) 4 else 0;
            // ra, t0 to t6 and a0 to a7; ft0 to ft11 and fa0 to fa7, and what tells how they round.
            const general = [_][]const u8{ "ra", "t0", "t1", "t2", "t3", "t4", "t5", "t6", "a0", "a1", "a2", "a3", "a4", "a5", "a6", "a7" };
            const size = std.mem.alignForward(u32, 16 * w + 20 * f + if (f != 0) @as(u32, 8) else 0, 16);
            try m.print("\taddi sp, sp, -{d}\n", .{size});
            for ([_]bool{ true, false }) |store| {
                // Its end needs the general registers once more, so they are the last ones back.
                if (store) for (general, 0..) |r, i| try m.print("\ts{c} {s}, {d}(sp)\n", .{ width(w), r, i * w });
                if (f != 0) {
                    const end = 16 * w + 20 * f;
                    if (store) try m.print("\tfrcsr t0\n\tsw t0, {d}(sp)\n", .{end});
                    for (0..20) |i| {
                        const n = if (i < 12) i else i - 12;
                        try m.print("\tf{c}{c} f{c}{d}, {d}(sp)\n", .{ @as(u8, if (store) 's' else 'l'), width(f), @as(u8, if (i < 12) 't' else 'a'), n, 16 * w + i * f });
                    }
                    if (!store) try m.print("\tlw t0, {d}(sp)\n\tfscsr t0\n", .{end});
                }
                if (store) try m.print("\tcall {s}\n", .{body}) else for (general, 0..) |r, i| try m.print("\tl{c} {s}, {d}(sp)\n", .{ width(w), r, i * w });
            }
            try m.print("\taddi sp, sp, {d}\n\t{s}\n", .{ size, if (g.supervisor) "sret" else "mret" });
        },
        else => unreachable, // `before` refused it
    }
    try m.print("\t.size {s}, .-{s}\n", .{ name, name });
}
fn width(n: u32) u8 {
    return if (n == 8) 'd' else 'w';
}
