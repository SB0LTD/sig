//! `<dirent.h>` for Windows, with narrow and wide names, and `<ftw.h>`, which has a pair of functions
//! for each `struct stat`.
//!
//! The functions for directories that this replaces are in the public domain: DIRLIB by Matt J.
//! Weinstein, with work of Jeremy Bettis and Colin Peters. Those for trees are of mingw-w64.

const builtin = @import("builtin");
const std = @import("std");
const symbol = @import("../../c.sig").symbol;

const Narrow = Directory(u8);
const Wide = Directory(u16);

comptime {
    if (builtin.target.isMinGW()) {
        symbol(&Narrow.open, "opendir");
        symbol(&Narrow.read, "readdir");
        symbol(&Narrow.close, "closedir");
        symbol(&Narrow.rewind, "rewinddir");
        symbol(&Narrow.tell, "telldir");
        symbol(&Narrow.seek, "seekdir");

        symbol(&Wide.open, "_wopendir");
        symbol(&Wide.read, "_wreaddir");
        symbol(&Wide.close, "_wclosedir");
        symbol(&Wide.rewind, "_wrewinddir");
        symbol(&Wide.tell, "_wtelldir");
        symbol(&Wide.seek, "_wseekdir");

        symbol(&Walk32.ftw, "ftw32");
        symbol(&Walk32.nftw, "nftw32");
        symbol(&Walk32i64.ftw, "ftw32i64");
        symbol(&Walk32i64.nftw, "nftw32i64");
        symbol(&Walk64i32.ftw, "ftw64i32");
        symbol(&Walk64i32.nftw, "nftw64i32");
        symbol(&Walk64.ftw, "ftw64");
        symbol(&Walk64.nftw, "nftw64");
        // These are for objects that do not say how long their time_t is.
        const Default = if (is_64_bit) Walk64i32 else Walk32;
        symbol(&Default.ftw, "ftw");
        symbol(&Default.nftw, "nftw");
    }
}

const is_64_bit = @sizeOf(usize) == 8;

extern "c" fn _findclose(handle: isize) c_int;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

fn setErrno(code: std.c.E) void {
    std.c._errno().* = @backingInt(code);
}

/// What differs between narrow and wide names.
fn System(comptime Char: type) type {
    const Name = [*:0]const Char;
    return if (Char == u8) struct {
        extern "kernel32" fn GetFileAttributesA(path: Name) callconv(.winapi) u32;
        extern "c" fn _fullpath(buffer: ?[*]u8, path: Name, size: usize) ?[*:0]u8;
        extern "c" fn _findfirst32(pattern: Name, found: *Found(Char)) isize;
        extern "c" fn _findnext32(handle: isize, found: *Found(Char)) c_int;
        extern "c" fn _findfirst64i32(pattern: Name, found: *Found(Char)) isize;
        extern "c" fn _findnext64i32(handle: isize, found: *Found(Char)) c_int;

        const attributes = GetFileAttributesA;
        const fullPath = _fullpath;
        const findFirst = if (is_64_bit) _findfirst64i32 else _findfirst32;
        const findNext = if (is_64_bit) _findnext64i32 else _findnext32;
    } else struct {
        extern "kernel32" fn GetFileAttributesW(path: Name) callconv(.winapi) u32;
        extern "c" fn _wfullpath(buffer: ?[*]u16, path: Name, size: usize) ?[*:0]u16;
        extern "c" fn _wfindfirst32(pattern: Name, found: *Found(Char)) isize;
        extern "c" fn _wfindnext32(handle: isize, found: *Found(Char)) c_int;
        extern "c" fn _wfindfirst64i32(pattern: Name, found: *Found(Char)) isize;
        extern "c" fn _wfindnext64i32(handle: isize, found: *Found(Char)) c_int;

        const attributes = GetFileAttributesW;
        const fullPath = _wfullpath;
        const findFirst = if (is_64_bit) _wfindfirst64i32 else _wfindfirst32;
        const findNext = if (is_64_bit) _wfindnext64i32 else _wfindnext32;
    };
}

