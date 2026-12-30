//! Assembly outside of functions, for the linkers that take object files: all of it becomes one
//! more object file of the program. (LLVM assembles it itself, `C.sig` prints it, `Sb0.sig` has
//! its own way.)

const std = @import("std");
const Allocator = std.mem.Allocator;

const dev = @import("../dev.sig");
const link = @import("../link.sig");
const assembler = @import("../codegen/assembler.sig");

/// Called before the linker finishes its output.
pub fn add(base: *link.File, arena: Allocator) link.Error!void {
    const comp = base.comp;
    const gpa = comp.gpa;
    const io = comp.io;
    const diags = &comp.link_diags;
    const zcu = comp.zcu orelse return;
    if (zcu.llvm_object != null) return;
    switch (base.tag) {
        .elf, .elf2, .coff, .macho, .macho2, .wasm => {},
        else => return,
    }

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (zcu.global_assembly.values()) |source| {
        try text.appendSlice(gpa, source);
        try text.append(gpa, '\n');
    }
    // Between updates the linkers cannot take an object file back.
    const hash: ?u64 = if (text.items.len == 0) null else std.hash.Wyhash.hash(0, text.items);
    if (base.global_asm) |before| {
        if (hash != null and hash.? == before) return;
        return diags.fail("the assembly outside of functions changed: this needs a new build", .{});
    }
    if (hash == null) return;

    const can = switch (base.tag) {
        .elf, .elf2, .macho => true,
        .coff => comp.config.output_mode != .Obj,
        else => false,
    };
    if (!can) return diags.fail("this output cannot have assembly outside of functions without LLVM", .{});
    if (comptime !assembler.have) {
        return diags.fail("assembly outside of functions needs a compiler built with zpm's assembler, or LLVM", .{});
    } else {
        const std_target = &comp.root_mod.resolved_target.result;
        const target = assembler.targetOf(std_target) orelse
            return diags.fail("there is no assembler for {t} without LLVM", .{std_target.cpu.arch});
        // Without this a linker may think that the stack has to be executable.
        if (std_target.ofmt == .elf) try text.appendSlice(gpa, ".section .note.GNU-stack,\"\",%progbits\n");

        var message: assembler.Message = .{};
        var code = assembler.whole(gpa, text.items, target, &message) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Refused => return diags.fail("assembly outside of functions: {s}: {s}", .{
                message.text(), std.mem.trim(u8, lineOf(text.items, message.line), " \t\r"),
            }),
        };
        defer code.deinit(gpa);
        if (std_target.cpu.arch.isRiscv()) code.out.flags |= riscvFloatAbi(std_target);
        const bytes = assembler.objectFile(gpa, &code, target, &message) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.Refused => return diags.fail("assembly outside of functions: {s}", .{message.text()}),
        };
        defer gpa.free(bytes);

        // The linkers keep the path.
        const name = try arena.print("{s}_asm{s}", .{ comp.root_name, std_target.ofmt.fileExt(std_target.cpu.arch) });
        const path = path: {
            const p = try comp.resolveEmitPathFlush(arena, .temp, name);
            comp.mutex.lockUncancelable(io); // protect comp.arena
            defer comp.mutex.unlock(io);
            break :path std.Build.Cache.Path{
                .root_dir = p.root_dir,
                .sub_path = try comp.arena.dupe(u8, p.sub_path),
            };
        };
        path.root_dir.handle.writeFile(io, .{ .sub_path = path.sub_path, .data = bytes }) catch |err|
            return diags.fail("failed to write {f}: {t}", .{ path, err });

        const input = try link.openObjectInput(io, diags, path);
        base.global_asm = hash;
        switch (base.tag) {
            inline .elf, .elf2, .coff, .macho => |tag| {
                dev.check(@field(dev.Feature, @tagName(tag) ++ "_linker"));
                const linker: *tag.Type() = @alignCast(@fieldParentPtr("base", base));
                linker.loadInput(input) catch |err| switch (@as(anyerror, err)) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Canceled => return error.Canceled,
                    error.AlreadyReported => return error.AlreadyReported,
                    else => |e| return diags.fail("failed to link {f}: {t}", .{ path, e }),
                };
            },
            else => unreachable, // `can`
        }
    }
}

fn lineOf(text: []const u8, number: u32) []const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 1;
    while (it.next()) |line| : (n += 1) if (n == number) return line[0..@min(line.len, 120)];
    return "";
}

/// The part of `e_flags` that says where calls pass floats, as `Elf/Object.sig` expects it.
fn riscvFloatAbi(target: *const std.Target) u32 {
    if (target.cpu.has(.riscv, .d)) return 4;
    if (target.cpu.has(.riscv, .f)) return 2;
    return 0;
}

test lineOf {
    try std.testing.expectEqualStrings("b", lineOf("a\nb\nc", 2));
    try std.testing.expectEqualStrings("", lineOf("a\nb", 3));
}
