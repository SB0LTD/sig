//! Tests of translate-c. In src/ and not beside the translator, so that
//! `sig test` can have this file as root, with the modules `sig_opt`, `sig_asm`, `sig_pdb` and `sig_cxx`.

const std = @import("std");
const cfront = @import("cfront/cfront.sig");
const translate_c = @import("translate_c/translate_c.sig");

test {
    _ = @import("translate_c/number_literal.sig");
    _ = @import("translate_c/ctree.sig");
}

const Case = struct { c: []const u8, sig: []const []const u8, target: []const u8 = "x86_64-linux-gnu", not: []const []const u8 = &.{} };

fn run(arena: std.mem.Allocator, source: []const u8, triple: []const u8, errors: ?*std.sig.ErrorBundle) ![]const u8 {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.c", .data = source });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var diags: std.sig.system.ResolveTargetDiagnostics = .none;
    const target = try std.sig.system.resolveTargetQuery(io, arena, try .parse(.{ .arch_os_abi = triple }), &diags);
    var job: cfront.Job = .{
        .gpa = gpa,
        .arena = arena,
        .io = io,
        .environ_map = &env,
        .target = &target,
        .lib_dir = "lib",
        .language = .c,
        .args = &.{ "-nostdinc", "-isystem", "lib/include", "-c", try std.fmt.allocPrint(arena, ".sig-cache/tmp/{s}/a.c", .{&tmp.sub_path}), "-o", "unused" },
    };
    const text = translate_c.translate(&job) catch |e| {
        if (errors) |to| {
            to.* = try translate_c.errors(gpa, &job);
        } else for (job.messages.items) |m| std.debug.print("{s}:{d}:{d}: {t}: {s}\n", .{ m.path, m.line, m.column, m.kind, m.text });
        return e;
    };
    defer gpa.free(text);
    return arena.dupe(u8, text);
}

/// Every part has to be there, and all of it has to be a program for the parser.
fn check(cases: []const Case) !void {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var bad: u32 = 0;
    for (cases) |case| {
        const text = try run(arena, case.c, case.target, null);
        // Some macros of the compiler itself cannot be translated.
        const own = text[0 .. std.mem.find(u8, text, "pub const __clang__ =") orelse text.len];
        var missing: ?[]const u8 = null;
        for (case.sig) |part| if (std.mem.find(u8, text, part) == null) {
            missing = part;
        };
        for (case.not) |part| if (std.mem.find(u8, own, part) != null) {
            missing = part;
        };
        const tree = try std.sig.Ast.parse(arena, try arena.dupeSentinel(u8, text, 0), .{});
        if (missing == null and tree.errors.len == 0) continue;
        bad += 1;
        // The macros of the compiler are behind the declarations.
        std.debug.print("---- {s}\n---- {d} errors of syntax; about: {s}\n{s}\n", .{ case.c, tree.errors.len, missing orelse "", text[0..@min(text.len, 6000)] });
    }
    try std.testing.expectEqual(0, bad);
}

test "structs, unions and enumerations" {
    try check(&.{
        .{ .c = "enum Foo { FooA = 2, FooB = 5, Foo1 };", .sig = &.{ "pub const FooA: c_int = 2;", "pub const FooB: c_int = 5;", "pub const Foo1: c_int = 6;", "pub const enum_Foo = c_uint;", "pub const Foo = enum_Foo;" } },
        .{ .c = "enum Foo { FooA = 2 };", .target = "x86_64-windows-msvc", .sig = &.{"pub const enum_Foo = c_int;"} },
        .{ .c = "struct Foo { int x; };", .sig = &.{ "pub const struct_Foo = extern struct {", "    x: c_int = 0,", "pub const Foo = struct_Foo;" } },
        .{ .c = "union Foo { short x; double y; } __attribute__((packed));", .sig = &.{ "pub const union_Foo = extern union {", "    x: c_short align(1),", "    y: f64 align(1)," } },
        .{ .c = "typedef enum { FooA, FooB } Foo; typedef struct { int a, b; } Bar;", .sig = &.{ "pub const FooB: c_int = 1;", "pub const Foo = c_uint;", "pub const Bar = extern struct {", "    b: c_int = 0," }, .not = &.{"unnamed_"} },
        .{ .c = "struct comptime { int defer; };", .sig = &.{ "pub const struct_comptime = extern struct {", "    @\"defer\": c_int = 0,", "pub const @\"comptime\" = struct_comptime;" } },
        .{ .c = "struct list { struct list *next; int n; }; struct list *head;", .sig = &.{ "    next: [*c]struct_list = null,", "pub export var head: [*c]struct_list = null;" } },
        .{ .c = "struct opaque; void f(struct opaque *p);", .sig = &.{ "pub const struct_opaque = opaque {", "pub extern fn f(p: ?*struct_opaque) void;" } },
        .{ .c = "struct bits { int a : 3; };", .sig = &.{ "struct demoted to opaque type - has bitfield", "pub const struct_bits = opaque {};" } },
        .{ .c = "struct foo { int x; int y[]; };", .sig = &.{ "    x: c_int = 0,", "    _y: [0]c_int", "pub fn y(_self: anytype)" } },
        .{ .c = "union { int x; char c[4]; } ua = {1}, ub = {.c={'a','b','b','a'}};", .sig = &.{ "const union_unnamed_1 = extern union {", "pub export var ua: union_unnamed_1 = union_unnamed_1{", "    .x = 1,", "    .c = [4]u8{" } },
        .{ .c = "typedef struct Color { unsigned char r, g; } Color; Color c = { 1 };", .sig = &.{ "pub const struct_Color = extern struct {", "pub const Color = struct_Color;", "pub export var c: Color = struct_Color{", "    .r = 1," } },
    });
}

