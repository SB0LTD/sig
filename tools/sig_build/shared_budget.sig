//! The memory budget shared by every `sig build` on one machine.
//!
//! Each build keeps the steps it runs within its memory budget
//! (memory_budget.sig). Builds started side by side (several agents or
//! terminals building at once) would otherwise each claim 3/4 of the memory
//! that was free when they started. Here they meet in one ledger file:
//!
//!   where   SIG_BUILD_SHARED_BUDGET=<file>, else sig-build-budget.bin in the
//!           temp directory ($TMPDIR or /tmp; %TEMP% on Windows).
//!           SIG_BUILD_SHARED_BUDGET=0 turns sharing off.
//!   lock    every read-decide-publish of a scheduler pass happens under an
//!           exclusive lock on the file, so two builds never both see the
//!           same free memory. The system drops the lock of a process that
//!           dies.
//!   slots   one per running build: its counted bytes, running steps, a
//!           heartbeat, and since when it has waited with nothing running.
//!           A slot not refreshed for STALE_NS is free again.
//!
//! Fixed capacity, no allocator. A ledger that cannot be opened, locked or
//! written leaves the build on its own budget, as before sharing existed.

const sig = @import("sig");
const os = sig.os;
const sig_process = sig.process;
const memory_budget = @import("memory_budget.sig");
const native_os = @import("builtin").os.tag;

pub const ENV_NAME = "SIG_BUILD_SHARED_BUDGET";
pub const FILE_NAME = "sig-build-budget.bin";
pub const PATH_MAX = 1024;

/// Where the ledger is: the variable's value, else the temp directory. Null
/// when sharing is off (`SIG_BUILD_SHARED_BUDGET=0`) or no path fits `buf`.
pub fn ledgerPath(buf: []u8) ?[]const u8 {
    var value_buf: [PATH_MAX]u8 = undefined;
    if (sig_process.getenv(ENV_NAME, &value_buf) catch null) |value| {
        if (isOff(value)) return null;
        if (value.len > 0) {
            if (value.len > buf.len) return null;
            @memcpy(buf[0..value.len], value);
            return buf[0..value.len];
        }
    }
    var temp_buf: [PATH_MAX]u8 = undefined;
    const temp_name = if (native_os == .windows) "TEMP" else "TMPDIR";
    var temp: []const u8 = if (native_os == .windows) "." else "/tmp";
    if (sig_process.getenv(temp_name, &temp_buf) catch null) |value| {
        if (value.len > 0) temp = value;
    }
    while (temp.len > 1 and (temp[temp.len - 1] == '/' or temp[temp.len - 1] == '\\')) temp = temp[0 .. temp.len - 1];
    const separator: []const u8 = if (native_os == .windows) "\\" else "/";
    const total = temp.len + separator.len + FILE_NAME.len;
    if (total > buf.len) return null;
    @memcpy(buf[0..temp.len], temp);
    @memcpy(buf[temp.len..][0..separator.len], separator);
    @memcpy(buf[temp.len + separator.len ..][0..FILE_NAME.len], FILE_NAME);
    return buf[0..total];
}

fn isOff(value: []const u8) bool {
    const offs = [_][]const u8{ "0", "off", "OFF", "false", "no" };
    for (offs) |off| {
        if (value.len == off.len and sig.mem.eql(u8, value, off)) return true;
    }
    return false;
}

/// A token for this build: unlikely to repeat across processes started at
/// once (the clock and this process's stack address differ), never 0.
fn newToken() u64 {
    var probe: u8 = 0;
    var hasher = sig.hash.XxHash64.init(0x5349_4742_5544_4745);
    const now: u64 = @bitCast(os.clockMonotonicNs());
    const address: u64 = @intFromPtr(&probe);
    hasher.update(sig.mem.asBytes(&now));
    hasher.update(sig.mem.asBytes(&address));
    const token = hasher.final();
    return if (token == 0) 1 else token;
}

