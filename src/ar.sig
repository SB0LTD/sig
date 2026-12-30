//! `sig ar`, `sig ranlib`, `sig lib` and `sig dlltool` without LLVM: the command lines of GNU ar and
//! ranlib, of Microsoft's librarian and of GNU dlltool, as far as build systems use them.

const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const fatal = std.process.fatal;
const warn = std.log.warn;
const path = std.fs.path;

const archive = @import("link/archive.sig");
const lib = archive.lib;
const def = @import("libs/mingw/def.sig");
const implib = @import("libs/mingw/implib.sig");

pub const have = archive.have;

const Tool = struct {
    arena: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,

    fn cwd(_: Tool) Io.Dir {
        return Io.Dir.cwd();
    }

    fn read(t: Tool, sub_path: []const u8) []const u8 {
        return t.cwd().readFileAlloc(t.io, sub_path, t.arena, .unlimited) catch |err|
            fatal("unable to read '{s}': {t}", .{ sub_path, err });
    }

    /// Replaces every `@FILE` with the arguments in that file.
    fn expand(t: Tool, args: []const []const u8) Allocator.Error![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        for (args) |arg| {
            if (arg.len > 1 and arg[0] == '@') {
                const text = t.read(arg[1..]);
                var it = try std.process.Args.IteratorGeneral(.{
                    .comments = true,
                    .single_quotes = true,
                }).init(t.arena, text);
                while (it.next()) |inner| try list.append(t.arena, inner);
            } else try list.append(t.arena, arg);
        }
        return list.items;
    }

    fn print(t: Tool, comptime format: []const u8, args: anytype) void {
        const text = t.arena.print(format, args) catch fatal("out of memory", .{});
        t.out(text);
    }

    fn out(t: Tool, bytes: []const u8) void {
        Io.File.stdout().writeStreamingAll(t.io, bytes) catch |err|
            fatal("unable to write to standard output: {t}", .{err});
    }
};

/// `args[0]` is the name of the tool.
pub fn main(
    arena: Allocator,
    io: Io,
    environ_map: *const std.process.Environ.Map,
    args: []const []const u8,
) Allocator.Error!u8 {
    comptime std.safety.assert(have);
    const t: Tool = .{ .arena = arena, .io = io, .environ_map = environ_map };
    const rest = try t.expand(args[1..]);
    const name = args[0];
    if (mem.eql(u8, name, "ar")) return ar(t, rest);
    if (mem.eql(u8, name, "ranlib")) return ranlib(t, rest);
    if (mem.eql(u8, name, "lib")) return librarian(t, rest);
    if (mem.eql(u8, name, "dlltool")) return dlltool(t, rest);
    unreachable;
}

/// An archive in memory, while it is changed.
const Contents = struct {
    items: std.ArrayList(archive.Item) = .empty,
    format: ?archive.Format = null,
    thin: bool = false,
    exists: bool = false,
    permissions: Io.File.Permissions = .default_file,

    fn load(t: Tool, sub_path: []const u8) Allocator.Error!Contents {
        var c: Contents = .{};
        const file = t.cwd().openFile(t.io, sub_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return c,
            else => |e| fatal("unable to open '{s}': {t}", .{ sub_path, e }),
        };
        c.exists = true;
        c.permissions = if (file.stat(t.io)) |st| st.permissions else |_| .default_file;
        file.close(t.io);
        const bytes = t.read(sub_path);
        // `ar` may be told to fill a file that a script has only created.
        if (bytes.len == 0) return c;
        if (lib.universal.is(bytes)) fatal("{s}: {s}", .{ sub_path, archive.describe(error.UniversalArchive) });
        var reader = lib.Reader.init(bytes) catch |err| fatal("{s}: {s}", .{ sub_path, archive.describe(err) });
        c.format = reader.format;
        c.thin = reader.thin;
        while (reader.next() catch |err| fatal("{s}: {s}", .{ sub_path, archive.describe(err) })) |m| {
            try c.items.append(t.arena, .{
                .name = m.name,
                .date = m.date,
                .uid = m.uid,
                .gid = m.gid,
                .mode = m.mode,
                .data = if (m.external) t.read(try fromArchive(t, sub_path, m.name)) else m.data,
            });
        }
        return c;
    }

    fn save(c: *const Contents, t: Tool, sub_path: []const u8, format: ?archive.Format, index: bool) Allocator.Error!void {
        const chosen = format orelse c.format orelse guessFormat(c.items.items);
        // Linkers want an index; without any object file there is nothing to put into it.
        const want_index = index and (chosen == .coff or chosen == .darwin or hasObjects(c.items.items));
        var failure: archive.Failure = .{};
        archive.save(t.arena, t.io, t.cwd(), sub_path, c.items.items, .{
            .format = chosen,
            .thin = c.thin,
            .index = want_index,
            .permissions = c.permissions,
        }, &failure) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            if (failure.member) |i|
                fatal("{s}: {s}: {s}", .{ sub_path, c.items.items[i].name, archive.describe(err) });
            fatal("unable to write '{s}': {s}", .{ sub_path, archive.describe(err) });
        };
    }
};

