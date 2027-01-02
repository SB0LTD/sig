const builtin = @import("builtin");
const std = @import("std");

pub const supports_skip_non_native = true;

pub fn build(b: *std.Build) void {
    const skip_non_native = b.option(bool, "skip_non_native", "Skip non-native targets") orelse false;

    const test_step = b.step("test", "Test it");
    b.setDefaultStep(test_step);

    const target = b.resolveTargetQuery(.{
        .cpu_arch = .thumb,
        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m4 },
        .os_tag = .freestanding,
        .abi = .gnu,
    });

    if (skip_non_native and !std.sig.target.isNative(&target.query, &target.result, &b.graph.host.result)) return;

    const optimize: std.builtin.Optimize = .debug;

    const elf = b.addExecutable(.{
        .name = "Sig-nrf52-blink.elf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.sig"),
            .target = target,
            .optimize = optimize,
        }),
        .sig_lib_dir = b.path("../../../lib"),
    });

    // Exercise direct executable emission in the raw object format. This is
    // the path used by SB0 device builds: relocation is complete when the
    // compiler returns and the emitted artifact has no executable container.
    const raw_target = b.resolveTargetQuery(.{
        .cpu_arch = .aarch64,
        .cpu_model = .baseline,
        .os_tag = .freestanding,
        .abi = .none,
        .ofmt = .raw,
    });
    const raw = b.addExecutable(.{
        .name = "sig-aarch64-probe.bin",
        .root_module = b.createModule(.{
            .root_source_file = b.path("raw.sig"),
            .target = raw_target,
            .optimize = .small,
        }),
    });
    test_step.dependOn(&raw.step);

    // The same as Intel HEX, and for AVR, which has only the newer ELF linker.
    for ([_]std.Target.Query{
        .{ .cpu_arch = .aarch64, .cpu_model = .baseline, .os_tag = .freestanding, .abi = .none, .ofmt = .hex },
        .{ .cpu_arch = .avr, .cpu_model = .{ .explicit = &std.Target.avr.cpu.atmega328p }, .os_tag = .freestanding, .abi = .none, .ofmt = .hex },
    }, [_][]const u8{ "raw.sig", "avr.sig" }) |query, source| {
        const hex = b.addExecutable(.{
            .name = b.fmt("{t}-hex", .{query.cpu_arch.?}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(source),
                .target = b.resolveTargetQuery(query),
                .optimize = .small,
            }),
        });
        test_step.dependOn(&hex.step);
    }

    const hex_step = elf.addObjCopy(.{
        .basename = "hello.hex",
    });
    test_step.dependOn(&hex_step.step);

    const explicit_format_hex_step = elf.addObjCopy(.{
        .basename = "hello.foo",
        .format = .hex,
    });
    test_step.dependOn(&explicit_format_hex_step.step);
}
