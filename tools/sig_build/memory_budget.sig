//! A memory budget for steps that run in parallel.
//!
//! `sig build` runs up to `-j` steps at once. A compile can peak at several
//! gigabytes, so four of them together can exhaust a 16 GB machine. The
//! scheduler therefore keeps the sum of the running steps' peak-memory
//! estimates within a budget:
//!
//!   budget    `--maxrss`, else `SIG_BUILD_MAXRSS`, else 3/4 of the memory
//!             available when the build starts (`resolveBudget`)
//!   estimate  per step: declared in build.sig, else the peak measured the
//!             last time the same step ran, else the project default, else a
//!             built-in default for steps that run the compiler (`estimate`)
//!   admission a step starts when its estimate fits next to the running ones,
//!             and always when nothing is running (`Admission`)
//!
//! This file is the pure part: no threads, no processes. The scheduler in
//! main.sig feeds it and the tests below drive it through a simulated build.
//! Fixed capacity, no allocator.

const sig = @import("sig");
const sig_io = sig.io;
const sig_mem = sig.mem;

pub const KIB: u64 = 1024;
pub const MIB: u64 = 1024 * KIB;
pub const GIB: u64 = 1024 * MIB;

/// Estimate for a step that runs the compiler when nothing better is known.
pub const DEFAULT_COMPILER_STEP_BYTES: u64 = 2 * GIB;

/// The default budget is this fraction of the memory available at start. The
/// rest is headroom for the build host, the file cache the compilers fill, and
/// estimates that turn out low.
pub const DEFAULT_BUDGET_NUMERATOR = 3;
pub const DEFAULT_BUDGET_DENOMINATOR = 4;

/// A measured peak is raised by 1/8 before it is used as an estimate: the same
/// step on changed sources rarely needs exactly what it needed last time.
pub const MEASURED_MARGIN_DIVISOR = 8;

// ── Sizes ───────────────────────────────────────────────────────────────────

/// Parse a byte count: decimal digits and an optional binary suffix K, M, G or
/// T (also written KB, KiB, ...; case does not matter). "0" is zero. Null for
/// anything else, including a number that does not fit 64 bits.
pub fn parseByteSize(text: []const u8) ?u64 {
    var digits: usize = 0;
    var value: u64 = 0;
    while (digits < text.len and text[digits] >= '0' and text[digits] <= '9') : (digits += 1) {
        const scaled = @mulWithOverflow(value, @as(u64, 10));
        if (scaled[1] != 0) return null;
        const added = @addWithOverflow(scaled[0], @as(u64, text[digits] - '0'));
        if (added[1] != 0) return null;
        value = added[0];
    }
    if (digits == 0) return null;
    var suffix = text[digits..];
    if (suffix.len == 0) return value;
    const unit: u64 = switch (suffix[0]) {
        'k', 'K' => KIB,
        'm', 'M' => MIB,
        'g', 'G' => GIB,
        't', 'T' => 1024 * GIB,
        else => return null,
    };
    suffix = suffix[1..];
    if (suffix.len > 0 and (suffix[0] == 'i' or suffix[0] == 'I')) suffix = suffix[1..];
    if (suffix.len > 0 and (suffix[0] == 'b' or suffix[0] == 'B')) suffix = suffix[1..];
    if (suffix.len != 0) return null;
    const product = @mulWithOverflow(value, unit);
    if (product[1] != 0) return null;
    return product[0];
}

/// Bytes rounded up to whole mebibytes, for messages.
pub fn toMib(bytes: u64) u64 {
    return bytes / MIB + @intFromBool(bytes % MIB != 0);
}

// ── Budget ──────────────────────────────────────────────────────────────────

pub const Budget_Source = enum {
    /// `--maxrss <n>`.
    flag,
    /// `SIG_BUILD_MAXRSS`.
    environment,
    /// 3/4 of the memory available when the build started.
    available_memory,
    /// No limit was given and the system did not report available memory.
    unknown_memory,
};

pub const Budget = struct {
    /// Bytes the running steps' estimates may add up to; 0 = no limit. With a
    /// shared budget, the steps of every build on the machine count against it.
    limit: u64,
    source: Budget_Source,
    /// Memory available when the build started; 0 when unknown.
    available: u64,
    /// What the other builds on the machine held when this one started (a
    /// shared budget only).
    others_at_start: u64 = 0,
};

/// The default budget of a build that shares the machine: memory the other
/// builds' steps already hold is not available now but is part of what all of
/// them share, so it is added back before taking 3/4. A budget given by flag
/// or environment is used as given.
pub fn resolveSharedBudget(budget: Budget, others_in_use: u64) Budget {
    if (budget.source != .available_memory or budget.available == 0) return budget;
    const shared = budget.available +| others_in_use;
    return .{
        .limit = shared / DEFAULT_BUDGET_DENOMINATOR * DEFAULT_BUDGET_NUMERATOR,
        .source = .available_memory,
        .available = budget.available,
        .others_at_start = others_in_use,
    };
}

/// The budget in force: the flag wins over the environment variable, which
/// wins over the default. A given value of 0 means "no limit".
pub fn resolveBudget(flag: ?u64, environment: ?u64, available: u64) Budget {
    if (flag) |limit| return .{ .limit = limit, .source = .flag, .available = available };
    if (environment) |limit| return .{ .limit = limit, .source = .environment, .available = available };
    if (available == 0) return .{ .limit = 0, .source = .unknown_memory, .available = 0 };
    return .{
        .limit = available / DEFAULT_BUDGET_DENOMINATOR * DEFAULT_BUDGET_NUMERATOR,
        .source = .available_memory,
        .available = available,
    };
}

// ── Estimates ───────────────────────────────────────────────────────────────

pub const Estimate_Source = enum {
    /// `ctx.setStepMaxRss` in build.sig.
    declared,
    /// The peak measured the last time this step ran, plus the margin.
    measured,
    /// `ctx.setDefaultStepMaxRss` in build.sig.
    project_default,
    /// DEFAULT_COMPILER_STEP_BYTES.
    builtin_default,
    /// A step that runs no compiler and has nothing declared or measured.
    none,
};