/// struct _finddata64i32_t, or _finddata32_t on processors of 32 bits, and the wide ones.
fn Found(comptime Char: type) type {
    const Seconds = if (is_64_bit) i64 else c_long;
    return extern struct {
        attributes: c_uint,
        created: Seconds,
        accessed: Seconds,
        written: Seconds,
        size: c_ulong,
        name: [260]Char,
    };
}

fn Directory(comptime Char: type) type {
    return struct {
        const system = System(Char);

        /// struct dirent and _wdirent
        const Entry = extern struct {
            /// The first two are always 0.
            inode: c_long,
            record_len: c_ushort,
            name_len: c_ushort,
            name: [260]Char,
        };

        /// DIR and _WDIR
        const Stream = extern struct {
            found: Found(Char),
            entry: Entry,
            /// Of the search, -1 without one.
            handle: isize,
            /// 0 before the first entry, then its number from 1, -1 after the last one.
            position: c_int,
            /// What to search for. The memory goes on after the struct.
            pattern: [1]Char,

            fn stop(stream: *Stream) void {
                if (stream.handle != -1) _ = _findclose(stream.handle);
                stream.handle = -1;
            }
        };

        fn open(maybe_path: ?[*:0]const Char) callconv(.c) ?*Stream {
            setErrno(.SUCCESS);
            const path = maybe_path orelse return fail(.FAULT);
            if (path[0] == 0) return fail(.NOTDIR);
            const attributes = system.attributes(path);
            if (attributes == 0xffff_ffff) return fail(.NOENT);
            if (attributes & 0x10 == 0) return fail(.NOTDIR);

            // The stream must survive a change of the current directory.
            var buffer: [260]Char = undefined;
            const full = std.mem.span(system.fullPath(&buffer, path, buffer.len) orelse return null);

            // There is one character in the struct; "\*" and the zero are three.
            const size = @sizeOf(Stream) + (full.len + 2) * @sizeOf(Char);
            const stream: *Stream = @ptrCast(@alignCast(std.c.malloc(size) orelse return fail(.NOMEM)));
            stream.handle = -1;
            stream.position = 0;
            stream.entry = .{ .inode = 0, .record_len = 0, .name_len = 0, .name = @splat(0) };

            const pattern: [*]Char = &stream.pattern;
            @memcpy(pattern[0..full.len], full);
            var len = full.len;
            if (len != 0 and full[len - 1] != '/' and full[len - 1] != '\\') {
                pattern[len] = '\\';
                len += 1;
            }
            pattern[len] = '*';
            pattern[len + 1] = 0;
            return stream;
        }

        fn fail(code: std.c.E) ?*Stream {
            setErrno(code);
            return null;
        }

        fn read(maybe_stream: ?*Stream) callconv(.c) ?*Entry {
            setErrno(.SUCCESS);
            const stream = maybe_stream orelse {
                setErrno(.FAULT);
                return null;
            };
            if (stream.position < 0) return null;
            if (stream.position == 0) {
                const pattern: [*]Char = &stream.pattern;
                stream.handle = system.findFirst(@ptrCast(pattern), &stream.found);
                if (stream.handle == -1) {
                    stream.position = -1;
                    return null;
                }
                stream.position = 1;
            } else if (system.findNext(stream.handle, &stream.found) != 0) {
                // The end is no error.
                const no_more_files = 18;
                if (GetLastError() == no_more_files) setErrno(.SUCCESS);
                stream.stop();
                stream.position = -1;
                return null;
            } else {
                stream.position += 1;
            }

            const name = std.mem.sliceTo(&stream.found.name, 0);
            const entry = &stream.entry;
            entry.name_len = @intCast(name.len);
            @memcpy(entry.name[0..name.len], name);
            if (name.len < entry.name.len) entry.name[name.len] = 0;
            return entry;
        }

        fn close(maybe_stream: ?*Stream) callconv(.c) c_int {
            setErrno(.SUCCESS);
            const stream = maybe_stream orelse {
                setErrno(.FAULT);
                return -1;
            };
            const result = if (stream.handle != -1) _findclose(stream.handle) else 0;
            std.c.free(stream);
            return result;
        }

        fn rewind(maybe_stream: ?*Stream) callconv(.c) void {
            setErrno(.SUCCESS);
            const stream = maybe_stream orelse return setErrno(.FAULT);
            stream.stop();
            stream.position = 0;
        }

        fn tell(maybe_stream: ?*Stream) callconv(.c) c_long {
            setErrno(.SUCCESS);
            const stream = maybe_stream orelse {
                setErrno(.FAULT);
                return -1;
            };
            return stream.position;
        }

        /// Goes to what `tell` returned by reading again from the start. The directory can have
        /// changed since.
        fn seek(maybe_stream: ?*Stream, position: c_long) callconv(.c) void {
            setErrno(.SUCCESS);
            const stream = maybe_stream orelse return setErrno(.FAULT);
            if (position < -1) return setErrno(.INVAL);
            if (position == -1) {
                stream.stop();
                stream.position = -1;
                return;
            }
            rewind(stream);
            while (stream.position < position) {
                if (read(stream) == null) break;
            }
        }
    };
}

