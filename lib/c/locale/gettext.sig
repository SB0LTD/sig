//! GNU's `gettext`: messages in the language of the locale, from files of a program.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const impl = @import("impl.sig");
const mo = @import("mo.sig");
const LC = impl.LC;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&bindtextdomain, "bindtextdomain");
        symbol(&bind_textdomain_codeset, "bind_textdomain_codeset");
        symbol(&textdomain, "textdomain");
        symbol(&dcngettext, "dcngettext");
        symbol(&dcgettext, "dcgettext");
        symbol(&dngettext, "dngettext");
        symbol(&dgettext, "dgettext");
        symbol(&gettext, "gettext");
        symbol(&ngettext, "ngettext");
        impl.strongSymbol(&lock_ptr, "__gettext_lockptr");
    }
}

const name_max = 255;
const path_max = 4096;

/// That the files of a domain are in a directory. The newest for a domain is active. They stay
/// until the program ends, as they are read without the lock.
const Binding = extern struct {
    next: ?*Binding,
    dir_len: usize,
    active: c_int,
    domain: [name_max + 1]u8,
    /// `dir_len` bytes and a zero are at this place and behind.
    dir: [1]u8,

    fn dirName(binding: *Binding) [*:0]u8 {
        return @ptrCast(&binding.dir);
    }

    fn domainName(binding: *const Binding) [*:0]const u8 {
        return @ptrCast(&binding.domain);
    }

    fn first() ?*Binding {
        return @ptrCast(@alignCast(internal.loadPtr(&bindings)));
    }

    fn find(domain: [*:0]const u8) ?*Binding {
        var binding = first();
        while (binding) |b| : (binding = b.next) {
            if (internal.a_load(&b.active) != 0 and internal.sameText(b.domainName(), domain)) return b;
        }
        return null;
    }
};

var bindings: ?*anyopaque = null;
var lock: [1]c_int = .{0};
/// `fork` resets the locks that it finds through such pointers.
const lock_ptr: *[1]c_int = &lock;

/// The length up to `max`.
fn lenWithin(text: [*:0]const u8, max: usize) usize {
    var len: usize = 0;
    while (len < max and text[len] != 0) len += 1;
    return len;
}

fn bindtextdomain(maybe_domain: ?[*:0]const u8, maybe_dir: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    const domain = maybe_domain orelse return null;
    const dir = maybe_dir orelse return if (Binding.find(domain)) |b| b.dirName() else null;
    const domain_len = lenWithin(domain, name_max + 1);
    const dir_len = lenWithin(dir, path_max);
    if (domain_len > name_max or dir_len >= path_max) {
        _ = internal.fail(.INVAL);
        return null;
    }

    internal.__lock(&lock[0]);
    defer internal.__unlock(&lock[0]);

    var known = Binding.first();
    while (known) |b| : (known = b.next) {
        if (internal.sameText(b.domainName(), domain) and internal.sameText(b.dirName(), dir)) break;
    }
    const binding = known orelse new: {
        const memory = std.c.malloc(@sizeOf(Binding) + dir_len) orelse return null;
        const b: *Binding = @ptrCast(@alignCast(memory));
        b.* = .{
            .next = Binding.first(),
            .dir_len = dir_len,
            .active = 0,
            .domain = @splat(0),
            .dir = undefined,
        };
        @memcpy(b.domain[0..domain_len], domain[0..domain_len]);
        @memcpy(b.dirName()[0 .. dir_len + 1], dir[0 .. dir_len + 1]);
        _ = internal.a_cas_p(&bindings, internal.loadPtr(&bindings), b);
        break :new b;
    };
    internal.a_store(&binding.active, 1);
    var other = Binding.first();
    while (other) |b| : (other = b.next) {
        if (b != binding and internal.sameText(b.domainName(), domain)) internal.a_store(&b.active, 0);
    }
    return binding.dirName();
}

