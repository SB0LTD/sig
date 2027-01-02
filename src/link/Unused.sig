//! Functions that wait until something refers to them. The optimizer puts small ones, and those with
//! one caller, where they are called: often nobody asks for what was compiled of them, and then it
//! does not become part of the program. Callers usually come first, so that few wait.
//!
//! Only for optimized programs that are made once; `--no-gc-sections` keeps everything.

const std = @import("std");
const Allocator = std.mem.Allocator;

const codegen = @import("../codegen.sig");
const InternPool = @import("../InternPool.sig");
const link = @import("../link.sig");
const Zcu = @import("../Zcu.sig");
const Unused = @This();
const Nav = InternPool.Nav.Index;

waiting: std.array_hash_map.Auto(Nav, Waiting) = .empty,
wanted: std.array_hash_map.Auto(Nav, void) = .empty,
/// Of `wanted`: these have been looked for in `waiting`.
seen: usize = 0,
/// Nothing can refer to these any more: the functions are not in the program.
dropped: std.array_hash_map.Auto(Nav, void) = .empty,

const Waiting = struct { func: InternPool.Index, mir: codegen.AnyMir };

pub fn deinit(u: *Unused, zcu: ?*Zcu, gpa: Allocator) void {
    for (u.waiting.values()) |*x| x.mir.deinit(zcu.?);
    u.waiting.deinit(gpa);
    u.wanted.deinit(gpa);
    u.dropped.deinit(gpa);
    u.* = undefined;
}

pub fn applies(lf: *const link.File) bool {
    const comp = lf.comp;
    if (comp.config.incremental or lf.gc_sections == false or comp.config.any_fuzz) return false;
    if (comp.root_mod.optimize_mode == .debug) return false;
    return switch (lf.tag) {
        .elf, .elf2, .coff, .macho, .wasm => true,
        else => false,
    };
}

/// Something refers to `nav`.
pub fn want(lf: *link.File, nav: Nav) link.Error!void {
    if (!applies(lf)) return;
    const zcu = lf.comp.zcu orelse return;
    const ip = &zcu.intern_pool;
    try add(lf, nav);
    // Another name of a function.
    const resolved = ip.getNav(nav).resolved orelse return;
    if (resolved.value == .none) return;
    switch (ip.indexToKey(resolved.value)) {
        .func => |f| try add(lf, f.owner_nav),
        else => {},
    }
}
fn add(lf: *link.File, nav: Nav) link.Error!void {
    if (lf.unused.dropped.contains(nav)) return lf.comp.link_diags.fail("something refers to '{f}', which was left out", .{
        lf.comp.zcu.?.intern_pool.getNav(nav).fqn.fmt(&lf.comp.zcu.?.intern_pool),
    });
    try lf.unused.wanted.put(lf.comp.gpa, nav, {});
}

/// Everything is written.
pub fn finish(lf: *link.File) Allocator.Error!void {
    const u = &lf.unused;
    const gpa = lf.comp.gpa;
    try u.dropped.ensureUnusedCapacity(gpa, u.waiting.count());
    for (u.waiting.keys(), u.waiting.values()) |nav, *x| {
        u.dropped.putAssumeCapacity(nav, {});
        x.mir.deinit(lf.comp.zcu.?);
    }
    u.waiting.clearAndFree(gpa);
}

/// Keeps `mir` and returns true if nothing has asked for the function yet.
pub fn hold(lf: *link.File, func: InternPool.Index, nav: Nav, mir: codegen.AnyMir) Allocator.Error!bool {
    if (!applies(lf) or lf.unused.wanted.contains(nav)) return false;
    try lf.unused.waiting.putNoClobber(lf.comp.gpa, nav, .{ .func = func, .mir = mir });
    return true;
}

/// Writes what has been asked for meanwhile, and what that asks for.
pub fn release(lf: *link.File, pt: Zcu.PerThread) link.Error!void {
    const u = &lf.unused;
    while (u.seen < u.wanted.count()) {
        const nav = u.wanted.keys()[u.seen];
        u.seen += 1;
        var x = (u.waiting.fetchSwapRemove(nav) orelse continue).value;
        defer x.mir.deinit(pt.zcu);
        try lf.updateFunc(pt, x.func, &x.mir);
    }
}