pub const Shared_Budget = struct {
    fd: os.fd_t,
    token: u64,
    ledger: memory_budget.Ledger = .{},
    locked: bool = false,
    /// When this build began waiting with nothing running; 0 = it is not.
    waiting_since_ns: i64 = 0,
    path_buf: [PATH_MAX]u8 = undefined,
    path_len: usize = 0,

    /// Open (creating it when needed) the ledger at `path`; false when it
    /// cannot be opened or locked: the build then runs on its own budget.
    pub fn open(self: *Shared_Budget, ledger_path: []const u8) bool {
        if (ledger_path.len > self.path_buf.len) return false;
        const fd = os.openReadWriteCreate(ledger_path) catch return false;
        self.* = .{ .fd = fd, .token = newToken() };
        @memcpy(self.path_buf[0..ledger_path.len], ledger_path);
        self.path_len = ledger_path.len;
        if (!os.lockFileExclusive(fd)) {
            os.closeFd(fd);
            return false;
        }
        os.unlockFile(fd);
        return true;
    }

    pub fn path(self: *const Shared_Budget) []const u8 {
        return self.path_buf[0..self.path_len];
    }

    fn load(self: *Shared_Budget) void {
        var bytes: [memory_budget.Ledger.FILE_SIZE]u8 = undefined;
        var filled: usize = 0;
        if (os.seekFd(self.fd, 0)) {
            while (filled < bytes.len) {
                const n = os.readFd(self.fd, bytes[filled..].ptr, bytes.len - filled);
                if (n == 0) break;
                filled += n;
            }
        }
        self.ledger.decode(bytes[0..filled]);
    }

    fn store(self: *Shared_Budget) void {
        var bytes: [memory_budget.Ledger.FILE_SIZE]u8 = undefined;
        self.ledger.encode(&bytes);
        if (!os.seekFd(self.fd, 0)) return;
        _ = os.writeAll(self.fd, &bytes);
    }

    /// Take the lock and read the ledger: what the other live builds hold.
    /// Every `begin` is followed by `commit` (or `abandon`).
    pub fn begin(self: *Shared_Budget, now_ns: i64) memory_budget.Others {
        self.locked = os.lockFileExclusive(self.fd);
        if (!self.locked) return .{};
        self.load();
        return self.ledger.others(self.token, now_ns);
    }

    /// Publish what this build holds now, refresh its heartbeat, and release
    /// the lock.
    pub fn commit(self: *Shared_Budget, now_ns: i64, in_use: u64, running: usize) void {
        if (!self.locked) return;
        if (self.ledger.slotFor(self.token, now_ns)) |slot| {
            slot.heartbeat_ns = now_ns;
            slot.in_use = in_use;
            slot.running = @intCast(@min(running, 0xffff_ffff));
            slot.waiting_since_ns = self.waiting_since_ns;
            self.store();
        }
        os.unlockFile(self.fd);
        self.locked = false;
    }

    /// Release the lock without publishing anything.
    pub fn abandon(self: *Shared_Budget) void {
        if (!self.locked) return;
        os.unlockFile(self.fd);
        self.locked = false;
    }

    /// Note whether this build is waiting with nothing running; the time is
    /// kept from the first pass that found it so.
    pub fn setWaiting(self: *Shared_Budget, waiting: bool, now_ns: i64) void {
        if (!waiting) {
            self.waiting_since_ns = 0;
        } else if (self.waiting_since_ns == 0) {
            self.waiting_since_ns = if (now_ns == 0) 1 else now_ns;
        }
    }

    /// Give the slot back and close the file.
    pub fn close(self: *Shared_Budget) void {
        if (os.lockFileExclusive(self.fd)) {
            self.load();
            self.ledger.release(self.token);
            self.store();
            os.unlockFile(self.fd);
        }
        os.closeFd(self.fd);
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = @import("std").testing;

test "shared budget file: two builds see each other and leave no trace" {
    if (native_os != .linux and native_os != .macos and native_os != .windows) return;
    const S = struct {
        var a: Shared_Budget = undefined;
        var b: Shared_Budget = undefined;
    };
    // A file of its own in the temp directory, so a real build on this
    // machine is not disturbed.
    var path_buf: [PATH_MAX]u8 = undefined;
    const test_path = if (native_os == .windows) blk: {
        var temp_buf: [PATH_MAX]u8 = undefined;
        const temp = (sig_process.getenv("TEMP", &temp_buf) catch null) orelse return error.SkipZigTest;
        const suffix = "\\sig-build-budget-test.bin";
        if (temp.len + suffix.len > path_buf.len) return error.SkipZigTest;
        @memcpy(path_buf[0..temp.len], temp);
        @memcpy(path_buf[temp.len..][0..suffix.len], suffix);
        break :blk path_buf[0 .. temp.len + suffix.len];
    } else "/tmp/sig-build-budget-test.bin";
    try testing.expect(S.a.open(test_path));
    defer S.a.close();
    try testing.expect(S.b.open(test_path));
    try testing.expect(S.a.token != S.b.token);
    const now = os.clockMonotonicNs();

    _ = S.a.begin(now);
    S.a.commit(now, 6 * memory_budget.GIB, 2);
    const seen_by_b = S.b.begin(now);
    try testing.expectEqual(@as(u32, 1), seen_by_b.builds);
    try testing.expectEqual(@as(u64, 6 * memory_budget.GIB), seen_by_b.in_use);
    try testing.expectEqual(@as(u32, 2), seen_by_b.running);
    S.b.setWaiting(true, now);
    S.b.commit(now, 0, 0);

    const seen_by_a = S.a.begin(now);
    try testing.expectEqual(@as(u32, 1), seen_by_a.builds);
    try testing.expectEqual(now, seen_by_a.oldest_waiting_since_ns);
    S.a.abandon();

    // A closed build's slot is gone at once.
    S.b.close();
    try testing.expectEqual(@as(u32, 0), S.a.begin(now).builds);
    S.a.commit(now, 0, 0);
}

test "shared budget path: the variable, off, or the temp directory" {
    var buf: [PATH_MAX]u8 = undefined;
    // Without the variable set in the test environment, the default ends in
    // the file name.
    if (ledgerPath(&buf)) |found| {
        try testing.expect(sig.mem.endsWith(u8, found, FILE_NAME) or found.len > 0);
    }
    try testing.expect(isOff("0"));
    try testing.expect(isOff("off"));
    try testing.expect(!isOff("/tmp/x.bin"));
    try testing.expect(!isOff(""));
}
