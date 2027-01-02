//! What `Coff.sig` keeps while it makes an image with `Linker.sig`: the inputs, and what the Sig
//! code exports and imports. `finish` links all of it and writes the files.

const Image = @This();

const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.link);

const Compilation = @import("../../Compilation.sig");
const link = @import("../../link.sig");
const def = @import("../../libs/mingw/def.sig");
const implib = @import("../../libs/mingw/implib.sig");
const Path = std.Build.Cache.Path;

pub const Linker = @import("Linker.sig");
const decorate = @import("decorate.sig");
pub const dll = @import("dll.sig");
const Merge = @import("Merge.sig");
const archive_file = @import("../archive.sig");
const Pdb = @import("Pdb.sig");

arena_state: std.heap.ArenaAllocator,
inputs: std.ArrayList(Linker.Input) = .empty,
/// Lower-case names of the archives in `inputs`.
given: std.array_hash_map.String(void) = .empty,
/// Of the Sig code.
exports: std.ArrayList(Linker.Export) = .empty,
import_hints: std.ArrayList(Linker.ImportHint) = .empty,
/// After `finish`, for whoever writes debug information.
linker: ?*Linker = null,

/// Images that change in place between updates are for the other linker.
pub fn wants(comp: *const Compilation, options: *const link.File.OpenOptions) bool {
    switch (comp.config.output_mode) {
        .Exe => {},
        .Lib => if (comp.config.link_mode == .static) return false,
        .Obj => return false,
    }
    if (comp.config.incremental or options.enable_link_snapshots) return false;
    return machineOf(comp) != null;
}

/// Whether the file is a static library that is written as a whole at the end. One that changes in
/// place between updates grows with every member instead.
pub fn wantsLibrary(comp: *const Compilation, options: *const link.File.OpenOptions) bool {
    return archive_file.have and comp.config.output_mode == .Lib and comp.config.link_mode == .static and
        !comp.config.incremental and !options.enable_link_snapshots;
}

fn machineOf(comp: *const Compilation) ?Linker.Machine {
    return switch (comp.root_mod.resolved_target.result.toCoffMachine()) {
        .I386 => .x86,
        .AMD64 => .x86_64,
        .ARM64 => .aarch64,
        else => null,
    };
}

pub fn create(arena: Allocator, gpa: Allocator) Allocator.Error!*Image {
    const image = try arena.create(Image);
    image.* = .{ .arena_state = .init(gpa) };
    return image;
}

pub fn deinit(image: *Image) void {
    image.arena_state.deinit();
    image.* = undefined;
}

pub fn loadInput(image: *Image, comp: *Compilation, input: link.Input) link.Error!void {
    const arena = image.arena_state.allocator();
    const path, const file = input.pathAndFile();
    const bytes = readFile(arena, comp.io, file) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => |e| return comp.link_diags.failParse(path, "unable to read: {t}", .{e}),
    };
    const name = try path.toString(arena);
    switch (input) {
        .object, .res => try image.inputs.append(arena, .{ .path = name, .bytes = bytes }),
        .archive => |archive| {
            const base_name = try std.ascii.allocLowerString(arena, path.basename());
            try image.given.put(arena, base_name, {});
            if (dll.isImage(bytes)) return image.addLibrary(comp, path, bytes);
            try image.inputs.append(arena, .{
                .path = name,
                .bytes = bytes,
                .whole_archive = archive.must_link,
            });
        },
        .dso => try image.addLibrary(comp, path, bytes),
        .tbd => unreachable,
    }
}

/// The library itself, instead of its import library.
fn addLibrary(image: *Image, comp: *Compilation, path: Path, bytes: []const u8) link.Error!void {
    const arena = image.arena_state.allocator();
    addLibraryHints(arena, &image.import_hints, machineOf(comp).?, bytes) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidLibrary => return comp.link_diags.failParse(path, "damaged dynamic library", .{}),
        error.OtherMachine => return comp.link_diags.failParse(path, "the dynamic library is for another processor", .{}),
    };
}