pub const Estimate = struct {
    bytes: u64,
    source: Estimate_Source,
};

/// A step's peak-memory estimate. `declared` and `project_default` are 0 when
/// build.sig set none; `measured` is the peak of the previous run when there
/// was one. Only a step that runs the compiler gets a default.
pub fn estimate(declared: u64, measured: ?u64, project_default: u64, runs_compiler: bool) Estimate {
    if (declared > 0) return .{ .bytes = declared, .source = .declared };
    if (measured) |peak| {
        if (peak > 0) return .{ .bytes = peak +| peak / MEASURED_MARGIN_DIVISOR, .source = .measured };
    }
    if (!runs_compiler) return .{ .bytes = 0, .source = .none };
    if (project_default > 0) return .{ .bytes = project_default, .source = .project_default };
    return .{ .bytes = DEFAULT_COMPILER_STEP_BYTES, .source = .builtin_default };
}

// ── Admission ───────────────────────────────────────────────────────────────

pub const Decision = enum {
    start,
    /// `-j` steps are already running.
    wait_jobs,
    /// The step does not fit in the budget next to the running steps.
    wait_memory,
};

/// What is running, counted against the two limits. Both apply: a step starts
/// only when a job slot is free and its estimate fits the budget.
pub const Admission = struct {
    /// Budget in bytes; 0 = no limit.
    limit: u64,
    /// Steps that may run at once (`-j`); at least 1.
    jobs: usize,
    running: usize = 0,
    /// Sum over the running steps of the larger of estimate and live usage.
    in_use: u64 = 0,
    /// Largest `in_use` seen with more than one step running, and overall.
    peak_in_use: u64 = 0,
    peak_running: usize = 0,

    pub fn decide(self: *const Admission, step_bytes: u64) Decision {
        return self.decideShared(step_bytes, .{}, 0, 0);
    }

    /// The decision when other builds on the machine share the budget:
    /// `others` is what they hold, `waiting_since_ns` when this build began
    /// waiting with nothing running (0 = it is not), `now_ns` the shared
    /// monotonic clock. With no others this is `decide`.
    pub fn decideShared(self: *const Admission, step_bytes: u64, others: Others, waiting_since_ns: i64, now_ns: i64) Decision {
        if (self.running >= @max(self.jobs, 1)) return .wait_jobs;
        // Another build has waited with nothing running for too long: admit
        // nothing new until it has had its turn, unless this build has waited
        // longer. Its wait then ends when the running steps finish.
        if (others.oldest_waiting_since_ns != 0 and now_ns - others.oldest_waiting_since_ns >= STARVATION_NS and
            (waiting_since_ns == 0 or others.oldest_waiting_since_ns < waiting_since_ns)) return .wait_memory;
        // A step always starts when nothing is running anywhere: an estimate
        // above the whole budget must not stop the build.
        if (self.running == 0 and others.running == 0) return .start;
        if (self.limit == 0) return .start;
        const in_use = self.in_use +| others.in_use;
        if (in_use > self.limit or step_bytes > self.limit - in_use) return .wait_memory;
        return .start;
    }

    pub fn started(self: *Admission, step_bytes: u64) void {
        self.running += 1;
        self.in_use +|= step_bytes;
        self.peak_in_use = @max(self.peak_in_use, self.in_use);
        self.peak_running = @max(self.peak_running, self.running);
    }

    /// A running step was seen to use more than it is counted for.
    pub fn grew(self: *Admission, counted_bytes: u64, live_bytes: u64) void {
        if (live_bytes <= counted_bytes) return;
        self.in_use +|= live_bytes - counted_bytes;
        self.peak_in_use = @max(self.peak_in_use, self.in_use);
    }

    /// A step finished; `counted_bytes` is what it was counted for last.
    pub fn finished(self: *Admission, counted_bytes: u64) void {
        self.running -= 1;
        self.in_use -|= counted_bytes;
        if (self.running == 0) self.in_use = 0;
    }
};

// ── Peaks measured by earlier runs ──────────────────────────────────────────

pub const MAX_PEAK_RECORDS = 1024;

/// The key of a step in the peak file: its name and what changes how much
/// memory compiling it takes (optimize mode, target, CPU model).
pub fn stepKey(name: []const u8, optimize: []const u8, target: []const u8, cpu: []const u8) u64 {
    var hasher = sig.hash.XxHash64.init(0x5349_4752_5353_0001);
    const separator = [_]u8{0};
    hasher.update(name);
    hasher.update(&separator);
    hasher.update(optimize);
    hasher.update(&separator);
    hasher.update(target);
    hasher.update(&separator);
    hasher.update(cpu);
    return hasher.final();
}

