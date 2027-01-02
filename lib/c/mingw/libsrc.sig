//! What is left of mingw-w64's import library helpers: the safe string functions of `strsafe.h`, and
//! the variables of the flat GDI+ interface.
//!
//! The functions of mingw-w64 that this replaces are in the public domain.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;
const VaList = std.lang.VaList;

comptime {
    if (builtin.target.isMinGW()) {
        Strings(u8).symbols("A");
        Strings(u16).symbols("W");

        symbol(&font_monospace, "_GdipFontFamilyCachedGenericMonospace");
        symbol(&font_sans_serif, "_GdipFontFamilyCachedGenericSansSerif");
        symbol(&font_serif, "_GdipFontFamilyCachedGenericSerif");
        symbol(&format_default, "_GdipStringFormatCachedGenericDefault");
        symbol(&format_typographic, "_GdipStringFormatCachedGenericTypographic");
    }
}

// Objects that GDI+'s C++ headers make once and keep.
var font_monospace: ?*anyopaque = null;
var font_sans_serif: ?*anyopaque = null;
var font_serif: ?*anyopaque = null;
var format_default: ?*anyopaque = null;
var format_typographic: ?*anyopaque = null;

const HRESULT = i32;
const S_OK: HRESULT = 0;
const INSUFFICIENT_BUFFER: HRESULT = @bitCast(@as(u32, 0x8007007a));
const INVALID_PARAMETER: HRESULT = @bitCast(@as(u32, 0x80070057));
const END_OF_FILE: HRESULT = @bitCast(@as(u32, 0x80070026));

/// The longest buffer and string that the functions take, in characters.
const MAX_CCH = 2147483647;

// The low byte of the flags is the byte to fill with.
const IGNORE_NULLS: u32 = 0x100;
const FILL_BEHIND_NULL: u32 = 0x200;
const FILL_ON_FAILURE: u32 = 0x400;
const NULL_ON_FAILURE: u32 = 0x800;
const NO_TRUNCATION: u32 = 0x1000;
const VALID_FLAGS: u32 = 0x1fff;

extern "c" fn _vsnprintf(to: [*]u8, len: usize, format: [*:0]const u8, args: VaList) c_int;
extern "c" fn _vsnwprintf(to: [*]u16, len: usize, format: [*:0]const u16, args: VaList) c_int;
extern "c" fn __acrt_iob_func(index: c_uint) *anyopaque;
extern "c" fn getc(file: *anyopaque) c_int;
extern "c" fn getwc(file: *anyopaque) u16;

