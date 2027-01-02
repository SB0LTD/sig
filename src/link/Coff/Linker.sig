//! Links Windows and UEFI images from object files, archives, import libraries and resources.
//!
//! The other half of the native COFF linker, `../Coff.sig`, writes its output in place while the
//! compiler produces code. That suits incremental builds, and relocatable objects and archives.
//! An image made for release needs what only a linker with everything in hand can do: leave out
//! what nothing refers to, fold what is equal, and sort sections. That is done here.
//!
//! All of it works on memory. The caller reads the files, gives them to `addInput`, calls `link`
//! and writes the bytes it gets. Nothing here knows about the compiler, so the tests at the end of
//! this file link complete programs.
//!
//! The steps of `link`:
//! 1. `resolve`: symbols, archive members, default libraries, exports.
//! 2. `mark` and `fold`: garbage collection and identical code folding.
//! 3. `buildImports` and the like: tables that the linker makes itself. These are sections with
//!    relocations like those of objects, so that nothing after this treats them specially.
//! 4. `layout`, `writeSections`: addresses, contents, relocations, headers.
//!
//! After `link` the lists `objects`, `sections`, `outputs` and `symbols` stay valid. They say where
//! everything went, for whoever writes debug information (`sections` in state `.codeview` are the
//! `.debug$S`, `.debug$T`, `.debug$P` and `.debug$H` of the inputs).

const Linker = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.safety.assert;

pub const directives = @import("directives.sig");
pub const resources = @import("resources.sig");
const decorate = @import("decorate.sig");
pub const Export = directives.Export;

arena: Allocator,
options: Options,
/// What went wrong, one text for each problem. Not empty after `error.LinkFailure`.
errors: std.ArrayList([]const u8) = .empty,
/// What the user should know though the image is right, one text for each.
warnings: std.ArrayList([]const u8) = .empty,

objects: std.ArrayList(Object) = .empty,
sections: std.ArrayList(Section) = .empty,
symbols: std.ArrayList(Symbol) = .empty,
outputs: std.ArrayList(Output) = .empty,
globals: std.hash_map.String(u32) = .empty,

archives: std.ArrayList(Archive) = .empty,
loaded_members: std.hash_map.Auto(u64, void) = .empty,
/// Symbols in archives that something refers to and whose members are not loaded yet.
pending: std.ArrayList(u32) = .empty,
pending_done: usize = 0,
import_hints: std.hash_map.String(ImportHint) = .empty,
/// Undefined symbols and the first sections that refer to them.
undefined_uses: std.array_hash_map.Auto(u32, [3]u32) = .empty,
resource_list: std.ArrayList(resources.Resource) = .empty,
default_libs: std.array_hash_map.String(void) = .empty,
default_libs_done: usize = 0,
no_default_libs: std.array_hash_map.String(void) = .empty,
exports: std.ArrayList(Export) = .empty,
exports_done: usize = 0,
alternate_names: std.hash_map.String([]const u8) = .empty,
excluded_symbols: std.hash_map.String(void) = .empty,
common_alignment: std.hash_map.String(u32) = .empty,
merges: std.array_hash_map.String([]const u8) = .empty,
section_flags: std.array_hash_map.String(u32) = .empty,
mismatch_values: std.hash_map.String([]const u8) = .empty,
manifest_dependencies: std.array_hash_map.String(void) = .empty,
/// Names that `--wrap` gives to references.
wrapped: std.hash_map.String([]const u8) = .empty,
/// The options in the inputs as they are, for `Merge.sig`.
directive_texts: std.ArrayList([]const u8) = .empty,
dlls: std.array_hash_map.String(Dll) = .empty,
imports: std.ArrayList(Import) = .empty,
delay_dlls: std.array_hash_map.String(void) = .empty,
base_relocs: std.ArrayList(BaseReloc) = .empty,
pseudo_relocs: std.ArrayList(PseudoReloc) = .empty,
/// Branches that go to another symbol than their relocations say, see `addThunks`. By `thunkKey`.
thunks: std.hash_map.Auto(u64, u32) = .empty,

entry_symbol: u32 = none,
image: []u8 = &.{},
image_size: u32 = 0,
headers_size: u32 = 0,
/// Identifies the image in its debug directory, and in the PDB file that belongs to it.
debug_guid: [16]u8 = @splat(0),
timestamp: u32 = 0,

/// Folded sections, for a list of them.
fold_count: usize = 0,

tls_directory: u32 = none,
load_config: u32 = none,
pseudo_section: u32 = none,
debug_section: u32 = none,
/// In the order of `guard_names`.
guard_tables: [guard_names.len]u32 = @splat(none),
/// The exception handlers of a 32-bit x86 image that lists them all.
handler_table: u32 = none,
handler_count: usize = 0,
/// What has to be in the image because of something else than a reference in a section.
roots: std.ArrayList(u32) = .empty,

pub const Error = error{ OutOfMemory, LinkFailure };

pub const none: u32 = std.math.maxInt(u32);

pub const Machine = enum(u16) {
    x86 = 0x14c,
    x86_64 = 0x8664,
    aarch64 = 0xaa64,

    fn is64(machine: Machine) bool {
        return machine != .x86;
    }

    fn pointerSize(machine: Machine) u32 {
        return if (machine.is64()) 8 else 4;
    }

    /// The relocation that stores the address of a symbol, as wide as a pointer.
    fn addrReloc(machine: Machine) u16 {
        return switch (machine) {
            .x86 => 0x6,
            .x86_64 => 0x1,
            .aarch64 => 0xe,
        };
    }

    /// The relocation that stores a 32-bit address relative to the start of the image.
    fn rvaReloc(machine: Machine) u16 {
        return switch (machine) {
            .x86 => 0x7,
            .x86_64 => 0x3,
            .aarch64 => 0x2,
        };
    }
};

pub const Entry = union(enum) {
    default,
    disabled,
    named: []const u8,
};

pub const Subsystem = struct {
    pub const native = 1;
    pub const posix = 7;
    pub const windows_gui = 2;
    pub const windows_cui = 3;
    pub const efi_application = 10;
};

/// A library that `DEFAULTLIB` of an object asks for, found by the caller.
pub const LibraryFinder = struct {
    context: *anyopaque,
    /// Null when there is no such file.
    find: *const fn (context: *anyopaque, name: []const u8) Error!?Input,
};

/// The files that a thin archive only names, read by the caller.
pub const MemberReader = struct {
    context: *anyopaque,
    /// `name` is relative to the directory of the archive. Null when there is no such file.
    read: *const fn (context: *anyopaque, archive: []const u8, name: []const u8) Error!?[]const u8,
};

/// The dynamic library of a symbol when no import library has the symbol.
pub const ImportHint = struct {
    symbol: []const u8,
    /// What the library calls it. Null: the same.
    name: ?[]const u8 = null,
    /// With or without its extension.
    library: []const u8,
    is_code: bool,
};

pub const Options = struct {
    machine: Machine,
    is_dll: bool = false,
    is_mingw: bool = false,
    /// The output is another object file, made by `Merge.sig`: everything is kept as it is.
    makes_object: bool = false,
    /// The name of the image, written into its export table.
    name: []const u8,
    entry: Entry = .default,
    /// Null: from the entry point.
    subsystem: ?u16 = null,
    subsystem_major: u16 = 6,
    subsystem_minor: u16 = 0,
    version_major: u16 = 0,
    version_minor: u16 = 0,
    image_base: ?u64 = null,
    stack_reserve: u64 = 0x100000,
    stack_commit: u64 = 0x1000,
    heap_reserve: u64 = 0x100000,
    heap_commit: u64 = 0x1000,
    terminal_server_aware: bool = true,
    nx_compatible: bool = true,
    dynamic_base: bool = true,
    high_entropy_va: bool = true,
    large_address_aware: bool = true,
    /// Write base relocations. Without them the image only loads at its image base.
    relocatable: bool = true,
    section_alignment: u32 = page_size,
    file_alignment: u32 = 0x200,
    /// The version of Windows, which nothing looks at.
    os_major: u16 = 6,
    os_minor: u16 = 0,
    /// More flags for the two fields with characteristics in the headers.
    extra_dll_flags: u16 = 0,
    extra_characteristics: u16 = 0,
    /// The shadow stack may be used.
    cet_compatible: bool = false,
    /// Space in front of functions, for patches at run time.
    function_pad: u32 = 0,
    /// Leave out sections that nothing refers to.
    gc_sections: bool = false,
    /// Keep only one of functions and constants that are equal.
    fold: Fold = .none,
    /// Make undefined symbols 0 instead of an error.
    force_unresolved: bool = false,
    /// Use the first of several definitions instead of an error.
    force_multiple: bool = false,
    guard_control_flow: bool = false,
    guard_longjmp: bool = true,
    /// The table of places where exceptions continue. Only with `guard_control_flow`.
    guard_ehcont: bool = false,
    /// For the field `DependentLoadFlags` of the load configuration.
    dependent_load_flags: ?u16 = null,
    /// 32-bit x86: the table with exception handlers.
    safe_handlers: enum {
        /// If all objects list theirs.
        possible,
        /// An object that does not is an error.
        required,
        no,
    } = .possible,
    /// Keep the `.debug_*` sections of the inputs.
    dwarf: bool = false,
    no_default_libs: bool = false,
    include: []const []const u8 = &.{},
    exports: []const Export = &.{},
    /// Pairs: a name, and the symbol to use when nothing defines it.
    alternate_names: []const [2][]const u8 = &.{},
    /// Pairs: a section, and the one that it becomes a part of.
    merges: []const [2][]const u8 = &.{},
    /// Names of sections, with the attributes that they get.
    section_flags: []const SectionFlags = &.{},
    /// Symbols whose sections come first, best first.
    order: []const []const u8 = &.{},
    /// Pairs: a symbol, and a number or another symbol.
    definitions: []const [2][]const u8 = &.{},
    /// Functions `f` whose uses go to `__wrap_f`, while those of `__real_f` go to `f`.
    wrap: []const []const u8 = &.{},
    /// Null: a DLL for MinGW that names no exports exports everything.
    export_all: ?bool = null,
    /// Symbols that `export_all` leaves out.
    excluded_symbols: []const []const u8 = &.{},
    /// Export `f` for `_f@4`.
    kill_at: bool = false,
    /// MinGW: data of a dynamic library can be used without a declaration.
    auto_import: bool = true,
    /// 32-bit MinGW: `_f` is good enough for `_f@4`, and the other way round.
    stdcall_fixup: bool = true,
    /// MinGW: data of a dynamic library can be used where only code of the runtime can fill in its
    /// address.
    pseudo_relocs: bool = true,
    /// Archives whose symbols `export_all` leaves out, without `.a` or `.lib`, or `ALL`.
    excluded_libs: []const []const u8 = &.{},
    /// Libraries to look for, as if an object asked for them.
    default_libs: []const []const u8 = &.{},
    /// Pairs: a key, and a value that has to be the same in all objects that have the key.
    mismatch_values: []const [2][]const u8 = &.{},
    /// Libraries that no object can ask for.
    disallowed_libs: []const []const u8 = &.{},
    delay_load: []const []const u8 = &.{},
    /// The program can unload its delayed libraries again.
    delay_unload: bool = false,
    manifest: Manifest = .{},
    import_hints: []const ImportHint = &.{},
    library_finder: ?LibraryFinder = null,
    member_reader: ?MemberReader = null,
    /// The path of the PDB file as written into the image. Null: no reference to one.
    pdb_path: ?[]const u8 = null,
    build_id: bool = false,
    /// Say in the image that equal inputs give equal bytes.
    reproducible: bool = false,
    /// Null: made from the contents.
    timestamp: ?u32 = 0,
    /// Everything before the PE signature. Its length is a multiple of 8.
    dos_stub: []const u8 = &default_dos_stub,
    /// How far a call of ARM64 goes. Less only in tests.
    branch_reach: u32 = 1 << 27,
};

pub const Fold = enum {
    none,
    /// Not what a program could tell apart: functions whose address is taken, and constants.
    safe,
    all,
};

pub const SectionFlags = struct {
    name: []const u8,
    flags: u32,
};

pub const Manifest = struct {
    kind: enum {
        /// A file, if an object depends on another assembly.
        needed,
        no,
        file,
        /// A resource of the image.
        embedded,
    } = .needed,
    /// The number of that resource. Null: 2 for a DLL and 1 for a program.
    id: ?u16 = null,
    /// Attributes of `requestedExecutionLevel`. Null: nothing about it.
    execution_level: ?[]const u8 = "level='asInvoker' uiAccess='false'",
    /// The text of a manifest that ours becomes a part of.
    input: ?[]const u8 = null,
    /// Attributes of assemblies that the image needs, in addition to what objects say.
    dependencies: []const []const u8 = &.{},
};

const default_dos_stub: [64]u8 = stub: {
    var bytes: [64]u8 = @splat(0);
    bytes[0] = 'M';
    bytes[1] = 'Z';
    bytes[0x3c] = 64;
    break :stub bytes;
};

pub const Input = struct {
    /// For messages.
    path: []const u8,
    bytes: []const u8,
    /// Load all members of an archive.
    whole_archive: bool = false,
};

pub const Object = struct {
    path: []const u8,
    /// The name inside the archive `path`. Empty for a file of its own.
    member: []const u8,
    /// Its sections are next to each other in `sections`.
    first_section: u32,
    section_count: u32,
    /// By index in the symbol table of the object. `none` for auxiliary records.
    symbols: []u32,
    /// When it was made, in seconds, if whoever made it says so.
    timestamp: u32 = 0,
    /// It lists the functions whose address it takes: see `buildGuardTables`.
    has_guard_data: bool = false,
    /// 32-bit x86: its list of exception handlers is complete.
    has_safe_handlers: bool = false,
    /// The value of its symbol `@feat.00`.
    features: u32 = 0,

    pub fn format(object: Object, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (object.member.len == 0) return w.writeAll(object.path);
        try w.print("{s}({s})", .{ object.path, object.member });
    }
};

pub const Section = struct {
    /// `none` for sections that the linker makes.
    object: u32,
    name: []const u8,
    /// Shorter than `size` if the rest is zero.
    data: []const u8 = "",
    size: u32,
    alignment: u32 = 1,
    flags: u32,
    /// Records of 10 bytes, as in the file. For the linker's own sections the number of the symbol
    /// is an index into `symbols`.
    relocs: []const u8 = "",
    /// Offsets of the relocations count from here.
    address: u32 = 0,
    selection: u8 = 0,
    checksum: u32 = 0,
    comdat: enum { no, waiting, kept } = .no,
    state: State = .active,
    /// This section lives and dies with that one.
    parent: u32 = none,
    first_child: u32 = none,
    next_child: u32 = none,
    /// Kept without a reference to it. False for COMDAT sections, and for imports.
    root: bool = true,
    live: bool = false,
    /// The equal section that is used instead.
    replacement: u32 = none,
    /// Of a COMDAT section, the symbol that the choice between several goes by.
    leader: u32 = none,
    /// The place in `Options.order`.
    order: u32 = none,
    /// Orders sections of the same name. 0 for those of the linker.
    group: u64 = 1,
    rva: u32 = 0,
    /// Index into `outputs`.
    output: u32 = none,

    pub const State = enum {
        active,
        /// Not in the image: another definition was chosen, or it only informs the linker.
        dropped,
        /// Type and symbol information for the PDB file.
        codeview,
        /// Tables for control flow guard.
        guard,
    };
};

pub const Symbol = struct {
    name: []const u8,
    kind: Kind = .undefined,
    is_global: bool = false,
    is_function: bool = false,
    /// Something needs it.
    referenced: bool = false,
    /// It stands for the slot of an import. Every use needs a pseudo relocation.
    auto_import: bool = false,
    object: u32 = none,
    /// Of a definition. `none`: `value` counts from the start of the image.
    section: u32 = none,
    /// Offset in the section, absolute value, or size of a common symbol.
    value: u64 = 0,
    /// The symbol to use if this one stays undefined.
    fallback: u32 = none,
    archive: u32 = none,
    archive_offset: u32 = 0,

    pub const Kind = enum { undefined, lazy, defined, absolute, common };
};

pub const Output = struct {
    name: []const u8,
    flags: u32,
    rva: u32 = 0,
    virtual_size: u32 = 0,
    file_offset: u32 = 0,
    file_size: u32 = 0,
    /// Those with contents come first.
    sections: std.ArrayList(u32) = .empty,
};

const Archive = struct {
    path: []const u8,
    bytes: []const u8,
    long_names: []const u8 = "",
    /// It has the names of its members, not their contents.
    thin: bool = false,
};

const Dll = struct {
    name: []const u8,
    delayed: bool,
};

const Import = struct {
    dll: u32,
    /// Null: by number.
    name: ?[]const u8,
    /// The number, or a guess of the position in the table of names.
    hint: u16,
    slot: u32,
};

const BaseReloc = struct {
    rva: u32,
    type: u4,

    fn lessThan(_: void, a: BaseReloc, b: BaseReloc) bool {
        return a.rva < b.rva;
    }
};

const PseudoReloc = struct {
    section: u32,
    offset: u32,
    symbol: u32,
    bits: u8,
};

pub const Reloc = struct {
    offset: u32,
    symbol: u32,
    type: u16,
};

const scn = struct {
    const code: u32 = 0x20;
    const initialized: u32 = 0x40;
    const uninitialized: u32 = 0x80;
    const info: u32 = 0x200;
    const remove: u32 = 0x800;
    const comdat: u32 = 0x1000;
    const more_relocs: u32 = 0x0100_0000;
    const discardable: u32 = 0x0200_0000;
    const not_cached: u32 = 0x0400_0000;
    const not_paged: u32 = 0x0800_0000;
    const shared: u32 = 0x1000_0000;
    const execute: u32 = 0x2000_0000;
    const read: u32 = 0x4000_0000;
    const write: u32 = 0x8000_0000;

    /// What an image keeps.
    const kept: u32 = code | initialized | uninitialized | discardable | not_cached | not_paged |
        shared | execute | read | write;
};

const select = struct {
    const no_duplicates = 1;
    const any = 2;
    const same_size = 3;
    const exact_match = 4;
    const associative = 5;
    const largest = 6;
    const newest = 7;
};

const directory = struct {
    const exports = 0;
    const imports = 1;
    const resource = 2;
    const exception = 3;
    const base_reloc = 5;
    const debug = 6;
    const tls = 9;
    const load_config = 10;
    const iat = 12;
    const delay_import = 13;
    const count = 16;
};

const page_size = 0x1000;
/// Windows does not load images with more.
const max_outputs = 96;

pub const imp_prefix = "__imp_";

// Reading and writing.

fn read16(bytes: []const u8, offset: usize) u16 {
    return std.mem.readInt(u16, bytes[offset..][0..2], .little);
}

fn read32(bytes: []const u8, offset: usize) u32 {
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}

fn read64(bytes: []const u8, offset: usize) u64 {
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}

fn write16(bytes: []u8, offset: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[offset..][0..2], value, .little);
}

fn write32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}

fn write64(bytes: []u8, offset: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[offset..][0..8], value, .little);
}

fn alignUp(value: u64, alignment: u64) u64 {
    return (value + alignment - 1) & ~(alignment - 1);
}

fn cString(bytes: []const u8, offset: usize) ?[]const u8 {
    if (offset >= bytes.len) return null;
    const end = std.mem.findScalarPos(u8, bytes, offset, 0) orelse return null;
    return bytes[offset..end];
}

pub fn init(arena: Allocator, options: Options) Error!Linker {
    var l: Linker = .{ .arena = arena, .options = options };
    for (options.alternate_names) |pair| try l.alternate_names.put(arena, pair[0], pair[1]);
    for (options.merges) |pair| try l.merges.put(arena, pair[0], pair[1]);
    for (options.import_hints) |hint| try l.import_hints.put(arena, hint.symbol, hint);
    for (options.delay_load) |name| try l.delay_dlls.put(arena, try lowerDll(arena, name), {});
    for (options.section_flags) |section| try l.section_flags.put(arena, section.name, section.flags);
    for (options.excluded_symbols) |name| try l.excluded_symbols.put(arena, name, {});
    for (options.default_libs) |name| try l.default_libs.put(arena, try libraryName(arena, name), {});
    for (options.mismatch_values) |pair| try l.mismatch_values.put(arena, pair[0], pair[1]);
    for (options.manifest.dependencies) |text| try l.manifest_dependencies.put(arena, text, {});
    for (options.disallowed_libs) |name| try l.no_default_libs.put(arena, try libraryName(arena, name), {});
    for (options.wrap) |name| {
        const plain = try l.mangled(name);
        try l.wrapped.put(arena, plain, try l.mangled(try arena.print("__wrap_{s}", .{name})));
        try l.wrapped.put(arena, try l.mangled(try arena.print("__real_{s}", .{name})), plain);
    }
    return l;
}

/// Reports a problem. The link goes on until the end of the current step.
pub fn fail(l: *Linker, comptime format: []const u8, args: anytype) Allocator.Error!void {
    try l.errors.append(l.arena, try l.arena.print(format, args));
}

pub fn warn(l: *Linker, comptime format: []const u8, args: anytype) Allocator.Error!void {
    try l.warnings.append(l.arena, try l.arena.print(format, args));
}

pub fn check(l: *Linker) Error!void {
    if (l.errors.items.len > 0) return error.LinkFailure;
}

// Inputs.

const bigobj_class_id = [16]u8{
    0xc7, 0xa1, 0xba, 0xd1, 0xee, 0xba, 0xa9, 0x4b,
    0xaf, 0x20, 0xfa, 0xf6, 0x6a, 0xa4, 0xdc, 0xb8,
};

pub fn addInput(l: *Linker, input: Input) Error!void {
    if (std.mem.startsWith(u8, input.bytes, "!<arch>\n") or std.mem.startsWith(u8, input.bytes, "!<thin>\n")) {
        try l.addArchive(input);
    } else if (resources.isRes(input.bytes)) {
        resources.parse(l.arena, input.bytes, &l.resource_list) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try l.fail("{s}: damaged resource file", .{input.path}),
        };
    } else {
        try l.addMember(input.path, "", input.bytes);
    }
}

/// An object file or a short import, from an archive or on its own.
fn addMember(l: *Linker, path: []const u8, member: []const u8, bytes: []const u8) Error!void {
    const name: Object = .{
        .path = path,
        .member = member,
        .first_section = 0,
        .section_count = 0,
        .symbols = &.{},
    };
    if (bytes.len < 20) return l.fail("{f}: too short for an object file", .{name});
    // A static library of ours can have these.
    if (resources.isRes(bytes)) return l.addInput(.{ .path = path, .bytes = bytes });
    if (std.mem.startsWith(u8, bytes, "BC\xc0\xde") or read32(bytes, 0) == 0x0b17c0de)
        return l.fail("{f}: is LLVM bitcode; this linker does no link-time optimization", .{name});
    if (std.mem.startsWith(u8, bytes, "MZ"))
        return l.fail("{f}: is a program or a dynamic library; link its import library instead", .{name});

    if (read16(bytes, 0) == 0 and read16(bytes, 2) == 0xffff) {
        const version = read16(bytes, 4);
        if (version == 0) return l.addShortImport(name, bytes);
        if (version >= 2 and bytes.len >= 56 and std.mem.eql(u8, bytes[12..28], &bigobj_class_id))
            return l.addObject(name, bytes, .{
                .machine = read16(bytes, 6),
                .timestamp = read32(bytes, 8),
                .section_count = read32(bytes, 44),
                .symbol_offset = read32(bytes, 48),
                .symbol_count = read32(bytes, 52),
                .section_offset = 56,
                .big = true,
            });
        return l.fail("{f}: made for link-time optimization by another compiler (/GL)", .{name});
    }
    try l.addObject(name, bytes, .{
        .machine = read16(bytes, 0),
        .timestamp = read32(bytes, 4),
        .section_count = read16(bytes, 2),
        .symbol_offset = read32(bytes, 8),
        .symbol_count = read32(bytes, 12),
        .section_offset = 20 + @as(usize, read16(bytes, 16)),
        .big = false,
    });
}

const ObjectHeader = struct {
    machine: u16,
    timestamp: u32 = 0,
    section_count: u32,
    symbol_offset: usize,
    symbol_count: u32,
    section_offset: usize,
    big: bool,
};

const RawSymbol = struct {
    name: []const u8,
    value: u32,
    section: i32,
    type: u16,
    class: u8,
    aux: u32,

    const external = 2;
    const static = 3;
    const weak_external = 105;
};

const ObjectReader = struct {
    bytes: []const u8,
    header: ObjectHeader,
    strings: []const u8,

    fn symbolSize(r: ObjectReader) usize {
        return if (r.header.big) 20 else 18;
    }

    fn record(r: ObjectReader, index: u32) []const u8 {
        const size = r.symbolSize();
        return r.bytes[r.header.symbol_offset + (size * index) ..][0..size];
    }

    fn symbol(r: ObjectReader, index: u32) ?RawSymbol {
        const bytes = r.record(index);
        const name = if (read32(bytes, 0) == 0)
            cString(r.strings, read32(bytes, 4)) orelse return null
        else
            std.mem.sliceTo(bytes[0..8], 0);
        const rest: usize = if (r.header.big) 16 else 14;
        return .{
            .name = name,
            .value = read32(bytes, 8),
            .section = if (r.header.big)
                @bitCast(read32(bytes, 12))
            else section: {
                // An object of the old format can have 65279 sections. The numbers over that are negative.
                const number = read16(bytes, 12);
                break :section if (number <= 0xfeff) number else @as(i16, @bitCast(number));
            },
            .type = read16(bytes, rest),
            .class = bytes[rest + 2],
            .aux = bytes[rest + 3],
        };
    }

    fn sectionName(r: ObjectReader, header: []const u8) ?[]const u8 {
        const short = std.mem.sliceTo(header[0..8], 0);
        if (short.len < 2 or short[0] != '/') return short;
        if (short[1] == '/') {
            // Six digits of base 64, for tables over 10 MB.
            var offset: usize = 0;
            for (short[2..]) |byte| {
                const digit: usize = switch (byte) {
                    'A'...'Z' => byte - 'A',
                    'a'...'z' => byte - 'a' + 26,
                    '0'...'9' => byte - '0' + 52,
                    '+' => 62,
                    '/' => 63,
                    else => return null,
                };
                offset = (offset * 64) + digit;
            }
            return cString(r.strings, offset);
        }
        const offset = std.fmt.parseUnsigned(usize, short[1..], 10) catch return null;
        return cString(r.strings, offset);
    }
};

fn isCodeview(name: []const u8) bool {
    return std.mem.startsWith(u8, name, ".debug$");
}

fn isDwarf(name: []const u8) bool {
    return std.mem.startsWith(u8, name, ".debug_");
}

fn isGuard(name: []const u8) bool {
    return std.mem.startsWith(u8, name, ".gfids") or std.mem.startsWith(u8, name, ".giats") or
        std.mem.startsWith(u8, name, ".gljmp") or std.mem.startsWith(u8, name, ".gehcont");
}

fn addObject(l: *Linker, name: Object, bytes: []const u8, header: ObjectHeader) Error!void {
    const arena = l.arena;
    if (header.machine == 0xa641 or header.machine == 0xa64e)
        return l.fail("{f}: made for ARM64EC, which this linker does not support", .{name});
    if (header.machine != 0 and header.machine != @backingInt(l.options.machine))
        return l.fail("{f}: made for another processor (machine type 0x{x})", .{ name, header.machine });

    const symbol_size: usize = if (header.big) 20 else 18;
    const symbols_end = header.symbol_offset + (symbol_size * header.symbol_count);
    if (header.section_offset + (@as(usize, 40) * header.section_count) > bytes.len or
        symbols_end > bytes.len) return l.fail("{f}: damaged object file", .{name});

    const r: ObjectReader = .{
        .bytes = bytes,
        .header = header,
        .strings = if (header.symbol_offset == 0) "" else bytes[symbols_end..],
    };

    const object_index: u32 = @intCast(l.objects.items.len);
    const first_section: u32 = @intCast(l.sections.items.len);
    try l.objects.append(arena, .{
        .path = name.path,
        .member = name.member,
        .first_section = first_section,
        .section_count = header.section_count,
        .symbols = try arena.alloc(u32, header.symbol_count),
        .timestamp = header.timestamp,
    });
    @memset(l.objects.items[object_index].symbols, none);

    try l.sections.ensureUnusedCapacity(arena, header.section_count);
    var option_texts: std.ArrayList([]const u8) = .empty;
    for (0..header.section_count) |i| {
        const sh = bytes[header.section_offset + (40 * i) ..][0..40];
        const section_name = r.sectionName(sh) orelse
            return l.fail("{f}: section {d} has a damaged name", .{ name, i + 1 });
        const flags = read32(sh, 36);
        const raw_size = read32(sh, 16);
        const raw_offset = read32(sh, 20);
        const is_zero = flags & scn.uninitialized != 0 or raw_offset == 0;
        if (!is_zero and @as(usize, raw_offset) + raw_size > bytes.len)
            return l.fail("{f}: section {d} is outside of the file", .{ name, i + 1 });

        var reloc_count: usize = read16(sh, 32);
        var reloc_offset: usize = read32(sh, 24);
        if (flags & scn.more_relocs != 0 and reloc_count == 0xffff) {
            // The first record holds the real number, itself included.
            if (reloc_offset + 10 > bytes.len)
                return l.fail("{f}: section {d} has damaged relocations", .{ name, i + 1 });
            reloc_count = read32(bytes, reloc_offset);
            if (reloc_count == 0)
                return l.fail("{f}: section {d} has damaged relocations", .{ name, i + 1 });
            reloc_count -= 1;
            reloc_offset += 10;
        }
        if (reloc_count > 0 and reloc_offset + (10 * reloc_count) > bytes.len)
            return l.fail("{f}: section {d} has damaged relocations", .{ name, i + 1 });

        const align_field: u5 = @intCast((flags >> 20) & 0xf);
        if (align_field == 15) return l.fail("{f}: section {d} has an unknown alignment", .{ name, i + 1 });
        var section: Section = .{
            .object = object_index,
            .name = section_name,
            .data = if (is_zero) "" else bytes[raw_offset..][0..raw_size],
            .size = raw_size,
            // No alignment in the header means 16, as for LINK.EXE.
            .alignment = if (align_field == 0) 16 else @as(u32, 1) << (align_field - 1),
            .flags = flags,
            .relocs = if (reloc_count == 0) "" else bytes[reloc_offset..][0 .. 10 * reloc_count],
            .address = read32(sh, 12),
        };
        if (std.mem.eql(u8, section_name, ".drectve")) {
            section.state = .dropped;
            try option_texts.append(arena, section.data);
            if (l.options.makes_object) try l.directive_texts.append(arena, section.data);
        } else if (isCodeview(section_name)) {
            section.state = .codeview;
        } else if (isGuard(section_name)) {
            section.state = .guard;
            l.objects.items[object_index].has_guard_data = true;
        } else if (l.options.machine == .x86 and std.mem.eql(u8, section_name, ".sxdata")) {
            section.state = .guard;
        } else if (flags & (scn.remove | scn.info) != 0 and !(l.options.makes_object and flags & scn.remove == 0)) {
            section.state = .dropped;
        } else if (isDwarf(section_name) and !l.options.dwarf and !l.options.makes_object) {
            section.state = .dropped;
        } else if (std.mem.startsWith(u8, section_name, ".idata$")) {
            section.group = gnu_import_group;
        } else if (std.mem.eql(u8, section_name, ".sxdata") or
            std.mem.startsWith(u8, section_name, ".voltbl") or
            std.mem.startsWith(u8, section_name, ".llvm"))
        {
            // Exception handlers of 32-bit x86, and hints for other linkers.
            section.state = .dropped;
        }
        if (flags & scn.comdat != 0) section.root = false;
        l.sections.appendAssumeCapacity(section);
    }

    try l.addObjectSymbols(name, r, object_index);

    const symbols = l.objects.items[object_index].symbols;
    for (l.sections.items[first_section..], 1..) |section, number| {
        if (section.state == .dropped) continue;
        var i: usize = 0;
        while (i < section.relocs.len) : (i += 10) {
            const symbol = read32(section.relocs, i + 4);
            if (symbol >= symbols.len or symbols[symbol] == none)
                return l.fail("{f}: section {d} has a relocation without a symbol", .{ name, number });
        }
    }
    // Whoever links the new object gets them.
    if (l.options.makes_object) return;
    for (first_section..l.sections.items.len) |index| try l.splitUnwindTable(@intCast(index));
    for (option_texts.items) |text| try l.addDirectives(name, text);
}