fn hasObjects(items: []const archive.Item) bool {
    for (items) |item| {
        // What cannot be read is refused by whoever makes the index.
        const kind = lib.symbols.kindOf(item.data) catch return true;
        if (kind != .other) return true;
    }
    return false;
}

fn guessFormat(items: []const archive.Item) archive.Format {
    for (items) |item| switch (lib.symbols.kindOf(item.data) catch continue) {
        .macho, .macho_universal => return .darwin,
        .coff, .coff_import => return .coff,
        .elf, .wasm => return .gnu,
        .other => {},
    };
    return archive.defaultFormat(&@import("builtin").target);
}

/// The path of a thin archive's member, for us.
fn fromArchive(t: Tool, archive_path: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (path.isAbsolute(name)) return name;
    const dir = path.dirname(archive_path) orelse return name;
    return path.join(t.arena, &.{ dir, name });
}

/// The path of a file as a thin archive names it.
fn toArchive(t: Tool, archive_path: []const u8, file: []const u8) Allocator.Error![]const u8 {
    if (path.isAbsolute(file)) return slashes(t, file);
    const cwd = std.sig.getResolvedCwd(t.io, t.arena) catch |err| fatal("unable to find the current directory: {t}", .{err});
    const dir = path.dirname(archive_path) orelse ".";
    return slashes(t, try path.relativeAlloc(t.arena, cwd, t.environ_map, dir, file));
}

fn slashes(t: Tool, file: []const u8) Allocator.Error![]const u8 {
    if (path.sep == '/') return file;
    const copy = try t.arena.dupe(u8, file);
    mem.replaceScalar(u8, copy, path.sep, '/');
    return copy;
}

const ar_usage =
    \\Usage: sig ar [options] [-]<operation>[modifiers] [relpos] [count] <archive> [files]
    \\       sig ar -M [<script]
    \\
    \\Operations:
    \\  d  delete members                  r  replace members, or add them
    \\  m  move members                    s  write the index
    \\  p  print members                   t  list members
    \\  q  append files                    x  extract members
    \\
    \\Modifiers:
    \\  a  after the member [relpos]       b, i  before it
    \\  c  no message about a new archive  D  dates and owners are 0 (default)
    \\  L  add the members of archives     N  the [count]th member of that name
    \\  o  keep dates when extracting      O  list offsets
    \\  P  compare whole paths             s, S  write an index (default), or none
    \\  T  thin archive                    u  only newer files
    \\  U  keep dates and modes            v  say what happens
    \\
    \\Options:
    \\  --format=<gnu|darwin|bsd|coff|default>   format of a new archive
    \\  --thin                                   same as T
    \\  --output=<dir>                           where to extract
    \\  @<file>                                  read more arguments from a file
    \\
;

const Ar = struct {
    t: Tool,
    format: ?archive.Format = null,
    thin: bool = false,
    output: []const u8 = "",
    operation: ?u8 = null,
    letters: std.EnumSet(Letter) = .empty,

    const Letter = enum { a, b, c, D, L, N, o, O, P, s, S, T, u, U, v };

    fn has(a: *const Ar, letter: Letter) bool {
        return a.letters.contains(letter);
    }

    fn parseLetters(a: *Ar, letters: []const u8) void {
        for (letters) |c| switch (c) {
            'd', 'm', 'p', 'q', 'r', 't', 'x' => {
                if (a.operation != null and a.operation.? != c) fatal("only one operation is possible; there are '{c}' and '{c}'", .{ a.operation.?, c });
                a.operation = c;
            },
            'i' => a.letters.insert(.b),
            'l', 'f' => {}, // without meaning, or for name lengths of long ago
            'V' => {
                a.t.print("sig ar {s}\n", .{@import("build_options").sig_version});
                std.process.exit(0);
            },
            else => {
                const letter = std.meta.stringToEnum(Letter, &.{c}) orelse fatal("unknown operation or modifier '{c}'\n{s}", .{ c, ar_usage });
                a.letters.insert(letter);
            },
        };
    }

    fn same(a: *const Ar, member: []const u8, file: []const u8) bool {
        if (a.has(.P)) return mem.eql(u8, member, file);
        return mem.eql(u8, path.basename(member), path.basename(file));
    }

    /// The first member with that name from `start` on.
    fn find(a: *const Ar, items: []const archive.Item, start: usize, name: []const u8) ?usize {
        for (items[start..], start..) |item, i| {
            if (a.same(item.name, name)) return i;
        }
        return null;
    }

    fn newItem(a: *const Ar, archive_path: []const u8, file: []const u8, thin: bool) Allocator.Error!archive.Item {
        var new: archive.Item = .{
            .name = if (thin)
                try toArchive(a.t, archive_path, file)
            else if (a.has(.P)) try slashes(a.t, file) else path.basename(file),
            .data = a.t.read(file),
        };
        if (a.has(.U) and !a.has(.D)) {
            const st = a.t.cwd().statFile(a.t.io, file, .{}) catch |err| fatal("unable to read '{s}': {t}", .{ file, err });
            new.date = @intCast(@max(0, st.mtime.toSeconds()));
            if (@hasDecl(Io.File.Permissions, "toMode")) new.mode = st.permissions.toMode();
        }
        return new;
    }

    /// The files to add; with `L` archives stand for their members.
    fn newItems(a: *const Ar, archive_path: []const u8, files: []const []const u8, thin: bool) Allocator.Error![]archive.Item {
        var list: std.ArrayList(archive.Item) = .empty;
        for (files) |file| {
            if (a.has(.L)) {
                const bytes = a.t.read(file);
                if (mem.startsWith(u8, bytes, lib.magic) or mem.startsWith(u8, bytes, lib.magic_thin)) {
                    const inner = try Contents.load(a.t, file);
                    if (thin and !inner.thin) fatal("a thin archive cannot refer to members of '{s}'", .{file});
                    for (inner.items.items) |member| {
                        var new = member;
                        if (inner.thin) {
                            const member_path = try fromArchive(a.t, file, member.name);
                            new.name = if (thin) try toArchive(a.t, archive_path, member_path) else path.basename(member_path);
                        }
                        try list.append(a.t.arena, new);
                    }
                    continue;
                }
            }
            try list.append(a.t.arena, try a.newItem(archive_path, file, thin));
        }
        return list.items;
    }

    fn position(a: *const Ar, items: []const archive.Item, relpos: ?[]const u8) usize {
        const name = relpos orelse return items.len;
        const i = a.find(items, 0, name) orelse fatal("'{s}' is not in the archive", .{name});
        return if (a.has(.a)) i + 1 else i;
    }
};