/// The functions for one width of characters. `cch` counts characters, `cb` counts bytes.
fn Strings(comptime T: type) type {
    return struct {
        /// The end of the string in the buffer, and the room from there on, in characters.
        const Rest = struct {
            end: ?[*]T,
            left: usize = 0,
        };

        const EndOut = ?*?[*]T;
        const Text = [*:0]const T;
        const empty: [0:0]T = .{};

        inline fn symbols(comptime suffix: []const u8) void {
            symbol(&copyWorker, "StringCopyWorker" ++ suffix);
            symbol(&copyExWorker, "StringCopyExWorker" ++ suffix);
            symbol(&copyNWorker, "StringCopyNWorker" ++ suffix);
            symbol(&copyNExWorker, "StringCopyNExWorker" ++ suffix);
            symbol(&catWorker, "StringCatWorker" ++ suffix);
            symbol(&catExWorker, "StringCatExWorker" ++ suffix);
            symbol(&catNWorker, "StringCatNWorker" ++ suffix);
            symbol(&catNExWorker, "StringCatNExWorker" ++ suffix);
            symbol(&vprintfWorker, "StringVPrintfWorker" ++ suffix);
            symbol(&vprintfExWorker, "StringVPrintfExWorker" ++ suffix);
            symbol(&lengthWorker, "StringLengthWorker" ++ suffix);
            symbol(&getsExWorker, "StringGetsExWorker" ++ suffix);

            symbol(&cchCopy, "StringCchCopy" ++ suffix);
            symbol(&cbCopy, "StringCbCopy" ++ suffix);
            symbol(&cchCopyEx, "StringCchCopyEx" ++ suffix);
            symbol(&cbCopyEx, "StringCbCopyEx" ++ suffix);
            symbol(&cchCopyN, "StringCchCopyN" ++ suffix);
            symbol(&cbCopyN, "StringCbCopyN" ++ suffix);
            symbol(&cchCopyNEx, "StringCchCopyNEx" ++ suffix);
            symbol(&cbCopyNEx, "StringCbCopyNEx" ++ suffix);
            symbol(&cchCat, "StringCchCat" ++ suffix);
            symbol(&cbCat, "StringCbCat" ++ suffix);
            symbol(&cchCatEx, "StringCchCatEx" ++ suffix);
            symbol(&cbCatEx, "StringCbCatEx" ++ suffix);
            symbol(&cchCatN, "StringCchCatN" ++ suffix);
            symbol(&cbCatN, "StringCbCatN" ++ suffix);
            symbol(&cchCatNEx, "StringCchCatNEx" ++ suffix);
            symbol(&cbCatNEx, "StringCbCatNEx" ++ suffix);
            symbol(&cchVPrintf, "StringCchVPrintf" ++ suffix);
            symbol(&cbVPrintf, "StringCbVPrintf" ++ suffix);
            symbol(&cchPrintf, "StringCchPrintf" ++ suffix);
            symbol(&cbPrintf, "StringCbPrintf" ++ suffix);
            symbol(&cchPrintfEx, "StringCchPrintfEx" ++ suffix);
            symbol(&cbPrintfEx, "StringCbPrintfEx" ++ suffix);
            symbol(&cchVPrintfEx, "StringCchVPrintfEx" ++ suffix);
            symbol(&cbVPrintfEx, "StringCbVPrintfEx" ++ suffix);
            symbol(&cchGets, "StringCchGets" ++ suffix);
            symbol(&cbGets, "StringCbGets" ++ suffix);
            symbol(&cchGetsEx, "StringCchGetsEx" ++ suffix);
            symbol(&cbGetsEx, "StringCbGetsEx" ++ suffix);
            symbol(&cchLength, "StringCchLength" ++ suffix);
            symbol(&cbLength, "StringCbLength" ++ suffix);
        }

        // What the functions share.

        fn length(text: [*]const T, max: usize) ?usize {
            for (0..max) |n| if (text[n] == 0) return n;
            return null;
        }

        /// Copies at most `count` characters and ends the string in any case.
        fn copy(dest: [*]T, cch: usize, src: [*]const T, count: usize) HRESULT {
            if (cch == 0) return INVALID_PARAMETER;
            var n: usize = 0;
            while (n < cch and n < count and src[n] != 0) : (n += 1) dest[n] = src[n];
            if (n == cch) {
                dest[cch - 1] = 0;
                return INSUFFICIENT_BUFFER;
            }
            dest[n] = 0;
            return S_OK;
        }

        fn cat(dest: [*]T, cch: usize, src: [*]const T, count: usize) HRESULT {
            const used = length(dest, cch) orelse return INVALID_PARAMETER;
            return copy(dest + used, cch - used, src, count);
        }

        /// Fills what follows the end of the string. The buffer can have an odd byte more than its
        /// characters.
        fn fillBehind(rest: Rest, cb: usize, flags: u32) void {
            if (flags & FILL_BEHIND_NULL == 0) return;
            const bytes: [*]u8 = @ptrCast(rest.end.? + 1);
            @memset(bytes[0 .. (rest.left - 1) * @sizeOf(T) + cb % @sizeOf(T)], @truncate(flags));
        }

        /// Applies the flags for a failure and hands out the results.
        fn finish(
            result: HRESULT,
            dest: ?[*]T,
            cch: usize,
            cb: usize,
            reached: Rest,
            end_out: EndOut,
            left_out: ?*usize,
            flags: u32,
            /// The flags that empty the string after a failure.
            emptying: u32,
        ) HRESULT {
            var rest = reached;
            if (result < 0) if (dest) |buffer| {
                if (flags & FILL_ON_FAILURE != 0) {
                    const fill: u8 = @truncate(flags);
                    const bytes: [*]u8 = @ptrCast(buffer);
                    @memset(bytes[0..cb], fill);
                    if (fill == 0) {
                        rest = .{ .end = buffer, .left = cch };
                    } else if (cch > 0) {
                        rest = .{ .end = buffer + cch - 1, .left = 1 };
                        buffer[cch - 1] = 0;
                    }
                }
                if (flags & emptying != 0 and cch > 0) {
                    rest = .{ .end = buffer, .left = cch };
                    buffer[0] = 0;
                }
            };
            if (hasRest(result)) {
                if (end_out) |out| out.* = rest.end;
                if (left_out) |out| out.* = rest.left;
            }
            return result;
        }

        fn hasRest(result: HRESULT) bool {
            return result >= 0 or result == INSUFFICIENT_BUFFER or result == END_OF_FILE;
        }

        /// Whether the flags, and a missing buffer, are in order.
        fn valid(dest: ?[*]T, cch: usize, cb: usize, flags: u32) bool {
            if (flags & ~VALID_FLAGS != 0) return false;
            return flags & IGNORE_NULLS == 0 or dest != null or (cch == 0 and cb == 0);
        }

        /// What writing anything into a buffer of no characters gives.
        fn noRoom(dest: ?[*]T) HRESULT {
            return if (dest == null) INVALID_PARAMETER else INSUFFICIENT_BUFFER;
        }

        /// `count` is null for the functions without a limit.
        fn copyEx(dest: ?[*]T, cch: usize, cb: usize, src: ?[*]const T, count: ?usize, end_out: EndOut, left_out: ?*usize, flags: u32) HRESULT {
            var rest: Rest = .{ .end = dest };
            const result = copyInto(dest, cch, cb, src, count, &rest, flags);
            return finish(result, dest, cch, cb, rest, end_out, left_out, flags, NULL_ON_FAILURE | NO_TRUNCATION);
        }

        fn copyInto(dest: ?[*]T, cch: usize, cb: usize, given: ?[*]const T, count: ?usize, rest: *Rest, flags: u32) HRESULT {
            if (!valid(dest, cch, cb, flags)) return INVALID_PARAMETER;
            const limit = count orelse std.math.maxInt(usize);
            if (count != null and limit > MAX_CCH) return INVALID_PARAMETER;
            const src = if (flags & IGNORE_NULLS != 0) given orelse &empty else given.?;
            if (cch == 0) return if (limit == 0 or src[0] == 0) S_OK else noRoom(dest);

            const buffer = dest.?;
            var n: usize = 0;
            while (n < cch and n < limit and src[n] != 0) : (n += 1) buffer[n] = src[n];
            if (n == cch) {
                rest.* = .{ .end = buffer + cch - 1, .left = 1 };
                buffer[cch - 1] = 0;
                return INSUFFICIENT_BUFFER;
            }
            rest.* = .{ .end = buffer + n, .left = cch - n };
            fillBehind(rest.*, cb, flags);
            buffer[n] = 0;
            return S_OK;
        }

        fn catEx(dest: ?[*]T, cch: usize, cb: usize, src: ?[*]const T, count: ?usize, end_out: EndOut, left_out: ?*usize, flags: u32) HRESULT {
            var rest: Rest = .{ .end = dest };
            const result = catInto(dest, cch, cb, src, count, &rest, flags);
            return finish(result, dest, cch, cb, rest, end_out, left_out, flags, NULL_ON_FAILURE);
        }

        fn catInto(dest: ?[*]T, cch: usize, cb: usize, given: ?[*]const T, count: ?usize, rest: *Rest, flags: u32) HRESULT {
            if (!valid(dest, cch, cb, flags)) return INVALID_PARAMETER;
            if (count) |limit| if (limit > MAX_CCH) return INVALID_PARAMETER;
            if (dest != null or flags & IGNORE_NULLS == 0) {
                // No characters at all have no end either.
                const used = length(dest.?, cch) orelse return INVALID_PARAMETER;
                rest.* = .{ .end = dest.? + used, .left = cch - used };
            }
            if (cch == 0) {
                const src = given orelse return S_OK;
                return if ((count orelse 1) == 0 or src[0] == 0) S_OK else noRoom(dest);
            }
            return copyEx(
                rest.end,
                rest.left,
                rest.left * @sizeOf(T) + cb % @sizeOf(T),
                given,
                count,
                &rest.end,
                &rest.left,
                flags & ~(FILL_ON_FAILURE | NULL_ON_FAILURE),
            );
        }

        /// The length of the string, or null if it did not fit. Then the buffer is full.
        fn format(dest: [*]T, cch: usize, template: Text, args: VaList) ?usize {
            const max = cch - 1;
            const result = switch (T) {
                u8 => _vsnprintf(dest, max, template, args),
                u16 => _vsnwprintf(dest, max, template, args),
                else => comptime unreachable,
            };
            const len = std.math.cast(usize, result) orelse (max + 1);
            // The C library leaves out the 0 if the string fills all that it was given.
            if (len >= max) dest[max] = 0;
            return if (len <= max) len else null;
        }

        fn formatInto(dest: ?[*]T, cch: usize, cb: usize, given: ?Text, args: VaList, rest: *Rest, flags: u32) HRESULT {
            if (!valid(dest, cch, cb, flags)) return INVALID_PARAMETER;
            const template = if (flags & IGNORE_NULLS != 0) given orelse &empty else given.?;
            if (cch == 0) return if (template[0] == 0) S_OK else noRoom(dest);

            const buffer = dest.?;
            const len = format(buffer, cch, template, args) orelse {
                rest.* = .{ .end = buffer + cch - 1, .left = 1 };
                return INSUFFICIENT_BUFFER;
            };
            rest.* = .{ .end = buffer + len, .left = cch - len };
            if (rest.left > 1) fillBehind(rest.*, cb, flags);
            return S_OK;
        }

        /// The next character of the standard input, or null at its end.
        fn next(input: *anyopaque) ?T {
            switch (T) {
                u8 => {
                    const char = getc(input);
                    return if (char == -1) null else @as(u8, @truncate(@as(c_uint, @bitCast(char))));
                },
                u16 => {
                    const char = getwc(input);
                    return if (char == 0xffff) null else char;
                },
                else => comptime unreachable,
            }
        }

        fn getsInto(dest: ?[*]T, cch: usize, cb: usize, rest: *Rest, flags: u32) HRESULT {
            if (!valid(dest, cch, cb, flags)) return INVALID_PARAMETER;
            rest.left = cch;
            if (cch == 0) return INSUFFICIENT_BUFFER;
            const buffer = dest.?;
            if (cch == 1) {
                buffer[0] = 0;
                return INSUFFICIENT_BUFFER;
            }

            const input = __acrt_iob_func(0);
            var result = S_OK;
            var n: usize = 0;
            while (n < cch - 1) : (n += 1) {
                const char = next(input) orelse {
                    if (n == 0) result = END_OF_FILE;
                    break;
                };
                if (char == '\n') break;
                buffer[n] = char;
            }
            rest.* = .{ .end = buffer + n, .left = cch - n };
            fillBehind(rest.*, cb, flags);
            buffer[n] = 0;
            return result;
        }

        /// Turns characters left into bytes left for the functions that count bytes.
        fn bytesLeft(result: HRESULT, left: usize, cb: usize, out: ?*usize) HRESULT {
            if (hasRest(result)) if (out) |bytes| {
                bytes.* = left * @sizeOf(T) + cb % @sizeOf(T);
            };
            return result;
        }

        // The workers, which the inline functions of the header call.

        fn copyWorker(dest: [*]T, cch: usize, src: Text) callconv(.winapi) HRESULT {
            return copy(dest, cch, src, std.math.maxInt(usize));
        }

        fn copyExWorker(dest: ?[*]T, cch: usize, cb: usize, src: ?Text, end: EndOut, left: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            return copyEx(dest, cch, cb, src, null, end, left, flags);
        }

        fn copyNWorker(dest: [*]T, cch: usize, src: [*]const T, count: usize) callconv(.winapi) HRESULT {
            return copy(dest, cch, src, count);
        }

        fn copyNExWorker(dest: ?[*]T, cch: usize, cb: usize, src: ?[*]const T, count: usize, end: EndOut, left: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            return copyEx(dest, cch, cb, src, count, end, left, flags);
        }

        fn catWorker(dest: [*]T, cch: usize, src: Text) callconv(.winapi) HRESULT {
            return cat(dest, cch, src, std.math.maxInt(usize));
        }

        fn catExWorker(dest: ?[*]T, cch: usize, cb: usize, src: ?Text, end: EndOut, left: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            return catEx(dest, cch, cb, src, null, end, left, flags);
        }

        fn catNWorker(dest: [*]T, cch: usize, src: [*]const T, count: usize) callconv(.winapi) HRESULT {
            return cat(dest, cch, src, count);
        }

        fn catNExWorker(dest: ?[*]T, cch: usize, cb: usize, src: ?[*]const T, count: usize, end: EndOut, left: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            return catEx(dest, cch, cb, src, count, end, left, flags);
        }

        fn vprintfWorker(dest: [*]T, cch: usize, template: Text, args: VaList) callconv(.winapi) HRESULT {
            if (cch == 0) return INVALID_PARAMETER;
            return if (format(dest, cch, template, args) == null) INSUFFICIENT_BUFFER else S_OK;
        }

        fn vprintfExWorker(dest: ?[*]T, cch: usize, cb: usize, end: EndOut, left: ?*usize, flags: u32, template: ?Text, args: VaList) callconv(.winapi) HRESULT {
            var rest: Rest = .{ .end = dest };
            const result = formatInto(dest, cch, cb, template, args, &rest, flags);
            return finish(result, dest, cch, cb, rest, end, left, flags, NULL_ON_FAILURE | NO_TRUNCATION);
        }

        fn lengthWorker(text: [*]const T, max: usize, out: ?*usize) callconv(.winapi) HRESULT {
            const len = length(text, max);
            if (out) |to| to.* = len orelse 0;
            return if (len == null) INVALID_PARAMETER else S_OK;
        }

        fn getsExWorker(dest: ?[*]T, cch: usize, cb: usize, end: EndOut, left: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            var rest: Rest = .{ .end = dest };
            const result = getsInto(dest, cch, cb, &rest, flags);
            return finish(result, dest, cch, cb, rest, end, left, flags, NULL_ON_FAILURE | NO_TRUNCATION);
        }

        // The functions of the interface, with the buffer's size in characters or in bytes.

        fn cchCopy(dest: [*]T, cch: usize, src: Text) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            return copyWorker(dest, cch, src);
        }

        fn cbCopy(dest: [*]T, cb: usize, src: Text) callconv(.winapi) HRESULT {
            return cchCopy(dest, cb / @sizeOf(T), src);
        }

        fn cchCopyEx(dest: ?[*]T, cch: usize, src: ?Text, end: EndOut, left: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            return copyEx(dest, cch, cch * @sizeOf(T), src, null, end, left, flags);
        }

        fn cbCopyEx(dest: ?[*]T, cb: usize, src: ?Text, end: EndOut, left_out: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            const cch = cb / @sizeOf(T);
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            var left: usize = 0;
            return bytesLeft(copyEx(dest, cch, cb, src, null, end, &left, flags), left, cb, left_out);
        }

        fn cchCopyN(dest: [*]T, cch: usize, src: [*]const T, count: usize) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH or count > MAX_CCH) return INVALID_PARAMETER;
            return copy(dest, cch, src, count);
        }

        fn cbCopyN(dest: [*]T, cb: usize, src: [*]const T, count: usize) callconv(.winapi) HRESULT {
            return cchCopyN(dest, cb / @sizeOf(T), src, count / @sizeOf(T));
        }

        fn cchCopyNEx(dest: ?[*]T, cch: usize, src: ?[*]const T, count: usize, end: EndOut, left: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            return copyEx(dest, cch, cch * @sizeOf(T), src, count, end, left, flags);
        }

        fn cbCopyNEx(dest: ?[*]T, cb: usize, src: ?[*]const T, count: usize, end: EndOut, left_out: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            const cch = cb / @sizeOf(T);
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            var left: usize = 0;
            return bytesLeft(copyEx(dest, cch, cb, src, count / @sizeOf(T), end, &left, flags), left, cb, left_out);
        }

        fn cchCat(dest: [*]T, cch: usize, src: Text) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            return catWorker(dest, cch, src);
        }

        fn cbCat(dest: [*]T, cb: usize, src: Text) callconv(.winapi) HRESULT {
            return cchCat(dest, cb / @sizeOf(T), src);
        }

        fn cchCatEx(dest: ?[*]T, cch: usize, src: ?Text, end: EndOut, left: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            return catEx(dest, cch, cch * @sizeOf(T), src, null, end, left, flags);
        }

        fn cbCatEx(dest: ?[*]T, cb: usize, src: ?Text, end: EndOut, left_out: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            const cch = cb / @sizeOf(T);
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            var left: usize = 0;
            return bytesLeft(catEx(dest, cch, cb, src, null, end, &left, flags), left, cb, left_out);
        }

        fn cchCatN(dest: [*]T, cch: usize, src: [*]const T, count: usize) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            return cat(dest, cch, src, count);
        }

        fn cbCatN(dest: [*]T, cb: usize, src: [*]const T, count: usize) callconv(.winapi) HRESULT {
            return cchCatN(dest, cb / @sizeOf(T), src, count / @sizeOf(T));
        }

        fn cchCatNEx(dest: ?[*]T, cch: usize, src: ?[*]const T, count: usize, end: EndOut, left: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            return catEx(dest, cch, cch * @sizeOf(T), src, count, end, left, flags);
        }

        fn cbCatNEx(dest: ?[*]T, cb: usize, src: ?[*]const T, count: usize, end: EndOut, left_out: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            const cch = cb / @sizeOf(T);
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            var left: usize = 0;
            return bytesLeft(catEx(dest, cch, cb, src, count / @sizeOf(T), end, &left, flags), left, cb, left_out);
        }

        fn cchVPrintf(dest: [*]T, cch: usize, template: Text, args: VaList) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            return vprintfWorker(dest, cch, template, args);
        }

        fn cbVPrintf(dest: [*]T, cb: usize, template: Text, args: VaList) callconv(.winapi) HRESULT {
            return cchVPrintf(dest, cb / @sizeOf(T), template, args);
        }

        fn cchVPrintfEx(dest: ?[*]T, cch: usize, end: EndOut, left: ?*usize, flags: u32, template: ?Text, args: VaList) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            return vprintfExWorker(dest, cch, cch * @sizeOf(T), end, left, flags, template, args);
        }

        fn cbVPrintfEx(dest: ?[*]T, cb: usize, end: EndOut, left_out: ?*usize, flags: u32, template: ?Text, args: VaList) callconv(.winapi) HRESULT {
            const cch = cb / @sizeOf(T);
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            var left: usize = 0;
            return bytesLeft(vprintfExWorker(dest, cch, cb, end, &left, flags, template, args), left, cb, left_out);
        }

        fn cchPrintf(dest: [*]T, cch: usize, template: Text, ...) callconv(.c) HRESULT {
            var args = @cVaStart();
            defer @cVaEnd(&args);
            return cchVPrintf(dest, cch, template, args);
        }

        fn cbPrintf(dest: [*]T, cb: usize, template: Text, ...) callconv(.c) HRESULT {
            var args = @cVaStart();
            defer @cVaEnd(&args);
            return cbVPrintf(dest, cb, template, args);
        }

        fn cchPrintfEx(dest: ?[*]T, cch: usize, end: EndOut, left: ?*usize, flags: u32, template: ?Text, ...) callconv(.c) HRESULT {
            var args = @cVaStart();
            defer @cVaEnd(&args);
            return cchVPrintfEx(dest, cch, end, left, flags, template, args);
        }

        fn cbPrintfEx(dest: ?[*]T, cb: usize, end: EndOut, left: ?*usize, flags: u32, template: ?Text, ...) callconv(.c) HRESULT {
            var args = @cVaStart();
            defer @cVaEnd(&args);
            return cbVPrintfEx(dest, cb, end, left, flags, template, args);
        }

        fn cchGets(dest: [*]T, cch: usize) callconv(.winapi) HRESULT {
            return cchGetsEx(dest, cch, null, null, 0);
        }

        fn cbGets(dest: [*]T, cb: usize) callconv(.winapi) HRESULT {
            return cbGetsEx(dest, cb, null, null, 0);
        }

        fn cchGetsEx(dest: ?[*]T, cch: usize, end: EndOut, left: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            return getsExWorker(dest, cch, cch * @sizeOf(T), end, left, flags);
        }

        fn cbGetsEx(dest: ?[*]T, cb: usize, end: EndOut, left_out: ?*usize, flags: u32) callconv(.winapi) HRESULT {
            const cch = cb / @sizeOf(T);
            if (cch > MAX_CCH) return INVALID_PARAMETER;
            var left: usize = 0;
            return bytesLeft(getsExWorker(dest, cch, cb, end, &left, flags), left, cb, left_out);
        }

        fn cchLength(text: ?[*]const T, max: usize, out: ?*usize) callconv(.winapi) HRESULT {
            const len: ?usize = if (max > MAX_CCH) null else if (text) |given| length(given, max) else null;
            if (out) |to| to.* = len orelse 0;
            return if (len == null) INVALID_PARAMETER else S_OK;
        }

        fn cbLength(text: ?[*]const T, max: usize, out: ?*usize) callconv(.winapi) HRESULT {
            var len: usize = 0;
            const result = cchLength(text, max / @sizeOf(T), &len);
            if (out) |to| to.* = len * @sizeOf(T);
            return result;
        }
    };
}