/// Gives each function its own part of the table with the places of all unwind data, if the object
/// has its functions in different sections: otherwise all of them would stay because of the table.
fn splitUnwindTable(l: *Linker, index: u32) Error!void {
    const table = l.sections.items[index];
    const entry_size: u32 = switch (l.options.machine) {
        .x86_64 => 12,
        .aarch64 => 8,
        .x86 => return,
    };
    if (table.state != .active or table.comdat != .no or table.parent != none) return;
    if (!std.mem.eql(u8, table.name, ".pdata")) return;
    if (table.size % entry_size != 0 or table.data.len != table.size) return;
    const count = table.size / entry_size;
    if (count < 2) return;

    // The functions, and where the relocations of each entry end. Nothing changes unless all are known.
    const symbols = l.objects.items[table.object].symbols;
    const parents = try l.arena.alloc(u32, count);
    const ends = try l.arena.alloc(usize, count);
    var at: usize = 0;
    var is_same = true;
    for (parents, ends, 0..) |*parent, *end, i| {
        const start: u32 = @intCast(i * entry_size);
        parent.* = none;
        while (at < relocCount(table)) : (at += 1) {
            const reloc = relocAt(table, at);
            if (reloc.offset < start) return;
            if (reloc.offset >= start + entry_size) break;
            if (reloc.offset != start) continue;
            const symbol = l.symbols.items[symbols[reloc.symbol]];
            if (symbol.kind != .defined or symbol.section == none) return;
            const section = l.sections.items[symbol.section];
            if (section.object != table.object or section.state != .active) return;
            parent.* = symbol.section;
        }
        if (parent.* == none) return;
        if (parent.* != parents[0]) is_same = false;
        end.* = at;
    }
    if (at != relocCount(table) or is_same) return;

    try l.sections.ensureUnusedCapacity(l.arena, count);
    var begin: usize = 0;
    for (parents, ends, 0..) |parent, end, i| {
        const start: u32 = @intCast(i * entry_size);
        var part = table;
        part.data = table.data[start..][0..entry_size];
        part.size = entry_size;
        part.alignment = 4;
        part.relocs = table.relocs[10 * begin .. 10 * end];
        part.address = table.address + start;
        part.root = false;
        part.parent = parent;
        part.next_child = l.sections.items[parent].first_child;
        l.sections.items[parent].first_child = @intCast(l.sections.items.len);
        l.sections.appendAssumeCapacity(part);
        begin = end;
    }
    l.sections.items[index].state = .dropped;
}

fn addObjectSymbols(l: *Linker, name: Object, r: ObjectReader, object_index: u32) Error!void {
    const count = r.header.symbol_count;
    const first_section = l.objects.items[object_index].first_section;
    const symbols = l.objects.items[object_index].symbols;

    // The first symbols of COMDAT sections that nobody else can see.
    var local_leaders: std.ArrayList([2]u32) = .empty;

    // Which COMDAT sections stay has to be known before their other symbols are defined, and
    // an associative section can come before the one it belongs to.
    var i: u32 = 0;
    while (i < count) {
        const raw = r.symbol(i) orelse return l.fail("{f}: symbol {d} has a damaged name", .{ name, i });
        const next = i + 1 + raw.aux;
        if (next > count or raw.section > @as(i64, r.header.section_count))
            return l.fail("{f}: symbol {d} is damaged", .{ name, i });
        defer i = next;
        if (raw.section <= 0) continue;
        const section_index = first_section + @as(u32, @intCast(raw.section)) - 1;
        const section = &l.sections.items[section_index];
        if (raw.class == RawSymbol.static and raw.aux > 0 and raw.value == 0 and
            section.selection == 0 and std.mem.eql(u8, raw.name, section.name))
        {
            const aux = r.record(i + 1);
            section.checksum = read32(aux, 8);
            if (section.flags & scn.comdat == 0) continue;
            section.selection = aux[14];
            if (section.selection == select.associative) {
                var number: u32 = read16(aux, 12);
                if (r.header.big) number |= @as(u32, read16(aux, 16)) << 16;
                if (number == 0 or number > r.header.section_count)
                    return l.fail("{f}: section {s} belongs to a section that does not exist", .{
                        name, section.name,
                    });
                section.parent = first_section + number - 1;
            } else {
                section.comdat = .waiting;
            }
            continue;
        }
        if (section.comdat != .waiting) continue;
        section.comdat = .kept;
        if (raw.class != RawSymbol.external or
            (l.options.is_mingw and mingwParentName(section.name) != null))
        {
            try local_leaders.append(l.arena, .{ section_index, i });
            continue;
        }
        symbols[i] = try l.addLeader(name, object_index, section_index, raw);
        l.sections.items[section_index].leader = symbols[i];
    }

    for (0..r.header.section_count) |n| {
        const index: u32 = first_section + @as(u32, @intCast(n));
        const section = &l.sections.items[index];
        if (l.options.is_mingw and section.comdat != .no and section.parent == none) {
            // GCC gives the unwind data of `.text$f` no link to it but the name.
            const suffix = mingwParentName(section.name) orelse continue;
            section.root = true;
            for (l.sections.items[first_section..], first_section..) |other, other_index| {
                if (other.comdat == .no) continue;
                const other_suffix = std.mem.cutPrefix(u8, other.name, ".text$") orelse continue;
                if (!std.mem.eql(u8, suffix, other_suffix)) continue;
                section.parent = @intCast(other_index);
                break;
            }
        }
    }
    for (0..r.header.section_count) |n| {
        const index: u32 = first_section + @as(u32, @intCast(n));
        if (l.sections.items[index].parent == none) continue;
        var top = index;
        var steps: usize = 0;
        while (l.sections.items[top].parent != none) : (steps += 1) {
            if (steps > r.header.section_count)
                return l.fail("{f}: sections that belong to each other in a circle", .{name});
            top = l.sections.items[top].parent;
        }
        const section = &l.sections.items[index];
        const parent = &l.sections.items[section.parent];
        section.root = false;
        section.next_child = parent.first_child;
        parent.first_child = index;
        if (l.sections.items[top].state == .dropped) section.state = .dropped;
    }

    i = 0;
    while (i < count) {
        const raw = r.symbol(i).?;
        defer i += 1 + raw.aux;
        if (symbols[i] != none) continue;
        const is_external = raw.class == RawSymbol.external or raw.class == RawSymbol.weak_external;
        const is_function = raw.type >> 4 == 2;
        if (raw.section > 0) {
            const section_index = first_section + @as(u32, @intCast(raw.section)) - 1;
            const definition: Symbol = .{
                .name = raw.name,
                .kind = .defined,
                .is_function = is_function,
                .object = object_index,
                .section = section_index,
                .value = raw.value,
            };
            if (!is_external) {
                symbols[i] = try l.addSymbol(definition);
            } else if (l.sections.items[section_index].state == .dropped) {
                // The definition that was chosen has the same symbols.
                symbols[i] = try l.global(raw.name);
            } else {
                symbols[i] = try l.global(raw.name);
                try l.define(symbols[i], definition);
            }
        } else if (raw.section < 0) {
            const definition: Symbol = .{
                .name = raw.name,
                .kind = .absolute,
                .object = object_index,
                .value = raw.value,
            };
            if (is_external) {
                symbols[i] = try l.global(raw.name);
                try l.define(symbols[i], definition);
            } else {
                symbols[i] = try l.addSymbol(definition);
                if (raw.section == -1 and std.mem.eql(u8, raw.name, "@feat.00")) {
                    l.objects.items[object_index].has_safe_handlers = raw.value & 1 != 0;
                    l.objects.items[object_index].features = raw.value;
                }
            }
        } else if (raw.class == RawSymbol.external and raw.value > 0) {
            symbols[i] = try l.global(raw.name);
            const symbol = &l.symbols.items[symbols[i]];
            switch (symbol.kind) {
                .undefined, .lazy => {
                    symbol.kind = .common;
                    symbol.object = object_index;
                    symbol.value = raw.value;
                    symbol.fallback = none;
                },
                .common => symbol.value = @max(symbol.value, raw.value),
                .defined, .absolute => {},
            }
        } else if (is_external) {
            symbols[i] = try l.global(l.wrapped.get(raw.name) orelse raw.name);
            if (raw.class == RawSymbol.external) try l.reference(symbols[i]);
        } else {
            symbols[i] = try l.addSymbol(.{ .name = raw.name, .object = object_index });
        }
    }

    for (local_leaders.items) |leader| l.sections.items[leader[0]].leader = symbols[leader[1]];

    // The fallback of a weak symbol can come after it.
    i = 0;
    while (i < count) {
        const raw = r.symbol(i).?;
        defer i += 1 + raw.aux;
        if (raw.class != RawSymbol.weak_external or raw.section != 0) continue;
        if (raw.aux == 0) return l.fail("{f}: weak symbol {s} has no fallback", .{ name, raw.name });
        const other = read32(r.record(i + 1), 0);
        if (other >= count or symbols[other] == none)
            return l.fail("{f}: weak symbol {s} has a damaged fallback", .{ name, raw.name });
        const symbol = &l.symbols.items[symbols[i]];
        if (symbols[other] == symbols[i]) continue;
        switch (symbol.kind) {
            .undefined, .lazy => if (symbol.fallback == none) {
                symbol.kind = .undefined;
                symbol.object = object_index;
                symbol.fallback = symbols[other];
                try l.reference(symbols[other]);
            },
            .defined, .absolute, .common => {},
        }
    }
}

/// The function whose unwind data a section of GCC holds.
fn mingwParentName(name: []const u8) ?[]const u8 {
    for ([_][]const u8{ ".pdata$", ".xdata$", ".eh_frame$" }) |prefix| {
        if (std.mem.cutPrefix(u8, name, prefix)) |suffix| return suffix;
    }
    return null;
}

fn addSymbol(l: *Linker, symbol: Symbol) Allocator.Error!u32 {
    const index: u32 = @intCast(l.symbols.items.len);
    try l.symbols.append(l.arena, symbol);
    return index;
}

/// The symbol with that name, made undefined if there was none.
fn global(l: *Linker, name: []const u8) Allocator.Error!u32 {
    const gop = try l.globals.getOrPut(l.arena, name);
    if (!gop.found_existing) {
        gop.value_ptr.* = try l.addSymbol(.{ .name = name, .is_global = true });
    }
    return gop.value_ptr.*;
}

/// Says that the symbol is needed, which loads the archive member that has it.
fn reference(l: *Linker, index: u32) Allocator.Error!void {
    const symbol = &l.symbols.items[index];
    symbol.referenced = true;
    if (symbol.kind == .lazy) try l.pending.append(l.arena, index);
}

/// For what is needed even if no section refers to it.
fn addRoot(l: *Linker, index: u32) Allocator.Error!void {
    try l.roots.append(l.arena, index);
    try l.reference(index);
}

fn isDropped(l: *const Linker, symbol: Symbol) bool {
    return symbol.kind == .defined and symbol.section != none and
        l.sections.items[symbol.section].state == .dropped;
}

fn define(l: *Linker, index: u32, definition: Symbol) Error!void {
    const symbol = &l.symbols.items[index];
    switch (symbol.kind) {
        .undefined, .lazy, .common => {},
        .defined => if (!l.isDropped(symbol.*)) return l.failDuplicate(symbol.*, definition),
        .absolute => {
            if (definition.kind == .absolute and definition.value == symbol.value) return;
            return l.failDuplicate(symbol.*, definition);
        },
    }
    symbol.kind = definition.kind;
    symbol.is_function = definition.is_function;
    symbol.object = definition.object;
    symbol.section = definition.section;
    symbol.value = definition.value;
    symbol.fallback = none;
}

fn failDuplicate(l: *Linker, old: Symbol, new: Symbol) Error!void {
    if (l.options.force_multiple) return l.warn("symbol {s} is defined more than once, and the first definition is used", .{old.name});
    if (old.object == none or new.object == none)
        return l.fail("symbol {s} is defined more than once", .{old.name});
    try l.fail("symbol {s} is defined more than once: in {f} and in {f}", .{
        old.name, l.objects.items[old.object], l.objects.items[new.object],
    });
}

fn drop(l: *Linker, index: u32) void {
    l.sections.items[index].state = .dropped;
    var child = l.sections.items[index].first_child;
    while (child != none) : (child = l.sections.items[child].next_child) l.drop(child);
}

/// Decides between COMDAT sections with the same first symbol. Drops the one that loses.
fn addLeader(
    l: *Linker,
    name: Object,
    object_index: u32,
    section_index: u32,
    raw: RawSymbol,
) Error!u32 {
    const index = try l.global(raw.name);
    const definition: Symbol = .{
        .name = raw.name,
        .kind = .defined,
        .is_function = raw.type >> 4 == 2,
        .object = object_index,
        .section = section_index,
        .value = raw.value,
    };
    const old_symbol = l.symbols.items[index];
    if (old_symbol.kind != .defined or old_symbol.section == none or l.isDropped(old_symbol)) {
        try l.define(index, definition);
        return index;
    }
    const old = l.sections.items[old_symbol.section];
    const new = l.sections.items[section_index];
    if (old.comdat == .no) {
        try l.failDuplicate(old_symbol, definition);
        l.drop(section_index);
        return index;
    }
    const selection: @TypeOf(new.selection) = if (old.selection == new.selection)
        new.selection
    else if (old.selection == select.largest or new.selection == select.largest)
        select.largest
    else if (old.selection == select.any or new.selection == select.any)
        select.any
    else {
        try l.fail("{f}: symbol {s} has another COMDAT selection than in {f}", .{
            name, raw.name, l.objects.items[old_symbol.object],
        });
        return index;
    };
    const keep_new = switch (selection) {
        select.any => false,
        select.no_duplicates => {
            try l.failDuplicate(old_symbol, definition);
            l.drop(section_index);
            return index;
        },
        select.same_size => if (old.size == new.size) false else {
            try l.fail("{f}: symbol {s} has another size than in {f}", .{
                name, raw.name, l.objects.items[old_symbol.object],
            });
            return index;
        },
        select.exact_match => if (old.size == new.size and std.mem.eql(u8, old.data, new.data)) false else {
            try l.fail("{f}: symbol {s} has other contents than in {f}", .{
                name, raw.name, l.objects.items[old_symbol.object],
            });
            return index;
        },
        select.largest => new.size > old.size,
        select.newest => l.objects.items[object_index].timestamp > l.objects.items[old_symbol.object].timestamp,
        else => {
            try l.fail("{f}: section {s} has the COMDAT selection {d}, which is not supported", .{
                name, new.name, selection,
            });
            return index;
        },
    };
    if (keep_new) {
        l.drop(old_symbol.section);
        try l.define(index, definition);
    } else {
        l.drop(section_index);
    }
    return index;
}

// Options inside of objects.

fn addDirectives(l: *Linker, name: Object, text: []const u8) Error!void {
    const arena = l.arena;
    var tokens: directives.Tokenizer = .init(text);
    while (try tokens.next(arena)) |token| {
        const directive = directives.parse(token) orelse {
            try l.warn("{f}: the linker option {s} in it is not known and has no effect", .{ name, token });
            continue;
        };
        l.addDirective(name, directive) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try l.fail("{f}: wrong linker option {s}", .{ name, token }),
        };
    }
}

fn addDirective(l: *Linker, name: Object, directive: directives.Directive) !void {
    const arena = l.arena;
    const value = directive.value;
    switch (directive.kind) {
        .ignored => {},
        .aligncomm => {
            const symbol, const log2 = std.mem.cutScalarLast(u8, value, ',') orelse return error.InvalidOption;
            const exponent = std.fmt.parseUnsigned(u5, log2, 10) catch return error.InvalidOption;
            if (exponent > 13) return error.InvalidOption;
            const gop = try l.common_alignment.getOrPut(arena, symbol);
            const alignment = @as(u32, 1) << exponent;
            gop.value_ptr.* = if (gop.found_existing) @max(gop.value_ptr.*, alignment) else alignment;
        },
        .alternatename => {
            const from, const to = std.mem.cutScalar(u8, value, '=') orelse return error.InvalidOption;
            const gop = try l.alternate_names.getOrPut(arena, from);
            if (gop.found_existing and !std.mem.eql(u8, gop.value_ptr.*, to)) return l.fail(
                "{f}: {s} has the alternate names {s} and {s}",
                .{ name, from, gop.value_ptr.*, to },
            );
            gop.value_ptr.* = to;
        },
        .base => {
            const base, _ = try directives.parseSizes(value);
            if (l.options.image_base == null) l.options.image_base = base;
        },
        .defaultlib => try l.default_libs.put(arena, try libraryName(arena, value), {}),
        .nodefaultlib => {
            if (value.len == 0) {
                l.options.no_default_libs = true;
            } else {
                try l.no_default_libs.put(arena, try libraryName(arena, value), {});
            }
        },
        .delayload => try l.delay_dlls.put(arena, try lowerDll(arena, value), {}),
        .entry => {
            if (value.len == 0) return error.InvalidOption;
            if (l.options.entry == .default) l.options.entry = .{ .named = value };
        },
        .exclude_symbols => {
            var it = std.mem.tokenizeScalar(u8, value, ',');
            while (it.next()) |symbol| try l.excluded_symbols.put(arena, symbol, {});
        },
        .@"export" => {
            var e: Export = try .parse(value);
            // The compiler gives the decorated name. C's underscore is not in the table of exports;
            // LINK.EXE keeps it for functions that take their arguments off the stack.
            if (l.options.machine == .x86 and std.mem.startsWith(u8, e.name, "_") and e.name.len > 1 and
                (l.options.is_mingw or std.mem.findScalar(u8, e.name, '@') == null)) e.name = e.name[1..];
            try l.exports.append(arena, e);
        },
        .failifmismatch => {
            const key, const setting = std.mem.cutScalar(u8, value, '=') orelse return error.InvalidOption;
            const gop = try l.mismatch_values.getOrPut(arena, key);
            if (gop.found_existing and !std.mem.eql(u8, gop.value_ptr.*, setting)) return l.fail(
                "{f}: {s} is {s} here and {s} in other objects",
                .{ name, key, setting, gop.value_ptr.* },
            );
            gop.value_ptr.* = setting;
        },
        .heap => {
            const reserve, const commit = try directives.parseSizes(value);
            l.options.heap_reserve = reserve;
            if (commit) |size| l.options.heap_commit = size;
        },
        .stack => {
            const reserve, const commit = try directives.parseSizes(value);
            l.options.stack_reserve = reserve;
            if (commit) |size| l.options.stack_commit = size;
        },
        .include => {
            if (value.len == 0) return error.InvalidOption;
            try l.addRoot(try l.global(value));
        },
        .manifestuac => if (value.len > 0) {
            if (std.ascii.eqlIgnoreCase(value, "no")) {
                l.options.manifest.execution_level = null;
            } else l.options.manifest.execution_level = value;
        },
        .manifestdependency => try l.manifest_dependencies.put(arena, value, {}),
        .merge => {
            const from, const to = std.mem.cutScalar(u8, value, '=') orelse return error.InvalidOption;
            for ([_][]const u8{ ".rsrc", ".reloc", ".tls" }) |fixed| {
                if (std.mem.eql(u8, from, fixed) or std.mem.eql(u8, to, fixed)) return error.InvalidOption;
            }
            try l.merges.put(arena, from, to);
        },
        .section => {
            const section, const letters = std.mem.cutScalar(u8, value, ',') orelse return error.InvalidOption;
            const flags = try directives.parseSectionFlags(letters);
            try l.section_flags.put(arena, section, flags);
        },
        .subsystem => {
            const subsystem: directives.Subsystem = try .parse(value);
            if (l.options.subsystem == null) l.options.subsystem = subsystem.value;
            if (subsystem.major) |major| l.options.subsystem_major = major;
            if (subsystem.minor) |minor| l.options.subsystem_minor = minor;
        },
    }
}

/// Libraries are the same if their names differ only in case or in a missing `.lib`.
fn libraryName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const has_extension = std.fs.path.extension(name).len > 0;
    const full = try arena.print("{s}{s}", .{ name, if (has_extension) "" else ".lib" });
    for (full) |*byte| byte.* = std.ascii.toLower(byte.*);
    return full;
}

fn lowerDll(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const full = try arena.print("{s}{s}", .{ name, if (hasDllExtension(name)) "" else ".dll" });
    for (full) |*byte| byte.* = std.ascii.toLower(byte.*);
    return full;
}

fn hasDllExtension(name: []const u8) bool {
    const extension = std.fs.path.extension(name);
    for ([_][]const u8{ ".dll", ".exe", ".drv", ".ocx", ".cpl", ".sys" }) |known| {
        if (std.ascii.eqlIgnoreCase(extension, known)) return true;
    }
    return false;
}

// Archives.

const Member = struct {
    name: []const u8,
    /// A table of the archive, not a file.
    special: bool,
    /// Empty for the files of a thin archive: see `contents`.
    bytes: []const u8,
    next: usize,
};

fn readMember(archive: Archive, offset: usize) ?Member {
    const bytes = archive.bytes;
    if (offset + 60 > bytes.len) return null;
    const header = bytes[offset..][0..60];
    if (header[58] != '`' or header[59] != '\n') return null;
    const size = std.fmt.parseUnsigned(usize, std.mem.trimEnd(u8, header[48..58], " "), 10) catch return null;
    const start = offset + 60;
    // Only the tables have contents in a thin archive.
    const absent = archive.thin and (header[0] != '/' or std.ascii.isDigit(header[1]));
    if (!absent and size > bytes.len - start) return null;
    var data: []const u8 = if (absent) "" else bytes[start..][0..size];
    var name = std.mem.trimEnd(u8, header[0..16], " ");
    var special = false;
    if (std.mem.cutPrefix(u8, name, "#1/")) |digits| {
        // BSD: the name comes before the contents.
        const len = std.fmt.parseUnsigned(usize, digits, 10) catch return null;
        if (len > data.len) return null;
        name = std.mem.trimEnd(u8, data[0..len], "\x00");
        data = data[len..];
    } else if (name.len > 1 and name[0] == '/' and std.ascii.isDigit(name[1])) {
        const at = std.fmt.parseUnsigned(usize, name[1..], 10) catch return null;
        if (at >= archive.long_names.len) return null;
        const end = std.mem.findAnyPos(u8, archive.long_names, at, "\x00\n") orelse archive.long_names.len;
        name = std.mem.trimEnd(u8, archive.long_names[at..end], "/");
    } else if (std.mem.startsWith(u8, name, "/")) {
        special = true;
    } else {
        name = std.mem.trimEnd(u8, name, "/");
    }
    if (std.mem.startsWith(u8, name, "__.SYMDEF")) special = true;
    return .{
        .name = name,
        .special = special,
        .bytes = data,
        .next = if (absent) start else start + size + (size & 1),
    };
}

/// The file of a member, which is somewhere else if the archive is thin.
fn contents(l: *Linker, archive: Archive, member: Member) Error![]const u8 {
    if (!archive.thin) return member.bytes;
    if (l.options.member_reader) |reader| {
        if (try reader.read(reader.context, archive.path, member.name)) |bytes| return bytes;
    }
    return l.failNow("{s}: unable to read its member '{s}'", .{ archive.path, member.name });
}

fn addArchive(l: *Linker, input: Input) Error!void {
    const arena = l.arena;
    const archive_index: u32 = @intCast(l.archives.items.len);
    var archive: Archive = .{
        .path = input.path,
        .bytes = input.bytes,
        .thin = std.mem.startsWith(u8, input.bytes, "!<thin>\n"),
    };

    var index: ?[]const u8 = null;
    var first_member: usize = 8;
    while (first_member < input.bytes.len) {
        const member = readMember(archive, first_member) orelse
            return l.fail("{s}: damaged archive", .{input.path});
        if (!member.special) break;
        if (std.mem.eql(u8, member.name, "/")) {
            // LINK.EXE writes two of these. The first one has the same symbols as the second, and
            // it is the one that other tools write as well.
            if (index == null) index = member.bytes;
        } else if (std.mem.eql(u8, member.name, "//")) {
            archive.long_names = member.bytes;
        } else if (std.mem.eql(u8, member.name, "/SYM64/")) {
            return l.fail("{s}: archives over 4 GB are not supported", .{input.path});
        }
        first_member = member.next;
    }
    try l.archives.append(arena, archive);

    if (input.whole_archive) {
        var offset = first_member;
        while (offset < input.bytes.len) {
            const member = readMember(archive, offset) orelse
                return l.fail("{s}: damaged archive", .{input.path});
            // Nobody makes thin import libraries.
            if (!member.special and (archive.thin or !isImportTableMember(member.bytes)))
                try l.loadMember(archive_index, offset);
            offset = member.next;
        }
        return;
    }

    if (index) |bytes| {
        if (bytes.len < 4) return l.fail("{s}: damaged symbol table", .{input.path});
        const count: usize = std.mem.readInt(u32, bytes[0..4], .big);
        if (count > (bytes.len - 4) / 4) return l.fail("{s}: damaged symbol table", .{input.path});
        var name_offset = 4 + (4 * count);
        for (0..count) |i| {
            const name = cString(bytes, name_offset) orelse
                return l.fail("{s}: damaged symbol table", .{input.path});
            name_offset += name.len + 1;
            const offset = std.mem.readInt(u32, bytes[4 + (4 * i) ..][0..4], .big);
            try l.addLazy(archive_index, offset, name);
        }
        return;
    }

    // Without a symbol table, look into the members.
    var offset = first_member;
    while (offset < input.bytes.len) {
        const member = readMember(archive, offset) orelse
            return l.fail("{s}: damaged archive", .{input.path});
        if (!member.special) try l.indexMember(archive_index, @intCast(offset), try l.contents(archive, member));
        offset = member.next;
    }
}

fn indexMember(l: *Linker, archive_index: u32, offset: u32, bytes: []const u8) Error!void {
    if (bytes.len < 20) return;
    if (read16(bytes, 0) == 0 and read16(bytes, 2) == 0xffff) {
        if (read16(bytes, 4) == 0) {
            const name = cString(bytes, 20) orelse return;
            try l.addLazy(archive_index, offset, name);
            try l.addLazy(archive_index, offset, try l.arena.print(imp_prefix ++ "{s}", .{name}));
            return;
        }
        if (bytes.len < 56 or !std.mem.eql(u8, bytes[12..28], &bigobj_class_id)) return;
    }
    const big = read16(bytes, 0) == 0 and read16(bytes, 2) == 0xffff;
    const header: ObjectHeader = .{
        .machine = 0,
        .section_count = 0,
        .symbol_offset = read32(bytes, if (big) 48 else 8),
        .symbol_count = read32(bytes, if (big) 52 else 12),
        .section_offset = 0,
        .big = big,
    };
    const size: usize = if (big) 20 else 18;
    const end = header.symbol_offset + (size * header.symbol_count);
    if (end > bytes.len) return;
    const r: ObjectReader = .{ .bytes = bytes, .header = header, .strings = bytes[end..] };
    var i: u32 = 0;
    while (i < header.symbol_count) {
        const raw = r.symbol(i) orelse return;
        i += 1 + raw.aux;
        const defines = switch (raw.class) {
            RawSymbol.external => raw.section != 0 or raw.value > 0,
            RawSymbol.weak_external => true,
            else => false,
        };
        if (defines) try l.addLazy(archive_index, offset, raw.name);
    }
}

fn addLazy(l: *Linker, archive_index: u32, offset: u32, name: []const u8) Error!void {
    const index = try l.global(name);
    const symbol = &l.symbols.items[index];
    if (symbol.kind == .lazy and try l.isFromNamedLibrary(name, archive_index, offset)) {
        // The program says which library it means, so that one goes before others with the name.
        symbol.archive = archive_index;
        symbol.archive_offset = offset;
        return;
    }
    if (symbol.kind != .undefined or symbol.fallback != none) return;
    symbol.kind = .lazy;
    symbol.archive = archive_index;
    symbol.archive_offset = offset;
    if (symbol.referenced) try l.pending.append(l.arena, index);
}

/// Whether the member imports `name` from the library in its `ImportHint`.
fn isFromNamedLibrary(l: *Linker, name: []const u8, archive_index: u32, offset: u32) Error!bool {
    if (l.import_hints.count() == 0) return false;
    const hint = l.import_hints.get(std.mem.cutPrefix(u8, name, imp_prefix) orelse name) orelse return false;
    const archive = l.archives.items[archive_index];
    const member = readMember(archive, offset) orelse return false;
    const bytes = try l.contents(archive, member);
    if (bytes.len < 20 or read16(bytes, 0) != 0 or read16(bytes, 2) != 0xffff or read16(bytes, 4) != 0) return false;
    const symbol = cString(bytes, 20) orelse return false;
    const dll = cString(bytes, 21 + symbol.len) orelse return false;
    return std.ascii.eqlIgnoreCase(
        if (hasDllExtension(dll)) std.fs.path.stem(dll) else dll,
        if (hasDllExtension(hint.library)) std.fs.path.stem(hint.library) else hint.library,
    );
}

/// Import libraries of LINK.EXE have objects with the parts of the import table that belong to no
/// single function. `buildImports` makes these parts.
fn isImportTableMember(bytes: []const u8) bool {
    if (bytes.len < 20 or read16(bytes, 0) == 0) return false;
    const header: ObjectHeader = .{
        .machine = 0,
        .section_count = 0,
        .symbol_offset = read32(bytes, 8),
        .symbol_count = read32(bytes, 12),
        .section_offset = 0,
        .big = false,
    };
    const end = header.symbol_offset + (@as(usize, 18) * header.symbol_count);
    if (end > bytes.len) return false;
    const r: ObjectReader = .{ .bytes = bytes, .header = header, .strings = bytes[end..] };
    var i: u32 = 0;
    while (i < header.symbol_count) {
        const raw = r.symbol(i) orelse return false;
        i += 1 + raw.aux;
        if (raw.section > 0 and raw.class == RawSymbol.external and isImportTableSymbol(raw.name)) return true;
    }
    return false;
}

fn isImportTableSymbol(name: []const u8) bool {
    return std.mem.startsWith(u8, name, "__IMPORT_DESCRIPTOR_") or
        std.mem.eql(u8, name, "__NULL_IMPORT_DESCRIPTOR") or
        std.mem.endsWith(u8, name, "_NULL_THUNK_DATA");
}

fn loadMember(l: *Linker, archive_index: u32, offset: usize) Error!void {
    const key = (@as(u64, archive_index) << 32) | offset;
    const gop = try l.loaded_members.getOrPut(l.arena, key);
    if (gop.found_existing) return;
    const archive = l.archives.items[archive_index];
    const member = readMember(archive, offset) orelse
        return l.fail("{s}: damaged archive", .{archive.path});
    try l.addMember(archive.path, member.name, try l.contents(archive, member));
}

// Imports.

fn addShortImport(l: *Linker, name: Object, bytes: []const u8) Error!void {
    // The symbol stays undefined in the new object: whoever links that gives the library again.
    if (l.options.makes_object) return;
    if (read16(bytes, 6) != @backingInt(l.options.machine))
        return l.fail("{f}: made for another processor (machine type 0x{x})", .{ name, read16(bytes, 6) });
    const symbol = cString(bytes, 20) orelse return l.fail("{f}: damaged import", .{name});
    const dll = cString(bytes, 21 + symbol.len) orelse return l.fail("{f}: damaged import", .{name});
    const bits = read16(bytes, 18);
    const import_type = bits & 3;
    const import_name: ?[]const u8 = switch ((bits >> 2) & 7) {
        0 => null,
        1 => symbol,
        2 => withoutPrefix(symbol),
        3 => std.mem.sliceTo(withoutPrefix(symbol), '@'),
        4 => cString(bytes, 22 + symbol.len + dll.len) orelse
            return l.fail("{f}: damaged import", .{name}),
        else => |kind| return l.fail("{f}: unknown kind of import name {d}", .{ name, kind }),
    };
    if (import_type == 3) return l.fail("{f}: unknown kind of import", .{name});
    try l.addImport(.{
        .symbol = symbol,
        .dll = dll,
        .name = import_name,
        .hint = read16(bytes, 16),
        .kind = switch (import_type) {
            0 => .code,
            1 => .data,
            else => .constant,
        },
    });
}