fn ar(t: Tool, args: []const []const u8) Allocator.Error!u8 {
    var a: Ar = .{ .t = t };
    var positional: std.ArrayList([]const u8) = .empty;
    var script = false;
    var have_letters = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (positional.items.len == 0 and mem.startsWith(u8, arg, "-")) {
            if (mem.eql(u8, arg, "-h") or mem.eql(u8, arg, "--help")) {
                t.out(ar_usage);
                return 0;
            } else if (mem.eql(u8, arg, "--version")) {
                t.print("sig ar {s}\n", .{@import("build_options").sig_version});
                return 0;
            } else if (mem.eql(u8, arg, "--")) {
                try positional.appendSlice(t.arena, args[i + 1 ..]);
                break;
            } else if (mem.eql(u8, arg, "-M")) {
                script = true;
            } else if (mem.eql(u8, arg, "--thin")) {
                a.thin = true;
            } else if (mem.eql(u8, arg, "--plugin")) {
                i += 1; // for link time optimization with other compilers
            } else if (mem.startsWith(u8, arg, "--plugin=") or mem.startsWith(u8, arg, "--rsp-quoting=")) {
                // likewise
            } else if (mem.cutPrefix(u8, arg, "--format=")) |name| {
                if (!mem.eql(u8, name, "default"))
                    a.format = std.meta.stringToEnum(archive.Format, name) orelse fatal("unsupported format '{s}'", .{name});
            } else if (mem.cutPrefix(u8, arg, "--output=")) |dir| {
                a.output = dir;
            } else if (mem.eql(u8, arg, "--output")) {
                i += 1;
                if (i == args.len) fatal("expected a directory after '--output'", .{});
                a.output = args[i];
            } else if (mem.startsWith(u8, arg, "--")) {
                fatal("unknown option '{s}'\n{s}", .{ arg, ar_usage });
            } else {
                a.parseLetters(arg[1..]);
                have_letters = true;
            }
        } else if (!have_letters and !script) {
            a.parseLetters(arg);
            have_letters = true;
        } else try positional.append(t.arena, arg);
    }
    if (script) return runScript(&a, positional.items);
    if (!have_letters) fatal("no operation\n{s}", .{ar_usage});
    if (a.has(.T)) a.thin = true;

    var rest: []const []const u8 = positional.items;
    var relpos: ?[]const u8 = null;
    if (a.has(.a) or a.has(.b)) {
        if (rest.len == 0) fatal("expected the name of a member", .{});
        relpos = rest[0];
        rest = rest[1..];
    }
    var count: usize = 1;
    if (a.has(.N)) {
        if (rest.len == 0) fatal("expected a count", .{});
        count = std.fmt.parseUnsigned(usize, rest[0], 10) catch 0;
        if (count == 0) fatal("invalid count '{s}'", .{rest[0]});
        rest = rest[1..];
    }
    if (rest.len == 0) fatal("expected the name of an archive\n{s}", .{ar_usage});
    const archive_path = rest[0];
    const names = rest[1..];

    var c = try Contents.load(t, archive_path);
    const operation = a.operation orelse op: {
        if (!a.has(.s)) fatal("no operation\n{s}", .{ar_usage});
        break :op 's';
    };
    if (!c.exists and operation != 'r' and operation != 'q') fatal("unable to open '{s}': file not found", .{archive_path});

    switch (operation) {
        't', 'p', 'x' => return look(&a, &c, archive_path, operation, names, count),
        'd' => {
            for (names) |name| {
                var at: usize = 0;
                var left = count;
                const found = while (a.find(c.items.items, at, name)) |j| {
                    left -= 1;
                    if (left == 0) break j;
                    at = j + 1;
                } else {
                    if (a.has(.v)) t.print("No member named '{s}'\n", .{name});
                    continue;
                };
                _ = c.items.orderedRemove(found);
                if (a.has(.v)) t.print("d - {s}\n", .{name});
            }
        },
        'm' => {
            var moved: std.ArrayList(archive.Item) = .empty;
            for (names) |name| {
                const j = a.find(c.items.items, 0, name) orelse fatal("'{s}' is not in the archive", .{name});
                try moved.append(t.arena, c.items.orderedRemove(j));
                if (a.has(.v)) t.print("m - {s}\n", .{name});
            }
            try c.items.insertSlice(t.arena, a.position(c.items.items, relpos), moved.items);
        },
        'r', 'q' => {
            if (!c.exists) {
                c.thin = a.thin;
                if (!a.has(.c)) warn("creating {s}", .{archive_path});
            } else if (c.items.items.len == 0) {
                c.thin = a.thin;
            } else if (a.thin and !c.thin) {
                fatal("'{s}' is not a thin archive", .{archive_path});
            }
            try add(&a, &c, archive_path, operation == 'r', relpos, names);
        },
        's' => {},
        else => unreachable,
    }
    try c.save(t, archive_path, a.format, !a.has(.S) or a.has(.s));
    return 0;
}

