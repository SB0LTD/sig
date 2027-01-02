//! Sanitizers and coverage for C and C++: what the command line asks for, and what a file with them
//! needs besides its functions. The checks themselves are in the optimizer's ubsan.sig, sanitize.sig
//! and coverage.sig, and which of them an expression gets is in ubsan.sig of the front end.

const std = @import("std");
const opt = @import("sig_opt");
const cfront = @import("cfront.sig");
const Module = @import("Module.sig");
const checks = opt.ubsan;
const eql = std.mem.eql;
const starts = std.mem.startsWith;

/// `-f[no-]base` if it is about this; `arg`: all of it.
pub fn flag(job: *cfront.Job, x: *cfront.Flags, arg: []const u8, base: []const u8, on: bool) cfront.Error!bool {
    const rest = std.mem.cutPrefix(u8, base, "sanitize") orelse return false;
    const o = &x.o;
    if (std.mem.cutPrefix(u8, rest, "=")) |list| {
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |name| try sanitizer(job, x, name, on);
        return true;
    }
    if (std.mem.cutPrefix(u8, rest, "-coverage=")) |list| {
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |name| if (!o.coverage.turn(name, on)) return job.fail("'{s}' in '{s}' is not supported", .{ name, arg });
        // Where a place is alone says nothing about what it does: this is what Clang takes then.
        if (on and !o.coverage.places() and (has(list, "func") or has(list, "bb") or has(list, "edge"))) o.coverage.guards = true;
        if (o.coverage.pcs == .pairs and !o.coverage.places()) return job.fail("'{s}' needs one of inline-8bit-counters, trace-pc-guard and trace-pc", .{arg});
        if (o.coverage.any()) if (withoutCoverage(job.target, o.coverage)) |why| return job.fail("'{s}' is not supported for this {s}", .{ arg, why });
        return true;
    }
    if (eql(u8, rest, "-undefined-trap-on-error")) {
        o.ubsan.turnTrap(.undefined_, on);
        return true;
    }
    inline for (.{ "-trap", "-recover" }) |which| if (std.mem.cutPrefix(u8, rest, which)) |tail| {
        const list = std.mem.cutPrefix(u8, tail, "=") orelse if (tail.len == 0) "all" else return false;
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |name| switch (checks.named(name)) {
            .set => |s| if (which[1] == 't') o.ubsan.turnTrap(s, on) else o.ubsan.turnRecover(s, on),
            // Of checks that are always off.
            .absent => {},
            .unknown => if (!isOther(name)) return job.fail("unknown check '{s}' in '{s}'", .{ name, arg }),
        };
        return true;
    };
    if (!on and eql(u8, rest, "-coverage")) {
        o.coverage = .{};
        return true;
    }
    // A program would get other checks than it asked for.
    if (on and (eql(u8, rest, "-minimal-runtime") or starts(u8, rest, "-ignorelist=") or starts(u8, rest, "-blacklist=") or starts(u8, rest, "-coverage-allowlist=") or starts(u8, rest, "-coverage-ignorelist="))) return job.fail("'{s}' is not supported", .{arg});
    if (eql(u8, rest, "-minimal-runtime") or !on) return true;
    return false;
}

fn has(list: []const u8, word: []const u8) bool {
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |x| if (eql(u8, x, word)) return true;
    return false;
}

/// Sanitizers with a library of their own.
const others = [_][]const u8{
    "address", "kernel-address",    "hwaddress",  "kernel-hwaddress", "memory", "kernel-memory", "leak",      "dataflow", "thread",   "fuzzer", "fuzzer-no-link",
    "cfi",     "kcfi",              "safe-stack", "shadow-call-stack", "scudo", "memtag",        "numerical", "realtime", "type",     "alloc-token",
};
fn isOther(name: []const u8) bool {
    return cfront.any(name, &others) or starts(u8, name, "cfi-") or starts(u8, name, "memtag-");
}

fn sanitizer(job: *cfront.Job, x: *cfront.Flags, name: []const u8, on: bool) cfront.Error!void {
    const o = &x.o;
    if (eql(u8, name, "thread") or (!on and eql(u8, name, "all"))) {
        if (on) if (withoutThreads(job.target)) |why| return job.fail("'-fsanitize=thread' is not supported for this {s}", .{why});
        o.tsan = on;
        if (on) return;
    }
    if (eql(u8, name, "fuzzer") or eql(u8, name, "fuzzer-no-link") or (!on and eql(u8, name, "all"))) {
        if (on) if (withoutCoverage(job.target, .{ .counters = true })) |why| return job.fail("'-fsanitize={s}' is not supported for this {s}", .{ name, why });
        // For lib/fuzzer.sig, which reads the sections itself and does nothing with comparisons.
        o.coverage.counters = on;
        o.coverage.pcs = if (on) .plain else .none;
        if (on) return;
    }
    switch (checks.named(name)) {
        .set => |s| {
            if (on and eql(u8, name, "all")) return job.fail("'-fsanitize=all' is not possible: some of them exclude each other", .{});
            o.ubsan.turn(s, on);
            return;
        },
        .absent => if (on) return job.fail("the check '-fsanitize={s}' is not supported", .{name}),
        .unknown => {
            if (!isOther(name)) return job.fail("unknown sanitizer '{s}'", .{name});
            if (on) return job.fail("'-fsanitize={s}' is not supported: this compiler comes without its run-time library", .{name});
        },
    }
}