/// struct _stat32, _stat32i64, _stat64i32, _stat64: they differ in the types of the size and the times.
fn Stat(comptime Size: type, comptime Seconds: type) type {
    return extern struct {
        device: c_uint,
        inode: c_ushort,
        mode: c_ushort,
        links: c_short,
        user: c_short,
        group: c_short,
        special_device: c_uint,
        size: Size,
        accessed: Seconds,
        written: Seconds,
        created: Seconds,
    };
}

const Stat32 = Stat(c_long, c_long);
const Stat32i64 = Stat(i64, c_long);
const Stat64i32 = Stat(c_long, i64);
const Stat64 = Stat(i64, i64);

extern "c" fn _stat32(path: [*:0]const u8, result: *Stat32) c_int;
extern "c" fn _stat32i64(path: [*:0]const u8, result: *Stat32i64) c_int;
extern "c" fn _stat64i32(path: [*:0]const u8, result: *Stat64i32) c_int;
extern "c" fn _stat64(path: [*:0]const u8, result: *Stat64) c_int;

const Walk32 = Walk(Stat32, _stat32);
const Walk32i64 = Walk(Stat32i64, _stat32i64);
const Walk64i32 = Walk(Stat64i32, _stat64i32);
const Walk64 = Walk(Stat64, _stat64);

/// struct FTW
const Place = extern struct {
    /// Where the last component of the path begins.
    base: c_int,
    level: c_int,
};

/// What the callback is told: FTW_F, FTW_D, FTW_DNR, FTW_NS, FTW_DP. Links are not known here.
const Kind = enum(c_int) { file = 0, directory = 1, unreadable = 2, unknown = 3, directory_after = 5 };

/// FTW_MOUNT, FTW_DEPTH and FTW_ACTIONRETVAL. FTW_PHYS and FTW_CHDIR change nothing.
const only_this_device = 2;
const directory_last = 8;
const callback_steers = 16;
/// FTW_SKIP_SUBTREE and FTW_SKIP_SIBLINGS, which the callback returns with `callback_steers`.
const skip_subtree = 2;
const skip_siblings = 3;