/// `NAME_NOPREFIX`: without one leading `?`, `@` or `_`.
fn withoutPrefix(name: []const u8) []const u8 {
    if (name.len == 0) return name;
    return switch (name[0]) {
        '?', '@', '_' => name[1..],
        else => name,
    };
}

const ImportSpec = struct {
    symbol: []const u8,
    dll: []const u8,
    /// Null: by number.
    name: ?[]const u8,
    hint: u16,
    kind: enum { code, data, constant },
};

/// Import objects of GNU tools bring their own pieces of the table. They come after ours.
const gnu_import_group = std.math.maxInt(u64);
/// The end of the slots of one library.
const last_slot = std.math.maxInt(u32);

fn addImport(l: *Linker, spec: ImportSpec) Error!void {
    const arena = l.arena;
    const pointer = l.options.machine.pointerSize();
    const imp_index = try l.global(try arena.print(imp_prefix ++ "{s}", .{spec.symbol}));
    switch (l.symbols.items[imp_index].kind) {
        .undefined, .lazy => {},
        .defined, .absolute, .common => return,
    }
    const key = try arena.dupe(u8, spec.dll);
    for (key) |*byte| byte.* = std.ascii.toLower(byte.*);
    const dll = try l.dlls.getOrPut(arena, key);
    if (!dll.found_existing) dll.value_ptr.* = .{
        .name = spec.dll,
        .delayed = l.delay_dlls.contains(key),
    };
    const dll_index: u32 = @intCast(dll.index);
    if (dll.value_ptr.delayed and !dll.found_existing) try l.addRoot(try l.global(l.delayHelper()));

    const slot = try l.makeSection(.{
        .name = if (dll.value_ptr.delayed) ".didat$5" else ".idata$5",
        .data = try l.zeros(pointer),
        .alignment = pointer,
        .flags = scn.initialized | scn.read | scn.write,
        .group = slotGroup(dll_index, @intCast(l.imports.items.len)),
    });
    try l.imports.append(arena, .{
        .dll = dll_index,
        .name = spec.name,
        .hint = spec.hint,
        .slot = slot,
    });
    const definition: Symbol = .{ .name = "", .kind = .defined, .section = slot };
    try l.define(imp_index, definition);

    const index = try l.global(spec.symbol);
    switch (l.symbols.items[index].kind) {
        .undefined, .lazy => {},
        .defined, .absolute, .common => return,
    }
    switch (spec.kind) {
        .data => {},
        .constant => try l.define(index, definition),
        .code => try l.define(index, .{
            .name = "",
            .kind = .defined,
            .is_function = true,
            .section = try l.makeJump(imp_index),
        }),
    }
}

fn slotGroup(dll: u32, index: u32) u64 {
    return (@as(u64, dll) << 32) | index;
}

/// A function that continues at the address in the slot `target`.
fn makeJump(l: *Linker, slot_symbol: u32) Error!u32 {
    // The code, with room for the address of the slot.
    const is_arm = l.options.machine == .aarch64;
    // adrp x16, slot; ldr x16, [x16, slot]; br x16
    const arm_code = [_]u8{ 0x10, 0, 0, 0x90, 0x10, 0x02, 0x40, 0xf9, 0x00, 0x02, 0x1f, 0xd6 };
    // jmp [slot]
    const x86_code = [_]u8{ 0xff, 0x25, 0, 0, 0, 0 };
    const arm_relocs = [_]Reloc{
        .{ .offset = 0, .symbol = slot_symbol, .type = 4 },
        .{ .offset = 4, .symbol = slot_symbol, .type = 7 },
    };
    const x86_relocs = [_]Reloc{
        .{ .offset = 2, .symbol = slot_symbol, .type = if (l.options.machine == .x86) 6 else 4 },
    };
    return l.makeSection(.{
        .name = ".text$~import",
        .data = if (is_arm) &arm_code else &x86_code,
        .alignment = if (is_arm) 4 else 2,
        .flags = scn.code | scn.execute | scn.read,
        .relocs = if (is_arm) &arm_relocs else &x86_relocs,
    });
}

const NewSection = struct {
    name: []const u8,
    data: []const u8 = "",
    /// Null: the length of `data`.
    size: ?u32 = null,
    alignment: u32 = 1,
    flags: u32 = scn.initialized | scn.read,
    relocs: []const Reloc = &.{},
    live: bool = false,
    group: u64 = 0,
};

fn makeSection(l: *Linker, new: NewSection) Error!u32 {
    const index: u32 = @intCast(l.sections.items.len);
    try l.sections.append(l.arena, .{
        .object = none,
        .name = new.name,
        .data = try l.arena.dupe(u8, new.data),
        .size = new.size orelse @intCast(new.data.len),
        .alignment = new.alignment,
        .flags = new.flags,
        .relocs = try l.encodeRelocs(new.relocs),
        .root = false,
        .live = new.live,
        .group = new.group,
    });
    return index;
}

fn encodeRelocs(l: *Linker, relocs: []const Reloc) Error![]const u8 {
    const bytes = try l.arena.alloc(u8, 10 * relocs.len);
    for (relocs, 0..) |reloc, i| {
        write32(bytes, 10 * i, reloc.offset);
        write32(bytes, (10 * i) + 4, reloc.symbol);
        write16(bytes, (10 * i) + 8, reloc.type);
    }
    return bytes;
}

fn sectionSymbol(l: *Linker, section: u32) Error!u32 {
    return l.addSymbol(.{ .name = "", .kind = .defined, .section = section });
}

fn zeros(l: *Linker, len: u64) Error![]u8 {
    const bytes = try l.arena.alloc(u8, @intCast(len));
    @memset(bytes, 0);
    return bytes;
}

// Symbols.

/// The name that C gives to `name`.
fn mangled(l: *Linker, name: []const u8) Error![]const u8 {
    if (l.options.machine != .x86) return name;
    return l.arena.print("_{s}", .{name});
}

pub fn find(l: *const Linker, name: []const u8) ?u32 {
    return l.globals.get(name);
}

/// The symbol of a function or variable that is called `name` in C. 32-bit x86 has the size of the
/// arguments in the names of some functions, and C++ has the types of everything. Nobody writes that
/// in a definition file.
fn decorated(l: *Linker, name: []const u8) Error![]const u8 {
    if (l.hasDefinition(name)) return name;
    if (try l.cppFunction(name)) |full| return full;
    if (l.options.machine != .x86 or l.find(name) != null) return name;
    const full = try l.mangled(name);
    if (l.hasDefinition(full)) return full;
    for (l.symbols.items) |symbol| {
        if (!symbol.is_global or symbol.kind == .undefined) continue;
        if (std.mem.findScalar(u8, symbol.name, '@') == null) continue;
        if (std.mem.eql(u8, decorate.undecorate(symbol.name), name)) return symbol.name;
    }
    return full;
}

/// The global function `name` of C++ by the rules of Microsoft, if there is one of that name.
fn cppFunction(l: *Linker, name: []const u8) Error!?[]const u8 {
    if (name.len == 0 or name[0] == '?' or l.hasDefinition(try l.mangled(name))) return null;
    const start = try l.arena.print("?{s}@@Y", .{name});
    var found: ?[]const u8 = null;
    for (l.symbols.items) |symbol| {
        if (!symbol.is_global or symbol.kind == .undefined) continue;
        if (!std.mem.startsWith(u8, symbol.name, start)) continue;
        if (found) |other| {
            try l.fail("{s} can be {s} or {s}: give the full name", .{ name, other, symbol.name });
            return found;
        }
        found = symbol.name;
    }
    return found;
}

/// Defined, or in an archive.
fn isAvailable(l: *Linker, name: []const u8) Error!bool {
    return l.hasDefinition(try l.mangled(name));
}

fn hasDefinition(l: *const Linker, name: []const u8) bool {
    const index = l.find(name) orelse return false;
    const symbol = l.symbols.items[index];
    return symbol.kind != .undefined or symbol.fallback != none;
}

/// Loads what is needed until nothing new is.
fn resolve(l: *Linker) Error!void {
    while (true) {
        try l.load();
        var progress = false;
        while (l.exports_done < l.exports.items.len) : (l.exports_done += 1) {
            const e = &l.exports.items[l.exports_done];
            if (e.forward != null) continue;
            const symbol = try l.decorated(e.symbol);
            e.symbol = symbol;
            try l.reference(try l.global(e.symbol));
            progress = true;
        }
        if (try l.tryFallbacks()) progress = true;
        if (!progress) return;
    }
}

pub fn load(l: *Linker) Error!void {
    while (true) {
        if (l.default_libs_done < l.default_libs.count()) {
            const name = l.default_libs.keys()[l.default_libs_done];
            l.default_libs_done += 1;
            if (l.options.no_default_libs or l.no_default_libs.contains(name)) continue;
            const finder = l.options.library_finder orelse continue;
            if (try finder.find(finder.context, name)) |input| {
                try l.addInput(input);
            } else {
                try l.fail("library {s}, which an object asks for, was not found", .{name});
            }
            continue;
        }
        if (l.pending_done == l.pending.items.len) return;
        const index = l.pending.items[l.pending_done];
        l.pending_done += 1;
        const symbol = l.symbols.items[index];
        if (symbol.kind != .lazy) continue;
        try l.loadMember(symbol.archive, symbol.archive_offset);
        // A symbol table can name what its member does not have.
        if (l.symbols.items[index].kind == .lazy) l.symbols.items[index].kind = .undefined;
    }
}

/// Other ways to define what is still undefined. True if one of them can go on.
fn tryFallbacks(l: *Linker) Error!bool {
    var progress = false;
    var index: u32 = 0;
    while (index < l.symbols.items.len) : (index += 1) {
        const symbol = l.symbols.items[index];
        if (symbol.kind != .undefined or !symbol.is_global or !symbol.referenced) continue;
        if (symbol.fallback != none) continue;
        if (l.alternate_names.get(symbol.name)) |name| {
            if (l.find(name)) |other| {
                const kind = l.symbols.items[other].kind;
                if (other != index and (kind != .undefined or l.symbols.items[other].fallback != none)) {
                    l.symbols.items[index].fallback = other;
                    try l.reference(other);
                    progress = true;
                    continue;
                }
            }
        }
        const plain = std.mem.cutPrefix(u8, symbol.name, imp_prefix);
        if (plain) |name| {
            // Declared as an import, and in a static library after all.
            if (l.find(name)) |other| {
                if (l.symbols.items[other].kind == .lazy) {
                    try l.reference(other);
                    progress = true;
                    continue;
                }
                if (l.symbols.items[other].kind != .undefined) continue;
            }
        } else if (l.options.is_mingw and l.options.auto_import) {
            // Data of a dynamic library that was not declared as an import.
            if (l.find(try l.arena.print(imp_prefix ++ "{s}", .{symbol.name}))) |other| {
                if (l.symbols.items[other].kind == .lazy) {
                    try l.reference(other);
                    progress = true;
                    continue;
                }
                // The C library has such pointers for its own data, as weak symbols.
                if (l.symbols.items[l.followed(other)].kind != .undefined) continue;
            }
        }
        if (l.options.machine == .x86 and l.options.is_mingw and l.options.stdcall_fixup and plain == null) {
            // Definition files of GNU often lack the size of the arguments.
            if (try l.otherDecoration(index)) |other| {
                try l.warn("{s} is used for {s}", .{ l.symbols.items[other].name, symbol.name });
                l.symbols.items[index].fallback = other;
                try l.reference(other);
                progress = true;
                continue;
            }
        }
        const wanted = plain orelse symbol.name;
        const by_name = l.import_hints.get(wanted) orelse if (l.options.machine == .x86)
            // A library exports `f` for `_f@4`.
            l.import_hints.get(try l.mangled(decorate.undecorate(wanted)))
        else
            null;
        if (by_name) |hint| {
            const has_extension = hasDllExtension(hint.library);
            try l.addImport(.{
                .symbol = wanted,
                .dll = try l.arena.print("{s}{s}", .{ hint.library, if (has_extension) "" else ".dll" }),
                .name = hint.name orelse hint.symbol,
                .hint = 0,
                .kind = if (hint.is_code) .code else .data,
            });
            if (l.symbols.items[index].kind != .undefined) progress = true;
        }
    }
    return progress;
}

/// `_f@4` for an undefined `_f`, or the other way round.
fn otherDecoration(l: *Linker, index: u32) Error!?u32 {
    const name = l.symbols.items[index].name;
    if (name.len < 2 or name[0] != '_') return null;
    const plain = decorate.undecorate(name);
    const without = try l.mangled(plain);
    if (without.len != name.len) {
        if (!l.hasDefinition(without)) return null;
        return l.find(without);
    }
    const start = try l.arena.print("_{s}@", .{plain});
    for (l.symbols.items, 0..) |symbol, i| {
        if (!symbol.is_global or symbol.kind == .undefined) continue;
        if (!std.mem.startsWith(u8, symbol.name, start)) continue;
        if (std.mem.eql(u8, decorate.undecorate(symbol.name), plain)) return @intCast(i);
    }
    return null;
}

/// Follows weak and alternate names to the symbol that is used.
pub fn followed(l: *const Linker, index: u32) u32 {
    var at = index;
    var steps: usize = 0;
    while (steps < 64) : (steps += 1) {
        const symbol = &l.symbols.items[at];
        if (symbol.kind != .undefined or symbol.fallback == none) return at;
        at = symbol.fallback;
    }
    return index;
}

const EntryPoint = struct {
    /// What the program defines.
    main: []const u8,
    /// What the C runtime starts with.
    startup: []const u8,
    windows: bool,
};

const entry_points = [_]EntryPoint{
    .{ .main = "main", .startup = "mainCRTStartup", .windows = false },
    .{ .main = "wmain", .startup = "wmainCRTStartup", .windows = false },
    .{ .main = "wWinMain", .startup = "wWinMainCRTStartup", .windows = true },
    .{ .main = "WinMain", .startup = "WinMainCRTStartup", .windows = true },
};

fn chooseEntry(l: *Linker) Error!void {
    const o = &l.options;
    const is_efi = if (o.subsystem) |subsystem| subsystem >= 10 and subsystem <= 13 else false;
    const wanted_windows: ?bool = if (o.subsystem) |subsystem| switch (subsystem) {
        Subsystem.windows_gui => true,
        Subsystem.windows_cui => false,
        else => null,
    } else null;

    var name: ?[]const u8 = null;
    var windows = o.is_dll;
    if (o.is_dll) {
        for ([_][]const u8{ "_DllMainCRTStartup", "DllMainCRTStartup" }) |startup| {
            const full = if (o.machine == .x86) try l.arena.print("_{s}@12", .{startup}) else startup;
            const index = l.find(full) orelse continue;
            if (l.symbols.items[index].kind == .undefined) continue;
            name = full;
            break;
        }
    } else if (is_efi) {
        name = try l.mangled("EfiMain");
    } else if (o.subsystem == Subsystem.native) {
        // Drivers, and programs that run before Windows does.
        const startup = if (o.machine == .x86) "_NtProcessStartup@4" else "NtProcessStartup";
        if (l.hasDefinition(startup)) name = startup;
    } else if (o.subsystem == Subsystem.posix) {
        name = try l.mangled("__PosixProcessStartup");
    }
    if (name == null and !o.is_dll and !is_efi) {
        // First by what the subsystem calls for, then by what there is.
        if (!o.no_default_libs) for ([_]bool{ true, false }) |strict| {
            for (entry_points) |point| {
                if (strict and wanted_windows != null and point.windows != wanted_windows.?) continue;
                if (!try l.isAvailable(point.main)) {
                    // WinMain takes its 4 arguments off the stack.
                    if (o.machine != .x86 or !point.windows) continue;
                    if (!l.hasDefinition(try l.arena.print("_{s}@16", .{point.main}))) continue;
                }
                name = try l.mangled(point.startup);
                windows = point.windows;
                break;
            }
            if (name != null) break;
        };
        if (name == null) for ([_]bool{ true, false }) |strict| {
            for (entry_points) |point| {
                if (strict and wanted_windows != null and point.windows != wanted_windows.?) continue;
                if (!try l.isAvailable(point.startup)) continue;
                // Programs without a C runtime have this whether they have windows or not.
                name = try l.mangled(point.startup);
                break;
            }
            if (name != null) break;
        };
    }
    if (o.subsystem == null) o.subsystem = if (windows) Subsystem.windows_gui else Subsystem.windows_cui;

    switch (o.entry) {
        .disabled => {
            if (!o.is_dll) try l.fail("a program needs an entry point", .{});
        },
        .named => |given| {
            l.entry_symbol = try l.global(try l.decorated(given));
            try l.addRoot(l.entry_symbol);
        },
        .default => if (name) |chosen| {
            l.entry_symbol = try l.global(chosen);
            try l.addRoot(l.entry_symbol);
        } else if (!o.is_dll) {
            try l.fail("no entry point: none of main, wmain, WinMain and wWinMain is defined", .{});
        },
    }
}

/// Links all inputs. Returns the bytes of the file.
pub fn link(l: *Linker) Error![]u8 {
    try l.check();
    const o = &l.options;
    try l.checkOptions();
    if (o.image_base == null and o.is_dll)
        o.image_base = if (o.machine.is64()) 0x1_8000_0000 else 0x1000_0000;
    const image_base_name = try l.mangled("__ImageBase");
    try l.define(try l.global(image_base_name), .{ .name = image_base_name, .kind = .defined });
    for (o.include) |name| try l.addRoot(try l.global(name));
    try l.exports.insertSlice(l.arena, 0, o.exports);
    for (o.definitions) |pair| try l.defineByOption(pair[0], pair[1]);

    try l.load();
    try l.chooseEntry();
    try l.resolve();
    // The directory entries for these are filled from what the C runtime has.
    const load_config_name = try l.mangled("_load_config_used");
    if (l.find(load_config_name)) |index| try l.reference(index);
    const tls_name = try l.mangled("_tls_used");
    if (l.hasTls()) {
        if (l.find(tls_name)) |index| try l.reference(index);
        if (l.find(try l.mangled("_tls_index"))) |index| try l.reference(index);
    }
    try l.resolve();
    if (o.safe_handlers == .required and o.machine == .x86) for (l.objects.items) |object| {
        if (!object.has_safe_handlers) try l.fail("{f}: does not list its exception handlers", .{object});
    };
    try l.check();
    if (o.image_base == null) o.image_base = if (o.machine.is64()) 0x1_4000_0000 else 0x40_0000;
    if (o.image_base.? & 0xffff != 0)
        return l.failNow("the image base 0x{x} is not a multiple of 64 KiB", .{o.image_base.?});
    if (!o.machine.is64()) {
        const sizes = [_]u64{ o.image_base.?, o.stack_reserve, o.stack_commit, o.heap_reserve, o.heap_commit };
        for (sizes) |size| if (size > std.math.maxInt(u32))
            return l.failNow("the image base or size 0x{x} is too large for a 32-bit program", .{size});
    }

    try l.defineCommons();
    try l.defineLocalImports();
    if (o.is_mingw) try l.defineMingw();
    if (l.hasTls() and !l.isDefined(tls_name)) try l.makeTlsDirectory(tls_name);
    try l.defineGuardSymbols();
    if (o.export_all orelse (o.is_mingw and o.is_dll and l.exports.items.len == 0)) try l.exportAll();
    if (l.isInSection(tls_name)) l.tls_directory = l.find(tls_name).?;
    if (l.isInSection(load_config_name)) l.load_config = l.find(load_config_name).?;
    if (l.load_config == none) {
        if (o.guard_control_flow) try l.warn("control flow guard needs the symbol _load_config_used of a C runtime, and there is none", .{});
        if (o.dependent_load_flags != null) return l.failNow("flags for dependent libraries need the symbol _load_config_used of a C runtime", .{});
    }
    try l.findOrder();

    try l.mark();
    try l.reportUndefined();
    try l.check();
    if (o.fold != .none) try l.foldEqual();

    if (o.guard_control_flow) try l.buildGuardTables();
    if (o.machine == .x86 and o.safe_handlers != .no) try l.buildHandlerTable();
    try l.buildPseudoRelocs();
    try l.buildImports();
    try l.buildDelayImports();
    try l.buildExports();
    try l.addManifest();
    try l.buildResources();
    try l.buildDebugDirectory();
    try l.check();
    try l.layout();
    try l.check();
    try l.writeImage();
    try l.check();
    return l.image;
}

/// What cannot be in one image together.
fn checkOptions(l: *Linker) Error!void {
    const o = &l.options;
    if (!std.math.isPowerOfTwo(o.section_alignment) or !std.math.isPowerOfTwo(o.file_alignment) or
        o.file_alignment > 0x1_0000 or o.section_alignment > 0x1000_0000 or o.section_alignment < 16)
    {
        return l.failNow("sections cannot be aligned to {d} in memory and {d} in the file", .{ o.section_alignment, o.file_alignment });
    }
    if (o.section_alignment < page_size) {
        // Windows maps such an image as one piece: everything has the same place in the file.
        o.file_alignment = o.section_alignment;
    } else if (o.file_alignment > o.section_alignment) {
        return l.failNow("the alignment in the file, {d}, is more than that in memory, {d}", .{ o.file_alignment, o.section_alignment });
    }
    if (o.dos_stub.len < 64 or o.dos_stub.len % 8 != 0 or !std.mem.startsWith(u8, o.dos_stub, "MZ"))
        return l.failNow("the DOS program in front of the image is damaged", .{});
    if (!o.relocatable) o.dynamic_base = false;
    const is_efi = if (o.subsystem) |subsystem| subsystem >= 10 and subsystem <= 13 else false;
    if (o.machine == .aarch64 and !o.dynamic_base and !is_efi)
        try l.warn("Windows for ARM64 only loads images that can be anywhere", .{});
}

/// `--defsym`: a number or another symbol.
fn defineByOption(l: *Linker, name: []const u8, value: []const u8) Error!void {
    const full = try l.mangled(name);
    const index = try l.global(full);
    if (std.fmt.parseUnsigned(u64, value, 0)) |number| {
        return l.define(index, .{ .name = full, .kind = .absolute, .value = number });
    } else |err| switch (err) {
        error.Overflow => return l.fail("the value {s} of symbol {s} is too large", .{ value, name }),
        error.InvalidCharacter => {},
    }
    if (std.mem.findAny(u8, value, "+-*/() ") != null)
        return l.fail("the value of symbol {s} has to be a number or one other symbol, not {s}", .{ name, value });
    const other = try l.global(try l.mangled(value));
    const symbol = &l.symbols.items[index];
    switch (symbol.kind) {
        .undefined, .lazy => {},
        else => return l.fail("symbol {s} is defined more than once", .{name}),
    }
    if (other == index) return l.fail("symbol {s} is defined as itself", .{name});
    symbol.kind = .undefined;
    symbol.fallback = other;
    try l.reference(other);
}

/// Gives sections their places in the list of the user.
fn findOrder(l: *Linker) Error!void {
    for (l.options.order, 0..) |name, place| {
        const index = l.find(name) orelse l.find(try l.mangled(name)) orelse {
            try l.warn("symbol {s} of the order file does not exist", .{name});
            continue;
        };
        const symbol = l.symbols.items[l.followed(index)];
        if (symbol.kind != .defined or symbol.section == none) continue;
        const section = &l.sections.items[symbol.section];
        if (section.comdat == .no) {
            try l.warn("symbol {s} of the order file has no section of its own", .{name});
        } else if (section.order == none) section.order = @intCast(place);
    }
}

fn failNow(l: *Linker, comptime format: []const u8, args: anytype) Error {
    l.fail(format, args) catch return error.OutOfMemory;
    return error.LinkFailure;
}

fn isDefined(l: *const Linker, name: []const u8) bool {
    const index = l.find(name) orelse return false;
    return switch (l.symbols.items[l.followed(index)].kind) {
        .defined, .absolute, .common => true,
        .undefined, .lazy => false,
    };
}

/// Defined, and not just as a number.
fn isInSection(l: *const Linker, name: []const u8) bool {
    const symbol = l.symbols.items[l.followed(l.find(name) orelse return false)];
    return symbol.kind == .defined and symbol.section != none;
}

fn isTlsName(name: []const u8) bool {
    return std.mem.eql(u8, baseName(name), ".tls");
}

fn hasTls(l: *const Linker) bool {
    for (l.sections.items) |section| {
        if (section.state == .active and isTlsName(section.name)) return true;
    }
    return false;
}

fn defineCommons(l: *Linker) Error!void {
    var index: u32 = 0;
    while (index < l.symbols.items.len) : (index += 1) {
        const symbol = l.symbols.items[index];
        if (symbol.kind != .common) continue;
        const size = std.math.cast(u32, symbol.value) orelse
            return l.fail("symbol {s} is too large", .{symbol.name});
        var alignment: u32 = 1;
        while (alignment < size and alignment < 32) alignment *= 2;
        if (l.common_alignment.get(symbol.name)) |given| alignment = @max(alignment, given);
        const section = try l.makeSection(.{
            .name = ".bss",
            .size = size,
            .alignment = alignment,
            .flags = scn.uninitialized | scn.read | scn.write,
        });
        const now = &l.symbols.items[index];
        now.kind = .defined;
        now.section = section;
        now.value = 0;
    }
}

/// `__imp_f` for an `f` that is in this image: a slot with its address.
fn defineLocalImports(l: *Linker) Error!void {
    const pointer = l.options.machine.pointerSize();
    var index: u32 = 0;
    while (index < l.symbols.items.len) : (index += 1) {
        const symbol = l.symbols.items[index];
        if (symbol.kind != .undefined or !symbol.referenced or symbol.fallback != none) continue;
        const name = std.mem.cutPrefix(u8, symbol.name, imp_prefix) orelse continue;
        if (!l.isDefined(name)) continue;
        const section = try l.makeSection(.{
            .name = ".rdata$~local",
            .data = try l.zeros(pointer),
            .alignment = pointer,
            .relocs = &.{.{
                .offset = 0,
                .symbol = l.find(name).?,
                .type = l.options.machine.addrReloc(),
            }},
        });
        try l.define(index, .{ .name = symbol.name, .kind = .defined, .section = section });
    }
}

/// What the linkers of GNU give to the C runtime of MinGW-w64, and data imports without a
/// declaration: `buildPseudoRelocs`.
fn defineMingw(l: *Linker) Error!void {
    const pointer = l.options.machine.pointerSize();
    const lists = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "__CTOR_LIST__", ".ctors", ".ctors.~" },
        .{ "__DTOR_LIST__", ".dtors", ".dtors.~" },
    };
    for (lists) |list| {
        const index = l.find(try l.mangled(list[0])) orelse continue;
        if (l.symbols.items[index].kind != .undefined) continue;
        const start = try l.zeros(pointer);
        @memset(start, 0xff);
        const section = try l.makeSection(.{
            .name = list[1],
            .data = start,
            .alignment = pointer,
            .live = true,
        });
        _ = try l.makeSection(.{
            .name = list[2],
            .data = try l.zeros(pointer),
            .alignment = pointer,
            .live = true,
        });
        try l.define(index, .{ .name = list[0], .kind = .defined, .section = section });
    }

    // Its size is known after `mark`.
    l.pseudo_section = try l.makeSection(.{ .name = ".rdata$~pseudo", .alignment = 4, .live = true });
    const end = try l.makeSection(.{ .name = ".rdata$~pseudo~end", .alignment = 1, .live = true });
    for (
        [_][]const u8{ "__RUNTIME_PSEUDO_RELOC_LIST__", "__RUNTIME_PSEUDO_RELOC_LIST_END__" },
        [_]u32{ l.pseudo_section, end },
    ) |name, section| {
        const index = l.find(try l.mangled(name)) orelse continue;
        if (l.symbols.items[index].kind != .undefined) continue;
        try l.define(index, .{ .name = name, .kind = .defined, .section = section });
    }

    var index: u32 = 0;
    while (index < l.symbols.items.len) : (index += 1) {
        const symbol = l.symbols.items[index];
        if (symbol.kind != .undefined or !symbol.referenced or symbol.fallback != none) continue;
        if (!l.options.auto_import) break;
        const imp = l.find(try l.arena.print(imp_prefix ++ "{s}", .{symbol.name})) orelse continue;
        const slot = l.symbols.items[l.followed(imp)];
        if (slot.kind != .defined) continue;
        // Compilers put the address of such data into `.refptr.name`. The slot is just that.
        if (l.find(try l.arena.print(".refptr.{s}", .{symbol.name}))) |refptr| {
            const pointer_symbol = &l.symbols.items[refptr];
            if (pointer_symbol.kind == .defined and pointer_symbol.section != none and
                l.sections.items[pointer_symbol.section].size == pointer)
            {
                pointer_symbol.section = slot.section;
                pointer_symbol.value = slot.value;
            }
        }
        try l.define(index, .{
            .name = symbol.name,
            .kind = .defined,
            .section = slot.section,
            .value = slot.value,
        });
        l.symbols.items[index].auto_import = true;
    }
}

/// Programs with thread-local variables and without a C runtime.
fn makeTlsDirectory(l: *Linker, name: []const u8) Error!void {
    const pointer = l.options.machine.pointerSize();
    const addr = l.options.machine.addrReloc();
    const pointer_flags: NewSection = .{ .name = "", .data = try l.zeros(pointer), .alignment = pointer };

    var start = pointer_flags;
    start.name = ".tls";
    start.flags = scn.initialized | scn.read | scn.write;
    var end = start;
    end.name = ".tls$~";
    end.alignment = 1;
    var first = pointer_flags;
    first.name = ".CRT$XLA";
    var last = pointer_flags;
    last.name = ".CRT$XLZ";
    const start_symbol = try l.sectionSymbol(try l.makeSection(start));
    const end_symbol = try l.sectionSymbol(try l.makeSection(end));
    const callbacks = try l.makeSection(first);
    last.live = true;
    _ = try l.makeSection(last);

    const index_name = try l.mangled("_tls_index");
    const index = try l.global(index_name);
    if (!l.isDefined(index_name)) {
        const section = try l.makeSection(.{
            .name = ".data",
            .data = try l.zeros(4),
            .alignment = 4,
            .flags = scn.initialized | scn.read | scn.write,
        });
        try l.define(index, .{ .name = index_name, .kind = .defined, .section = section });
    }

    // The callbacks of objects sort between these two. The list starts after the zero of the first.
    const first_symbol = try l.addSymbol(.{
        .name = "",
        .kind = .defined,
        .section = callbacks,
        .value = pointer,
    });
    const directory_section = try l.makeSection(.{
        .name = ".rdata$T",
        .data = try l.zeros((4 * pointer) + 8),
        .alignment = pointer,
        .relocs = &.{
            .{ .offset = 0, .symbol = start_symbol, .type = addr },
            .{ .offset = pointer, .symbol = end_symbol, .type = addr },
            .{ .offset = 2 * pointer, .symbol = index, .type = addr },
            .{ .offset = 3 * pointer, .symbol = first_symbol, .type = addr },
        },
    });
    const symbol = try l.global(name);
    try l.define(symbol, .{ .name = name, .kind = .defined, .section = directory_section });
    try l.reference(symbol);
}

const GuardNames = struct {
    /// Of the sections with lists of symbols for the table.
    prefix: []const u8,
    table: []const u8,
    count: []const u8,
};

const guard_names = [_]GuardNames{
    .{ .prefix = ".gfids", .table = "__guard_fids_table", .count = "__guard_fids_count" },
    .{ .prefix = ".giats", .table = "__guard_iat_table", .count = "__guard_iat_count" },
    .{ .prefix = ".gljmp", .table = "__guard_longjmp_table", .count = "__guard_longjmp_count" },
    .{ .prefix = ".gehcont", .table = "__guard_eh_cont_table", .count = "__guard_eh_cont_count" },
};

fn defineAbsolute(l: *Linker, name: []const u8, value: u64) Error!void {
    const full = try l.mangled(name);
    const index = l.find(full) orelse return;
    const symbol = &l.symbols.items[index];
    if (symbol.kind != .undefined) return;
    symbol.kind = .absolute;
    symbol.value = value;
    symbol.fallback = none;
}

