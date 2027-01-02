const std = @import("std");
const builtin = @import("builtin");
const tre = @import("regex/tre.sig");
const symbol = @import("../c.sig").symbol;

comptime {
    _ = @import("regex/fnmatch.sig");
    _ = @import("regex/glob.sig");
    _ = @import("regex/regcomp.sig");
    _ = @import("regex/regexec.sig");

    if (builtin.target.isMuslLibC()) {
        symbol(&regerror, "regerror");
    }
}

extern "c" fn __lctrans_cur([*:0]const u8) [*:0]const u8;

fn errorMessage(code: c_int) [*:0]const u8 {
    const result = std.enums.fromInt(tre.Result, code) orelse return "Unknown error";
    return switch (result) {
        .ok => "No error",
        .no_match => "No match",
        .bad_pattern => "Invalid regexp",
        .collating_element => "Unknown collating element",
        .character_class => "Unknown character class name",
        .escape => "Trailing backslash",
        .back_reference => "Invalid back reference",
        .bracket => "Missing ']'",
        .parenthesis => "Missing ')'",
        .brace => "Missing '}'",
        .bad_brace => "Invalid contents of {}",
        .range => "Invalid character range",
        .no_space => "Out of memory",
        .bad_repetition => "Repetition not preceded by valid expression",
    };
}

/// Returns the size that the message needs, with its zero.
fn regerror(code: c_int, noalias preg: ?*const tre.Regex, noalias buf: ?[*]u8, size: usize) callconv(.c) usize {
    _ = preg;
    const message = std.mem.span(__lctrans_cur(errorMessage(code)));
    if (size != 0) {
        const len = @min(message.len, size - 1);
        @memcpy(buf.?[0..len], message[0..len]);
        buf.?[len] = 0;
    }
    return message.len + 1;
}