/// Peak resident memory of steps, as measured when they last ran, kept in
/// `<cache>/step_rss.bin` between builds. A missing, damaged or stale file is
/// harmless: unknown steps fall back to the defaults, and every run rewrites
/// the entries of the steps it ran.
pub const Peak_Store = struct {
    records: [MAX_PEAK_RECORDS]Record = undefined,
    count: usize = 0,
    /// Where the next record goes when the table is full.
    next_victim: usize = 0,

    pub const Record = struct {
        key: u64,
        peak_kib: u32,
    };

    const magic = [4]u8{ 'S', 'R', 'S', 'S' };
    const version: u32 = 1;
    const header_size = 12;
    const record_size = 12;
    pub const FILE_NAME = "step_rss.bin";

    pub fn lookup(self: *const Peak_Store, key: u64) ?u64 {
        for (self.records[0..self.count]) |stored| {
            if (stored.key == key) return @as(u64, stored.peak_kib) * KIB;
        }
        return null;
    }

    /// Remember the peak of the step's latest run (0 = nothing measured: the
    /// earlier value stays).
    pub fn record(self: *Peak_Store, key: u64, peak_bytes: u64) void {
        if (peak_bytes == 0) return;
        const kib = peak_bytes / KIB + @intFromBool(peak_bytes % KIB != 0);
        const peak_kib: u32 = if (kib > 0xffff_ffff) 0xffff_ffff else @intCast(kib);
        for (self.records[0..self.count]) |*existing| {
            if (existing.key == key) {
                existing.peak_kib = peak_kib;
                return;
            }
        }
        if (self.count < MAX_PEAK_RECORDS) {
            self.records[self.count] = .{ .key = key, .peak_kib = peak_kib };
            self.count += 1;
            return;
        }
        self.records[self.next_victim] = .{ .key = key, .peak_kib = peak_kib };
        self.next_victim = (self.next_victim + 1) % MAX_PEAK_RECORDS;
    }

    fn put32(bytes: []u8, value: u32) void {
        for (0..4) |i| bytes[i] = @truncate(value >> @intCast(8 * i));
    }

    fn get32(bytes: []const u8) u32 {
        var value: u32 = 0;
        for (0..4) |i| value |= @as(u32, bytes[i]) << @intCast(8 * i);
        return value;
    }

    /// Serialize into `out`; the bytes used.
    pub fn encode(self: *const Peak_Store, out: *[header_size + MAX_PEAK_RECORDS * record_size]u8) []const u8 {
        @memcpy(out[0..4], &magic);
        put32(out[4..8], version);
        put32(out[8..12], @intCast(self.count));
        for (self.records[0..self.count], 0..) |stored, i| {
            const at = out[header_size + i * record_size ..][0..record_size];
            put32(at[0..4], @truncate(stored.key));
            put32(at[4..8], @truncate(stored.key >> 32));
            put32(at[8..12], stored.peak_kib);
        }
        return out[0 .. header_size + self.count * record_size];
    }

    /// Replace the contents with what `bytes` holds; anything that is not a
    /// complete file of this version leaves the store empty.
    pub fn decode(self: *Peak_Store, bytes: []const u8) void {
        self.count = 0;
        self.next_victim = 0;
        if (bytes.len < header_size or !sig_mem.eql(u8, bytes[0..4], &magic)) return;
        if (get32(bytes[4..8]) != version) return;
        const count: usize = get32(bytes[8..12]);
        if (count > MAX_PEAK_RECORDS or bytes.len < header_size + count * record_size) return;
        for (0..count) |i| {
            const at = bytes[header_size + i * record_size ..][0..record_size];
            self.records[i] = .{
                .key = @as(u64, get32(at[0..4])) | (@as(u64, get32(at[4..8])) << 32),
                .peak_kib = get32(at[8..12]),
            };
        }
        self.count = count;
    }

    pub fn load(self: *Peak_Store, io: sig_io.Io, path: []const u8) void {
        var buffer: [header_size + MAX_PEAK_RECORDS * record_size]u8 = undefined;
        self.count = 0;
        self.next_victim = 0;
        var file = sig_io.Dir.cwd().openFile(io, path, .{}) catch return;
        defer file.close(io);
        var reader = file.reader(io, &.{});
        var filled: usize = 0;
        while (filled < buffer.len) {
            const n = reader.interface.readSliceShort(buffer[filled..]) catch return;
            if (n == 0) break;
            filled += n;
        }
        self.decode(buffer[0..filled]);
    }

    pub fn save(self: *const Peak_Store, io: sig_io.Io, path: []const u8) bool {
        var buffer: [header_size + MAX_PEAK_RECORDS * record_size]u8 = undefined;
        const bytes = self.encode(&buffer);
        var file = sig_io.Dir.cwd().createFile(io, path, .{}) catch return false;
        defer file.close(io);
        file.writeStreamingAll(io, bytes) catch return false;
        return true;
    }
};

// ── Builds that share one machine ───────────────────────────────────────────
//
// Separate `sig build` processes on one machine share its memory, so each
// build's running steps count against every build's budget. They meet in a
// ledger: a small file with one slot per running build (shared_budget.sig
// does the file and its lock; this is the pure part). A build holds its slot
// by writing a heartbeat on every scheduler pass; a slot whose heartbeat is
// older than STALE_NS belongs to a build that crashed or was killed and counts
// as free. Timestamps come from the system-wide monotonic clock.

pub const NS_PER_S: i64 = 1_000_000_000;

/// A slot not refreshed for this long is free again.
pub const STALE_NS: i64 = 10 * NS_PER_S;

/// A build that has waited this long with nothing running gets priority: the
/// others start nothing new until it has started.
pub const STARVATION_NS: i64 = 10 * NS_PER_S;

pub const LEDGER_SLOTS = 64;

/// What the other builds on the machine hold, as one build reads the ledger.
pub const Others = struct {
    /// Sum of their running steps' counted bytes.
    in_use: u64 = 0,
    /// Their running steps.
    running: u32 = 0,
    /// Builds with a live slot.
    builds: u32 = 0,
    /// The earliest time one of them began waiting with nothing running;
    /// 0 when none is waiting.
    oldest_waiting_since_ns: i64 = 0,
};