/// The load configuration of the C runtime refers to tables that only the linker can make.
fn defineGuardSymbols(l: *Linker) Error!void {
    if (l.options.guard_control_flow) {
        for (guard_names, &l.guard_tables, 0..) |names, *table, kind| {
            if (kind == 2 and !l.options.guard_longjmp) continue;
            if (kind == 3 and !l.options.guard_ehcont) continue;
            const index = l.find(try l.mangled(names.table)) orelse continue;
            if (l.symbols.items[index].kind != .undefined) continue;
            table.* = try l.makeSection(.{ .name = ".rdata$~guard", .alignment = 4 });
            try l.define(index, .{ .name = names.table, .kind = .defined, .section = table.* });
        }
        // Checks are in place, and there is a table of functions.
        var flags: u64 = 0x100 | 0x400;
        if (l.options.guard_longjmp) flags |= 0x1_0000;
        if (l.options.guard_ehcont) flags |= 0x40_0000;
        try l.defineAbsolute("__guard_flags", flags);
    }
    for (guard_names) |names| {
        try l.defineAbsolute(names.table, 0);
        try l.defineAbsolute(names.count, 0);
    }
    if (l.options.machine == .x86 and l.options.safe_handlers != .no and l.hasSafeHandlers()) {
        const name = try l.mangled("__safe_se_handler_table");
        if (l.find(name)) |index| if (l.symbols.items[index].kind == .undefined) {
            l.handler_table = try l.makeSection(.{ .name = ".rdata$~guard", .alignment = 4 });
            try l.define(index, .{ .name = name, .kind = .defined, .section = l.handler_table });
        };
    }
    for ([_][]const u8{
        "__guard_flags",               "__enclave_config",
        "__dynamic_value_reloc_table", "__safe_se_handler_table",
        "__safe_se_handler_count",
    }) |name| try l.defineAbsolute(name, 0);
}

/// Without a list of exports, the DLLs of MinGW export everything of their own.
fn exportAll(l: *Linker) Error!void {
    var given: std.hash_map.String(void) = .empty;
    for (l.exports.items) |e| try given.put(l.arena, e.symbol, {});
    var index: u32 = 0;
    while (index < l.symbols.items.len) : (index += 1) {
        const symbol = l.symbols.items[index];
        if (!symbol.is_global or symbol.kind != .defined or symbol.auto_import) continue;
        if (symbol.section == none or symbol.object == none) continue;
        const section = l.sections.items[symbol.section];
        if (section.state != .active) continue;
        if (isRuntimeFile(l.objects.items[symbol.object]) or l.isExcludedLibrary(l.objects.items[symbol.object])) continue;
        if (isRuntimeSymbol(symbol.name)) continue;
        const plain = if (l.options.machine == .x86) std.mem.cutPrefix(u8, symbol.name, "_") orelse symbol.name else symbol.name;
        if (given.contains(symbol.name)) continue;
        if (l.excluded_symbols.contains(plain) or l.excluded_symbols.contains(symbol.name)) continue;
        try l.exports.append(l.arena, .{
            .name = plain,
            .symbol = symbol.name,
            .data = section.flags & scn.execute == 0,
        });
    }
    l.exports_done = l.exports.items.len;
}

/// Startup code and libraries of the toolchain.
fn isRuntimeFile(object: Object) bool {
    const stem = std.fs.path.stem(object.path);
    for ([_][]const u8{
        "crt2",        "crt2u",       "dllcrt2",     "gcrt2",         "crtbegin",    "crtend",
        "libgcc",      "libgcc_s",    "libstdc++",   "libmingw32",    "libmingwex",  "libmingwthrd",
        "libg2c",      "libsupc++",   "libobjc",     "libgcj",        "libmsvcrt",   "libucrtbase",
        "libc++",      "libc++abi",   "c++",         "c++abi",        "unwind",      "libunwind",
        "mingw32",     "compiler_rt", "libcompiler_rt", "ubsan_rt",   "zigc",        "libzigc",
        "sigc",        "libsigc",
    }) |known| {
        if (std.ascii.eqlIgnoreCase(stem, known)) return true;
    }
    return std.mem.startsWith(u8, stem, "libclang_rt") or std.mem.startsWith(u8, stem, "clang_rt");
}

fn isExcludedLibrary(l: *const Linker, object: Object) bool {
    if (object.member.len == 0) return false;
    const base_name = std.fs.path.basename(object.path);
    for (l.options.excluded_libs) |name| {
        if (std.mem.eql(u8, name, "ALL") or std.mem.eql(u8, name, base_name) or
            std.mem.eql(u8, name, std.fs.path.stem(base_name))) return true;
    }
    return false;
}

fn isRuntimeSymbol(name: []const u8) bool {
    for ([_][]const u8{
        imp_prefix, ".refptr.", ".weak.", "_head_", "__head_", "_nm_", "__nm_", "??_C@", "__real@", "__xmm@",
    }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    for ([_][]const u8{ "_iname", "_NULL_THUNK_DATA" }) |suffix| {
        if (std.mem.endsWith(u8, name, suffix)) return true;
    }
    if (isImportTableSymbol(name)) return true;
    for ([_][]const u8{
        "__ImageBase",         "__image_base__",            "_tls_used",         "_tls_index",
        "_tls_start",          "_tls_end",                  "__xl_a",            "__xl_z",
        "_load_config_used",   "_pei386_runtime_relocator", "do_pseudo_reloc",   "__dso_handle",
        "DllMain",             "DllEntryPoint",             "DllMainCRTStartup", "_DllMainCRTStartup",
        "DllMainCRTStartup@12", "DllMain@12",
    }) |known| {
        if (std.mem.eql(u8, name, known)) return true;
        if (name.len == known.len + 1 and name[0] == '_' and std.mem.eql(u8, name[1..], known)) return true;
    }
    return false;
}

// Garbage collection.

pub fn relocCount(section: Section) usize {
    return section.relocs.len / 10;
}

pub fn relocAt(section: Section, i: usize) Reloc {
    const bytes = section.relocs[10 * i ..][0..10];
    return .{
        .offset = read32(bytes, 0) -% section.address,
        .symbol = read32(bytes, 4),
        .type = read16(bytes, 8),
    };
}

/// The symbol that a relocation is about, after weak and alternate names.
fn relocSymbol(l: *const Linker, section: Section, reloc: Reloc) u32 {
    if (section.object == none) return l.followed(reloc.symbol);
    return l.followed(l.objects.items[section.object].symbols[reloc.symbol]);
}

/// Debug information and unwind tables can speak of code that is not there.
pub fn toleratesMissing(l: *const Linker, section: Section) bool {
    return section.state == .codeview or isDwarf(section.name) or
        (l.options.is_mingw and std.mem.startsWith(u8, section.name, ".eh_frame"));
}

fn mark(l: *Linker) Error!void {
    var work: std.ArrayList(u32) = .empty;
    var last_object = none;
    var is_runtime = false;
    for (l.sections.items, 0..) |section, i| {
        if (!l.options.gc_sections and section.object != last_object) {
            last_object = section.object;
            is_runtime = last_object != none and isRuntimeFile(l.objects.items[last_object]);
        }
        // The functions of our libraries are all in one object. What is not used of them never gets
        // into a program: it can need what the program does not have, such as `WinMain`.
        const is_root = section.root or (!l.options.gc_sections and section.object != none and
            section.parent == none and !(is_runtime and section.comdat == .kept));
        if (!is_root) continue;
        switch (section.state) {
            .active, .codeview => try l.keep(&work, @intCast(i)),
            .dropped, .guard => {},
        }
    }
    if (l.tls_directory != none) try l.roots.append(l.arena, l.tls_directory);
    if (l.load_config != none) try l.roots.append(l.arena, l.load_config);
    for (l.exports.items) |e| {
        if (e.forward == null) try l.roots.append(l.arena, try l.global(e.symbol));
    }
    for (l.roots.items) |root| {
        const index = l.followed(root);
        const symbol = l.symbols.items[index];
        switch (symbol.kind) {
            .defined => if (symbol.section != none) try l.keep(&work, symbol.section),
            .undefined, .lazy => try l.noteUndefined(index, none),
            .absolute, .common => {},
        }
    }

    while (work.pop()) |section_index| {
        const section = l.sections.items[section_index];
        for (0..relocCount(section)) |i| {
            const reloc = relocAt(section, i);
            const index = l.relocSymbol(section, reloc);
            const symbol = l.symbols.items[index];
            switch (symbol.kind) {
                .absolute, .common => {},
                .undefined, .lazy => try l.noteUndefined(index, section_index),
                .defined => {
                    if (symbol.section == none) continue;
                    if (l.sections.items[symbol.section].state == .dropped) {
                        if (l.toleratesMissing(section)) continue;
                        try l.fail("{f}: section {s} refers to {s} in a section that is not in the image", .{
                            l.objects.items[section.object], section.name, symbol.name,
                        });
                        continue;
                    }
                    try l.keep(&work, symbol.section);
                    if (symbol.auto_import) try l.addPseudoReloc(section_index, reloc, index);
                },
            }
        }
    }
}

fn keep(l: *Linker, work: *std.ArrayList(u32), index: u32) Error!void {
    const section = &l.sections.items[index];
    if (section.live or section.state == .dropped) return;
    section.live = true;
    // Debug information says something about code and data, it does not keep them.
    if (section.state == .active and !isDwarf(section.name)) try work.append(l.arena, index);
    var child = section.first_child;
    while (child != none) : (child = l.sections.items[child].next_child) try l.keep(work, child);
}

fn noteUndefined(l: *Linker, symbol: u32, section: u32) Error!void {
    const gop = try l.undefined_uses.getOrPut(l.arena, symbol);
    if (!gop.found_existing) gop.value_ptr.* = @splat(none);
    if (section == none) return;
    for (gop.value_ptr) |*use| {
        if (use.* == section) return;
        if (use.* == none) {
            use.* = section;
            return;
        }
    }
}

fn reportUndefined(l: *Linker) Error!void {
    if (l.options.force_unresolved) {
        for (l.undefined_uses.keys()) |index| try l.warn("undefined symbol: {s} (its address is 0)", .{l.symbols.items[index].name});
        return;
    }
    for (l.undefined_uses.keys(), l.undefined_uses.values()) |index, uses| {
        const name = l.symbols.items[index].name;
        var text: []const u8 = "";
        for (uses) |use| {
            if (use == none) continue;
            const section = l.sections.items[use];
            if (section.object == none) continue;
            text = try l.arena.print("{s}\n    referred to by {f}, section {s}", .{
                text, l.objects.items[section.object], section.name,
            });
        }
        try l.fail("undefined symbol: {s}{s}", .{ name, text });
    }
}

fn addPseudoReloc(l: *Linker, section: u32, reloc: Reloc, symbol: u32) Error!void {
    const bits: u8 = switch (l.options.machine) {
        .x86_64 => switch (reloc.type) {
            1 => 64,
            2, 4...9 => 32,
            else => 0,
        },
        .aarch64 => switch (reloc.type) {
            0xe => 64,
            1, 0x11 => 32,
            else => 0,
        },
        .x86 => switch (reloc.type) {
            6, 0x14 => 32,
            else => 0,
        },
    };
    const has_runtime = l.isDefined(try l.mangled("_pei386_runtime_relocator"));
    if (bits == 0 or !has_runtime or !l.options.pseudo_relocs) {
        const user = l.sections.items[section];
        return l.fail("{f}: {s} is data of a dynamic library and has to be declared with dllimport", .{
            l.objects.items[user.object], l.symbols.items[symbol].name,
        });
    }
    try l.pseudo_relocs.append(l.arena, .{
        .section = section,
        .offset = reloc.offset,
        .symbol = symbol,
        .bits = bits,
    });
}

/// Addresses that the runtime of MinGW has to correct when the program starts, because they are
/// those of an import slot and should be those of the data that the slot points to.
fn buildPseudoRelocs(l: *Linker) Error!void {
    if (l.pseudo_section == none) return;
    const arena = l.arena;
    var data: std.ArrayList(u8) = .empty;
    var relocs: std.ArrayList(Reloc) = .empty;
    for (l.pseudo_relocs.items) |pseudo| {
        if (!l.sections.items[pseudo.section].live) continue;
        // Version 1 of the format has this at its start.
        if (data.items.len == 0) try data.appendSlice(arena, &.{ 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0 });
        const at: u32 = @intCast(data.items.len);
        const place = try l.addSymbol(.{
            .name = "",
            .kind = .defined,
            .section = pseudo.section,
            .value = pseudo.offset,
        });
        try data.appendSlice(arena, &.{ 0, 0, 0, 0, 0, 0, 0, 0, pseudo.bits, 0, 0, 0 });
        const rva = l.options.machine.rvaReloc();
        try relocs.append(arena, .{ .offset = at, .symbol = pseudo.symbol, .type = rva });
        try relocs.append(arena, .{ .offset = at + 4, .symbol = place, .type = rva });
    }
    const encoded = try l.encodeRelocs(relocs.items);
    const section = &l.sections.items[l.pseudo_section];
    section.data = data.items;
    section.size = @intCast(data.items.len);
    section.relocs = encoded;
}

// Identical code folding.

fn canFold(section: Section) bool {
    return section.live and section.state == .active and section.comdat == .kept and
        section.parent == none and section.object != none and
        section.flags & scn.write == 0 and !isDwarf(section.name) and section.size > 0;
}

/// What `Fold.safe` may fold: constants without an identity of their own, unwind data (as a part of
/// its function), and functions that are only called.
fn canFoldSafely(l: *const Linker, section: Section, address_taken: bool) bool {
    if (section.flags & scn.execute != 0) return !address_taken;
    if (section.leader == none) return false;
    const name = l.symbols.items[section.leader].name;
    for ([_][]const u8{ "??_7", "??_C@", "__real@", "__xmm@", "__ymm@", "__zmm@" }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return true;
    }
    return false;
}

/// Whether the relocation is the target of a call or a jump. Anything else gives the program an
/// address that it can compare with others.
fn isBranch(l: *const Linker, section: Section, reloc: Reloc) bool {
    switch (l.options.machine) {
        .aarch64 => return reloc.type == 3 or reloc.type == 0xf or reloc.type == 0x10,
        .x86_64 => if (reloc.type != 4) return false,
        .x86 => if (reloc.type != 0x14) return false,
    }
    // call, jmp or a conditional jump right before the field. No other instruction with a relative
    // address has these bytes there.
    const at = reloc.offset;
    if (at < 1 or at > section.data.len) return false;
    if (section.data[at - 1] & 0xfe == 0xe8) return true;
    return at >= 2 and section.data[at - 2] == 0x0f and section.data[at - 1] & 0xf0 == 0x80;
}

/// By section: whether something other than a call refers to it.
fn findTakenAddresses(l: *Linker) Error![]bool {
    const taken = try l.arena.alloc(bool, l.sections.items.len);
    @memset(taken, false);
    for (l.sections.items) |section| {
        if (!section.live or section.state != .active or isDwarf(section.name)) continue;
        const name = baseName(section.name);
        if (std.mem.eql(u8, name, ".pdata") or std.mem.eql(u8, name, ".xdata") or std.mem.eql(u8, name, ".eh_frame")) continue;
        for (0..relocCount(section)) |i| {
            const reloc = relocAt(section, i);
            const symbol = l.symbols.items[l.relocSymbol(section, reloc)];
            if (symbol.kind != .defined or symbol.section == none) continue;
            if (section.flags & scn.execute == 0 or !l.isBranch(section, reloc)) taken[symbol.section] = true;
        }
    }
    return taken;
}

/// Two sections are equal if their contents are, and their relocations refer to equal things. That
/// is a circular definition when functions call each other, so this starts with all of them equal
/// and splits the classes until nothing changes.
fn foldEqual(l: *Linker) Error!void {
    const arena = l.arena;
    const taken: ?[]const bool = if (l.options.fold == .safe) try l.findTakenAddresses() else null;
    const count = l.sections.items.len;
    var classes = try arena.alloc(u64, count);
    var next = try arena.alloc(u64, count);
    var candidates: std.ArrayList(u32) = .empty;
    for (l.sections.items, classes, 0..) |section, *class, i| {
        class.* = 0;
        if (!canFold(section)) continue;
        if (taken) |list| if (!l.canFoldSafely(section, list[i])) continue;
        class.* = 1;
        try candidates.append(arena, @intCast(i));
    }
    @memset(next, 0);

    var distinct: std.hash_map.Auto(u64, u32) = .empty;
    var previous: usize = 0;
    while (true) {
        distinct.clearRetainingCapacity();
        for (candidates.items) |i| {
            var hasher: std.hash.Wyhash = .init(classes[i]);
            l.hashSection(&hasher, classes, i, i);
            var child = l.sections.items[i].first_child;
            while (child != none) : (child = l.sections.items[child].next_child) {
                if (l.sections.items[child].state != .active) continue;
                hasher.update(l.sections.items[child].name);
                l.hashSection(&hasher, classes, child, i);
            }
            // 0 means that a section cannot be folded.
            next[i] = @max(hasher.final(), 1);
            try distinct.put(arena, next[i], i);
        }
        std.mem.swap([]u64, &classes, &next);
        if (distinct.count() == previous) break;
        previous = distinct.count();
    }

    distinct.clearRetainingCapacity();
    for (candidates.items) |i| {
        const gop = try distinct.getOrPut(arena, classes[i]);
        if (!gop.found_existing) {
            gop.value_ptr.* = i;
            continue;
        }
        const first = l.sections.items[gop.value_ptr.*];
        const section = &l.sections.items[i];
        if (first.size != section.size or !std.mem.eql(u8, first.data, section.data)) continue;
        section.replacement = gop.value_ptr.*;
        section.live = false;
        l.fold_count += 1;
        l.sections.items[gop.value_ptr.*].alignment = @max(first.alignment, section.alignment);
        var child = section.first_child;
        while (child != none) : (child = l.sections.items[child].next_child) {
            if (l.sections.items[child].state == .active) l.sections.items[child].live = false;
        }
    }
}

fn hashInt(hasher: *std.hash.Wyhash, value: u64) void {
    var bytes: [8]u8 = undefined;
    write64(&bytes, 0, value);
    hasher.update(&bytes);
}

/// `owner` is the section itself, or the one that it belongs to.
fn hashSection(l: *const Linker, hasher: *std.hash.Wyhash, classes: []const u64, index: u32, owner: u32) void {
    const section = l.sections.items[index];
    hashInt(hasher, section.size);
    hashInt(hasher, section.flags & scn.kept);
    hasher.update(baseName(section.name));
    hashInt(hasher, section.data.len);
    hasher.update(section.data);
    for (0..relocCount(section)) |i| {
        const reloc = relocAt(section, i);
        hashInt(hasher, reloc.offset);
        hashInt(hasher, reloc.type);
        const symbol_index = l.relocSymbol(section, reloc);
        const symbol = l.symbols.items[symbol_index];
        if (symbol.kind != .defined) {
            hashInt(hasher, 1);
            hashInt(hasher, if (symbol.kind == .absolute) symbol.value else symbol_index);
            continue;
        }
        if (symbol.section == none) {
            hashInt(hasher, 2);
        } else if (symbol.section == owner) {
            hashInt(hasher, 3);
        } else if (l.sections.items[symbol.section].parent == owner) {
            // Unwind data of the same function: its place in the list of children.
            hashInt(hasher, 4);
            var place: u64 = 0;
            var child = l.sections.items[owner].first_child;
            while (child != none and child != symbol.section) : (child = l.sections.items[child].next_child) {
                if (l.sections.items[child].state == .active) place += 1;
            }
            hashInt(hasher, place);
        } else if (classes[symbol.section] != 0) {
            hashInt(hasher, 5);
            hashInt(hasher, classes[symbol.section]);
        } else {
            hashInt(hasher, 6);
            hashInt(hasher, symbol.section);
        }
        hashInt(hasher, symbol.value);
    }
}

/// `--print-gc-sections` and `--print-icf-sections`: what is not in the image.
pub fn writeRemoved(l: *const Linker, w: *std.Io.Writer, unused: bool, equal: bool) std.Io.Writer.Error!void {
    for (l.sections.items) |section| {
        if (section.object == none or section.live or section.state != .active) continue;
        const object = l.objects.items[section.object];
        if (section.replacement != none) {
            if (!equal) continue;
            const other = l.sections.items[section.replacement];
            try w.print("removing section {f}:({s}), which is equal to {f}:({s})\n", .{
                object, section.name, l.objects.items[other.object], other.name,
            });
        } else if (unused and l.isUnused(section)) {
            try w.print("removing unused section {f}:({s})\n", .{ object, section.name });
        }
    }
}

/// Not a part of a function that was folded.
fn isUnused(l: *const Linker, section: Section) bool {
    var at = section;
    for (0..64) |_| {
        if (at.replacement != none) return false;
        if (at.parent == none) return true;
        at = l.sections.items[at.parent];
    }
    return true;
}

/// `--output-def`: what the image exports, as a module definition file.
pub fn writeDefinitions(l: *const Linker, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.writeAll("EXPORTS\n");
    for (l.exports.items) |e| {
        try w.print("    \"{s}\"", .{e.name});
        if (e.forward orelse if (std.mem.eql(u8, e.name, e.symbol)) null else e.symbol) |target| try w.print(" = \"{s}\"", .{target});
        try w.print(" @{d}", .{e.ordinal});
        if (e.no_name) try w.writeAll(" NONAME");
        if (e.constant) try w.writeAll(" CONSTANT") else if (e.data) try w.writeAll(" DATA");
        if (e.private) try w.writeAll(" PRIVATE");
        try w.writeAll("\n");
    }
}

/// `--print-map`: where everything is.
pub fn writeMap(l: *const Linker, w: *std.Io.Writer) (std.Io.Writer.Error || Allocator.Error)!void {
    // The symbols of each section, linked, in the order of their addresses.
    const Item = struct { section: u32, value: u64, symbol: u32 };
    var items: std.ArrayList(Item) = .empty;
    for (l.symbols.items, 0..) |symbol, i| {
        if (symbol.kind != .defined or symbol.section == none or symbol.name.len == 0 or symbol.object == none) continue;
        const section = l.sections.items[symbol.section];
        if (!section.live or std.mem.eql(u8, section.name, symbol.name)) continue;
        try items.append(l.arena, .{ .section = symbol.section, .value = symbol.value, .symbol = @intCast(i) });
    }
    std.mem.sort(Item, items.items, {}, struct {
        fn lessThan(_: void, a: Item, b: Item) bool {
            if (a.section != b.section) return a.section < b.section;
            return a.value < b.value;
        }
    }.lessThan);
    const starts = try l.arena.alloc(u32, l.sections.items.len);
    @memset(starts, none);
    for (items.items, 0..) |item, i| {
        if (starts[item.section] == none) starts[item.section] = @intCast(i);
    }

    try w.writeAll("         Address     Size Align Out     In      Symbol\n");
    for (l.outputs.items) |output| {
        try l.writeMapLine(w, output.rva, output.virtual_size, l.options.section_alignment);
        try w.print("{s}\n", .{output.name});
        for (output.sections.items) |index| {
            const section = l.sections.items[index];
            if (section.size == 0) continue;
            try l.writeMapLine(w, section.rva, section.size, section.alignment);
            if (section.object == none)
                try w.print("        <linker>:({s})\n", .{section.name})
            else
                try w.print("        {f}:({s})\n", .{ l.objects.items[section.object], section.name });
            if (index >= starts.len or starts[index] == none) continue;
            for (items.items[starts[index]..]) |item| {
                if (item.section != index) break;
                try l.writeMapLine(w, section.rva +% @as(u32, @truncate(item.value)), 0, 1);
                try w.print("                {s}\n", .{l.symbols.items[item.symbol].name});
            }
        }
    }
}

fn writeMapLine(l: *const Linker, w: *std.Io.Writer, rva: u32, size: u32, alignment: u32) std.Io.Writer.Error!void {
    try w.print("{x:>16} {x:>8} {d:>5} ", .{ l.options.image_base.? + rva, size, alignment });
}

/// The section that is in the image for the section `index`.
pub fn kept(l: *const Linker, index: u32) u32 {
    const replacement = l.sections.items[index].replacement;
    return if (replacement == none) index else replacement;
}

// Tables.

/// The functions that indirect calls may go to, the import slots whose address is taken, and the
/// places that longjmp may go to.
fn buildGuardTables(l: *Linker) Error!void {
    for (guard_names, l.guard_tables, 0..) |names, table, kind| {
        if (table == none or !l.sections.items[table].live) continue;
        var targets: std.array_hash_map.Auto(u64, void) = .empty;
        for (l.sections.items) |section| {
            if (section.object == none) continue;
            const object = l.objects.items[section.object];
            if (section.state == .guard) {
                if (!std.mem.startsWith(u8, section.name, names.prefix)) continue;
                var at: usize = 0;
                while (at + 4 <= section.data.len) : (at += 4) {
                    const index = read32(section.data, at);
                    if (index >= object.symbols.len or object.symbols[index] == none)
                        return l.fail("{f}: damaged section {s}", .{ object, section.name });
                    try l.addGuardTarget(&targets, object.symbols[index]);
                }
            } else if (kind == 0 and !object.has_guard_data and section.live and section.state == .active) {
                // Made by a compiler that does not say whose address is taken: all functions that
                // are used for something else than a call.
                for (0..relocCount(section)) |i| {
                    const reloc = relocAt(section, i);
                    const is_call = switch (l.options.machine) {
                        // Also what takes the address of a function.
                        .x86_64 => false,
                        .aarch64 => reloc.type == 3,
                        .x86 => reloc.type == 0x14,
                    };
                    if (is_call) continue;
                    const index = l.relocSymbol(section, reloc);
                    if (l.symbols.items[index].is_function) try l.addGuardTarget(&targets, index);
                }
            }
        }
        if (kind == 0) {
            if (l.entry_symbol != none) try l.addGuardTarget(&targets, l.entry_symbol);
            for (l.exports.items) |e| {
                if (e.forward != null) continue;
                const index = l.followed(l.find(e.symbol) orelse continue);
                if (l.symbols.items[index].is_function) try l.addGuardTarget(&targets, index);
            }
        }

        try l.fillGuardTable(table, targets.keys(), names.count);
    }
}

/// `targets`: sections in the upper halves, offsets in the lower. `finishTables` sorts the table.
fn fillGuardTable(l: *Linker, table: u32, targets: []const u64, count_name: []const u8) Error!void {
    const relocs = try l.arena.alloc(Reloc, targets.len);
    for (targets, relocs, 0..) |key, *reloc, i| reloc.* = .{
        .offset = @intCast(4 * i),
        .symbol = try l.addSymbol(.{
            .name = "",
            .kind = .defined,
            .section = @intCast(key >> 32),
            .value = @as(u32, @truncate(key)),
        }),
        .type = l.options.machine.rvaReloc(),
    };
    const encoded = try l.encodeRelocs(relocs);
    const data = try l.zeros(4 * relocs.len);
    const section = &l.sections.items[table];
    section.data = data;
    section.size = @intCast(data.len);
    section.relocs = encoded;
    const count_index = l.find(try l.mangled(count_name)) orelse return;
    const count_symbol = &l.symbols.items[count_index];
    if (count_symbol.kind == .absolute and count_symbol.object == none) count_symbol.value = relocs.len;
}

/// Whether everything in the image says which exception handlers it has.
fn hasSafeHandlers(l: *const Linker) bool {
    for (l.objects.items) |object| {
        if (!object.has_safe_handlers) return false;
    }
    return true;
}

/// Windows calls no other exception handlers of a 32-bit x86 image than those in this table. It is
/// left out if an object does not list its handlers.
fn buildHandlerTable(l: *Linker) Error!void {
    if (!l.hasSafeHandlers()) return;
    var targets: std.array_hash_map.Auto(u64, void) = .empty;
    for (l.sections.items) |section| {
        if (section.state != .guard or !std.mem.eql(u8, section.name, ".sxdata")) continue;
        const object = l.objects.items[section.object];
        var at: usize = 0;
        while (at + 4 <= section.data.len) : (at += 4) {
            const index = read32(section.data, at);
            if (index >= object.symbols.len or object.symbols[index] == none)
                return l.fail("{f}: damaged section {s}", .{ object, section.name });
            try l.addGuardTarget(&targets, object.symbols[index]);
        }
    }
    l.handler_count = targets.count();
    if (l.handler_table == none or !l.sections.items[l.handler_table].live) return;
    try l.fillGuardTable(l.handler_table, targets.keys(), "__safe_se_handler_count");
}

fn addGuardTarget(l: *Linker, targets: *std.array_hash_map.Auto(u64, void), index: u32) Error!void {
    const symbol = l.symbols.items[l.followed(index)];
    if (symbol.kind != .defined or symbol.section == none) return;
    const section = l.kept(symbol.section);
    if (!l.sections.items[section].live) return;
    try targets.put(l.arena, (@as(u64, section) << 32) | @as(u32, @intCast(symbol.value)), {});
}

/// The relocation or the number for one entry of an import table.
fn importEntry(l: *Linker, import: Import, data: []u8, offset: u32, relocs: *std.ArrayList(Reloc), hint_name: u32) Error!void {
    if (import.name == null) {
        if (l.options.machine.is64())
            write64(data, offset, (@as(u64, 1) << 63) | import.hint)
        else
            write32(data, offset, (@as(u32, 1) << 31) | import.hint);
        return;
    }
    try relocs.append(l.arena, .{
        .offset = offset,
        .symbol = hint_name,
        .type = l.options.machine.rvaReloc(),
    });
}

fn makeHintName(l: *Linker, import: Import, section_name: []const u8) Error!u32 {
    const name = import.name orelse return none;
    const data = try l.zeros(alignUp(name.len + 3, 2));
    write16(data, 0, import.hint);
    @memcpy(data[2..][0..name.len], name);
    return l.sectionSymbol(try l.makeSection(.{
        .name = section_name,
        .data = data,
        .alignment = 2,
        .live = true,
    }));
}

fn liveImports(l: *Linker, dll: u32) Error![]const Import {
    var list: std.ArrayList(Import) = .empty;
    for (l.imports.items) |import| {
        if (import.dll == dll and l.sections.items[import.slot].live) try list.append(l.arena, import);
    }
    return list.items;
}

fn buildImports(l: *Linker) Error!void {
    const arena = l.arena;
    const pointer = l.options.machine.pointerSize();
    const rva = l.options.machine.rvaReloc();
    var has_descriptor = false;
    for (l.sections.items) |section| {
        if (section.live and section.state == .active and std.mem.eql(u8, section.name, ".idata$2")) has_descriptor = true;
    }
    for (l.dlls.values(), 0..) |dll, i| {
        const dll_index: u32 = @intCast(i);
        if (dll.delayed) continue;
        const imports = try l.liveImports(dll_index);
        if (imports.len == 0) continue;
        has_descriptor = true;

        const lookup = try l.zeros(pointer * (imports.len + 1));
        var lookup_relocs: std.ArrayList(Reloc) = .empty;
        for (imports, 0..) |import, n| {
            const hint_name = try l.makeHintName(import, ".idata$6");
            try l.importEntry(import, lookup, @intCast(pointer * n), &lookup_relocs, hint_name);
            const slot_data = try l.zeros(pointer);
            var slot_relocs: std.ArrayList(Reloc) = .empty;
            try l.importEntry(import, slot_data, 0, &slot_relocs, hint_name);
            const encoded = try l.encodeRelocs(slot_relocs.items);
            l.sections.items[import.slot].data = slot_data;
            l.sections.items[import.slot].relocs = encoded;
        }
        _ = try l.makeSection(.{
            .name = ".idata$5",
            .data = try l.zeros(pointer),
            .alignment = pointer,
            .live = true,
            .group = slotGroup(dll_index, last_slot),
        });
        const lookup_symbol = try l.sectionSymbol(try l.makeSection(.{
            .name = ".idata$4",
            .data = lookup,
            .alignment = pointer,
            .relocs = lookup_relocs.items,
            .live = true,
            .group = dll_index,
        }));
        const name_symbol = try l.sectionSymbol(try l.makeSection(.{
            .name = ".idata$7",
            .data = try arena.print("{s}\x00", .{dll.name}),
            .live = true,
        }));
        const slot_symbol = try l.sectionSymbol(imports[0].slot);
        _ = try l.makeSection(.{
            .name = ".idata$2",
            .data = try l.zeros(20),
            .alignment = 4,
            .relocs = &.{
                .{ .offset = 0, .symbol = lookup_symbol, .type = rva },
                .{ .offset = 12, .symbol = name_symbol, .type = rva },
                .{ .offset = 16, .symbol = slot_symbol, .type = rva },
            },
            .live = true,
            .group = dll_index,
        });
    }
    if (has_descriptor) _ = try l.makeSection(.{
        .name = ".idata$3",
        .data = try l.zeros(20),
        .alignment = 4,
        .live = true,
    });
}

fn delayHelper(l: *const Linker) []const u8 {
    return if (l.options.machine == .x86) "___delayLoadHelper2@8" else "__delayLoadHelper2";
}

/// Libraries that are loaded at the first call of one of their functions. Until then the slot of a
/// function leads to code that calls the helper of the C runtime, which fills the slot.
fn buildDelayImports(l: *Linker) Error!void {
    const arena = l.arena;
    const machine = l.options.machine;
    const pointer = machine.pointerSize();
    const rva = machine.rvaReloc();
    var any = false;
    for (l.delay_dlls.keys()) |name| {
        if (l.dlls.contains(name)) continue;
        try l.warn("nothing is imported from {s}, which is to be loaded late", .{name});
    }
    for (l.dlls.values(), 0..) |dll, i| {
        const dll_index: u32 = @intCast(i);
        if (!dll.delayed) continue;
        const imports = try l.liveImports(dll_index);
        if (imports.len == 0) continue;
        any = true;

        const names = try l.zeros(pointer * (imports.len + 1));
        var name_relocs: std.ArrayList(Reloc) = .empty;
        for (imports, 0..) |import, n| {
            const hint_name = try l.makeHintName(import, ".rdata$~delay");
            try l.importEntry(import, names, @intCast(pointer * n), &name_relocs, hint_name);
        }
        const names_symbol = try l.sectionSymbol(try l.makeSection(.{
            .name = ".rdata$~delay",
            .data = names,
            .alignment = pointer,
            .relocs = name_relocs.items,
            .live = true,
        }));
        const dll_symbol = try l.sectionSymbol(try l.makeSection(.{
            .name = ".rdata$~delay",
            .data = try arena.print("{s}\x00", .{dll.name}),
            .live = true,
        }));
        const handle_symbol = try l.sectionSymbol(try l.makeSection(.{
            .name = ".data",
            .data = try l.zeros(pointer),
            .alignment = pointer,
            .flags = scn.initialized | scn.read | scn.write,
            .live = true,
        }));
        const slot_symbol = try l.sectionSymbol(imports[0].slot);
        const descriptor = try l.zeros(32);
        write32(descriptor, 0, 1);
        var descriptor_relocs: std.ArrayList(Reloc) = .empty;
        try descriptor_relocs.appendSlice(arena, &.{
            .{ .offset = 4, .symbol = dll_symbol, .type = rva },
            .{ .offset = 8, .symbol = handle_symbol, .type = rva },
            .{ .offset = 12, .symbol = slot_symbol, .type = rva },
            .{ .offset = 16, .symbol = names_symbol, .type = rva },
        });
        // What the slots are at the start, to put it back.
        const originals = if (l.options.delay_unload) try l.makeSection(.{
            .name = ".rdata$~delay",
            .data = try l.zeros(pointer * (imports.len + 1)),
            .alignment = pointer,
            .live = true,
        }) else none;
        if (originals != none) try descriptor_relocs.append(arena, .{
            .offset = 24,
            .symbol = try l.sectionSymbol(originals),
            .type = rva,
        });
        const descriptor_symbol = try l.sectionSymbol(try l.makeSection(.{
            .name = ".didat$2",
            .data = descriptor,
            .alignment = 4,
            .flags = scn.initialized | scn.read | scn.write,
            .relocs = descriptor_relocs.items,
            .live = true,
            .group = dll_index,
        }));
        const loader = try l.makeDelayLoader(descriptor_symbol);
        var original_relocs: std.ArrayList(Reloc) = .empty;
        for (imports, 0..) |import, n| {
            const slot = try l.sectionSymbol(import.slot);
            const thunk = try l.sectionSymbol(try l.makeDelayThunk(slot, loader));
            try original_relocs.append(arena, .{ .offset = @intCast(pointer * n), .symbol = thunk, .type = machine.addrReloc() });
            const encoded = try l.encodeRelocs(&.{
                .{ .offset = 0, .symbol = thunk, .type = machine.addrReloc() },
            });
            l.sections.items[import.slot].relocs = encoded;
        }
        if (originals != none) {
            const encoded = try l.encodeRelocs(original_relocs.items);
            l.sections.items[originals].relocs = encoded;
        }
        _ = try l.makeSection(.{
            .name = ".didat$5",
            .data = try l.zeros(pointer),
            .alignment = pointer,
            .flags = scn.initialized | scn.read | scn.write,
            .live = true,
            .group = slotGroup(dll_index, last_slot),
        });
    }
    if (any) _ = try l.makeSection(.{
        .name = ".didat$3",
        .data = try l.zeros(32),
        .alignment = 4,
        .flags = scn.initialized | scn.read | scn.write,
        .live = true,
    });
}

/// Passes the address of the slot to the loader of the library.
fn makeDelayThunk(l: *Linker, slot: u32, loader: u32) Error!u32 {
    // lea rax, [slot]; jmp loader
    const amd64_code = [_]u8{ 0x48, 0x8d, 0x05, 0, 0, 0, 0, 0xe9, 0, 0, 0, 0 };
    const amd64_relocs = [_]Reloc{
        .{ .offset = 3, .symbol = slot, .type = 4 },
        .{ .offset = 8, .symbol = loader, .type = 4 },
    };
    // mov eax, slot; jmp loader
    const x86_code = [_]u8{ 0xb8, 0, 0, 0, 0, 0xe9, 0, 0, 0, 0 };
    const x86_relocs = [_]Reloc{
        .{ .offset = 1, .symbol = slot, .type = 6 },
        .{ .offset = 6, .symbol = loader, .type = 0x14 },
    };
    // adrp x17, slot; add x17, x17, slot; b loader
    const arm_code = [_]u8{ 0x11, 0, 0, 0x90, 0x31, 0x02, 0, 0x91, 0, 0, 0, 0x14 };
    const arm_relocs = [_]Reloc{
        .{ .offset = 0, .symbol = slot, .type = 4 },
        .{ .offset = 4, .symbol = slot, .type = 6 },
        .{ .offset = 8, .symbol = loader, .type = 3 },
    };
    const code: []const u8 = switch (l.options.machine) {
        .x86_64 => &amd64_code,
        .x86 => &x86_code,
        .aarch64 => &arm_code,
    };
    const relocs: []const Reloc = switch (l.options.machine) {
        .x86_64 => &amd64_relocs,
        .x86 => &x86_relocs,
        .aarch64 => &arm_relocs,
    };
    return l.makeSection(.{
        .name = ".text$~import",
        .data = code,
        .alignment = 4,
        .flags = scn.code | scn.execute | scn.read,
        .relocs = relocs,
        .live = true,
    });
}

/// Saves the arguments of the function that was called, calls the helper, and goes on to the
/// function. Returns a symbol.
fn makeDelayLoader(l: *Linker, descriptor: u32) Error!u32 {
    const helper = try l.global(l.delayHelper());
    const amd64_code = [_]u8{
        0x51, // push rcx
        0x52, // push rdx
        0x41, 0x50, // push r8
        0x41, 0x51, // push r9
        0x48, 0x83, 0xec, 0x68, // sub rsp, 0x68: room for the callee, and 4 vectors
        0x66, 0x0f, 0x7f, 0x44, 0x24, 0x20, // movdqa [rsp + 0x20], xmm0
        0x66, 0x0f, 0x7f, 0x4c, 0x24, 0x30, // movdqa [rsp + 0x30], xmm1
        0x66, 0x0f, 0x7f, 0x54, 0x24, 0x40, // movdqa [rsp + 0x40], xmm2
        0x66, 0x0f, 0x7f, 0x5c, 0x24, 0x50, // movdqa [rsp + 0x50], xmm3
        0x48, 0x8b, 0xd0, // mov rdx, rax
        0x48, 0x8d, 0x0d, 0, 0, 0, 0, // lea rcx, [descriptor]
        0xe8, 0, 0, 0, 0, // call helper
        0x66, 0x0f, 0x6f, 0x44, 0x24, 0x20, // movdqa xmm0, [rsp + 0x20]
        0x66, 0x0f, 0x6f, 0x4c, 0x24, 0x30, // movdqa xmm1, [rsp + 0x30]
        0x66, 0x0f, 0x6f, 0x54, 0x24, 0x40, // movdqa xmm2, [rsp + 0x40]
        0x66, 0x0f, 0x6f, 0x5c, 0x24, 0x50, // movdqa xmm3, [rsp + 0x50]
        0x48, 0x83, 0xc4, 0x68, // add rsp, 0x68
        0x41, 0x59, // pop r9
        0x41, 0x58, // pop r8
        0x5a, // pop rdx
        0x59, // pop rcx
        0xff, 0xe0, // jmp rax
    };
    const amd64_relocs = [_]Reloc{
        .{ .offset = 40, .symbol = descriptor, .type = 4 },
        .{ .offset = 45, .symbol = helper, .type = 4 },
    };
    // push ecx; push edx; push eax; push descriptor; call helper; pop edx; pop ecx; jmp eax
    const x86_code = [_]u8{ 0x51, 0x52, 0x50, 0x68, 0, 0, 0, 0, 0xe8, 0, 0, 0, 0, 0x5a, 0x59, 0xff, 0xe0 };
    const x86_relocs = [_]Reloc{
        .{ .offset = 4, .symbol = descriptor, .type = 6 },
        .{ .offset = 9, .symbol = helper, .type = 0x14 },
    };
    const arm_words = [_]u32{
        armPair(.x_before, 29, 30, -208), // stp x29, x30, [sp, #-208]!
        0x910003fd, // mov x29, sp
        armPair(.x_store, 0, 1, 16),
        armPair(.x_store, 2, 3, 32),
        armPair(.x_store, 4, 5, 48),
        armPair(.x_store, 6, 7, 64),
        armPair(.q_store, 0, 1, 80),
        armPair(.q_store, 2, 3, 112),
        armPair(.q_store, 4, 5, 144),
        armPair(.q_store, 6, 7, 176),
        0xaa1103e1, // mov x1, x17
        0x90000000, // adrp x0, descriptor
        0x91000000, // add x0, x0, descriptor
        0x94000000, // bl helper
        0xaa0003f0, // mov x16, x0
        armPair(.q_load, 6, 7, 176),
        armPair(.q_load, 4, 5, 144),
        armPair(.q_load, 2, 3, 112),
        armPair(.q_load, 0, 1, 80),
        armPair(.x_load, 6, 7, 64),
        armPair(.x_load, 4, 5, 48),
        armPair(.x_load, 2, 3, 32),
        armPair(.x_load, 0, 1, 16),
        armPair(.x_after, 29, 30, 208), // ldp x29, x30, [sp], #208
        0xd61f0200, // br x16
    };
    const arm_relocs = [_]Reloc{
        .{ .offset = 44, .symbol = descriptor, .type = 4 },
        .{ .offset = 48, .symbol = descriptor, .type = 6 },
        .{ .offset = 52, .symbol = helper, .type = 3 },
    };
    var arm_code: [4 * arm_words.len]u8 = undefined;
    for (arm_words, 0..) |word, i| write32(&arm_code, 4 * i, word);

    const code: []const u8 = switch (l.options.machine) {
        .x86_64 => &amd64_code,
        .x86 => &x86_code,
        .aarch64 => &arm_code,
    };
    const relocs: []const Reloc = switch (l.options.machine) {
        .x86_64 => &amd64_relocs,
        .x86 => &x86_relocs,
        .aarch64 => &arm_relocs,
    };
    const symbol = try l.sectionSymbol(try l.makeSection(.{
        .name = ".text$~import",
        .data = code,
        .alignment = 16,
        .flags = scn.code | scn.execute | scn.read,
        .relocs = relocs,
        .live = true,
    }));

    // The helper reports a missing library with an exception, which has to get past this function.
    const amd64_unwind = [_]u8{
        0x01, 10, 5, 0, // version, size of the prologue, number of codes, no frame register
        10, (12 << 4) | 2, // at 10: 0x68 bytes allocated
        6, 9 << 4, // at 6: r9 pushed
        4, 8 << 4, // at 4: r8 pushed
        2, 2 << 4, // at 2: rdx pushed
        1, 1 << 4, // at 1: rcx pushed
        0, 0,
    };
    // The length of the function in words, 3 words of codes, no epilogue. The codes go backwards:
    // 8 stores without a meaning for unwinding, mov x29, sp, stp x29, x30, [sp, #-208]!, end.
    var arm_unwind = [_]u8{
        0, 0, 0, 0, 0xe3, 0xe3, 0xe3, 0xe3, 0xe3, 0xe3, 0xe3, 0xe3, 0xe1, 0x99, 0xe4, 0xe3,
    };
    write32(&arm_unwind, 0, @as(u32, arm_words.len) | (3 << 27));
    const unwind: []const u8 = switch (l.options.machine) {
        .x86_64 => &amd64_unwind,
        .aarch64 => &arm_unwind,
        .x86 => return symbol,
    };
    const unwind_symbol = try l.sectionSymbol(try l.makeSection(.{
        .name = ".xdata",
        .data = unwind,
        .alignment = 4,
        .live = true,
    }));
    const rva = l.options.machine.rvaReloc();
    if (l.options.machine == .x86_64) {
        const entry = try l.zeros(12);
        write32(entry, 4, amd64_code.len);
        _ = try l.makeSection(.{
            .name = ".pdata",
            .data = entry,
            .alignment = 4,
            .relocs = &.{
                .{ .offset = 0, .symbol = symbol, .type = rva },
                .{ .offset = 4, .symbol = symbol, .type = rva },
                .{ .offset = 8, .symbol = unwind_symbol, .type = rva },
            },
            .live = true,
        });
    } else {
        _ = try l.makeSection(.{
            .name = ".pdata",
            .data = try l.zeros(8),
            .alignment = 4,
            .relocs = &.{
                .{ .offset = 0, .symbol = symbol, .type = rva },
                .{ .offset = 4, .symbol = unwind_symbol, .type = rva },
            },
            .live = true,
        });
    }
    return symbol;
}

const ArmPair = enum { x_before, x_after, x_store, x_load, q_store, q_load };

/// The instructions that load or store two registers relative to sp.
fn armPair(kind: ArmPair, first: u32, second: u32, offset: i32) u32 {
    const base: u32 = switch (kind) {
        .x_before => 0xa9800000,
        .x_after => 0xa8c00000,
        .x_store => 0xa9000000,
        .x_load => 0xa9400000,
        .q_store => 0xad000000,
        .q_load => 0xad400000,
    };
    const scale: i32 = switch (kind) {
        .q_store, .q_load => 16,
        else => 8,
    };
    const scaled: u32 = @bitCast(@divExact(offset, scale));
    return base | ((scaled & 0x7f) << 15) | (second << 10) | (31 << 5) | first;
}

fn exportLessThan(_: void, a: Export, b: Export) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// Sorts `exports` by name, gives everything a number and builds the table.
fn buildExports(l: *Linker) Error!void {
    if (l.exports.items.len == 0) return;
    const arena = l.arena;
    if (l.options.kill_at) for (l.exports.items) |*e| {
        if (e.name[0] == '?') continue;
        e.name = decorate.undecorate(if (e.name[0] == '@') e.name else try arena.print("_{s}", .{e.name}));
    };
    std.mem.sort(Export, l.exports.items, {}, exportLessThan);

    // The same export can come from an object and from a definition file.
    var count: usize = 0;
    for (l.exports.items) |e| {
        if (count > 0 and std.mem.eql(u8, l.exports.items[count - 1].name, e.name)) {
            const previous = &l.exports.items[count - 1];
            const same_forward = if (previous.forward) |a|
                (if (e.forward) |b| std.mem.eql(u8, a, b) else false)
            else
                e.forward == null;
            if (!same_forward or !std.mem.eql(u8, previous.symbol, e.symbol) or
                (previous.ordinal != 0 and e.ordinal != 0 and previous.ordinal != e.ordinal))
            {
                try l.fail("{s} is exported in two different ways", .{e.name});
                continue;
            }
            previous.ordinal = @max(previous.ordinal, e.ordinal);
            previous.no_name = previous.no_name or e.no_name;
            previous.data = previous.data or e.data;
            previous.constant = previous.constant or e.constant;
            previous.private = previous.private or e.private;
            previous.import_name = previous.import_name orelse e.import_name;
            continue;
        }
        l.exports.items[count] = e;
        count += 1;
    }
    l.exports.items.len = count;

    var used: std.hash_map.Auto(u16, []const u8) = .empty;
    var first: u32 = none;
    var last: u32 = 0;
    for (l.exports.items) |e| {
        if (e.ordinal == 0) continue;
        const gop = try used.getOrPut(arena, e.ordinal);
        if (gop.found_existing) {
            try l.fail("{s} and {s} are exported with the same number {d}", .{ gop.value_ptr.*, e.name, e.ordinal });
            continue;
        }
        gop.value_ptr.* = e.name;
        first = @min(first, e.ordinal);
        last = @max(last, e.ordinal);
    }
    if (first == none) first = 1;
    for (l.exports.items) |e| if (e.no_name and e.ordinal == 0) try l.fail("{s} is exported without a name and without a number", .{e.name});
    for (l.exports.items) |*e| {
        if (e.ordinal != 0) continue;
        last += 1;
        if (last > 0xffff) return l.fail("more than 65535 exports", .{});
        e.ordinal = @intCast(last);
    }

    const functions: usize = last - first + 1;
    var names: usize = 0;
    var strings: usize = l.options.name.len + 1;
    for (l.exports.items) |e| {
        if (!e.no_name) {
            names += 1;
            strings += e.name.len + 1;
        }
        if (e.forward) |forward| strings += forward.len + 1;
    }
    const functions_at: usize = 40;
    const names_at = functions_at + (4 * functions);
    const ordinals_at = names_at + (4 * names);
    const strings_at = ordinals_at + (2 * names);
    const data = try l.zeros(strings_at + strings);

    const rva = l.options.machine.rvaReloc();
    const section = try l.makeSection(.{ .name = ".edata", .alignment = 4, .live = true });
    const self = try l.sectionSymbol(section);
    var relocs: std.ArrayList(Reloc) = .empty;
    var string_at = strings_at;
    const addString = struct {
        fn add(bytes: []u8, at: *usize, text: []const u8) u32 {
            const start = at.*;
            @memcpy(bytes[start..][0..text.len], text);
            at.* += text.len + 1;
            return @intCast(start);
        }
    }.add;

    write32(data, 12, addString(data, &string_at, l.options.name));
    write32(data, 16, first);
    write32(data, 20, @intCast(functions));
    write32(data, 24, @intCast(names));
    write32(data, 28, @intCast(functions_at));
    write32(data, 32, @intCast(names_at));
    write32(data, 36, @intCast(ordinals_at));
    try relocs.append(arena, .{ .offset = 12, .symbol = self, .type = rva });
    try relocs.append(arena, .{ .offset = 28, .symbol = self, .type = rva });
    if (names > 0) {
        try relocs.append(arena, .{ .offset = 32, .symbol = self, .type = rva });
        try relocs.append(arena, .{ .offset = 36, .symbol = self, .type = rva });
    }
    var name_index: usize = 0;
    for (l.exports.items) |e| {
        const slot: u32 = @intCast(functions_at + (4 * (e.ordinal - first)));
        if (e.forward) |forward| {
            write32(data, slot, addString(data, &string_at, forward));
            try relocs.append(arena, .{ .offset = slot, .symbol = self, .type = rva });
        } else {
            try relocs.append(arena, .{ .offset = slot, .symbol = try l.global(e.symbol), .type = rva });
        }
        if (e.no_name) continue;
        const name_slot: u32 = @intCast(names_at + (4 * name_index));
        write32(data, name_slot, addString(data, &string_at, e.name));
        try relocs.append(arena, .{ .offset = name_slot, .symbol = self, .type = rva });
        write16(data, ordinals_at + (2 * name_index), @intCast(e.ordinal - first));
        name_index += 1;
    }
    const encoded = try l.encodeRelocs(relocs.items);
    l.sections.items[section].data = data;
    l.sections.items[section].size = @intCast(data.len);
    l.sections.items[section].relocs = encoded;
}

pub fn buildResources(l: *Linker) Error!void {
    // Objects have resources that other tools converted already. The sections of one are used as they
    // are; several, or some with `.res` files, are taken apart and put together again.
    var objects: std.array_hash_map.Auto(u32, void) = .empty;
    for (l.sections.items) |section| {
        if (isResourceSection(section)) try objects.put(l.arena, section.object, {});
    }
    if (objects.count() > 1 or l.resource_list.items.len > 0) {
        for (objects.keys()) |object| try l.takeResources(object);
    }
    if (l.resource_list.items.len == 0) return;

    const built = resources.build(l.arena, l.resource_list.items) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DuplicateResource => {
            for (l.resource_list.items[1..], 0..) |b, i| {
                const a = l.resource_list.items[i];
                if (a.type.order(b.type) != .eq or a.name.order(b.name) != .eq or a.language != b.language) continue;
                try l.fail("two resources of type {s}, name {s} and language 0x{x}", .{
                    try l.describeResource(a.type), try l.describeResource(a.name), a.language,
                });
            }
            return;
        },
        error.ResourcesTooLarge => return l.fail("the resources are too large", .{}),
        error.InvalidResource => return l.fail("damaged resources", .{}),
    };
    const section = try l.makeSection(.{
        .name = ".rsrc",
        .data = built.bytes,
        .alignment = 8,
        .live = true,
    });
    const self = try l.sectionSymbol(section);
    const relocs = try l.arena.alloc(Reloc, built.fixups.len);
    for (relocs, built.fixups) |*reloc, offset| reloc.* = .{
        .offset = offset,
        .symbol = self,
        .type = l.options.machine.rvaReloc(),
    };
    const encoded = try l.encodeRelocs(relocs);
    l.sections.items[section].relocs = encoded;
}

