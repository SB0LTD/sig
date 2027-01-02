//! DES, and the two password hashes made from it: the traditional crypt() and the extended one of BSDi.
//!
//! The structure follows FreeSec as musl has it: Copyright (c) 1994 David Burren,
//! Copyright (c) 2000,2002,2010,2012 Solar Designer. All rights reserved. Three-clause BSD licence:
//! redistribution and use in source and binary forms, with or without modification, are permitted
//! provided that this notice and disclaimer are kept and that the names of the contributors are not
//! used to endorse derived products without permission. THIS SOFTWARE IS PROVIDED "AS IS", WITHOUT ANY
//! EXPRESS OR IMPLIED WARRANTIES; THE AUTHORS ARE NOT LIABLE FOR ANY DAMAGES ARISING FROM ITS USE.
//!
//! The tables are worked out at compile time from those of FIPS 46-3.

const std = @import("std");

/// The initial permutation. As in all the tables of the standard, bit 1 is the most significant one.
const initial_permutation = [64]u8{
    58, 50, 42, 34, 26, 18, 10, 2, 60, 52, 44, 36, 28, 20, 12, 4,
    62, 54, 46, 38, 30, 22, 14, 6, 64, 56, 48, 40, 32, 24, 16, 8,
    57, 49, 41, 33, 25, 17, 9, 1, 59, 51, 43, 35, 27, 19, 11, 3,
    61, 53, 45, 37, 29, 21, 13, 5, 63, 55, 47, 39, 31, 23, 15, 7,
};

/// Which 56 bits of the key count, and their order.
const key_permutation = [56]u8{
    57, 49, 41, 33, 25, 17, 9, 1, 58, 50, 42, 34, 26, 18,
    10, 2, 59, 51, 43, 35, 27, 19, 11, 3, 60, 52, 44, 36,
    63, 55, 47, 39, 31, 23, 15, 7, 62, 54, 46, 38, 30, 22,
    14, 6, 61, 53, 45, 37, 29, 21, 13, 5, 28, 20, 12, 4,
};

/// Which 48 of these bits make a round key.
const round_key_permutation = [48]u8{
    14, 17, 11, 24, 1, 5, 3, 28, 15, 6, 21, 10,
    23, 19, 12, 4, 26, 8, 16, 7, 27, 20, 13, 2,
    41, 52, 31, 37, 47, 55, 30, 40, 51, 45, 33, 48,
    44, 49, 39, 56, 34, 53, 46, 42, 50, 36, 29, 32,
};

/// The permutation after the S-boxes.
const round_permutation = [32]u8{
    16, 7, 20, 21, 29, 12, 28, 17, 1, 15, 23, 26, 5, 18, 31, 10,
    2, 8, 24, 14, 32, 27, 3, 9, 19, 13, 30, 6, 22, 11, 4, 25,
};