pub const Ledger = struct {
    slots: [LEDGER_SLOTS]Slot = @splat(.{}),

    pub const Slot = struct {
        /// The build that holds the slot; 0 = free.
        token: u64 = 0,
        heartbeat_ns: i64 = 0,
        in_use: u64 = 0,
        running: u32 = 0,
        waiting_since_ns: i64 = 0,
    };

    const magic = [4]u8{ 'S', 'B', 'L', 'G' };
    const version: u32 = 1;
    const header_size = 12;
    const slot_size = 36;
    pub const FILE_SIZE = header_size + LEDGER_SLOTS * slot_size;

    /// Held by a build that is still alive. A heartbeat far in the future is
    /// from before a reboot (the monotonic clock restarted): stale too.
    pub fn live(slot: *const Slot, now_ns: i64) bool {
        if (slot.token == 0) return false;
        return now_ns - slot.heartbeat_ns <= STALE_NS and slot.heartbeat_ns - now_ns <= STALE_NS;
    }

    /// What every live build except `token` holds.
    pub fn others(self: *const Ledger, token: u64, now_ns: i64) Others {
        var result: Others = .{};
        for (&self.slots) |*slot| {
            if (slot.token == token or !live(slot, now_ns)) continue;
            result.builds += 1;
            result.in_use +|= slot.in_use;
            result.running +|= slot.running;
            if (slot.waiting_since_ns != 0 and (result.oldest_waiting_since_ns == 0 or slot.waiting_since_ns < result.oldest_waiting_since_ns))
                result.oldest_waiting_since_ns = slot.waiting_since_ns;
        }
        return result;
    }

    /// The slot of `token`, else a free or stale one claimed for it; null when
    /// all are held by live builds (the build then runs on its own budget).
    pub fn slotFor(self: *Ledger, token: u64, now_ns: i64) ?*Slot {
        for (&self.slots) |*slot| {
            if (slot.token == token) return slot;
        }
        for (&self.slots) |*slot| {
            if (live(slot, now_ns)) continue;
            slot.* = .{ .token = token, .heartbeat_ns = now_ns };
            return slot;
        }
        return null;
    }

    pub fn release(self: *Ledger, token: u64) void {
        for (&self.slots) |*slot| {
            if (slot.token == token) slot.* = .{};
        }
    }

    fn put(bytes: []u8, value: u64, comptime width: usize) void {
        for (0..width) |i| bytes[i] = @truncate(value >> @intCast(8 * i));
    }

    fn get(bytes: []const u8, comptime width: usize) u64 {
        var value: u64 = 0;
        for (0..width) |i| value |= @as(u64, bytes[i]) << @intCast(8 * i);
        return value;
    }

    pub fn encode(self: *const Ledger, out: *[FILE_SIZE]u8) void {
        @memcpy(out[0..4], &magic);
        put(out[4..8], version, 4);
        put(out[8..12], LEDGER_SLOTS, 4);
        for (&self.slots, 0..) |*slot, i| {
            const at = out[header_size + i * slot_size ..][0..slot_size];
            put(at[0..8], slot.token, 8);
            put(at[8..16], @bitCast(slot.heartbeat_ns), 8);
            put(at[16..24], slot.in_use, 8);
            put(at[24..28], slot.running, 4);
            put(at[28..36], @bitCast(slot.waiting_since_ns), 8);
        }
    }

    /// Replace the contents with what `bytes` holds. Anything that is not a
    /// complete ledger of this version (a new or damaged file) is empty.
    pub fn decode(self: *Ledger, bytes: []const u8) void {
        self.* = .{};
        if (bytes.len < FILE_SIZE or !sig_mem.eql(u8, bytes[0..4], &magic)) return;
        if (get(bytes[4..8], 4) != version or get(bytes[8..12], 4) != LEDGER_SLOTS) return;
        for (&self.slots, 0..) |*slot, i| {
            const at = bytes[header_size + i * slot_size ..][0..slot_size];
            slot.* = .{
                .token = get(at[0..8], 8),
                .heartbeat_ns = @bitCast(get(at[8..16], 8)),
                .in_use = get(at[16..24], 8),
                .running = @intCast(get(at[24..28], 4)),
                .waiting_since_ns = @bitCast(get(at[28..36], 8)),
            };
        }
    }
};

// ── Tests ───────────────────────────────────────────────────────────────────

const testing = @import("std").testing;

test "sizes: digits with an optional binary suffix" {
    try testing.expectEqual(@as(?u64, 0), parseByteSize("0"));
    try testing.expectEqual(@as(?u64, 123456789), parseByteSize("123456789"));
    try testing.expectEqual(@as(?u64, 512 * KIB), parseByteSize("512K"));
    try testing.expectEqual(@as(?u64, 1536 * MIB), parseByteSize("1536M"));
    try testing.expectEqual(@as(?u64, 12 * GIB), parseByteSize("12G"));
    try testing.expectEqual(@as(?u64, 12 * GIB), parseByteSize("12g"));
    try testing.expectEqual(@as(?u64, 12 * GIB), parseByteSize("12GiB"));
    try testing.expectEqual(@as(?u64, 12 * GIB), parseByteSize("12GB"));
    try testing.expectEqual(@as(?u64, 2 * 1024 * GIB), parseByteSize("2T"));
    for ([_][]const u8{ "", "G", "-1", "1.5G", "12 G", "12X", "12GiBs", "0x10", "99999999999999999999", "99999999999T" }) |bad| {
        try testing.expectEqual(@as(?u64, null), parseByteSize(bad));
    }
    try testing.expectEqual(@as(u64, 0), toMib(0));
    try testing.expectEqual(@as(u64, 1), toMib(1));
    try testing.expectEqual(@as(u64, 2048), toMib(2 * GIB));
}

test "budget: flag, then environment, then three quarters of available memory" {
    const available = 16 * GIB;
    const default = resolveBudget(null, null, available);
    try testing.expectEqual(@as(u64, 12 * GIB), default.limit);
    try testing.expectEqual(Budget_Source.available_memory, default.source);

    const from_environment = resolveBudget(null, 6 * GIB, available);
    try testing.expectEqual(@as(u64, 6 * GIB), from_environment.limit);
    try testing.expectEqual(Budget_Source.environment, from_environment.source);

    const from_flag = resolveBudget(4 * GIB, 6 * GIB, available);
    try testing.expectEqual(@as(u64, 4 * GIB), from_flag.limit);
    try testing.expectEqual(Budget_Source.flag, from_flag.source);

    // An explicit 0 turns the limit off; so does a system that reports nothing.
    try testing.expectEqual(@as(u64, 0), resolveBudget(0, 6 * GIB, available).limit);
    const unknown = resolveBudget(null, null, 0);
    try testing.expectEqual(@as(u64, 0), unknown.limit);
    try testing.expectEqual(Budget_Source.unknown_memory, unknown.source);
}

