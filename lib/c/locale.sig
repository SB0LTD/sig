//! Locales. As in musl there is one set of rules for all of them, that of the "C" locale: a locale
//! chooses the encoding, which is UTF-8 in all but "C", and the translations of messages.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../c.sig").symbol;
const internal = @import("internal.sig");
const impl = @import("locale/impl.sig");
const LC = impl.LC;
const Locale = impl.Locale;
const LocaleMap = impl.LocaleMap;
const mo = @import("locale/mo.sig");
const sys = @import("sys/call.sig");
const wchar_t = std.c.wchar_t;

comptime {
    _ = @import("locale/gettext.sig");
    _ = @import("locale/catalog.sig");
    _ = @import("locale/iconv.sig");

    if (builtin.target.isMuslLibC()) {
        symbol(&impl.c_locale, "__c_locale");
        symbol(&impl.c_dot_utf8, "__c_dot_utf8");
        symbol(&impl.utf8_locale, "__c_dot_utf8_locale");
        symbol(&lock, "__locale_lock");
        impl.strongSymbol(&lock_ptr, "__locale_lockptr");

        symbol(&setlocale, "setlocale");
        symbol(&newlocale, "__newlocale");
        symbol(&newlocale, "newlocale");
        symbol(&duplocale, "__duplocale");
        symbol(&duplocale, "duplocale");
        symbol(&freelocale, "__freelocale");
        symbol(&freelocale, "freelocale");
        symbol(&uselocale, "__uselocale");
        symbol(&uselocale, "uselocale");
        symbol(&localeconv, "localeconv");

        symbol(&translate, "__lctrans");
        symbol(&translate, "__lctrans_impl");
        symbol(&__lctrans_cur, "__lctrans_cur");

        symbol(&nl_langinfo, "__nl_langinfo");
        symbol(&nl_langinfo, "nl_langinfo");
        symbol(&nl_langinfo_l, "__nl_langinfo_l");
        symbol(&nl_langinfo_l, "nl_langinfo_l");

        symbol(&strfmon, "strfmon");
        symbol(&strfmon_l, "strfmon_l");

        symbol(&strtof_l, "__strtof_l");
        symbol(&strtof_l, "strtof_l");
        symbol(&strtod_l, "__strtod_l");
        symbol(&strtod_l, "strtod_l");
        symbol(&strtold_l, "__strtold_l");
        symbol(&strtold_l, "strtold_l");

        symbol(&wcscoll, "wcscoll");
        symbol(&wcscoll_l, "__wcscoll_l");
        symbol(&wcscoll_l, "wcscoll_l");
        symbol(&wcsxfrm, "wcsxfrm");
        symbol(&wcsxfrm_l, "__wcsxfrm_l");
        symbol(&wcsxfrm_l, "wcsxfrm_l");
    }
}

const c = struct {
    extern "c" fn getenv([*:0]const u8) ?[*:0]u8;
    extern "c" fn snprintf([*]u8, usize, [*:0]const u8, ...) c_int;
    extern "c" fn strtof(noalias [*:0]const u8, noalias ?*[*:0]u8) f32;
    extern "c" fn strtod(noalias [*:0]const u8, noalias ?*[*:0]u8) f64;
    extern "c" fn strtold(noalias [*:0]const u8, noalias ?*[*:0]u8) c_longdouble;
};

var lock: [1]c_int = .{0};
/// `fork` resets the locks that it finds through such pointers.
const lock_ptr: *[1]c_int = &lock;

// ------------------------------------------------------------------- From names to locales

pub const category_names = [LC.ALL][:0]const u8{ "LC_CTYPE", "LC_NUMERIC", "LC_TIME", "LC_COLLATE", "LC_MONETARY", "LC_MESSAGES" };

/// All locales that a program has asked for. They stay until it ends.
var known_maps: ?*const LocaleMap = null;

fn nonEmpty(variable: [*:0]const u8) ?[*:0]const u8 {
    const value = c.getenv(variable) orelse return null;
    return if (value[0] != 0) value else null;
}