pub fn addLibraryHints(
    arena: Allocator,
    hints: *std.ArrayList(Linker.ImportHint),
    machine: Linker.Machine,
    bytes: []const u8,
) error{ OutOfMemory, InvalidLibrary, OtherMachine }!void {
    const library = try dll.read(arena, bytes);
    if (library.machine != @backingInt(machine)) return error.OtherMachine;
    for (library.exports) |e| try hints.append(arena, .{
        .symbol = if (machine == .x86) try arena.print("_{s}", .{e.name}) else e.name,
        .name = e.name,
        .library = library.name,
        .is_code = e.is_code,
    });
}

/// `name` is an export of the Sig code, `symbol` what the object file calls it.
pub fn addExport(image: *Image, name: []const u8, symbol: []const u8, is_code: bool) Allocator.Error!void {
    const arena = image.arena_state.allocator();
    try image.exports.append(arena, .{
        .name = try arena.dupe(u8, name),
        .symbol = try arena.dupe(u8, symbol),
        .data = !is_code,
    });
}

/// The Sig code uses `symbol` of the dynamic library `library`.
pub fn addImport(image: *Image, comp: *Compilation, symbol: []const u8, library: []const u8, is_code: bool) Allocator.Error!void {
    const arena = image.arena_state.allocator();
    const plain = std.mem.cutPrefix(u8, symbol, Linker.imp_prefix) orelse symbol;
    try image.import_hints.append(arena, .{
        .symbol = plain,
        .name = if (machineOf(comp).? == .x86) decorate.undecorate(plain) else plain,
        .library = library,
        .is_code = is_code,
    });
}

const ReadError = error{ OutOfMemory, UnexpectedEndOfFile, FileTooBig } ||
    Io.File.LengthError || Io.File.ReadPositionalError;

fn readFile(arena: Allocator, io: Io, file: Io.File) ReadError![]u8 {
    const size = std.math.cast(usize, try file.length(io)) orelse return error.FileTooBig;
    const bytes = try arena.alloc(u8, size);
    if (try file.readPositionalAll(io, bytes, 0) != size) return error.UnexpectedEndOfFile;
    return bytes;
}

const Finder = struct {
    image: *Image,
    comp: *Compilation,
    lib_directories: []const std.Build.Cache.Directory,

    fn find(context: *anyopaque, name: []const u8) Linker.Error!?Linker.Input {
        const finder: *Finder = @ptrCast(@alignCast(context));
        const image = finder.image;
        const comp = finder.comp;
        const arena = image.arena_state.allocator();
        const nothing: Linker.Input = .{ .path = name, .bytes = "!<arch>\n" };
        if (image.given.contains(name)) return nothing;
        try image.given.put(arena, try arena.dupe(u8, name), {});

        if (comp.crt_files.get(name)) |crt_file| {
            const path = crt_file.full_object_path;
            // One of the inputs under another name.
            if (image.given.contains(try std.ascii.allocLowerString(arena, path.basename()))) return nothing;
            if (try readAt(arena, comp.io, path.root_dir.handle, path.sub_path)) |bytes|
                return .{ .path = try path.toString(arena), .bytes = bytes };
        }
        const stem = std.fs.path.stem(name);
        const names = [_][]const u8{
            name,
            try arena.print("lib{s}.dll.a", .{stem}),
            try arena.print("lib{s}.a", .{stem}),
        };
        const is_gnu = comp.root_mod.resolved_target.result.abi.isGnu();
        const candidates: []const []const u8 = if (is_gnu) &names else names[0..1];
        for (candidates) |candidate| {
            for (finder.lib_directories) |directory| {
                if (try readAt(arena, comp.io, directory.handle, candidate)) |bytes|
                    return .{ .path = try directory.join(arena, &.{candidate}), .bytes = bytes };
            }
            if (comp.libc_installation) |libc| {
                for ([_]?[]const u8{ libc.crt_dir, libc.msvc_lib_dir, libc.kernel32_lib_dir }) |maybe_dir| {
                    const dir = maybe_dir orelse continue;
                    const path = try std.fs.path.join(arena, &.{ dir, candidate });
                    if (try readAt(arena, comp.io, .cwd(), path)) |bytes|
                        return .{ .path = path, .bytes = bytes };
                }
            }
        }
        return null;
    }

    fn readMember(context: *anyopaque, archive: []const u8, name: []const u8) Linker.Error!?[]const u8 {
        const finder: *Finder = @ptrCast(@alignCast(context));
        const arena = finder.image.arena_state.allocator();
        const path = if (std.fs.path.isAbsolute(name))
            name
        else
            try std.fs.path.join(arena, &.{ std.fs.path.dirname(archive) orelse ".", name });
        return readAt(arena, finder.comp.io, .cwd(), path);
    }

    fn readAt(arena: Allocator, io: Io, dir: Io.Dir, path: []const u8) error{OutOfMemory}!?[]const u8 {
        return dir.readFileAlloc(io, path, arena, .unlimited) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }
};

