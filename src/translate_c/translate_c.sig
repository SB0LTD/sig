//! C to Sig in this process: zpm's C front end reads the file (src/cfront/cpp.sig starts it, with
//! the options of a C file), reader.sig makes the tree of ctree.sig from that, Translator.sig
//! writes it in Sig.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ErrorBundle = std.sig.ErrorBundle;
const cxx = @import("sig_cxx");
const cfront = @import("../cfront/cfront.sig");
const ctree = @import("ctree.sig");
const reader = @import("reader.sig");
const Translator = @import("Translator.sig");

const State = struct {
    job: *cfront.Job,
    /// Owned by `job.gpa`.
    result: ?[]u8 = null,

    fn run(ctx: *anyopaque, p: *cxx.parser.Parser, pp: *const cxx.pp.Preprocessor) error{ OutOfMemory, NoSpace }!void {
        const s: *State = @ptrCast(@alignCast(ctx));
        const gpa = s.job.gpa;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var tree: ctree.Tree = .{ .target = s.job.target, .char_signed = p.u.target.charSigned(), .pp = pp };
        try reader.read(arena.allocator(), p.u, &tree);
        if (s.result) |old| gpa.free(old);
        s.result = null;
        s.result = try Translator.translate(.{
            .gpa = gpa,
            .tree = &tree,
            .pub_static = true,
            .func_bodies = true,
            .keep_macro_literals = true,
            .default_init = true,
            .strict_flex_arrays = .@"2",
        });
    }
};

/// The file of `job` in Sig, owned by `job.gpa`. What is wrong with it is in `job.messages`.
pub fn translate(job: *cfront.Job) cfront.Error![]u8 {
    var state: State = .{ .job = job };
    errdefer if (state.result) |text| job.gpa.free(text);
    job.reader = .{ .ctx = &state, .run = State.run };
    defer job.reader = null;
    try cfront.compile(job);
    return state.result orelse return job.fail("translate-c: nothing was read", .{});
}

/// The errors of `job` with their notes; warnings are left out.
pub fn errors(gpa: Allocator, job: *const cfront.Job) Allocator.Error!ErrorBundle {
    var bundle: ErrorBundle.Wip = try .init(gpa);
    errdefer bundle.deinit();
    try bundle.addRootErrorMessage(.{ .msg = try bundle.addString("translation failure") });
    var notes: std.ArrayList(ErrorBundle.ErrorMessage) = .empty;
    defer notes.deinit(gpa);
    const list = job.messages.items;
    var i: usize = 0;
    while (i < list.len) {
        const first = i;
        i += 1;
        while (i < list.len and list[i].kind == .note) i += 1;
        if (list[first].kind != .@"error") continue;
        notes.clearRetainingCapacity();
        for (list[first + 1 .. i]) |*m| try notes.append(gpa, try entry(&bundle, m));
        var head = try entry(&bundle, &list[first]);
        head.notes_len = @intCast(notes.items.len);
        try bundle.addRootErrorMessageWithNotes(head, notes.items);
    }
    return bundle.toOwnedBundle("");
}
fn entry(bundle: *ErrorBundle.Wip, m: *const cfront.Message) Allocator.Error!ErrorBundle.ErrorMessage {
    return .{
        .msg = try bundle.addString(m.text),
        .src_loc = if (m.line == 0) .none else try bundle.addSourceLocation(.{
            .src_path = try bundle.addString(m.path),
            .line = m.line - 1,
            .column = m.column -| 1,
            .span_start = 0,
            .span_main = 0,
            .span_end = 0,
        }),
    };
}