fn isResourceSection(section: Section) bool {
    return section.live and section.state == .active and std.mem.eql(u8, baseName(section.name), ".rsrc");
}

/// Moves the resources of an object to `resource_list`.
fn takeResources(l: *Linker, object_index: u32) Error!void {
    const object = l.objects.items[object_index];
    const sections = l.sections.items[object.first_section..][0..object.section_count];
    // `.rsrc$01` has the directory and `.rsrc$02` the data. Some tools have both in `.rsrc`.
    var tree: ?Section = null;
    for (sections) |*section| {
        if (!isResourceSection(section.*)) continue;
        if (tree == null or std.mem.lessThan(u8, section.name, tree.?.name)) tree = section.*;
        section.live = false;
    }
    const directory_section = tree orelse return;

    // Where the addresses of the resources in the directory lead to.
    var targets: resources.Targets = .empty;
    for (0..relocCount(directory_section)) |i| {
        const reloc = relocAt(directory_section, i);
        const symbol = l.symbols.items[l.relocSymbol(directory_section, reloc)];
        if (reloc.type != l.options.machine.rvaReloc() or symbol.kind != .defined or symbol.section == none or
            @as(u64, reloc.offset) + 4 > directory_section.data.len)
        {
            return l.fail("{f}: section {s} has other relocations than those of resources", .{
                object, directory_section.name,
            });
        }
        const data = l.sections.items[symbol.section].data;
        const start = symbol.value + read32(directory_section.data, reloc.offset);
        if (start > data.len) return l.fail("{f}: damaged resources", .{object});
        try targets.put(l.arena, reloc.offset, data[@intCast(start)..]);
    }
    resources.parseTree(l.arena, directory_section.data, &targets, &l.resource_list) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return l.fail("{f}: damaged resources", .{object}),
    };
}

fn describeResource(l: *Linker, id: resources.Id) Error![]const u8 {
    switch (id) {
        .number => |number| return l.arena.print("{d}", .{number}),
        .name => |name| {
            const text = try l.arena.alloc(u8, name.len / 2);
            for (text, 0..) |*byte, i| {
                const unit = read16(name, 2 * i);
                byte.* = if (unit >= 0x20 and unit < 0x7f) @intCast(unit) else '?';
            }
            return text;
        },
    }
}

/// The manifest that belongs next to the image, for objects that depend on other assemblies. Null
/// if there are none, or if the image has a manifest of its own.
pub fn sideBySideManifest(l: *Linker) Error!?[]const u8 {
    switch (l.options.manifest.kind) {
        .no, .embedded => return null,
        .needed => if (l.manifest_dependencies.count() == 0) return null,
        .file => {},
    }
    for (l.resource_list.items) |resource| {
        if (resource.type == .number and resource.type.number == resources.manifest_type) return null;
    }
    return try l.manifestText();
}

/// `/MANIFEST:EMBED`: a resource with what would be in the file next to the image.
fn addManifest(l: *Linker) Error!void {
    if (l.options.manifest.kind != .embedded) return;
    try l.resource_list.append(l.arena, .{
        .type = .{ .number = resources.manifest_type },
        .name = .{ .number = l.options.manifest.id orelse if (l.options.is_dll) 2 else 1 },
        .language = 0x409,
        .data = try l.manifestText(),
    });
}

fn manifestText(l: *Linker) Error![]const u8 {
    const arena = l.arena;
    // Every element says its namespace, because the manifest of the user can have a prefix for it.
    var parts: std.ArrayList(u8) = .empty;
    const input = l.options.manifest.input;
    const has_level = if (input) |text| std.mem.find(u8, text, "requestedExecutionLevel") != null else false;
    if (l.options.manifest.execution_level) |level| if (!has_level) {
        try parts.appendSlice(arena,
            \\  <trustInfo xmlns="urn:schemas-microsoft-com:asm.v3">
            \\    <security>
            \\      <requestedPrivileges>
            \\        <requestedExecutionLevel 
        );
        try parts.appendSlice(arena, level);
        try parts.appendSlice(arena,
            \\/>
            \\      </requestedPrivileges>
            \\    </security>
            \\  </trustInfo>
            \\
        );
    };
    for (l.manifest_dependencies.keys()) |dependency| {
        try parts.appendSlice(arena, "  <dependency xmlns=\"urn:schemas-microsoft-com:asm.v1\">\n    <dependentAssembly>\n      <assemblyIdentity ");
        try parts.appendSlice(arena, dependency);
        try parts.appendSlice(arena, "/>\n    </dependentAssembly>\n  </dependency>\n");
    }
    const text = input orelse
        \\<?xml version="1.0" standalone="yes"?>
        \\<assembly xmlns="urn:schemas-microsoft-com:asm.v1" manifestVersion="1.0">
        \\</assembly>
        \\
    ;
    // The last end tag is that of `assembly`, with or without a prefix.
    const end = std.mem.findLast(u8, text, "</") orelse
        return l.failNow("the manifest file has no element assembly", .{});
    const tail = std.mem.trimEnd(u8, text[end + 2 ..], " \t\r\n>");
    if (!std.mem.eql(u8, tail, "assembly") and !std.mem.endsWith(u8, tail, ":assembly"))
        return l.failNow("the manifest file does not end with the element assembly", .{});
    return std.mem.concat(arena, u8, &.{ text[0..end], parts.items, text[end..] });
}

const debug_type_ex_dll = 20;
const debug_type_codeview = 2;
const debug_type_repro = 16;

fn hasCodeviewRecord(l: *const Linker) bool {
    return l.options.pdb_path != null or l.options.build_id;
}

fn debugEntryCount(l: *const Linker) u32 {
    return @as(u32, @intFromBool(l.hasCodeviewRecord())) + @intFromBool(l.options.reproducible) +
        @intFromBool(l.options.cet_compatible);
}

/// `writeImage` fills in what depends on the rest of the image. The record for debuggers comes first.
fn buildDebugDirectory(l: *Linker) Error!void {
    const arena = l.arena;
    const count = l.debugEntryCount();
    if (count == 0) return;
    var data: std.ArrayList(u8) = .empty;
    try data.appendNTimes(arena, 0, 28 * count);
    var relocs: std.ArrayList(Reloc) = .empty;
    l.debug_section = try l.makeSection(.{ .name = ".rdata$~debug", .alignment = 4, .live = true });
    const self = try l.sectionSymbol(l.debug_section);
    const rva = l.options.machine.rvaReloc();
    var at: u32 = 0;
    if (l.hasCodeviewRecord()) {
        const path = l.options.pdb_path orelse "";
        const start: u32 = @intCast(data.items.len);
        try data.appendSlice(arena, "RSDS");
        try data.appendNTimes(arena, 0, 16);
        try data.appendSlice(arena, &.{ 1, 0, 0, 0 });
        try data.appendSlice(arena, path);
        try data.append(arena, 0);
        write32(data.items, at + 12, debug_type_codeview);
        write32(data.items, at + 16, @intCast(data.items.len - start));
        write32(data.items, at + 20, start);
        try relocs.append(arena, .{ .offset = at + 20, .symbol = self, .type = rva });
        at += 28;
    }
    if (l.options.reproducible) {
        write32(data.items, at + 12, debug_type_repro);
        at += 28;
    }
    if (l.options.cet_compatible) {
        while (data.items.len % 4 != 0) try data.append(arena, 0);
        const start: u32 = @intCast(data.items.len);
        try data.appendSlice(arena, &.{ 1, 0, 0, 0 });
        write32(data.items, at + 12, debug_type_ex_dll);
        write32(data.items, at + 16, 4);
        write32(data.items, at + 20, start);
        try relocs.append(arena, .{ .offset = at + 20, .symbol = self, .type = rva });
    }
    const encoded = try l.encodeRelocs(relocs.items);
    const section = &l.sections.items[l.debug_section];
    section.data = data.items;
    section.size = @intCast(data.items.len);
    section.relocs = encoded;
}

// Layout.

/// The section of the image that an input section goes to, before any merges.
fn baseName(name: []const u8) []const u8 {
    // `.ctors.65535`: the number is a priority.
    if (std.mem.startsWith(u8, name, ".ctors.") or std.mem.startsWith(u8, name, ".dtors.")) return name[0..6];
    const end = std.mem.findScalar(u8, name, '$') orelse return name;
    return if (end == 0) name else name[0..end];
}

