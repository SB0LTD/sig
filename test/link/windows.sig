pub fn addCases(ctx: *LinkContext) void {
    if (ctx.target.result.isMinGW())
        addMingwCases(ctx);

    if (ctx.includeTest("static-lib")) |case| {
        const obj1 = case.addObject(.{
            .name = "obj1",
            .name_prefix = false,
            .c_source_bytes =
            \\int foo1 = 1;
            \\int foo2 = 2;
            \\unsigned int fooBar() {
            \\  return foo1 + foo2;
            \\}
            ,
        });
        const obj2 = case.addObject(.{
            .name = "this_is_a_long_name",
            .name_prefix = false,
            .sig_source_bytes =
            \\fn fooWeak() callconv(.c) usize {
            \\    return 0xaabbccddaabbccdd;
            \\}
            \\export var foo_array: [2]u16 = .{ 0xffff, 0xabcd };
            \\export var foo_strong: usize = 0x1122334411223344;
            \\comptime {
            \\    @export(&fooWeak, .{ .name = "fooWeak", .linkage = .weak });
            \\    @export(&foo_strong, .{ .name = "foo_strong_alias", .linkage = .strong });
            \\}
            ,
        });

        const lib = case.addLibrary(.static, .{
            .name = "lib",
            .name_prefix = false,
        });
        lib.root_module.addObject(obj1);
        lib.root_module.addObject(obj2);

        case.verifyObjdump(lib.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--filter=name ~ \"foo\"",
        }, .{});

        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern fn fooBar() c_uint;
            \\extern fn fooWeak() usize;
            \\extern var foo_array: [2]u16;
            \\extern var foo_strong: usize;
            \\extern var foo_strong_alias: usize;
            \\pub fn main() !u8 {
            \\    return @intFromBool(0xcd003365cd00df35 != fooBar() +
            \\        fooWeak() +
            \\        foo_array[1] +
            \\        foo_strong +
            \\        foo_strong_alias);
            \\}
            ,
        });
        exe.root_module.linkLibrary(lib);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    if (ctx.includeTest("tls")) |case| {
        const obj = case.addObject(.{
            .name = "obj",
            .sig_source_bytes =
            \\threadlocal var threadlocal_var: u32 = 1234;
            \\threadlocal var threadlocal_arr: [4]u16 = .{ 0x1111, 0x2222, 0x3333, 0x4444, };
            \\export fn threadlocal_read(a: *u32, b: *u16) void {
            \\    a.* = threadlocal_var;
            \\    b.* = threadlocal_arr[3];
            \\}
            \\export fn threadlocal_write(a: u32, b: u16) void {
            \\    threadlocal_var = a;
            \\    threadlocal_arr[3] = b;
            \\}
            ,
        });

        case.verifyObjdump(obj.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--filter=name ~ \"threadlocal\" or name ~ \"tls\"",
        }, .{});

        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern fn threadlocal_read(a: *u32, b: *u16) void;
            \\extern fn threadlocal_write(a: u32, b: u16) void;
            \\threadlocal var threadlocal_foo: u64 = 0xcafecafecafecafe;
            \\pub fn main() !u8 {
            \\    var a: u32 = undefined;
            \\    var b: u16 = undefined;
            \\    threadlocal_read(&a, &b);
            \\    if (a != 1234 or b != 0x4444) return 1;
            \\    if (threadlocal_foo != 0xcafecafecafecafe) return 2;
            \\    threadlocal_write(0xabcdabcd, 0x5555);
            \\    threadlocal_foo = 1;
            \\    threadlocal_read(&a, &b);
            \\    if (a != 0xabcdabcd or b != 0x5555) return 3;
            \\    if (threadlocal_foo != 1) return 4;
            \\    return 0;
            \\}
            ,
        });
        exe.root_module.addObject(obj);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    if (ctx.includeTest("dynamic-lib-code")) |case| {
        const lib = case.addLibrary(.dynamic, .{
            .name = "lib",
            .sig_source_bytes =
            \\export fn foo1() callconv(.c) u64 {
            \\    return 0x1122334411223344;
            \\}
            \\export fn foo2() callconv(.c) u64 {
            \\    return 0xaabbccddaabbccdd;
            \\}
            ,
        });

        case.verifyObjdump(lib.getEmittedBin(), &.{
            "-s",
            "--exports",
            "--filter=name ~ \"foo\"",
        }, .{ .os = true });

        if (ctx.target.result.os.tag == .windows) {
            case.verifyObjdump(lib.getEmittedImplib(), &.{
                "-s",
                "--exports",
                "--sort=name",
                "--filter=name ~ \"foo\"",
                "--archive-symbol-filter=foo",
            }, .{ .sub_name = "implib", .os = true, .arch = true });
        }

        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern fn foo1() u64;
            \\pub fn main() !u8 {
            \\    const foo2 = @extern(
            \\        *const fn () callconv(.c) u64,
            \\        .{ .name = "foo2", .is_dll_import = true },
            \\    );
            \\    return @intFromBool(0xbbde0021bbde0021 != foo1() + foo2());
            \\}
            ,
        });
        exe.root_module.linkLibrary(lib);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    if (ctx.includeTest("dynamic-lib-data")) |case| {
        const lib = case.addLibrary(.dynamic, .{
            .name = "lib",
            .sig_source_bytes =
            \\export var foo_array: [2]u16 = .{ 0xffff, 0xabcd };
            \\export var foo_strong: usize = 0x1122334411223344;
            \\comptime {
            \\    @export(&foo_strong, .{ .name = "foo_strong_alias", .linkage = .strong });
            \\}
            ,
        });

        case.verifyObjdump(lib.getEmittedBin(), &.{
            "-s",
            "--exports",
            "--filter=name ~ \"foo\"",
        }, .{});

        if (ctx.target.result.os.tag == .windows) {
            case.verifyObjdump(lib.getEmittedImplib(), &.{
                "-s",
                "--exports",
                "--sort=name",
                "--filter=name ~ \"foo\"",
                "--archive-symbol-filter=foo",
            }, .{ .sub_name = "implib", .os = true, .arch = true });
        }

        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\pub fn main() !u8 {
            \\    const foo_array = @extern(*[2]u16, .{ .name = "foo_array", .is_dll_import = true });
            \\    const foo_strong = @extern(*usize, .{ .name = "foo_strong", .is_dll_import = true });
            \\    const foo_strong_alias = @extern(*usize, .{ .name = "foo_strong_alias", .is_dll_import = true });
            \\    return @intFromBool(0x2244668822451255 !=
            \\        foo_array[1] +
            \\            foo_strong.* +
            \\            foo_strong_alias.*);
            \\}
            ,
        });
        exe.root_module.linkLibrary(lib);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    if (ctx.includeTest("abs-symbol")) |case| {
        const abs = case.addObject(.{
            .name = "abs",
            .asm_source_bytes =
            \\.globl foo
            \\foo = 0xcafecafe
            \\
            ,
        });

        const abs_reloc = case.addObject(.{
            .name = "abs_reloc",
            .asm_source_bytes =
            \\.data
            \\.globl foo_copy
            \\foo_copy:
            \\.long foo
            ,
        });

        case.verifyObjdump(abs_reloc.getEmittedBin(), &.{
            "-s",
            "--relocs",
        }, .{ .arch = true });

        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern var foo_copy: u32;
            \\pub fn main() !u8 {
            \\    return @intFromBool(foo_copy != 0xcafecafe);
            \\}
            ,
        });
        exe.root_module.addObject(abs);
        exe.root_module.addObject(abs_reloc);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });

        {
            const exe_reloc_err = case.addExecutable(.{
                .name = "test-reloc-err",
                .sig_source_bytes =
                \\extern const foo: u32;
                \\pub fn main() !u8 {
                \\    return @intFromBool(foo != 0xcafecafe);
                \\}
                ,
            });
            // More than 2 GiB from any image.
            exe_reloc_err.root_module.addObject(case.addObject(.{
                .name = "abs-far",
                .asm_source_bytes =
                \\.globl foo
                \\foo = 0x1000
                \\
                ,
            }));
            case.expectLinkErrors(exe_reloc_err, .{
                .contains = "error: symbol foo is out of reach for /?/",
            });
        }
    }

    // The stack is walked through functions of both compilers, with what each says about them.
    if (ctx.includeTest("unwind")) |case| {
        const obj = case.addObject(.{
            .name = "obj",
            .c_source_bytes =
            \\unsigned long long through_c(unsigned long long (*f)(void)) {
            \\    volatile char room[200];
            \\    room[0] = 1;
            \\    return f() + room[0];
            \\}
            ,
        });
        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\const std = @import("std");
            \\extern fn through_c(f: *const fn () callconv(.c) u64) u64;
            \\fn capture() callconv(.c) u64 {
            \\    var addresses: [32]usize = undefined;
            \\    const trace = std.debug.captureCurrentStackTrace(.{}, &addresses);
            \\    const begin = @intFromPtr(&outer);
            \\    for (trace.return_addresses) |address| {
            \\        if (address > begin and address < begin + 0x400) return 1;
            \\    }
            \\    return 0;
            \\}
            \\noinline fn outer(n: u64) u64 {
            \\    return through_c(&capture) + n;
            \\}
            \\pub fn main() u8 {
            \\    return @intFromBool(outer(41) != 43);
            \\}
            ,
        });
        exe.root_module.addObject(obj);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    // C keeps values in xmm6 to xmm15 during a call.
    if (ctx.target.result.cpu.arch == .x86_64) if (ctx.includeTest("vector-registers")) |case| {
        const obj = case.addObject(.{
            .name = "obj",
            .asm_source_bytes =
            \\.text
            \\.globl vectors_after_call
            \\vectors_after_call:
            \\    subq $200, %rsp
            \\    movaps %xmm6, 32(%rsp)
            \\    movaps %xmm7, 48(%rsp)
            \\    movaps %xmm8, 64(%rsp)
            \\    movaps %xmm9, 80(%rsp)
            \\    movaps %xmm10, 96(%rsp)
            \\    movaps %xmm11, 112(%rsp)
            \\    movaps %xmm12, 128(%rsp)
            \\    movaps %xmm13, 144(%rsp)
            \\    movaps %xmm14, 160(%rsp)
            \\    movaps %xmm15, 176(%rsp)
            \\    pcmpeqd %xmm6, %xmm6
            \\    pcmpeqd %xmm7, %xmm7
            \\    pcmpeqd %xmm8, %xmm8
            \\    pcmpeqd %xmm9, %xmm9
            \\    pcmpeqd %xmm10, %xmm10
            \\    pcmpeqd %xmm11, %xmm11
            \\    pcmpeqd %xmm12, %xmm12
            \\    pcmpeqd %xmm13, %xmm13
            \\    pcmpeqd %xmm14, %xmm14
            \\    pcmpeqd %xmm15, %xmm15
            \\    callq *%rcx
            \\    pcmpeqd %xmm0, %xmm0
            \\    pand %xmm6, %xmm0
            \\    pand %xmm7, %xmm0
            \\    pand %xmm8, %xmm0
            \\    pand %xmm9, %xmm0
            \\    pand %xmm10, %xmm0
            \\    pand %xmm11, %xmm0
            \\    pand %xmm12, %xmm0
            \\    pand %xmm13, %xmm0
            \\    pand %xmm14, %xmm0
            \\    pand %xmm15, %xmm0
            \\    pmovmskb %xmm0, %eax
            \\    movaps 32(%rsp), %xmm6
            \\    movaps 48(%rsp), %xmm7
            \\    movaps 64(%rsp), %xmm8
            \\    movaps 80(%rsp), %xmm9
            \\    movaps 96(%rsp), %xmm10
            \\    movaps 112(%rsp), %xmm11
            \\    movaps 128(%rsp), %xmm12
            \\    movaps 144(%rsp), %xmm13
            \\    movaps 160(%rsp), %xmm14
            \\    movaps 176(%rsp), %xmm15
            \\    addq $200, %rsp
            \\    retq
            \\
            ,
        });
        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern fn vectors_after_call(f: *const fn () callconv(.c) void) u32;
            \\var count: u32 = 0;
            \\noinline fn clear() void {
            \\    asm volatile (
            \\        \\pxor %%xmm6, %%xmm6
            \\        \\pxor %%xmm7, %%xmm7
            \\        \\pxor %%xmm8, %%xmm8
            \\        \\pxor %%xmm9, %%xmm9
            \\        \\pxor %%xmm10, %%xmm10
            \\        \\pxor %%xmm11, %%xmm11
            \\        \\pxor %%xmm12, %%xmm12
            \\        \\pxor %%xmm13, %%xmm13
            \\        \\pxor %%xmm14, %%xmm14
            \\        \\pxor %%xmm15, %%xmm15
            \\        :
            \\        :
            \\        : .{ .xmm6 = true, .xmm7 = true, .xmm8 = true, .xmm9 = true, .xmm10 = true, .xmm11 = true, .xmm12 = true, .xmm13 = true, .xmm14 = true, .xmm15 = true });
            \\    count += 1;
            \\}
            \\fn nothing() callconv(.c) void {}
            \\fn direct() callconv(.c) void {
            \\    asm volatile ("pxor %%xmm7, %%xmm7"
            \\        :
            \\        :
            \\        : .{ .xmm7 = true });
            \\}
            \\fn indirect() callconv(.c) void {
            \\    if (count == 0) clear();
            \\}
            \\pub fn main() u8 {
            \\    if (vectors_after_call(&nothing) != 0xffff) return 1;
            \\    if (vectors_after_call(&direct) != 0xffff) return 2;
            \\    if (vectors_after_call(&indirect) != 0xffff) return 3;
            \\    return @intFromBool(count != 1);
            \\}
            ,
        });
        exe.root_module.addObject(obj);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    };

    // Directives, sections sorted by what follows the `$`, and data that several objects define.
    if (ctx.includeTest("c-objects")) |case| {
        const first = case.addObject(.{
            .name = "first",
            .asm_source_bytes =
            \\.section .drectve,"yn"
            \\.ascii " /ALTERNATENAME:missing=fallback"
            \\.data
            \\.globl fallback
            \\fallback:
            \\.long 99
            \\.section .list$b,"dr"
            \\.p2align 2
            \\.long 2
            \\
            ,
        });
        const second = case.addObject(.{
            .name = "second",
            .asm_source_bytes =
            \\.section .list$a,"dr"
            \\.p2align 2
            \\.globl list_start
            \\list_start:
            \\.long 1
            \\
            ,
        });
        const third = case.addObject(.{
            .name = "third",
            .c_source_bytes =
            \\__declspec(selectany) int shared = 3;
            \\int *third_shared(void) { return &shared; }
            ,
        });
        const fourth = case.addObject(.{
            .name = "fourth",
            .c_source_bytes =
            \\__declspec(selectany) int shared = 3;
            \\int *fourth_shared(void) { return &shared; }
            ,
        });
        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern var missing: u32;
            \\extern const list_start: [2]u32;
            \\extern fn third_shared() *c_int;
            \\extern fn fourth_shared() *c_int;
            \\pub fn main() u8 {
            \\    if (missing != 99) return 1;
            \\    if (list_start[0] != 1 or list_start[1] != 2) return 2;
            \\    if (third_shared() != fourth_shared()) return 3;
            \\    if (third_shared().* != 3) return 4;
            \\    return 0;
            \\}
            ,
        });
        for ([_]*std.Build.Step.Compile{ first, second, third, fourth }) |obj| exe.root_module.addObject(obj);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    // Those of a C object get their memory from the same directory.
    if (ctx.target.result.abi == .msvc) if (ctx.includeTest("c-threadlocal")) |case| {
        const obj = case.addObject(.{
            .name = "obj",
            .c_source_bytes =
            \\__declspec(thread) int c_value = 5;
            \\int next_value(void) { c_value = c_value + 1; return c_value; }
            ,
        });
        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\const std = @import("std");
            \\extern fn next_value() c_int;
            \\threadlocal var ours: u64 = 0x1234;
            \\var result: u8 = 9;
            \\fn check() void {
            \\    result = if (ours != 0x1234) 1 else if (next_value() != 6) 2 else 0;
            \\    ours = 1;
            \\}
            \\pub fn main() !u8 {
            \\    check();
            \\    if (result != 0) return result;
            \\    const thread = try std.Thread.spawn(.{}, check, .{});
            \\    thread.join();
            \\    return result;
            \\}
            ,
        });
        exe.root_module.addObject(obj);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    };

    if (ctx.includeTest("definition-file")) |case| {
        const files = ctx.b.addWriteFiles();
        const lib = case.addLibrary(.dynamic, .{
            .name = "lib",
            .sig_source_bytes =
            \\export fn original() u32 {
            \\    return 40;
            \\}
            \\export fn numbered() u32 {
            \\    return 2;
            \\}
            \\export fn again() u32 {
            \\    return 1;
            \\}
            \\export fn hidden() u32 {
            \\    return 3;
            \\}
            ,
        });
        lib.win32_module_definition = files.add("lib.def",
            \\EXPORTS
            \\renamed=original
            \\numbered @7 NONAME
            \\again == renamed
            \\hidden PRIVATE
            \\ticks=KERNEL32.GetTickCount
            \\
        );
        lib.win32_module_definition.?.addStepDependencies(&lib.step);
        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern fn renamed() u32;
            \\extern fn again() u32;
            \\extern "kernel32" fn GetModuleHandleA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
            \\extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
            \\pub fn main() u8 {
            \\    if (renamed() != 40) return 1;
            \\    const lib = GetModuleHandleA("definition-file-lib.dll") orelse return 2;
            \\    const address = GetProcAddress(lib, @ptrFromInt(7)) orelse return 3;
            \\    const numbered: *const fn () callconv(.c) u32 = @ptrCast(@alignCast(address));
            \\    if (numbered() != 2) return 4;
            \\    if (GetProcAddress(lib, "ticks") == null) return 5;
            \\    if (GetProcAddress(lib, "hidden") == null) return 6;
            \\    // The import library leads to the other function.
            \\    if (again() != 40) return 7;
            \\    return 0;
            \\}
            ,
        });
        exe.root_module.linkLibrary(lib);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    // An object file has the option.
    if (ctx.includeTest("delay-load")) |case| {
        const lib = case.addLibrary(.dynamic, .{
            .name = "lib",
            .sig_source_bytes =
            \\export fn sum(a: u32, b: u32, c: u32, d: u32, e: u32) u32 {
            \\    return a + 2 * b + 3 * c + 4 * d + 5 * e;
            \\}
            \\export fn half(x: f64) f64 {
            \\    return x / 2;
            \\}
            ,
        });
        const obj = case.addObject(.{
            .name = "obj",
            .asm_source_bytes =
            \\.section .drectve,"yn"
            \\.ascii " /DELAYLOAD:delay-load-lib.dll"
            \\
            ,
        });
        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern fn sum(a: u32, b: u32, c: u32, d: u32, e: u32) u32;
            \\extern fn half(x: f64) f64;
            \\extern const __ImageBase: u8;
            \\extern "kernel32" fn GetModuleHandleA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
            \\extern "kernel32" fn LoadLibraryA(name: [*:0]const u8) callconv(.winapi) ?*anyopaque;
            \\extern "kernel32" fn GetProcAddress(module: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
            \\const Descriptor = extern struct {
            \\    attributes: u32,
            \\    name: u32,
            \\    handle: u32,
            \\    slots: u32,
            \\    names: u32,
            \\    bound: u32,
            \\    unload: u32,
            \\    timestamp: u32,
            \\};
            \\var calls: u32 = 0;
            \\// What the C library has for this.
            \\export fn __delayLoadHelper2(descriptor: *const Descriptor, slot: *?*const anyopaque) callconv(.winapi) ?*const anyopaque {
            \\    calls += 1;
            \\    const base = @intFromPtr(&__ImageBase);
            \\    const index = (@intFromPtr(slot) - (base + descriptor.slots)) / 8;
            \\    const names: [*]const u64 = @ptrFromInt(base + descriptor.names);
            \\    const lib = LoadLibraryA(@ptrFromInt(base + descriptor.name)) orelse return null;
            \\    slot.* = GetProcAddress(lib, @ptrFromInt(base + @as(usize, @intCast(names[index])) + 2));
            \\    return slot.*;
            \\}
            \\pub fn main() u8 {
            \\    if (GetModuleHandleA("delay-load-lib.dll") != null) return 1;
            \\    // The arguments have to survive the helper.
            \\    if (sum(1, 2, 3, 4, 5) != 55) return 2;
            \\    if (GetModuleHandleA("delay-load-lib.dll") == null) return 3;
            \\    if (half(5) != 2.5) return 4;
            \\    if (sum(5, 4, 3, 2, 1) != 35 or half(3) != 1.5) return 5;
            \\    return @intFromBool(calls != 2);
            \\}
            ,
        });
        exe.root_module.addObject(obj);
        exe.root_module.linkLibrary(lib);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    // A library of one object file with a section for each function: nobody misses what an unused one
    // needs, and the unwind data of the others still is right.
    if (ctx.includeTest("unused-functions")) |case| {
        const lib = case.addLibrary(.static, .{
            .name = "lib",
            .sig_source_bytes =
            \\extern fn missing() void;
            \\var calls: u32 = 0;
            \\export fn used(x: u32) u32 {
            \\    calls += 1;
            \\    return @call(.never_inline, helper, .{x}) + calls;
            \\}
            \\fn helper(x: u32) u32 {
            \\    var list: [64]u32 = @splat(x);
            \\    const p: *volatile [64]u32 = &list;
            \\    p[x % 64] += 1;
            \\    return p[x % 64];
            \\}
            \\export fn unused() [*:0]const u8 {
            \\    missing();
            \\    return "never in the program";
            \\}
            ,
        });
        lib.function_sections = true;
        lib.data_sections = true;
        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\const std = @import("std");
            \\const builtin = @import("builtin");
            \\extern fn used(x: u32) u32;
            \\pub fn main() u8 {
            \\    if (used(41) != 43) return 1;
            \\    if (builtin.cpu.arch == .x86) return 0;
            \\    var base: usize = undefined;
            \\    var history: std.os.windows.UNWIND_HISTORY_TABLE = std.mem.zeroes(std.os.windows.UNWIND_HISTORY_TABLE);
            \\    const entry = std.os.windows.ntdll.RtlLookupFunctionEntry(@intFromPtr(&used), &base, &history) orelse return 2;
            \\    return @intFromBool(base + entry.BeginAddress != @intFromPtr(&used));
            \\}
            ,
        });
        exe.link_gc_sections = true;
        exe.root_module.linkLibrary(lib);
        case.addRunArtifact(exe).addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    // Equal functions are one where that is asked for.
    if (ctx.includeTest("identical-functions")) |case| {
        const obj = case.addObject(.{
            .name = "obj",
            .strip = true,
            .c_source_bytes =
            \\int first(int x) { return x * 3 + 1; }
            \\int second(int x) { return x * 3 + 1; }
            \\int third(int x) { return x * 5 + 1; }
            \\void *address(int which) {
            \\  return which == 0 ? (void *)first : which == 1 ? (void *)second : (void *)third;
            \\}
            ,
            // What is checked for undefined behavior names its place in the source.
            .c_source_flags = &.{ "-O1", "-ffunction-sections", "-fno-sanitize=undefined" },
        });
        const main = ctx.b.addWriteFiles().add("main.sig",
            \\extern fn first(x: c_int) c_int;
            \\extern fn second(x: c_int) c_int;
            \\extern fn third(x: c_int) c_int;
            \\extern fn address(which: c_int) *anyopaque;
            \\pub fn main() u8 {
            \\    if (first(2) != 7 or second(3) != 10 or third(2) != 11) return 1;
            \\    if (address(0) != address(1)) return 2;
            \\    return @intFromBool(address(0) == address(2));
            \\}
        );
        const exe = case.addLinkCommand("test.exe", &.{ main, obj.getEmittedBin() }, &.{ "-fstrip", "--icf=all" });
        case.addRunFile(exe).addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    if (ctx.includeTest("uefi")) |case| {
        const image = case.addExecutable(.{
            .name = "image",
            .sig_source_bytes =
            \\pub fn main() void {}
            ,
        });
        image.root_module.resolved_target = ctx.b.resolveTargetQuery(.{
            .cpu_arch = ctx.target.result.cpu.arch,
            .os_tag = .uefi,
        });
        image.root_module.link_libc = false;
        // No firmware here: another program reads what the firmware would.
        const check = case.addExecutable(.{
            .name = "check",
            .sig_source_bytes =
            \\const std = @import("std");
            \\const builtin = @import("builtin");
            \\fn read(comptime T: type, bytes: []const u8, at: usize) T {
            \\    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .little);
            \\}
            \\pub fn main(init: std.process.Init) !void {
            \\    const arena = init.arena.allocator();
            \\    const args = try init.minimal.args.toSlice(arena);
            \\    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);
            \\    const signature = read(u32, file, 0x3c);
            \\    if (!std.mem.eql(u8, file[signature..][0..4], "PE\x00\x00")) return error.Signature;
            \\    const header = file[signature + 4 ..];
            \\    const machine: u16 = if (builtin.cpu.arch == .aarch64) 0xaa64 else 0x8664;
            \\    if (read(u16, header, 0) != machine) return error.Machine;
            \\    const optional = header[20..];
            \\    if (read(u16, optional, 0) != 0x20b) return error.Magic;
            \\    if (read(u16, optional, 68) != 10) return error.Subsystem;
            \\    // Nobody loads libraries for it.
            \\    if (read(u32, optional, 112 + 8) != 0) return error.Imports;
            \\    const entry = read(u32, optional, 16);
            \\    const table = optional[read(u16, header, 16)..];
            \\    for (0..read(u16, header, 2)) |i| {
            \\        const section = table[40 * i ..][0..40];
            \\        const start = read(u32, section, 12);
            \\        const size = read(u32, section, 16);
            \\        if (@as(u64, read(u32, section, 20)) + size > file.len) return error.SectionOutsideFile;
            \\        if (entry < start or entry - start >= size) continue;
            \\        if (read(u32, section, 36) & 0x2000_0000 == 0) return error.EntryNotExecutable;
            \\        return;
            \\    }
            \\    return error.Entry;
            \\}
            ,
        });
        const run = case.addRunArtifact(check);
        run.addArtifactArg(image);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    // More relocations in a section than its header can count, and thousands of functions.
    if (ctx.includeTest("large-program")) |case| {
        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\const Function = *const fn (x: u32) callconv(.c) u32;
            \\fn Numbered(comptime n: u32) type {
            \\    return struct {
            \\        fn call(x: u32) callconv(.c) u32 {
            \\            return x *% (n | 1) +% n;
            \\        }
            \\    };
            \\}
            \\const different: [2000]Function = blk: {
            \\    @setEvalBranchQuota(1_000_000);
            \\    var table: [2000]Function = undefined;
            \\    for (&table, 0..) |*function, i| function.* = &Numbered(i).call;
            \\    break :blk table;
            \\};
            \\var functions: [70_000]Function = blk: {
            \\    @setEvalBranchQuota(1_000_000);
            \\    var table: [70_000]Function = undefined;
            \\    for (&table, 0..) |*function, i| function.* = different[i % different.len];
            \\    break :blk table;
            \\};
            \\var bytes: [4 << 20]u8 = @splat(7);
            \\pub fn main() u8 {
            \\    for (&functions, 0..) |function, i| {
            \\        const n: u32 = @intCast(i % different.len);
            \\        if (function(9) != 9 *% (n | 1) +% n) return 1;
            \\    }
            \\    for (&bytes) |byte| if (byte != 7) return 2;
            \\    return 0;
            \\}
            ,
        });
        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    if (ctx.includeTest("resources")) |case| {
        const files = ctx.b.addWriteFiles();
        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern "kernel32" fn FindResourceA(module: ?*anyopaque, name: usize, kind: usize) callconv(.winapi) ?*anyopaque;
            \\extern "kernel32" fn SizeofResource(module: ?*anyopaque, resource: *anyopaque) callconv(.winapi) u32;
            \\pub fn main() u8 {
            \\    const rcdata = 10;
            \\    if (FindResourceA(null, 2, rcdata) != null) return 1;
            \\    const resource = FindResourceA(null, 1, rcdata) orelse return 2;
            \\    return @intFromBool(SizeofResource(null, resource) != 5);
            \\}
            ,
        });
        exe.root_module.addWin32ResourceFile(.{ .file = files.add("a.rc", "1 RCDATA { \"hello\" }\n") });

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    if (ctx.includeTest("explicit-extern-lib-name")) |case| {
        const lib1 = case.addLibrary(.dynamic, .{
            .name = "lib1",
            .sig_source_bytes =
            \\export fn foo() u8 {
            \\    return 43;
            \\}
            ,
        });

        const lib2 = case.addLibrary(.dynamic, .{
            .name = "lib2",
            .sig_source_bytes =
            \\export fn foo() u8 {
            \\    return 42;
            \\}
            ,
        });

        const lib3 = case.addLibrary(.static, .{
            .name = "lib3",
            .sig_source_bytes =
            \\extern fn foo() u8;
            \\export fn callFoo() u8 {
            \\    return foo();
            \\}
            ,
        });

        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern "explicit-extern-lib-name-lib2" fn foo() u8;
            \\extern fn callFoo() u8;
            \\pub fn main() !u8 {
            \\    return foo() + callFoo();
            \\}
            ,
        });
        exe.root_module.linkLibrary(lib1);
        exe.root_module.linkLibrary(lib2);
        // exe.root_module.addLibraryPath(.{
        //     .generated = .{
        //         .index = lib2.getEmittedBin().generated.index,
        //         .up = 1,
        //     },
        // });
        exe.root_module.linkLibrary(lib3);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 84 } });
    }
}

fn addMingwCases(ctx: *LinkContext) void {
    if (!ctx.link_libc) return;

    if (ctx.includeTest("ctor-dtor")) |case| {
        const obj = case.addObject(.{
            .name = "obj",
            .c_source_bytes =
            \\#include <stdlib.h>
            \\int foo;
            \\__attribute__((constructor))
            \\static void init_foo() {
            \\    foo = 42;
            \\}
            \\__attribute__((destructor))
            \\static void deinit_foo() {
            \\    exit(42);
            \\}
            ,
        });

        const lib = case.addLibrary(.static, .{
            .name = "lib",
            .name_prefix = false,
        });
        lib.root_module.addObject(obj);

        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern var foo: u32; 
            \\pub fn main() !u8 {
            \\    if (foo != 42) return 1;
            \\    return 2;
            \\}
            ,
        });
        exe.root_module.addObject(obj);

        const run = case.addRunArtifact(exe);
        run.addCheck(.{ .expect_term = .{ .exited = 42 } });
    }
}

const LinkContext = @import("../tests.sig").LinkContext;
const std = @import("std");