/// Links the inputs, and `object` with the Sig code, to the file of `base`.
pub fn finish(
    image: *Image,
    base: *link.File,
    options: *const link.File.OpenOptions,
    object: ?[]const u8,
) link.Error!void {
    const comp = base.comp;
    const io = comp.io;
    const diags = &comp.link_diags;
    const arena = image.arena_state.allocator();
    const target = &comp.root_mod.resolved_target.result;
    const machine = machineOf(comp).?;
    const is_dll = comp.config.output_mode == .Lib;
    const subsystem: ?u16 = if (options.subsystem) |subsystem| switch (subsystem) {
        .native => 1,
        .windows => 2,
        .console => 3,
        .posix => 7,
        .efi_application => 10,
        .efi_boot_service_driver => 11,
        .efi_runtime_driver => 12,
        .efi_rom => 13,
    } else if (target.os.tag == .uefi) 10 else null;
    const is_efi = if (subsystem) |value| value >= 10 else false;
    const stripped = comp.config.debug_format == .strip;
    const optimize = options.gc_sections orelse (stripped or is_efi or comp.root_mod.optimize_mode != .debug);

    const gnu_names = [1][2][]const u8{
        .{ "__image_base__", if (machine == .x86) "___ImageBase" else "__ImageBase" },
    };
    const image_base: ?u64 = if (options.image_base) |address| address else if (is_efi) 0 else null;
    var finder: Finder = .{
        .image = image,
        .comp = comp,
        .lib_directories = options.lib_directories,
    };
    var link_options: Linker.Options = .{
        .machine = machine,
        .is_dll = is_dll,
        .is_mingw = target.isMinGW(),
        .name = base.emit.basename(),
        .entry = switch (options.entry) {
            .default, .enabled => .default,
            .disabled => .disabled,
            .named => |name| .{ .named = name },
        },
        .subsystem = subsystem,
        .subsystem_major = options.major_subsystem_version orelse 6,
        .subsystem_minor = options.minor_subsystem_version orelse 0,
        .image_base = image_base,
        .dynamic_base = options.dynamicbase,
        // 32-bit programs can take addresses over 2 GB for negative numbers.
        .large_address_aware = machine != .x86,
        .gc_sections = optimize,
        .fold = switch (comp.config.icf) {
            .none => .none,
            .safe => .safe,
            .all => .all,
        },
        .force_unresolved = options.allow_shlib_undefined orelse false,
        // That of C compiled with `-gdwarf`: nothing else brings such sections along.
        .dwarf = comp.config.debug_format != .strip,
        .no_default_libs = is_efi or !comp.config.link_libc,
        .include = comp.force_undefined_symbols.keys(),
        .merges = if (is_efi) &.{.{ ".rdata", ".data" }} else &.{},
        .alternate_names = if (!is_efi and comp.config.link_libc and target.abi.isGnu()) &gnu_names else &.{},
        .library_finder = .{ .context = &finder, .find = Finder.find },
        .member_reader = .{ .context = &finder, .read = Finder.readMember },
        .build_id = options.build_id != .none,
        .reproducible = options.repro,
        .timestamp = if (options.repro) null else 0,
        .dos_stub = &@import("../Coff.sig").msdos_stub,
    };
    link_options.pdb_path = try Pdb.imagePath(base, options, arena);
    if (!is_dll) link_options.stack_reserve = options.stack_size orelse (16 * 1024 * 1024);
    if (comp.version) |version| {
        link_options.version_major = std.math.cast(u16, version.major) orelse
            return diags.fail("the version of a Windows image has 16-bit parts", .{});
        link_options.version_minor = std.math.cast(u16, version.minor) orelse
            return diags.fail("the version of a Windows image has 16-bit parts", .{});
    }
    if (options.module_definition_file) |path| try image.readDefinitions(comp, options, path, &link_options);
    link_options.exports = image.exports.items;
    link_options.import_hints = image.import_hints.items;
    try refuseOthers(comp, options);
    link_options.wrap = options.symbol_wrap_set.keys();
    link_options.definitions = try definitions(arena, options.defsyms);
    if (comp.config.rdynamic) link_options.export_all = true;
    options.windows.applyAll(arena, &link_options) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.InvalidOption => return diags.fail("options for the linker of Windows contradict each other", .{}),
    };

    const linker = try arena.create(Linker);
    linker.* = Linker.init(arena, link_options) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.LinkFailure => unreachable, // nothing is read yet
    };
    image.linker = linker;
    const bytes = image.run(comp, linker, object) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled, error.AlreadyReported => |e| return e,
        error.LinkFailure => {
            for (linker.errors.items) |text| diags.addError("{s}", .{text});
            return error.AlreadyReported;
        },
    };

    if (options.fatal_warnings and linker.warnings.items.len > 0) {
        for (linker.warnings.items) |text| diags.addError("{s}", .{text});
        return error.AlreadyReported;
    }
    for (linker.warnings.items) |text| log.warn("{s}", .{text});
    try list(comp, options, linker);

    const file = base.file.?;
    writeFile(file, io, bytes) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| return diags.fail("failed to write output file: {t}", .{e}),
    };
    if (link_options.pdb_path != null) try Pdb.write(base, options, linker);
    if (linker.sideBySideManifest() catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.LinkFailure => {
            for (linker.errors.items) |text| diags.addError("{s}", .{text});
            return error.AlreadyReported;
        },
    }) |manifest| {
        const path = try arena.print("{s}.manifest", .{base.emit.sub_path});
        base.emit.root_dir.handle.writeFile(io, .{ .sub_path = path, .data = manifest }) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| return diags.fail("failed to write the manifest '{s}': {t}", .{ path, e }),
        };
    }
    if (comp.emit_implib) |raw_emit_path| {
        const path = try comp.resolveEmitPathFlush(arena, .artifact, raw_emit_path);
        writeImportLibrary(comp.gpa, io, linker, linker.options.name, path.root_dir.handle, path.sub_path) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| return diags.fail("failed to write the import library '{f}': {t}", .{ path, e }),
        };
    }
}

