//! The note that tells the linker that the branches of this object are protected (see branches.sig).

const machine = @import("machine.sig");
const Module = @import("Module.sig");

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