test "copy and append" {
    const S = Strings(u8);
    const no_limit = std.math.maxInt(usize);
    var buffer: [6]u8 = undefined;
    try std.testing.expectEqual(S_OK, S.copy(&buffer, 6, "abc", no_limit));
    try std.testing.expectEqualStrings("abc", buffer[0..3]);
    try std.testing.expectEqual(0, buffer[3]);
    try std.testing.expectEqual(S_OK, S.cat(&buffer, 6, "xyz", 2));
    try std.testing.expectEqualStrings("abcxy\x00", &buffer);
    try std.testing.expectEqual(INSUFFICIENT_BUFFER, S.cat(&buffer, 6, "z", no_limit));
    try std.testing.expectEqualStrings("abcxy\x00", &buffer);
    try std.testing.expectEqual(INSUFFICIENT_BUFFER, S.copy(&buffer, 3, "123", no_limit));
    try std.testing.expectEqualStrings("12\x00", buffer[0..3]);
    try std.testing.expectEqual(INVALID_PARAMETER, S.copy(&buffer, 0, "", no_limit));
}

test "copy with flags" {
    const S = Strings(u16);
    const src = [_:0]u16{ 'a', 'b', 'c' };
    var buffer: [5]u16 = undefined;
    var end: ?[*]u16 = null;
    var left: usize = 0;

    try std.testing.expectEqual(S_OK, S.copyEx(&buffer, 5, 10, &src, null, &end, &left, FILL_BEHIND_NULL | 0x55));
    try std.testing.expectEqualSlices(u16, &.{ 'a', 'b', 'c', 0, 0x5555 }, &buffer);
    try std.testing.expectEqual(2, left);
    try std.testing.expect(end.? == @as([*]u16, &buffer) + 3);

    try std.testing.expectEqual(INSUFFICIENT_BUFFER, S.copyEx(&buffer, 3, 6, &src, null, &end, &left, NO_TRUNCATION));
    try std.testing.expectEqual(0, buffer[0]);
    try std.testing.expectEqual(3, left);

    try std.testing.expectEqual(INSUFFICIENT_BUFFER, S.copyEx(&buffer, 3, 6, &src, null, &end, &left, FILL_ON_FAILURE | 1));
    try std.testing.expectEqualSlices(u16, &.{ 0x101, 0x101, 0 }, buffer[0..3]);

    try std.testing.expectEqual(S_OK, S.copyEx(null, 0, 0, null, null, &end, &left, IGNORE_NULLS));
    try std.testing.expectEqual(0, left);
    try std.testing.expectEqual(INVALID_PARAMETER, S.copyEx(null, 0, 0, &src, null, null, null, IGNORE_NULLS));
    try std.testing.expectEqual(INVALID_PARAMETER, S.copyEx(&buffer, 3, 6, &src, null, null, null, 0x2000));
}

test "append with flags" {
    const S = Strings(u8);
    var buffer = "ab\x00defgh".*;
    var left: usize = 0;
    try std.testing.expectEqual(S_OK, S.catEx(&buffer, 8, 8, "cd", null, null, &left, 0));
    try std.testing.expectEqualStrings("abcd\x00", buffer[0..5]);
    try std.testing.expectEqual(4, left);
    try std.testing.expectEqual(INSUFFICIENT_BUFFER, S.catEx(&buffer, 8, 8, "efgh", null, null, &left, NULL_ON_FAILURE));
    try std.testing.expectEqual(0, buffer[0]);
    try std.testing.expectEqual(8, left);
}