fn add(
    a: *const Ar,
    c: *Contents,
    archive_path: []const u8,
    replace: bool,
    relpos: ?[]const u8,
    files: []const []const u8,
) Allocator.Error!void {
    const t = a.t;
    const new_items = try a.newItems(archive_path, files, c.thin);
    if (!replace or a.has(.L)) {
        for (new_items) |new| if (a.has(.v)) t.print("a - {s}\n", .{new.name});
        try c.items.insertSlice(t.arena, a.position(c.items.items, relpos), new_items);
        return;
    }
    // Members that were there replace each other only once: `ar r x.a a.o dir/a.o` keeps both.
    var replaced: std.array_hash_map.Auto(usize, void) = .empty;
    var added: std.ArrayList(archive.Item) = .empty;
    for (new_items, files) |new, file| {
        const old = old: {
            var at: usize = 0;
            while (a.find(c.items.items, at, new.name)) |j| : (at = j + 1) {
                if (!replaced.contains(j)) break :old j;
            }
            if (a.has(.v)) t.print("a - {s}\n", .{new.name});
            try added.append(t.arena, new);
            continue;
        };
        if (a.has(.u)) {
            const st = t.cwd().statFile(t.io, file, .{}) catch |err| fatal("unable to read '{s}': {t}", .{ file, err });
            // In an archive without dates every file is newer.
            if (st.mtime.toSeconds() <= c.items.items[old].date) continue;
        }
        if (a.has(.v)) t.print("r - {s}\n", .{new.name});
        try replaced.put(t.arena, old, {});
        c.items.items[old] = new;
    }
    try c.items.insertSlice(t.arena, a.position(c.items.items, relpos), added.items);
}

/// Listing, printing and extracting.
fn look(
    a: *const Ar,
    c: *const Contents,
    archive_path: []const u8,
    operation: u8,
    names: []const []const u8,
    count: usize,
) Allocator.Error!u8 {
    const t = a.t;
    const items = c.items.items;
    var chosen: std.ArrayList(usize) = .empty;
    if (names.len == 0) {
        for (0..items.len) |i| try chosen.append(t.arena, i);
    }
    var status: u8 = 0;
    for (names) |name| {
        var found = false;
        var n: usize = 0;
        var at: usize = 0;
        while (a.find(items, at, name)) |i| : (at = i + 1) {
            n += 1;
            if (a.has(.N) and n != count) continue;
            try chosen.append(t.arena, i);
            found = true;
            if (a.has(.N)) break;
        }
        if (!found) {
            std.log.err("'{s}' is not in '{s}'", .{ name, archive_path });
            status = 1;
        }
    }

    var offsets: []u64 = &.{};
    if (operation == 't' and a.has(.O)) {
        var reader = lib.Reader.init(t.read(archive_path)) catch |err| fatal("{s}: {s}", .{ archive_path, archive.describe(err) });
        offsets = try t.arena.alloc(u64, items.len);
        for (offsets) |*offset| offset.* = (reader.next() catch unreachable).?.offset;
    }

    var listing: std.ArrayList(u8) = .empty;
    for (chosen.items) |i| {
        const item = items[i];
        switch (operation) {
            't' => {
                if (a.has(.v)) try listLong(t.arena, &listing, item);
                try listing.appendSlice(t.arena, item.name);
                if (offsets.len != 0) try listing.print(t.arena, " 0x{x}", .{offsets[i]});
                try listing.append(t.arena, '\n');
            },
            'p' => {
                if (a.has(.v)) t.print("\n<{s}>\n\n", .{item.name});
                t.out(item.data);
            },
            'x' => {
                const name = if (c.thin) path.basename(item.name) else item.name;
                // A name must not lead out of the directory.
                if (name.len == 0 or mem.eql(u8, name, ".") or mem.eql(u8, name, "..") or
                    mem.findAny(u8, name, "/\\:") != null)
                {
                    std.log.err("the member '{s}' is not extracted: its name is a path", .{name});
                    status = 1;
                    continue;
                }
                if (a.has(.v)) t.print("x - {s}\n", .{name});
                try extract(a, item, if (a.output.len == 0) name else try path.join(t.arena, &.{ a.output, name }));
            },
            else => unreachable,
        }
    }
    if (listing.items.len != 0) t.out(listing.items);
    return status;
}