test "estimate: declared, then measured, then project default, then built-in" {
    // Declared by build.sig: used as written, whatever was measured.
    try testing.expectEqual(Estimate{ .bytes = 6 * GIB, .source = .declared }, estimate(6 * GIB, 3 * GIB, 4 * GIB, true));
    // Measured by the previous run: the peak plus one eighth.
    try testing.expectEqual(Estimate{ .bytes = 4 * GIB + 512 * MIB, .source = .measured }, estimate(0, 4 * GIB, 8 * GIB, true));
    // A cold cache: the project default, else 2 GiB, for steps that run the compiler.
    try testing.expectEqual(Estimate{ .bytes = 8 * GIB, .source = .project_default }, estimate(0, null, 8 * GIB, true));
    try testing.expectEqual(Estimate{ .bytes = 2 * GIB, .source = .builtin_default }, estimate(0, null, 0, true));
    // A previous run that measured nothing counts as no measurement.
    try testing.expectEqual(Estimate{ .bytes = 2 * GIB, .source = .builtin_default }, estimate(0, 0, 0, true));
    // Other steps (a custom function, an install) cost nothing unless told or measured.
    try testing.expectEqual(Estimate{ .bytes = 0, .source = .none }, estimate(0, null, 8 * GIB, false));
    try testing.expectEqual(Estimate{ .bytes = 900 * MIB, .source = .measured }, estimate(0, 800 * MIB, 0, false));
    try testing.expectEqual(Estimate{ .bytes = 3 * GIB, .source = .declared }, estimate(3 * GIB, null, 0, false));
}

test "admission: a lone oversized step runs, and runs alone" {
    var admission: Admission = .{ .limit = 4 * GIB, .jobs = 4 };
    // 8 GiB against a 4 GiB budget: nothing is running, so it starts.
    try testing.expectEqual(Decision.start, admission.decide(8 * GIB));
    admission.started(8 * GIB);
    // Nothing joins it, however small, except a step that costs nothing.
    try testing.expectEqual(Decision.wait_memory, admission.decide(8 * GIB));
    try testing.expectEqual(Decision.wait_memory, admission.decide(1 * MIB));
    try testing.expectEqual(Decision.wait_memory, admission.decide(0));
    admission.finished(8 * GIB);
    // The next oversized step gets the same treatment.
    try testing.expectEqual(Decision.start, admission.decide(8 * GIB));
    try testing.expectEqual(@as(u64, 0), admission.in_use);
}

test "admission: many small steps fill the budget, then the job limit" {
    var by_memory: Admission = .{ .limit = 2 * GIB, .jobs = 64 };
    var started: usize = 0;
    while (by_memory.decide(300 * MIB) == .start) : (started += 1) by_memory.started(300 * MIB);
    // 6 x 300 MiB = 1800 MiB fit in 2048 MiB; the seventh does not.
    try testing.expectEqual(@as(usize, 6), started);
    try testing.expectEqual(Decision.wait_memory, by_memory.decide(300 * MIB));
    // A smaller step still fits next to them.
    try testing.expectEqual(Decision.start, by_memory.decide(200 * MIB));
    by_memory.finished(300 * MIB);
    try testing.expectEqual(Decision.start, by_memory.decide(300 * MIB));

    // With memory to spare the job limit is what holds a step back, and the
    // decision says so.
    var by_jobs: Admission = .{ .limit = 64 * GIB, .jobs = 4 };
    for (0..4) |_| {
        try testing.expectEqual(Decision.start, by_jobs.decide(300 * MIB));
        by_jobs.started(300 * MIB);
    }
    try testing.expectEqual(Decision.wait_jobs, by_jobs.decide(300 * MIB));
    try testing.expectEqual(Decision.wait_jobs, by_jobs.decide(0));
    // No budget: only the job limit applies.
    var unlimited: Admission = .{ .limit = 0, .jobs = 2 };
    try testing.expectEqual(Decision.start, unlimited.decide(100 * GIB));
    unlimited.started(100 * GIB);
    try testing.expectEqual(Decision.start, unlimited.decide(100 * GIB));
    unlimited.started(100 * GIB);
    try testing.expectEqual(Decision.wait_jobs, unlimited.decide(1));
}

test "admission: a step that outgrows its estimate stops further admissions" {
    var admission: Admission = .{ .limit = 12 * GIB, .jobs = 4 };
    // Two engine compiles guessed at 2 GiB each.
    admission.started(2 * GIB);
    admission.started(2 * GIB);
    try testing.expectEqual(Decision.start, admission.decide(2 * GIB));
    // The first is seen at 7 GiB: it now counts for 7.
    admission.grew(2 * GIB, 7 * GIB);
    try testing.expectEqual(@as(u64, 9 * GIB), admission.in_use);
    try testing.expectEqual(Decision.start, admission.decide(2 * GIB));
    // The second reaches 6 GiB: 13 GiB in use, over the budget. Nothing more
    // is admitted, not even a free step, until one of them finishes.
    admission.grew(2 * GIB, 6 * GIB);
    try testing.expectEqual(Decision.wait_memory, admission.decide(2 * GIB));
    try testing.expectEqual(Decision.wait_memory, admission.decide(0));
    // A sample below what is counted changes nothing.
    admission.grew(7 * GIB, 5 * GIB);
    try testing.expectEqual(@as(u64, 13 * GIB), admission.in_use);
    admission.finished(7 * GIB);
    try testing.expectEqual(@as(u64, 6 * GIB), admission.in_use);
    try testing.expectEqual(Decision.start, admission.decide(2 * GIB));
    try testing.expectEqual(@as(u64, 13 * GIB), admission.peak_in_use);
}

/// A build simulated in whole ticks: steps are scanned in their given order
/// each tick (the scheduler's order), admitted first-fit, and finish after
/// their duration.
const Simulation = struct {
    const Step = struct { bytes: u64, ticks: u32 };

    max_running: usize = 0,
    max_in_use_shared: u64 = 0,
    finish_order: [32]u8 = undefined,
    finished: usize = 0,
    ticks: u32 = 0,

    fn run(limit: u64, jobs: usize, steps: []const Step) !Simulation {
        var result: Simulation = .{};
        var admission: Admission = .{ .limit = limit, .jobs = jobs };
        var remaining: [32]u32 = @splat(0);
        var state: [32]enum { waiting, running, done } = @splat(.waiting);
        while (result.finished < steps.len) {
            for (steps, 0..) |step, i| {
                if (state[i] != .waiting) continue;
                if (admission.decide(step.bytes) != .start) continue;
                admission.started(step.bytes);
                state[i] = .running;
                remaining[i] = step.ticks;
            }
            // Never a deadlock: something is running whenever steps remain.
            try testing.expect(admission.running > 0);
            result.max_running = @max(result.max_running, admission.running);
            if (admission.running > 1) result.max_in_use_shared = @max(result.max_in_use_shared, admission.in_use);
            result.ticks += 1;
            try testing.expect(result.ticks < 10_000);
            for (steps, 0..) |step, i| {
                if (state[i] != .running) continue;
                remaining[i] -= 1;
                if (remaining[i] != 0) continue;
                state[i] = .done;
                admission.finished(step.bytes);
                result.finish_order[result.finished] = @intCast(i);
                result.finished += 1;
            }
        }
        try testing.expectEqual(@as(usize, 0), admission.running);
        return result;
    }
};