fn bind_textdomain_codeset(domain: ?[*:0]const u8, maybe_codeset: ?[*:0]const u8) callconv(.c) ?[*:0]u8 {
    _ = domain;
    const codeset = maybe_codeset orelse return null;
    if (!std.ascii.eqlIgnoreCase(std.mem.span(codeset), "UTF-8")) _ = internal.fail(.INVAL);
    return null;
}

var current_domain: ?*[name_max + 1]u8 = null;

fn currentDomain() [*:0]const u8 {
    return if (current_domain) |domain| @ptrCast(domain) else "messages";
}

fn textdomain(maybe_domain: ?[*:0]const u8) callconv(.c) ?[*:0]const u8 {
    const domain = maybe_domain orelse return currentDomain();
    const len = lenWithin(domain, name_max + 1);
    if (len > name_max) {
        _ = internal.fail(.INVAL);
        return null;
    }
    if (current_domain == null) {
        current_domain = @ptrCast(std.c.malloc(name_max + 1) orelse return null);
    }
    // The program may give the pointer that it got from here.
    @memmove(current_domain.?[0 .. len + 1], domain[0 .. len + 1]);
    return currentDomain();
}

/// A file with messages, for a binding, a locale and a category.
const Catalog = struct {
    next: ?*Catalog,
    binding: *Binding,
    map: *const impl.LocaleMap,
    category: usize,
    file: []align(4) const u8,
    plural_rule: [*:0]const u8,
    plurals: c_ulong,
};

var catalogs: ?*anyopaque = null;

fn findCatalog(binding: *Binding, map: *const impl.LocaleMap, category: usize) ?*Catalog {
    var known: ?*Catalog = @ptrCast(@alignCast(internal.loadPtr(&catalogs)));
    while (known) |k| : (known = k.next) {
        if (k.binding == binding and k.map == map and k.category == category) return k;
    }

    const file = openCatalog(binding, map, category) orelse return null;
    const catalog: *Catalog = @ptrCast(@alignCast(std.c.malloc(@sizeOf(Catalog)) orelse {
        impl.unmapFile(file);
        return null;
    }));
    catalog.* = .{
        .next = null,
        .binding = binding,
        .map = map,
        .category = category,
        .file = file,
        .plural_rule = "n!=1;",
        .plurals = 2,
    };
    // The translation of the empty message has lines like those of a mail's header.
    if (mo.find(file, "")) |header| readRule(catalog, header);

    while (true) {
        const head = internal.loadPtr(&catalogs);
        catalog.next = @ptrCast(@alignCast(head));
        if (internal.a_cas_p(&catalogs, head, catalog) == head) return catalog;
    }
}

/// Tries the name of the locale, without its encoding, and then without the part behind `@`,
/// without that behind `_`, and without both.
fn openCatalog(binding: *Binding, map: *const impl.LocaleMap, category: usize) ?[]align(4) const u8 {
    const name = std.mem.span(@as([*:0]const u8, @ptrCast(&map.name)));
    const at = std.mem.findScalar(u8, name, '@') orelse name.len;
    const modifier = name[at..];
    const full = name[0 .. std.mem.findScalar(u8, name[0..at], '.') orelse at];
    const language = full[0 .. std.mem.findScalar(u8, full, '_') orelse full.len];

    const category_name = @import("../locale.sig").category_names[category];
    const dir = binding.dirName()[0..binding.dir_len];
    const domain = std.mem.span(binding.domainName());
    for ([_][2][]const u8{ .{ full, modifier }, .{ full, "" }, .{ language, modifier }, .{ language, "" } }, 0..) |parts, i| {
        if (i % 2 == 1 and modifier.len == 0) continue;
        if (i >= 2 and language.len == full.len) break;
        var path: [path_max:0]u8 = undefined;
        var len: usize = 0;
        for ([_][]const u8{ dir, "/", parts[0], parts[1], "/", category_name, "/", domain, ".mo" }) |part| {
            if (part.len > path_max - len) return null;
            @memcpy(path[len..][0..part.len], part);
            len += part.len;
        }
        path[len] = 0;
        if (impl.mapFile(@ptrCast(&path))) |file| return file;
    }
    return null;
}