fn extract(a: *const Ar, item: archive.Item, dest: []const u8) Allocator.Error!void {
    const t = a.t;
    const permissions: Io.File.Permissions = if (@hasDecl(Io.File.Permissions, "fromMode"))
        // Nobody can use a file without any permission; some archives have none.
        if (item.mode & 0o777 == 0) .default_file else .fromMode(@intCast(item.mode & 0o777))
    else
        .default_file;
    const file = t.cwd().createFile(t.io, dest, .{ .permissions = permissions }) catch |err|
        fatal("unable to create '{s}': {t}", .{ dest, err });
    defer file.close(t.io);
    file.writeStreamingAll(t.io, item.data) catch |err| fatal("unable to write '{s}': {t}", .{ dest, err });
    if (a.has(.o)) {
        const date: Io.Timestamp = .fromNanoseconds(@as(i96, item.date) * std.time.ns_per_s);
        file.setTimestamps(t.io, .{
            .access_timestamp = .init(date),
            .modify_timestamp = .init(date),
        }) catch |err| fatal("unable to set the date of '{s}': {t}", .{ dest, err });
    }
}

fn listLong(arena: Allocator, listing: *std.ArrayList(u8), item: archive.Item) Allocator.Error!void {
    var shift: u5 = 9;
    while (shift != 0) {
        shift -= 3;
        const bits = item.mode >> shift;
        try listing.appendSlice(arena, &.{
            if (bits & 4 != 0) 'r' else '-',
            if (bits & 2 != 0) 'w' else '-',
            if (bits & 1 != 0) 'x' else '-',
        });
    }
    const seconds: std.time.epoch.EpochSeconds = .{ .secs = @min(item.date, 253_402_300_799) }; // the end of the year 9999
    const day = seconds.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const time = seconds.getDaySeconds();
    const months = "JanFebMarAprMayJunJulAugSepOctNovDec";
    const m: usize = @as(usize, month.month.numeric()) - 1;
    try listing.print(arena, " {d}/{d} {d: >6} {s} {d: >2} {d:0>2}:{d:0>2} {d} ", .{
        item.uid,
        item.gid,
        item.data.len,
        months[3 * m ..][0..3],
        month.day_index + 1,
        time.getHoursIntoDay(),
        time.getMinutesIntoHour(),
        day.year,
    });
}

/// `ar -M`: a script for librarians, from standard input.
fn runScript(a: *Ar, files: []const []const u8) Allocator.Error!u8 {
    const t = a.t;
    if (files.len != 0) fatal("'-M' reads a script from standard input and takes no files", .{});
    var stdin = Io.File.stdin().readerStreaming(t.io, &.{});
    const text = stdin.interface.allocRemaining(t.arena, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => |e| fatal("unable to read the script: {t}", .{e}),
    };
    var open: ?struct { name: []const u8, contents: Contents } = null;
    var lines = mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const code = line[0 .. mem.findAny(u8, line, ";*") orelse line.len];
        var words = mem.tokenizeAny(u8, code, " \t,()");
        const command = words.next() orelse continue;
        const is = std.ascii.eqlIgnoreCase;
        if (is(command, "end")) break;
        if (is(command, "create") or is(command, "createthin") or is(command, "open")) {
            const name = words.next() orelse fatal("script: '{s}' needs a file name", .{command});
            open = .{
                .name = name,
                .contents = if (is(command, "open")) try .load(t, name) else .{ .thin = is(command, "createthin") },
            };
            if (is(command, "open") and !open.?.contents.exists) fatal("unable to open '{s}': file not found", .{name});
            continue;
        }
        const current = if (open) |*o| o else fatal("script: '{s}' without an open archive", .{command});
        const c = &current.contents;
        if (is(command, "addmod")) {
            while (words.next()) |file| try c.items.append(t.arena, try a.newItem(current.name, file, c.thin));
        } else if (is(command, "addlib")) {
            const file = words.next() orelse fatal("script: '{s}' needs a file name", .{command});
            var adder = a.*;
            adder.letters.insert(.L);
            var wanted: std.array_hash_map.String(void) = .empty;
            while (words.next()) |name| try wanted.put(t.arena, name, {});
            for (try adder.newItems(current.name, &.{file}, c.thin)) |new| {
                if (wanted.count() == 0 or wanted.contains(new.name)) try c.items.append(t.arena, new);
            }
        } else if (is(command, "delete")) {
            while (words.next()) |name| {
                const i = a.find(c.items.items, 0, name) orelse fatal("script: '{s}' is not in the archive", .{name});
                _ = c.items.orderedRemove(i);
            }
        } else if (is(command, "list")) {
            for (c.items.items) |item| t.print("{s}\n", .{item.name});
        } else if (is(command, "save")) {
            try c.save(t, current.name, a.format, !a.has(.S));
        } else fatal("script: unsupported command '{s}'", .{command});
    }
    return 0;
}