/// `__get_locale`. The caller has the lock. An empty name asks for what the environment says.
fn findMap(category: usize, wanted: [*:0]const u8) ?*const LocaleMap {
    var name = wanted;
    if (name[0] == 0) {
        name = nonEmpty("LC_ALL") orelse
            nonEmpty(category_names[category]) orelse
            nonEmpty("LANG") orelse
            "C.UTF-8";
    }

    // The name becomes part of a path, so it must not lead to other places.
    var len: usize = 0;
    while (len < impl.name_max and name[len] != 0 and name[len] != '/') len += 1;
    if (name[0] == '.' or name[len] != 0) {
        name = "C.UTF-8";
        len = 7;
    }
    const text = name[0..len];

    if (std.mem.eql(u8, text, "C.UTF-8")) return if (category == LC.CTYPE) &impl.c_dot_utf8 else null;
    if (std.mem.eql(u8, text, "C") or std.mem.eql(u8, text, "POSIX")) return null;

    var known = known_maps;
    while (known) |map| : (known = map.next) {
        if (std.mem.eql(u8, text, mapName(map))) return map;
    }

    // Without a file the locale still has its name, which tells a program what messages to
    // translate itself.
    const file = loadMap(text);
    const memory = std.c.malloc(@sizeOf(LocaleMap)) orelse {
        if (file) |f| impl.unmapFile(f);
        // Only "C" and "POSIX" give null for LC_CTYPE.
        return if (category == LC.CTYPE) &impl.c_dot_utf8 else null;
    };
    const map: *LocaleMap = @ptrCast(@alignCast(memory));
    map.* = .{
        .map = if (file) |f| f.ptr else impl.c_dot_utf8.map,
        .map_size = if (file) |f| f.len else impl.c_dot_utf8.map_size,
        .name = @splat(0),
        .next = known_maps,
    };
    @memcpy(map.name[0..len], text);
    known_maps = map;
    return map;
}

fn loadMap(name: []const u8) ?[]align(4) const u8 {
    if (internal.__libc.secure != 0) return null;
    const path = c.getenv("MUSL_LOCPATH") orelse return null;
    var dirs = std.mem.splitScalar(u8, std.mem.span(path), ':');
    while (dirs.next()) |dir| {
        var buf: [256]u8 = undefined;
        if (dir.len + 1 + name.len + 1 > buf.len) continue;
        @memcpy(buf[0..dir.len], dir);
        buf[dir.len] = '/';
        @memcpy(buf[dir.len + 1 ..][0..name.len], name);
        buf[dir.len + 1 + name.len] = 0;
        if (impl.mapFile(@ptrCast(&buf))) |file| return file;
    }
    return null;
}

pub fn mapName(map: *const LocaleMap) [:0]const u8 {
    return std.mem.span(@as([*:0]const u8, @ptrCast(&map.name)));
}

/// "C" has no map.
fn categoryName(locale: *align(1) const Locale, category: usize) [:0]const u8 {
    return if (locale.cat[category]) |map| mapName(map) else "C";
}

var all_names: [LC.ALL * (impl.name_max + 1)]u8 = undefined;

fn setlocale(category: c_int, name: ?[*:0]const u8) callconv(.c) ?[*:0]const u8 {
    if (category < 0 or category > LC.ALL) return null;
    internal.__lock(&lock[0]);
    defer internal.__unlock(&lock[0]);

    const global = &internal.__libc.global_locale;
    if (category != LC.ALL) {
        const index: usize = @intCast(category);
        if (name) |n| global.cat[index] = findMap(index, n);
        return categoryName(global, index);
    }

    // The name of all categories is that of each, with semicolons in between. If one name is left
    // it goes for the rest.
    if (name) |names| {
        var new: Locale = undefined;
        var rest = names;
        var part: [impl.name_max:0]u8 = @splat(0);
        @memcpy(part[0..7], "C.UTF-8");
        for (&new.cat, 0..) |*map, i| {
            const len = lenUntil(rest, ';');
            if (len <= impl.name_max) {
                @memcpy(part[0..len], rest[0..len]);
                @as([*]u8, &part)[len] = 0;
                if (rest[len] != 0) rest += len + 1;
            }
            map.* = findMap(i, &part);
        }
        global.* = new;
    }

    var at: usize = 0;
    var same = true;
    for (0..LC.ALL) |i| {
        same = same and global.cat[i] == global.cat[0];
        const part = categoryName(global, i);
        @memcpy(all_names[at..][0..part.len], part);
        all_names[at + part.len] = ';';
        at += part.len + 1;
    }
    if (same) return categoryName(global, 0);
    all_names[at - 1] = 0;
    return @ptrCast(&all_names);
}