test "names of types stay" {
    try check(&.{
        .{ .c = "typedef unsigned int u32t; u32t a; u32t *p; u32t f(u32t x, const u32t *y);", .sig = &.{ "pub const u32t = c_uint;", "pub export var a: u32t = 0;", "pub export var p: [*c]u32t = null;", "pub extern fn f(x: u32t, y: [*c]const u32t) u32t;" } },
        .{ .c = "#include <stddef.h>\nptrdiff_t d; size_t n[4];", .sig = &.{ "pub export var d: ptrdiff_t = 0;", "pub export var n: [4]usize" } },
        .{ .c = "typedef int (*binary)(int a, int b); binary add; int apply(binary f, int x);", .sig = &.{ "pub const binary = ?*const fn (a: c_int, b: c_int)", "pub export var add: binary = null;", "pub extern fn apply(f: binary, x: c_int) c_int;" } },
        .{ .c = "int printf(const char *restrict fmt, ...); void nothing(void); int old();", .sig = &.{ "pub extern fn printf(noalias fmt: [*c]const u8, ...) c_int;", "pub extern fn nothing() void;", "pub extern fn old(...) c_int;" } },
        .{ .c = "typedef _Atomic(int) AtomicInt;", .sig = &.{"AtomicInt = @compileError("} },
    });
}

