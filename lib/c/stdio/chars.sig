//! Reading and writing characters, lines and blocks, of bytes and of wide characters.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const io = @import("impl.sig");
const core = @import("core.sig");
const FILE = io.FILE;
const Flag = io.Flag;
const Locale = internal.struct___locale_struct;
const eof = io.eof;
const wchar_t = io.wchar_t;
const wint_t = io.wint_t;
const weof = io.weof;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&getc, "getc");
        symbol(&getc, "fgetc");
        symbol(&getc, "_IO_getc");
        symbol(&getchar, "getchar");
        symbol(&getc_unlocked, "getc_unlocked");
        symbol(&getc_unlocked, "fgetc_unlocked");
        symbol(&getc_unlocked, "_IO_getc_unlocked");
        symbol(&getchar_unlocked, "getchar_unlocked");
        symbol(&ungetc, "ungetc");

        symbol(&putc, "putc");
        symbol(&putc, "fputc");
        symbol(&putc, "_IO_putc");
        symbol(&putchar, "putchar");
        symbol(&putc_unlocked, "putc_unlocked");
        symbol(&putc_unlocked, "fputc_unlocked");
        symbol(&putc_unlocked, "_IO_putc_unlocked");
        symbol(&putchar_unlocked, "putchar_unlocked");

        symbol(&fgets, "fgets");
        symbol(&fgets, "fgets_unlocked");
        symbol(&gets, "gets");
        symbol(&fputs, "fputs");
        symbol(&fputs, "fputs_unlocked");
        symbol(&puts, "puts");
        symbol(&getdelim, "getdelim");
        symbol(&getdelim, "__getdelim");
        symbol(&getline, "getline");
        symbol(&fgetln, "fgetln");

        symbol(&fread, "fread");
        symbol(&fread, "fread_unlocked");
        symbol(&fwrite, "fwrite");
        symbol(&fwrite, "fwrite_unlocked");
        symbol(&getw, "getw");
        symbol(&putw, "putw");

        symbol(&fwide, "fwide");
        symbol(&getWideUnlocked, "__fgetwc_unlocked");
        symbol(&getWideUnlocked, "fgetwc_unlocked");
        symbol(&getWideUnlocked, "getwc_unlocked");
        symbol(&fgetwc, "fgetwc");
        symbol(&fgetwc, "getwc");
        symbol(&getwchar, "getwchar");
        symbol(&getwchar, "getwchar_unlocked");
        symbol(&ungetwc, "ungetwc");
        symbol(&putWideUnlocked, "__fputwc_unlocked");
        symbol(&putWideUnlocked, "fputwc_unlocked");
        symbol(&putWideUnlocked, "putwc_unlocked");
        symbol(&fputwc, "fputwc");
        symbol(&fputwc, "putwc");
        symbol(&putwchar, "putwchar");
        symbol(&putwchar, "putwchar_unlocked");
        symbol(&fgetws, "fgetws");
        symbol(&fgetws, "fgetws_unlocked");
        symbol(&fputws, "fputws");
        symbol(&fputws, "fputws_unlocked");
    }
}

fn low(char: c_int) u8 {
    return @truncate(@as(c_uint, @bitCast(char)));
}

// Single bytes.

pub fn getc(f: *FILE) callconv(.c) c_int {
    const locked = io.acquireBriefly(f);
    defer f.release(locked);
    return f.get();
}

fn getchar() callconv(.c) c_int {
    return getc(&core.standard_input);
}

fn getc_unlocked(f: *FILE) callconv(.c) c_int {
    return f.get();
}

fn getchar_unlocked() callconv(.c) c_int {
    return core.standard_input.get();
}

pub fn putc(char: c_int, f: *FILE) callconv(.c) c_int {
    const locked = io.acquireBriefly(f);
    defer f.release(locked);
    return f.put(low(char));
}

fn putchar(char: c_int) callconv(.c) c_int {
    return putc(char, &core.standard_output);
}

fn putc_unlocked(char: c_int, f: *FILE) callconv(.c) c_int {
    return f.put(low(char));
}

fn putchar_unlocked(char: c_int) callconv(.c) c_int {
    return core.standard_output.put(low(char));
}

/// Whether `count` more bytes can stand in front of what is left to read.
fn hasRoom(f: *FILE, count: usize) bool {
    if (f.rpos == null) _ = io.toRead(f);
    return f.rpos != null and @intFromPtr(f.rpos) >= @intFromPtr(f.buf) - io.unget + count;
}