fn ranlib(t: Tool, args: []const []const u8) Allocator.Error!u8 {
    const usage =
        \\Usage: sig ranlib [-D] [-U] <archive>...
        \\
        \\Writes the index of static libraries. Dates in it are always 0 (-D).
        \\
    ;
    var n: usize = 0;
    for (args) |arg| {
        if (mem.eql(u8, arg, "-h") or mem.eql(u8, arg, "--help")) {
            t.out(usage);
            return 0;
        } else if (mem.eql(u8, arg, "-v") or mem.eql(u8, arg, "-V") or mem.eql(u8, arg, "--version")) {
            t.print("sig ranlib {s}\n", .{@import("build_options").sig_version});
            return 0;
        } else if (mem.eql(u8, arg, "-D") or mem.eql(u8, arg, "-U") or mem.eql(u8, arg, "-DU") or
            mem.eql(u8, arg, "-t") or mem.eql(u8, arg, "-c") or
            mem.eql(u8, arg, "-no_warning_for_no_symbols"))
        {
            continue;
        } else if (mem.startsWith(u8, arg, "-")) {
            fatal("unknown option '{s}'\n{s}", .{ arg, usage });
        }
        n += 1;
        const c = try Contents.load(t, arg);
        if (!c.exists) fatal("unable to open '{s}': file not found", .{arg});
        try c.save(t, arg, null, true);
    }
    if (n == 0) fatal("expected the name of an archive\n{s}", .{usage});
    return 0;
}

const Machine = std.coff.IMAGE.FILE.MACHINE;

const lib_usage =
    \\Usage: sig lib [options] <files>...
    \\
    \\  /OUT:<file>       the library to write; default: the first file with .lib
    \\  /DEF:<file>       write an import library for this module definition
    \\  /NAME:<name>      the DLL's name, if the definition has none
    \\  /MACHINE:<X64|X86|ARM|ARM64|ARM64EC|ARM64X>
    \\  /LIST             list the members of the library
    \\  /EXTRACT:<name>   write this member to /OUT
    \\  /REMOVE:<name>    leave this member out
    \\  /NOLOGO, /VERBOSE, /WX, /IGNORE:<n>, /LTCG, /SUBSYSTEM:<s>, /ERRORREPORT:<s>  without effect
    \\
;