fn lenUntil(text: [*:0]const u8, end: u8) usize {
    var len: usize = 0;
    while (text[len] != 0 and text[len] != end) len += 1;
    return len;
}

// The locale of the environment, and the "C" locale with its encoding.
var default_locales_known = false;
var default_locale: Locale = .{};
var default_ctype_locale: Locale = .{};

fn isAllocated(locale: *align(1) const Locale) bool {
    for ([_]*const Locale{ &impl.c_locale, &impl.utf8_locale, &default_locale, &default_ctype_locale }) |own| {
        if (@intFromPtr(locale) == @intFromPtr(own)) return false;
    }
    return true;
}

fn newlocale(mask: c_int, name: [*:0]const u8, base: ?*Locale) callconv(.c) ?*Locale {
    internal.__lock(&lock[0]);
    defer internal.__unlock(&lock[0]);

    var new: Locale = undefined;
    for (&new.cat, 0..) |*map, i| {
        const wanted = mask & (@as(c_int, 1) << @intCast(i)) != 0;
        map.* = if (!wanted and base != null) base.?.cat[i] else findMap(i, if (wanted) name else "");
    }
    if (base) |old| if (isAllocated(old)) {
        old.* = new;
        return old;
    };

    // The usual ones need no memory, so a program can rely on getting them.
    if (!default_locales_known) {
        for (&default_locale.cat, 0..) |*map, i| map.* = findMap(i, "");
        default_ctype_locale.cat[LC.CTYPE] = default_locale.cat[LC.CTYPE];
        default_locales_known = true;
    }
    for ([_]*const Locale{ &impl.c_locale, &impl.utf8_locale, &default_locale, &default_ctype_locale }) |own| {
        if (std.mem.eql(?*const LocaleMap, &own.cat, &new.cat)) return @constCast(own);
    }
    return copyLocale(&new);
}

fn copyLocale(locale: *align(1) const Locale) ?*Locale {
    const memory = std.c.malloc(@sizeOf(Locale)) orelse return null;
    const copy: *Locale = @ptrCast(@alignCast(memory));
    copy.* = locale.*;
    return copy;
}

fn duplocale(locale: impl.Handle) callconv(.c) ?*Locale {
    return copyLocale(if (locale == impl.global_locale) &internal.__libc.global_locale else locale.?);
}

fn freelocale(locale: impl.Handle) callconv(.c) void {
    if (locale) |l| if (isAllocated(l)) std.c.free(@ptrCast(l));
}

fn uselocale(new: impl.Handle) callconv(.c) impl.Handle {
    const thread = internal.__pthread_self();
    const global = &internal.__libc.global_locale;
    const old = thread.locale;
    if (new) |locale| thread.locale = if (new == impl.global_locale) global else @as(*Locale, @alignCast(locale));
    return if (old == global) impl.global_locale else old;
}

// ------------------------------------------------------------------- What a locale says

/// `__lctrans`: the translation of a message of the library.
pub fn translate(msg: [*:0]const u8, map: ?*const LocaleMap) callconv(.c) [*:0]const u8 {
    const m = map orelse return msg;
    return mo.find(mo.fromMap(m), msg) orelse msg;
}

fn __lctrans_cur(msg: [*:0]const u8) callconv(.c) [*:0]const u8 {
    return translate(msg, impl.currentLocale().cat[LC.MESSAGES]);
}