/// What other formats have and this one has not.
fn refuseOthers(comp: *Compilation, options: *const link.File.OpenOptions) link.Error!void {
    const diags = &comp.link_diags;
    const refused = [_]struct { bool, []const u8 }{
        .{ options.linker_script != null, "linker scripts" },
        .{ options.version_script != null, "version scripts" },
        .{ options.entry_addr != null, "an address as the entry point" },
        .{ options.emit_relocs, "--emit-relocs" },
    };
    for (refused) |entry| if (entry[0]) return diags.fail("Windows images have no equivalent for {s}", .{entry[1]});
    // What build systems give for every target, and a program works without.
    const ignored = [_]struct { bool, []const u8 }{
        .{ options.rpath_list.len > 0, "--rpath" },
        .{ options.soname != null, "--soname" },
        .{ options.sort_section != null, "--sort-section" },
        .{ options.compress_debug_sections != .none, "--compress-debug-sections" },
        .{ options.nmagic, "--nmagic" },
    };
    for (ignored) |entry| if (entry[0]) log.warn("{s} has no meaning for Windows images and is ignored", .{entry[1]});
}

fn definitions(arena: Allocator, texts: []const []const u8) Allocator.Error![]const [2][]const u8 {
    const pairs = try arena.alloc([2][]const u8, texts.len);
    // The command line was checked for the `=`.
    for (texts, pairs) |text, *pair| {
        const name, const value = std.mem.cutScalar(u8, text, '=').?;
        pair.* = .{ name, value };
    }
    return pairs;
}