fn librarian(t: Tool, args: []const []const u8) Allocator.Error!u8 {
    var out: ?[]const u8 = null;
    var def_file: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var machine: ?Machine = null;
    var list = false;
    var extract_name: ?[]const u8 = null;
    var remove: std.ArrayList([]const u8) = .empty;
    var search: std.ArrayList([]const u8) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    args: for (args) |arg| {
        if (arg.len > 1 and (arg[0] == '/' or arg[0] == '-')) {
            const colon = mem.findScalar(u8, arg, ':') orelse arg.len;
            const option = arg[1..colon];
            const value = if (colon == arg.len) "" else arg[colon + 1 ..];
            const is = std.ascii.eqlIgnoreCase;
            for ([_][]const u8{ "nologo", "verbose", "wx", "ignore", "ltcg", "subsystem", "errorreport", "nodefaultlib", "brepro" }) |ignored| {
                if (is(option, ignored) or (is(ignored, "wx") and is(option, "wx-"))) continue :args;
            }
            if (is(option, "?") or is(option, "help")) {
                t.out(lib_usage);
                return 0;
            } else if (is(option, "out")) {
                out = value;
                continue;
            } else if (is(option, "def")) {
                def_file = value;
                continue;
            } else if (is(option, "name")) {
                name = value;
                continue;
            } else if (is(option, "machine")) {
                machine = parseMachine(value);
                continue;
            } else if (is(option, "libpath")) {
                try search.append(t.arena, value);
                continue;
            } else if (is(option, "list")) {
                list = true;
                continue;
            } else if (is(option, "extract")) {
                extract_name = value;
                continue;
            } else if (is(option, "remove")) {
                try remove.append(t.arena, value);
                continue;
            }
            // `/` also starts a path on most systems.
            if (arg[0] == '-' or path.sep != '/') fatal("unknown option '{s}'\n{s}", .{ arg, lib_usage });
        }
        try files.append(t.arena, arg);
    }

    if (def_file) |file| {
        if (files.items.len != 0) fatal("'/DEF' together with object files is not supported", .{});
        const m = machine orelse fatal("'/DEF' needs '/MACHINE'", .{});
        if (m == .I386) fatal("'/DEF' for X86 is not supported; use 'sig dlltool -m i386'", .{});
        return importLibrary(t, .{
            .def_file = file,
            .out = out orelse try withExtension(t, file, ".lib"),
            .name = name,
            .name_wins = false,
            .machine = m,
            .kill_at = false,
        });
    }
    if (files.items.len == 0) {
        t.out(lib_usage);
        return 0;
    }

    var c: Contents = .{ .format = .coff };
    for (files.items) |file| {
        const found = found: {
            t.cwd().access(t.io, file, .{}) catch {
                for (search.items) |dir| {
                    const candidate = try path.join(t.arena, &.{ dir, file });
                    t.cwd().access(t.io, candidate, .{}) catch continue;
                    break :found candidate;
                }
            };
            break :found file;
        };
        const bytes = t.read(found);
        if (mem.startsWith(u8, bytes, lib.magic) or mem.startsWith(u8, bytes, lib.magic_thin)) {
            const inner = try Contents.load(t, found);
            try c.items.appendSlice(t.arena, inner.items.items);
        } else {
            try c.items.append(t.arena, .{ .name = path.basename(found), .data = bytes });
        }
    }
    for (remove.items) |unwanted| {
        const i = for (c.items.items, 0..) |item, i| {
            if (sameMember(item.name, unwanted)) break i;
        } else fatal("'{s}' is not in the library", .{unwanted});
        _ = c.items.orderedRemove(i);
    }
    if (list) {
        for (c.items.items) |item| t.print("{s}\n", .{item.name});
        return 0;
    }
    if (extract_name) |wanted| {
        const item = for (c.items.items) |item| {
            if (sameMember(item.name, wanted)) break item;
        } else fatal("'{s}' is not in the library", .{wanted});
        const dest = out orelse path.basename(wanted);
        t.cwd().writeFile(t.io, .{ .sub_path = dest, .data = item.data }) catch |err|
            fatal("unable to write '{s}': {t}", .{ dest, err });
        return 0;
    }

    const asked = machine != null;
    for (c.items.items) |item| {
        const m = machineOf(item.data) orelse continue;
        const wanted = machine orelse {
            machine = m;
            continue;
        };
        // An ARM64EC program takes ARM64EC and x86-64 code, and its library may serve ARM64, too.
        if (isEc(wanted) or isEc(m)) {
            if (m != .AMD64 and m != .ARM64 and !isEc(m)) fatal("'{s}' is for {t}, the library is for ARM64EC", .{ item.name, m });
            if (!isEc(wanted)) {
                if (wanted != .AMD64 and wanted != .ARM64) fatal("'{s}' is for {t}, the library is for {t}", .{ item.name, m, wanted });
                if (asked) fatal("'{s}' is for {t}, the library is for {t}", .{ item.name, m, wanted });
                machine = m;
            }
            continue;
        }
        if (m != wanted) fatal("'{s}' is for {t}, the library is for {t}", .{ item.name, m, wanted });
    }
    try c.save(t, out orelse try withExtension(t, files.items[0], ".lib"), .coff, true);
    return 0;
}

fn sameMember(a: []const u8, b: []const u8) bool {
    return mem.eql(u8, a, b) or mem.eql(u8, path.basename(a), path.basename(b));
}

fn withExtension(t: Tool, file: []const u8, extension: []const u8) Allocator.Error![]const u8 {
    return t.arena.print("{s}{s}", .{ file[0 .. file.len - path.extension(file).len], extension });
}

fn machineOf(data: []const u8) ?Machine {
    return @fromBackingInt(lib.symbols.coffMachine(data) orelse return null);
}

fn isEc(machine: Machine) bool {
    return machine == .ARM64EC or machine == .ARM64X;
}

fn parseMachine(name: []const u8) Machine {
    const is = std.ascii.eqlIgnoreCase;
    if (is(name, "x64") or is(name, "amd64") or is(name, "i386:x86-64")) return .AMD64;
    if (is(name, "x86") or is(name, "i386")) return .I386;
    if (is(name, "arm64")) return .ARM64;
    if (is(name, "arm")) return .ARMNT;
    if (is(name, "arm64ec")) return .ARM64EC;
    if (is(name, "arm64x")) return .ARM64X;
    fatal("unknown machine '{s}'", .{name});
}

const dlltool_usage =
    \\Usage: sig dlltool -d <file.def> -l <file.lib> [options]
    \\
    \\  -d, --input-def <file>     the module definition to read
    \\  -l, --output-lib <file>    the import library to write
    \\  -D, --dllname <name>       the DLL's name; default: LIBRARY in the definition
    \\  -m, --machine <machine>    i386:x86-64 (default), i386, arm64 or arm
    \\  -k, --kill-at              the DLL's names have no @<n>
    \\  -S, --as <x>, -f, --as-flags <x>, -t, --temp-prefix <x>   without effect
    \\
;