const nl_item = c_int;
const codeset = 14;

const time_items = [_][:0]const u8{
    "Sun",         "Mon",      "Tue",       "Wed",         "Thu",      "Fri",        "Sat",
    "Sunday",      "Monday",   "Tuesday",   "Wednesday",   "Thursday", "Friday",     "Saturday",
    "Jan",         "Feb",      "Mar",       "Apr",         "May",      "Jun",        "Jul",
    "Aug",         "Sep",      "Oct",       "Nov",         "Dec",      "January",    "February",
    "March",       "April",    "May",       "June",        "July",     "August",     "September",
    "October",     "November", "December",  "AM",          "PM",       "%a %b %e %T %Y", "%m/%d/%y",
    "%H:%M:%S",    "%I:%M:%S %p", "",       "",            "%m/%d/%y", "0123456789", "%a %b %e %T %Y",
    "%H:%M:%S",
};

pub fn nl_langinfo_l(item: nl_item, locale: *align(1) const Locale) callconv(.c) [*:0]const u8 {
    if (item == codeset) return if (locale.cat[LC.CTYPE] != null) "UTF-8" else "ASCII";
    const number: u32 = @bitCast(item);
    const category = number >> 16;
    const index = number & 0xffff;
    if (index == 0xffff and category < LC.ALL) return categoryName(locale, category);

    const items: []const [:0]const u8 = switch (category) {
        LC.NUMERIC => return if (index == 0) "." else "",
        LC.TIME => &time_items,
        LC.MESSAGES => &.{ "^[yY]", "^[nN]", "yes", "no" },
        else => return "",
    };
    if (index >= items.len or items[index].len == 0) return "";
    return translate(items[index], locale.cat[category]);
}

fn nl_langinfo(item: nl_item) callconv(.c) [*:0]const u8 {
    return nl_langinfo_l(item, impl.currentLocale());
}

/// `struct lconv`
const Conventions = extern struct {
    decimal_point: [*:0]const u8 = ".",
    thousands_sep: [*:0]const u8 = "",
    grouping: [*:0]const u8 = "",
    int_curr_symbol: [*:0]const u8 = "",
    currency_symbol: [*:0]const u8 = "",
    mon_decimal_point: [*:0]const u8 = "",
    mon_thousands_sep: [*:0]const u8 = "",
    mon_grouping: [*:0]const u8 = "",
    positive_sign: [*:0]const u8 = "",
    negative_sign: [*:0]const u8 = "",
    /// From `int_frac_digits` to `int_n_sign_posn`. `CHAR_MAX` means that the locale says nothing.
    numbers: [14]c_char = @splat(std.math.maxInt(c_char)),
};
const conventions: Conventions = .{};

fn localeconv() callconv(.c) *const Conventions {
    return &conventions;
}

// ------------------------------------------------------------------- Text and numbers

fn strfmon(noalias s: [*]u8, n: usize, noalias fmt: [*:0]const u8, ...) callconv(.c) isize {
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return formatMoney(s[0..n], fmt, &ap);
}

fn strfmon_l(noalias s: [*]u8, n: usize, locale: *anyopaque, noalias fmt: [*:0]const u8, ...) callconv(.c) isize {
    _ = locale;
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return formatMoney(s[0..n], fmt, &ap);
}

fn readNumber(text: *[*:0]const u8) c_int {
    var value: c_int = 0;
    while (std.ascii.isDigit(text.*[0])) : (text.* += 1) value = value *% 10 +% (text.*[0] - '0');
    return value;
}