/// The lists that options ask for.
fn list(comp: *Compilation, options: *const link.File.OpenOptions, linker: *Linker) link.Error!void {
    const diags = &comp.link_diags;
    var buffer: [4096]u8 = undefined;
    if (options.print_gc_sections or options.print_icf_sections or options.print_map) {
        var stdout_writer = Io.File.stdout().writer(comp.io, &buffer);
        const w = &stdout_writer.interface;
        printLists(options, linker, w) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.WriteFailed => return diags.fail("cannot write the lists of the linker to the standard output", .{}),
        };
    }
    for ([_]?[]const u8{ options.windows.map, options.windows.output_def }, 0..) |maybe_path, i| {
        const path = maybe_path orelse continue;
        writeList(comp.io, path, linker, i == 1) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| return diags.fail("unable to write '{s}': {t}", .{ path, e }),
        };
    }
}

fn printLists(options: *const link.File.OpenOptions, linker: *Linker, w: *Io.Writer) !void {
    if (options.print_gc_sections or options.print_icf_sections)
        try linker.writeRemoved(w, options.print_gc_sections, options.print_icf_sections);
    if (options.print_map) try linker.writeMap(w);
    try w.flush();
}

/// The map, or the exports as a module definition file.
pub fn writeList(io: Io, path: []const u8, linker: *Linker, definition_file: bool) !void {
    const file = try Io.Dir.cwd().createFile(io, path, .{});
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    if (definition_file) try linker.writeDefinitions(&file_writer.interface) else try linker.writeMap(&file_writer.interface);
    try file_writer.interface.flush();
}

fn run(
    image: *Image,
    comp: *Compilation,
    linker: *Linker,
    object: ?[]const u8,
) (Linker.Error || link.Error)![]const u8 {
    for (try image.allInputs(comp, object)) |input| try linker.addInput(input);
    return linker.link();
}

/// `object` first, then the inputs, and the resources that were compiled.
fn allInputs(image: *Image, comp: *Compilation, object: ?[]const u8) link.Error![]const Linker.Input {
    const arena = image.arena_state.allocator();
    var all: std.ArrayList(Linker.Input) = .empty;
    if (object) |bytes| try all.append(arena, .{ .path = comp.root_name, .bytes = bytes });
    try all.appendSlice(arena, image.inputs.items);
    for (comp.win32_resources.items) |win32_resource| {
        const path = win32_resource.status.success.res_path;
        const bytes = Io.Dir.cwd().readFileAlloc(comp.io, path, arena, .unlimited) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |e| return e,
            else => |e| return comp.link_diags.fail("unable to read '{s}': {t}", .{ path, e }),
        };
        try all.append(arena, .{ .path = path, .bytes = bytes });
    }
    return all.items;
}

/// Writes a static library of `object`, which has the Sig code and gets the name `object_name`, and
/// the inputs.
pub fn finishLibrary(image: *Image, base: *link.File, object: ?[]const u8, object_name: []const u8) link.Error!void {
    if (!archive_file.have) unreachable; // see `wantsLibrary`
    const comp = base.comp;
    const io = comp.io;
    const diags = &comp.link_diags;
    const arena = image.arena_state.allocator();
    const inputs = try image.allInputs(comp, object);
    const target = &comp.root_mod.resolved_target.result;
    const machine = @backingInt(target.toCoffMachine());

    const items = try arena.alloc(archive_file.Item, inputs.len);
    for (inputs, items, 0..) |input, *item, i| {
        const is_code = object != null and i == 0;
        // Like Microsoft's librarian: a linker expects objects.
        const data = if (Merge.isResources(input.bytes)) try image.convertResources(comp, input) else input.bytes;
        const found = archive_file.lib.symbols.coffMachine(data) orelse
            return diags.fail("{s}: not an object file for Windows", .{input.path});
        if (found != machine)
            return diags.fail("{s}: machine mismatch: expected {t}, found 0x{x}", .{ input.path, target.toCoffMachine(), found });
        // Import objects and those of `/bigobj` start with 0 and 0xffff.
        const time_at: usize = if (std.mem.startsWith(u8, data, "\x00\x00\xff\xff")) 8 else 4;
        item.* = .{
            .name = if (is_code) object_name else input.path,
            .date = if (is_code) 0 else std.mem.readInt(u32, data[time_at..][0..4], .little),
            .mode = 0,
            .data = data,
        };
    }

    var failure: archive_file.Failure = .{};
    const writer = archive_file.plan(arena, items, .{ .format = .coff }, &failure) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (failure.member) |member| return diags.fail("{s}: {s}", .{ items[member].name, archive_file.describe(err) });
        return diags.fail("unable to make the static library: {s}", .{archive_file.describe(err)});
    };
    writeArchive(base.file.?, io, writer) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| return diags.fail("failed to write output file: {t}", .{e}),
    };
}