fn dlltool(t: Tool, args: []const []const u8) Allocator.Error!u8 {
    var def_file: ?[]const u8 = null;
    var out: ?[]const u8 = null;
    var name: ?[]const u8 = null;
    var machine: Machine = switch (@import("builtin").cpu.arch) {
        .aarch64 => .ARM64,
        else => .AMD64,
    };
    var kill_at = false;
    var no_underscore = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const long = mem.startsWith(u8, arg, "--");
        const equal = if (long) mem.findScalar(u8, arg, '=') else null;
        const option = if (equal) |at| arg[0..at] else if (!long and arg.len > 2 and arg[0] == '-') arg[0..2] else arg;
        const is = struct {
            fn either(a: []const u8, short: []const u8, other: []const u8) bool {
                return mem.eql(u8, a, short) or mem.eql(u8, a, other);
            }
        }.either;
        if (is(option, "-h", "--help")) {
            t.out(dlltool_usage);
            return 0;
        } else if (is(option, "-V", "--version")) {
            t.print("sig dlltool {s}\n", .{@import("build_options").sig_version});
            return 0;
        } else if (is(option, "-k", "--kill-at")) {
            kill_at = true;
            continue;
        } else if (mem.eql(u8, option, "--no-leading-underscore")) {
            no_underscore = true;
            continue;
        } else if (is(option, "-v", "--verbose") or is(option, "-n", "--nodelete")) {
            continue;
        }
        const target: enum { def, out, name, machine, nothing } =
            if (is(option, "-d", "--input-def"))
                .def
            else if (is(option, "-l", "--output-lib"))
                .out
            else if (is(option, "-D", "--dllname"))
                .name
            else if (is(option, "-m", "--machine"))
                .machine
            else if (is(option, "-S", "--as") or is(option, "-f", "--as-flags") or is(option, "-t", "--temp-prefix"))
                .nothing
            else
                fatal("unsupported option '{s}'\n{s}", .{ arg, dlltool_usage });
        const value = if (equal) |at|
            arg[at + 1 ..]
        else if (option.len != arg.len)
            arg[2..]
        else value: {
            i += 1;
            if (i == args.len) fatal("expected a value after '{s}'", .{arg});
            break :value args[i];
        };
        switch (target) {
            .def => def_file = value,
            .out => out = value,
            .name => name = value,
            .machine => machine = parseMachine(value),
            .nothing => {},
        }
    }
    if (no_underscore and machine == .I386) fatal("'--no-leading-underscore' is not supported", .{});
    return importLibrary(t, .{
        .def_file = def_file orelse fatal("no module definition\n{s}", .{dlltool_usage}),
        .out = out orelse fatal("no output file\n{s}", .{dlltool_usage}),
        .name = name,
        .name_wins = true,
        .machine = machine,
        .kill_at = kill_at,
    });
}

fn importLibrary(t: Tool, o: struct {
    def_file: []const u8,
    out: []const u8,
    name: ?[]const u8,
    /// `name` rather than the one in the definition.
    name_wins: bool,
    machine: Machine,
    kill_at: bool,
}) Allocator.Error!u8 {
    if (isEc(o.machine)) fatal("import libraries for ARM64EC are not supported", .{});
    const source = t.cwd().readFileAllocOptions(t.io, o.def_file, t.arena, .unlimited, .of(u8), 0) catch |err|
        fatal("unable to read '{s}': {t}", .{ o.def_file, err });
    var diagnostics: def.Diagnostics = undefined;
    var module_def = def.parse(t.arena, source, o.machine, .mingw, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseError => {
            var message: Io.Writer.Allocating = .init(t.arena);
            diagnostics.writeMsg(&message.writer, source) catch return error.OutOfMemory;
            const line = 1 + mem.countScalar(u8, source[0..@min(diagnostics.token.start, source.len)], '\n');
            fatal("{s}:{d}: {s}", .{ o.def_file, line, message.written() });
        },
    };
    if (o.name) |name| {
        if (o.name_wins or module_def.name == null) module_def.name = name;
    }
    if (module_def.name == null) fatal("'{s}' does not name the DLL", .{o.def_file});
    module_def.fixupForImportLibrary(o.machine, o.kill_at);

    const members = implib.getMembers(t.arena, module_def, o.machine) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => |e| fatal("unable to make the import library: {t}", .{e}),
    };
    var atomic = t.cwd().createFileAtomic(t.io, o.out, .{ .make_path = true, .replace = true }) catch |err|
        fatal("unable to create '{s}': {t}", .{ o.out, err });
    defer atomic.deinit(t.io);
    var buffer: [16 * 1024]u8 = undefined;
    var file_writer = atomic.file.writer(t.io, &buffer);
    implib.writeCoffArchive(t.arena, &file_writer.interface, members) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.TooManyMembers => fatal("too many exports for one import library", .{}),
        error.WriteFailed => fatal("unable to write '{s}': {t}", .{ o.out, file_writer.err.? }),
    };
    atomic.replace(t.io) catch |err| fatal("unable to write '{s}': {t}", .{ o.out, err });
    return 0;
}