fn Walk(
    comptime Status: type,
    comptime getStatus: fn ([*:0]const u8, *Status) callconv(.c) c_int,
) type {
    return struct {
        const Walker = @This();
        const Visit = *const fn ([*:0]const u8, *const Status, Kind) callconv(.c) c_int;
        const VisitPlace = *const fn ([*:0]const u8, *const Status, Kind, *Place) callconv(.c) c_int;
        const Callback = union(enum) { plain: Visit, place: VisitPlace };

        /// A directory on the way from the top to the current one. When there are more of them than
        /// the caller allows descriptors, the rest of the names of the oldest one is read at once.
        const Open = struct {
            stream: ?*Narrow.Stream,
            /// Names with a zero after each, and one more at the end. From malloc.
            names: ?[*]u8 = null,
        };

        callback: Callback,
        flags: c_int,
        device: c_uint = 0,
        place: Place,
        /// The path, with a zero at the end. From malloc.
        path: [*]u8,
        path_size: usize,
        /// The directories whose streams are open, as a ring.
        open: []?*Open,
        next_open: usize = 0,

        fn ftw(path: [*:0]const u8, callback: Visit, descriptors: c_int) callconv(.c) c_int {
            return start(path, .{ .plain = callback }, descriptors, 0);
        }

        fn nftw(path: [*:0]const u8, callback: VisitPlace, descriptors: c_int, flags: c_int) callconv(.c) c_int {
            return start(path, .{ .place = callback }, descriptors, flags);
        }

        fn start(top: [*:0]const u8, callback: Callback, descriptors: c_int, flags: c_int) c_int {
            if (top[0] == 0) {
                setErrno(.NOENT);
                return -1;
            }
            const count: usize = @intCast(@max(descriptors, 1));
            const ring: [*]?*Open = @ptrCast(@alignCast(std.c.calloc(count, @sizeOf(?*Open)) orelse return -1));
            var len = std.mem.len(top);
            const size = @max(2 * len, 1024);
            const path: [*]u8 = @ptrCast(std.c.malloc(size) orelse {
                std.c.free(@ptrCast(ring));
                return -1;
            });
            @memcpy(path[0..len], top[0..len]);
            while (len > 1 and path[len - 1] == '/') len -= 1;
            path[len] = 0;
            var base = len;
            while (base > 0 and path[base - 1] != '/') base -= 1;

            var walker: Walker = .{
                .callback = callback,
                .flags = flags,
                .place = .{ .base = @intCast(base), .level = 0 },
                .path = path,
                .path_size = size,
                .open = ring[0..count],
            };
            var result = walker.walkTop();
            if (flags & callback_steers != 0 and (result == skip_subtree or result == skip_siblings)) result = 0;

            const saved = std.c._errno().*;
            std.c.free(walker.path);
            std.c.free(@ptrCast(ring));
            std.c._errno().* = saved;
            return result;
        }

        fn walkTop(walker: *Walker) c_int {
            var status: Status = undefined;
            if (getStatus(walker.pathZ(), &status) < 0) return -1;
            if (!isDirectory(&status)) return walker.visit(&status, .file);
            walker.device = status.device;
            return walker.walkDirectory(&status);
        }

        fn pathZ(walker: *const Walker) [*:0]const u8 {
            return @ptrCast(walker.path);
        }

        fn isDirectory(status: *const Status) bool {
            return status.mode & 0xf000 == 0x4000;
        }

        fn visit(walker: *Walker, status: *const Status, kind: Kind) c_int {
            return switch (walker.callback) {
                .plain => |callback| callback(walker.pathZ(), status, kind),
                .place => |callback| callback(walker.pathZ(), status, kind, &walker.place),
            };
        }

        /// Visits what has the given name in the current directory. Returns 0 to go on.
        fn walkEntry(walker: *Walker, name: []const u8) c_int {
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return 0;

            // Also for a slash after the name.
            const base: usize = @intCast(walker.place.base);
            const needed = base + name.len + 2;
            if (walker.path_size < needed) {
                walker.path = @ptrCast(std.c.realloc(walker.path, 2 * needed) orelse return -1);
                walker.path_size = 2 * needed;
            }
            @memcpy(walker.path[base..][0..name.len], name);
            walker.path[base + name.len] = 0;

            var status: Status = std.mem.zeroes(Status);
            var kind: Kind = .unknown;
            if (getStatus(walker.pathZ(), &status) == 0) {
                if (walker.flags & only_this_device != 0 and status.device != walker.device) return 0;
                kind = if (isDirectory(&status)) .directory else .file;
            } else {
                const code = std.c._errno().*;
                if (code != @backingInt(std.c.E.ACCES) and code != @backingInt(std.c.E.NOENT)) return -1;
            }
            const result = if (kind == .directory) walker.walkDirectory(&status) else walker.visit(&status, kind);
            return if (walker.flags & callback_steers != 0 and result == skip_subtree) 0 else result;
        }

        /// Visits the directory `path` and all that is in it.
        fn walkDirectory(walker: *Walker, status: *const Status) c_int {
            var directory: Open = undefined;
            if (!walker.openDirectory(&directory)) {
                if (std.c._errno().* != @backingInt(std.c.E.ACCES)) return -1;
                return walker.visit(status, .unreadable);
            }
            if (walker.flags & directory_last == 0) {
                const result = walker.visit(status, .directory);
                if (result != 0) {
                    walker.closeDirectory(&directory);
                    return result;
                }
            }

            const old_base = walker.place.base;
            const len = std.mem.len(walker.pathZ());
            var base = len;
            if (walker.path[len - 1] != '/') {
                walker.path[len] = '/';
                base += 1;
            }
            walker.place.base = @intCast(base);
            walker.place.level += 1;

            var result: c_int = 0;
            // The stream can be closed while an entry is visited.
            while (result == 0) {
                const entry = Narrow.read(directory.stream orelse break) orelse break;
                result = walker.walkEntry(std.mem.sliceTo(&entry.name, 0));
            }
            if (directory.stream != null) {
                walker.closeDirectory(&directory);
            } else if (directory.names) |names| {
                var rest: [*:0]const u8 = @ptrCast(names);
                while (result == 0 and rest[0] != 0) {
                    const name = std.mem.span(rest);
                    result = walker.walkEntry(name);
                    rest += name.len + 1;
                }
                const saved = std.c._errno().*;
                std.c.free(names);
                std.c._errno().* = saved;
            }
            if (walker.flags & callback_steers != 0 and result == skip_siblings) result = 0;

            walker.path[len] = 0;
            walker.place.level -= 1;
            walker.place.base = old_base;
            if (result == 0 and walker.flags & directory_last != 0) return walker.visit(status, .directory_after);
            return result;
        }

        /// Opens the directory `path`. Returns false with errno set if that fails.
        fn openDirectory(walker: *Walker, directory: *Open) bool {
            const slot = &walker.open[walker.next_open];
            if (slot.*) |oldest| {
                if (!readRest(oldest)) return false;
                slot.* = null;
            }
            directory.* = .{ .stream = Narrow.open(walker.pathZ()) orelse return false };
            slot.* = directory;
            walker.next_open = (walker.next_open + 1) % walker.open.len;
            return true;
        }

        fn closeDirectory(walker: *Walker, directory: *Open) void {
            const saved = std.c._errno().*;
            _ = Narrow.close(directory.stream);
            std.c._errno().* = saved;
            walker.next_open = (if (walker.next_open == 0) walker.open.len else walker.next_open) - 1;
            walker.open[walker.next_open] = null;
        }

        /// Reads the names that are left, and closes the stream.
        fn readRest(directory: *Open) bool {
            var size: usize = 1024;
            var names: [*]u8 = @ptrCast(std.c.malloc(size) orelse return false);
            var len: usize = 0;
            while (Narrow.read(directory.stream)) |entry| {
                const name = std.mem.sliceTo(&entry.name, 0);
                // With its zero and the last one.
                if (len + name.len + 2 > size) {
                    size *= 2;
                    names = @ptrCast(std.c.realloc(names, size) orelse {
                        const saved = std.c._errno().*;
                        std.c.free(names);
                        std.c._errno().* = saved;
                        return false;
                    });
                }
                @memcpy(names[len..][0..name.len], name);
                names[len + name.len] = 0;
                len += name.len + 1;
            }
            names[len] = 0;
            _ = Narrow.close(directory.stream);
            directory.* = .{ .stream = null, .names = names };
            return true;
        }
    };
}

test "layouts" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const expectEqual = std.testing.expectEqual;
    try expectEqual(268, @sizeOf(Narrow.Entry));
    try expectEqual(528, @sizeOf(Wide.Entry));
    try expectEqual(36, @sizeOf(Stat32));
    try expectEqual(48, @sizeOf(Stat32i64));
    try expectEqual(48, @sizeOf(Stat64i32));
    try expectEqual(56, @sizeOf(Stat64));
    try expectEqual(if (is_64_bit) 296 else 280, @sizeOf(Found(u8)));
}
