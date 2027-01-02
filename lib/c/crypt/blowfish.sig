//! bcrypt: the password hashes `$2a$`, `$2b$`, `$2x$` and `$2y$`.
//!
//! This follows crypt_blowfish by Solar Designer <solar at openwall.com>, 1998-2014, who placed it in
//! the public domain; see http://www.openwall.com/crypt/. The algorithm is from Niels Provos and David
//! Mazieres, http://www.usenix.org/events/usenix99/provos.html.

const std = @import("std");

const alphabet = "./ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789".*;
const encoder: std.base64.Base64Encoder = .init(alphabet, null);

/// Blowfish before it has a key: the digits of pi.
const initial: std.crypto.pwhash.bcrypt.State = .{};

const State = struct {
    p: [18]u32,
    s: [4][256]u32,

    fn encipher(state: *const State, left: u32, right: u32) [2]u32 {
        var l = left ^ state.p[0];
        var r = right;
        var i: usize = 1;
        while (i < 17) : (i += 2) {
            r ^= state.round(l) ^ state.p[i];
            l ^= state.round(r) ^ state.p[i + 1];
        }
        return .{ r ^ state.p[17], l };
    }

    inline fn round(state: *const State, x: u32) u32 {
        const a = state.s[0][x >> 24] +% state.s[1][(x >> 16) & 0xff];
        return (a ^ state.s[2][(x >> 8) & 0xff]) +% state.s[3][x & 0xff];
    }

    /// Replaces all the state with a chain of encryptions, which takes in the salt on its way.
    fn expand(state: *State, salt: [4]u32) void {
        var chain = [2]u32{ 0, 0 };
        var odd = false;
        for ([_][]u32{ &state.p, &state.s[0], &state.s[1], &state.s[2], &state.s[3] }) |words| {
            var i: usize = 0;
            while (i < words.len) : (i += 2) {
                const half: usize = if (odd) 2 else 0;
                chain = state.encipher(chain[0] ^ salt[half], chain[1] ^ salt[half + 1]);
                words[i..][0..2].* = chain;
                odd = !odd;
            }
        }
    }
};

/// How a prefix treats characters above 127.
const Variant = struct {
    /// `$2x$`: repeat the sign extension bug of old versions.
    bug: bool,
    /// `$2a$`: make a hash that differs from those of the bug, see `expandKey`.
    safety: bool,

    fn of(letter: u8) ?Variant {
        return switch (letter) {
            'a' => .{ .bug = false, .safety = true },
            'b', 'y' => .{ .bug = false, .safety = false },
            'x' => .{ .bug = true, .safety = false },
            else => null,
        };
    }
};

const Keys = struct {
    /// For the main loop.
    expanded: [18]u32,
    /// The subkeys to start from.
    first: [18]u32,
};

/// Repeats the password, with its zero at the end, to 72 bytes.
///
/// Old versions extended the sign of the characters. For certain inputs to the buggy algorithm there
/// are easily found inputs to the correct one with the same hash. `$2a$` therefore deviates from the
/// correct algorithm just enough to avoid such collisions. That affects only some of the passwords with
/// the character 0xff, which UTF-8 never has.
///
/// To leak little of the password through the time this takes, it works with bit operations of a fixed
/// cost instead of branches and table lookups, apart from a branch on the length.
fn expandKey(password: [*:0]const u8, variant: Variant) Keys {
    var keys: Keys = undefined;
    var rest = password;
    var sign: u32 = 0;
    var diff: u32 = 0;
    for (&keys.expanded, &keys.first, initial.subkeys) |*expanded, *first, pi| {
        // The correct word and the buggy one.
        var words = [2]u32{ 0, 0 };
        for (0..4) |i| {
            words[0] = (words[0] << 8) | rest[0];
            words[1] = (words[1] << 8) | @as(u32, @bitCast(@as(i32, @as(i8, @bitCast(rest[0])))));
            // The sign extension of the first character has nothing to overwrite yet, and is shifted out.
            if (i != 0) sign |= words[1] & 0x80;
            if (rest[0] == 0) rest = password else rest += 1;
        }
        diff |= words[0] ^ words[1];
        expanded.* = words[@intFromBool(variant.bug)];
        first.* = pi ^ expanded.*;
    }

    // `diff` is zero if both algorithms gave the same result. If there was a sign extension that is not
    // harmless all the same, this is a collision: flip bit 16 of the first subkey. It must not change in
    // the key of the main loop too, for some password to the buggy algorithm could give that state.
    diff |= diff >> 16;
    diff &= 0xffff;
    diff += 0xffff; // Bit 16 is set if there was a difference.
    sign <<= 9; // The flag moves to bit 16.
    sign &= ~diff & (@as(u32, @intFromBool(variant.safety)) << 16);
    keys.first[0] ^= sign;
    return keys;
}

/// The 16 bytes of the salt, which are 22 characters, as words.
fn decodeSalt(chars: [*:0]const u8) ?[4]u32 {
    var bytes: [16]u8 = undefined;
    var pending: u32 = 0;
    var pending_bits: u5 = 0;
    var used: usize = 0;
    for (0..22) |i| {
        const value = std.mem.findScalar(u8, &alphabet, chars[i]) orelse return null;
        pending = (pending << 6) | @as(u32, @intCast(value));
        pending_bits += 6;
        if (pending_bits >= 8) {
            pending_bits -= 8;
            bytes[used] = @truncate(pending >> pending_bits);
            used += 1;
        }
    }
    var words: [4]u32 = undefined;
    for (&words, 0..) |*word, i| word.* = std.mem.readInt(u32, bytes[4 * i ..][0..4], .big);
    return words;
}