pub fn ungetc(char: c_int, f: *FILE) callconv(.c) c_int {
    if (char == eof) return eof;
    const locked = f.acquire();
    defer f.release(locked);
    if (!hasRoom(f, 1)) return eof;
    f.rpos -= 1;
    f.rpos.* = low(char);
    f.flags &= ~@as(c_uint, Flag.at_end);
    return low(char);
}

// Lines.

fn fgets(noalias out: [*]u8, size: c_int, noalias f: *FILE) callconv(.c) ?[*]u8 {
    const locked = f.acquire();
    defer f.release(locked);
    if (size <= 1) {
        f.touch();
        if (size < 1) return null;
        out[0] = 0;
        return out;
    }

    const room: usize = @intCast(size - 1);
    var n: usize = 0;
    while (n < room) {
        const ready = f.readable();
        if (ready.len != 0) {
            const newline = std.mem.findScalar(u8, ready, '\n');
            const count = @min(if (newline) |at| at + 1 else ready.len, room - n);
            @memcpy(out[n..][0..count], ready[0..count]);
            f.rpos += count;
            n += count;
            if (newline != null or n == room) break;
        }
        const char = f.get();
        if (char < 0) {
            if (n == 0 or !f.atEnd()) return null;
            break;
        }
        out[n] = low(char);
        n += 1;
        if (char == '\n') break;
    }
    out[n] = 0;
    return out;
}

fn gets(out: [*]u8) callconv(.c) ?[*]u8 {
    const f = &core.standard_input;
    const locked = f.acquire();
    defer f.release(locked);
    var n: usize = 0;
    const last = while (true) {
        const char = f.get();
        if (char == eof or char == '\n') break char;
        out[n] = low(char);
        n += 1;
    };
    out[n] = 0;
    return if (last != '\n' and (!f.atEnd() or n == 0)) null else out;
}

pub fn fputs(noalias text: [*:0]const u8, noalias f: *FILE) callconv(.c) c_int {
    const len = std.mem.len(text);
    return if (fwrite(text, 1, len, f) == len) 0 else -1;
}

fn puts(text: [*:0]const u8) callconv(.c) c_int {
    const f = &core.standard_output;
    const locked = f.acquire();
    defer f.release(locked);
    return if (fputs(text, f) < 0 or f.put('\n') < 0) -1 else 0;
}

fn getdelim(noalias line: ?*?[*]u8, noalias capacity: ?*usize, delimiter: c_int, noalias f: *FILE) callconv(.c) isize {
    const locked = f.acquire();
    defer f.release(locked);
    if (line == null or capacity == null) {
        f.touch();
        f.flags |= Flag.failed;
        io.fail(.INVAL);
        return -1;
    }
    const out = line.?;
    const size = capacity.?;
    if (out.* == null) size.* = 0;

    var n: usize = 0;
    while (true) {
        const ready = f.readable();
        const found = std.mem.findScalar(u8, ready, low(delimiter));
        const count = if (found) |at| at + 1 else ready.len;
        if (n + count >= size.*) {
            const needed = n + count + 2;
            var len = if (found == null and needed < std.math.maxInt(usize) / 4) needed + needed / 2 else needed;
            var memory = std.c.realloc(out.*, len);
            if (memory == null) {
                len = needed;
                memory = std.c.realloc(out.*, len);
            }
            if (memory == null) {
                // Take what fits, so that no character that was put back stays in the buffer.
                const rest = size.* - n;
                if (rest != 0) {
                    @memcpy(out.*.?[n..][0..rest], ready[0..rest]);
                    f.rpos += rest;
                }
                f.touch();
                f.flags |= Flag.failed;
                io.fail(.NOMEM);
                return -1;
            }
            out.* = @ptrCast(memory);
            size.* = len;
        }
        const text = out.*.?;
        if (count != 0) {
            @memcpy(text[n..][0..count], ready[0..count]);
            f.rpos += count;
            n += count;
        }
        if (found != null) break;
        const char = f.get();
        if (char == eof) {
            if (n == 0 or !f.atEnd()) return -1;
            break;
        }
        if (n + 1 >= size.*) {
            // No room: it goes back, and the next round makes the memory larger.
            f.rpos -= 1;
            f.rpos.* = low(char);
        } else {
            text[n] = low(char);
            n += 1;
            if (char == delimiter) break;
        }
    }
    out.*.?[n] = 0;
    return @bitCast(n);
}