test "simulated build: a low budget serializes steps that otherwise overlap" {
    const steps = [_]Simulation.Step{ .{ .bytes = 600 * MIB, .ticks = 3 }, .{ .bytes = 600 * MIB, .ticks = 3 } };
    const roomy = try Simulation.run(4 * GIB, 4, &steps);
    try testing.expectEqual(@as(usize, 2), roomy.max_running);
    try testing.expectEqual(@as(u32, 3), roomy.ticks);
    const tight = try Simulation.run(1 * GIB, 4, &steps);
    try testing.expectEqual(@as(usize, 1), tight.max_running);
    try testing.expectEqual(@as(u32, 6), tight.ticks);
    try testing.expectEqualSlices(u8, &.{ 0, 1 }, tight.finish_order[0..tight.finished]);
}

test "simulated build: mixed steps never share more than the budget and all finish" {
    // Four engine compiles of 4 to 8 GiB and eight small ones, on 12 GiB.
    const steps = [_]Simulation.Step{
        .{ .bytes = 8 * GIB, .ticks = 5 },   .{ .bytes = 6 * GIB, .ticks = 4 },
        .{ .bytes = 300 * MIB, .ticks = 1 }, .{ .bytes = 4 * GIB, .ticks = 3 },
        .{ .bytes = 300 * MIB, .ticks = 1 }, .{ .bytes = 300 * MIB, .ticks = 1 },
        .{ .bytes = 7 * GIB, .ticks = 4 },   .{ .bytes = 300 * MIB, .ticks = 2 },
        .{ .bytes = 300 * MIB, .ticks = 2 }, .{ .bytes = 300 * MIB, .ticks = 1 },
        .{ .bytes = 300 * MIB, .ticks = 1 }, .{ .bytes = 300 * MIB, .ticks = 1 },
    };
    const limit = 12 * GIB;
    const budgeted = try Simulation.run(limit, 4, &steps);
    try testing.expectEqual(steps.len, budgeted.finished);
    try testing.expect(budgeted.max_in_use_shared <= limit);
    try testing.expect(budgeted.max_running <= 4);
    try testing.expect(budgeted.max_running > 1);
    // Without a budget the same build puts 8 + 6 + 4 GiB side by side.
    const unbudgeted = try Simulation.run(0, 4, &steps);
    try testing.expect(unbudgeted.max_in_use_shared > 16 * GIB);
    // A budget smaller than every step degrades to one at a time, in order.
    const serial = try Simulation.run(100 * MIB, 4, &steps);
    try testing.expectEqual(@as(usize, 1), serial.max_running);
    try testing.expectEqual(steps.len, serial.finished);
    for (serial.finish_order[0..serial.finished], 0..) |step, position| try testing.expectEqual(position, @as(usize, step));
}

test "peak store: round trip, replacement, and files that are not ours" {
    const S = struct {
        var store: Peak_Store = .{};
        var loaded: Peak_Store = .{};
        var buffer: [12 + MAX_PEAK_RECORDS * 12]u8 = undefined;
    };
    S.store.count = 0;
    const contract = stepKey("contract-sql", "ReleaseSafe", "", "");
    const engine = stepKey("engine", "ReleaseSafe", "", "");
    try testing.expect(contract != engine);
    // The same step in another mode, for another target or CPU, is another entry.
    try testing.expect(contract != stepKey("contract-sql", "Debug", "", ""));
    try testing.expect(contract != stepKey("contract-sql", "ReleaseSafe", "aarch64-linux", ""));
    try testing.expect(contract != stepKey("contract-sql", "ReleaseSafe", "", "x86_64_v3"));
    try testing.expect(stepKey("ab", "c", "", "") != stepKey("a", "bc", "", ""));

    S.store.record(contract, 5 * GIB + 1);
    S.store.record(engine, 700 * MIB);
    S.store.record(engine, 0); // a run that measured nothing keeps the old value
    try testing.expectEqual(@as(?u64, 5 * GIB + KIB), S.store.lookup(contract));
    try testing.expectEqual(@as(?u64, 700 * MIB), S.store.lookup(engine));
    S.store.record(engine, 900 * MIB); // the latest run replaces the earlier one
    try testing.expectEqual(@as(?u64, 900 * MIB), S.store.lookup(engine));
    try testing.expectEqual(@as(?u64, null), S.store.lookup(stepKey("unknown", "", "", "")));

    const bytes = S.store.encode(&S.buffer);
    S.loaded.decode(bytes);
    try testing.expectEqual(@as(usize, 2), S.loaded.count);
    try testing.expectEqual(@as(?u64, 5 * GIB + KIB), S.loaded.lookup(contract));
    try testing.expectEqual(@as(?u64, 900 * MIB), S.loaded.lookup(engine));

    // Cut short, another version, another file: an empty store, not an error.
    S.loaded.decode(bytes[0 .. bytes.len - 1]);
    try testing.expectEqual(@as(usize, 0), S.loaded.count);
    var other_version: [36]u8 = undefined;
    @memcpy(&other_version, bytes[0..36]);
    other_version[4] = 2;
    S.loaded.decode(&other_version);
    try testing.expectEqual(@as(usize, 0), S.loaded.count);
    S.loaded.decode("not a peak file");
    try testing.expectEqual(@as(usize, 0), S.loaded.count);
    S.loaded.decode("");
    try testing.expectEqual(@as(usize, 0), S.loaded.count);

    // A full table replaces old entries instead of growing.
    S.store.count = 0;
    for (0..MAX_PEAK_RECORDS + 3) |i| S.store.record(0x1000 + i, (i + 1) * MIB);
    try testing.expectEqual(@as(usize, MAX_PEAK_RECORDS), S.store.count);
    try testing.expectEqual(@as(?u64, null), S.store.lookup(0x1000));
    try testing.expectEqual(@as(?u64, (MAX_PEAK_RECORDS + 3) * MIB), S.store.lookup(0x1000 + MAX_PEAK_RECORDS + 2));
}