/// Rows of 16: the first and the last of the six input bits choose the row.
const s_boxes = [8][64]u8{
    .{
        14, 4, 13, 1, 2, 15, 11, 8, 3, 10, 6, 12, 5, 9, 0, 7,
        0, 15, 7, 4, 14, 2, 13, 1, 10, 6, 12, 11, 9, 5, 3, 8,
        4, 1, 14, 8, 13, 6, 2, 11, 15, 12, 9, 7, 3, 10, 5, 0,
        15, 12, 8, 2, 4, 9, 1, 7, 5, 11, 3, 14, 10, 0, 6, 13,
    },
    .{
        15, 1, 8, 14, 6, 11, 3, 4, 9, 7, 2, 13, 12, 0, 5, 10,
        3, 13, 4, 7, 15, 2, 8, 14, 12, 0, 1, 10, 6, 9, 11, 5,
        0, 14, 7, 11, 10, 4, 13, 1, 5, 8, 12, 6, 9, 3, 2, 15,
        13, 8, 10, 1, 3, 15, 4, 2, 11, 6, 7, 12, 0, 5, 14, 9,
    },
    .{
        10, 0, 9, 14, 6, 3, 15, 5, 1, 13, 12, 7, 11, 4, 2, 8,
        13, 7, 0, 9, 3, 4, 6, 10, 2, 8, 5, 14, 12, 11, 15, 1,
        13, 6, 4, 9, 8, 15, 3, 0, 11, 1, 2, 12, 5, 10, 14, 7,
        1, 10, 13, 0, 6, 9, 8, 7, 4, 15, 14, 3, 11, 5, 2, 12,
    },
    .{
        7, 13, 14, 3, 0, 6, 9, 10, 1, 2, 8, 5, 11, 12, 4, 15,
        13, 8, 11, 5, 6, 15, 0, 3, 4, 7, 2, 12, 1, 10, 14, 9,
        10, 6, 9, 0, 12, 11, 7, 13, 15, 1, 3, 14, 5, 2, 8, 4,
        3, 15, 0, 6, 10, 1, 13, 8, 9, 4, 5, 11, 12, 7, 2, 14,
    },
    .{
        2, 12, 4, 1, 7, 10, 11, 6, 8, 5, 3, 15, 13, 0, 14, 9,
        14, 11, 2, 12, 4, 7, 13, 1, 5, 0, 15, 10, 3, 9, 8, 6,
        4, 2, 1, 11, 10, 13, 7, 8, 15, 9, 12, 5, 6, 3, 0, 14,
        11, 8, 12, 7, 1, 14, 2, 13, 6, 15, 0, 9, 10, 4, 5, 3,
    },
    .{
        12, 1, 10, 15, 9, 2, 6, 8, 0, 13, 3, 4, 14, 7, 5, 11,
        10, 15, 4, 2, 7, 12, 9, 5, 6, 1, 13, 14, 0, 11, 3, 8,
        9, 14, 15, 5, 2, 8, 12, 3, 7, 0, 4, 10, 1, 13, 11, 6,
        4, 3, 2, 12, 9, 5, 15, 10, 11, 14, 1, 7, 6, 0, 8, 13,
    },
    .{
        4, 11, 2, 14, 15, 0, 8, 13, 3, 12, 9, 7, 5, 10, 6, 1,
        13, 0, 11, 7, 4, 9, 1, 10, 14, 3, 5, 12, 2, 15, 8, 6,
        1, 4, 11, 13, 12, 3, 7, 14, 10, 15, 6, 8, 0, 5, 9, 2,
        6, 11, 13, 8, 1, 4, 10, 7, 9, 5, 0, 15, 14, 2, 3, 12,
    },
    .{
        13, 2, 8, 4, 6, 15, 11, 1, 10, 9, 3, 14, 5, 0, 12, 7,
        1, 15, 13, 8, 10, 3, 7, 4, 12, 5, 6, 11, 0, 14, 9, 2,
        7, 11, 4, 1, 9, 12, 14, 2, 0, 6, 10, 13, 15, 3, 5, 8,
        2, 1, 14, 7, 4, 10, 8, 13, 15, 12, 9, 0, 3, 5, 6, 11,
    },
};

const key_shifts = [16]u5{ 1, 1, 2, 2, 2, 2, 2, 2, 1, 2, 2, 2, 2, 2, 2, 1 };

const final_permutation = blk: {
    @setEvalBranchQuota(10_000);
    var inverse: [64]u8 = undefined;
    for (initial_permutation, 1..) |bit, i| inverse[bit - 1] = i;
    break :blk inverse;
};

/// A permutation of the bits of a number as a table for each of its nibbles.
fn Permutation(comptime input_bits: comptime_int, comptime sources: []const u8) type {
    return struct {
        const table = blk: {
            @setEvalBranchQuota(100_000);
            var result: [input_bits / 4][16]u64 = @splat(@splat(0));
            for (sources, 0..) |source, i| {
                const nibble = (source - 1) / 4;
                const mask = 8 >> ((source - 1) % 4);
                for (&result[nibble], 0..) |*entry, value| {
                    if ((value & mask) != 0) entry.* |= 1 << (sources.len - 1 - i);
                }
            }
            break :blk result;
        };

        fn apply(value: u64) u64 {
            var result: u64 = 0;
            for (&table, 0..) |*entries, i| {
                result |= entries[@as(u4, @truncate(value >> @intCast(input_bits - 4 - 4 * i)))];
            }
            return result;
        }
    };
}