fn getline(noalias line: ?*?[*]u8, noalias capacity: ?*usize, noalias f: *FILE) callconv(.c) isize {
    return getdelim(line, capacity, '\n', f);
}

fn fgetln(f: *FILE, len: *usize) callconv(.c) ?[*]u8 {
    const locked = f.acquire();
    defer f.release(locked);
    _ = ungetc(f.get(), f);
    if (f.rend != null) {
        const ready = f.readable();
        if (std.mem.findScalar(u8, ready, '\n')) |at| {
            len.* = at + 1;
            f.rpos += at + 1;
            return ready.ptr;
        }
    }
    var capacity: usize = 0;
    var line: ?[*]u8 = f.getln_buf;
    const n = getdelim(&line, &capacity, '\n', f);
    f.getln_buf = line;
    if (n <= 0) return null;
    len.* = @intCast(n);
    return line;
}

// Blocks.

pub fn fread(noalias out: [*c]u8, size: usize, count: usize, noalias f: *FILE) callconv(.c) usize {
    const len = size *% count;
    const locked = f.acquire();
    defer f.release(locked);
    f.touch();

    var n: usize = 0;
    const ready = f.readable();
    if (ready.len != 0 and len != 0) {
        n = @min(ready.len, len);
        @memcpy(out[0..n], ready[0..n]);
        f.rpos += n;
    }
    // The rest goes directly to the caller's memory.
    while (n < len) {
        const got = if (io.toRead(f) != 0) 0 else f.read.?(f, out + n, len - n);
        if (got == 0) return n / size;
        n += got;
    }
    return if (size == 0) 0 else count;
}

pub fn fwrite(noalias bytes: [*c]const u8, size: usize, count: usize, noalias f: *FILE) callconv(.c) usize {
    const len = size *% count;
    const locked = f.acquire();
    const n = io.writeBuffered(bytes, len, f);
    f.release(locked);
    if (size == 0) return 0;
    return if (n == len) count else n / size;
}

fn getw(f: *FILE) callconv(.c) c_int {
    var word: c_int = undefined;
    return if (fread(@ptrCast(&word), @sizeOf(c_int), 1, f) != 0) word else eof;
}

fn putw(word: c_int, f: *FILE) callconv(.c) c_int {
    return if (fwrite(@ptrCast(&word), @sizeOf(c_int), 1, f) != 0) 0 else -1;
}

// Wide characters.

/// C's `mbstate_t`.
pub const MbState = extern struct {
    parts: [2]c_uint = .{ 0, 0 },
};

pub extern "c" fn mbtowc(?*wchar_t, [*c]const u8, usize) c_int;
pub extern "c" fn mbrtowc(?*wchar_t, [*c]const u8, usize, *MbState) usize;
pub extern "c" fn wctomb([*c]u8, wchar_t) c_int;
extern "c" fn wcrtomb([*c]u8, wchar_t, ?*MbState) usize;
pub extern "c" fn wcsrtombs([*c]u8, *?[*:0]const wchar_t, usize, ?*MbState) usize;

/// The results of `mbrtowc` and others that are no lengths.
pub const invalid: usize = std.math.maxInt(usize);
pub const incomplete: usize = invalid - 1;

extern "c" const __c_locale: Locale;
extern "c" const __c_dot_utf8_locale: Locale;

/// The thread uses the stream's encoding until the former one is put back:
/// `const before = enterLocale(f); defer io.thread().locale = before;`
pub fn enterLocale(f: *FILE) internal.locale_t {
    if (f.mode <= 0) _ = fwide(f, 1);
    const thread = io.thread();
    const before = thread.locale;
    thread.locale = f.locale;
    return before;
}

pub fn fwide(f: *FILE, mode: c_int) callconv(.c) c_int {
    const locked = f.acquire();
    defer f.release(locked);
    if (mode != 0) {
        // The first entry is LC_CTYPE, null for the C locale.
        if (f.locale == null) f.locale = @constCast(if (internal.currentLocale().cat[0] == null) &__c_locale else &__c_dot_utf8_locale);
        if (f.mode == 0) f.mode = if (mode > 0) 1 else -1;
    }
    return f.mode;
}

