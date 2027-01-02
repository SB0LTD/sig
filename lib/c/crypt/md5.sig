//! The MD5 password hash of FreeBSD, `$1$salt$hash`.
//!
//! The design is from Poul-Henning Kamp, Copyright (c) 2003, all rights reserved. Two-clause BSD licence:
//! redistribution and use in source and binary forms, with or without modification, are permitted
//! provided that this notice and disclaimer are kept. THIS SOFTWARE IS PROVIDED "AS IS", WITHOUT ANY
//! EXPRESS OR IMPLIED WARRANTIES; THE AUTHOR IS NOT LIABLE FOR ANY DAMAGES ARISING FROM ITS USE.

const std = @import("std");
const Md5 = std.crypto.hash.Md5;

/// Not part of the original design: protects from a denial of service.
const max_key_len = 30000;
const max_salt_len = 8;
const prefix = "$1$";

const alphabet = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

/// Writes `chars.len` digits of base 64, the lowest first.
pub fn encode(chars: []u8, value: u24) void {
    var rest = value;
    for (chars) |*char| {
        char.* = alphabet[@as(u6, @truncate(rest))];
        rest >>= 6;
    }
}

fn hashPassword(password: [*:0]const u8, setting: [*:0]const u8, output: [*]u8) bool {
    const key_len = std.c.strnlen(@ptrCast(password), max_key_len + 1);
    if (key_len > max_key_len) return false;
    const key = password[0..key_len];

    for (prefix, 0..) |char, i| if (setting[i] != char) return false;
    const salt_start = setting + prefix.len;
    var salt_len: usize = 0;
    while (salt_len < max_salt_len and salt_start[salt_len] != 0 and salt_start[salt_len] != '$') salt_len += 1;
    const salt = salt_start[0..salt_len];

    var digest: [16]u8 = undefined;
    var hash: Md5 = .init(.{});
    hash.update(key);
    hash.update(salt);
    hash.update(key);
    hash.final(&digest);

    hash = .init(.{});
    hash.update(key);
    hash.update(setting[0 .. prefix.len + salt_len]);
    var left = key_len;
    while (left > digest.len) : (left -= digest.len) hash.update(&digest);
    hash.update(digest[0..left]);
    // The original wanted a byte of the digest here, but had cleared it before.
    digest[0] = 0;
    left = key_len;
    while (left != 0) : (left >>= 1) {
        hash.update(if ((left & 1) != 0) digest[0..1] else key[0..1]);
    }
    hash.final(&digest);

    for (0..1000) |i| {
        hash = .init(.{});
        hash.update(if (i % 2 != 0) key else &digest);
        if (i % 3 != 0) hash.update(salt);
        if (i % 7 != 0) hash.update(key);
        hash.update(if (i % 2 != 0) &digest else key);
        hash.final(&digest);
    }

    @memcpy(output[0 .. prefix.len + salt_len], setting[0 .. prefix.len + salt_len]);
    output[prefix.len + salt_len] = '$';
    const chars = output[prefix.len + salt_len + 1 ..][0..22];
    const order = [5][3]u8{ .{ 0, 6, 12 }, .{ 1, 7, 13 }, .{ 2, 8, 14 }, .{ 3, 9, 15 }, .{ 4, 10, 5 } };
    for (order, 0..) |from, i| {
        const value = (@as(u24, digest[from[0]]) << 16) | (@as(u24, digest[from[1]]) << 8) | digest[from[2]];
        encode(chars[4 * i ..][0..4], value);
    }
    encode(chars[20..22], digest[11]);
    output[prefix.len + salt_len + 1 + 22] = 0;
    return true;
}

/// Writes the hash to `output`, or returns false if the key or the setting is wrong. Tests itself on
/// the way, which also clears what the password left on the stack.
pub fn crypt(password: [*:0]const u8, setting: [*:0]const u8, output: [*]u8) bool {
    const ok = hashPassword(password, setting, output);

    const expected = "$1$abcd0123$9Qcg8DyviekV3tDGMZynJ1";
    var buf: [64]u8 = undefined;
    const tested = hashPassword("Xy01@#\x01\x02\x80\x7f\xff\r\n\x81\t !", "$1$abcd0123$", &buf);
    return ok and tested and std.mem.eql(u8, buf[0 .. expected.len + 1], expected[0 .. expected.len + 1]);
}

test crypt {
    if (!@import("builtin").link_libc) return error.SkipZigTest;
    var buf: [64]u8 = undefined;
    // This runs the hash of the self-test too.
    try std.testing.expect(crypt("password", "$1$salt", &buf));
    try std.testing.expectEqualStrings("$1$salt$", buf[0..8]);
    try std.testing.expect(!crypt("password", "$5$salt", &buf));
}