fn readRule(catalog: *Catalog, header: [:0]const u8) void {
    var lines = std.mem.splitScalar(u8, header, '\n');
    while (lines.next()) |line| {
        const fields = std.mem.cutPrefix(u8, line, "Plural-Forms:") orelse continue;
        var rest = std.mem.trimStart(u8, fields, &std.ascii.whitespace);
        if (std.mem.cutPrefix(u8, rest, "nplurals=")) |digits| {
            catalog.plurals = 0;
            for (digits) |digit| {
                if (!std.ascii.isDigit(digit)) break;
                catalog.plurals = catalog.plurals *| 10 +| (digit - '0');
            }
        }
        rest = rest[(std.mem.findScalar(u8, rest, ';') orelse return) + 1 ..];
        rest = std.mem.trimStart(u8, rest, &std.ascii.whitespace);
        // The rule ends with a semicolon, and the header with a zero.
        if (std.mem.cutPrefix(u8, rest, "plural=")) |rule| catalog.plural_rule = @ptrCast(rule.ptr);
        return;
    }
}

fn dcngettext(
    domain: ?[*:0]const u8,
    msg: ?[*:0]const u8,
    msg_plural: ?[*:0]const u8,
    n: c_ulong,
    category: c_int,
) callconv(.c) ?[*:0]const u8 {
    const old_errno = internal.getErrno();
    defer internal.setErrno(old_errno);
    return findMessage(domain orelse currentDomain(), msg, msg_plural != null, n, category) orelse
        if (n == 1) msg else msg_plural;
}

fn findMessage(domain: [*:0]const u8, msg: ?[*:0]const u8, with_plurals: bool, n: c_ulong, category: c_int) ?[*:0]const u8 {
    if (msg == null or category < 0 or category >= LC.ALL) return null;
    const binding = Binding.find(domain) orelse return null;
    const index: usize = @intCast(category);
    const map = impl.currentLocale().cat[index] orelse return null;
    const catalog = findCatalog(binding, map, index) orelse return null;

    const texts = mo.find(catalog.file, msg.?) orelse return null;
    if (!with_plurals or catalog.plurals == 0) return texts;

    const plural = mo.plural(catalog.plural_rule, n) orelse return null;
    if (plural >= catalog.plurals) return null;
    var rest = texts;
    for (0..plural) |_| {
        const end = std.mem.findScalar(u8, rest, 0) orelse return null;
        rest = rest[end + 1 ..];
    }
    return rest;
}

fn dcgettext(domain: ?[*:0]const u8, msg: ?[*:0]const u8, category: c_int) callconv(.c) ?[*:0]const u8 {
    return dcngettext(domain, msg, null, 1, category);
}

fn dngettext(domain: ?[*:0]const u8, msg: ?[*:0]const u8, msg_plural: ?[*:0]const u8, n: c_ulong) callconv(.c) ?[*:0]const u8 {
    return dcngettext(domain, msg, msg_plural, n, LC.MESSAGES);
}

fn dgettext(domain: ?[*:0]const u8, msg: ?[*:0]const u8) callconv(.c) ?[*:0]const u8 {
    return dcngettext(domain, msg, null, 1, LC.MESSAGES);
}

fn gettext(msg: ?[*:0]const u8) callconv(.c) ?[*:0]const u8 {
    return dcngettext(null, msg, null, 1, LC.MESSAGES);
}

fn ngettext(msg: ?[*:0]const u8, msg_plural: ?[*:0]const u8, n: c_ulong) callconv(.c) ?[*:0]const u8 {
    return dcngettext(null, msg, msg_plural, n, LC.MESSAGES);
}

test readRule {
    var catalog: Catalog = undefined;
    readRule(&catalog, "Language: ru\nPlural-Forms: nplurals=3; plural=n==1 ? 0 : 2;\nX: y\n");
    try std.testing.expectEqual(3, catalog.plurals);
    try std.testing.expectEqual(2, mo.plural(catalog.plural_rule, 7).?);
}