fn nextWide(f: *FILE) wint_t {
    var char: wchar_t = undefined;
    const ready = f.readable();
    if (ready.len != 0) {
        const len = mbtowc(&char, ready.ptr, ready.len);
        if (len >= 0) {
            f.rpos += @as(usize, @intCast(@max(len, 1))); // The character 0 has length 0.
            return @bitCast(char);
        }
    }

    // Only part of it is there, or it is invalid: byte by byte.
    var state: MbState = .{};
    var first = true;
    while (true) {
        const next = f.get();
        if (next < 0) {
            if (!first) {
                f.flags |= Flag.failed;
                io.fail(.ILSEQ);
            }
            return weof;
        }
        const byte = low(next);
        switch (mbrtowc(&char, &byte, 1, &state)) {
            invalid => {
                if (!first) {
                    f.flags |= Flag.failed;
                    _ = ungetc(byte, f);
                }
                return weof;
            },
            incomplete => first = false,
            else => return @bitCast(char),
        }
    }
}

pub fn getWideUnlocked(f: *FILE) callconv(.c) wint_t {
    const before = enterLocale(f);
    defer io.thread().locale = before;
    return nextWide(f);
}

pub fn fgetwc(f: *FILE) callconv(.c) wint_t {
    const locked = f.acquire();
    defer f.release(locked);
    return getWideUnlocked(f);
}

fn getwchar() callconv(.c) wint_t {
    return fgetwc(&core.standard_input);
}

pub fn ungetwc(char: wint_t, f: *FILE) callconv(.c) wint_t {
    const locked = f.acquire();
    defer f.release(locked);
    const before = enterLocale(f);
    defer io.thread().locale = before;

    var bytes: [io.mb_len_max]u8 = undefined;
    _ = hasRoom(f, 0);
    if (f.rpos == null or char == weof) return weof;
    const len = wcrtomb(&bytes, @bitCast(char), null);
    if (len == invalid or !hasRoom(f, len)) return weof;
    f.rpos -= len;
    @memcpy(f.rpos[0..len], bytes[0..len]);
    f.flags &= ~@as(c_uint, Flag.at_end);
    return char;
}

pub fn putWideUnlocked(char: wchar_t, f: *FILE) callconv(.c) wint_t {
    const before = enterLocale(f);
    defer io.thread().locale = before;

    const code: wint_t = @bitCast(char);
    const done = done: {
        if (code < 0x80) break :done f.put(@intCast(code)) >= 0;
        if (@intFromPtr(f.wpos) + io.mb_len_max < @intFromPtr(f.wend)) {
            const len = wctomb(f.wpos, char);
            if (len < 0) break :done false;
            f.wpos += @as(usize, @intCast(len));
            break :done true;
        }
        var bytes: [io.mb_len_max]u8 = undefined;
        const signed = wctomb(&bytes, char);
        if (signed < 0) break :done false;
        const len: usize = @intCast(signed);
        break :done io.writeBuffered(&bytes, len, f) >= len;
    };
    if (done) return code;
    f.flags |= Flag.failed;
    return weof;
}

fn fputwc(char: wchar_t, f: *FILE) callconv(.c) wint_t {
    const locked = f.acquire();
    defer f.release(locked);
    return putWideUnlocked(char, f);
}

fn putwchar(char: wchar_t) callconv(.c) wint_t {
    return fputwc(char, &core.standard_output);
}

fn fgetws(noalias out: [*]wchar_t, size: c_int, noalias f: *FILE) callconv(.c) ?[*]wchar_t {
    if (size == 0) return out;
    const locked = f.acquire();
    defer f.release(locked);
    const room: usize = @intCast(@max(size - 1, 0));
    var n: usize = 0;
    while (n < room) {
        const char = getWideUnlocked(f);
        if (char == weof) break;
        out[n] = @bitCast(char);
        n += 1;
        if (char == '\n') break;
    }
    out[n] = 0;
    return if (n == 0 or f.hasFailed()) null else out;
}

fn fputws(noalias text: [*:0]const wchar_t, noalias f: *FILE) callconv(.c) c_int {
    const locked = f.acquire();
    defer f.release(locked);
    _ = fwide(f, 1);
    const before = enterLocale(f);
    defer io.thread().locale = before;

    var bytes: [io.buffer_size]u8 = undefined;
    var rest: ?[*:0]const wchar_t = text;
    while (rest != null) {
        const len = wcsrtombs(&bytes, &rest, bytes.len, null);
        if (len == 0) return 0;
        if (len == invalid or io.writeBuffered(&bytes, len, f) < len) return -1;
    }
    return 0;
}
