//! The `exec` functions and waiting for children.

const builtin = @import("builtin");
const arch = builtin.cpu.arch;
const std = @import("std");

const symbol = @import("../../c.sig").symbol;
const internal = @import("../internal.sig");
const sys = @import("../sys/call.sig");
const env = @import("../env.sig");
const no = internal.no;

comptime {
    if (builtin.target.isMuslLibC()) {
        symbol(&execv, "execv");
        symbol(&execvp, "execvp");
        symbol(&__execvpe, "__execvpe");
        symbol(&__execvpe, "execvpe");
        symbol(&execl, "execl");
        symbol(&execlp, "execlp");
        symbol(&execle, "execle");
        symbol(&fexecve, "fexecve");
        symbol(&wait, "wait");
        symbol(&waitpid, "waitpid");
        symbol(&waitid, "waitid");
    }
}

pub const SIGCHLD = if (arch.isMips()) 18 else 17;
/// Of `argv` and `envp`.
pub const Args = ?[*:null]const ?[*:0]const u8;
extern "c" fn execve(path: [*:0]const u8, argv: Args, envp: Args) c_int;

fn execv(path: [*:0]const u8, argv: Args) callconv(.c) c_int {
    return execve(path, argv, env.__environ);
}
fn execvp(file: [*:0]const u8, argv: Args) callconv(.c) c_int {
    return __execvpe(file, argv, env.__environ);
}

pub fn __execvpe(file: [*:0]const u8, argv: Args, envp: Args) callconv(.c) c_int {
    const PATH_MAX = 4096;
    const NAME_MAX = 255;
    internal.setErrno(no(.NOENT));
    if (file[0] == 0) return -1;
    var k: usize = 0;
    while (file[k] != 0) : (k += 1) if (file[k] == '/') return execve(file, argv, envp);
    if (k > NAME_MAX) return internal.fail(.NAMETOOLONG);

    var rest: [*:0]const u8 = env.getenv("PATH") orelse "/usr/local/bin:/bin:/usr/bin";
    var seen_eacces = false;
    while (true) {
        var len: usize = 0;
        while (rest[len] != 0 and rest[len] != ':') len += 1;
        // One that is too long cannot be there.
        if (len < PATH_MAX) {
            var buf: [PATH_MAX + NAME_MAX + 2]u8 = undefined;
            @memcpy(buf[0..len], rest[0..len]);
            // An empty one is the current directory.
            var at = len;
            if (len != 0) {
                buf[at] = '/';
                at += 1;
            }
            @memcpy(buf[at..][0..k], file[0..k]);
            buf[at + k] = 0;
            _ = execve(@ptrCast(&buf), argv, envp);
            const e = internal.getErrno();
            if (e == no(.ACCES)) seen_eacces = true else if (e != no(.NOENT) and e != no(.NOTDIR)) return -1;
        }
        if (rest[len] == 0) break;
        rest += len + 1;
    }
    if (seen_eacces) internal.setErrno(no(.ACCES));
    return -1;
}

const String = ?[*:0]const u8;

/// Makes an array of the arguments and calls `then` with it. C does it on the stack, however many
/// there are. This one takes memory from the system if there are more than usual.
fn withList(first: String, ap: *std.lang.VaList, count: usize, path: [*:0]const u8, comptime then: fn ([*:0]const u8, Args, Args) c_int, comptime has_env: bool) c_int {
    var few: [256]String = undefined;
    const size = (count + 1) * @sizeOf(String);
    var list: [*]String = &few;
    if (count >= few.len) list = @ptrCast(@alignCast(internal.mapMemory(size, true) orelse return internal.fail(.NOMEM)));
    list[0] = first;
    for (1..count + 1) |i| list[i] = @cVaArg(ap, String);
    const envp: Args = if (has_env) @cVaArg(ap, Args) else env.__environ;
    const r = then(path, @ptrCast(list), envp);
    if (count >= few.len) {
        const e = internal.getErrno();
        internal.unmapMemory(@ptrCast(list), size);
        internal.setErrno(e);
    }
    return r;
}
/// How many there are before the null, with the first.
fn countList(ap: *std.lang.VaList) usize {
    var count: usize = 1;
    while (@cVaArg(ap, String) != null) count += 1;
    return count;
}
fn plain(path: [*:0]const u8, argv: Args, envp: Args) c_int {
    return execve(path, argv, envp);
}
fn searched(path: [*:0]const u8, argv: Args, envp: Args) c_int {
    return __execvpe(path, argv, envp);
}

fn execl(path: [*:0]const u8, first: String, ...) callconv(.c) c_int {
    var counting = @cVaStart();
    const count = countList(&counting);
    @cVaEnd(&counting);
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return withList(first, &ap, count, path, plain, false);
}
fn execlp(file: [*:0]const u8, first: String, ...) callconv(.c) c_int {
    var counting = @cVaStart();
    const count = countList(&counting);
    @cVaEnd(&counting);
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return withList(first, &ap, count, file, searched, false);
}
fn execle(path: [*:0]const u8, first: String, ...) callconv(.c) c_int {
    var counting = @cVaStart();
    const count = countList(&counting);
    @cVaEnd(&counting);
    var ap = @cVaStart();
    defer @cVaEnd(&ap);
    return withList(first, &ap, count, path, plain, true);
}

fn fexecve(fd: c_int, argv: Args, envp: Args) callconv(.c) c_int {
    const AT_EMPTY_PATH = 0x1000;
    const r = internal.__syscall(.execveat, .{ fd, "", argv, envp, AT_EMPTY_PATH });
    if (r != internal.neg(.NOSYS)) return @intCast(internal.ret(r));
    var buf: [32]u8 = undefined;
    internal.__procfdname(&buf, @bitCast(fd));
    _ = execve(@ptrCast(&buf), argv, envp);
    if (internal.getErrno() == no(.NOENT)) internal.setErrno(no(.BADF));
    return -1;
}

// --------------------------------------------------------------------------------- Waiting

fn wait(status: ?*c_int) callconv(.c) c_int {
    return waitpid(-1, status, 0);
}
pub fn waitpid(pid: c_int, status: ?*c_int, options: c_int) callconv(.c) c_int {
    const r = if (comptime sys.has("wait4"))
        internal.syscall_cp_raw(.wait4, .{ pid, status, options, null })
    else
        internal.__emulate_wait4(pid, status, options, null, 1);
    return @intCast(internal.ret(r));
}
fn waitid(kind: c_int, id: c_uint, info: ?*anyopaque, options: c_int) callconv(.c) c_int {
    return @intCast(internal.syscall_cp(.waitid, .{ kind, id, info, options, null }));
}