const Order = struct {
    linker: *const Linker,

    fn lessThan(order: Order, a_index: u32, b_index: u32) bool {
        const l = order.linker;
        const a = &l.sections.items[a_index];
        const b = &l.sections.items[b_index];
        // All names here have the same start, so this compares what comes after it.
        switch (std.mem.order(u8, a.name, b.name)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        if (a.order != b.order) return a.order < b.order;
        if (a.group != b.group) return a.group < b.group;
        if (a.group == gnu_import_group) {
            // The first and the last object of such a library are named to sort like that.
            const a_object = &l.objects.items[a.object];
            const b_object = &l.objects.items[b.object];
            switch (std.mem.order(u8, a_object.path, b_object.path)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            switch (std.mem.order(u8, a_object.member, b_object.member)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
        }
        return a_index < b_index;
    }
};

fn isZeroFilled(section: Section) bool {
    // The loader copies the initial values of thread-local variables from the file.
    return section.data.len == 0 and section.flags & scn.uninitialized != 0 and !isTlsName(section.name);
}

/// Attributes of sections whose meaning is known, whatever the inputs say.
fn knownFlags(name: []const u8) ?u32 {
    const read_only = scn.initialized | scn.read;
    const Known = struct { []const u8, u32 };
    for ([_]Known{
        .{ ".text", scn.code | scn.execute | scn.read },
        .{ ".data", scn.initialized | scn.read | scn.write },
        .{ ".bss", scn.uninitialized | scn.read | scn.write },
        .{ ".tls", scn.initialized | scn.read | scn.write },
        .{ ".didat", scn.initialized | scn.read | scn.write },
        .{ ".CRT", read_only },
        .{ ".ctors", read_only },
        .{ ".dtors", read_only },
        .{ ".idata", read_only },
        .{ ".edata", read_only },
        .{ ".pdata", read_only },
        .{ ".xdata", read_only },
        .{ ".rsrc", read_only },
    }) |known| {
        if (std.mem.eql(u8, name, known[0])) return known[1];
    }
    return null;
}

const default_merges = [_][2][]const u8{
    .{ ".bss", ".data" },
    .{ ".didat", ".data" },
    .{ ".CRT", ".rdata" },
    .{ ".ctors", ".rdata" },
    .{ ".dtors", ".rdata" },
    .{ ".idata", ".rdata" },
    .{ ".edata", ".rdata" },
    .{ ".xdata", ".rdata" },
    .{ ".00cfg", ".rdata" },
};

fn mergedName(l: *Linker, name: []const u8) Error![]const u8 {
    var at = name;
    for (0..32) |_| {
        const next = l.merges.get(at) orelse return at;
        if (std.mem.eql(u8, next, at)) return at;
        at = next;
    }
    try l.fail("section {s} is merged into itself", .{name});
    return name;
}

fn outputRank(output: Output) u32 {
    const names = [_][]const u8{ ".text", ".rdata", ".data", ".pdata", ".tls" };
    for (names, 0..) |name, i| {
        if (std.mem.eql(u8, output.name, name)) return @intCast(2 * i);
    }
    if (std.mem.eql(u8, output.name, ".rsrc")) return 100;
    if (output.flags & scn.discardable != 0) return 101;
    if (output.flags & scn.execute != 0) return 1;
    return if (output.flags & scn.write != 0) 5 else 3;
}

fn outputLessThan(_: void, a: Output, b: Output) bool {
    return outputRank(a) < outputRank(b);
}

/// Sorts the sections into those of the image and gives everything an address.
fn layout(l: *Linker) Error!void {
    const arena = l.arena;
    for (default_merges) |pair| {
        const gop = try l.merges.getOrPut(arena, pair[0]);
        if (!gop.found_existing) gop.value_ptr.* = pair[1];
    }

    // By their own names first, so that sections of one name stay together after a merge.
    var parts: std.array_hash_map.String(Output) = .empty;
    for (l.sections.items, 0..) |section, i| {
        if (!section.live or section.state != .active) continue;
        const name = baseName(section.name);
        const gop = try parts.getOrPut(arena, name);
        const flags = section.flags & scn.kept;
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .name = name, .flags = flags };
        } else {
            const both = gop.value_ptr.flags & flags & scn.discardable;
            gop.value_ptr.flags = ((gop.value_ptr.flags | flags) & ~scn.discardable) | both;
        }
        try gop.value_ptr.sections.append(arena, @intCast(i));
    }

    var outputs: std.array_hash_map.String(Output) = .empty;
    for (parts.values()) |*part| {
        std.mem.sort(u32, part.sections.items, Order{ .linker = l }, Order.lessThan);
        if (std.mem.eql(u8, try l.mergedName(part.name), part.name)) try outputs.put(arena, part.name, part.*);
    }
    for (parts.values()) |part| {
        const name = try l.mergedName(part.name);
        if (std.mem.eql(u8, name, part.name)) continue;
        const gop = try outputs.getOrPut(arena, name);
        if (!gop.found_existing) {
            gop.value_ptr.* = part;
            gop.value_ptr.name = name;
            if (knownFlags(part.name)) |flags| gop.value_ptr.flags = flags;
            if (gop.value_ptr.flags & (scn.code | scn.execute) == 0)
                gop.value_ptr.flags |= scn.initialized;
        } else {
            try gop.value_ptr.sections.appendSlice(arena, part.sections.items);
        }
    }
    try l.check();

    const list = outputs.values();
    for (list) |*output| {
        if (knownFlags(output.name)) |flags| output.flags = flags;
        if (l.section_flags.get(output.name)) |flags| {
            output.flags = (output.flags & (scn.code | scn.initialized | scn.uninitialized)) | flags;
        }
        if (output.flags & scn.initialized != 0) output.flags &= ~scn.uninitialized;
        // What the file has comes before what it does not have.
        var zero: std.ArrayList(u32) = .empty;
        var count: usize = 0;
        for (output.sections.items) |section| {
            if (isZeroFilled(l.sections.items[section])) {
                try zero.append(arena, section);
            } else {
                output.sections.items[count] = section;
                count += 1;
            }
        }
        @memcpy(output.sections.items[count..], zero.items);
    }
    std.mem.sort(Output, list, {}, outputLessThan);

    try l.assignAddresses(list);
    try l.check();
    if (l.options.machine == .aarch64 and l.image_size >= l.options.branch_reach / 2 and try l.addThunks(list)) {
        l.outputs.clearRetainingCapacity();
        try l.assignAddresses(list);
        try l.check();
    }
    if (l.outputs.items.len + 1 > max_outputs)
        return l.fail("the image has {d} sections, more than Windows loads", .{l.outputs.items.len + 1});

    var offset: u64 = l.headers_size;
    for (l.outputs.items) |*output| {
        output.file_offset = if (output.file_size == 0) 0 else @intCast(offset);
        offset += output.file_size;
    }
}

fn assignAddresses(l: *Linker, list: []const Output) Error!void {
    const arena = l.arena;
    const section_alignment = l.options.section_alignment;
    const file_alignment = l.options.file_alignment;
    const is_flat = section_alignment < page_size;
    // One more for `.reloc`.
    const headers = l.options.dos_stub.len + 4 + 20 + l.optionalHeaderSize() + (40 * (list.len + 1));
    l.headers_size = @intCast(alignUp(headers, file_alignment));
    const start = alignUp(headers, section_alignment);
    var rva: u64 = start;
    for (list) |output| {
        var alignment: u64 = section_alignment;
        for (output.sections.items) |section| alignment = @max(alignment, l.sections.items[section].alignment);
        const address = alignUp(rva, alignment);
        if (address != rva and l.outputs.items.len > 0) {
            // Windows wants no gaps between sections.
            const previous = &l.outputs.items[l.outputs.items.len - 1];
            previous.virtual_size = @intCast(address - previous.rva);
            if (is_flat) previous.file_size = @intCast(previous.virtual_size);
        } else if (address != rva) {
            return l.fail("the first section needs an alignment of {d}, which is not supported", .{alignment});
        }

        const number: u32 = @intCast(l.outputs.items.len);
        var size: u64 = 0;
        var file_size: u64 = 0;
        for (output.sections.items) |index| {
            const section = &l.sections.items[index];
            if (l.options.function_pad > 0 and section.flags & scn.execute != 0 and section.size > 0 and section.object != none)
                size += l.options.function_pad;
            size = alignUp(size, section.alignment);
            if (address + size > 0x7fff_0000) return l.fail("the image is larger than 2 GB", .{});
            section.rva = @intCast(address + size);
            section.output = number;
            size += section.size;
            if (!isZeroFilled(section.*)) file_size = size;
        }
        if (address + size > 0x7fff_0000) return l.fail("the image is larger than 2 GB", .{});
        if (size == 0) {
            // Nothing in it, but there can be symbols. Any address will do for them.
            for (output.sections.items) |index| {
                l.sections.items[index].rva = @intCast(start);
                l.sections.items[index].output = 0;
            }
            continue;
        }
        var placed = output;
        placed.rva = @intCast(address);
        placed.virtual_size = @intCast(size);
        placed.file_size = @intCast(alignUp(if (is_flat) size else file_size, file_alignment));
        try l.outputs.append(arena, placed);
        rva = alignUp(address + size, section_alignment);
    }
    l.image_size = @intCast(rva);
}

/// A detour to `symbol` for the branches of some sections that are next to each other.
const Thunk = struct {
    /// Index in the list of outputs, not in `outputs`.
    output: u32,
    group: u32,
    symbol: u32,
};

fn thunkKey(section: u32, reloc: usize) u64 {
    return (@as(u64, section) << 32) | reloc;
}

/// Splits the sections of an output into groups that a branch crosses easily.
const ThunkGroups = struct {
    size: u32,
    start: ?u32 = null,
    number: u32 = 0,

    fn of(groups: *ThunkGroups, section: *const Section) u32 {
        const start = groups.start orelse section.rva;
        if (section.rva + section.size - start > groups.size and start != section.rva) {
            groups.number += 1;
            groups.start = section.rva;
        } else groups.start = start;
        return groups.number;
    }
};

/// A call of ARM64 reaches 128 MB. For calls that go further, code is added behind each group of
/// sections that jumps to any address. Needs the addresses of everything as they are without that
/// code, and returns whether they have to be assigned again.
fn addThunks(l: *Linker, list: []Output) Error!bool {
    const arena = l.arena;
    const reach = l.options.branch_reach;
    const group_size = reach / 2;
    const thunk_size = 12;

    const Use = struct { key: u64, thunk: u32 };
    var wanted: std.array_hash_map.Auto(Thunk, void) = .empty;
    var uses: std.ArrayList(Use) = .empty;
    // How much further away things can be after the new code is there.
    var margin = reach / 64;
    while (true) : (margin *= 2) {
        wanted.clearRetainingCapacity();
        uses.clearRetainingCapacity();
        var added: u64 = 0;
        for (list, 0..) |output, number| {
            if (output.flags & scn.execute == 0) continue;
            var groups: ThunkGroups = .{ .size = group_size };
            var alignment: u32 = 1;
            for (output.sections.items) |index| {
                const section = &l.sections.items[index];
                if (section.size == 0) continue;
                alignment = @max(alignment, section.alignment);
                const group = groups.of(section);
                for (0..relocCount(section.*)) |i| {
                    const reloc = relocAt(section.*, i);
                    if (reloc.type != 3 or @as(u64, reloc.offset) + 4 > section.data.len) continue;
                    // One with an offset from its symbol is not made by any compiler.
                    if (read32(section.data, reloc.offset) & 0x03ff_ffff != 0) continue;
                    const symbol = l.relocSymbol(section.*, reloc);
                    if (l.symbols.items[symbol].kind != .defined) continue;
                    const from: i64 = section.rva + reloc.offset;
                    const distance = @abs(@as(i64, l.symbolRva(symbol)) - from);
                    if (distance + margin < reach) continue;
                    const gop = try wanted.getOrPut(arena, .{
                        .output = @intCast(number),
                        .group = group,
                        .symbol = symbol,
                    });
                    try uses.append(arena, .{ .key = thunkKey(index, i), .thunk = @intCast(gop.index) });
                }
            }
            added += l.options.section_alignment + (@as(u64, alignment) * (groups.number + 1));
        }
        if (wanted.count() == 0) return false;
        added += thunk_size * wanted.count();
        if (added <= margin or margin >= reach / 4) break;
    }

    const thunks = wanted.keys();
    const symbols = try arena.alloc(u32, thunks.len);
    var done: usize = 0;
    for (list, 0..) |*output, number| {
        if (done == thunks.len or thunks[done].output != number) continue;
        var sections: std.ArrayList(u32) = .empty;
        var groups: ThunkGroups = .{ .size = group_size };
        for (output.sections.items) |index| {
            const section = l.sections.items[index];
            if (section.size > 0 and done < thunks.len and thunks[done].output == number and
                groups.of(&section) > thunks[done].group)
            {
                try sections.append(arena, try l.makeThunks(output.name, thunks, symbols, &done));
            }
            try sections.append(arena, index);
        }
        if (done < thunks.len and thunks[done].output == number)
            try sections.append(arena, try l.makeThunks(output.name, thunks, symbols, &done));
        output.sections = sections;
    }
    assert(done == thunks.len);
    for (uses.items) |use| try l.thunks.put(arena, use.key, symbols[use.thunk]);
    return true;
}

/// The section with the thunks of one group, which start at `done`.
fn makeThunks(l: *Linker, name: []const u8, thunks: []const Thunk, symbols: []u32, done: *usize) Error!u32 {
    const start = done.*;
    var end = start;
    while (end < thunks.len and thunks[end].output == thunks[start].output and thunks[end].group == thunks[start].group)
        end += 1;
    done.* = end;

    const data = try l.arena.alloc(u8, 12 * (end - start));
    const relocs = try l.arena.alloc(Reloc, 2 * (end - start));
    for (thunks[start..end], 0..) |thunk, i| {
        const at: u32 = @intCast(12 * i);
        write32(data, at, 0x9000_0010); // adrp x16, symbol
        write32(data, at + 4, 0x9100_0210); // add x16, x16, symbol
        write32(data, at + 8, 0xd61f_0200); // br x16
        relocs[2 * i] = .{ .offset = at, .symbol = thunk.symbol, .type = 4 };
        relocs[(2 * i) + 1] = .{ .offset = at + 4, .symbol = thunk.symbol, .type = 6 };
    }
    const section = try l.makeSection(.{
        .name = name,
        .data = data,
        .alignment = 4,
        .flags = scn.code | scn.execute | scn.read,
        .relocs = relocs,
        .live = true,
    });
    for (symbols[start..end], 0..) |*symbol, i| {
        symbol.* = try l.addSymbol(.{ .name = "", .kind = .defined, .section = section, .value = 12 * i });
    }
    return section;
}

fn optionalHeaderSize(l: *const Linker) usize {
    return @as(usize, if (l.options.machine.is64()) 112 else 96) + (8 * directory.count);
}

const Range = struct {
    start: u32 = 0,
    end: u32 = 0,
};

/// Where the sections with that name are, `.idata$5` for example, or the whole of `.pdata`.
fn nameRange(l: *const Linker, name: []const u8) Range {
    const whole = std.mem.findScalar(u8, name, '$') == null;
    var range: Range = .{};
    for (l.sections.items) |section| {
        if (!section.live or section.state != .active or section.size == 0) continue;
        if (!std.mem.eql(u8, if (whole) baseName(section.name) else section.name, name)) continue;
        if (range.end == 0 or section.rva < range.start) range.start = section.rva;
        range.end = @max(range.end, section.rva + section.size);
    }
    return range;
}

fn fileOffset(l: *const Linker, rva: u32) usize {
    for (l.outputs.items) |output| {
        if (rva >= output.rva and rva - output.rva < output.file_size) {
            return output.file_offset + (rva - output.rva);
        }
    }
    unreachable; // only asked for sections with contents
}

// Writing.

fn writeImage(l: *Linker) Error!void {
    const arena = l.arena;
    const o = &l.options;
    var body_end: usize = l.headers_size;
    for (l.outputs.items) |output| body_end += output.file_size;

    var file: std.ArrayList(u8) = .empty;
    try file.appendNTimes(arena, 0, body_end);
    for (l.outputs.items, 0..) |output, number| {
        const bytes = file.items[output.file_offset..][0..output.file_size];
        // int3 or brk between functions, so that a stray jump stops.
        if (output.flags & scn.execute != 0) {
            if (o.machine != .aarch64) {
                @memset(bytes, 0xcc);
            } else for (0..bytes.len / 4) |i| {
                std.mem.writeInt(u32, bytes[4 * i ..][0..4], 0xd43e0000, .little);
            }
        }
        for (output.sections.items) |index| {
            const section = l.sections.items[index];
            if (section.size == 0 or isZeroFilled(section)) continue;
            const out = bytes[section.rva - output.rva ..][0..section.size];
            const len = @min(section.data.len, out.len);
            @memcpy(out[0..len], section.data[0..len]);
            @memset(out[len..], 0);
            try l.relocate(index, @intCast(number), out);
        }
    }
    try l.check();

    try l.finishTables(file.items);

    const file_alignment = o.file_alignment;
    if (l.base_relocs.items.len > 0 and o.relocatable) {
        const data = try l.makeBaseRelocs();
        try l.outputs.append(arena, .{
            .name = ".reloc",
            .flags = scn.initialized | scn.read | scn.discardable,
            .rva = l.image_size,
            .virtual_size = @intCast(data.len),
            .file_offset = @intCast(file.items.len),
            .file_size = @intCast(alignUp(data.len, file_alignment)),
        });
        try file.appendSlice(arena, data);
        try file.appendNTimes(arena, 0, @intCast(alignUp(data.len, file_alignment) - data.len));
        l.image_size = @intCast(alignUp(l.image_size + data.len, o.section_alignment));
    }

    // Names over 8 characters are only for sections that debuggers read. As in objects, they are
    // in a table behind a symbol table, which is empty.
    var strings: std.ArrayList(u8) = .empty;
    try strings.appendNTimes(arena, 0, 4);
    const names = try arena.alloc([8]u8, l.outputs.items.len);
    for (l.outputs.items, names) |output, *name| {
        name.* = @splat(0);
        if (output.name.len <= 8 or output.flags & scn.discardable == 0) {
            const len = @min(output.name.len, 8);
            @memcpy(name[0..len], output.name[0..len]);
            continue;
        }
        const text = try arena.print("/{d}", .{strings.items.len});
        if (text.len > 8) return l.fail("too many long section names", .{});
        @memcpy(name[0..text.len], text);
        try strings.appendSlice(arena, output.name);
        try strings.append(arena, 0);
    }
    var strings_offset: u32 = 0;
    if (strings.items.len > 4) {
        write32(strings.items, 0, @intCast(strings.items.len));
        strings_offset = std.math.cast(u32, file.items.len) orelse return l.fail("the image is too large", .{});
        try file.appendSlice(arena, strings.items);
    }

    l.image = file.items;
    l.writeHeaders(names, strings_offset);
    l.finishIdentity();
    const checksum_at = o.dos_stub.len + 4 + 20 + 64;
    write32(l.image, checksum_at, checksum(l.image));
}

/// What depends on addresses and is not a relocation.
fn finishTables(l: *Linker, file: []u8) Error!void {
    // Windows looks for the entry of a function by its address.
    const pdata = l.nameRange(".pdata");
    if (pdata.end > 0 and l.options.machine != .x86) {
        const entry_size: usize = if (l.options.machine == .x86_64) 12 else 8;
        const bytes = file[l.fileOffset(pdata.start)..][0 .. pdata.end - pdata.start];
        if (bytes.len % entry_size != 0) return l.fail("section .pdata has incomplete entries", .{});
        if (entry_size == 12)
            sortEntries(12, bytes)
        else
            sortEntries(8, bytes);
    }
    for (l.guard_tables ++ [_]u32{l.handler_table}) |table| {
        if (table == none) continue;
        const section = l.sections.items[table];
        if (!section.live or section.size == 0) continue;
        sortEntries(4, file[l.fileOffset(section.rva)..][0..section.size]);
    }
    if (l.debug_section != none) {
        const section = l.sections.items[l.debug_section];
        const at = l.fileOffset(section.rva);
        for (0..l.debugEntryCount()) |i| {
            const entry = file[at + (28 * i) ..][0..28];
            if (read32(entry, 16) == 0) continue;
            write32(entry, 24, @intCast(at + (read32(entry, 20) - section.rva)));
        }
    }

    if (l.options.dependent_load_flags) |flags| {
        const rva = l.symbolRva(l.load_config);
        const at = l.fileOffset(rva);
        const place: u32 = if (l.options.machine.is64()) 78 else 54;
        if (read32(file, at) < place + 2) return l.fail("the load configuration of the C runtime has no field for flags of dependent libraries", .{});
        write16(file, at + place, flags);
    }

    if (l.tls_directory == none) return;
    // The alignment of the thread-local variables, in the form of section attributes.
    var alignment: u32 = 1;
    for (l.sections.items) |section| {
        if (section.live and section.state == .active and isTlsName(section.name)) alignment = @max(alignment, section.alignment);
    }
    const symbol = l.symbols.items[l.followed(l.tls_directory)];
    if (symbol.kind != .defined or symbol.section == none) return;
    const section = l.sections.items[l.kept(symbol.section)];
    const size: u64 = if (l.options.machine.is64()) 40 else 24;
    if (symbol.value + size > section.size or isZeroFilled(section)) return l.fail("_tls_used is damaged", .{});
    const at = l.fileOffset(section.rva) + @as(usize, @intCast(symbol.value + size - 4));
    const flags = read32(file, at) & ~@as(u32, 0x00f0_0000);
    write32(file, at, flags | ((@as(u32, @ctz(alignment)) + 1) << 20));
}

fn sortEntries(comptime size: usize, bytes: []u8) void {
    const Entry_ = [size]u8;
    const entries: []Entry_ = @as([*]Entry_, @ptrCast(bytes.ptr))[0 .. bytes.len / size];
    std.mem.sortUnstable(Entry_, entries, {}, struct {
        fn lessThan(_: void, a: Entry_, b: Entry_) bool {
            return read32(&a, 0) < read32(&b, 0);
        }
    }.lessThan);
}

fn makeBaseRelocs(l: *Linker) Error![]u8 {
    const arena = l.arena;
    const list = l.base_relocs.items;
    std.mem.sortUnstable(BaseReloc, list, {}, BaseReloc.lessThan);
    var data: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < list.len) {
        const page = list[i].rva & ~@as(u32, 0xfff);
        const start = data.items.len;
        try data.appendNTimes(arena, 0, 8);
        while (i < list.len and list[i].rva & ~@as(u32, 0xfff) == page) : (i += 1) {
            const entry = (@as(u16, list[i].type) << 12) | @as(u16, @intCast(list[i].rva - page));
            try data.appendSlice(arena, &.{ @truncate(entry), @truncate(entry >> 8) });
        }
        if (data.items.len % 4 != 0) try data.appendNTimes(arena, 0, 2);
        write32(data.items, start, page);
        write32(data.items, start + 4, @intCast(data.items.len - start));
    }
    return data.items;
}

fn writeHeaders(l: *Linker, names: []const [8]u8, strings_offset: u32) void {
    const o = &l.options;
    const file = l.image;
    const is64 = o.machine.is64();
    @memcpy(file[0..o.dos_stub.len], o.dos_stub);
    write32(file, 0x3c, @intCast(o.dos_stub.len));
    @memcpy(file[o.dos_stub.len..][0..4], "PE\x00\x00");

    const header = file[o.dos_stub.len + 4 ..];
    write16(header, 0, @backingInt(o.machine));
    write16(header, 2, @intCast(l.outputs.items.len));
    write32(header, 8, strings_offset);
    write16(header, 16, @intCast(l.optionalHeaderSize()));
    var characteristics: u16 = 0x2 | o.extra_characteristics;
    if (!o.relocatable) characteristics |= 0x1;
    if (o.large_address_aware) characteristics |= 0x20;
    if (!is64) characteristics |= 0x100;
    if (o.is_dll) characteristics |= 0x2000;
    write16(header, 18, characteristics);

    var code_size: u32 = 0;
    var data_size: u32 = 0;
    var zero_size: u32 = 0;
    var code_start: u32 = 0;
    var data_start: u32 = 0;
    for (l.outputs.items) |output| {
        if (output.flags & scn.code != 0) {
            code_size += output.file_size;
            if (code_start == 0) code_start = output.rva;
        } else {
            data_size += output.file_size;
            if (data_start == 0) data_start = output.rva;
        }
        zero_size += output.virtual_size -| output.file_size;
    }

    const optional = header[20..];
    write16(optional, 0, if (is64) 0x20b else 0x10b);
    optional[2] = 14;
    write32(optional, 4, code_size);
    write32(optional, 8, data_size);
    write32(optional, 12, zero_size);
    write32(optional, 16, if (l.entry_symbol == none) 0 else l.symbolRva(l.entry_symbol));
    write32(optional, 20, code_start);
    if (is64) {
        write64(optional, 24, o.image_base.?);
    } else {
        write32(optional, 24, data_start);
        write32(optional, 28, @truncate(o.image_base.?));
    }
    write32(optional, 32, o.section_alignment);
    write32(optional, 36, o.file_alignment);
    write16(optional, 40, o.os_major);
    write16(optional, 42, o.os_minor);
    write16(optional, 44, o.version_major);
    write16(optional, 46, o.version_minor);
    write16(optional, 48, o.subsystem_major);
    write16(optional, 50, o.subsystem_minor);
    write32(optional, 56, l.image_size);
    write32(optional, 60, l.headers_size);
    write16(optional, 68, o.subsystem.?);

    var dll_flags: u16 = o.extra_dll_flags;
    if (o.dynamic_base) dll_flags |= 0x40;
    if (o.dynamic_base and o.high_entropy_va and o.large_address_aware and is64) dll_flags |= 0x20;
    if (o.nx_compatible) dll_flags |= 0x100;
    // Nothing in the image is an exception handler, and everything says so.
    if (o.machine == .x86 and o.safe_handlers != .no and l.handler_count == 0 and l.hasSafeHandlers()) dll_flags |= 0x400;
    if (o.guard_control_flow) dll_flags |= 0x4000;
    if (o.terminal_server_aware and !o.is_dll) dll_flags |= 0x8000;
    write16(optional, 70, dll_flags);
    const sizes = [_]u64{ o.stack_reserve, o.stack_commit, o.heap_reserve, o.heap_commit };
    for (sizes, 0..) |size, i| {
        if (is64) write64(optional, 72 + (8 * i), size) else write32(optional, 72 + (4 * i), @truncate(size));
    }
    const after_sizes: usize = if (is64) 104 else 88;
    write32(optional, after_sizes + 4, directory.count);

    const directories = optional[after_sizes + 8 ..][0 .. 8 * directory.count];
    setDirectory(directories, directory.exports, l.nameRange(".edata"));
    var imports = l.nameRange(".idata$2");
    if (imports.end > 0) {
        imports.end = l.nameRange(".idata$3").end;
        setDirectory(directories, directory.imports, imports);
        setDirectory(directories, directory.iat, l.nameRange(".idata$5"));
    }
    var delayed = l.nameRange(".didat$2");
    if (delayed.end > 0) {
        delayed.end = @max(delayed.end, l.nameRange(".didat$3").end);
        setDirectory(directories, directory.delay_import, delayed);
    }
    setDirectory(directories, directory.resource, l.nameRange(".rsrc"));
    setDirectory(directories, directory.exception, l.nameRange(".pdata"));
    if (l.base_relocs.items.len > 0 and o.relocatable) {
        const output = l.outputs.items[l.outputs.items.len - 1];
        setDirectory(directories, directory.base_reloc, .{
            .start = output.rva,
            .end = output.rva + output.virtual_size,
        });
    }
    if (l.debug_section != none) {
        const rva = l.sections.items[l.debug_section].rva;
        setDirectory(directories, directory.debug, .{ .start = rva, .end = rva + (28 * l.debugEntryCount()) });
    }
    if (l.tls_directory != none) {
        const rva = l.symbolRva(l.tls_directory);
        setDirectory(directories, directory.tls, .{ .start = rva, .end = rva + @as(u32, if (is64) 40 else 24) });
    }
    if (l.load_config != none) {
        const rva = l.symbolRva(l.load_config);
        // It starts with its size. Windows XP insists on 64 for x86.
        const size: u32 = if (is64) read32(file, l.fileOffset(rva)) else 64;
        setDirectory(directories, directory.load_config, .{ .start = rva, .end = rva + size });
    }

    const table = header[20 + l.optionalHeaderSize() ..];
    for (l.outputs.items, names, 0..) |output, *name, i| {
        const entry = table[40 * i ..][0..40];
        @memcpy(entry[0..8], name);
        write32(entry, 8, output.virtual_size);
        write32(entry, 12, output.rva);
        write32(entry, 16, output.file_size);
        write32(entry, 20, output.file_offset);
        write32(entry, 36, output.flags);
    }
}

fn setDirectory(directories: []u8, index: usize, range: Range) void {
    if (range.end == 0) return;
    write32(directories, 8 * index, range.start);
    write32(directories, (8 * index) + 4, range.end - range.start);
}

fn finishIdentity(l: *Linker) void {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(l.image, &digest, .{});
    l.debug_guid = digest[0..16].*;
    l.timestamp = l.options.timestamp orelse read32(&digest, 16);
    write32(l.image, l.options.dos_stub.len + 4 + 4, l.timestamp);
    if (l.debug_section == none) return;
    const at = l.fileOffset(l.sections.items[l.debug_section].rva);
    for (0..l.debugEntryCount()) |i| write32(l.image, at + (28 * i) + 4, l.timestamp);
    if (read32(l.image, at + 12) == debug_type_codeview) {
        const record = at + (28 * l.debugEntryCount());
        @memcpy(l.image[record + 4 ..][0..16], &l.debug_guid);
    }
}

/// The sum that drivers and some system files must have. The field itself has to be 0.
fn checksum(file: []const u8) u32 {
    var sum: u64 = 0;
    var i: usize = 0;
    while (i + 2 <= file.len) : (i += 2) sum += read16(file, i);
    if (i < file.len) sum += file[i];
    while (sum > 0xffff) sum = (sum & 0xffff) + (sum >> 16);
    return @intCast(sum + file.len);
}

/// The address of a symbol relative to the start of the image. For symbols that are in it.
pub fn symbolRva(l: *const Linker, index: u32) u32 {
    const symbol = l.symbols.items[l.followed(index)];
    if (symbol.kind != .defined) return 0;
    if (symbol.section == none) return @truncate(symbol.value);
    return l.sections.items[l.kept(symbol.section)].rva +% @as(u32, @truncate(symbol.value));
}

// Relocations.

/// What a relocation refers to.
const Place = struct {
    /// Relative to the start of the image, modulo 2^64.
    rva: u64,
    /// The same wherever the image is loaded.
    absolute: bool,
    /// The number of its section and the offset in it, for debug information and thread-local
    /// variables.
    section: u16,
    section_offset: u32,
};

fn relocate(l: *Linker, section_index: u32, output: u32, bytes: []u8) Error!void {
    const section = l.sections.items[section_index];
    const base = l.options.image_base.?;
    for (0..relocCount(section)) |i| {
        const reloc = relocAt(section, i);
        if (reloc.type == 0) continue;
        const index = (if (l.thunks.count() > 0) l.thunks.get(thunkKey(section_index, i)) else null) orelse
            l.relocSymbol(section, reloc);
        const symbol = l.symbols.items[index];
        var place: Place = .{ .rva = 0, .absolute = false, .section = 0, .section_offset = 0 };
        switch (symbol.kind) {
            .absolute => {
                place.absolute = true;
                place.rva = symbol.value -% base;
            },
            .undefined, .lazy, .common => {
                place.absolute = true;
                place.rva = 0 -% base;
            },
            .defined => if (symbol.section == none) {
                place.rva = symbol.value;
            } else {
                const to = l.sections.items[l.kept(symbol.section)];
                if (!to.live) {
                    // Debug information of code that is not there gets the address 0.
                    const width: usize = if (reloc.type == l.options.machine.addrReloc()) l.options.machine.pointerSize() else 4;
                    if (reloc.offset + width <= bytes.len) @memset(bytes[reloc.offset..][0..width], 0);
                    continue;
                }
                place.rva = @as(u64, to.rva) + symbol.value;
                place.section = @intCast(to.output + 1);
                place.section_offset = @intCast(place.rva - l.outputs.items[to.output].rva);
            },
        }
        const pc = section.rva +% reloc.offset;
        var result = l.applyReloc(bytes, reloc, place, pc);
        if (result == error.OutOfRange and place.absolute and place.rva == 0 -% base) {
            // A call of a weak function that is not there, which the program checks before. It is too
            // far to the address 0, and the start of the image does as well.
            place.rva = 0;
            result = l.applyReloc(bytes, reloc, place, pc);
        }
        result catch |err| {
            const what = switch (err) {
                error.OutOfRange => "is out of reach for",
                error.Misaligned => "is not aligned for",
                error.OutsideSection => "has a wrong place in",
                error.Unsupported => "has an unknown type in",
            };
            if (section.object == none) {
                try l.fail("symbol {s} {s} a table of the linker", .{ symbol.name, what });
            } else {
                try l.fail("symbol {s} {s} section {s} of {f} (relocation type 0x{x} at 0x{x})", .{
                    symbol.name, what, section.name, l.objects.items[section.object], reloc.type, reloc.offset,
                });
            }
            continue;
        };
        if (place.absolute or l.outputs.items[output].flags & scn.discardable != 0) continue;
        const base_type: u4 = switch (l.options.machine) {
            .x86_64 => switch (reloc.type) {
                1 => 10,
                2 => 3,
                else => continue,
            },
            .aarch64 => switch (reloc.type) {
                0xe => 10,
                1 => 3,
                else => continue,
            },
            .x86 => if (reloc.type == 6) 3 else continue,
        };
        try l.base_relocs.append(l.arena, .{ .rva = pc, .type = base_type });
    }
}

fn applyReloc(l: *const Linker, bytes: []u8, reloc: Reloc, place: Place, pc: u32) RelocError!void {
    const base = l.options.image_base.?;
    return switch (l.options.machine) {
        .x86_64 => applyAmd64(bytes, reloc, place, pc, base),
        .aarch64 => applyArm64(bytes, reloc, place, pc, base),
        .x86 => applyX86(bytes, reloc, place, pc, base),
    };
}

const RelocError = error{ OutOfRange, Misaligned, OutsideSection, Unsupported };

fn field(bytes: []u8, offset: u32, len: usize) RelocError![]u8 {
    if (@as(usize, offset) + len > bytes.len) return error.OutsideSection;
    return bytes[offset..][0..len];
}

fn add16(bytes: []u8, value: u16) void {
    write16(bytes, 0, read16(bytes, 0) +% value);
}

fn add32(bytes: []u8, value: u32) void {
    write32(bytes, 0, read32(bytes, 0) +% value);
}

