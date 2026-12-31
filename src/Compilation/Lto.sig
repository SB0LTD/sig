//! `-flto` without LLVM: what the parts of one compilation tell each other.
//!
//! 1. Every C and C++ file is compiled once, only to see what others may copy (`.sig_lto`).
//! 2. Sig's functions wait for that (`c`), and when all of them are known, C waits for those that are
//!    exported (`sig`).
//! 3. C is compiled again, and code is made for Sig, each with the other's functions.
//!
//! C's second part waits for semantic analysis, and the linker takes nothing of Sig before C is done.
//! So analysis must never wait for the linker as long as C waits: `count` gives up before the
//! linker's queue is full. How many tasks there are does not depend on time, and the result neither.

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Path = std.Build.Cache.Path;

const Lto = @This();

/// Tasks for the linker that analysis may leave before C stops waiting.
pub const room = 1 << 17;

c_ready: Io.Event = .unset,
c: []const u8 = "",
sig_ready: Io.Event = .unset,
sig: []const u8 = "",
queued: std.atomic.Value(usize) = .init(0),

pub fn deinit(x: *Lto, gpa: Allocator) void {
    gpa.free(x.c);
    gpa.free(x.sig);
}

/// Another task for the linker, whose queue has `size` places.
pub fn count(x: *Lto, io: Io, size: usize) void {
    if (x.queued.fetchAdd(1, .monotonic) + 2 >= size) x.sig_ready.set(io);
}

/// Takes the packages of Sig's functions, unless nobody waits for them any more.
pub fn give(x: *Lto, gpa: Allocator, io: Io, packages: []const u8) void {
    if (x.sig_ready.isSet()) return gpa.free(packages);
    x.sig = packages;
    x.sig_ready.set(io);
}

/// The packages in files of the command line. An archive's member counts only where it is certain that
/// the linker takes this one: nothing else that is linked has its functions too.
pub const Inputs = struct {
    gpa: Allocator,
    io: Io,
    format: std.Target.ObjectFormat,
    /// Of objects: always part of the program.
    bytes: std.ArrayList(u8) = .empty,
    /// Of members of archives, which are part of it when somebody names them.
    archived: std.ArrayList(u8) = .empty,
    /// How often each name is defined.
    defined: std.StringHashMapUnmanaged(u32) = .empty,
    names: std.heap.ArenaAllocator,
    /// Something cannot be read, or has names nobody knows: archives are left alone.
    unsure: bool = false,
    archives: std.ArrayList([]const u8) = .empty,

    const packages = @import("../cfront/packages.sig");
    const lib = @import("../link/archive.sig").lib;
    const have = @import("../link/archive.sig").have;

    pub fn deinit(x: *Inputs) void {
        x.bytes.deinit(x.gpa);
        x.archived.deinit(x.gpa);
        x.defined.deinit(x.gpa);
        for (x.archives.items) |a| x.gpa.free(a);
        x.archives.deinit(x.gpa);
        x.names.deinit();
    }
    pub fn object(x: *Inputs, path: Path) Allocator.Error!void {
        const data = x.read(path) orelse return;
        defer x.gpa.free(data);
        const mark = x.bytes.items.len;
        packages.collect(x.gpa, &x.bytes, data, x.format) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => x.bytes.items.len = mark,
        };
        try x.define(data);
    }
    pub fn archive(x: *Inputs, path: Path) Allocator.Error!void {
        const data = x.read(path) orelse return;
        errdefer x.gpa.free(data);
        try x.archives.append(x.gpa, data);
    }
    fn read(x: *Inputs, path: Path) ?[]const u8 {
        return path.root_dir.handle.readFileAlloc(x.io, path.sub_path, x.gpa, .unlimited) catch {
            x.unsure = true;
            return null;
        };
    }
    fn define(x: *Inputs, data: []const u8) Allocator.Error!void {
        if (comptime !have) {
            x.unsure = true;
            return;
        } else {
            var it: lib.symbols.Iterator = lib.symbols.Iterator.init(data) catch {
                x.unsure = true;
                return;
            };
            while (it.next() catch {
                x.unsure = true;
                return;
            }) |n| {
                // Names in parts are those of import libraries.
                if (n.prefix.len + n.middle.len + n.rest.len != 0) continue;
                const e = try x.defined.getOrPut(x.gpa, n.name);
                if (!e.found_existing) {
                    e.key_ptr.* = try x.names.allocator().dupe(u8, n.name);
                    e.value_ptr.* = 0;
                }
                e.value_ptr.* += 1;
            }
        }
    }
    /// Once all files are there.
    pub fn finish(x: *Inputs) Allocator.Error!void {
        if (comptime !have) return;
        if (comptime have) {
            for (x.archives.items) |data| try x.members(data, .names);
            if (x.unsure) return;
            for (x.archives.items) |data| try x.members(data, .packages);
        }
    }
    fn members(x: *Inputs, data: []const u8, what: enum { names, packages }) Allocator.Error!void {
        var r = lib.Reader.init(data) catch {
            x.unsure = true;
            return;
        };
        while (r.next() catch {
            x.unsure = true;
            return;
        }) |m| {
            if (m.external) {
                x.unsure = true;
                return;
            }
            switch (what) {
                .names => try x.define(m.data),
                .packages => {
                    const mark = x.archived.items.len;
                    packages.collect(x.gpa, &x.archived, m.data, x.format) catch |e| switch (e) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Invalid => x.archived.items.len = mark,
                    };
                    if (x.archived.items.len != mark and !x.isAlone(x.archived.items[mark..])) x.archived.items.len = mark;
                },
            }
        }
    }
    /// Whether each function of these packages is defined once in all that is linked.
    fn isAlone(x: *const Inputs, bytes: []const u8) bool {
        const lto = @import("sig_opt").lto;
        var in: lto.In = .{ .bytes = bytes };
        while (lto.Package.next(&in) catch return false) |p| {
            // Another pass for the names: functions say only which symbol they are.
            var r = lto.Reader.init(p) catch return false;
            const start = r;
            while (r.symbol() catch return false) |_| {}
            while (r.function() catch return false) |f| {
                var q = start;
                var k: u32 = 0;
                const name = while (q.symbol() catch return false) |s| : (k += 1) {
                    if (k == f.symbol) break s.name;
                } else return false;
                if (x.defined.get(name) != 1) return false;
            }
        }
        return true;
    }
};
