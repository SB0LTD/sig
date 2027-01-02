const std = @import("std");
const builtin = @import("builtin");
const symbol = @import("../c.sig").symbol;

const blowfish = @import("crypt/blowfish.sig");
const des = @import("crypt/des.sig");
const md5 = @import("crypt/md5.sig");
const sha2 = @import("crypt/sha2.sig");

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&crypt, "crypt");
        symbol(&crypt_r, "crypt_r");
        symbol(&setkey, "setkey");
        symbol(&encrypt, "encrypt");
    }
}

fn crypt(key: [*:0]const c_char, salt: [*:0]const c_char) callconv(.c) [*:0]c_char {
    const static = struct {
        // Large enough for every kind of hash here, but not a whole struct crypt_data.
        var buf: [128]u8 = undefined;
    };
    return crypt_r(key, salt, &static.buf);
}

/// C programs pass a struct crypt_data of 260 bytes. This keeps no state in it, and writes the hash
/// to its start.
fn crypt_r(key_chars: [*:0]const c_char, salt_chars: [*:0]const c_char, data: [*]u8) callconv(.c) [*:0]c_char {
    const key: [*:0]const u8 = @ptrCast(key_chars);
    const salt: [*:0]const u8 = @ptrCast(salt_chars);

    if (salt[0] == '$' and salt[1] != 0 and salt[2] != 0) {
        const ok = if (salt[1] == '1' and salt[2] == '$')
            md5.crypt(key, salt, data)
        else if (salt[1] == '2' and salt[3] == '$')
            blowfish.crypt(key, salt, data)
        else if (salt[1] == '5' and salt[2] == '$')
            sha2.Sha256.crypt(key, salt, data)
        else if (salt[1] == '6' and salt[2] == '$')
            sha2.Sha512.crypt(key, salt, data)
        else
            des.crypt(key, salt, data);
        return if (ok) @ptrCast(data) else failure("*");
    }
    if (des.crypt(key, salt, data)) return @ptrCast(data);
    // The result of a failure must never be equal to the setting.
    return failure(if (salt[0] == '*') "x" else "*");
}

fn failure(text: *const [1:0]u8) [*:0]c_char {
    return @ptrCast(@constCast(text));
}

var encrypt_keys: des.Keys = .{ .rounds = @splat(@splat(0)) };

/// Packs 64 characters, of which only the lowest bits count, into a number.
fn packBits(chars: *const [64]c_char) u64 {
    var result: u64 = 0;
    for (chars) |char| result = (result << 1) | @as(u1, @truncate(@as(u8, @bitCast(char))));
    return result;
}

fn setkey(key: *const [64]c_char) callconv(.c) void {
    var bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &bytes, packBits(key), .big);
    encrypt_keys = .init(bytes);
}

fn encrypt(block: *[64]c_char, decrypt: c_int) callconv(.c) void {
    const keys = if (decrypt != 0) encrypt_keys.reversed() else encrypt_keys;
    var result = des.encryptBlock(packBits(block), 1, 0, &keys);
    for (block) |*char| {
        char.* = @intCast(result >> 63);
        result <<= 1;
    }
}

test {
    _ = blowfish;
    _ = des;
    _ = md5;
    _ = sha2;
}

test "setkey and encrypt" {
    var key: [64]c_char = undefined;
    var block: [64]c_char = undefined;
    for (&key, &block, 0..) |*k, *b, i| {
        k.* = @intCast((@as(u64, 0x133457799bbcdff1) >> @intCast(63 - i)) & 1);
        b.* = @intCast((@as(u64, 0x0123456789abcdef) >> @intCast(63 - i)) & 1);
    }
    setkey(&key);
    encrypt(&block, 0);
    try std.testing.expectEqual(0x85e813540f0ab405, packBits(&block));
    encrypt(&block, 1);
    try std.testing.expectEqual(0x0123456789abcdef, packBits(&block));
}

test "crypt picks the kind of hash" {
    if (!builtin.link_libc) return error.SkipZigTest;
    var buf: [128]u8 = undefined;
    const cases = [_][2][*:0]const u8{
        .{ "$1$salt", "$1$salt$" },
        .{ "$5$salt", "$5$salt$" },
        .{ "$6$salt", "$6$salt$" },
        .{ "ab", "ab" },
        // Not a known kind, so this is a traditional salt.
        .{ "$9$x", "$9" },
        .{ "*", "x" },
    };
    for (cases) |case| {
        const hash: [*:0]const u8 = @ptrCast(crypt_r(@ptrCast("key"), @ptrCast(case[0]), &buf));
        try std.testing.expectStringStartsWith(std.mem.span(hash), std.mem.span(case[1]));
    }
}