fn writeArchive(file: Io.File, io: Io, writer: archive_file.lib.Writer) !void {
    try file.setLength(io, writer.total);
    var buffer: [16 * 1024]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    writer.write(&file_writer.interface) catch return file_writer.err.?;
    file_writer.interface.flush() catch return file_writer.err.?;
}

fn convertResources(image: *Image, comp: *Compilation, input: Linker.Input) link.Error![]const u8 {
    const diags = &comp.link_diags;
    const arena = image.arena_state.allocator();
    const target = &comp.root_mod.resolved_target.result;
    const machine = machineOf(comp) orelse
        return diags.fail("{s}: no resources for {t}", .{ input.path, target.cpu.arch });
    const linker = try arena.create(Linker);
    return Merge.run(arena, linker, machine, input.path, target.isMinGW(), &.{input}) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.LinkFailure => {
            for (linker.errors.items) |text| diags.addError("{s}", .{text});
            return error.AlreadyReported;
        },
    };
}

/// Makes one object file of `object`, which has the Sig code, and the inputs.
pub fn finishObject(image: *Image, base: *link.File, object: ?[]const u8) link.Error!void {
    const comp = base.comp;
    const diags = &comp.link_diags;
    const arena = image.arena_state.allocator();
    const inputs = try image.allInputs(comp, object);
    const bytes = bytes: {
        // One object, a C file for example, stays as it is.
        if (inputs.len == 1 and Merge.isObject(inputs[0].bytes)) break :bytes inputs[0].bytes;
        const machine = machineOf(comp) orelse
            return diags.fail("objects for {t} cannot be put together to one", .{comp.root_mod.resolved_target.result.cpu.arch});
        const linker = try arena.create(Linker);
        const is_mingw = comp.root_mod.resolved_target.result.isMinGW();
        const merged = Merge.run(arena, linker, machine, base.emit.basename(), is_mingw, inputs) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.LinkFailure => {
                for (linker.errors.items) |text| diags.addError("{s}", .{text});
                return error.AlreadyReported;
            },
        };
        for (linker.warnings.items) |text| log.warn("{s}", .{text});
        break :bytes merged;
    };
    writeFile(base.file.?, comp.io, bytes) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| return diags.fail("failed to write output file: {t}", .{e}),
    };
}

fn writeFile(file: Io.File, io: Io, bytes: []const u8) !void {
    try file.setLength(io, bytes.len);
    try file.writePositionalAll(io, bytes, 0);
}

/// A module definition file: exports, and what the command line does not say.
fn readDefinitions(
    image: *Image,
    comp: *Compilation,
    options: *const link.File.OpenOptions,
    path: []const u8,
    link_options: *Linker.Options,
) link.Error!void {
    const arena = image.arena_state.allocator();
    const diags = &comp.link_diags;
    const source = Io.Dir.cwd().readFileAllocOptions(comp.io, path, arena, .unlimited, .of(u8), 0) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |e| return e,
        else => |e| return diags.fail("unable to read '{s}': {t}", .{ path, e }),
    };
    var problem: []const u8 = "";
    const found = applyDefinitions(arena, source, link_options, .{
        .image_base = options.image_base != null,
        .stack = options.stack_size != null,
        .version = comp.version != null,
    }, &problem) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseError => return diags.fail("{s}: {s}", .{ path, problem }),
    };
    try image.exports.appendSlice(arena, found);
}

/// What the command line says is more important than what the file says.
pub const Given = struct { image_base: bool, stack: bool, version: bool };