const Initial = Permutation(64, &initial_permutation);
const Final = Permutation(64, &final_permutation);
const KeyBits = Permutation(64, &key_permutation);
const RoundKeyBits = Permutation(56, &round_key_permutation);

/// The S-boxes with their output bits already in the places that `round_permutation` gives them.
const placed_boxes = blk: {
    @setEvalBranchQuota(200_000);
    var result: [8][64]u32 = @splat(@splat(0));
    for (&result, s_boxes, 0..) |*placed, box, number| {
        for (placed, 0..) |*entry, input| {
            const row = ((input >> 4) & 2) | (input & 1);
            const column = (input >> 1) & 15;
            const output = box[row * 16 + column];
            for (round_permutation, 0..) |source, i| {
                if ((source - 1) / 4 == number and (output & (8 >> ((source - 1) % 4))) != 0) {
                    entry.* |= 1 << (31 - i);
                }
            }
        }
    }
    break :blk result;
};

pub const Keys = struct {
    /// The two halves of the key of each round, 24 bits each.
    rounds: [16][2]u32,

    pub fn init(key: [8]u8) Keys {
        const bits = KeyBits.apply(std.mem.readInt(u64, &key, .big));
        var left: u28 = @truncate(bits >> 28);
        var right: u28 = @truncate(bits);
        var keys: Keys = undefined;
        for (&keys.rounds, key_shifts) |*round, shift| {
            left = (left << shift) | (left >> (28 - shift));
            right = (right << shift) | (right >> (28 - shift));
            const chosen = RoundKeyBits.apply((@as(u64, left) << 28) | right);
            round.* = .{ @intCast(chosen >> 24), @intCast(chosen & 0xffffff) };
        }
        return keys;
    }

    /// The keys for decryption.
    pub fn reversed(keys: Keys) Keys {
        var result = keys;
        std.mem.reverse([2]u32, &result.rounds);
        return result;
    }
};

/// Encrypts a block `count` times. `salt` swaps bits of the expanded half block, 0 is plain DES.
pub fn encryptBlock(block: u64, count: u32, salt: u32, keys: *const Keys) u64 {
    const permuted = Initial.apply(block);
    var l: u32 = @intCast(permuted >> 32);
    var r: u32 = @truncate(permuted);
    for (0..count) |_| {
        for (&keys.rounds) |*key| {
            // Expand the right half to 48 bits (the E-box).
            var high = ((r & 0x00000001) << 23) |
                ((r & 0xf8000000) >> 9) |
                ((r & 0x1f800000) >> 11) |
                ((r & 0x01f80000) >> 13) |
                ((r & 0x001f8000) >> 15);
            var low = ((r & 0x0001f800) << 7) |
                ((r & 0x00001f80) << 5) |
                ((r & 0x000001f8) << 3) |
                ((r & 0x0000001f) << 1) |
                (r >> 31);
            const swapped = (high ^ low) & salt;
            high ^= swapped ^ key[0];
            low ^= swapped ^ key[1];

            const f = placed_boxes[0][high >> 18] |
                placed_boxes[1][(high >> 12) & 0x3f] |
                placed_boxes[2][(high >> 6) & 0x3f] |
                placed_boxes[3][high & 0x3f] |
                placed_boxes[4][low >> 18] |
                placed_boxes[5][(low >> 12) & 0x3f] |
                placed_boxes[6][(low >> 6) & 0x3f] |
                placed_boxes[7][low & 0x3f];
            const old = l;
            l = r;
            r = old ^ f;
        }
        std.mem.swap(u32, &l, &r);
    }
    return Final.apply((@as(u64, l) << 32) | r);
}

const alphabet = "./0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";

/// The value of a character of `alphabet`. Others get a value too, the one UFC-crypt gives them.
fn valueOf(char: u8) u6 {
    return @truncate(switch (char) {
        'a'...0x7f => char - ('a' - 38),
        'A'...'`' => char - ('A' - 12),
        else => char -% '.',
    });
}

/// Four characters as a number, or null if one of them is not in the alphabet.
fn decode(chars: *const [4]u8) ?u24 {
    var result: u24 = 0;
    for (chars, 0..) |char, i| {
        const value = valueOf(char);
        if (alphabet[value] != char) return null;
        result |= @as(u24, value) << @intCast(6 * i);
    }
    return result;
}

