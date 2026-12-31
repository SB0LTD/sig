//! What the C compiler says about itself where configure scripts, CMake and Meson ask: the words
//! are those of Clang, whose command line this is.

const std = @import("std");
const Allocator = std.mem.Allocator;
const aro = @import("aro");

/// The Clang whose options and extensions this compiler follows; C++ says the same in its macros.
pub const major = 23;
pub const minor = 1;
pub const patch = 0;
pub const number = std.fmt.comptimePrint("{d}.{d}.{d}", .{ major, minor, patch });

/// `--version`, and the first lines of `-v`. `triple` as Clang writes it.
pub fn text(arena: Allocator, target: *const std.Target, triple: []const u8, lib_dir: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "clang version {s} (Sig C compiler, Aro {s})\nTarget: {s}\nThread model: {s}\nInstalledDir: {s}\n", .{
        number, aro.version_str, triple, threads(target), if (lib_dir.len != 0) lib_dir else ".",
    });
}

fn threads(target: *const std.Target) []const u8 {
    return switch (target.cpu.arch) {
        .avr, .wasm32, .wasm64 => "single",
        else => "posix",
    };
}

test "the text has what CMake and Meson look for" {
    const t = std.testing;
    const s = try text(t.allocator, &@import("builtin").target, "x86_64-unknown-linux-musl", "/lib/sig");
    defer t.allocator.free(s);
    try t.expect(std.mem.startsWith(u8, s, "clang version 23."));
    try t.expect(std.mem.indexOf(u8, s, "\nTarget: x86_64-unknown-linux-musl\nThread model: ") != null);
}
