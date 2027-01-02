//! The password hashes `$5$` and `$6$` made from SHA-256 and SHA-512.
//! The design is from Ulrich Drepper, http://people.redhat.com/drepper/SHA-crypt.txt.

const std = @import("std");
const sha2 = std.crypto.hash.sha2;
const encode = @import("md5.sig").encode;

/// Not part of the original design, like the lower limit for the rounds: protects from a denial of
/// service, since the time is O(key_len^2 + key_len * rounds).
const max_key_len = 256;
const max_salt_len = 16;
const default_rounds = 5000;
const min_rounds = 1000;
const max_rounds = 9999999;
const rounds_prefix = "rounds=";

fn startsWith(str: [*:0]const u8, comptime start: []const u8) bool {
    for (start, 0..) |char, i| if (str[i] != char) return false;
    return true;
}

fn Hash(comptime Sha: type, comptime prefix: *const [3]u8, comptime order: []const [3]u8, comptime self_test: struct {
    setting: [:0]const u8,
    expected: [:0]const u8,
}) type {
    return struct {
        /// Adds the first `len` bytes of a digest that repeats for ever.
        fn updateRepeated(hash: *Sha, digest: *const [Sha.digest_length]u8, len: usize) void {
            var left = len;
            while (left > digest.len) : (left -= digest.len) hash.update(digest);
            hash.update(digest[0..left]);
        }

        fn hashPassword(password: [*:0]const u8, setting: [*:0]const u8, output: [*]u8) bool {
            const key_len = std.c.strnlen(@ptrCast(password), max_key_len + 1);
            if (key_len > max_key_len) return false;
            const key = password[0..key_len];

            if (!startsWith(setting, prefix)) return false;
            var salt_start = setting + prefix.len;

            var rounds: u32 = default_rounds;
            var rounds_buf: [32]u8 = undefined;
            var rounds_text: []const u8 = "";
            if (startsWith(salt_start, rounds_prefix)) {
                // The reference takes bad numbers as a part of the salt, or parses them like strtoul(),
                // which gives hashes that depend on the size of a long. Reject them instead: numbers
                // that are empty, do not end with a '$', or do not start with a digit.
                salt_start += rounds_prefix.len;
                if (!std.ascii.isDigit(salt_start[0])) return false;
                rounds = 0;
                while (std.ascii.isDigit(salt_start[0])) : (salt_start += 1) {
                    rounds = @min(rounds * 10 + (salt_start[0] - '0'), max_rounds + 1);
                }
                if (salt_start[0] != '$') return false;
                salt_start += 1;
                if (rounds > max_rounds) return false;
                rounds = @max(rounds, min_rounds);
                // Not a copy, for the number may have had zeros in front or may have been too low.
                rounds_text = std.fmt.bufPrint(&rounds_buf, rounds_prefix ++ "{d}$", .{rounds}) catch return false;
            }

            var salt_len: usize = 0;
            while (salt_len < max_salt_len) : (salt_len += 1) switch (salt_start[salt_len]) {
                0, '$' => break,
                // These would break the format of /etc/shadow.
                '\n', ':' => return false,
                else => {},
            };
            const salt = salt_start[0..salt_len];

            var digest: [Sha.digest_length]u8 = undefined;
            var hash: Sha = .init(.{});
            hash.update(key);
            hash.update(salt);
            hash.update(key);
            hash.final(&digest);

            hash = .init(.{});
            hash.update(key);
            hash.update(salt);
            updateRepeated(&hash, &digest, key_len);
            var bits = key_len;
            while (bits != 0) : (bits >>= 1) hash.update(if ((bits & 1) != 0) &digest else key);
            hash.final(&digest);

            var key_digest: [Sha.digest_length]u8 = undefined;
            hash = .init(.{});
            for (0..key_len) |_| hash.update(key);
            hash.final(&key_digest);

            var salt_digest: [Sha.digest_length]u8 = undefined;
            hash = .init(.{});
            for (0..16 + @as(usize, digest[0])) |_| hash.update(salt);
            hash.final(&salt_digest);

            for (0..rounds) |i| {
                hash = .init(.{});
                if (i % 2 != 0) updateRepeated(&hash, &key_digest, key_len) else hash.update(&digest);
                if (i % 3 != 0) hash.update(salt_digest[0..salt_len]);
                if (i % 7 != 0) updateRepeated(&hash, &key_digest, key_len);
                if (i % 2 != 0) hash.update(&digest) else updateRepeated(&hash, &key_digest, key_len);
                hash.final(&digest);
            }

            var used: usize = 0;
            for ([_][]const u8{ prefix, rounds_text, salt, "$" }) |part| {
                @memcpy(output[used..][0..part.len], part);
                used += part.len;
            }
            for (order) |from| {
                const value = (@as(u24, digest[from[0]]) << 16) | (@as(u24, digest[from[1]]) << 8) | digest[from[2]];
                encode(output[used..][0..4], value);
                used += 4;
            }
            const last = if (Sha.digest_length == 32)
                .{ 3, (@as(u24, digest[31]) << 8) | digest[30] }
            else
                .{ 2, @as(u24, digest[63]) };
            encode(output[used..][0..last[0]], last[1]);
            output[used + last[0]] = 0;
            return true;
        }

        /// Writes the hash to `output`, or returns false if the key or the setting is wrong. Tests itself
        /// on the way, which also clears what the password left on the stack.
        pub fn crypt(password: [*:0]const u8, setting: [*:0]const u8, output: [*]u8) bool {
            const ok = hashPassword(password, setting, output);

            const expected = self_test.expected;
            var buf: [128]u8 = undefined;
            const tested = hashPassword("Xy01@#\x01\x02\x80\x7f\xff\r\n\x81\t !", self_test.setting.ptr, &buf);
            return ok and tested and std.mem.eql(u8, buf[0 .. expected.len + 1], expected[0 .. expected.len + 1]);
        }
    };
}