test "shared budget: the default adds back what other builds hold" {
    const alone = resolveBudget(null, null, 8 * GIB);
    const shared = resolveSharedBudget(alone, 4 * GIB);
    // 8 GiB free now plus the 4 GiB other builds' steps hold: 3/4 of 12 GiB.
    try testing.expectEqual(@as(u64, 9 * GIB), shared.limit);
    try testing.expectEqual(@as(u64, 4 * GIB), shared.others_at_start);
    // A budget given by flag or environment is used as given.
    try testing.expectEqual(@as(u64, 5 * GIB), resolveSharedBudget(resolveBudget(5 * GIB, null, 8 * GIB), 4 * GIB).limit);
    try testing.expectEqual(@as(u64, 6 * GIB), resolveSharedBudget(resolveBudget(null, 6 * GIB, 8 * GIB), 4 * GIB).limit);
    try testing.expectEqual(@as(u64, 0), resolveSharedBudget(resolveBudget(null, null, 0), 4 * GIB).limit);
}

test "shared budget: other builds' steps count, and an oversized step waits for an idle machine" {
    const now: i64 = 100 * NS_PER_S;
    var admission: Admission = .{ .limit = 12 * GIB, .jobs = 4 };
    const busy: Others = .{ .in_use = 10 * GIB, .running = 2, .builds = 1 };
    // Nothing runs here, but 10 GiB run elsewhere: a 4 GiB step waits, 2 GiB fits.
    try testing.expectEqual(Decision.wait_memory, admission.decideShared(4 * GIB, busy, 0, now));
    try testing.expectEqual(Decision.start, admission.decideShared(2 * GIB, busy, 0, now));
    // A step above the whole budget runs only when nothing runs anywhere.
    try testing.expectEqual(Decision.wait_memory, admission.decideShared(20 * GIB, busy, 0, now));
    try testing.expectEqual(Decision.start, admission.decideShared(20 * GIB, .{ .builds = 1 }, 0, now));
    // The job limit is still this build's own.
    admission.started(MIB);
    admission.jobs = 1;
    try testing.expectEqual(Decision.wait_jobs, admission.decideShared(0, .{}, 0, now));
}

test "shared budget: a build that waited too long gets priority" {
    var admission: Admission = .{ .limit = 64 * GIB, .jobs = 8 };
    admission.started(GIB);
    const waited_since: i64 = 50 * NS_PER_S;
    const waiting: Others = .{ .in_use = 0, .running = 0, .builds = 1, .oldest_waiting_since_ns = waited_since };
    // Under the threshold nothing changes.
    try testing.expectEqual(Decision.start, admission.decideShared(GIB, waiting, 0, waited_since + STARVATION_NS - 1));
    // Past it, this build admits nothing new, however much memory is free.
    try testing.expectEqual(Decision.wait_memory, admission.decideShared(GIB, waiting, 0, waited_since + STARVATION_NS));
    // Unless this build has itself waited longer: the older waiter goes first.
    try testing.expectEqual(Decision.start, admission.decideShared(GIB, waiting, waited_since - NS_PER_S, waited_since + STARVATION_NS));
    try testing.expectEqual(Decision.wait_memory, admission.decideShared(GIB, waiting, waited_since + NS_PER_S, waited_since + STARVATION_NS));
}

test "ledger: slots, staleness, round trip" {
    const S = struct {
        var ledger: Ledger = .{};
        var loaded: Ledger = .{};
        var bytes: [Ledger.FILE_SIZE]u8 = undefined;
    };
    S.ledger = .{};
    const now: i64 = 1000 * NS_PER_S;
    const a = S.ledger.slotFor(0xa, now).?;
    a.* = .{ .token = 0xa, .heartbeat_ns = now, .in_use = 6 * GIB, .running = 2 };
    const b = S.ledger.slotFor(0xb, now).?;
    b.* = .{ .token = 0xb, .heartbeat_ns = now - NS_PER_S, .in_use = 3 * GIB, .running = 1, .waiting_since_ns = now - 2 * NS_PER_S };
    // The same token finds its own slot again.
    try testing.expectEqual(a, S.ledger.slotFor(0xa, now).?);

    const seen_by_c = S.ledger.others(0xc, now);
    try testing.expectEqual(@as(u32, 2), seen_by_c.builds);
    try testing.expectEqual(@as(u64, 9 * GIB), seen_by_c.in_use);
    try testing.expectEqual(@as(u32, 3), seen_by_c.running);
    try testing.expectEqual(now - 2 * NS_PER_S, seen_by_c.oldest_waiting_since_ns);
    // A build does not count itself.
    try testing.expectEqual(@as(u64, 3 * GIB), S.ledger.others(0xa, now).in_use);

    S.ledger.encode(&S.bytes);
    S.loaded.decode(&S.bytes);
    try testing.expectEqual(seen_by_c, S.loaded.others(0xc, now));

    // A build that stopped refreshing its slot is gone after STALE_NS, and so
    // is a heartbeat from before a reboot (far in the future).
    const later = now + STALE_NS + 1;
    try testing.expectEqual(@as(u32, 0), S.loaded.others(0xc, later).builds);
    try testing.expectEqual(@as(u32, 0), S.loaded.others(0xc, now - 2 * STALE_NS).builds);
    // Its slot can be claimed again.
    const reused = S.loaded.slotFor(0xd, later).?;
    try testing.expectEqual(@as(u64, 0xd), reused.token);
    S.loaded.release(0xd);
    try testing.expectEqual(@as(u32, 0), S.loaded.others(0xc, later).builds);

    // A table of live builds is full: the next one gets no slot.
    S.ledger = .{};
    for (0..LEDGER_SLOTS) |i| _ = S.ledger.slotFor(0x100 + i, now).?;
    try testing.expectEqual(@as(?*Ledger.Slot, null), S.ledger.slotFor(0xfff, now));

    // A new (all zero), short or foreign file is an empty ledger.
    S.loaded.decode(S.bytes[0 .. S.bytes.len - 1]);
    try testing.expectEqual(@as(u32, 0), S.loaded.others(0xc, now).builds);
    S.loaded.decode("not a ledger");
    try testing.expectEqual(@as(u32, 0), S.loaded.others(0xc, now).builds);
    const zeros: [Ledger.FILE_SIZE]u8 = @splat(0);
    S.loaded.decode(&zeros);
    try testing.expectEqual(@as(u32, 0), S.loaded.others(0xc, now).builds);
}