/// Why a target has no ThreadSanitizer; null: it has.
fn withoutThreads(t: *const std.Target) ?[]const u8 {
    if (t.ptrBitWidth() != 64) return "processor";
    switch (t.cpu.arch) {
        .x86_64, .aarch64 => if (t.ofmt != .elf and t.ofmt != .macho) return "system",
        .riscv64, .loongarch64, .powerpc64le, .s390x, .mips64el => if (t.ofmt != .elf) return "system",
        else => return "processor",
    }
    return null;
}
fn withoutCoverage(t: *const std.Target, o: opt.coverage.Options) ?[]const u8 {
    if (!o.places()) return null;
    // The linker has to know where a section begins and ends.
    if (t.ofmt != .elf and t.ofmt != .macho) return "system";
    if (t.cpu.arch == .avr) return "processor";
    if (!o.guards and o.pcs != .pairs and !(o.counters and o.pcs != .plain)) return null;
    return switch (t.cpu.arch) {
        .x86_64, .aarch64, .riscv64, .loongarch64 => null,
        else => "processor",
    };
}

/// What every file with these needs. `counted`: some function of it has places.
pub fn finish(m: *Module, counted: bool) Module.Error!void {
    // The library has to be there before anything else runs.
    if (m.o.tsan) try starter(m, try m.quoted(try m.linkName("__tsan_init")), true);
    const c = m.o.coverage;
    if (!counted) return;
    if (c.guards) try announce(m, "__sancov_guards", "__sanitizer_cov_trace_pc_guard_init");
    if (c.counters and c.pcs != .plain) try announce(m, "__sancov_cntrs", "__sanitizer_cov_8bit_counters_init");
    if (c.pcs == .pairs) try announce(m, "__sancov_pcs", "__sanitizer_cov_pcs_init");
}
/// An entry in the list of what runs before `main`.
fn starter(m: *Module, name: []const u8, first: bool) Module.Error!void {
    if (m.format == .macho) {
        try m.print("\t.section __DATA,__mod_init_func,mod_init_funcs\n", .{});
    } else try m.print("\t.section .init_array{s},\"aw\",{c}init_array\n", .{ if (first) ".00000" else ".00002", m.sigil() });
    try m.print("\t.p2align 3\n\t{s} {s}\n", .{ m.pointerData(), name });
}
/// A function that tells the library where all of the section is. Each file has one, and the
/// library is asked to look whether it has heard of the section before.
fn announce(m: *Module, section: []const u8, function: []const u8) Module.Error!void {
    const label = try m.localLabel("SAN");
    const to = try m.quoted(try m.linkName(function));
    const macho = m.format == .macho;
    const a = try m.quoted(if (macho) try m.fmtText("section$start$__DATA${s}", .{section}) else try m.fmtText("__start_{s}", .{section}));
    const b = try m.quoted(if (macho) try m.fmtText("section$end$__DATA${s}", .{section}) else try m.fmtText("__stop_{s}", .{section}));
    try m.section("", .text, false, "");
    try m.alignTo(if (m.arch == .x86_64) 16 else 4);
    if (!macho) try m.print("\t.hidden {s}\n\t.hidden {s}\n", .{ a, b });
    try m.print("{s}:\n", .{label});
    // Whoever goes through the list jumps to it. ARM64: `bti c`.
    if (m.o.branches.landing) try m.print("\t{s}\n", .{if (m.arch == .x86_64) "endbr64" else "hint #34"});
    switch (m.arch) {
        .x86_64 => try m.print("\tleaq {s}(%rip), %rdi\n\tleaq {s}(%rip), %rsi\n\tjmp {s}{s}\n", .{ a, b, to, if (macho) "" else "@PLT" }),
        .aarch64 => if (macho)
            try m.print("\tadrp x0, {s}@PAGE\n\tadd x0, x0, {s}@PAGEOFF\n\tadrp x1, {s}@PAGE\n\tadd x1, x1, {s}@PAGEOFF\n\tb {s}\n", .{ a, a, b, b, to })
        else
            try m.print("\tadrp x0, {s}\n\tadd x0, x0, :lo12:{s}\n\tadrp x1, {s}\n\tadd x1, x1, :lo12:{s}\n\tb {s}\n", .{ a, a, b, b, to }),
        .riscv64 => try m.print("\tlla a0, {s}\n\tlla a1, {s}\n\ttail {s}\n", .{ a, b, to }),
        .loongarch64, .loongarch32 => try m.print("\tla.local $a0, {s}\n\tla.local $a1, {s}\n\tb {s}\n", .{ a, b, to }),
        else => return error.Unsupported, // `withoutCoverage` refused it
    }
    try starter(m, label, false);
}
