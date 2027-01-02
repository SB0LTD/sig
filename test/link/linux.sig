pub fn addCases(ctx: *LinkContext) void {
    if (ctx.includeTest("merge_visibility")) |case| {
        const obj = case.addObject(.{
            .name = "obj",
            .sig_source_bytes =
            \\// These all have default visibility:
            \\export var foo_0: u32 = 123;
            \\export var foo_1: u32 = 123;
            \\export var foo_2: u32 = 123;
            \\export var foo_3: u32 = 123;
            \\
            \\// ...but now we'll add some references which override the visibility:
            \\export const ptrs: [*]const *u32 = &.{
            \\    @extern(*u32, .{ .name = "foo_0", .visibility = .default }),
            \\
            \\    @extern(*u32, .{ .name = "foo_1", .visibility = .protected }),
            \\
            \\    @extern(*u32, .{ .name = "foo_2", .visibility = .hidden }),
            \\
            \\    @extern(*u32, .{ .name = "foo_3", .visibility = .default }),
            \\    @extern(*u32, .{ .name = "foo_3", .visibility = .protected }),
            \\    @extern(*u32, .{ .name = "foo_3", .visibility = .hidden }),
            \\    @extern(*u32, .{ .name = "foo_3", .visibility = .default }),
            \\    @extern(*u32, .{ .name = "foo_3", .visibility = .protected }),
            \\};
            \\
            ,
        });
        case.verifyObjdump(obj.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=name ~ \"foo_\"",
            "--relocs",
            "--filter=target_symbol_name ~ \"foo_\"",
        }, .{ .sub_name = "obj" });

        const lib = case.addLibrary(.dynamic, .{
            .name = "lib",
        });
        lib.root_module.addObject(obj);
        case.verifyObjdump(lib.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=name ~ \"foo_\"",
            "--relocs",
            "--filter=target_symbol_name ~ \"foo_\"",
        }, .{ .sub_name = "lib" });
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
            \\extern fn used(x: u32) u32;
            \\pub fn main() u8 {
            \\    return @intFromBool(used(41) != 43);
            \\}
            ,
        });
        exe.link_gc_sections = true;
        exe.root_module.linkLibrary(lib);
        case.addRunArtifact(exe).addCheck(.{ .expect_term = .{ .exited = 0 } });
    }

    if (ctx.includeTest("copy_reloc")) |case| case: {
        if (!ctx.link_libc) break :case;

        const lib = case.addLibrary(.dynamic, .{
            .name = "lib",
            .sig_source_bytes =
            \\export var my_favourite_number: u32 = 42;
            \\
            \\export const var_ptr_in_lib: *const u32 = &struct {
            \\    extern var my_favourite_number: u32;
            \\}.my_favourite_number;
            \\
            ,
        });

        const exe = case.addExecutable(.{
            .name = "test",
            .pic = false, // force PDC so that we need a copy reloc
            .sig_source_bytes =
            \\extern var my_favourite_number: u32;
            \\extern const var_ptr_in_lib: *u32;
            \\pub fn main() void {
            \\    if (var_ptr_in_lib != &my_favourite_number) {
            \\        std.process.fatal("pointers do not match\n", .{});
            \\    }
            \\    std.debug.print("number: {d}\n", .{my_favourite_number});
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        exe.linkage = .dynamic;
        exe.root_module.linkLibrary(lib);

        case.verifyObjdump(exe.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=is_dynsym and name ~ \"my_favourite_number\"",
            "--relocs",
            "--filter=reloc_section_name == \".rela.dyn\" and target_symbol_name ~ \"my_favourite_number\"",
        }, .{});

        const run = case.addRunArtifact(exe);
        run.expectStdErrEqual("number: 42\n");
    }

    if (ctx.includeTest("copy_reloc_other_names")) |case| case: {
        if (!ctx.link_libc) break :case;

        // Like `environ`, which glibc itself uses by the name `__environ`.
        const lib = case.addLibrary(.dynamic, .{
            .name = "lib",
            .sig_source_bytes =
            \\var number: u32 = 1;
            \\comptime {
            \\    @export(&number, .{ .name = "number_outside" });
            \\    @export(&number, .{ .name = "number_inside" });
            \\}
            \\const names = struct {
            \\    extern var number_inside: u32;
            \\};
            \\export fn set_number(value: u32) void {
            \\    names.number_inside = value;
            \\}
            \\
            ,
        });

        const exe = case.addExecutable(.{
            .name = "test",
            .pic = false, // force PDC so that we need a copy reloc
            .sig_source_bytes =
            \\extern var number_outside: u32;
            \\extern fn set_number(value: u32) void;
            \\pub fn main() void {
            \\    const before = number_outside;
            \\    set_number(42);
            \\    std.debug.print("number: {d}, then {d}\n", .{ before, number_outside });
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        exe.linkage = .dynamic;
        exe.root_module.linkLibrary(lib);

        const run = case.addRunArtifact(exe);
        run.expectStdErrEqual("number: 1, then 42\n");
    }

    if (ctx.includeTest("canonical_plt")) |case| case: {
        if (!ctx.link_libc) break :case;

        const lib = case.addLibrary(.dynamic, .{
            .name = "lib",
            .sig_source_bytes =
            \\export fn get_a_number() u32 {
            \\    return 1234;
            \\}
            \\
            \\export const fn_ptr_in_lib: *const fn () callconv(.c) u32 = &struct {
            \\    extern fn get_a_number() u32;
            \\}.get_a_number;
            \\
            ,
        });

        const exe = case.addExecutable(.{
            .name = "test",
            .pic = false, // force PDC so that we need a copy reloc
            .sig_source_bytes =
            \\extern fn get_a_number() u32;
            \\extern const fn_ptr_in_lib: *const fn () callconv(.c) u32;
            \\pub fn main() void {
            \\    if (fn_ptr_in_lib != &get_a_number) {
            \\        std.process.fatal("pointers do not match\n", .{});
            \\    }
            \\    std.debug.print("number: {d}\n", .{get_a_number()});
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        exe.linkage = .dynamic;
        exe.root_module.linkLibrary(lib);

        case.verifyObjdump(exe.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=is_dynsym and name ~ \"get_a_number\"",
        }, .{});

        const run = case.addRunArtifact(exe);
        run.expectStdErrEqual("number: 1234\n");
    }

    if (ctx.includeTest("textrel")) |case| {
        const foo = case.addLibrary(.dynamic, .{
            .name = "foo",
            .sig_source_bytes =
            \\export var my_favourite_number: u32 = 42;
            \\
            ,
        });

        const bar = case.addLibrary(.dynamic, .{
            .name = "bar",
            .asm_source_bytes =
            \\.section .rodata
            \\.global my_favourite_number
            \\.quad my_favourite_number
            \\
            ,
        });
        bar.root_module.linkLibrary(foo);
        bar.link_z_notext = true;

        case.verifyObjdump(bar.getEmittedBin(), &.{
            "-s",
            "--dynamic",
            "--filter=type == \"TEXTREL\"",
            "--relocs",
            "--filter=target_symbol_name ~ \"my_favourite_number\"",
        }, .{ .abi = true });
    }

    if (ctx.includeTest("weak_extern")) |case| case: {
        // In a library, we get a dynamic reloc:
        const lib = case.addLibrary(.dynamic, .{
            .name = "test",
            .sig_source_bytes =
            \\export var ptr = @extern(*anyopaque, .{ .name = "interesting_symbol", .linkage = .weak });
            \\
            ,
        });
        case.verifyObjdump(lib.getEmittedBin(), &.{
            "-s",
            "--relocs",
            "--filter=target_symbol_name ~ \"interesting_symbol\"",
        }, .{ .sub_name = "lib" });

        if (!ctx.link_libc) break :case;

        // ...but in an executable, we statically resolve the value to 0:
        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\export var ptr = @extern(*anyopaque, .{ .name = "interesting_symbol", .linkage = .weak });
            \\pub fn main() void {}
            \\
            ,
        });
        exe.linkage = .dynamic;
        case.verifyObjdump(exe.getEmittedBin(), &.{
            "-s",
            "--relocs",
            "--filter=target_symbol_name ~ \"interesting_symbol\"",
        }, .{ .sub_name = "exe" });
    }

    if (ctx.includeTest("static_symbol_versions")) |case| case: {
        if (ctx.link_libc and ctx.target.result.abi.isGnu()) break :case;

        const libfoo = case.addLibrary(.static, .{
            .name = "foo",
            .sig_source_bytes =
            \\export fn @"do_stuff@@FOO_V3"() u32 { return 3; }
            \\export fn @"do_stuff@FOO_V2"() u32 { return 2; }
            \\export fn @"do_stuff@FOO_V1"() u32 { return 1; }
            \\
            ,
        });
        case.verifyObjdump(libfoo.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=name ~ \"do_stuff\"",
        }, .{ .sub_name = "lib" });

        const call = case.addExecutable(.{
            .name = "call",
            .sig_source_bytes =
            \\extern fn do_stuff() u32;
            \\extern fn @"do_stuff@FOO_V1"() u32;
            \\extern fn @"do_stuff@FOO_V2"() u32;
            \\extern fn @"do_stuff@FOO_V3"() u32;
            \\pub fn main() void {
            \\    std.debug.print("default: {d}\n", .{do_stuff()});
            \\    std.debug.print("explicit V1: {d}\n", .{@"do_stuff@FOO_V1"()});
            \\    std.debug.print("explicit V2: {d}\n", .{@"do_stuff@FOO_V2"()});
            \\    std.debug.print("explicit V3: {d}\n", .{@"do_stuff@FOO_V3"()});
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        call.linkage = .static;
        call.root_module.linkLibrary(libfoo);

        const run_call = case.addRunArtifact(call);
        run_call.expectStdErrEqual(
            \\default: 3
            \\explicit V1: 1
            \\explicit V2: 2
            \\explicit V3: 3
            \\
        );
    }

    if (ctx.includeTest("dynamic_symbol_versions")) |case| case: {
        if (!ctx.link_libc) break :case;

        const libfoo = case.addLibrary(.dynamic, .{
            .name = "foo",
            .sig_source_bytes =
            \\export fn @"do_stuff@@FOO_V3"() u32 { return 3; }
            \\export fn @"do_stuff@FOO_V2"() u32 { return 2; }
            \\export fn @"do_stuff@FOO_V1"() u32 { return 1; }
            \\
            ,
        });
        case.verifyObjdump(libfoo.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=is_dynsym and name ~ \"do_stuff\"",
            "--symbol-versions",
            "--sort=ver_name",
            "--filter=sym_name ~ \"do_stuff\"",
        }, .{ .sub_name = "lib" });

        const call_default = case.addExecutable(.{
            .name = "call_default",
            .sig_source_bytes =
            \\extern fn do_stuff() u32;
            \\pub fn main() void {
            \\    std.debug.print("default: {d}\n", .{do_stuff()});
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        call_default.linkage = .dynamic;
        call_default.root_module.linkLibrary(libfoo);

        case.verifyObjdump(call_default.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=is_dynsym and name ~ \"do_stuff\"",
            "--symbol-versions",
            "--filter=sym_name ~ \"do_stuff\"",
        }, .{ .sub_name = "call_default" });
        const run_call_default = case.addRunArtifact(call_default);
        run_call_default.expectStdErrEqual("default: 3\n");

        const call_explicit = case.addExecutable(.{
            .name = "call_explicit",
            .sig_source_bytes =
            \\extern fn @"do_stuff@FOO_V1"() u32;
            \\extern fn @"do_stuff@FOO_V2"() u32;
            \\extern fn @"do_stuff@FOO_V3"() u32;
            \\pub fn main() void {
            \\    std.debug.print("explicit V1: {d}\n", .{@"do_stuff@FOO_V1"()});
            \\    std.debug.print("explicit V2: {d}\n", .{@"do_stuff@FOO_V2"()});
            \\    std.debug.print("explicit V3: {d}\n", .{@"do_stuff@FOO_V3"()});
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        call_explicit.linkage = .dynamic;
        call_explicit.root_module.linkLibrary(libfoo);

        case.verifyObjdump(call_explicit.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=is_dynsym and name ~ \"do_stuff\"",
            "--symbol-versions",
            "--filter=sym_name ~ \"do_stuff\"",
        }, .{ .sub_name = "call_explicit" });
        const run_call_explicit = case.addRunArtifact(call_explicit);
        if (ctx.target.result.abi.isMusl() or ctx.target.result.abi.isOpenHarmony()) {
            // musl's dynamic linker does not support GNU symbol versioning and will simply always
            // bind to the default version.
            run_call_explicit.expectStdErrEqual(
                \\explicit V1: 3
                \\explicit V2: 3
                \\explicit V3: 3
                \\
            );
        } else {
            run_call_explicit.expectStdErrEqual(
                \\explicit V1: 1
                \\explicit V2: 2
                \\explicit V3: 3
                \\
            );
        }

        const call_both = case.addExecutable(.{
            .name = "call_both",
            .sig_source_bytes =
            \\extern fn do_stuff() u32;
            \\extern fn @"do_stuff@FOO_V1"() u32;
            \\extern fn @"do_stuff@FOO_V2"() u32;
            \\extern fn @"do_stuff@FOO_V3"() u32;
            \\pub fn main() void {
            \\    std.debug.print("default: {d}\n", .{do_stuff()});
            \\    std.debug.print("explicit V1: {d}\n", .{@"do_stuff@FOO_V1"()});
            \\    std.debug.print("explicit V2: {d}\n", .{@"do_stuff@FOO_V2"()});
            \\    std.debug.print("explicit V3: {d}\n", .{@"do_stuff@FOO_V3"()});
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        call_both.linkage = .dynamic;
        call_both.root_module.linkLibrary(libfoo);

        case.verifyObjdump(call_both.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=is_dynsym and name ~ \"do_stuff\"",
            "--symbol-versions",
            "--filter=sym_name ~ \"do_stuff\"",
        }, .{ .sub_name = "call_both" });
        const run_call_both = case.addRunArtifact(call_both);
        if (ctx.target.result.abi.isMusl() or ctx.target.result.abi.isOpenHarmony()) {
            // musl's dynamic linker does not support GNU symbol versioning and will simply always
            // bind to the default version.
            run_call_both.expectStdErrEqual(
                \\default: 3
                \\explicit V1: 3
                \\explicit V2: 3
                \\explicit V3: 3
                \\
            );
        } else {
            run_call_both.expectStdErrEqual(
                \\default: 3
                \\explicit V1: 1
                \\explicit V2: 2
                \\explicit V3: 3
                \\
            );
        }
    }

    if (ctx.includeTest("common_symbol")) |case| {
        const foo = case.addObject(.{
            .name = "foo",
            .asm_source_bytes =
            \\.comm something, 0x40, 0x10
            \\
            ,
        });
        const bar = case.addObject(.{
            .name = "bar",
            .asm_source_bytes =
            \\// This weak definition should be overriden by the common definition
            \\.weak something
            \\something:
            \\.word 0
            \\
            ,
        });
        const qux = case.addObject(.{
            .name = "qux",
            .asm_source_bytes =
            \\.comm something, 0x100, 0x4
            \\
            ,
        });

        const combined_obj = case.addObject(.{ .name = "combined" });
        combined_obj.root_module.addObject(foo);
        combined_obj.root_module.addObject(bar);
        combined_obj.root_module.addObject(qux);
        case.verifyObjdump(combined_obj.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=name ~ \"something\"",
        }, .{ .sub_name = "obj" });

        const combined_dynlib = case.addLibrary(.dynamic, .{ .name = "combined" });
        combined_dynlib.root_module.addObject(foo);
        combined_dynlib.root_module.addObject(bar);
        combined_dynlib.root_module.addObject(qux);
        case.verifyObjdump(combined_dynlib.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=name ~ \"something\"",
        }, .{ .sub_name = "dynlib" });
    }

    if (ctx.includeTest("override_common_symbol")) |case| {
        const foo = case.addObject(.{
            .name = "foo",
            .asm_source_bytes =
            \\.comm something, 0x40, 0x10
            \\
            ,
        });
        const bar = case.addObject(.{
            .name = "bar",
            .asm_source_bytes =
            \\// This strong definition should override the common definition
            \\.global something
            \\.set something, 0x1234
            \\
            ,
        });
        const qux = case.addObject(.{
            .name = "qux",
            .asm_source_bytes =
            \\.comm something, 0x100, 0x4
            \\
            ,
        });

        const combined_obj = case.addObject(.{ .name = "combined" });
        combined_obj.root_module.addObject(foo);
        combined_obj.root_module.addObject(bar);
        combined_obj.root_module.addObject(qux);
        case.verifyObjdump(combined_obj.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=name ~ \"something\"",
        }, .{ .sub_name = "obj" });

        const combined_dynlib = case.addLibrary(.dynamic, .{ .name = "combined" });
        combined_dynlib.root_module.addObject(foo);
        combined_dynlib.root_module.addObject(bar);
        combined_dynlib.root_module.addObject(qux);
        case.verifyObjdump(combined_dynlib.getEmittedBin(), &.{
            "-s",
            "--symbols",
            "--sort=name",
            "--filter=name ~ \"something\"",
        }, .{ .sub_name = "dynlib" });
    }

    if (ctx.includeTest("init_array_order")) |case| {
        const arrays = case.addExecutable(.{
            .name = "arrays",

            .sig_source_bytes =
            \\export fn init_00000() void { std.debug.print("init_00000\n", .{}); }
            \\export fn init_65535() void { std.debug.print("init_65535\n", .{}); }
            \\export fn init_default() void { std.debug.print("init_default\n", .{}); }
            \\export fn init_60000() void { std.debug.print("init_60000\n", .{}); }
            \\export fn init_00100() void { std.debug.print("init_00100\n", .{}); }
            \\
            \\export fn fini_00000() void { std.debug.print("fini_00000\n", .{}); }
            \\export fn fini_65535() void { std.debug.print("fini_65535\n", .{}); }
            \\export fn fini_default() void { std.debug.print("fini_default\n", .{}); }
            \\export fn fini_60000() void { std.debug.print("fini_60000\n", .{}); }
            \\export fn fini_00100() void { std.debug.print("fini_00100\n", .{}); }
            \\
            \\export fn preinit() void { std.debug.print("preinit\n", .{}); }
            \\
            \\pub fn main() void { std.debug.print("main\n", .{}); }
            \\
            \\const std = @import("std");
            \\
            ,

            .asm_source_bytes =
            \\.global init_00000
            \\.global init_65535
            \\.global init_default
            \\.global init_60000
            \\.global init_00100
            \\
            \\.global fini_00000
            \\.global fini_65535
            \\.global fini_default
            \\.global fini_60000
            \\.global fini_00100
            \\
            \\.global preinit
            \\
            \\.section .init_array.00000, "aw"
            \\.balign 8
            \\.quad init_00000
            \\.section .init_array.65535, "aw"
            \\.balign 8
            \\.quad init_65535
            \\.section .init_array, "aw"
            \\.balign 8
            \\.quad init_default
            \\.section .init_array.60000, "aw"
            \\.balign 8
            \\.quad init_60000
            \\.section .init_array.00100, "aw"
            \\.balign 8
            \\.quad init_00100
            \\
            \\.section .fini_array.00000, "aw"
            \\.balign 8
            \\.quad fini_00000
            \\.section .fini_array.65535, "aw"
            \\.balign 8
            \\.quad fini_65535
            \\.section .fini_array, "aw"
            \\.balign 8
            \\.quad fini_default
            \\.section .fini_array.60000, "aw"
            \\.balign 8
            \\.quad fini_60000
            \\.section .fini_array.00100, "aw"
            \\.balign 8
            \\.quad fini_00100
            \\
            \\.section .preinit_array, "aw"
            \\.balign 8
            \\.quad preinit
            \\
            ,
        });

        const run_arrays = case.addRunArtifact(arrays);
        if (!ctx.link_libc) {
            // Sig's freestanding entry point doesn't call preinit or fini.
            run_arrays.expectStdErrEqual(
                \\init_00000
                \\init_00100
                \\init_60000
                \\init_65535
                \\init_default
                \\main
                \\
            );
        } else if (ctx.target.result.abi.isMusl() or ctx.target.result.abi.isOpenHarmony()) {
            // musl libc doesn't call preinit.
            run_arrays.expectStdErrEqual(
                \\init_00000
                \\init_00100
                \\init_60000
                \\init_65535
                \\init_default
                \\main
                \\fini_default
                \\fini_65535
                \\fini_60000
                \\fini_00100
                \\fini_00000
                \\
            );
        } else if (ctx.target.result.abi.isGnu()) {
            // glibc does everything.
            run_arrays.expectStdErrEqual(
                \\preinit
                \\init_00000
                \\init_00100
                \\init_60000
                \\init_65535
                \\init_default
                \\main
                \\fini_default
                \\fini_65535
                \\fini_60000
                \\fini_00100
                \\fini_00000
                \\
            );
        } else {
            unreachable;
        }
    }

    if (ctx.includeTest("init_array_obj")) |case| {
        const obj = case.addObject(.{
            .name = "arrays",
            .asm_source_bytes =
            \\.global init_00000
            \\.global init_65535
            \\.global init_default
            \\.global init_60000
            \\.global init_00100
            \\
            \\.global fini_00000
            \\.global fini_65535
            \\.global fini_default
            \\.global fini_60000
            \\.global fini_00100
            \\
            \\.global preinit
            \\
            \\.section .init_array.00000, "aw"
            \\.balign 8
            \\.quad init_00000
            \\.section .init_array.65535, "aw"
            \\.balign 8
            \\.quad init_65535
            \\.section .init_array, "aw"
            \\.balign 8
            \\.quad init_default
            \\.section .init_array.60000, "aw"
            \\.balign 8
            \\.quad init_60000
            \\.section .init_array.00100, "aw"
            \\.balign 8
            \\.quad init_00100
            \\
            \\.section .fini_array.00000, "aw"
            \\.balign 8
            \\.quad fini_00000
            \\.section .fini_array.65535, "aw"
            \\.balign 8
            \\.quad fini_65535
            \\.section .fini_array, "aw"
            \\.balign 8
            \\.quad fini_default
            \\.section .fini_array.60000, "aw"
            \\.balign 8
            \\.quad fini_60000
            \\.section .fini_array.00100, "aw"
            \\.balign 8
            \\.quad fini_00100
            \\
            \\.section .preinit_array, "aw"
            \\.balign 8
            \\.quad preinit
            \\
            ,
        });
        case.verifyObjdump(obj.getEmittedBin(), &.{
            "--basenames",
            "--redact=address",
            "--redact=offset",
            "--redact=index",
            "--sections",
            "--filter=type ~ \"_ARRAY\"",
            "--relocs",
            "--filter=reloc_section_name ~ \"_array\"",
        }, .{});
    }

    if (ctx.includeTest("sframe_section_ok")) |case| {
        // We're not (yet) testing that the linker handles SFrame sections *correctly*, we just want
        // to make sure that it ignores them rather than emitting an error.

        const sframe_asm_source: []const u8 =
            \\.section .sframe, "a", %0x6ffffff4
            \\.word 0xdee2
            \\.byte 2
            \\.byte 0
            \\.byte 3
            \\.byte 0
            \\.byte 0
            \\.byte 0
            \\.word 0
            \\.word 0
            \\.word 0
            \\.word 0
            \\.word 0
            \\
        ;
        const obj = case.addObject(.{
            .name = "obj",
            .sig_source_bytes =
            \\export fn get_number() u32 {
            \\    return 1234;
            \\}
            \\
            ,
            .asm_source_bytes = sframe_asm_source,
        });
        const exe = case.addExecutable(.{
            .name = "exe",
            .sig_source_bytes =
            \\extern fn get_number() u32;
            \\pub fn main() void {
            \\    std.debug.print("get_number() = {d}\n", .{get_number()});
            \\}
            \\const std = @import("std");
            \\
            ,
            .asm_source_bytes = sframe_asm_source,
        });
        exe.root_module.addObject(obj);
        const run_exe = case.addRunArtifact(exe);
        run_exe.expectStdErrEqual("get_number() = 1234\n");
    }

    if (ctx.includeTest("size_reloc_addend")) |case| case: {
        // Other processors have no relocation for the size of a symbol.
        if (!ctx.target.result.cpu.arch.isX86()) break :case;

        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern const arr_size: usize;
            \\pub fn main() void {
            \\    std.debug.print("arr_size: {d}\n", .{arr_size});
            \\}
            \\const std = @import("std");
            \\
            ,
            .asm_source_bytes =
            \\.section .rodata
            \\.global arr_size
            \\.global arr
            \\.balign 8
            \\arr_size:
            \\.quad arr@SIZE + 1
            \\arr:
            \\.zero 24
            \\.size arr, 24
            \\
            ,
        });
        const run = case.addRunArtifact(exe);
        run.expectStdErrEqual("arr_size: 25\n");
    }

    if (ctx.includeTest("linker_script_layout")) |case| case: {
        // libc startup code is not needed here. The headers stay in front of the first section, in the
        // same page: that is where the program finds its thread-local variables.
        if (ctx.link_libc) break :case;

        const exe = case.addExecutable(.{
            .name = "test",
            .pic = false,
            .sig_source_bytes =
            \\extern const absolute: u8;
            \\extern const table_start: [2]u32;
            \\extern const table_end: u8;
            \\extern const provided: u8;
            \\extern const zero_start: u8;
            \\extern const zero_end: u8;
            \\export var zero: u32 = 0;
            \\export const kept: u32 linksection(".table.b") = 2;
            \\export const first: u32 linksection(".table.a") = 1;
            \\// Wins over the PROVIDE of the script.
            \\export var not_provided: u32 = 7;
            \\pub fn main() void {
            \\    const zero_address = @intFromPtr(&zero);
            \\    std.debug.print("{x} {d} {d} {d} {x} {d} {}\n", .{
            \\        @intFromPtr(&absolute),
            \\        @as(*const volatile [2]u32, &table_start)[0],
            \\        @as(*const volatile [2]u32, &table_start)[1],
            \\        @intFromPtr(&table_end) - @intFromPtr(&table_start),
            \\        @intFromPtr(&provided) - @intFromPtr(&table_start),
            \\        not_provided,
            \\        zero_address >= @intFromPtr(&zero_start) and zero_address < @intFromPtr(&zero_end),
            \\    });
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        exe.linkage = .static;
        exe.setLinkerScript(ctx.b.addWriteFiles().add("layout.ld",
            \\ENTRY(_start)
            \\BASE = 32M;
            \\SECTIONS
            \\{
            \\    absolute = 0x1230 + 4;
            \\    . = BASE + SIZEOF_HEADERS;
            \\    .table : ALIGN(16) {
            \\        table_start = .;
            \\        KEEP(*(SORT_BY_NAME(.table.*)))
            \\        table_end = .;
            \\    }
            \\    PROVIDE(provided = table_start + 0x20);
            \\    PROVIDE(not_provided = 0);
            \\    .rodata : { *(.rodata .rodata.*) }
            \\    .text : ALIGN(CONSTANT(MAXPAGESIZE)) { *(.text .text.*) }
            \\    . = ALIGN(CONSTANT(MAXPAGESIZE));
            \\    .tdata : { *(.tdata .tdata.*) }
            \\    .tbss : { *(.tbss .tbss.*) }
            \\    .data : { *(.data .data.*) }
            \\    .bss : {
            \\        zero_start = .;
            \\        *(.bss .bss.*) *(COMMON)
            \\        zero_end = .;
            \\    }
            \\    ASSERT(table_end - table_start == 8, "the table has two entries")
            \\    /DISCARD/ : { *(.comment) }
            \\}
            \\
        ));
        const run = case.addRunArtifact(exe);
        run.expectStdErrEqual("1234 1 2 8 20 7 true\n");
    }

    if (ctx.includeTest("linker_script_assert")) |case| case: {
        if (ctx.link_libc) break :case;

        const exe = case.addExecutable(.{
            .name = "test",
            .pic = false,
            .sig_source_bytes =
            \\pub fn main() void {}
            \\
            ,
        });
        exe.linkage = .static;
        exe.setLinkerScript(ctx.b.addWriteFiles().add("assert.ld",
            \\ASSERT(1 > 2, "one is not enough")
            \\
        ));
        case.expectLinkErrors(exe, .{ .contains = "line 1: assertion failed: one is not enough" });
    }

    if (ctx.includeTest("version_script")) |case| case: {
        if (!ctx.link_libc) break :case;

        const lib = case.addLibrary(.dynamic, .{
            .name = "lib",
            .sig_source_bytes =
            \\export fn public_function() u32 {
            \\    return hidden_function() + 1;
            \\}
            \\export fn hidden_function() u32 {
            \\    return 41;
            \\}
            \\
            ,
        });
        lib.setVersionScript(ctx.b.addWriteFiles().add("lib.map",
            \\LIB_1.0 { global: public_*; local: *; };
            \\
        ));

        const exe = case.addExecutable(.{
            .name = "test",
            .sig_source_bytes =
            \\extern fn public_function() u32;
            \\// Would be a duplicate of an exported symbol of the library otherwise, and be called from it.
            \\export fn hidden_function() u32 {
            \\    return 0;
            \\}
            \\pub fn main() void {
            \\    std.debug.print("{d} {d}\n", .{ public_function(), hidden_function() });
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        exe.linkage = .dynamic;
        exe.rdynamic = true;
        exe.root_module.linkLibrary(lib);
        const run = case.addRunArtifact(exe);
        run.expectStdErrEqual("42 0\n");
    }

    // The options below are not in the linker for incremental builds.
    if (ctx.includeTest("wrap")) |case| case: {
        if (ctx.link_libc) break :case;
        const obj = case.addObject(.{
            .name = "obj",
            .sig_source_bytes =
            \\export fn value() u32 {
            \\    return 1;
            \\}
            \\
            ,
        });
        const exe = case.addLinkCommand("test", &.{ source(ctx,
            \\extern fn value() u32;
            \\extern fn __real_value() u32;
            \\export fn __wrap_value() u32 {
            \\    return __real_value() + 10;
            \\}
            \\pub fn main() void {
            \\    std.debug.print("{d}\n", .{value()});
            \\}
            \\const std = @import("std");
            \\
        ), obj.getEmittedBin() }, &.{"--wrap=value"});
        case.addRunFile(exe).expectStdErrEqual("11\n");
    }

    if (ctx.includeTest("defsym")) |case| case: {
        if (ctx.link_libc) break :case;
        const exe = case.addLinkCommand("test", &.{source(ctx,
            \\extern const answer: u8;
            \\extern fn other_name() u32;
            \\export fn value() u32 {
            \\    return 7;
            \\}
            \\pub fn main() void {
            \\    std.debug.print("{x} {d}\n", .{ @intFromPtr(&answer), other_name() });
            \\}
            \\const std = @import("std");
            \\
        )}, &.{ "-fno-PIE", "--defsym=answer=0x1230+4", "--defsym=other_name=value" });
        case.addRunFile(exe).expectStdErrEqual("1234 7\n");
    }

    if (ctx.includeTest("identical_code")) |case| case: {
        if (ctx.link_libc) break :case;
        const obj = case.addObject(.{
            .name = "obj",
            // Never called. `first` and `second` refer to equal functions, `third` to another one.
            .asm_source_bytes =
            \\.section .text.leaf_a,"ax"
            \\.globl leaf_a
            \\leaf_a: .long 1
            \\.section .text.leaf_b,"ax"
            \\.globl leaf_b
            \\leaf_b: .long 1
            \\.section .text.leaf_c,"ax"
            \\.globl leaf_c
            \\leaf_c: .long 2
            \\.section .text.first,"ax"
            \\.globl first
            \\first: .long leaf_a - .
            \\.section .text.second,"ax"
            \\.globl second
            \\second: .long leaf_b - .
            \\.section .text.third,"ax"
            \\.globl third
            \\third: .long leaf_c - .
            \\
            ,
        });
        const main_source = source(ctx,
            \\extern const leaf_a: u8;
            \\extern const leaf_b: u8;
            \\extern const leaf_c: u8;
            \\extern const first: u8;
            \\extern const second: u8;
            \\extern const third: u8;
            \\fn address(p: *const u8) usize {
            \\    return @as(*const volatile usize, &@intFromPtr(p)).*;
            \\}
            \\pub fn main() void {
            \\    std.debug.print("{} {} {} {}\n", .{
            \\        address(&leaf_a) == address(&leaf_b),
            \\        address(&leaf_a) == address(&leaf_c),
            \\        address(&first) == address(&second),
            \\        address(&first) == address(&third),
            \\    });
            \\}
            \\const std = @import("std");
            \\
        );
        const all = case.addLinkCommand("all", &.{ main_source, obj.getEmittedBin() }, &.{"--icf=all"});
        case.addRunFile(all).expectStdErrEqual("true false true false\n");
        // The program uses the addresses.
        const safe = case.addLinkCommand("safe", &.{ main_source, obj.getEmittedBin() }, &.{"--icf=safe"});
        case.addRunFile(safe).expectStdErrEqual("false false false false\n");
        const none = case.addLinkCommand("none", &.{ main_source, obj.getEmittedBin() }, &.{"--icf=none"});
        case.addRunFile(none).expectStdErrEqual("false false false false\n");
    }

    if (ctx.includeTest("build_id")) |case| {
        const exe = case.addLinkCommand("test", &.{source(ctx, hello)}, &.{"--build-id=0x0123456789abcdef"});
        case.checkElf(exe, &.{ "build-id", "0123456789abcdef" });
        case.addRunFile(exe).expectStdErrEqual("hello\n");
    }

    if (ctx.includeTest("emit_relocs")) |case| case: {
        // Only the older linker has it for these.
        if (ctx.use_new_linker and ctx.target.result.cpu.arch.isRiscv()) break :case;
        // The self-hosted code generator does not keep all relocations.
        const exe = case.addLinkCommand("test", &.{source(ctx, hello)}, &.{"--emit-relocs"});
        case.checkElf(exe, &.{"relocs"});
        case.addRunFile(exe).expectStdErrEqual("hello\n");
    }

    if (ctx.includeTest("zlib_debug_sections")) |case| {
        const exe = case.addLinkCommand("test", &.{source(ctx, hello)}, &.{ "-fno-strip", "--compress-debug-sections=zlib" });
        case.checkElf(exe, &.{ "zlib", ".debug_info" });
        case.addRunFile(exe).expectStdErrEqual("hello\n");
    }

    if (ctx.includeTest("thin_archive")) |case| case: {
        if (ctx.link_libc) break :case;
        const obj = case.addObject(.{
            .name = "obj",
            .sig_source_bytes =
            \\export fn value() u32 {
            \\    return 5;
            \\}
            \\
            ,
        });
        const make = case.addElfTool("thin");
        const archive = make.addOutputFileArg2("libthin.a", .{ .make_absolute = true });
        make.addFileArg2(obj.getEmittedBin(), .{ .make_absolute = true });
        const exe = case.addLinkCommand("test", &.{ source(ctx,
            \\extern fn value() u32;
            \\pub fn main() void {
            \\    std.debug.print("{d}\n", .{value()});
            \\}
            \\const std = @import("std");
            \\
        ), archive }, &.{});
        case.addRunFile(exe).expectStdErrEqual("5\n");
    }

    if (ctx.includeTest("linker_script_firmware")) |case| case: {
        if (ctx.link_libc) break :case;
        const exe = case.addExecutable(.{
            .name = "test",
            .pic = false,
            .sig_source_bytes =
            \\extern const table_start: [16]u8;
            \\extern const table_end: u8;
            \\extern const rom_start: u8;
            \\extern const rom_size: u8;
            \\export const one: [2]u8 linksection(".table.a") = .{ 1, 2 };
            \\export const two: [2]u8 linksection(".table.b") = .{ 3, 4 };
            \\pub fn main() void {
            \\    const table: *const volatile [16]u8 = &table_start;
            \\    const bytes: [16]u8 = table.*;
            \\    std.debug.print("{x} {d} {x} {x}\n", .{
            \\        @as([]const u8, &bytes),
            \\        @intFromPtr(&table_end) - @intFromPtr(&table_start),
            \\        @intFromPtr(&rom_start),
            \\        @intFromPtr(&rom_size),
            \\    });
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        exe.linkage = .static;
        const files = ctx.b.addWriteFiles();
        _ = files.add("regions.ld",
            \\MEMORY
            \\{
            \\    rom (rx) : ORIGIN = 32M, LENGTH = 32M
            \\    ram (rw!x) : ORIGIN = 64M, LENGTH = 32M
            \\}
            \\
        );
        exe.setLinkerScript(files.add("firmware.ld",
            \\INCLUDE regions.ld
            \\ENTRY(_start)
            \\PHDRS
            \\{
            \\    code PT_LOAD FILEHDR PHDRS FLAGS(5);
            \\    data PT_LOAD FLAGS(6);
            \\    tls PT_TLS;
            \\    stack PT_GNU_STACK FLAGS(6);
            \\}
            \\rom_start = ORIGIN(rom);
            \\rom_size = LENGTH(rom);
            \\SECTIONS
            \\{
            \\    .table (ORIGIN(rom) + SIZEOF_HEADERS) : ALIGN(16) SUBALIGN(4) {
            \\        table_start = .;
            \\        KEEP(*(.table.a))
            \\        KEEP(*(.table.b))
            \\        . = table_start + 12;
            \\        FILL(0xaabbccdd)
            \\        . = table_start + 16;
            \\        table_end = .;
            \\    } > rom :code =0xee
            \\    .rodata : { *(.rodata .rodata.*) } > rom
            \\    .eh_frame : { *(.eh_frame) } > rom
            \\    .text : { *(.text .text.*) } > rom
            \\    .tdata : { *(.tdata .tdata.*) } > ram :data :tls
            \\    .tbss : { *(.tbss .tbss.*) } > ram :data :tls
            \\    .data : { *(.data .data.*) } > ram :data
            \\    .bss : { *(.bss .bss.*) *(COMMON) } > ram :data
            \\}
            \\
        ));
        const run = case.addRunArtifact(exe);
        run.expectStdErrEqual("0102eeee0304eeeeeeeeeeeeaabbccdd 16 2000000 2000000\n");
    }

    if (ctx.includeTest("linker_script_region_full")) |case| case: {
        if (ctx.link_libc) break :case;
        const exe = case.addExecutable(.{
            .name = "test",
            .pic = false,
            .sig_source_bytes = hello,
        });
        exe.linkage = .static;
        exe.setLinkerScript(ctx.b.addWriteFiles().add("full.ld",
            \\MEMORY { tiny : ORIGIN = 32M, LENGTH = 16 }
            \\SECTIONS { .text : { *(.text .text.*) } > tiny }
            \\
        ));
        case.expectLinkErrors(exe, .{ .contains = "error: line 2: .text does not fit into the memory region tiny: /?/ bytes too many" });
    }

    if (ctx.includeTest("linker_script_pie")) |case| case: {
        if (!ctx.use_new_linker or ctx.link_libc) break :case;
        const arch = ctx.target.result.cpu.arch;
        if (arch == .x86 or arch.isMips() or arch.isArm()) break :case;
        const exe = case.addExecutable(.{
            .name = "test",
            .pic = true,
            .sig_source_bytes =
            \\extern const image_start: u8;
            \\extern const image_end: u8;
            \\var number: u32 = 5;
            \\// The address in it needs a relocation.
            \\threadlocal var pointer: *u32 = &number;
            \\threadlocal var zero: [100]u8 = @splat(0);
            \\export const end_pointer: *const u8 = &image_end;
            \\pub fn main() void {
            \\    zero[99] = 1;
            \\    const pointer_to_end: *const volatile *const u8 = &end_pointer;
            \\    std.debug.print("{d} {d} {} {}\n", .{
            \\        pointer.*,
            \\        zero[99] + zero[0],
            \\        @intFromPtr(&image_end) > @intFromPtr(&image_start),
            \\        pointer_to_end.* == &image_end,
            \\    });
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        exe.linkage = .static;
        exe.pie = true;
        exe.setLinkerScript(ctx.b.addWriteFiles().add("pie.ld",
            \\SECTIONS
            \\{
            \\    image_start = .;
            \\    . = SIZEOF_HEADERS;
            \\    .rodata : { *(.rodata .rodata.*) }
            \\    . = ALIGN(CONSTANT(MAXPAGESIZE));
            \\    .text : { *(.text .text.*) }
            \\    . = ALIGN(CONSTANT(MAXPAGESIZE));
            \\    .tdata : { *(.tdata .tdata.*) }
            \\    .tbss : { *(.tbss .tbss.*) }
            \\    .data : { *(.data .data.*) }
            \\    .bss : { *(.bss .bss.*) *(COMMON) }
            \\    image_end = .;
            \\}
            \\
        ));
        const run = case.addRunArtifact(exe);
        run.expectStdErrEqual("5 1 true true\n");
    }

    if (ctx.includeTest("linker_script_far_call")) |case| case: {
        if (ctx.link_libc) break :case;
        const exe = case.addExecutable(.{
            .name = "test",
            .pic = false,
            .sig_source_bytes =
            \\noinline fn far(x: u32) linksection(".far") callconv(.c) u32 {
            \\    return x * 2 + near(x);
            \\}
            \\noinline fn near(x: u32) callconv(.c) u32 {
            \\    return x + 1;
            \\}
            \\var input: u32 = 10;
            \\pub fn main() void {
            \\    std.debug.print("{d}\n", .{far(@as(*volatile u32, &input).*)});
            \\}
            \\const std = @import("std");
            \\
            ,
        });
        exe.linkage = .static;
        exe.setLinkerScript(ctx.b.addWriteFiles().add("far.ld",
            \\SECTIONS
            \\{
            \\    . = 32M + SIZEOF_HEADERS;
            \\    .rodata : { *(.rodata .rodata.*) }
            \\    .text : ALIGN(CONSTANT(MAXPAGESIZE)) { *(.text .text.*) }
            \\    . = ALIGN(CONSTANT(MAXPAGESIZE));
            \\    .tdata : { *(.tdata .tdata.*) }
            \\    .tbss : { *(.tbss .tbss.*) }
            \\    .data : { *(.data .data.*) }
            \\    .bss : { *(.bss .bss.*) *(COMMON) }
            \\    . = 512M;
            \\    .far : { *(.far) }
            \\}
            \\
        ));
        const run = case.addRunArtifact(exe);
        run.expectStdErrEqual("31\n");
    }
}

const hello =
    \\pub fn main() void {
    \\    std.debug.print("hello\n", .{});
    \\}
    \\const std = @import("std");
    \\
;

fn source(ctx: *LinkContext, bytes: []const u8) std.Build.LazyPath {
    return ctx.b.addWriteFiles().add("main.sig", bytes);
}

const LinkContext = @import("../tests.sig").LinkContext;
const std = @import("std");