/// Two builds on one machine, simulated in ticks of one second: each tick
/// every build reads what the other holds, admits first-fit, and publishes.
const Shared_Simulation = struct {
    const Step = Simulation.Step;
    const Build = struct {
        steps: []const Step,
        admission: Admission,
        state: [32]enum { waiting, running, done } = @splat(.waiting),
        remaining: [32]u32 = @splat(0),
        finished: usize = 0,
        waiting_since_ns: i64 = 0,
    };

    max_in_use_shared: u64 = 0,
    max_running: usize = 0,
    ticks: u32 = 0,

    fn othersOf(builds: []const Build, self_index: usize) Others {
        var result: Others = .{};
        for (builds, 0..) |*build, i| {
            if (i == self_index) continue;
            result.builds += 1;
            result.in_use +|= build.admission.in_use;
            result.running +|= @intCast(build.admission.running);
            if (build.waiting_since_ns != 0 and (result.oldest_waiting_since_ns == 0 or build.waiting_since_ns < result.oldest_waiting_since_ns))
                result.oldest_waiting_since_ns = build.waiting_since_ns;
        }
        return result;
    }

    fn run(builds: []Build) !Shared_Simulation {
        var result: Shared_Simulation = .{};
        while (true) {
            var all_done = true;
            for (builds) |*build| all_done = all_done and build.finished == build.steps.len;
            if (all_done) break;
            const now: i64 = @as(i64, result.ticks + 1) * NS_PER_S;
            for (builds, 0..) |*build, b| {
                var blocked = false;
                for (build.steps, 0..) |step, i| {
                    if (build.state[i] != .waiting) continue;
                    const decision = build.admission.decideShared(step.bytes, othersOf(builds, b), build.waiting_since_ns, now);
                    if (decision != .start) {
                        blocked = true;
                        continue;
                    }
                    build.admission.started(step.bytes);
                    build.state[i] = .running;
                    build.remaining[i] = step.ticks;
                }
                if (build.admission.running == 0 and blocked) {
                    if (build.waiting_since_ns == 0) build.waiting_since_ns = now;
                } else build.waiting_since_ns = 0;
            }
            var running: usize = 0;
            var in_use: u64 = 0;
            for (builds) |*build| {
                running += build.admission.running;
                in_use +|= build.admission.in_use;
            }
            // Never a deadlock: something runs somewhere whenever steps remain.
            try testing.expect(running > 0);
            result.max_running = @max(result.max_running, running);
            if (running > 1) result.max_in_use_shared = @max(result.max_in_use_shared, in_use);
            result.ticks += 1;
            try testing.expect(result.ticks < 10_000);
            for (builds) |*build| {
                for (build.steps, 0..) |step, i| {
                    if (build.state[i] != .running) continue;
                    build.remaining[i] -= 1;
                    if (build.remaining[i] != 0) continue;
                    build.state[i] = .done;
                    build.admission.finished(step.bytes);
                    build.finished += 1;
                }
            }
        }
        return result;
    }
};

test "simulated machine: two builds never share more than the budget, and both finish" {
    // Two contract builds of 4-8 GiB compiles on a 12 GiB budget: alone each
    // fits, together they would put 8 + 7 + 6 GiB side by side.
    const contracts = [_]Simulation.Step{
        .{ .bytes = 8 * GIB, .ticks = 5 }, .{ .bytes = 6 * GIB, .ticks = 4 },
        .{ .bytes = 300 * MIB, .ticks = 1 }, .{ .bytes = 4 * GIB, .ticks = 3 },
    };
    const others = [_]Simulation.Step{
        .{ .bytes = 7 * GIB, .ticks = 4 }, .{ .bytes = 300 * MIB, .ticks = 2 },
        .{ .bytes = 5 * GIB, .ticks = 2 }, .{ .bytes = 300 * MIB, .ticks = 1 },
    };
    var builds = [_]Shared_Simulation.Build{
        .{ .steps = &contracts, .admission = .{ .limit = 12 * GIB, .jobs = 4 } },
        .{ .steps = &others, .admission = .{ .limit = 12 * GIB, .jobs = 4 } },
    };
    const shared = try Shared_Simulation.run(&builds);
    try testing.expect(shared.max_in_use_shared <= 12 * GIB);
    try testing.expect(shared.max_running > 1);
    try testing.expectEqual(contracts.len, builds[0].finished);
    try testing.expectEqual(others.len, builds[1].finished);
}

test "simulated machine: an oversized step is not starved by a stream of small ones" {
    // One build needs 20 GiB (over the budget: it must run alone); the other
    // keeps 3 GiB steps going for a long time. Without priority for the
    // waiter, the small steps would always overlap and the big one never start.
    const big = [_]Simulation.Step{.{ .bytes = 20 * GIB, .ticks = 2 }};
    var stream: [30]Simulation.Step = undefined;
    for (&stream, 0..) |*step, i| step.* = .{ .bytes = 3 * GIB, .ticks = @intCast(2 + i % 3) };
    var builds = [_]Shared_Simulation.Build{
        .{ .steps = &stream, .admission = .{ .limit = 12 * GIB, .jobs = 3 } },
        .{ .steps = &big, .admission = .{ .limit = 12 * GIB, .jobs = 4 } },
    };
    const shared = try Shared_Simulation.run(&builds);
    try testing.expectEqual(big.len, builds[1].finished);
    try testing.expectEqual(stream.len, builds[0].finished);
    // With only small steps overlapping, the budget held.
    try testing.expect(shared.max_in_use_shared <= 12 * GIB);
}