pub const Sha256 = Hash(sha2.Sha256, "$5$", &.{
    .{ 0, 10, 20 },  .{ 21, 1, 11 }, .{ 12, 22, 2 }, .{ 3, 13, 23 }, .{ 24, 4, 14 },
    .{ 15, 25, 5 },  .{ 6, 16, 26 }, .{ 27, 7, 17 }, .{ 18, 28, 8 }, .{ 9, 19, 29 },
}, .{
    .setting = "$5$rounds=1234$abc0123456789$",
    .expected = "$5$rounds=1234$abc0123456789$3VfDjPt05VHFn47C/ojFZ6KRPYrOjj1lLbH.dkF3bZ6",
});

pub const Sha512 = Hash(sha2.Sha512, "$6$", &.{
    .{ 0, 21, 42 },  .{ 22, 43, 1 },  .{ 44, 2, 23 },  .{ 3, 24, 45 },  .{ 25, 46, 4 },
    .{ 47, 5, 26 },  .{ 6, 27, 48 },  .{ 28, 49, 7 },  .{ 50, 8, 29 },  .{ 9, 30, 51 },
    .{ 31, 52, 10 }, .{ 53, 11, 32 }, .{ 12, 33, 54 }, .{ 34, 55, 13 }, .{ 56, 14, 35 },
    .{ 15, 36, 57 }, .{ 37, 58, 16 }, .{ 59, 17, 38 }, .{ 18, 39, 60 }, .{ 40, 61, 19 },
    .{ 62, 20, 41 },
}, .{
    .setting = "$6$rounds=1234$abc0123456789$",
    .expected = "$6$rounds=1234$abc0123456789$BCpt8zLrc/RcyuXmCDOE1ALqMXB2MH6n1g891HhFj8.w7LxGv.FTkqq6Vxc/km3Y0jE0j24jY5PIv/oOu6reg1",
});

test "hashes from SHA-crypt.txt" {
    if (!@import("builtin").link_libc) return error.SkipZigTest;
    var buf: [128]u8 = undefined;
    const sha256 = "$5$saltstring$5B8vYYiY.CVt1RlTTf8KbXBH3hsxY/GNooZaBBGWEc5";
    try std.testing.expect(Sha256.crypt("Hello world!", "$5$saltstring", &buf));
    try std.testing.expectEqualStrings(sha256, buf[0..sha256.len]);
    const sha512 = "$6$saltstring$svn8UoSVapNtMuq1ukKS4tPQd8iKwSMHWjl/O817G3uBnIFNjnQJuesI68u4OTLiBFdcbYEdFCoEOfaS35inz1";
    try std.testing.expect(Sha512.crypt("Hello world!", "$6$saltstring", &buf));
    try std.testing.expectEqualStrings(sha512, buf[0..sha512.len]);

    try std.testing.expect(!Sha256.crypt("x", "$5$rounds=99999999$salt", &buf));
    try std.testing.expect(!Sha256.crypt("x", "$5$rounds=1000salt", &buf));
    try std.testing.expect(!Sha256.crypt("x", "$5$sa:lt", &buf));
}