/// The locales have no rules for money, so most of the format changes nothing.
fn formatMoney(out: []u8, format: [*:0]const u8, ap: *std.lang.VaList) isize {
    var fmt = format;
    var at: usize = 0;
    while (at < out.len and fmt[0] != 0) {
        if (fmt[0] != '%' or fmt[1] == '%') {
            if (fmt[0] == '%') fmt += 1;
            out[at] = fmt[0];
            at += 1;
            fmt += 1;
            continue;
        }
        fmt += 1;
        var left = false;
        while (true) : (fmt += 1) switch (fmt[0]) {
            '=' => {
                if (fmt[1] != 0) fmt += 1;
            },
            '^', '(', '+', '!' => {},
            '-' => left = true,
            else => break,
        };
        const field_width = readNumber(&fmt);
        var left_digits: c_int = 0;
        var right_digits: c_int = 2;
        if (fmt[0] == '#') {
            fmt += 1;
            left_digits = readNumber(&fmt);
        }
        if (fmt[0] == '.') {
            fmt += 1;
            right_digits = readNumber(&fmt);
        }
        // `i` or `n`: the currency's international or local name, which is empty.
        if (fmt[0] != 0) fmt += 1;

        var width = left_digits +% 1 +% right_digits;
        if (!left and field_width > width) width = field_width;
        const value = @cVaArg(ap, f64);
        const len = c.snprintf(out[at..].ptr, out.len - at, "%*.*f", width, right_digits, value);
        if (len < 0 or len >= out.len - at) return sys.fail(.@"2BIG");
        at += @intCast(len);
    }
    return @intCast(at);
}

fn strtof_l(noalias s: [*:0]const u8, noalias end: ?*[*:0]u8, locale: ?*anyopaque) callconv(.c) f32 {
    _ = locale;
    return c.strtof(s, end);
}

fn strtod_l(noalias s: [*:0]const u8, noalias end: ?*[*:0]u8, locale: ?*anyopaque) callconv(.c) f64 {
    _ = locale;
    return c.strtod(s, end);
}

fn strtold_l(noalias s: [*:0]const u8, noalias end: ?*[*:0]u8, locale: ?*anyopaque) callconv(.c) c_longdouble {
    _ = locale;
    return c.strtold(s, end);
}

fn wcscoll(a: [*:0]const wchar_t, b: [*:0]const wchar_t) callconv(.c) c_int {
    var i: usize = 0;
    while (a[i] == b[i]) : (i += 1) if (a[i] == 0) return 0;
    return if (a[i] < b[i]) -1 else 1;
}

fn wcscoll_l(a: [*:0]const wchar_t, b: [*:0]const wchar_t, locale: ?*anyopaque) callconv(.c) c_int {
    _ = locale;
    return wcscoll(a, b);
}

fn wcsxfrm(noalias dest: [*]wchar_t, noalias src: [*:0]const wchar_t, n: usize) callconv(.c) usize {
    const len = std.mem.len(src);
    if (n != 0) {
        const fitting = @min(len, n - 1);
        @memcpy(dest[0..fitting], src[0..fitting]);
        dest[fitting] = 0;
    }
    return len;
}

fn wcsxfrm_l(noalias dest: [*]wchar_t, noalias src: [*:0]const wchar_t, n: usize, locale: ?*anyopaque) callconv(.c) usize {
    _ = locale;
    return wcsxfrm(dest, src, n);
}

test nl_langinfo_l {
    const info = struct {
        fn of(item: nl_item, locale: *const Locale) [:0]const u8 {
            return std.mem.span(nl_langinfo_l(item, locale));
        }
    }.of;
    const expect = std.testing.expectEqualStrings;
    try expect("ASCII", info(codeset, &impl.c_locale));
    try expect("UTF-8", info(codeset, &impl.utf8_locale));
    try expect("Sun", info(0x20000, &impl.c_locale));
    try expect("December", info(0x20025, &impl.c_locale));
    try expect("AM", info(0x20026, &impl.c_locale));
    try expect("%a %b %e %T %Y", info(0x20028, &impl.utf8_locale));
    try expect("0123456789", info(0x2002f, &impl.c_locale));
    try expect("%H:%M:%S", info(0x20031, &impl.c_locale));
    try expect("", info(0x20032, &impl.c_locale));
    try expect(".", info(0x10000, &impl.c_locale));
    try expect("^[nN]", info(0x50001, &impl.c_locale));
    try expect("C", info(0xffff, &impl.c_locale));
    try expect("C.UTF-8", info(0xffff, &impl.utf8_locale));
}