test "functions, statements and conversions" {
    try check(&.{
        .{ .c = "int add(int a, int b) { return a + b; }", .sig = &.{ "pub export fn add(arg_a: c_int, arg_b: c_int) c_int {", "    var a = arg_a;", "    return a + b;" } },
        .{ .c = "static int hidden(const int a) { return -a; }", .sig = &.{ "pub fn hidden(a: c_int)", "    return -a;" } },
        .{ .c = "void foo(void) { for (;;) { continue; } }", .sig = &.{ "pub export fn foo() void {\n    while (true) {\n        continue;\n    }\n}" } },
        .{ .c = "void foo(int a) { do { if (a) break; } while (4); do { if (a) break; } while (a); }", .sig = &.{ "        if (a != 0) break;", "        if (!(a != 0)) break;" } },
        .{ .c = "int fib(int n) { int s = 0; for (int i = 0; i < n; i++) { s += i; } while (s > 10) --s; return s ? s : n; }", .sig = &.{ "while (i < n) : (", "s += i;", "while (s > ", "if (s != 0) s else n" } },
        .{ .c = "int pick(int k) { switch (k) { case 1: case 2: return 10; case 3 ... 5: k++; break; default: return 0; } return k; }", .sig = &.{ "switch (k) {", "else =>" } },
        .{ .c = "int foo() {} int main() { int a = 2; }", .sig = &.{ "    return undefined;", "pub export fn main() c_int {", "    return 0;" } },
        .{ .c = "void f(void) __attribute__((noreturn));", .sig = &.{"pub extern fn f() noreturn;"} },
        .{ .c = "int foo(int bar, ...) { return 1; }", .sig = &.{ "TODO unable to translate variadic function, demoted to extern", "pub extern fn foo(bar: c_int, ...) c_int;" } },
        .{ .c = "void f(void) { goto x; x:; }", .sig = &.{ "unable to translate function, demoted to extern", "pub extern fn f() void;" } },
        .{ .c = "unsigned char low(unsigned x) { return x; } double d(int i) { return i; } _Bool b(int *p) { return p; }", .sig = &.{ "@truncate(x)", "@floatFromInt(i)", "p != null" } },
        .{ .c = "int a[3]; int at(unsigned i) { return a[i] + a[1]; } int *end(void) { return a + 3; } long far(int *p, int *q) { return p - q; }", .sig = &.{ "a[i]", "pub export fn end() [*c]c_int" }, .not = &.{"unable to translate"} },
        .{ .c = "struct s { int n; struct { int in; }; }; int get(struct s *p, struct s v) { return p->n + v.n + p->in; }", .sig = &.{ "p.*.n + v.n", "p.*.unnamed_0.in" } },
        .{ .c = "enum e { one = 1 }; int f(void) { return one; } int g(enum e x) { return x == one; }", .sig = &.{ "return one;" }, .not = &.{"unable to translate"} },
        .{ .c = "const char *s = \"a\\n\"; char t[4] = \"ab\"; int z[4] = { 1, 2 };", .sig = &.{ "pub export var s: [*c]const u8 = \"a\\n\";", "pub export var t: [4]u8", "pub export var z: [4]c_int = [2]c_int{", " ++ " } },
        .{ .c = "int count(void) { static int n = 5; return ++n; }", .sig = &.{ "const static_local_n = struct {", "var n: c_int = 5;" } },
        .{ .c = "unsigned size(int x) { return sizeof(x) + sizeof(struct { int a; }) + _Alignof(long); }", .sig = &.{ "@sizeOf(@TypeOf(x))", "@alignOf(c_long)" } },
        .{ .c = "struct p { int x, y; }; int where(void) { return __builtin_offsetof(struct p, y); } int abs1(int x) { return __builtin_abs(x); }", .sig = &.{ "@intFromPtr(&@as(*allowzero struct_p, @ptrFromInt(0)).y)", "__builtin.abs(x)" } },
        .{ .c = "int m(int a, int b) { return ({ int c = a; c + b; }) + (a ?: b) + (a, b); }", .sig = &.{"blk"}, .not = &.{"unable to translate"} },
        .{ .c = "int foo(void); void use(void) { extern int out; int x = foo(); (void)x; out = 'a'; }", .sig = &.{ "extern_local_out", "'a'" } },
        .{ .c = "void f(void) { if (0 && \"error message\") {} }", .sig = &.{"if (false and (@intFromPtr(\"error message\") != 0))"} },
    });
}

test "macros" {
    try check(&.{
        .{ .c = "#define ONE 1\n#define TWICE(x) ((x) * 2)\n#define NAME \"text\"\n#define F 10.0f\n#define HEX 0x10UL\nint a = ONE;", .sig = &.{ "pub export var a: c_int = ONE;", "pub const ONE = @as(c_int, 1);", "pub inline fn TWICE(x: anytype)", "pub const NAME = \"text\";", "pub const F = @as(f32, 10.0);", "pub const HEX = @as(c_ulong, " } },
        .{ .c = "extern float foo;\n#define FOO_NEGATIVE -foo", .sig = &.{ "pub extern var foo: f32;", "pub inline fn FOO_NEGATIVE() @TypeOf(-foo) {" } },
        .{ .c = "#define A 1\n#undef A\n#define B(x) #x\n#define C nobody", .sig = &.{ "unable to translate", "pub const C = @compileError(\"unable to translate macro: undefined identifier `nobody`\");" }, .not = &.{"pub const A ="} },
    });
}

test "other systems, and names from the compiler" {
    try check(&.{
        .{ .c = "long n; __WCHAR_TYPE__ w; char c = 'x';", .target = "x86_64-windows-gnu", .sig = &.{ "pub export var n: c_long = 0;", "pub export var w: c_ushort = 0;" } },
        .{ .c = "#include <stdarg.h>\nint v(const char *f, va_list ap);", .target = "aarch64-macos", .sig = &.{ "pub const va_list =", "pub extern fn v(" } },
        .{ .c = "int __attribute__((stdcall)) f(int a);", .target = "x86-windows-gnu", .sig = &.{"x86_stdcall"} },
        .{ .c = "_Static_assert(1 == 1, \"why\"); int x;", .sig = &.{ "comptime {", "why" } },
    });
}

test "errors of the source" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    var bundle: std.sig.ErrorBundle = .empty;
    defer bundle.deinit(std.testing.allocator);
    try std.testing.expectError(error.Failed, run(arena_state.allocator(), "int a = nobody;\n", "x86_64-linux-gnu", &bundle));
    try std.testing.expect(bundle.errorMessageCount() >= 2);
}