/// Takes up to eight characters of the key. The parity bit of DES is the lowest, so they move up by one.
fn nextKeyBlock(key: *[*:0]const u8) [8]u8 {
    var block: [8]u8 = @splat(0);
    for (&block) |*byte| {
        if (key.*[0] == 0) break;
        byte.* = key.*[0] << 1;
        key.* += 1;
    }
    return block;
}

fn hashPassword(password: [*:0]const u8, setting: [*:0]const u8, output: [*]u8) bool {
    var rest = password;
    var block = nextKeyBlock(&rest);
    var keys: Keys = .init(block);
    var count: u32 = 25;
    var salt: u24 = undefined;
    var prefix: usize = 2;

    if (setting[0] == '_') {
        // Extended: an underscore, 4 characters for the count, 4 for the salt, and a key of any length.
        prefix = 9;
        count = decode(setting[1..5]) orelse return false;
        if (count == 0) return false;
        salt = decode(setting[5..9]) orelse return false;
        while (rest[0] != 0) {
            // Encrypt the key with itself, then mix in the next characters.
            const encrypted = encryptBlock(std.mem.readInt(u64, &block, .big), 1, 0, &keys);
            std.mem.writeInt(u64, &block, encrypted, .big);
            for (&block, nextKeyBlock(&rest)) |*byte, more| byte.* ^= more;
            keys = .init(block);
        }
    } else {
        // Traditional: two characters of salt and 8 of the key. Characters outside the alphabet are
        // fine as salt, unless they would break the format of the passwd file.
        for (0..2) |i| switch (setting[i]) {
            0, '\n', ':' => return false,
            else => {},
        };
        salt = (@as(u24, valueOf(setting[1])) << 6) | valueOf(setting[0]);
    }

    const hash = encryptBlock(0, count, @bitReverse(salt), &keys);
    @memcpy(output[0..prefix], setting[0..prefix]);
    for (output[prefix..][0..11], 0..) |*char, i| {
        // 66 bits, the last two are zeros.
        const six = if (i < 10) hash >> @intCast(58 - 6 * i) else hash << 2;
        char.* = alphabet[@as(u6, @truncate(six))];
    }
    output[prefix + 11] = 0;
    return true;
}

/// Writes the hash to `output`, or returns false if the setting is wrong. Tests itself on the way, which
/// also clears what the password left on the stack.
pub fn crypt(password: [*:0]const u8, setting: [*:0]const u8, output: [*]u8) bool {
    const ok = hashPassword(password, setting, output);

    const extended = setting[0] == '_';
    const expected: [:0]const u8 = if (extended) "_0.../9ZzX7iSJNd21sU" else "\x80x22/wK52ZKGA";
    const key = "\x80\xff\x80\x01 \x7f\x81\x80\x80\x0d\x0a\xff\x7f \x81 test";
    var buf: [21]u8 = undefined;
    const test_setting: [*:0]const u8 = if (extended) "_0.../9Zz" else "\x80x";
    const tested = hashPassword(key, test_setting, &buf);
    return ok and tested and std.mem.eql(u8, buf[0 .. expected.len + 1], expected[0 .. expected.len + 1]);
}

test "a block of DES" {
    // The example that everybody works through by hand.
    const keys: Keys = .init(.{ 0x13, 0x34, 0x57, 0x79, 0x9b, 0xbc, 0xdf, 0xf1 });
    const encrypted = encryptBlock(0x0123456789abcdef, 1, 0, &keys);
    try std.testing.expectEqual(0x85e813540f0ab405, encrypted);
    try std.testing.expectEqual(0x0123456789abcdef, encryptBlock(encrypted, 1, 0, &keys.reversed()));
}

test "password hashes" {
    var buf: [21]u8 = undefined;
    // This runs the two hashes of the self-test too.
    try std.testing.expect(crypt("test", "ab", &buf));
    try std.testing.expect(crypt("test", "_0.../9Zz", &buf));
    try std.testing.expect(!crypt("test", "a:", &buf));
    try std.testing.expect(!crypt("test", "_....salt", &buf));
}