/// Adds the distance from the address `from` to the place, which has to fit in 32 bits.
fn addDistance(bytes: []u8, place: Place, from: u64) RelocError!void {
    const addend: i32 = @bitCast(read32(bytes, 0));
    const distance: i64 = @bitCast(place.rva -% from);
    const sum = distance +% addend;
    write32(bytes, 0, @bitCast(std.math.cast(i32, sum) orelse return error.OutOfRange));
}

/// Adds the full address, which has to fit in 32 bits.
fn addAddress32(bytes: []u8, place: Place, base: u64) RelocError!void {
    const addend: i32 = @bitCast(read32(bytes, 0));
    const sum = place.rva +% base +% @as(u64, @bitCast(@as(i64, addend)));
    write32(bytes, 0, std.math.cast(u32, sum) orelse return error.OutOfRange);
}

/// Adds the address relative to the start of the image.
fn addRva(bytes: []u8, place: Place) RelocError!void {
    const value = std.math.cast(u32, place.rva) orelse return error.OutOfRange;
    add32(bytes, value);
}

fn applyAmd64(bytes: []u8, reloc: Reloc, place: Place, pc: u32, base: u64) RelocError!void {
    switch (reloc.type) {
        1 => {
            const at = try field(bytes, reloc.offset, 8);
            write64(at, 0, read64(at, 0) +% place.rva +% base);
        },
        2 => try addAddress32(try field(bytes, reloc.offset, 4), place, base),
        3 => try addRva(try field(bytes, reloc.offset, 4), place),
        // REL32 to REL32_5: that many bytes come between the field and the next instruction.
        4...9 => try addDistance(try field(bytes, reloc.offset, 4), place, @as(u64, pc) + reloc.type),
        0xa => add16(try field(bytes, reloc.offset, 2), place.section),
        0xb => add32(try field(bytes, reloc.offset, 4), place.section_offset),
        else => return error.Unsupported,
    }
}

fn applyX86(bytes: []u8, reloc: Reloc, place: Place, pc: u32, base: u64) RelocError!void {
    switch (reloc.type) {
        6 => add32(try field(bytes, reloc.offset, 4), @truncate(place.rva +% base)),
        7 => try addRva(try field(bytes, reloc.offset, 4), place),
        0xa => add16(try field(bytes, reloc.offset, 2), place.section),
        0xb => add32(try field(bytes, reloc.offset, 4), place.section_offset),
        0x14 => add32(try field(bytes, reloc.offset, 4), @truncate(place.rva -% pc -% 4)),
        else => return error.Unsupported,
    }
}

fn signExtend(comptime bits: u6, value: u32) i64 {
    const Small = @Int(.signed, bits);
    const Unsigned = @Int(.unsigned, bits);
    return @as(Small, @bitCast(@as(Unsigned, @truncate(value))));
}

fn applyArm64(bytes: []u8, reloc: Reloc, place: Place, pc: u32, base: u64) RelocError!void {
    if (reloc.type == 0xe) {
        const at = try field(bytes, reloc.offset, 8);
        write64(at, 0, read64(at, 0) +% place.rva +% base);
        return;
    }
    if (reloc.type == 0xd) return add16(try field(bytes, reloc.offset, 2), place.section);
    const at = try field(bytes, reloc.offset, 4);
    const word = read32(at, 0);
    switch (reloc.type) {
        1 => try addAddress32(at, place, base),
        2 => try addRva(at, place),
        3 => {
            const low = try branchField(26, word, place, pc);
            write32(at, 0, (word & 0xfc00_0000) | low);
        },
        0xf => {
            const low = try branchField(19, word >> 5, place, pc);
            write32(at, 0, (word & 0xff00_001f) | (low << 5));
        },
        0x10 => {
            const low = try branchField(14, word >> 5, place, pc);
            write32(at, 0, (word & 0xfff8_001f) | (low << 5));
        },
        // adrp and adr
        4, 5 => {
            const old = ((word >> 29) & 3) | ((word >> 3) & 0x1f_fffc);
            const to: i64 = @as(i64, @bitCast(place.rva)) +% signExtend(21, old);
            const shift: u6 = if (reloc.type == 4) 12 else 0;
            const distance = (to >> shift) - (@as(i64, pc) >> shift);
            const small = std.math.cast(i21, distance) orelse return error.OutOfRange;
            const value: u32 = @as(u21, @bitCast(small));
            write32(at, 0, (word & 0x9f00_001f) | ((value & 3) << 29) | ((value >> 2) << 5));
        },
        6 => write32(at, 0, addLow12(word, @truncate((place.rva +% base) & 0xfff))),
        7 => write32(at, 0, try addScaled(word, @truncate((place.rva +% base) & 0xfff))),
        8 => add32(at, place.section_offset),
        9 => write32(at, 0, addLow12(word, place.section_offset & 0xfff)),
        0xa => {
            if (place.section_offset >> 24 != 0) return error.OutOfRange;
            write32(at, 0, addLow12(word, place.section_offset >> 12));
        },
        0xb => write32(at, 0, try addScaled(word, place.section_offset & 0xfff)),
        0x11 => try addDistance(at, place, @as(u64, pc) + 4),
        else => return error.Unsupported,
    }
}

fn branchField(comptime bits: u6, old: u32, place: Place, pc: u32) RelocError!u32 {
    const distance = @as(i64, @bitCast(place.rva)) -% @as(i64, pc) +% (signExtend(bits, old) * 4);
    if (distance & 3 != 0) return error.Misaligned;
    const small = std.math.cast(@Int(.signed, bits), distance >> 2) orelse return error.OutOfRange;
    return @as(@Int(.unsigned, bits), @bitCast(small));
}

/// The 12 bits of an `add`.
fn addLow12(word: u32, value: u32) u32 {
    const sum = (((word >> 10) & 0xfff) + value) & 0xfff;
    return (word & ~@as(u32, 0xfff << 10)) | (sum << 10);
}

/// The 12 bits of a load or a store, which count in units of its size.
fn addScaled(word: u32, value: u32) RelocError!u32 {
    var scale: u5 = @intCast(word >> 30);
    // 16-byte vectors have the size bits of a byte.
    if (word & 0x0480_0000 == 0x0480_0000) scale += 4;
    if (value & ((@as(u32, 1) << scale) - 1) != 0) return error.Misaligned;
    const sum = (((word >> 10) & 0xfff) + (value >> scale)) & 0xfff;
    return (word & ~@as(u32, 0xfff << 10)) | (sum << 10);
}

const testing = std.testing;

/// Builds object files for the tests.
const TestObject = struct {
    machine: Machine = .x86_64,
    sections: []const TestSection,
    symbols: []const TestSymbol,

    const TestSection = struct {
        name: []const u8,
        data: []const u8 = "",
        /// For sections without contents.
        zero: u32 = 0,
        flags: u32 = scn.initialized | scn.read,
        relocs: []const Reloc = &.{},
        /// The number of the section it belongs to for `select.associative`.
        selection: u8 = 0,
        parent: u16 = 0,
    };

    const TestSymbol = struct {
        name: []const u8,
        section: i16 = 0,
        value: u32 = 0,
        is_function: bool = false,
        class: u8 = RawSymbol.external,
        /// The number of the symbol that a weak one falls back to.
        fallback: ?u32 = null,
    };

    /// The symbols of the sections come first, two records each, so that `symbols[i]` has the
    /// number `2 * sections.len + i` if none before it is weak.
    pub fn build(object: TestObject, arena: Allocator) ![]u8 {
        var file: std.ArrayList(u8) = .empty;
        var strings: std.ArrayList(u8) = .empty;
        try strings.appendNTimes(arena, 0, 4);
        try file.appendNTimes(arena, 0, 20 + (40 * object.sections.len));
        write16(file.items, 0, @backingInt(object.machine));
        write16(file.items, 2, @intCast(object.sections.len));
        for (object.sections, 0..) |section, i| {
            const data_at: u32 = @intCast(file.items.len);
            try file.appendSlice(arena, section.data);
            const relocs_at: u32 = @intCast(file.items.len);
            for (section.relocs) |reloc| {
                var bytes: [10]u8 = undefined;
                write32(&bytes, 0, reloc.offset);
                write32(&bytes, 4, reloc.symbol);
                write16(&bytes, 8, reloc.type);
                try file.appendSlice(arena, &bytes);
            }
            const header = file.items[20 + (40 * i) ..][0..40];
            const name = try testName(arena, &strings, section.name, true);
            @memcpy(header[0..8], &name);
            write32(header, 16, if (section.zero > 0) section.zero else @intCast(section.data.len));
            write32(header, 20, if (section.zero > 0) 0 else data_at);
            write32(header, 24, relocs_at);
            write16(header, 32, @intCast(section.relocs.len));
            // Aligned to 4.
            var flags = section.flags | 0x0030_0000;
            if (section.selection != 0) flags |= scn.comdat;
            write32(header, 36, flags);
        }
        write32(file.items, 8, @intCast(file.items.len));
        var count: u32 = 0;
        for (object.sections, 1..) |section, number| {
            var record: [36]u8 = @splat(0);
            const name = try testName(arena, &strings, section.name, false);
            @memcpy(record[0..8], &name);
            write16(&record, 12, @intCast(number));
            record[16] = RawSymbol.static;
            record[17] = 1;
            write32(&record, 18, @intCast(section.data.len));
            write16(&record, 18 + 12, section.parent);
            record[18 + 14] = section.selection;
            try file.appendSlice(arena, &record);
            count += 2;
        }
        for (object.symbols) |symbol| {
            var record: [36]u8 = @splat(0);
            const name = try testName(arena, &strings, symbol.name, false);
            @memcpy(record[0..8], &name);
            write32(&record, 8, symbol.value);
            write16(&record, 12, @bitCast(symbol.section));
            write16(&record, 14, if (symbol.is_function) 0x20 else 0);
            record[16] = symbol.class;
            var len: usize = 18;
            if (symbol.fallback) |fallback| {
                record[16] = RawSymbol.weak_external;
                record[17] = 1;
                write32(&record, 18, fallback);
                write32(&record, 22, 3);
                len = 36;
            }
            try file.appendSlice(arena, record[0..len]);
            count += @intCast(len / 18);
        }
        write32(file.items, 12, count);
        write32(strings.items, 0, @intCast(strings.items.len));
        try file.appendSlice(arena, strings.items);
        return file.items;
    }

    fn testName(arena: Allocator, strings: *std.ArrayList(u8), name: []const u8, is_section: bool) ![8]u8 {
        var bytes: [8]u8 = @splat(0);
        if (name.len <= 8) {
            @memcpy(bytes[0..name.len], name);
            return bytes;
        }
        const at: u32 = @intCast(strings.items.len);
        try strings.appendSlice(arena, name);
        try strings.append(arena, 0);
        if (is_section) {
            const text = try arena.print("/{d}", .{at});
            @memcpy(bytes[0..text.len], text);
        } else {
            write32(&bytes, 4, at);
        }
        return bytes;
    }
};

/// For the tests of `Merge.sig`.
pub const testing_only = struct {
    pub const Built = TestObject;
};

/// A program for the tests of other files.
pub fn testProgram(arena: Allocator) ![]u8 {
    const object: TestObject = .{
        .sections = &.{.{ .name = ".text", .data = &.{0xc3}, .flags = text_flags }},
        .symbols = &.{.{ .name = "mainCRTStartup", .section = 1, .is_function = true }},
    };
    return object.build(arena);
}

const text_flags = scn.code | scn.execute | scn.read;
const data_flags = scn.initialized | scn.read | scn.write;

/// Reads the finished image the way that Windows does: by addresses.
const TestImage = struct {
    file: []const u8,

    fn header(image: TestImage) []const u8 {
        const signature_at = read32(image.file, 0x3c);
        assert(std.mem.eql(u8, image.file[signature_at..][0..4], "PE\x00\x00"));
        return image.file[signature_at + 4 ..];
    }

    fn optional(image: TestImage) []const u8 {
        return image.header()[20..];
    }

    fn sectionCount(image: TestImage) usize {
        return read16(image.header(), 2);
    }

    fn sectionHeader(image: TestImage, i: usize) []const u8 {
        const table = 20 + @as(usize, read16(image.header(), 16));
        return image.header()[table + (40 * i) ..][0..40];
    }

    fn at(image: TestImage, rva: u32) []const u8 {
        for (0..image.sectionCount()) |i| {
            const section = image.sectionHeader(i);
            const start = read32(section, 12);
            if (rva < start or rva - start >= read32(section, 16)) continue;
            return image.file[read32(section, 20) + (rva - start) .. read32(section, 20) + read32(section, 16)];
        }
        return "";
    }

    fn string(image: TestImage, rva: u32) []const u8 {
        return std.mem.sliceTo(image.at(rva), 0);
    }

    fn directoryAt(image: TestImage, index: usize) struct { u32, u32 } {
        const optional_header = image.optional();
        const start: usize = if (read16(optional_header, 0) == 0x20b) 112 else 96;
        return .{ read32(optional_header, start + (8 * index)), read32(optional_header, start + (8 * index) + 4) };
    }

    fn entry(image: TestImage) u32 {
        return read32(image.optional(), 16);
    }
};

const test_options: Options = .{ .machine = .x86_64, .name = "test.exe" };

fn expectError(l: *Linker, text: []const u8) !void {
    try testing.expectError(error.LinkFailure, l.link());
    for (l.errors.items) |message| {
        if (std.mem.find(u8, message, text) != null) return;
    }
    for (l.errors.items) |message| std.debug.print("error: {s}\n", .{message});
    return error.TestUnexpectedResult;
}

fn linkTest(l: *Linker) !TestImage {
    const file = l.link() catch |err| {
        for (l.errors.items) |message| std.debug.print("error: {s}\n", .{message});
        return err;
    };
    // The loader insists on these.
    const image: TestImage = .{ .file = file };
    const section_alignment = l.options.section_alignment;
    var next: u32 = @max(section_alignment, @as(u32, @intCast(alignUp(l.headers_size, section_alignment))));
    for (0..image.sectionCount()) |i| {
        const section = image.sectionHeader(i);
        try testing.expectEqual(next, read32(section, 12));
        try testing.expect(read32(section, 20) + read32(section, 16) <= file.len);
        next = @intCast(alignUp(read32(section, 12) + read32(section, 8), section_alignment));
    }
    try testing.expectEqual(next, read32(image.optional(), 56));
    return image;
}

test "a program from two objects, with addresses and base relocations" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const main: TestObject = .{
        .sections = &.{
            .{
                .name = ".text",
                // call helper; ret
                .data = &.{ 0xe8, 0, 0, 0, 0, 0xc3 },
                .flags = text_flags,
                .relocs = &.{.{ .offset = 1, .symbol = 7, .type = 4 }},
            },
            .{
                .name = ".data",
                .data = &.{ 4, 0, 0, 0, 0, 0, 0, 0 },
                .flags = data_flags,
                .relocs = &.{.{ .offset = 0, .symbol = 8, .type = 1 }},
            },
            .{ .name = ".bss", .zero = 0x3000, .flags = scn.uninitialized | scn.read | scn.write },
        },
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1, .is_function = true },
            .{ .name = "a_function_with_a_long_name" },
            .{ .name = "table" },
        },
    };
    const other: TestObject = .{
        .sections = &.{
            .{ .name = ".text", .data = &.{ 0x90, 0xc3 }, .flags = text_flags },
            .{ .name = ".rdata", .data = "0123456789" },
        },
        .symbols = &.{
            .{ .name = "a_function_with_a_long_name", .section = 1, .value = 1 },
            .{ .name = "table", .section = 2, .value = 2 },
        },
    };
    var l: Linker = try .init(arena, test_options);
    try l.addInput(.{ .path = "main.obj", .bytes = try main.build(arena) });
    try l.addInput(.{ .path = "other.obj", .bytes = try other.build(arena) });
    const image = try linkTest(&l);

    try testing.expectEqual(@as(u32, 0x1000), image.entry());
    // The second `.text` is at a multiple of 4.
    const distance = read32(image.at(0x1001), 0);
    try testing.expectEqual(@as(u32, 0x1009), 0x1005 + distance);

    const table = l.symbolRva(l.find("table").?);
    try testing.expectEqualStrings("23456", image.at(table)[0..5]);
    const data = l.sections.items[1].rva;
    try testing.expectEqual(@as(u64, 0x1_4000_0004) + table, read64(image.at(data), 0));

    const relocs, const relocs_size = image.directoryAt(directory.base_reloc);
    try testing.expectEqual(@as(u32, 12), relocs_size);
    try testing.expectEqual(data & ~@as(u32, 0xfff), read32(image.at(relocs), 0));
    try testing.expectEqual(@as(u16, 0xa000), read16(image.at(relocs), 8) & 0xf000);
    // Console: there is no main, but the start of a console program.
    try testing.expectEqual(@as(u16, 3), read16(image.optional(), 68));
}

test "sections are sorted by what follows the dollar sign" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const object: TestObject = .{
        .sections = &.{
            .{ .name = ".text", .data = &.{0xc3}, .flags = text_flags },
            .{ .name = ".CRT$XCZ", .data = "zzzz" },
            .{ .name = ".CRT$XCU", .data = "uuuu", .flags = data_flags },
            .{ .name = ".CRT$XCA", .data = "aaaa" },
        },
        .symbols = &.{.{ .name = "mainCRTStartup", .section = 1 }},
    };
    var l: Linker = try .init(arena, test_options);
    try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
    const image = try linkTest(&l);
    try testing.expectEqual(@as(usize, 2), image.sectionCount());
    try testing.expectEqualStrings("aaaauuuuzzzz", image.at(0x2000)[0..12]);
    try testing.expectEqual(scn.initialized | scn.read, read32(image.sectionHeader(1), 36));
}

test "COMDAT sections, garbage collection and folding" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const a: TestObject = .{
        .sections = &.{
            .{
                .name = ".text",
                .data = &.{ 0xe8, 0, 0, 0, 0, 0xe8, 0, 0, 0, 0, 0xc3 },
                .flags = text_flags,
                .relocs = &.{
                    .{ .offset = 1, .symbol = 11, .type = 4 },
                    .{ .offset = 6, .symbol = 12, .type = 4 },
                },
            },
            .{ .name = ".text$f", .data = &.{ 0x31, 0xc0, 0xc3 }, .flags = text_flags, .selection = select.any },
            .{ .name = ".text$g", .data = &.{ 0x31, 0xc0, 0xc3 }, .flags = text_flags, .selection = select.any },
            .{ .name = ".text$h", .data = &.{ 0x0f, 0x0b, 0xc3 }, .flags = text_flags, .selection = select.any },
            .{ .name = ".xdata$h", .data = "unused", .selection = select.associative, .parent = 4 },
        },
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1 },
            .{ .name = "f", .section = 2 },
            .{ .name = "g", .section = 3 },
            .{ .name = "h", .section = 4 },
        },
    };
    const b: TestObject = .{
        .sections = &.{
            .{ .name = ".text$f", .data = &.{ 0x31, 0xc0, 0xc3, 0x90 }, .flags = text_flags, .selection = select.any },
        },
        .symbols = &.{.{ .name = "f", .section = 1 }},
    };
    for ([_]bool{ false, true }) |is_small| {
        var options = test_options;
        options.gc_sections = is_small;
        // The functions are only called, so the careful way folds them too.
        options.fold = if (is_small) .safe else .none;
        var l: Linker = try .init(arena, options);
        try l.addInput(.{ .path = "a.obj", .bytes = try a.build(arena) });
        try l.addInput(.{ .path = "b.obj", .bytes = try b.build(arena) });
        const image = try linkTest(&l);
        const f = l.symbolRva(l.find("f").?);
        const g = l.symbolRva(l.find("g").?);
        try testing.expectEqual(is_small, f == g);
        try testing.expectEqual(!is_small, l.sections.items[3].live);
        try testing.expectEqual(!is_small, l.sections.items[4].live);
        // The second definition of f lost.
        try testing.expectEqual(Section.State.dropped, l.sections.items[5].state);
        try testing.expectEqual(f, 0x1005 +% read32(image.at(0x1001), 0));
        try testing.expectEqual(g, 0x100a +% read32(image.at(0x1006), 0));
    }
}

test "the largest COMDAT section wins, equal ones have to be equal" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    for ([_]u8{ select.largest, select.same_size, select.exact_match, select.no_duplicates }) |selection| {
        const a: TestObject = .{
            .sections = &.{
                .{ .name = ".text", .data = &.{0xc3}, .flags = text_flags },
                .{ .name = ".rdata", .data = "small", .selection = selection },
            },
            .symbols = &.{
                .{ .name = "mainCRTStartup", .section = 1 },
                .{ .name = "x", .section = 2 },
            },
        };
        const b: TestObject = .{
            .sections = &.{.{ .name = ".rdata", .data = "large one", .selection = selection }},
            .symbols = &.{.{ .name = "x", .section = 1 }},
        };
        var l: Linker = try .init(arena, test_options);
        try l.addInput(.{ .path = "a.obj", .bytes = try a.build(arena) });
        try l.addInput(.{ .path = "b.obj", .bytes = try b.build(arena) });
        switch (selection) {
            select.largest => {
                const image = try linkTest(&l);
                try testing.expectEqualStrings("large one", image.at(l.symbolRva(l.find("x").?))[0..9]);
            },
            select.same_size => try expectError(&l, "another size"),
            select.exact_match => try expectError(&l, "other contents"),
            else => try expectError(&l, "defined more than once: in a.obj and in b.obj"),
        }
    }
}

test "the newest COMDAT section wins" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const user: TestObject = .{
        .sections = &.{.{ .name = ".text", .data = &.{0xc3}, .flags = text_flags }},
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1 },
            .{ .name = "x" },
        },
    };
    const names = [_][]const u8{ "old", "new", "mid" };
    const times = [_]u32{ 100, 300, 200 };
    var l: Linker = try .init(arena, test_options);
    try l.addInput(.{ .path = "user.obj", .bytes = try user.build(arena) });
    for (names, times) |name, time| {
        const object: TestObject = .{
            .sections = &.{.{ .name = ".rdata", .data = name, .selection = select.newest }},
            .symbols = &.{.{ .name = "x", .section = 1 }},
        };
        const bytes = try object.build(arena);
        write32(bytes, 4, time);
        try l.addInput(.{ .path = name, .bytes = bytes });
    }
    const image = try linkTest(&l);
    try testing.expectEqualStrings("new", image.at(l.symbolRva(l.find("x").?))[0..3]);
}

test "members of a thin archive" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const user: TestObject = .{
        .sections = &.{.{
            .name = ".text",
            .data = &.{ 0xe9, 0, 0, 0, 0 },
            .flags = text_flags,
            .relocs = &.{.{ .offset = 1, .symbol = 3, .type = 4 }},
        }},
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1 },
            .{ .name = "f" },
        },
    };
    const member: TestObject = .{
        .sections = &.{.{ .name = ".text", .data = &.{ 0x90, 0xc3 }, .flags = text_flags }},
        .symbols = &.{.{ .name = "f", .section = 1, .value = 1 }},
    };
    const Files = struct {
        bytes: []const u8,

        fn read(context: *anyopaque, archive: []const u8, name: []const u8) Error!?[]const u8 {
            const files: *@This() = @ptrCast(@alignCast(context));
            if (!std.mem.eql(u8, archive, "libs/thin.a") or !std.mem.eql(u8, name, "objects/f.obj")) return null;
            return files.bytes;
        }
    };
    var files: Files = .{ .bytes = try member.build(arena) };

    // The table of long names, and only the header of the member.
    var archive: std.ArrayList(u8) = .empty;
    try archive.appendSlice(arena, "!<thin>\n");
    try testMember(arena, &archive, "//", "objects/f.obj/\n");
    try archive.appendSlice(arena, try arena.print("{s:<16}{d:<12}{s:<6}{s:<6}{s:<8}{d:<10}`\n", .{
        "/0", 0, "", "", "0", files.bytes.len,
    }));

    for ([_]bool{ true, false }) |is_whole| {
        var options = test_options;
        options.member_reader = .{ .context = &files, .read = Files.read };
        var l: Linker = try .init(arena, options);
        try l.addInput(.{ .path = "user.obj", .bytes = try user.build(arena) });
        try l.addInput(.{ .path = "libs/thin.a", .bytes = archive.items, .whole_archive = is_whole });
        const image = try linkTest(&l);
        try testing.expectEqual(l.symbolRva(l.find("f").?), 0x1005 +% read32(image.at(0x1001), 0));
    }
    var l: Linker = try .init(arena, test_options);
    try testing.expectError(error.LinkFailure, l.addInput(.{ .path = "libs/thin.a", .bytes = archive.items }));
}

test "resources of several objects" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var l: Linker = try .init(arena, test_options);
    for ([_]u16{ 2, 1 }) |number| {
        var one = [_]resources.Resource{.{
            .type = .{ .number = 10 },
            .name = .{ .number = number },
            .language = 0x409,
            .data = "data",
        }};
        const built = try resources.build(arena, &one);
        // Its first section has the symbols 0 and 1.
        const object: TestObject = .{
            .sections = &.{
                .{
                    .name = ".rsrc$01",
                    .data = built.bytes,
                    .relocs = &.{.{ .offset = built.fixups[0], .symbol = 0, .type = 3 }},
                },
                .{ .name = ".text", .data = &.{0xc3}, .flags = text_flags },
            },
            .symbols = &.{
                .{ .name = if (number == 1) "mainCRTStartup" else "other", .section = 2 },
            },
        };
        try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
    }
    const image = try linkTest(&l);
    try testing.expectEqual(@as(usize, 2), l.resource_list.items.len);
    const start, _ = image.directoryAt(directory.resource);
    const tree = image.at(start);
    // One type with two names in order.
    try testing.expectEqual(@as(u16, 1), read16(tree, 14));
    try testing.expectEqual(@as(u32, 10), read32(tree, 16));
    const names = tree[read32(tree, 20) & 0x7fff_ffff ..];
    try testing.expectEqual(@as(u16, 2), read16(names, 14));
    try testing.expectEqual(@as(u32, 1), read32(names, 16));
    try testing.expectEqual(@as(u32, 2), read32(names, 24));
    const languages = tree[read32(names, 28) & 0x7fff_ffff ..];
    const leaf = tree[read32(languages, 20)..];
    try testing.expectEqual(@as(u32, 4), read32(leaf, 4));
    try testing.expectEqualStrings("data", image.at(read32(leaf, 0))[0..4]);
}

test "weak, common and absolute symbols" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const a: TestObject = .{
        .sections = &.{
            .{
                .name = ".text",
                .data = &@as([4]u8, @splat(0xc3)),
                .flags = text_flags,
            },
            .{
                .name = ".data",
                .data = &@as([32]u8, @splat(0)),
                .flags = data_flags,
                .relocs = &.{
                    .{ .offset = 0, .symbol = 6, .type = 1 },
                    .{ .offset = 8, .symbol = 8, .type = 1 },
                    .{ .offset = 16, .symbol = 10, .type = 1 },
                    .{ .offset = 24, .symbol = 11, .type = 1 },
                },
            },
        },
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1 }, // 4
            .{ .name = "fallback", .section = 1, .value = 1 }, // 5
            .{ .name = "missing", .fallback = 5 }, // 6 and 7
            .{ .name = "present", .fallback = 5 }, // 8 and 9
            .{ .name = "common", .value = 24 }, // 10
            .{ .name = "number", .section = -1, .value = 77 }, // 11
        },
    };
    const b: TestObject = .{
        .sections = &.{.{ .name = ".text", .data = &.{ 0x90, 0x90 }, .flags = text_flags }},
        .symbols = &.{
            .{ .name = "present", .section = 1, .value = 1 },
            .{ .name = "common", .value = 100 },
        },
    };
    var l: Linker = try .init(arena, test_options);
    try l.addInput(.{ .path = "a.obj", .bytes = try a.build(arena) });
    try l.addInput(.{ .path = "b.obj", .bytes = try b.build(arena) });
    const image = try linkTest(&l);
    const data = image.at(l.sections.items[1].rva);
    try testing.expectEqual(@as(u64, 0x1_4000_1001), read64(data, 0));
    try testing.expectEqual(@as(u64, 0x1_4000_1005), read64(data, 8));
    const common = l.symbols.items[l.find("common").?];
    try testing.expectEqual(@as(u32, 100), l.sections.items[common.section].size);
    try testing.expectEqual(@as(u64, 0x1_4000_0000) + l.symbolRva(l.find("common").?), read64(data, 16));
    try testing.expectEqual(@as(u64, 77), read64(data, 24));
}

fn testArchive(arena: Allocator, with_index: bool, members: []const []const u8, names: []const []const u8, owners: []const u8) ![]u8 {
    var file: std.ArrayList(u8) = .empty;
    try file.appendSlice(arena, "!<arch>\n");
    var index: std.ArrayList(u8) = .empty;
    try index.appendNTimes(arena, 0, 4 + (4 * names.len));
    for (names) |name| {
        try index.appendSlice(arena, name);
        try index.append(arena, 0);
    }
    std.mem.writeInt(u32, index.items[0..4], @intCast(names.len), .big);
    const index_at = file.items.len;
    if (with_index) try testMember(arena, &file, "/", index.items);
    for (members, 0..) |member, m| {
        const at: u32 = @intCast(file.items.len);
        for (owners, 0..) |owner, i| {
            if (owner == m) std.mem.writeInt(u32, index.items[4 + (4 * i) ..][0..4], at, .big);
        }
        try testMember(arena, &file, "member.obj/", member);
    }
    if (with_index) @memcpy(file.items[index_at + 60 ..][0..index.items.len], index.items);
    return file.items;
}

fn testMember(arena: Allocator, file: *std.ArrayList(u8), name: []const u8, bytes: []const u8) !void {
    try file.appendSlice(arena, try arena.print("{s:<16}{d:<12}{s:<6}{s:<6}{s:<8}{d:<10}`\n", .{
        name, 0, "", "", "0", bytes.len,
    }));
    try file.appendSlice(arena, bytes);
    if (bytes.len % 2 != 0) try file.append(arena, '\n');
}

fn testImport(arena: Allocator, machine: Machine, symbol: []const u8, dll: []const u8, import_type: u16, name_type: u16, hint: u16) ![]u8 {
    var bytes: std.ArrayList(u8) = .empty;
    try bytes.appendNTimes(arena, 0, 20);
    write16(bytes.items, 2, 0xffff);
    write16(bytes.items, 6, @backingInt(machine));
    write32(bytes.items, 12, @intCast(symbol.len + dll.len + 2));
    write16(bytes.items, 16, hint);
    write16(bytes.items, 18, import_type | (name_type << 2));
    try bytes.appendSlice(arena, symbol);
    try bytes.append(arena, 0);
    try bytes.appendSlice(arena, dll);
    try bytes.append(arena, 0);
    return bytes.items;
}

const import_user: TestObject = .{
    .sections = &.{
        .{
            .name = ".text",
            // call f; call [__imp_g]
            .data = &.{ 0xe8, 0, 0, 0, 0, 0xff, 0x15, 0, 0, 0, 0 },
            .flags = text_flags,
            .relocs = &.{
                .{ .offset = 1, .symbol = 3, .type = 4 },
                .{ .offset = 7, .symbol = 4, .type = 4 },
            },
        },
    },
    .symbols = &.{
        .{ .name = "mainCRTStartup", .section = 1 },
        .{ .name = "f" },
        .{ .name = "__imp_g" },
    },
};