/// Changes `o` to what a module definition file says, and returns its exports. `problem` gets the
/// text for `error.ParseError`. `arena` keeps everything.
pub fn applyDefinitions(
    arena: Allocator,
    source: [:0]const u8,
    o: *Linker.Options,
    given: Given,
    problem: *[]const u8,
) error{ OutOfMemory, ParseError }![]const Linker.Export {
    var diagnostics: def.Diagnostics = undefined;
    const machine: std.coff.IMAGE.FILE.MACHINE = @fromBackingInt(@backingInt(o.machine));
    // The memory is that of `arena`.
    const module = def.parse(arena, source, machine, .mingw, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.ParseError => |e| {
            var text: Io.Writer.Allocating = .init(arena);
            diagnostics.writeMsg(&text.writer, source) catch return error.OutOfMemory;
            problem.* = text.written();
            return e;
        },
    };
    if (module.name) |name| o.name = name;
    if (!given.image_base and module.base_address != 0) o.image_base = module.base_address;
    if (!given.stack) if (module.stack_reserve) |size| {
        o.stack_reserve = size;
    };
    if (module.stack_commit) |size| o.stack_commit = size;
    if (module.heap_reserve) |size| o.heap_reserve = size;
    if (module.heap_commit) |size| o.heap_commit = size;
    if (!given.version) if (module.version) |version| {
        o.version_major = version.major;
        o.version_minor = version.minor;
    };
    const found = try arena.alloc(Linker.Export, module.exports.items.len);
    for (module.exports.items, found) |e, *entry| {
        const symbol = e.name;
        const name = e.export_as orelse plain: {
            const decorated = e.ext_name orelse break :plain if (machine == .I386)
                std.mem.cutPrefix(u8, symbol, "_") orelse symbol
            else
                symbol;
            break :plain if (machine == .I386) std.mem.cutPrefix(u8, decorated, "_") orelse decorated else decorated;
        };
        const is_forward = e.ext_name != null and Linker.Export.isForward(name, symbol);
        entry.* = .{
            .name = name,
            .symbol = symbol,
            .forward = if (is_forward) symbol else null,
            .ordinal = e.ordinal,
            .no_name = e.no_name,
            .data = e.type == .DATA,
            .constant = e.type == .CONST,
            .private = e.private,
            .import_name = e.import_name,
        };
    }
    return found;
}

/// The import library for what `linker` exports, for programs that use `name`.
pub fn writeImportLibrary(gpa: Allocator, io: Io, linker: *const Linker, name: []const u8, dir: Io.Dir, path: []const u8) !void {
    const machine: std.coff.IMAGE.FILE.MACHINE = @fromBackingInt(@backingInt(linker.options.machine));
    var module: def.ModuleDefinition = .{
        .name = name,
        .arena = .init(gpa),
        .type = .mingw,
    };
    defer module.deinit();
    const arena = module.arena.allocator();
    for (linker.exports.items) |e| {
        const is_plain = machine != .I386 or e.name[0] == '?' or e.name[0] == '@' or e.name[0] == '_';
        // Functions of C++ have the symbol that callers use, and a shorter name in the library.
        const is_cpp = e.symbol[0] == '?' and e.name[0] != '?' and e.import_name == null and !e.no_name;
        try module.exports.append(arena, .{
            .name = if (is_cpp or (machine == .I386 and std.mem.eql(u8, decorate.undecorate(e.symbol), e.name)))
                e.symbol
            else if (is_plain) e.name else try arena.print("_{s}", .{e.name}),
            .mangled_symbol_name = null,
            .ext_name = null,
            .import_name = if (is_cpp) e.name else e.import_name,
            .export_as = null,
            .no_name = e.no_name,
            .ordinal = e.ordinal,
            .type = if (e.constant) .CONST else if (e.data) .DATA else .CODE,
            .private = e.private,
        });
    }
    // Names of 32-bit programs have more to them than those in the export table.
    if (machine == .I386) module.fixupForImportLibraryGeneration(machine);
    const members = try implib.getMembers(gpa, module, machine);
    defer members.deinit();

    const file = try dir.createFile(io, path, .{ .truncate = true });
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var file_writer = file.writer(io, &buffer);
    try implib.writeCoffArchive(gpa, &file_writer.interface, members);
    try file_writer.interface.flush();
}

test {
    _ = Linker;
    _ = dll;
    _ = @import("options.sig");
    _ = @import("Driver.sig");
    _ = Merge;
    _ = @import("unwind.sig");
    _ = @import("frame.sig");
    _ = Pdb;
}