/// The length of the setting: `$2b$10$` and the salt.
const setting_len = 7 + 22;
const hash_len = 31;

fn hashPassword(password: [*:0]const u8, setting: [*:0]const u8, output: [*]u8, min_count: u32) bool {
    if (setting[0] != '$' or setting[1] != '2') return false;
    const variant = Variant.of(setting[2]) orelse return false;
    if (setting[3] != '$' or
        setting[4] < '0' or setting[4] > '1' or
        setting[5] < '0' or setting[5] > '9' or
        setting[6] != '$') return false;
    const count = @as(u32, 1) << @intCast((setting[4] - '0') * 10 + (setting[5] - '0'));
    if (count < min_count) return false;
    const salt = decodeSalt(setting + 7) orelse return false;

    const keys = expandKey(password, variant);
    var state: State = .{ .p = keys.first, .s = initial.sboxes };
    state.expand(salt);
    for (0..count) |_| {
        for (&state.p, keys.expanded) |*word, key| word.* ^= key;
        state.expand(@splat(0));
        for (&state.p, 0..) |*word, i| word.* ^= salt[i % 4];
        state.expand(@splat(0));
    }

    var bytes: [24]u8 = undefined;
    const magic = "OrpheanBeholderScryDoubt";
    var i: usize = 0;
    while (i < bytes.len) : (i += 8) {
        var block = [2]u32{
            std.mem.readInt(u32, magic[i..][0..4], .big),
            std.mem.readInt(u32, magic[i + 4 ..][0..4], .big),
        };
        for (0..64) |_| block = state.encipher(block[0], block[1]);
        std.mem.writeInt(u32, bytes[i..][0..4], block[0], .big);
        std.mem.writeInt(u32, bytes[i + 4 ..][0..4], block[1], .big);
    }

    @memcpy(output[0 .. setting_len - 1], setting[0 .. setting_len - 1]);
    // Only the upper two bits of the last character belong to the salt.
    const last = std.mem.findScalar(u8, &alphabet, setting[setting_len - 1]).?;
    output[setting_len - 1] = alphabet[last & 0x30];
    // The original leaves out the last byte, so this has to do it too.
    _ = encoder.encode(output[setting_len..][0..hash_len], bytes[0..23]);
    output[setting_len + hash_len] = 0;
    return true;
}

/// Writes the hash to `output`, or returns false if the setting is wrong.
///
/// Please keep the self-test. A wrong hash, be it from a fault of a compiler, would be painful to
/// recover from, and the test also clears what the password left on the stack. It costs around 0.6% at
/// the setting `$2a$08`.
pub fn crypt(password: [*:0]const u8, setting: [*:0]const u8, output: [*]u8) bool {
    const ok = hashPassword(password, setting, output, 16);

    var test_setting = "$2a$00$abcdefghijklmnopqrstuu".*;
    var test_hash = "i1D709vfamulimlGcq0qq3UvuUasvEa";
    if (ok) {
        test_setting[2] = setting[2];
        if (setting[2] == 'x') test_hash = "VUrPmXD6q/nVSSp7pNDhCR9071IfIRe";
    }
    // The two bytes at the end must stay as they are.
    var buf: [setting_len + hash_len + 3]u8 = @splat(0x55);
    const expected = test_setting ++ test_hash.* ++ "\x00\x55\x55".*;
    const tested = hashPassword("8b \xd0\xc1\xd2\xcf\xcc\xd8", &test_setting, &buf, 1) and
        std.mem.eql(u8, &buf, &expected);

    const key = "\xff\xa3" ++ "34" ++ "\xff\xff\xff\xa3" ++ "345";
    const a = expandKey(key, .{ .bug = false, .safety = true });
    const y = expandKey(key, .{ .bug = false, .safety = false });
    return ok and tested and
        // The safety measure has to change just this bit.
        a.first[0] ^ 0x10000 == 0xdb9c59bc and
        a.first[0] ^ 0x10000 == y.first[0] and
        std.mem.eql(u32, a.first[1..], y.first[1..]) and
        std.mem.eql(u32, &a.expanded, &y.expanded) and
        y.expanded[17] == 0x33343500;
}

test "known hashes" {
    // From the tests of crypt_blowfish.
    const cases = [_][2][:0]const u8{
        .{ "U*U", "$2a$05$CCCCCCCCCCCCCCCCCCCCC.E5YPO9kmyuRGyh0XouQYb4YMJKvyOeW" },
        .{ "U*U*", "$2a$05$CCCCCCCCCCCCCCCCCCCCC.VGOzA784oUp/Z0DY336zx7pLYAy0lwK" },
        .{ "", "$2a$05$CCCCCCCCCCCCCCCCCCCCC.7uG0VCzI2bS7j6ymqJi9CdcdxiRTWNy" },
        .{ "\xa3", "$2y$05$/OK.fbVrR/bpIqNJ5ianF.Sa7shbm4.OzKpvFnX1pQLmQW96oUlCq" },
        .{ "\xa3", "$2x$05$/OK.fbVrR/bpIqNJ5ianF.CE5elHaaO4EbggVDjb8P19RukzXSM3e" },
    };
    var buf: [setting_len + hash_len + 1]u8 = undefined;
    for (cases) |case| {
        try std.testing.expect(crypt(case[0].ptr, case[1].ptr, &buf));
        try std.testing.expectEqualStrings(case[1], buf[0 .. setting_len + hash_len]);
    }
    try std.testing.expect(!crypt("x", "$2a$03$CCCCCCCCCCCCCCCCCCCCC.", &buf));
    try std.testing.expect(!crypt("x", "$2c$05$CCCCCCCCCCCCCCCCCCCCC.", &buf));
}