test "imports by name and by number from an archive" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const members = [_][]const u8{
        try testImport(arena, .x86_64, "f", "One.dll", 0, 1, 5),
        try testImport(arena, .x86_64, "g", "two.dll", 0, 0, 9),
        try testImport(arena, .x86_64, "unused", "three.dll", 0, 1, 0),
    };
    for ([_]bool{ true, false }) |with_index| {
        const archive = try testArchive(
            arena,
            with_index,
            &members,
            &.{ "__imp_f", "f", "__imp_g", "g", "__imp_unused", "unused" },
            &.{ 0, 0, 1, 1, 2, 2 },
        );
        var l: Linker = try .init(arena, test_options);
        try l.addInput(.{ .path = "a.obj", .bytes = try import_user.build(arena) });
        try l.addInput(.{ .path = "libs.lib", .bytes = archive });
        const image = try linkTest(&l);

        const imports, const imports_size = image.directoryAt(directory.imports);
        try testing.expectEqual(@as(u32, 60), imports_size);
        const slots, const slots_size = image.directoryAt(directory.iat);
        try testing.expectEqual(@as(u32, 32), slots_size);
        const table = image.at(imports);
        try testing.expectEqualStrings("One.dll", image.string(read32(table, 12)));
        try testing.expectEqualStrings("two.dll", image.string(read32(table, 20 + 12)));
        try testing.expectEqual(slots, read32(table, 16));
        try testing.expectEqual(slots + 16, read32(table, 20 + 16));
        try testing.expect(std.mem.allEqual(u8, table[40..60], 0));

        const hint_name = read32(image.at(slots), 0);
        try testing.expectEqual(@as(u16, 5), read16(image.at(hint_name), 0));
        try testing.expectEqualStrings("f", image.string(hint_name + 2));
        try testing.expectEqual(read64(image.at(slots), 0), read64(image.at(read32(table, 0)), 0));
        try testing.expectEqual((@as(u64, 1) << 63) | 9, read64(image.at(slots + 16), 0));

        // The first call goes to a jump through the slot, the second one reads the slot.
        const jump = 0x1005 + read32(image.at(0x1001), 0);
        try testing.expectEqual(@as(u16, 0x25ff), read16(image.at(jump), 0));
        try testing.expectEqual(slots, jump + 6 + read32(image.at(jump + 2), 0));
        try testing.expectEqual(slots + 16, 0x100b + read32(image.at(0x1007), 0));
    }
}

test "the library that the program names goes before others" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    for ([_]bool{ true, false }) |with_index| {
        var options = test_options;
        options.import_hints = &.{.{ .symbol = "f", .library = "two", .is_code = true }};
        var l: Linker = try .init(arena, options);
        try l.addInput(.{ .path = "a.obj", .bytes = try import_user.build(arena) });
        for ([_][]const u8{ "one.dll", "Two.dll", "three.dll" }) |dll| {
            const members = [_][]const u8{
                try testImport(arena, .x86_64, "f", dll, 0, 1, 0),
                try testImport(arena, .x86_64, "g", dll, 0, 1, 0),
            };
            const archive = try testArchive(arena, with_index, &members, &.{ "__imp_f", "f", "__imp_g", "g" }, &.{ 0, 0, 1, 1 });
            try l.addInput(.{ .path = dll, .bytes = archive });
        }
        const image = try linkTest(&l);
        const imports, _ = image.directoryAt(directory.imports);
        const table = image.at(imports);
        for ([_][]const u8{ "Two.dll", "one.dll" }, [_][]const u8{ "f", "g" }) |dll, name| {
            const entry = for (0..2) |i| {
                if (std.mem.eql(u8, image.string(read32(table, 20 * i + 12)), dll)) break table[20 * i ..];
            } else return error.TestUnexpectedResult;
            try testing.expectEqualStrings(name, image.string(read32(image.at(read32(entry, 0)), 0) + 2));
        }
    }
}

test "tables for control flow guard" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    // The parts of the load configuration that the linker fills, in any place.
    const object: TestObject = .{
        .sections = &.{
            .{ .name = ".text", .data = &.{ 0xc3, 0xc3, 0xc3 }, .flags = text_flags },
            .{
                .name = ".rdata",
                .data = &@as([148]u8, @splat(0)),
                .relocs = &.{
                    .{ .offset = 128, .symbol = 10, .type = 1 },
                    .{ .offset = 136, .symbol = 11, .type = 1 },
                    .{ .offset = 144, .symbol = 12, .type = 2 },
                },
            },
            .{ .name = ".gfids$y", .data = &.{ 8, 0, 0, 0 } },
        },
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1, .is_function = true }, // 6
            .{ .name = "unused", .section = 1, .value = 1, .is_function = true },
            .{ .name = "target", .section = 1, .value = 2, .is_function = true },
            .{ .name = "_load_config_used", .section = 2 },
            .{ .name = "__guard_fids_table" }, // 10
            .{ .name = "__guard_fids_count" },
            .{ .name = "__guard_flags" },
        },
    };
    for ([_]bool{ true, false }) |is_guarded| {
        var options = test_options;
        options.guard_control_flow = is_guarded;
        var l: Linker = try .init(arena, options);
        try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
        const image = try linkTest(&l);
        const config = image.at(l.symbolRva(l.find("_load_config_used").?));
        try testing.expectEqual(is_guarded, read16(image.optional(), 70) & 0x4000 != 0);
        try testing.expectEqual(@as(u64, if (is_guarded) 2 else 0), read64(config, 136));
        try testing.expectEqual(is_guarded, read32(config, 144) & 0x400 != 0);
        if (!is_guarded) {
            try testing.expectEqual(@as(u64, 0), read64(config, 128));
            continue;
        }
        // The entry point and the function in the list, sorted.
        const table = image.at(@intCast(read64(config, 128) - 0x1_4000_0000));
        try testing.expectEqual(@as(u32, 0x1000), read32(table, 0));
        try testing.expectEqual(@as(u32, 0x1002), read32(table, 4));
    }
}

test "delayed imports" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var options = test_options;
    options.delay_load = &.{"one"};
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try import_user.build(arena) });
    try l.addInput(.{ .path = "f", .bytes = try testImport(arena, .x86_64, "f", "one.dll", 0, 1, 0) });
    try l.addInput(.{ .path = "g", .bytes = try testImport(arena, .x86_64, "g", "two.dll", 0, 1, 0) });
    const helper: TestObject = .{
        .sections = &.{.{ .name = ".text", .data = &.{0xc3}, .flags = text_flags }},
        .symbols = &.{.{ .name = "__delayLoadHelper2", .section = 1 }},
    };
    try l.addInput(.{ .path = "delayimp.obj", .bytes = try helper.build(arena) });
    const image = try linkTest(&l);
    const delayed, const size = image.directoryAt(directory.delay_import);
    try testing.expectEqual(@as(u32, 64), size);
    try testing.expectEqualStrings("one.dll", image.string(read32(image.at(delayed), 4)));
    const slot = read32(image.at(delayed), 12);
    const thunk: u32 = @intCast(read64(image.at(slot), 0) - 0x1_4000_0000);
    try testing.expectEqual(slot, thunk + 7 + read32(image.at(thunk + 3), 0));
    // The function that calls the helper can be unwound.
    _, const unwind_size = image.directoryAt(directory.exception);
    try testing.expectEqual(@as(u32, 12), unwind_size);
}

test "exports with names, numbers and forwards" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const object: TestObject = .{
        .sections = &.{
            .{ .name = ".text", .data = &.{ 0xc3, 0xc3 }, .flags = text_flags },
            .{
                .name = ".drectve",
                .data = "/EXPORT:beta=second,@7 -export:alpha",
                .flags = scn.info | scn.remove,
            },
        },
        .symbols = &.{
            .{ .name = "alpha", .section = 1, .is_function = true },
            .{ .name = "second", .section = 1, .value = 1, .is_function = true },
        },
    };
    var options = test_options;
    options.is_dll = true;
    options.name = "test.dll";
    options.exports = &.{
        .{ .name = "gone", .symbol = "gone", .forward = "KERNEL32.Sleep" },
        .{ .name = "hidden", .symbol = "alpha", .ordinal = 5, .no_name = true },
    };
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
    const image = try linkTest(&l);

    const start, const size = image.directoryAt(directory.exports);
    const table = image.at(start);
    try testing.expectEqualStrings("test.dll", image.string(read32(table, 12)));
    try testing.expectEqual(@as(u32, 5), read32(table, 16));
    try testing.expectEqual(@as(u32, 5), read32(table, 20));
    try testing.expectEqual(@as(u32, 3), read32(table, 24));
    const functions = image.at(read32(table, 28));
    const names = image.at(read32(table, 32));
    const numbers = image.at(read32(table, 36));
    for ([_][]const u8{ "alpha", "beta", "gone" }, 0..) |name, i| {
        try testing.expectEqualStrings(name, image.string(read32(names, 4 * i)));
    }
    try testing.expectEqual(@as(u32, 0x1000), read32(functions, 4 * @as(usize, read16(numbers, 0))));
    try testing.expectEqual(@as(u32, 0x1001), read32(functions, 4 * 2));
    try testing.expectEqual(@as(u32, 0x1000), read32(functions, 0));
    try testing.expectEqual(@as(u32, 0), read32(functions, 4));
    // A forward is an address inside of the table.
    const forward = read32(functions, 4 * @as(usize, read16(numbers, 4)));
    try testing.expect(forward > start and forward < start + size);
    try testing.expectEqualStrings("KERNEL32.Sleep", image.string(forward));
    try testing.expect(read16(image.header(), 18) & 0x2000 != 0);
    try testing.expectEqual(@as(u32, 0), image.entry());
}

test "thread-local variables without a C runtime, and sorted unwind data" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const object: TestObject = .{
        .sections = &.{
            .{
                .name = ".text",
                .data = &.{ 0xc3, 0xc3, 0, 0, 0, 0 },
                .flags = text_flags,
                .relocs = &.{.{ .offset = 2, .symbol = 8, .type = 0xb }},
            },
            .{ .name = ".tls$", .data = "tls!", .flags = data_flags },
            .{
                .name = ".pdata",
                .data = &@as([24]u8, @splat(0)),
                .relocs = &.{
                    .{ .offset = 0, .symbol = 9, .type = 3 },
                    .{ .offset = 12, .symbol = 6, .type = 3 },
                },
            },
        },
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1 }, // 6
            .{ .name = "_tls_index" }, // 7
            .{ .name = "variable", .section = 2 }, // 8
            .{ .name = "second", .section = 1, .value = 1 }, // 9
        },
    };
    var l: Linker = try .init(arena, test_options);
    try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
    const image = try linkTest(&l);

    const tls, const tls_size = image.directoryAt(directory.tls);
    try testing.expectEqual(@as(u32, 40), tls_size);
    const table = image.at(tls);
    const start: u32 = @intCast(read64(table, 0) - 0x1_4000_0000);
    const offset = read32(image.at(0x1002), 0);
    try testing.expectEqualStrings("tls!", image.at(start + offset)[0..4]);
    try testing.expectEqual(@as(u64, start) + offset + 4 + 0x1_4000_0000, read64(table, 8));
    // Aligned to 8 because of the pointer in front.
    try testing.expectEqual(@as(u32, 0x0040_0000), read32(table, 36));

    const pdata, const pdata_size = image.directoryAt(directory.exception);
    try testing.expectEqual(@as(u32, 24), pdata_size);
    try testing.expectEqual(@as(u32, 0x1000), read32(image.at(pdata), 0));
    try testing.expectEqual(@as(u32, 0x1001), read32(image.at(pdata), 12));
}

test "unwind data of functions that are not used" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const object: TestObject = .{
        .sections = &.{
            .{ .name = ".text$a", .data = &.{0xc3}, .flags = text_flags, .selection = select.no_duplicates },
            .{ .name = ".text$b", .data = &.{0xcc}, .flags = text_flags, .selection = select.no_duplicates },
            .{ .name = ".text$c", .data = &.{ 0x90, 0xc3 }, .flags = text_flags, .selection = select.no_duplicates },
            .{
                .name = ".pdata",
                .data = &@as([36]u8, @splat(0)),
                .relocs = &.{
                    .{ .offset = 0, .symbol = 8, .type = 3 },
                    .{ .offset = 12, .symbol = 9, .type = 3 },
                    .{ .offset = 24, .symbol = 10, .type = 3 },
                },
            },
        },
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1 }, // 8
            .{ .name = "unused", .section = 2 }, // 9
            .{ .name = "used", .section = 3 }, // 10
        },
    };
    var options = test_options;
    options.gc_sections = true;
    options.include = &.{"used"};
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
    const image = try linkTest(&l);
    const pdata, const size = image.directoryAt(directory.exception);
    try testing.expectEqual(@as(u32, 24), size);
    const used = l.symbolRva(l.find("used").?);
    const start = l.symbolRva(l.find("mainCRTStartup").?);
    try testing.expectEqual(@min(used, start), read32(image.at(pdata), 0));
    try testing.expectEqual(@max(used, start), read32(image.at(pdata), 12));
}

test "ARM64 relocations" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var code: [28]u8 = undefined;
    for ([_]u32{
        0x90000000, // adrp x0, value
        0x91001000, // add x0, x0, value + 4
        0xf9400001, // ldr x1, [x0, value]
        0x94000000, // bl next
        0x54000000, // b.eq next
        0x36000000, // tbz w0, #0, next
        0xd65f03c0, // next: ret
    }, 0..) |word, i| write32(&code, 4 * i, word);
    const object: TestObject = .{
        .machine = .aarch64,
        .sections = &.{
            .{
                .name = ".text",
                .data = &code,
                .flags = text_flags,
                .relocs = &.{
                    .{ .offset = 0, .symbol = 5, .type = 4 },
                    .{ .offset = 4, .symbol = 5, .type = 6 },
                    .{ .offset = 8, .symbol = 5, .type = 7 },
                    .{ .offset = 12, .symbol = 6, .type = 3 },
                    .{ .offset = 16, .symbol = 6, .type = 0xf },
                    .{ .offset = 20, .symbol = 6, .type = 0x10 },
                },
            },
            .{ .name = ".data", .data = &@as([32]u8, @splat(0)), .flags = data_flags },
        },
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1 },
            .{ .name = "value", .section = 2, .value = 16 },
            .{ .name = "next", .section = 1, .value = 24 },
        },
    };
    var options = test_options;
    options.machine = .aarch64;
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
    const image = try linkTest(&l);
    const text = image.at(0x1000);
    // One page further.
    try testing.expectEqual(@as(u32, 0xb0000000), read32(text, 0));
    try testing.expectEqual(@as(u32, 0x91001000 + (16 << 10)), read32(text, 4));
    try testing.expectEqual(@as(u32, 0xf9400001 + (2 << 10)), read32(text, 8));
    try testing.expectEqual(@as(u32, 0x94000003), read32(text, 12));
    try testing.expectEqual(@as(u32, 0x54000000 + (2 << 5)), read32(text, 16));
    try testing.expectEqual(@as(u32, 0x36000000 + (1 << 5)), read32(text, 20));
}

test "32-bit x86: relocations, exception handlers and decorated names" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    for ([_]enum { handler, no_handler, unsafe }{ .handler, .no_handler, .unsafe }) |case| {
        const object: TestObject = .{
            .machine = .x86,
            .sections = &.{
                .{
                    .name = ".text",
                    // call handler; mov eax, [__load_config_used]; ret; handler: ret; f: ret 8
                    .data = &.{ 0xe8, 0, 0, 0, 0, 0xa1, 0, 0, 0, 0, 0xc3, 0xc3, 0xc2, 8, 0 },
                    .flags = text_flags,
                    .relocs = &.{
                        .{ .offset = 1, .symbol = 7, .type = 0x14 },
                        .{ .offset = 6, .symbol = 8, .type = 6 },
                    },
                },
                .{
                    .name = ".rdata",
                    .data = &@as([72]u8, @splat(0)),
                    .relocs = &.{
                        .{ .offset = 64, .symbol = 9, .type = 6 },
                        .{ .offset = 68, .symbol = 10, .type = 6 },
                    },
                },
                .{ .name = ".sxdata", .data = if (case == .no_handler) "" else &.{ 7, 0, 0, 0 }, .flags = scn.info },
            },
            .symbols = &.{
                .{ .name = "_mainCRTStartup", .section = 1, .is_function = true },
                .{ .name = "_handler", .section = 1, .value = 11, .is_function = true },
                .{ .name = "__load_config_used", .section = 2 },
                .{ .name = "___safe_se_handler_table" },
                .{ .name = "___safe_se_handler_count" },
                .{ .name = "@feat.00", .section = -1, .value = @intFromBool(case != .unsafe), .class = RawSymbol.static },
                .{ .name = "_f@8", .section = 1, .value = 12, .is_function = true },
            },
        };
        var options = test_options;
        options.machine = .x86;
        options.exports = &.{.{ .name = "f", .symbol = "f" }};
        var l: Linker = try .init(arena, options);
        try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
        const image = try linkTest(&l);
        const text = image.at(0x1000);
        const config = l.symbolRva(l.find("__load_config_used").?);
        try testing.expectEqual(@as(u32, 6), read32(text, 1));
        try testing.expectEqual(0x40_0000 + config, read32(text, 6));

        // The first address to change is that in the code: type 3, offset 6.
        const base_relocs, _ = image.directoryAt(directory.base_reloc);
        try testing.expectEqual(@as(u32, 0x1000), read32(image.at(base_relocs), 0));
        try testing.expectEqual(@as(u16, 0x3006), read16(image.at(base_relocs), 8));

        const has_table = case == .handler;
        const table = read32(image.at(config), 64);
        const count = read32(image.at(config), 68);
        try testing.expectEqual(@as(u32, @intFromBool(has_table)), count);
        if (has_table) try testing.expectEqual(@as(u32, 0x100b), read32(image.at(table - 0x40_0000), 0));
        if (case == .unsafe) try testing.expectEqual(@as(u32, 0), table);
        // IMAGE_DLLCHARACTERISTICS_NO_SEH
        try testing.expectEqual(case == .no_handler, read16(image.optional(), 70) & 0x400 != 0);

        const exports, _ = image.directoryAt(directory.exports);
        const functions = read32(image.at(exports), 28);
        try testing.expectEqual(@as(u32, 0x100c), read32(image.at(functions), 0));
        const names = read32(image.at(exports), 32);
        try testing.expectEqualStrings("f", image.string(read32(image.at(names), 0)));
    }
}

test "32-bit x86: a function of a library that is not declared with its arguments" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const object: TestObject = .{
        .machine = .x86,
        .sections = &.{.{
            .name = ".text",
            .data = &.{ 0xe8, 0, 0, 0, 0 },
            .flags = text_flags,
            .relocs = &.{.{ .offset = 1, .symbol = 3, .type = 0x14 }},
        }},
        .symbols = &.{
            .{ .name = "_mainCRTStartup", .section = 1 },
            .{ .name = "_ExitProcess@4" },
        },
    };
    var options = test_options;
    options.machine = .x86;
    options.import_hints = &.{.{ .symbol = "_ExitProcess", .name = "ExitProcess", .library = "kernel32", .is_code = true }};
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
    const image = try linkTest(&l);
    const imports, _ = image.directoryAt(directory.imports);
    try testing.expectEqualStrings("kernel32.dll", image.string(read32(image.at(imports), 12)));
    const slots, _ = image.directoryAt(directory.iat);
    try testing.expectEqualStrings("ExitProcess", image.string(read32(image.at(slots), 0) + 2));
    // jmp [slot]
    const jump = 0x1005 +% read32(image.at(0x1001), 0);
    try testing.expectEqual(@as(u16, 0x25ff), read16(image.at(jump), 0));
    try testing.expectEqual(0x40_0000 + slots, read32(image.at(jump + 2), 0));
}

test "ARM64 calls that are too far go through other code" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var near: [12]u8 = undefined;
    write32(&near, 0, 0x94000000); // bl far
    write32(&near, 4, 0x94000000); // bl far
    write32(&near, 8, 0xd65f03c0);
    var far: [8]u8 = undefined;
    write32(&far, 0, 0x94000000); // bl mainCRTStartup
    write32(&far, 4, 0xd65f03c0);
    const between = try arena.alloc(u8, 0x18_0000);
    @memset(between, 0);
    const object: TestObject = .{
        .machine = .aarch64,
        .sections = &.{
            .{ .name = ".text", .data = &near, .flags = text_flags, .relocs = &.{
                .{ .offset = 0, .symbol = 7, .type = 3 },
                .{ .offset = 4, .symbol = 7, .type = 3 },
            } },
            .{ .name = ".text", .data = between, .flags = text_flags },
            .{ .name = ".text", .data = &far, .flags = text_flags, .relocs = &.{
                .{ .offset = 0, .symbol = 6, .type = 3 },
            } },
        },
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1 },
            .{ .name = "far", .section = 3 },
        },
    };
    var options = test_options;
    options.machine = .aarch64;
    options.branch_reach = 1 << 20;
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
    const image = try linkTest(&l);
    const text = image.at(0x1000);
    // Both calls use the same detour, right behind their function.
    try testing.expectEqual(@as(u32, 0x94000003), read32(text, 0));
    try testing.expectEqual(@as(u32, 0x94000002), read32(text, 4));
    // `far` is at 0x181018.
    try testing.expectEqual(@as(u32, 0x90000c10), read32(text, 12));
    try testing.expectEqual(@as(u32, 0x91006210), read32(text, 16));
    try testing.expectEqual(@as(u32, 0xd61f0200), read32(text, 20));
    const second = image.at(0x18_1018);
    try testing.expectEqual(@as(u32, 0x94000002), read32(second, 0));
    // To the page of the start, 0x180 pages back.
    try testing.expectEqual(@as(u32, 0x90fff410), read32(second, 8));
    try testing.expectEqual(@as(u32, 0x91000210), read32(second, 12));
}

test "MinGW: data of a dynamic library without a declaration" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const object: TestObject = .{
        .sections = &.{
            .{ .name = ".text", .data = &.{0xc3}, .flags = text_flags },
            .{
                .name = ".data",
                .data = &@as([32]u8, @splat(0)),
                .flags = data_flags,
                .relocs = &.{
                    .{ .offset = 0, .symbol = 6, .type = 1 },
                    .{ .offset = 8, .symbol = 7, .type = 3 },
                    .{ .offset = 12, .symbol = 8, .type = 3 },
                    .{ .offset = 16, .symbol = 9, .type = 1 },
                },
            },
        },
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1 }, // 4
            .{ .name = "_pei386_runtime_relocator", .section = 1 }, // 5
            .{ .name = "value" }, // 6
            .{ .name = "__RUNTIME_PSEUDO_RELOC_LIST__" }, // 7
            .{ .name = "__RUNTIME_PSEUDO_RELOC_LIST_END__" }, // 8
            .{ .name = "__CTOR_LIST__" }, // 9
        },
    };
    var options = test_options;
    options.is_mingw = true;
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
    try l.addInput(.{ .path = "v", .bytes = try testImport(arena, .x86_64, "value", "one.dll", 1, 1, 0) });
    const image = try linkTest(&l);
    const data = l.sections.items[1].rva;
    const slot, _ = image.directoryAt(directory.iat);
    try testing.expectEqual(@as(u64, 0x1_4000_0000) + slot, read64(image.at(data), 0));
    const list = read32(image.at(data), 8);
    try testing.expectEqual(list + 24, read32(image.at(data), 12));
    try testing.expectEqual(@as(u32, 1), read32(image.at(list), 8));
    try testing.expectEqual(slot, read32(image.at(list), 12));
    try testing.expectEqual(data, read32(image.at(list), 16));
    try testing.expectEqual(@as(u32, 64), read32(image.at(list), 20));
    const constructors: u32 = @intCast(read64(image.at(data), 16) - 0x1_4000_0000);
    try testing.expectEqual(@as(u64, std.math.maxInt(u64)), read64(image.at(constructors), 0));
    try testing.expectEqual(@as(u64, 0), read64(image.at(constructors), 8));
}

test "what goes wrong is said" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    {
        var l: Linker = try .init(arena, test_options);
        try l.addInput(.{ .path = "a.obj", .bytes = try import_user.build(arena) });
        try expectError(&l, "undefined symbol: f\n    referred to by a.obj, section .text");
    }
    {
        var options = test_options;
        options.force_unresolved = true;
        var l: Linker = try .init(arena, options);
        try l.addInput(.{ .path = "a.obj", .bytes = try import_user.build(arena) });
        // A call cannot reach the address 0 from here, and goes to the start of the image.
        const image = try linkTest(&l);
        try testing.expectEqual(@as(u32, 0), 0x1005 +% read32(image.at(0x1001), 0));
    }
    {
        var l: Linker = try .init(arena, test_options);
        try l.addInput(.{ .path = "a.obj", .bytes = "BC\xc0\xde and at least twenty bytes" });
        try expectError(&l, "LLVM bitcode");
    }
    {
        var options = test_options;
        options.machine = .aarch64;
        var l: Linker = try .init(arena, options);
        try l.addInput(.{ .path = "a.obj", .bytes = try import_user.build(arena) });
        try expectError(&l, "another processor");
    }
}

/// A start that calls `f`, and the functions `f` and `g` in sections of their own.
const three_functions: TestObject = .{
    .sections = &.{
        .{
            .name = ".text",
            .data = &.{ 0xe8, 0, 0, 0, 0, 0xc3 },
            .flags = text_flags,
            .relocs = &.{.{ .offset = 1, .symbol = 7, .type = 4 }},
        },
        .{ .name = ".text", .data = &.{ 0x90, 0xc3 }, .flags = text_flags, .selection = select.any },
        .{ .name = ".text", .data = &.{ 0x0f, 0x0b }, .flags = text_flags, .selection = select.any },
    },
    .symbols = &.{
        .{ .name = "mainCRTStartup", .section = 1, .is_function = true }, // 6
        .{ .name = "f", .section = 2, .is_function = true },
        .{ .name = "g", .section = 3, .is_function = true },
    },
};

test "an image with sections closer than a page" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var options = test_options;
    options.section_alignment = 32;
    options.file_alignment = 32;
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try three_functions.build(arena) });
    const image = try linkTest(&l);
    const text = image.sectionHeader(0);
    // Windows maps the whole file as it is.
    try testing.expectEqual(read32(text, 12), read32(text, 20));
    try testing.expectEqual(@as(u32, 32), read32(image.optional(), 32));
    try testing.expectEqual(@as(u32, 32), read32(image.optional(), 36));
}

test "the order of functions, and space in front of them" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var options = test_options;
    options.order = &.{ "g", "absent" };
    options.function_pad = 6;
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try three_functions.build(arena) });
    _ = try linkTest(&l);
    // 6 bytes, and up to the next multiple of 4.
    try testing.expectEqual(@as(u32, 0x1008), l.symbolRva(l.find("g").?));
    try testing.expectEqual(@as(u32, 0x1010), l.symbolRva(l.find("mainCRTStartup").?));
    try testing.expectEqual(@as(usize, 1), l.warnings.items.len);
    try testing.expect(std.mem.find(u8, l.warnings.items[0], "absent") != null);
}

test "symbols that options define, and functions with something around them" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const user: TestObject = .{
        .sections = &.{.{
            .name = ".text",
            .data = &.{ 0xe8, 0, 0, 0, 0, 0xe8, 0, 0, 0, 0 },
            .flags = text_flags,
            .relocs = &.{
                .{ .offset = 1, .symbol = 4, .type = 4 },
                .{ .offset = 6, .symbol = 5, .type = 4 },
            },
        }},
        .symbols = &.{
            .{ .name = "mainCRTStartup", .section = 1 }, // 2
            .{ .name = "number" },
            .{ .name = "f" }, // 4
            .{ .name = "__real_f" },
        },
    };
    const library: TestObject = .{
        .sections = &.{.{ .name = ".text", .data = &.{ 0xc3, 0xc3 }, .flags = text_flags }},
        .symbols = &.{
            .{ .name = "f", .section = 1 },
            .{ .name = "__wrap_f", .section = 1, .value = 1 },
        },
    };
    var options = test_options;
    options.wrap = &.{"f"};
    options.definitions = &.{ .{ "number", "0x1234" }, .{ "alias", "f" } };
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try user.build(arena) });
    try l.addInput(.{ .path = "b.obj", .bytes = try library.build(arena) });
    const image = try linkTest(&l);
    const f = l.symbolRva(l.find("f").?);
    try testing.expectEqual(f + 1, 0x1005 +% read32(image.at(0x1001), 0));
    try testing.expectEqual(f, 0x100a +% read32(image.at(0x1006), 0));
    try testing.expectEqual(@as(u64, 0x1234), l.symbols.items[l.find("number").?].value);
    try testing.expectEqual(f, l.symbolRva(l.find("alias").?));
}

test "the first of several definitions, if an option says so" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const second: TestObject = .{
        .sections = &.{.{ .name = ".text", .data = &.{0xcc}, .flags = text_flags }},
        .symbols = &.{.{ .name = "mainCRTStartup", .section = 1 }},
    };
    for ([_]bool{ true, false }) |is_forced| {
        var options = test_options;
        options.force_multiple = is_forced;
        var l: Linker = try .init(arena, options);
        try l.addInput(.{ .path = "a.obj", .bytes = try testProgram(arena) });
        try l.addInput(.{ .path = "b.obj", .bytes = try second.build(arena) });
        if (!is_forced) {
            try expectError(&l, "mainCRTStartup is defined more than once");
            continue;
        }
        const image = try linkTest(&l);
        try testing.expectEqual(@as(u8, 0xc3), image.at(image.entry())[0]);
        try testing.expectEqual(@as(usize, 1), l.warnings.items.len);
    }
}

test "a manifest in the image, and the shadow stack" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var options = test_options;
    options.manifest = .{
        .kind = .embedded,
        .execution_level = "level='requireAdministrator' uiAccess='false'",
        .dependencies = &.{"name='Some.Assembly'"},
    };
    options.cet_compatible = true;
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try testProgram(arena) });
    const image = try linkTest(&l);
    const start, const size = image.directoryAt(directory.resource);
    const tree = image.at(start)[0..size];
    try testing.expectEqual(@as(u32, resources.manifest_type), read32(tree, 16));
    const text_at = std.mem.find(u8, image.file, "<assembly").?;
    const text = image.file[text_at..];
    const level = std.mem.find(u8, text, "requireAdministrator").?;
    const dependency = std.mem.find(u8, text, "Some.Assembly").?;
    const end = std.mem.find(u8, text, "</assembly>").?;
    try testing.expect(level < end and dependency < end);

    const debug, const debug_size = image.directoryAt(directory.debug);
    try testing.expectEqual(@as(u32, 28), debug_size);
    const entry = image.at(debug);
    try testing.expectEqual(@as(u32, debug_type_ex_dll), read32(entry, 12));
    try testing.expectEqual(@as(u32, 1), read32(image.file, read32(entry, 24)));
}

test "map and definition file" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    var options = test_options;
    options.is_dll = true;
    options.entry = .disabled;
    options.exports = &.{ .{ .name = "f", .symbol = "f" }, .{ .name = "other", .symbol = "g" } };
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try three_functions.build(arena) });
    _ = try linkTest(&l);
    var map: std.Io.Writer.Allocating = .init(arena);
    try l.writeMap(&map.writer);
    try testing.expect(std.mem.find(u8, map.written(), "a.obj:(.text)") != null);
    try testing.expect(std.mem.find(u8, map.written(), "                mainCRTStartup\n") != null);
    var definitions: std.Io.Writer.Allocating = .init(arena);
    try l.writeDefinitions(&definitions.writer);
    try testing.expectEqualStrings(
        \\EXPORTS
        \\    "f" @1
        \\    "other" = "g" @2
        \\
    , definitions.written());
}

test "debug directory, build id and checksum" {
    var arena_instance: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    const object: TestObject = .{
        .sections = &.{
            .{ .name = ".text", .data = &.{0xc3}, .flags = text_flags },
            .{ .name = ".debug_info", .data = "dwarf", .flags = scn.initialized | scn.read | scn.discardable },
        },
        .symbols = &.{.{ .name = "mainCRTStartup", .section = 1 }},
    };
    var options = test_options;
    options.pdb_path = "test.pdb";
    options.reproducible = true;
    options.timestamp = null;
    options.dwarf = true;
    var l: Linker = try .init(arena, options);
    try l.addInput(.{ .path = "a.obj", .bytes = try object.build(arena) });
    const image = try linkTest(&l);
    const debug, const size = image.directoryAt(directory.debug);
    try testing.expectEqual(@as(u32, 56), size);
    const table = image.at(debug);
    const record = image.file[read32(table, 24)..];
    try testing.expectEqualStrings("RSDS", record[0..4]);
    try testing.expectEqualSlices(u8, &l.debug_guid, record[4..20]);
    try testing.expectEqualStrings("test.pdb", std.mem.sliceTo(record[24..], 0));
    try testing.expectEqual(l.timestamp, read32(image.header(), 4));

    // The long name is in the string table at the end.
    const last = image.sectionHeader(image.sectionCount() - 1);
    try testing.expectEqualStrings("/4", std.mem.sliceTo(last[0..8], 0));
    const strings = image.file[read32(image.header(), 8)..];
    try testing.expectEqualStrings(".debug_info", std.mem.sliceTo(strings[4..], 0));

    const copy = try arena.dupe(u8, image.file);
    const at = read32(copy, 0x3c) + 4 + 20 + 64;
    const sum = read32(copy, at);
    write32(copy, at, 0);
    try testing.expectEqual(checksum(copy), sum);
}

test {
    _ = directives;
    _ = resources;
}
