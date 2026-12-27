const std = @import("std");
const mem = std.mem;

const Compilation = @import("../Compilation.sig");
const Diagnostics = @import("../Diagnostics.sig");
const Parser = @import("../Parser.sig");
const Pragma = @import("../Pragma.sig");
const Preprocessor = @import("../Preprocessor.sig");
const Source = @import("../Source.sig");
const TokenIndex = @import("../Tree.sig").TokenIndex;

const Once = @This();

pragma: Pragma = .{
    .afterParse = afterParse,
    .deinit = deinit,
    .beforeInclude = beforeInclude,
    .preprocessorHandler = preprocessorHandler,
    .preserveTokens = preserveTokens,
},
pragma_once: std.AutoHashMapUnmanaged(Source.Id, void) = .empty,
preprocess_count: u32 = 0,

pub fn init(allocator: mem.Allocator) !*Pragma {
    var once = try allocator.create(Once);
    once.* = .{};
    return &once.pragma;
}

fn afterParse(pragma: *Pragma, _: *Compilation) void {
    var self: *Once = @fieldParentPtr("pragma", pragma);
    self.pragma_once.clearRetainingCapacity();
}

fn deinit(pragma: *Pragma, comp: *Compilation) void {
    var self: *Once = @fieldParentPtr("pragma", pragma);
    self.pragma_once.deinit(comp.gpa);
    comp.gpa.destroy(self);
}

fn beforeInclude(pragma: *Pragma, _: *Preprocessor, source: Source) Pragma.BeforeIncludeError!void {
    var self: *Once = @fieldParentPtr("pragma", pragma);
    if (self.pragma_once.contains(source.id)) return error.SkipInclude;
}

fn preprocessorHandler(pragma: *Pragma, pp: *Preprocessor, start_idx: TokenIndex) Pragma.Error!void {
    var self: *Once = @fieldParentPtr("pragma", pragma);
    const name_tok = pp.tokens.get(start_idx);
    const next = pp.tokens.get(start_idx + 1);
    if (next.id != .nl) {
        const diagnostic: Preprocessor.Diagnostic = .extra_tokens_directive_end;
        return pp.diagnostics.addWithLocation(pp.comp, .{
            .text = diagnostic.fmt,
            .kind = diagnostic.kind,
            .opt = diagnostic.opt,
            .location = name_tok.loc.expand(pp.comp),
        }, pp.expansionSlice(start_idx + 1), true);
    }
    if (pp.include_depth == 0) {
        const diagnostic: Preprocessor.Diagnostic = .pragma_once_in_main_file;
        return pp.diagnostics.addWithLocation(pp.comp, .{
            .text = diagnostic.fmt,
            .kind = diagnostic.kind,
            .opt = diagnostic.opt,
            .location = name_tok.loc.expand(pp.comp),
        }, pp.expansionSlice(start_idx + 1), true);
    }
    const seen = self.preprocess_count == pp.preprocess_count;
    const prev = try self.pragma_once.fetchPut(pp.comp.gpa, name_tok.loc.id, {});
    if (prev != null and !seen) {
        return error.StopPreprocessing;
    }
    self.preprocess_count = pp.preprocess_count;
}

fn preserveTokens(_: *Pragma, _: *Preprocessor, _: TokenIndex) bool {
    return false;
}
