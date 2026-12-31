//! `-mcmodel`: how far from the code its variables and other functions may be. What a processor
//! or a file format cannot do is an error; the processors with only the optimizer say so themselves
//! (`missing` in their `opt.sig`).

const std = @import("std");

/// What cannot be done, for a sentence with "is not supported".
pub fn refusal(target: *const std.Target, model: std.lang.CodeModel, pic: bool) ?[]const u8 {
    const far_only_elf = "this code model, but in ELF files without position-independent code,";
    return switch (target.cpu.arch) {
        .x86_64 => switch (model) {
            // The top 2 GB are as near to each other as the lowest, and as short when sign-extended.
            .default, .small, .kernel => null,
            .medium, .large => if (target.ofmt == .elf and !pic and target.ptrBitWidth() == 64) null else far_only_elf,
            else => "this code model",
        },
        .aarch64, .aarch64be => switch (model) {
            .default, .small => null,
            .tiny => if (target.ofmt == .elf) null else "this code model, but in ELF files,",
            .large => if (target.ofmt == .elf and !pic) null else far_only_elf,
            else => "this code model",
        },
        // Every address has 32 bits, and the code has all of them.
        .x86, .x86c16 => switch (model) {
            .default, .small, .medium, .large, .kernel => null,
            else => "this code model",
        },
        .arm, .armeb, .thumb, .thumbeb, .wasm32, .wasm64, .bpfel, .bpfeb => switch (model) {
            .default, .small, .medium, .large => null,
            else => "this code model",
        },
        else => null,
    };
}

test "code models" {
    var target = @import("builtin").target;
    target.cpu.arch = .x86_64;
    target.ofmt = .elf;
    target.abi = .none;
    try std.testing.expect(refusal(&target, .kernel, true) == null);
    try std.testing.expect(refusal(&target, .large, true) != null);
    try std.testing.expect(refusal(&target, .tiny, false) != null);
    target.cpu.arch = .aarch64;
    try std.testing.expect(refusal(&target, .tiny, false) == null);
    try std.testing.expect(refusal(&target, .large, false) == null);
    try std.testing.expect(refusal(&target, .kernel, false) != null);
    target.ofmt = .macho;
    try std.testing.expect(refusal(&target, .large, false) != null);
}
