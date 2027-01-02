pub const Atom = @import("MachO/Atom.sig");
pub const DebugSymbols = @import("MachO/DebugSymbols.sig");
pub const Relocation = @import("MachO/Relocation.sig");

base: link.File,

all_inputs: std.ArrayList(link.Input),

rpath_list: []const []const u8,

/// Debug symbols bundle (or dSym).
d_sym: ?DebugSymbols = null,

/// A list of all input files.
/// Index of each input file also encodes the priority or precedence of one input file
/// over another.
files: std.MultiArrayList(File.Entry) = .empty,
/// Long-lived list of all file descriptors.
/// We store them globally rather than per actual File so that we can re-use
/// one file handle per every object file within an archive.
file_handles: std.ArrayList(File.Handle) = .empty,
zig_object: ?File.Index = null,
internal_object: ?File.Index = null,
objects: std.ArrayList(File.Index) = .empty,
dylibs: std.ArrayList(File.Index) = .empty,

segments: std.ArrayList(macho.segment_command_64) = .empty,
sections: std.MultiArrayList(Section) = .empty,
/// Populated by `allocateSections`.
header_size: ?u32 = null,

resolver: SymbolResolver = .{},
/// This table will be populated after `scanRelocs` has run.
/// Key is symbol index.
undefs: std.array_hash_map.Auto(SymbolResolver.Index, UndefRefs) = .empty,
undefs_mutex: std.Io.Mutex = .init,
dupes: std.array_hash_map.Auto(SymbolResolver.Index, std.ArrayList(File.Index)) = .empty,
dupes_mutex: std.Io.Mutex = .init,

dyld_info_cmd: macho.dyld_info_command = .{},
/// These two instead of `dyld_info_cmd` if `uses_chained_fixups`.
chained_fixups_cmd: macho.linkedit_data_command = .{ .cmd = .DYLD_CHAINED_FIXUPS },
exports_trie_cmd: macho.linkedit_data_command = .{ .cmd = .DYLD_EXPORTS_TRIE },
uses_chained_fixups: bool = false,
symtab_cmd: macho.symtab_command = .{},
dysymtab_cmd: macho.dysymtab_command = .{},
function_starts_cmd: macho.linkedit_data_command = .{ .cmd = .FUNCTION_STARTS },
data_in_code_cmd: macho.linkedit_data_command = .{ .cmd = .DATA_IN_CODE },
uuid_cmd: macho.uuid_command = .{ .uuid = @splat(0) },
codesig_cmd: macho.linkedit_data_command = .{ .cmd = .CODE_SIGNATURE },

pagezero_seg_index: ?u8 = null,
text_seg_index: ?u8 = null,
linkedit_seg_index: ?u8 = null,
text_sect_index: ?u8 = null,
data_sect_index: ?u8 = null,
got_sect_index: ?u8 = null,
stubs_sect_index: ?u8 = null,
stubs_helper_sect_index: ?u8 = null,
la_symbol_ptr_sect_index: ?u8 = null,
tlv_ptr_sect_index: ?u8 = null,
eh_frame_sect_index: ?u8 = null,
unwind_info_sect_index: ?u8 = null,
objc_stubs_sect_index: ?u8 = null,

thunks: std.ArrayList(Thunk) = .empty,

/// Output synthetic sections
symtab: std.ArrayList(macho.nlist_64) = .empty,
strtab: std.ArrayList(u8) = .empty,
indsymtab: Indsymtab = .{},
got: GotSection = .{},
stubs: StubsSection = .{},
stubs_helper: StubsHelperSection = .{},
objc_stubs: ObjcStubsSection = .{},
la_symbol_ptr: LaSymbolPtrSection = .{},
tlv_ptr: TlvPtrSection = .{},
rebase_section: Rebase = .{},
bind_section: Bind = .{},
weak_bind_section: WeakBind = .{},
lazy_bind_section: LazyBind = .{},
chained_fixups: Chained = .{},
export_trie: ExportTrie = .{},
unwind_info: UnwindInfo = .{},
data_in_code: DataInCode = .{},

/// Tracked loadable segments during incremental linking.
zig_text_seg_index: ?u8 = null,
zig_const_seg_index: ?u8 = null,
zig_data_seg_index: ?u8 = null,
zig_bss_seg_index: ?u8 = null,

/// Tracked section headers with incremental updates to Zig object.
zig_text_sect_index: ?u8 = null,
zig_const_sect_index: ?u8 = null,
zig_data_sect_index: ?u8 = null,
zig_bss_sect_index: ?u8 = null,

/// Tracked DWARF section headers that apply only when we emit relocatable.
/// For executable and loadable images, DWARF is tracked directly by dSYM bundle object.
debug_info_sect_index: ?u8 = null,
debug_abbrev_sect_index: ?u8 = null,
debug_str_sect_index: ?u8 = null,
debug_aranges_sect_index: ?u8 = null,
debug_line_sect_index: ?u8 = null,
debug_line_str_sect_index: ?u8 = null,
debug_loclists_sect_index: ?u8 = null,
debug_rnglists_sect_index: ?u8 = null,

has_tlv: AtomicBool = AtomicBool.init(false),
binds_to_weak: AtomicBool = AtomicBool.init(false),
weak_defines: AtomicBool = AtomicBool.init(false),

// Options
/// Size of the __PAGEZERO segment.
pagezero_size: ?u64,
/// Minimum space for future expansion of the load commands.
headerpad_size: ?u32,
/// Set enough space as if all paths were MATPATHLEN.
headerpad_max_install_names: bool,
/// Remove dylibs that are unreachable by the entry point or exported symbols.
dead_strip_dylibs: bool,
/// Treatment of undefined symbols
undefined_treatment: UndefinedTreatment,
/// TODO: delete this, libraries need to be resolved by the frontend instead
lib_directories: []const Directory,
/// Install name for the dylib.
/// TODO: unify with soname
install_name: ?[]const u8,
/// Path to entitlements file.
entitlements: ?Path,
compatibility_version: ?std.SemanticVersion,
/// Entry name
entry_name: ?[]const u8,
platform: Platform,
sdk_version: ?link.DarwinSdkVersion,
/// When set to true, the linker will hoist all dylibs including system dependent dylibs.
no_implicit_dylibs: bool = false,
/// Whether the linker should parse and always force load objects containing ObjC in archives.
// TODO: in Zig we currently take -ObjC as always on
force_load_objc: bool = true,
/// Whether local symbols should be discarded from the symbol table.
discard_local_symbols: bool = false,
options: Options = .{},
/// An option of the command line that only other linkers have.
unsupported_option: ?[]const u8,
print_map: bool,
/// Load commands of type `LC_LINKER_OPTION` that go into an object, each of them once. They belong to
/// the objects they are from.
linker_options: std.ArrayList([]const u8) = .empty,

/// Hot-code swapping state.
hot_state: if (is_hot_update_compatible) HotUpdateState else struct {} = .{},

/// When adding a new field, remember to update `hashAddFrameworks`.
pub const Framework = struct {
    needed: bool = false,
    weak: bool = false,
    path: Path,
};

pub fn hashAddFrameworks(man: *Cache.Manifest, hm: []const Framework) !void {
    for (hm) |value| {
        man.hash.add(value.needed);
        man.hash.add(value.weak);
        _ = try man.addInputPath(value.path, .{});
    }
}

pub fn createEmpty(
    arena: Allocator,
    comp: *Compilation,
    emit: Path,
    options: link.File.OpenOptions,
) !*MachO {
    const target = &comp.root_mod.resolved_target.result;
    assert(target.ofmt == .macho);

    const gpa = comp.gpa;
    const opt_zcu = comp.zcu;
    const optimize_mode = comp.root_mod.optimize_mode;
    const output_mode = comp.config.output_mode;
    const link_mode = comp.config.link_mode;

    const allow_shlib_undefined = options.allow_shlib_undefined orelse false;

    const self = try arena.create(MachO);
    self.* = .{
        .base = .{
            .tag = .macho,
            .comp = comp,
            .emit = emit,
            .gc_sections = options.gc_sections orelse (optimize_mode != .debug),
            .print_gc_sections = options.print_gc_sections,
            .stack_size = options.stack_size orelse 16777216,
            .allow_shlib_undefined = allow_shlib_undefined,
            .file = null,
            .build_id = options.build_id,
        },
        .all_inputs = .empty,
        .rpath_list = options.rpath_list,
        .pagezero_size = options.pagezero_size,
        .headerpad_size = options.headerpad_size,
        .headerpad_max_install_names = options.headerpad_max_install_names,
        .dead_strip_dylibs = options.dead_strip_dylibs,
        .install_name = options.install_name,
        .entitlements = options.entitlements,
        .compatibility_version = options.compatibility_version,
        .entry_name = switch (options.entry) {
            .disabled => null,
            .default => if (output_mode != .Exe) null else default_entry_symbol_name,
            .enabled => default_entry_symbol_name,
            .named => |name| name,
        },
        .platform = Platform.fromTarget(target),
        .sdk_version = null,
        .undefined_treatment = if (allow_shlib_undefined) .dynamic_lookup else .@"error",
        // TODO delete this, directories must instead be resolved by the frontend
        .lib_directories = options.lib_directories,
        .force_load_objc = options.force_load_objc,
        .discard_local_symbols = options.discard_local_symbols,
        .options = options.darwin,
        .unsupported_option = ignored_options.check(&options, .{ .print_map = true, .darwin = true }),
        .print_map = options.print_map,
    };
    errdefer self.base.destroy();
    if (options.darwin.platform_version) |version| {
        if (version.min) |min| self.platform.version = @fromBackingInt(min);
        if (version.sdk) |sdk| self.sdk_version = @fromBackingInt(sdk);
    }

    const io = comp.io;

    self.base.file = try emit.root_dir.handle.createFile(io, emit.sub_path, .{
        .truncate = true,
        .read = true,
        .permissions = link.File.determinePermissions(output_mode, link_mode),
    });

    // Append null file
    try self.files.append(gpa, .null);
    // Append empty string to string tables
    try self.strtab.append(gpa, 0);

    if (opt_zcu) |zcu| {
        const index: File.Index = @intCast(try self.files.addOne(gpa));
        self.files.set(index, .{ .zig_object = .{
            .index = index,
            .basename = try arena.print("{s}.o", .{
                fs.path.stem(zcu.main_mod.root_src_path),
            }),
        } });
        self.zig_object = index;
        const zo = self.getZigObject().?;
        try zo.init(self);

        try self.initMetadata(.{
            .emit = emit,
            .zo = zo,
            .symbol_count_hint = options.symbol_count_hint,
            .program_code_size_hint = options.program_code_size_hint,
        });
    }

    return self;
}

pub fn open(
    arena: Allocator,
    comp: *Compilation,
    emit: Path,
    options: link.File.OpenOptions,
) !*MachO {
    // TODO: restore saved linker state, don't truncate the file, and
    // participate in incremental compilation.
    return createEmpty(arena, comp, emit, options);
}

pub fn deinit(self: *MachO) void {
    const comp = self.base.comp;
    const gpa = comp.gpa;
    const io = comp.io;

    self.all_inputs.deinit(gpa);

    if (self.d_sym) |*d_sym| {
        d_sym.deinit();
    }

    for (self.file_handles.items) |handle| {
        handle.close(io);
    }
    self.file_handles.deinit(gpa);

    for (self.files.items(.tags), self.files.items(.data)) |tag, *data| switch (tag) {
        .null => {},
        .zig_object => data.zig_object.deinit(gpa),
        .internal => data.internal.deinit(gpa),
        .object => data.object.deinit(gpa),
        .dylib => data.dylib.deinit(gpa),
    };
    self.files.deinit(gpa);
    self.objects.deinit(gpa);
    self.dylibs.deinit(gpa);

    self.segments.deinit(gpa);
    for (
        self.sections.items(.atoms),
        self.sections.items(.out),
        self.sections.items(.thunks),
        self.sections.items(.relocs),
    ) |*atoms, *out, *thnks, *relocs| {
        atoms.deinit(gpa);
        out.deinit(gpa);
        thnks.deinit(gpa);
        relocs.deinit(gpa);
    }
    self.sections.deinit(gpa);

    self.resolver.deinit(gpa);

    for (self.undefs.values()) |*val| {
        val.deinit(gpa);
    }
    self.undefs.deinit(gpa);
    for (self.dupes.values()) |*val| {
        val.deinit(gpa);
    }
    self.dupes.deinit(gpa);

    self.symtab.deinit(gpa);
    self.strtab.deinit(gpa);
    self.got.deinit(gpa);
    self.stubs.deinit(gpa);
    self.objc_stubs.deinit(gpa);
    self.tlv_ptr.deinit(gpa);
    self.rebase_section.deinit(gpa);
    self.bind_section.deinit(gpa);
    self.weak_bind_section.deinit(gpa);
    self.lazy_bind_section.deinit(gpa);
    self.chained_fixups.deinit(gpa);
    self.export_trie.deinit(gpa);
    self.unwind_info.deinit(gpa);
    self.data_in_code.deinit(gpa);
    self.linker_options.deinit(gpa);

    for (self.thunks.items) |*thunk| thunk.deinit(gpa);
    self.thunks.deinit(gpa);
}

pub fn loadInput(self: *MachO, input: link.Input) link.Error!void {
    const gpa = self.base.comp.gpa;
    try self.all_inputs.append(gpa, input);
}

pub fn flush(
    self: *MachO,
    arena: Allocator,
    tid: Zcu.PerThread.Id,
    prog_node: std.Progress.Node,
) link.Error!void {
    const tracy = trace(@src());
    defer tracy.end();

    _ = arena;

    const comp = self.base.comp;
    const gpa = comp.gpa;
    const io = comp.io;
    const diags = &comp.link_diags;

    const sub_prog_node = prog_node.start("MachO Flush", 0);
    defer sub_prog_node.end();

    try self.sortInputs();

    // --verbose-link
    if (comp.verbose_link) try self.dumpArgv(comp);

    try self.checkOptions();

    if (self.getZigObject()) |zo| try zo.flush(self, tid);
    if (self.base.isStaticLib()) return relocatable.flushStaticLib(self, comp);
    if (self.base.isObject()) return relocatable.flushObject(self, comp);

    for (self.all_inputs.items) |input| {
        self.classifyInputFile(input) catch |err| switch (err) {
            error.AlreadyReported => {},
            else => |e| diags.addParseError(input.path(), "failed to read input file: {t}", .{e}),
        };
    }
    if (self.options.bundle_loader) |path| self.addBundleLoader(path) catch |err| switch (err) {
        error.AlreadyReported => {},
        else => |e| diags.addParseError(path, "failed to read the program that loads the bundle: {t}", .{e}),
    };

    try self.parseInputFiles();
    self.addAutoLinkedLibraries() catch |err| switch (err) {
        error.OutOfMemory, error.AlreadyReported => |e| return e,
        else => |e| return diags.fail("failed to add the libraries that objects ask for: {t}", .{e}),
    };
    self.parseDependentDylibs() catch |err| switch (err) {
        error.OutOfMemory, error.AlreadyReported => |e| return e,
        else => |e| return diags.fail("failed to parse dependent libraries: {t}", .{e}),
    };

    if (diags.hasErrors()) return error.AlreadyReported;

    try self.removeDuplicateDylibs();

    {
        const index = @as(File.Index, @intCast(try self.files.addOne(gpa)));
        self.files.set(index, .{ .internal = .{ .index = index } });
        self.internal_object = index;
        const object = self.getInternalObject().?;
        try object.init(gpa);
        try object.initSymbols(self);
        try object.addCreatedSections(self);
    }

    try self.resolveSymbols();
    try self.convertTentativeDefsAndResolveSpecialSymbols();
    self.dedupLiterals() catch |err| switch (err) {
        error.AlreadyReported => |e| return e,
        else => |e| return diags.fail("failed to deduplicate literals: {s}", .{@errorName(e)}),
    };

    self.getInternalObject().?.resolveAliases(self);
    if (diags.hasErrors()) return error.AlreadyReported;
    if (self.options.restrictsExports()) self.restrictExports();

    if (self.base.gc_sections) {
        dead_strip.gcAtoms(self) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.WriteFailed => return diags.fail("cannot write the --print-gc-sections listing", .{}),
        };
    }

    self.checkDuplicates() catch |err| switch (err) {
        error.HasDuplicates => return error.AlreadyReported,
        else => |e| return diags.fail("failed to check for duplicate symbol definitions: {s}", .{@errorName(e)}),
    };

    self.markImportsAndExports();
    self.deadStripDylibs();

    {
        var ordinal: u16 = 0;
        for (self.dylibs.items) |index| {
            const dylib = self.getFile(index).?.dylib;
            if (dylib.executable) {
                dylib.ordinal = @bitCast(@as(i16, macho.BIND_SPECIAL_DYLIB_MAIN_EXECUTABLE));
            } else {
                ordinal += 1;
                dylib.ordinal = ordinal;
            }
        }
    }

    self.claimUnresolved();

    self.uses_chained_fixups = self.options.fixup_chains orelse
        (Chained.isDefault(self.platform) and Chained.isPossible(self));

    self.scanRelocs() catch |err| switch (err) {
        error.HasUndefinedSymbols => return error.AlreadyReported,
        else => |e| return diags.fail("failed to scan relocations: {s}", .{@errorName(e)}),
    };

    try self.initOutputSections();
    try self.initSyntheticSections();
    try self.sortSections();
    try self.addAtomsToSections();
    if (self.options.order.items.len != 0) try self.orderAtoms();
    try self.calcSectionSizes();

    try self.generateUnwindInfo();

    try self.initSegments();
    self.allocateSections() catch |err| switch (err) {
        error.AlreadyReported => |e| return e,
        else => |e| return diags.fail("failed to allocate sections: {s}", .{@errorName(e)}),
    };
    self.allocateSegments();
    self.allocateSyntheticSymbols();

    state_log.debug("{f}", .{self.dumpState()});

    // Beyond this point, everything has been allocated a virtual address and we can resolve
    // the relocations, and commit objects to file.
    try self.resizeSections();

    if (self.getZigObject()) |zo| {
        zo.resolveRelocs(self) catch |err| switch (err) {
            error.ResolveFailed => return error.AlreadyReported,
            else => |e| return e,
        };
    }
    try self.writeSectionsAndUpdateLinkeditSizes();

    try self.writeSectionsToFile();
    if (self.uses_chained_fixups) self.chained_fixups.writePointers(self) catch |err| switch (err) {
        error.OutOfMemory, error.AlreadyReported => |e| return e,
        else => |e| return diags.fail("failed to write the chained fixups: {t}", .{e}),
    };
    try self.allocateLinkeditSegment();
    self.writeLinkeditSectionsToFile() catch |err| switch (err) {
        error.OutOfMemory, error.AlreadyReported => |e| return e,
        else => |e| return diags.fail("failed to write linkedit sections to file: {t}", .{e}),
    };

    var codesig: ?CodeSignature = if (self.requiresCodeSig()) blk: {
        // Preallocate space for the code signature.
        // We need to do this at this stage so that we have the load commands with proper values
        // written out to the file.
        // The most important here is to have the correct vm and filesize of the __LINKEDIT segment
        // where the code signature goes into.
        var codesig = CodeSignature.init(self.getPageSize());
        codesig.code_directory.ident = fs.path.basename(self.base.emit.sub_path);
        if (self.entitlements) |path| codesig.addEntitlements(gpa, io, path) catch |err|
            return diags.fail("failed to add entitlements from {f}: {t}", .{ path, err });
        try self.writeCodeSignaturePadding(&codesig);
        break :blk codesig;
    } else null;
    defer if (codesig) |*csig| csig.deinit(gpa);

    self.getLinkeditSegment().vmsize = mem.alignForward(
        u64,
        self.getLinkeditSegment().filesize,
        self.getSegmentAlignment(),
    );

    const ncmds, const sizeofcmds, const uuid_cmd_offset = self.writeLoadCommands() catch |err| switch (err) {
        error.WriteFailed => unreachable,
        error.OutOfMemory, error.AlreadyReported => |e| return e,
    };
    try self.writeHeader(ncmds, sizeofcmds);
    self.writeUuid(uuid_cmd_offset, self.requiresCodeSig()) catch |err| switch (err) {
        error.OutOfMemory, error.AlreadyReported => |e| return e,
        else => |e| return diags.fail("failed to calculate and write uuid: {s}", .{@errorName(e)}),
    };
    if (self.getDebugSymbols()) |dsym| dsym.flush(self) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => |e| return diags.fail("failed to get debug symbols: {s}", .{@errorName(e)}),
    };

    // Code signing always comes last.
    if (codesig) |*csig| {
        self.writeCodeSignature(csig) catch |err| switch (err) {
            error.OutOfMemory, error.AlreadyReported => |e| return e,
            else => |e| return diags.fail("failed to write code signature: {s}", .{@errorName(e)}),
        };
        const emit = self.base.emit;
        invalidateKernelCache(io, emit.root_dir.handle, emit.sub_path) catch |err| switch (err) {
            else => |e| return diags.fail("failed to invalidate kernel cache: {t}", .{e}),
        };
    }

    if (self.options.map) |path| map.write(self, path) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => |e| return diags.fail("failed to write the map {s}: {t}", .{ path, e }),
    };
    if (self.print_map) map.writeToStdout(self) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => |e| return diags.fail("failed to print the map: {t}", .{e}),
    };
}

/// The inputs arrive in an order that depends on what is ready first
/// (https://codeberg.org/ziglang/sig/issues/36946), and the output must not depend on it. What the
/// command line names comes first and in its order, which decides what symbols come from.
fn sortInputs(self: *MachO) Allocator.Error!void {
    const gpa = self.base.comp.gpa;
    const explicit = self.base.comp.link_inputs;

    const Ranked = struct {
        rank: usize,
        input: link.Input,

        fn lessThan(_: void, lhs: @This(), rhs: @This()) bool {
            if (lhs.rank != rhs.rank) return lhs.rank < rhs.rank;
            const lhs_path = lhs.input.path().sub_path;
            const rhs_path = rhs.input.path().sub_path;
            // The directories can be different ones every time.
            return switch (mem.order(u8, fs.path.basename(lhs_path), fs.path.basename(rhs_path))) {
                .lt => true,
                .gt => false,
                .eq => mem.lessThan(u8, lhs_path, rhs_path),
            };
        }
    };
    const ranked = try gpa.alloc(Ranked, self.all_inputs.items.len);
    defer gpa.free(ranked);
    // One task adds all explicit ones, so they are in order among each other.
    var next: usize = 0;
    for (self.all_inputs.items, ranked) |input, *entry| {
        const is_explicit = next < explicit.len and input.path().eql(explicit[next].path());
        entry.* = .{ .rank = if (is_explicit) next else explicit.len, .input = input };
        if (is_explicit) next += 1;
    }
    mem.sort(Ranked, ranked, {}, Ranked.lessThan);
    for (self.all_inputs.items, ranked) |*input, entry| input.* = entry.input;
}

/// Refuses options that do not fit the output.
fn checkOptions(self: *MachO) link.Error!void {
    const diags = &self.base.comp.link_diags;
    const options = &self.options;
    if (self.unsupported_option) |option| return diags.fail("the Mach-O linker does not support {s}", .{option});
    if (options.platform_version) |version| if (version.platform) |platform| {
        if (platform != self.platform.toApplePlatform()) {
            return diags.fail("the platform in the linker options is {t}, but the target is {t}", .{
                platform, self.platform.toApplePlatform(),
            });
        }
    };
    if (options.bundle and !self.base.isDynLib()) return diags.fail("a bundle has to be a dynamic library", .{});
    if (options.bundle and self.install_name != null) return diags.fail("a bundle has no install name", .{});
    if (options.bundle_loader != null and !options.bundle) return diags.fail("-bundle_loader needs -bundle", .{});
    if (self.base.isRelocatable() or self.base.isStaticLib()) {
        const unsupported: []const u8 = if (options.sections.items.len != 0)
            "-sectcreate"
        else if (options.aliases.items.len != 0)
            "-alias"
        else if (options.restrictsExports())
            "a list of exported symbols"
        else if (options.order.items.len != 0)
            "-order_file"
        else if (options.map != null)
            "-map"
        else if (self.print_map)
            "--print-map"
        else
            return;
        return diags.fail("{s} is not supported for object files and static libraries", .{unsupported});
    }
}

/// The program that loads a bundle is like a library that has no load command.
fn addBundleLoader(self: *MachO, path: Path) !void {
    const io = self.base.comp.io;
    const file = try path.root_dir.handle.openFile(io, path.sub_path, .{});
    const handle = try self.addFileHandle(file);
    const offset = if (try self.parseFatFile(file, path)) |arch| arch.offset else 0;
    const header = try readMachHeader(io, file, offset);
    if (header.magic != macho.MH_MAGIC_64 or header.filetype != macho.MH_EXECUTE) return error.NotAnExecutable;
    const index = try self.addDylib(.{ .path = path }, true, handle, offset);
    self.getFile(index).?.dylib.executable = true;
}

/// Hides the symbols that the lists of the command line do not let out.
fn restrictExports(self: *MachO) void {
    if (self.getZigObject()) |zo| zo.asFile().restrictExports(self);
    for (self.objects.items) |index| self.getFile(index).?.restrictExports(self);
    if (self.getInternalObject()) |obj| obj.asFile().restrictExports(self);
}

/// Places what the order file names first in its sections. Our own code has its place already.
fn orderAtoms(self: *MachO) !void {
    const gpa = self.base.comp.gpa;
    const arch_prefix = switch (self.getTarget().cpu.arch) {
        .aarch64 => "arm64:",
        .x86_64 => "x86_64:",
        else => unreachable,
    };

    var ranks: std.array_hash_map.String(void) = .empty;
    defer ranks.deinit(gpa);
    for (self.options.order.items) |line| {
        const name = mem.cutPrefix(u8, line, arch_prefix) orelse line;
        try ranks.put(gpa, name, {});
    }

    var atom_ranks: std.array_hash_map.Auto(Ref, usize) = .empty;
    defer atom_ranks.deinit(gpa);
    var qualified: std.ArrayList(u8) = .empty;
    defer qualified.deinit(gpa);
    for (self.objects.items) |index| {
        const object = self.getFile(index).?.object;
        for (object.symbols.items) |sym| {
            if (sym.name.len == 0) continue;
            const atom = sym.getAtom(self) orelse continue;
            if (!atom.isAlive() or atom.file != index) continue;
            const name = sym.getName(self);
            // Names of local symbols may be limited to an object file: `file.o:_name`.
            qualified.clearRetainingCapacity();
            try qualified.print(gpa, "{s}:{s}", .{ fs.path.basename(object.path), name });
            const rank = @min(
                ranks.getIndex(name) orelse std.math.maxInt(usize),
                ranks.getIndex(qualified.items) orelse std.math.maxInt(usize),
            );
            if (rank == std.math.maxInt(usize)) continue;
            const gop = try atom_ranks.getOrPut(gpa, .{ .index = atom.atom_index, .file = index });
            gop.value_ptr.* = if (gop.found_existing) @min(gop.value_ptr.*, rank) else rank;
        }
    }
    if (atom_ranks.count() == 0) return;

    const lessThan = struct {
        fn lessThan(all: *const std.array_hash_map.Auto(Ref, usize), lhs: Ref, rhs: Ref) bool {
            const none = std.math.maxInt(usize);
            return (all.get(lhs) orelse none) < (all.get(rhs) orelse none);
        }
    }.lessThan;
    for (self.sections.items(.atoms)) |*atoms| mem.sort(Ref, atoms.items, &atom_ranks, lessThan);
}

/// --verbose-link output
fn dumpArgv(self: *MachO, comp: *Compilation) !void {
    const gpa = comp.gpa;
    const io = comp.io;

    var arena_allocator = std.heap.ArenaAllocator.init(gpa);
    defer arena_allocator.deinit();
    const arena = arena_allocator.allocator();

    const directory = self.base.emit.root_dir;
    const full_out_path = try directory.join(arena, &[_][]const u8{self.base.emit.sub_path});
    var argv: std.ArrayList([]const u8) = .empty;

    try argv.append(arena, "sig");

    if (self.base.isStaticLib()) {
        try argv.append(arena, "ar");
    } else {
        try argv.append(arena, "ld");
    }

    if (self.base.isObject()) {
        try argv.append(arena, "-r");
    }

    if (self.base.isRelocatable()) {
        for (comp.link_inputs) |link_input| switch (link_input) {
            .object, .archive => |obj| try argv.append(arena, try obj.path.toString(arena)),
            .res => |res| try argv.append(arena, try res.path.toString(arena)),
            .dso => |dso| try argv.append(arena, try dso.path.toString(arena)),
            .tbd => |tbd| try argv.append(arena, try tbd.path.toString(arena)),
        };

        for (comp.c_objects.items) |c_object| {
            try argv.append(arena, try c_object.status.success.object_path.toString(arena));
        }

    } else {
        if (!self.base.isStatic()) {
            try argv.append(arena, "-dynamic");
        }

        if (self.base.isDynLib()) {
            try argv.append(arena, "-dylib");

            if (self.install_name) |install_name| {
                try argv.appendSlice(arena, &.{ "-install_name", install_name });
            }
        }

        try argv.append(arena, "-platform_version");
        try argv.append(arena, @tagName(self.platform.os_tag));
        try argv.append(arena, try arena.print("{d}.{d}.{d}", .{
            self.platform.version.major,
            self.platform.version.minor,
            self.platform.version.patch,
        }));

        if (self.sdk_version) |ver| {
            try argv.append(arena, try arena.print("{d}.{d}", .{ ver.major, ver.minor }));
        } else {
            try argv.append(arena, try arena.print("{d}.{d}.{d}", .{
                self.platform.version.major,
                self.platform.version.minor,
                self.platform.version.patch,
            }));
        }

        if (comp.sysroot) |syslibroot| {
            try argv.appendSlice(arena, &.{ "-syslibroot", syslibroot });
        }

        for (self.rpath_list) |rpath| {
            try argv.appendSlice(arena, &.{ "-rpath", rpath });
        }

        if (self.pagezero_size) |size| {
            try argv.append(arena, "-pagezero_size");
            try argv.append(arena, try arena.print("0x{x}", .{size}));
        }

        if (self.headerpad_size) |size| {
            try argv.append(arena, "-headerpad_size");
            try argv.append(arena, try arena.print("0x{x}", .{size}));
        }

        if (self.headerpad_max_install_names) {
            try argv.append(arena, "-headerpad_max_install_names");
        }

        if (self.base.gc_sections) {
            try argv.append(arena, "-dead_strip");
        }

        if (self.dead_strip_dylibs) {
            try argv.append(arena, "-dead_strip_dylibs");
        }

        if (self.force_load_objc) {
            try argv.append(arena, "-ObjC");
        }

        if (self.discard_local_symbols) {
            try argv.append(arena, "-x");
        }

        if (self.entry_name) |entry_name| {
            try argv.appendSlice(arena, &.{ "-e", entry_name });
        }

        try argv.appendSlice(arena, &.{ "-o", full_out_path });

        if (self.base.isDynLib() and self.base.allow_shlib_undefined) {
            try argv.appendSlice(arena, &.{ "-undefined", "dynamic_lookup" });
        }

        for (comp.link_inputs) |link_input| switch (link_input) {
            .dso, .tbd => continue, // handled below
            .res => unreachable, // windows only
            .object, .archive => |obj| {
                if (obj.must_link) try argv.append(arena, "-force_load"); // TODO: verify this
                try argv.append(arena, try obj.path.toString(arena));
            },
        };

        for (comp.c_objects.items) |c_object| {
            try argv.append(arena, try c_object.status.success.object_path.toString(arena));
        }


        if (comp.config.any_sanitize_thread) {
            const path = try comp.tsan_lib.?.full_object_path.toString(arena);
            try argv.appendSlice(arena, &.{ path, "-rpath", std.fs.path.dirname(path) orelse "." });
        }

        if (comp.config.any_fuzz) {
            try argv.append(arena, try comp.fuzzer_lib.?.full_object_path.toString(arena));
        }

        for (self.lib_directories) |lib_directory| {
            // TODO delete this, directories must instead be resolved by the frontend
            const arg = try arena.print("-L{s}", .{lib_directory.path orelse "."});
            try argv.append(arena, arg);
        }

        for (comp.link_inputs) |link_input| switch (link_input) {
            .object, .archive => continue, // handled above
            .res => unreachable, // windows only
            inline .dso, .tbd => |dso| {
                try argv.ensureUnusedCapacity(arena, 2);
                if (dso.needed) {
                    argv.appendAssumeCapacity("-needed-l");
                } else if (dso.weak) {
                    argv.appendAssumeCapacity("-weak-l");
                } else {
                    argv.appendAssumeCapacity("-l");
                }
                argv.appendAssumeCapacity(try dso.path.toString(arena));
            },
        };

        for (comp.framework_dirs) |f_dir| {
            try argv.appendSlice(arena, &.{ "-F", f_dir.path orelse "." });
        }

        if (comp.config.link_libcpp) {
            try argv.appendSlice(arena, &.{
                try comp.libcxxabi_static_lib.?.full_object_path.toString(arena),
                try comp.libcxx_static_lib.?.full_object_path.toString(arena),
            });
        }

        try argv.append(arena, "-lSystem");

        if (comp.zigc_static_lib) |lib| try argv.append(arena, try lib.full_object_path.toString(arena));
        if (comp.compiler_rt_lib) |lib| try argv.append(arena, try lib.full_object_path.toString(arena));
        if (comp.compiler_rt_obj) |obj| try argv.append(arena, try obj.full_object_path.toString(arena));
        if (comp.ubsan_rt_lib) |lib| try argv.append(arena, try lib.full_object_path.toString(arena));
        if (comp.ubsan_rt_obj) |obj| try argv.append(arena, try obj.full_object_path.toString(arena));
    }

    try Compilation.dumpArgv(io, argv.items);
}

pub fn classifyInputFile(self: *MachO, input: link.Input) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const comp = self.base.comp;
    const io = comp.io;

    const path, const file = input.pathAndFile();
    // TODO don't classify now, it's too late. The input file has already been classified
    log.debug("classifying input file {f}", .{path});

    const fh = try self.addFileHandle(file);
    var buffer: [macho.ARMAG.len]u8 = undefined;

    const fat_arch: ?fat.Arch = try self.parseFatFile(file, path);
    const offset = if (fat_arch) |fa| fa.offset else 0;

    if (readMachHeader(io, file, offset) catch null) |h| blk: {
        if (h.magic != macho.MH_MAGIC_64) break :blk;
        switch (h.filetype) {
            macho.MH_OBJECT => try self.addObject(path, fh, offset),
            macho.MH_DYLIB => _ = try self.addDylib(.fromLinkInput(input), true, fh, offset),
            else => return error.UnknownFileType,
        }
        return;
    }
    if (readArMagic(io, file, offset, &buffer) catch null) |ar_magic| blk: {
        if (!mem.eql(u8, ar_magic, macho.ARMAG)) break :blk;
        try self.addArchive(input.archive, fh, fat_arch);
        return;
    }
    _ = try self.addTbd(.fromLinkInput(input), true, fh);
}

pub fn parseFatFile(self: *MachO, file: Io.File, path: Path) !?fat.Arch {
    const comp = self.base.comp;
    const cpu_arch = self.getTarget().cpu.arch;
    return fat.read(comp.io, file, cpu_arch) catch |err| switch (err) {
        error.NotFat => return null,
        error.MissingArch => return comp.link_diags.failParse(path, "missing arch in universal file: expected {s}", .{@tagName(cpu_arch)}),
        error.EndOfStream => return comp.link_diags.failParse(path, "the universal file is truncated", .{}),
        else => |e| return e,
    };
}

pub fn readMachHeader(io: Io, file: Io.File, offset: u64) !macho.mach_header_64 {
    var buffer: [@sizeOf(macho.mach_header_64)]u8 = undefined;
    const nread = try file.readPositionalAll(io, &buffer, offset);
    if (nread != buffer.len) return error.InputOutput;
    const hdr = @as(*align(1) const macho.mach_header_64, @ptrCast(&buffer)).*;
    return hdr;
}

pub fn readArMagic(io: Io, file: Io.File, offset: u64, buffer: *[macho.ARMAG.len]u8) ![]const u8 {
    const nread = try file.readPositionalAll(io, buffer, offset);
    if (nread != buffer.len) return error.InputOutput;
    return buffer[0..macho.ARMAG.len];
}

fn addObject(self: *MachO, path: Path, handle_index: File.HandleIndex, offset: u64) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const comp = self.base.comp;
    const gpa = comp.gpa;
    const io = comp.io;

    const abs_path = try std.fs.path.resolvePosix(gpa, &.{
        comp.dirs.cwd,
        path.root_dir.path orelse ".",
        path.sub_path,
    });
    errdefer gpa.free(abs_path);

    const file = self.getFileHandle(handle_index);
    const stat = try file.stat(io);
    const mtime = stat.mtime.toSeconds();
    const index: File.Index = @intCast(try self.files.addOne(gpa));
    self.files.set(index, .{ .object = .{
        .offset = offset,
        .path = abs_path,
        .file_handle = handle_index,
        .mtime = @intCast(mtime),
        .index = index,
    } });
    try self.objects.append(gpa, index);
}

pub fn parseInputFiles(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const diags = &self.base.comp.link_diags;

    {
        for (self.objects.items) |index| {
            parseInputFileWorker(self, self.getFile(index).?);
        }
        for (self.dylibs.items) |index| {
            parseInputFileWorker(self, self.getFile(index).?);
        }
    }

    if (diags.hasErrors()) return error.AlreadyReported;
}

fn parseInputFileWorker(self: *MachO, file: File) void {
    file.parse(self) catch |err| {
        switch (err) {
            error.MalformedObject,
            error.MalformedDylib,
            error.MalformedTbd,
            error.InvalidMachineType,
            error.InvalidTarget,
            => {}, // already reported

            else => |e| self.reportParseError2(file.getIndex(), "unexpected error: parsing input file failed with error {s}", .{@errorName(e)}) catch {},
        }
    };
}

fn addArchive(self: *MachO, lib: link.Input.Object, handle: File.HandleIndex, fat_arch: ?fat.Arch) !void {
    const tracy = trace(@src());
    defer tracy.end();

    if (self.base.isStaticLib()) {
        // Ignore static library inputs when generating a static library.
        return;
    }

    const gpa = self.base.comp.gpa;

    var archive: Archive = .{};
    defer archive.deinit(gpa);
    try archive.unpack(self, lib.path, handle, fat_arch);

    for (archive.objects.items) |unpacked| {
        const index: File.Index = @intCast(try self.files.addOne(gpa));
        self.files.set(index, .{ .object = unpacked });
        const object = &self.files.items(.data)[index].object;
        object.index = index;
        object.alive = lib.must_link;
        object.hidden = lib.hidden;
        try self.objects.append(gpa, index);
    }
}

fn addDylib(self: *MachO, lib: SystemLib, explicit: bool, handle: File.HandleIndex, offset: u64) !File.Index {
    const tracy = trace(@src());
    defer tracy.end();

    const gpa = self.base.comp.gpa;

    const index: File.Index = @intCast(try self.files.addOne(gpa));
    self.files.set(index, .{ .dylib = .{
        .offset = offset,
        .file_handle = handle,
        .tag = .dylib,
        .path = .{
            .root_dir = lib.path.root_dir,
            .sub_path = try gpa.dupe(u8, lib.path.sub_path),
        },
        .index = index,
        .needed = lib.needed,
        .weak = lib.weak,
        .reexport = lib.reexport,
        .explicit = explicit,
        .umbrella = index,
    } });
    try self.dylibs.append(gpa, index);

    return index;
}

fn addTbd(self: *MachO, lib: SystemLib, explicit: bool, handle: File.HandleIndex) !File.Index {
    const tracy = trace(@src());
    defer tracy.end();

    const gpa = self.base.comp.gpa;
    const index: File.Index = @intCast(try self.files.addOne(gpa));
    self.files.set(index, .{ .dylib = .{
        .offset = 0,
        .file_handle = handle,
        .tag = .tbd,
        .path = .{
            .root_dir = lib.path.root_dir,
            .sub_path = try gpa.dupe(u8, lib.path.sub_path),
        },
        .index = index,
        .needed = lib.needed,
        .weak = lib.weak,
        .reexport = lib.reexport,
        .explicit = explicit,
        .umbrella = index,
    } });
    try self.dylibs.append(gpa, index);

    return index;
}

/// According to ld64's manual, public (i.e., system) dylibs/frameworks are hoisted into the final
/// image unless overriden by -no_implicit_dylibs. What else a library re-exports counts as its own.
fn isHoisted(self: *MachO, install_name: []const u8) bool {
    return !self.no_implicit_dylibs and isPublicDylib(install_name);
}

fn isPublicDylib(install_name: []const u8) bool {
    const dirname = fs.path.dirnamePosix(install_name) orelse return false;
    if (mem.eql(u8, dirname, "/usr/lib") or mem.eql(u8, dirname, "/usr/lib/swift")) return true;
    if (eatPrefix(dirname, "/System/Library/Frameworks/")) |path| {
        const basename = fs.path.basenamePosix(install_name);
        if (mem.findScalar(u8, path, '.')) |index| {
            if (mem.eql(u8, basename, path[0..index])) return true;
        }
    }
    return false;
}

test isPublicDylib {
    const expect = std.testing.expect;
    try expect(isPublicDylib("/usr/lib/libz.1.dylib"));
    try expect(isPublicDylib("/usr/lib/swift/libswiftCore.dylib"));
    try expect(isPublicDylib("/System/Library/Frameworks/AppKit.framework/Versions/C/AppKit"));
    try expect(!isPublicDylib("/usr/lib/system/libsystem_c.dylib"));
    try expect(!isPublicDylib("/System/Library/Frameworks/ApplicationServices.framework/Versions/A/Frameworks/CoreText.framework/Versions/A/CoreText"));
    try expect(!isPublicDylib("/System/Library/PrivateFrameworks/UIFoundation.framework/Versions/A/UIFoundation"));
    try expect(!isPublicDylib("@rpath/libz.dylib"));
    try expect(!isPublicDylib("libz.dylib"));
}

/// TODO delete this, libraries must be instead resolved when instantiating the compilation pipeline
fn accessLibPath(
    arena: Allocator,
    io: Io,
    test_path: *std.ArrayList(u8),
    checked_paths: *std.ArrayList([]const u8),
    search_dir: []const u8,
    name: []const u8,
) !bool {
    const sep = fs.path.sep_str;

    for (&[_][]const u8{ ".tbd", ".dylib", "" }) |ext| {
        test_path.clearRetainingCapacity();
        try test_path.print(arena, "{s}" ++ sep ++ "lib{s}{s}", .{ search_dir, name, ext });
        try checked_paths.append(arena, try arena.dupe(u8, test_path.items));
        Io.Dir.cwd().access(io, test_path.items, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        return true;
    }

    return false;
}

fn accessFrameworkPath(
    arena: Allocator,
    io: Io,
    test_path: *std.ArrayList(u8),
    checked_paths: *std.ArrayList([]const u8),
    search_dir: []const u8,
    name: []const u8,
) !bool {
    const sep = fs.path.sep_str;

    for (&[_][]const u8{ ".tbd", ".dylib", "" }) |ext| {
        test_path.clearRetainingCapacity();
        try test_path.print(arena, "{s}" ++ sep ++ "{s}.framework" ++ sep ++ "{s}{s}", .{
            search_dir,
            name,
            name,
            ext,
        });
        try checked_paths.append(arena, try arena.dupe(u8, test_path.items));
        Io.Dir.cwd().access(io, test_path.items, .{}) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |e| return e,
        };
        return true;
    }

    return false;
}

/// Finds the library with this install name, which another library re-exports. Null if there is none;
/// `checked_paths` says where it could have been.
fn findDependentDylib(
    self: *MachO,
    arena: Allocator,
    dylib_index: File.Index,
    name: []const u8,
    checked_paths: *std.ArrayList([]const u8),
) !?[]const u8 {
    // We will search for the dependent dylibs in the following order:
    // 1. Basename is in search lib directories or framework directories
    // 2. If name is an absolute path, search as-is optionally prepending a syslibroot
    //    if specified.
    // 3. If name is a relative path, substitute @rpath, @loader_path, @executable_path with
    //    dependees list of rpaths, and search there.
    // 4. Finally, just search the provided relative path directly in CWD.
    const comp = self.base.comp;
    const io = comp.io;
    var test_path: std.ArrayList(u8) = .empty;

    {
        const stem = fs.path.stem(name);

        // Framework
        for (comp.framework_dirs) |dir| {
            if (try accessFrameworkPath(arena, io, &test_path, checked_paths, dir.path orelse ".", stem)) return test_path.items;
        }

        // Library
        const lib_name = eatPrefix(stem, "lib") orelse stem;
        for (self.lib_directories) |lib_directory| {
            if (try accessLibPath(arena, io, &test_path, checked_paths, lib_directory.path orelse ".", lib_name)) return test_path.items;
        }
    }

    if (mem.startsWith(u8, name, "/")) {
        if (comp.sysroot) |root| {
            if (try accessDylibPath(arena, io, checked_paths, try arena.print("{s}{s}", .{ root, name }))) |path| return path;
        }
        return accessDylibPath(arena, io, checked_paths, name);
    }

    const loader_dir = try self.getFile(dylib_index).?.dylib.dirname(arena);
    if (eatPrefix(name, "@rpath/")) |rest| {
        const umbrella = self.getFile(dylib_index).?.dylib.getUmbrella(self);
        for ([_][]const []const u8{ umbrella.rpaths.keys(), self.rpath_list }) |rpaths| for (rpaths) |rpath| {
            const dir = try self.expandDylibPath(arena, rpath, loader_dir);
            if (try accessDylibPath(arena, io, checked_paths, try fs.path.join(arena, &.{ dir, rest }))) |path| return path;
        };
        return null;
    }
    return accessDylibPath(arena, io, checked_paths, try self.expandDylibPath(arena, name, loader_dir));
}

/// Replaces what dyld replaces.
fn expandDylibPath(self: *MachO, arena: Allocator, path: []const u8, loader_dir: []const u8) Allocator.Error![]const u8 {
    if (eatPrefix(path, "@loader_path")) |rest| return arena.print("{s}{s}", .{ loader_dir, rest });
    if (eatPrefix(path, "@executable_path")) |rest| {
        // The program usually ends up where a program is now.
        const output = try self.base.emit.root_dir.join(arena, &.{self.base.emit.sub_path});
        return arena.print("{s}{s}", .{ fs.path.dirname(output) orelse ".", rest });
    }
    return path;
}

/// Looks for a library or, before it, its stub.
fn accessDylibPath(
    arena: Allocator,
    io: Io,
    checked_paths: *std.ArrayList([]const u8),
    path: []const u8,
) !?[]const u8 {
    const without_ext = path[0 .. path.len - fs.path.extension(path).len];
    for ([_][]const u8{
        try arena.print("{s}.tbd", .{without_ext}),
        path,
        try arena.print("{s}.dylib", .{without_ext}),
    }) |candidate| {
        try checked_paths.append(arena, candidate);
        Io.Dir.cwd().access(io, candidate, .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => continue,
        };
        return candidate;
    }
    return null;
}

/// Adds the libraries that objects ask for with `LC_LINKER_OPTION`. Those that nothing refers to go
/// away again, like the ones that nobody named on the command line.
fn addAutoLinkedLibraries(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const comp = self.base.comp;
    const gpa = comp.gpa;
    const target = self.getTarget();

    var arena_alloc: std.heap.ArenaAllocator = .init(gpa);
    defer arena_alloc.deinit();
    const arena = arena_alloc.allocator();

    var seen_libraries: std.array_hash_map.String(void) = .empty;
    var seen_frameworks: std.array_hash_map.String(void) = .empty;

    // This also visits the objects of archives that are added here.
    var i: usize = 0;
    while (i < self.objects.items.len) : (i += 1) {
        const index = self.objects.items[i];
        // The list does not move, only the objects do.
        for (self.getFile(index).?.object.linker_options.items) |command| {
            var it = auto_link.Iterator.init(command) catch {
                try self.reportParseError2(index, "invalid linker option", .{});
                break;
            };
            while (true) switch ((it.next() catch {
                try self.reportParseError2(index, "invalid linker option", .{});
                break;
            }) orelse break) {
                .library => |lib| {
                    if (isLibSystem(target, lib.name)) continue;
                    if (comp.config.link_libcpp and std.sig.target.isLibCxxLibName(target, lib.name)) continue;
                    const gop = try seen_libraries.getOrPut(arena, lib.name);
                    if (gop.found_existing) continue;
                    gop.key_ptr.* = try arena.dupe(u8, lib.name);
                    const path = try self.findAutoLinkedLibrary(arena, lib.name) orelse {
                        log.warn("library '{s}' not found, which {f} asks for", .{ lib.name, self.getFile(index).?.object.fmtPath() });
                        continue;
                    };
                    try self.addAutoLinkedLibrary(path, lib);
                },
                .framework => |lib| {
                    const gop = try seen_frameworks.getOrPut(arena, lib.name);
                    if (gop.found_existing) continue;
                    gop.key_ptr.* = try arena.dupe(u8, lib.name);
                    const path = try self.findAutoLinkedFramework(arena, lib.name) orelse {
                        log.warn("framework '{s}' not found, which {f} asks for", .{ lib.name, self.getFile(index).?.object.fmtPath() });
                        continue;
                    };
                    try self.addAutoLinkedLibrary(path, lib);
                },
                .unknown => |text| try self.reportParseError2(index, "unsupported linker option '{s}'", .{text}),
            };
        }
    }

    if (comp.link_diags.hasErrors()) return error.AlreadyReported;
}

/// Names of the library that every program has.
fn isLibSystem(target: *const std.Target, name: []const u8) bool {
    if (std.sig.target.isLibCLibName(target, name)) return true;
    for ([_][]const u8{ "System", "info", "poll", "proc", "dbm" }) |other| {
        if (mem.eql(u8, name, other)) return true;
    }
    return false;
}

fn findAutoLinkedLibrary(self: *MachO, arena: Allocator, name: []const u8) !?[]const u8 {
    const io = self.base.comp.io;
    var dirs: std.ArrayList([]const u8) = .empty;
    for (self.lib_directories) |dir| try dirs.append(arena, dir.path orelse ".");
    // Without a root, this would be the libraries of the machine that we run on.
    if (self.base.comp.sysroot) |root| {
        for ([_][]const u8{ "/usr/lib", "/usr/lib/swift", "/usr/local/lib" }) |dir| {
            try dirs.append(arena, try arena.print("{s}{s}", .{ root, dir }));
        }
    }
    for (dirs.items) |dir| {
        for ([_][]const u8{ ".tbd", ".dylib", ".a" }) |ext| {
            const path = try arena.print("{s}" ++ fs.path.sep_str ++ "lib{s}{s}", .{ dir, name, ext });
            if (try canAccess(io, path)) return path;
        }
    }
    return null;
}

fn findAutoLinkedFramework(self: *MachO, arena: Allocator, name: []const u8) !?[]const u8 {
    const io = self.base.comp.io;
    var dirs: std.ArrayList([]const u8) = .empty;
    for (self.base.comp.framework_dirs) |dir| try dirs.append(arena, dir.path orelse ".");
    if (self.base.comp.sysroot) |root| {
        for ([_][]const u8{ "/System/Library/Frameworks", "/Library/Frameworks" }) |dir| {
            try dirs.append(arena, try arena.print("{s}{s}", .{ root, dir }));
        }
    }
    for (dirs.items) |dir| {
        for ([_][]const u8{ ".tbd", "" }) |ext| {
            const path = try arena.print(
                "{s}" ++ fs.path.sep_str ++ "{s}.framework" ++ fs.path.sep_str ++ "{s}{s}",
                .{ dir, name, name, ext },
            );
            if (try canAccess(io, path)) return path;
        }
    }
    return null;
}

fn canAccess(io: Io, path: []const u8) error{Canceled}!bool {
    Io.Dir.cwd().access(io, path, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return false,
    };
    return true;
}

fn addAutoLinkedLibrary(self: *MachO, full_path: []const u8, option: auto_link.Option.Library) !void {
    const comp = self.base.comp;
    const io = comp.io;

    const lib: SystemLib = .{
        .path = Path.initCwd(full_path),
        .needed = option.needed,
        .weak = option.weak,
    };
    const file = lib.path.root_dir.handle.openFile(io, lib.path.sub_path, .{}) catch |err| {
        comp.link_diags.addParseError(lib.path, "failed to open: {t}", .{err});
        return;
    };
    const fh = try self.addFileHandle(file);
    const fat_arch = try self.parseFatFile(file, lib.path);
    const offset = if (fat_arch) |fa| fa.offset else 0;

    if (readMachHeader(io, file, offset) catch null) |h| {
        if (h.magic == macho.MH_MAGIC_64) {
            if (h.filetype != macho.MH_DYLIB) return comp.link_diags.failParse(lib.path, "not a dynamic library", .{});
            const index = try self.addDylib(lib, false, fh, offset);
            return parseInputFileWorker(self, self.getFile(index).?);
        }
    }
    var buffer: [macho.ARMAG.len]u8 = undefined;
    if (readArMagic(io, file, offset, &buffer) catch null) |ar_magic| {
        if (mem.eql(u8, ar_magic, macho.ARMAG)) {
            const start = self.objects.items.len;
            try self.addArchive(.{ .path = lib.path, .file = file, .must_link = false, .hidden = false }, fh, fat_arch);
            for (self.objects.items[start..]) |index| parseInputFileWorker(self, self.getFile(index).?);
            return;
        }
    }
    const index = try self.addTbd(lib, false, fh);
    parseInputFileWorker(self, self.getFile(index).?);
}

/// Finds the libraries that other libraries re-export.
fn parseDependentDylibs(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const comp = self.base.comp;
    const gpa = comp.gpa;
    const io = comp.io;

    var arena_alloc = std.heap.ArenaAllocator.init(gpa);
    defer arena_alloc.deinit();
    const arena = arena_alloc.allocator();

    // Several libraries can re-export the same one, also each other. One that counts as a part of the
    // library that re-exports it is needed once for each of these.
    const Loaded = struct {
        umbrella: File.Index,
        path: []const u8,
    };
    const LoadedContext = struct {
        pub fn hash(_: @This(), key: Loaded) u32 {
            return @truncate(Hash.hash(key.umbrella, key.path));
        }
        pub fn eql(_: @This(), a: Loaded, b: Loaded, _: usize) bool {
            return a.umbrella == b.umbrella and mem.eql(u8, a.path, b.path);
        }
    };
    var loaded: std.array_hash_map.Custom(Loaded, void, LoadedContext, true) = .empty;
    defer loaded.deinit(gpa);

    // This also visits the libraries that are added here.
    var index: usize = 0;
    while (index < self.dylibs.items.len) : (index += 1) {
        const dylib_index = self.dylibs.items[index];
        // The list does not move, only the libraries do.
        for (self.getFile(dylib_index).?.dylib.dependents.items) |id| {
            const umbrella_index = self.getFile(dylib_index).?.dylib.umbrella;
            var checked_paths: std.ArrayList([]const u8) = .empty;
            const full_path = try self.findDependentDylib(arena, dylib_index, id.name, &checked_paths) orelse {
                try self.reportMissingDependencyError(
                    umbrella_index,
                    id.name,
                    checked_paths.items,
                    "unable to resolve dependency",
                    .{},
                );
                continue;
            };
            const is_hoisted = self.isHoisted(id.name);
            const gop = try loaded.getOrPut(gpa, .{
                .umbrella = if (is_hoisted) 0 else umbrella_index,
                .path = full_path,
            });
            if (gop.found_existing) continue;

            const lib: SystemLib = .{
                .path = Path.initCwd(full_path),
                .weak = self.getFile(dylib_index).?.dylib.weak,
            };
            const file = lib.path.root_dir.handle.openFile(io, lib.path.sub_path, .{}) catch |err| {
                try self.reportDependencyError(umbrella_index, id.name, "failed to open {s}: {t}", .{ full_path, err });
                continue;
            };
            const fh = try self.addFileHandle(file);
            const fat_arch = try self.parseFatFile(file, lib.path);
            const offset = if (fat_arch) |fa| fa.offset else 0;
            const file_index = file_index: {
                if (readMachHeader(io, file, offset) catch null) |h| {
                    if (h.magic == macho.MH_MAGIC_64) {
                        if (h.filetype != macho.MH_DYLIB) {
                            try self.reportDependencyError(umbrella_index, id.name, "{s} is not a dynamic library", .{full_path});
                            continue;
                        }
                        break :file_index try self.addDylib(lib, false, fh, offset);
                    }
                }
                break :file_index try self.addTbd(lib, false, fh);
            };

            const dep_dylib = self.getFile(file_index).?.dylib;
            dep_dylib.parse(self) catch |err| switch (err) {
                // already reported
                error.MalformedDylib,
                error.MalformedTbd,
                error.InvalidMachineType,
                error.InvalidTarget,
                => continue,
                else => |e| return e,
            };
            dep_dylib.hoisted = is_hoisted;
            if (is_hoisted) continue;
            dep_dylib.umbrella = umbrella_index;
            const umbrella = dep_dylib.getUmbrella(self);
            for (dep_dylib.exports.items(.name), dep_dylib.exports.items(.flags)) |off, flags| {
                try umbrella.addExport(gpa, dep_dylib.getString(off), flags);
            }
            for (dep_dylib.rpaths.keys()) |rpath| {
                if (umbrella.rpaths.contains(rpath)) continue;
                const copy = try gpa.dupe(u8, rpath);
                errdefer gpa.free(copy);
                try umbrella.rpaths.put(gpa, copy, {});
            }
        }
    }

    try self.addMovedDylibs();
    for (self.dylibs.items) |dylib_index| try self.getFile(dylib_index).?.dylib.initSymbols(self);
}

/// Makes libraries of the symbols that were elsewhere on the systems that we link for.
fn addMovedDylibs(self: *MachO) !void {
    const gpa = self.base.comp.gpa;

    // The names belong to the libraries.
    var by_name: std.array_hash_map.String(File.Index) = .empty;
    defer by_name.deinit(gpa);
    for (self.dylibs.items) |index| {
        const dylib = self.getFile(index).?.dylib;
        if (!dylib.explicit and !dylib.hoisted) continue;
        const gop = try by_name.getOrPut(gpa, dylib.id.?.name);
        if (!gop.found_existing) gop.value_ptr.* = index;
    }

    const count = self.dylibs.items.len;
    for (0..count) |i| {
        const from_index = self.dylibs.items[i];
        for (self.getFile(from_index).?.dylib.moved.items) |moved| {
            const from = self.getFile(from_index).?.dylib;
            const install_name = from.getString(moved.install_name);
            const index = by_name.get(install_name) orelse new: {
                const new_index = try self.addDylib(.{ .path = from.path, .weak = from.weak }, false, from.file_handle, from.offset);
                const id: Dylib.Id = .{
                    .name = try gpa.dupe(u8, install_name),
                    .timestamp = 2,
                    .current_version = moved.compatibility_version,
                    .compatibility_version = moved.compatibility_version,
                };
                self.getFile(new_index).?.dylib.id = id;
                try by_name.put(gpa, id.name, new_index);
                break :new new_index;
            };
            const to = self.getFile(index).?.dylib;
            try to.addExport(gpa, self.getFile(from_index).?.dylib.getString(moved.symbol), .{});
        }
    }
}

/// When resolving symbols, we approach the problem similarly to `mold`.
/// 1. Resolve symbols across all objects (including those preemptively extracted archives).
/// 2. Resolve symbols across all shared objects.
/// 3. Mark live objects (see `MachO.markLive`)
/// 4. Reset state of all resolved globals since we will redo this bit on the pruned set.
/// 5. Remove references to dead objects/shared objects
/// 6. Re-run symbol resolution on pruned objects and shared objects sets.
pub fn resolveSymbols(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    // Resolve symbols in the ZigObject. For now, we assume that it's always live.
    if (self.getZigObject()) |zo| try zo.asFile().resolveSymbols(self);
    // Resolve symbols on the set of all objects and shared objects (even if some are unneeded).
    for (self.objects.items) |index| try self.getFile(index).?.resolveSymbols(self);
    for (self.dylibs.items) |index| try self.getFile(index).?.resolveSymbols(self);
    if (self.getInternalObject()) |obj| try obj.resolveSymbols(self);

    // Mark live objects.
    self.markLive();

    // Reset state of all globals after marking live objects.
    self.resolver.reset();

    // Prune dead objects.
    var i: usize = 0;
    while (i < self.objects.items.len) {
        const index = self.objects.items[i];
        if (!self.getFile(index).?.object.alive) {
            _ = self.objects.orderedRemove(i);
            self.files.items(.data)[index].object.deinit(self.base.comp.gpa);
            self.files.set(index, .null);
        } else i += 1;
    }

    // Re-resolve the symbols.
    if (self.getZigObject()) |zo| try zo.resolveSymbols(self);
    for (self.objects.items) |index| try self.getFile(index).?.resolveSymbols(self);
    for (self.dylibs.items) |index| try self.getFile(index).?.resolveSymbols(self);
    if (self.getInternalObject()) |obj| try obj.resolveSymbols(self);

    // Merge symbol visibility
    if (self.getZigObject()) |zo| zo.mergeSymbolVisibility(self);
    for (self.objects.items) |index| self.getFile(index).?.object.mergeSymbolVisibility(self);
}

fn markLive(self: *MachO) void {
    const tracy = trace(@src());
    defer tracy.end();

    if (self.getZigObject()) |zo| zo.markLive(self);
    for (self.objects.items) |index| {
        const object = self.getFile(index).?.object;
        if (object.alive) object.markLive(self);
    }
    if (self.getInternalObject()) |obj| obj.markLive(self);
}

fn convertTentativeDefsAndResolveSpecialSymbols(self: *MachO) !void {
    const diags = &self.base.comp.link_diags;
    {
        for (self.objects.items) |index| {
            convertTentativeDefinitionsWorker(self, self.getFile(index).?.object);
        }
        if (self.getInternalObject()) |obj| {
            resolveSpecialSymbolsWorker(self, obj);
        }
    }
    if (diags.hasErrors()) return error.AlreadyReported;
}

fn convertTentativeDefinitionsWorker(self: *MachO, object: *Object) void {
    const tracy = trace(@src());
    defer tracy.end();
    object.convertTentativeDefinitions(self) catch |err| {
        self.reportParseError2(
            object.index,
            "unexpected error occurred while converting tentative symbols into defined symbols: {s}",
            .{@errorName(err)},
        ) catch {};
    };
}

fn resolveSpecialSymbolsWorker(self: *MachO, obj: *InternalObject) void {
    const tracy = trace(@src());
    defer tracy.end();

    const diags = &self.base.comp.link_diags;

    obj.resolveBoundarySymbols(self) catch |err|
        return diags.addError("failed to resolve boundary symbols: {s}", .{@errorName(err)});
    obj.resolveObjcMsgSendSymbols(self) catch |err|
        return diags.addError("failed to resolve ObjC msgsend stubs: {s}", .{@errorName(err)});
}

pub fn dedupLiterals(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const gpa = self.base.comp.gpa;
    var lp: LiteralPool = .{};
    defer lp.deinit(gpa);

    if (self.getZigObject()) |zo| {
        try zo.resolveLiterals(&lp, self);
    }
    for (self.objects.items) |index| {
        try self.getFile(index).?.object.resolveLiterals(&lp, self);
    }
    if (self.getInternalObject()) |object| {
        try object.resolveLiterals(&lp, self);
    }

    {
        if (self.getZigObject()) |zo| {
            File.dedupLiterals(zo.asFile(), lp, self);
        }
        for (self.objects.items) |index| {
            File.dedupLiterals(self.getFile(index).?, lp, self);
        }
        if (self.getInternalObject()) |object| {
            File.dedupLiterals(object.asFile(), lp, self);
        }
    }
}

fn claimUnresolved(self: *MachO) void {
    if (self.getZigObject()) |zo| {
        zo.asFile().claimUnresolved(self);
    }
    for (self.objects.items) |index| {
        self.getFile(index).?.claimUnresolved(self);
    }
}

fn checkDuplicates(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const diags = &self.base.comp.link_diags;

    {
        if (self.getZigObject()) |zo| {
            checkDuplicatesWorker(self, zo.asFile());
        }
        for (self.objects.items) |index| {
            checkDuplicatesWorker(self, self.getFile(index).?);
        }
        if (self.getInternalObject()) |obj| {
            checkDuplicatesWorker(self, obj.asFile());
        }
    }

    if (diags.hasErrors()) return error.AlreadyReported;

    try self.reportDuplicates();
}

fn checkDuplicatesWorker(self: *MachO, file: File) void {
    const tracy = trace(@src());
    defer tracy.end();
    file.checkDuplicates(self) catch |err| {
        self.reportParseError2(file.getIndex(), "failed to check for duplicate definitions: {s}", .{
            @errorName(err),
        }) catch {};
    };
}

fn markImportsAndExports(self: *MachO) void {
    const tracy = trace(@src());
    defer tracy.end();

    if (self.getZigObject()) |zo| {
        zo.asFile().markImportsExports(self);
    }
    for (self.objects.items) |index| {
        self.getFile(index).?.markImportsExports(self);
    }
    if (self.getInternalObject()) |obj| {
        obj.asFile().markImportsExports(self);
    }
}

fn removeDuplicateDylibs(self: *MachO) Allocator.Error!void {
    const gpa = self.base.comp.gpa;

    var dylib_names: std.array_hash_map.String(File.Index) = .empty;
    defer dylib_names.deinit(gpa);
    try dylib_names.ensureUnusedCapacity(gpa, self.dylibs.items.len);

    var i: usize = 0;
    while (i < self.dylibs.items.len) {
        const file_index = self.dylibs.items[i];
        const dylib = self.getFile(file_index).?.dylib;
        const gop = dylib_names.getOrPutAssumeCapacity(dylib.id.?.name);
        if (!gop.found_existing) {
            gop.value_ptr.* = file_index;
            i += 1;
            continue;
        }
        // The one that stays has what all of them were given for.
        const first = self.getFile(gop.value_ptr.*).?.dylib;
        first.needed = first.needed or dylib.needed;
        first.weak = first.weak and dylib.weak;
        first.reexport = first.reexport or dylib.reexport;
        first.explicit = first.explicit or dylib.explicit;
        first.hoisted = first.hoisted or dylib.hoisted;
        for (self.dylibs.items) |other_index| {
            const other = self.getFile(other_index).?.dylib;
            if (other.umbrella == file_index) other.umbrella = gop.value_ptr.*;
        }
        _ = self.dylibs.orderedRemove(i);
        dylib.deinit(gpa);
        self.files.set(file_index, .null);
    }
}

fn deadStripDylibs(self: *MachO) void {
    const tracy = trace(@src());
    defer tracy.end();

    for (self.dylibs.items) |index| {
        self.getFile(index).?.dylib.markReferenced(self);
    }

    var i: usize = 0;
    while (i < self.dylibs.items.len) {
        const index = self.dylibs.items[i];
        if (!self.getFile(index).?.dylib.isAlive(self)) {
            _ = self.dylibs.orderedRemove(i);
            self.files.items(.data)[index].dylib.deinit(self.base.comp.gpa);
            self.files.set(index, .null);
        } else i += 1;
    }
}

fn scanRelocs(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const diags = &self.base.comp.link_diags;

    {
        if (self.getZigObject()) |zo| {
            scanRelocsWorker(self, zo.asFile());
        }
        for (self.objects.items) |index| {
            scanRelocsWorker(self, self.getFile(index).?);
        }
        if (self.getInternalObject()) |obj| {
            scanRelocsWorker(self, obj.asFile());
        }
    }

    if (diags.hasErrors()) return error.AlreadyReported;

    if (self.getInternalObject()) |obj| {
        try obj.checkUndefs(self);
    }
    try self.reportUndefs();

    if (self.getZigObject()) |zo| {
        try zo.asFile().createSymbolIndirection(self);
    }
    for (self.objects.items) |index| {
        try self.getFile(index).?.createSymbolIndirection(self);
    }
    for (self.dylibs.items) |index| {
        try self.getFile(index).?.createSymbolIndirection(self);
    }
    if (self.getInternalObject()) |obj| {
        try obj.asFile().createSymbolIndirection(self);
    }
}

fn scanRelocsWorker(self: *MachO, file: File) void {
    file.scanRelocs(self) catch |err| {
        self.reportParseError2(file.getIndex(), "failed to scan relocations: {s}", .{
            @errorName(err),
        }) catch {};
    };
}

fn sortGlobalSymbolsByName(self: *MachO, symbols: []SymbolResolver.Index) void {
    const lessThan = struct {
        fn lessThan(ctx: *MachO, lhs: SymbolResolver.Index, rhs: SymbolResolver.Index) bool {
            const lhs_name = ctx.resolver.keys.items[lhs - 1].getName(ctx);
            const rhs_name = ctx.resolver.keys.items[rhs - 1].getName(ctx);
            return mem.order(u8, lhs_name, rhs_name) == .lt;
        }
    }.lessThan;
    mem.sort(SymbolResolver.Index, symbols, self, lessThan);
}

fn reportUndefs(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    if (self.undefined_treatment == .suppress or
        self.undefined_treatment == .dynamic_lookup) return;
    if (self.undefs.keys().len == 0) return; // Nothing to do

    const gpa = self.base.comp.gpa;
    const diags = &self.base.comp.link_diags;
    const max_notes = 4;

    // We will sort by name, and then by file to ensure deterministic output.
    var keys: std.ArrayList(SymbolResolver.Index) = try .initCapacity(gpa, self.undefs.keys().len);
    defer keys.deinit(gpa);
    keys.appendSliceAssumeCapacity(self.undefs.keys());
    self.sortGlobalSymbolsByName(keys.items);

    const refLessThan = struct {
        fn lessThan(ctx: void, lhs: Ref, rhs: Ref) bool {
            _ = ctx;
            return lhs.lessThan(rhs);
        }
    }.lessThan;

    for (self.undefs.values()) |*undefs| switch (undefs.*) {
        .refs => |refs| mem.sort(Ref, refs.items, {}, refLessThan),
        else => {},
    };

    for (keys.items) |key| {
        const undef_sym = self.resolver.keys.items[key - 1];
        const notes = self.undefs.get(key).?;
        const nnotes = nnotes: {
            const nnotes = switch (notes) {
                .refs => |refs| refs.items.len,
                else => 1,
            };
            break :nnotes @min(nnotes, max_notes) + @intFromBool(nnotes > max_notes);
        };

        var err = try diags.addErrorWithNotes(nnotes);
        try err.addMsg("undefined symbol: {s}", .{undef_sym.getName(self)});

        switch (notes) {
            .force_undefined => err.addNote("referenced with linker flag -u", .{}),
            .entry => err.addNote("referenced with linker flag -e", .{}),
            .dyld_stub_binder, .objc_msgsend => err.addNote("referenced implicitly", .{}),
            .refs => |refs| {
                var inote: usize = 0;
                while (inote < @min(refs.items.len, max_notes)) : (inote += 1) {
                    const ref = refs.items[inote];
                    const file = self.getFile(ref.file).?;
                    const atom = ref.getAtom(self).?;
                    err.addNote("referenced by {f}:{s}", .{ file.fmtPath(), atom.getName(self) });
                }

                if (refs.items.len > max_notes) {
                    const remaining = refs.items.len - max_notes;
                    err.addNote("referenced {d} more times", .{remaining});
                }
            },
        }
    }

    return error.HasUndefinedSymbols;
}

fn initOutputSections(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    for (self.objects.items) |index| {
        try self.getFile(index).?.initOutputSections(self);
    }
    if (self.getInternalObject()) |obj| {
        try obj.asFile().initOutputSections(self);
    }
    self.text_sect_index = self.getSectionByName("__TEXT", "__text") orelse
        try self.addSection("__TEXT", "__text", .{
            .alignment = switch (self.getTarget().cpu.arch) {
                .x86_64 => 0,
                .aarch64 => 2,
                else => unreachable,
            },
            .flags = macho.S_REGULAR |
                macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS,
        });
    self.data_sect_index = self.getSectionByName("__DATA", "__data") orelse
        try self.addSection("__DATA", "__data", .{});
}

fn initSyntheticSections(self: *MachO) !void {
    const cpu_arch = self.getTarget().cpu.arch;

    if (self.got.symbols.items.len > 0) {
        self.got_sect_index = try self.addSection("__DATA_CONST", "__got", .{
            .flags = macho.S_NON_LAZY_SYMBOL_POINTERS,
            .reserved1 = @intCast(self.stubs.symbols.items.len),
        });
    }

    if (self.stubs.symbols.items.len > 0) {
        self.stubs_sect_index = try self.addSection("__TEXT", "__stubs", .{
            .flags = macho.S_SYMBOL_STUBS |
                macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS,
            .reserved1 = 0,
            .reserved2 = switch (cpu_arch) {
                .x86_64 => 6,
                .aarch64 => 3 * @sizeOf(u32),
                else => 0,
            },
        });
        if (!self.uses_chained_fixups) {
            self.stubs_helper_sect_index = try self.addSection("__TEXT", "__stub_helper", .{
                .flags = macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS,
            });
        }
        // With chained fixups nothing is bound lazily, and the pointers never change after that.
        self.la_symbol_ptr_sect_index = try self.addSection(
            if (self.uses_chained_fixups) "__DATA_CONST" else "__DATA",
            "__la_symbol_ptr",
            .{
                .flags = if (self.uses_chained_fixups) macho.S_NON_LAZY_SYMBOL_POINTERS else macho.S_LAZY_SYMBOL_POINTERS,
                .reserved1 = @intCast(self.stubs.symbols.items.len + self.got.symbols.items.len),
            },
        );
    }

    if (self.objc_stubs.symbols.items.len > 0) {
        self.objc_stubs_sect_index = try self.addSection("__TEXT", "__objc_stubs", .{
            .flags = macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS,
        });
    }

    if (self.tlv_ptr.symbols.items.len > 0) {
        self.tlv_ptr_sect_index = try self.addSection("__DATA", "__thread_ptrs", .{
            .flags = macho.S_THREAD_LOCAL_VARIABLE_POINTERS,
        });
    }

    if (self.getZigObject()) |zo| zo.collectUnwindInfo(self) catch |err| switch (err) {
        error.OutOfMemory, error.AlreadyReported => |e| return e,
        else => |e| return self.base.comp.link_diags.fail("failed to read our own functions: {t}", .{e}),
    };

    const needs_unwind_info = for (self.objects.items) |index| {
        if (self.getFile(index).?.object.hasUnwindRecords()) break true;
    } else if (self.getZigObject()) |zo| zo.hasUnwindRecords() else false;
    if (needs_unwind_info) {
        self.unwind_info_sect_index = try self.addSection("__TEXT", "__unwind_info", .{});
    }

    const needs_eh_frame = for (self.objects.items) |index| {
        if (self.getFile(index).?.object.hasEhFrameRecords()) break true;
    } else if (self.getZigObject()) |zo| zo.hasEhFrameRecords() else false;
    if (needs_eh_frame) {
        assert(needs_unwind_info);
        self.eh_frame_sect_index = try self.addSection("__TEXT", "__eh_frame", .{
            .flags = macho.S_COALESCED | macho.S_ATTR_NO_TOC | macho.S_ATTR_STRIP_STATIC_SYMS | macho.S_ATTR_LIVE_SUPPORT,
        });
    }

    if (self.getInternalObject()) |obj| {
        const gpa = self.base.comp.gpa;

        for (obj.boundary_symbols.items) |sym_index| {
            const ref = obj.getSymbolRef(sym_index, self);
            const sym = ref.getSymbol(self).?;
            const name = sym.getName(self);

            if (eatPrefix(name, "segment$start$")) |segname| {
                if (self.getSegmentByName(segname) == null) { // TODO check segname is valid
                    const prot = getSegmentProt(segname);
                    _ = try self.segments.append(gpa, .{
                        .cmdsize = @sizeOf(macho.segment_command_64),
                        .segname = makeStaticString(segname),
                        .initprot = prot,
                        .maxprot = prot,
                    });
                }
            } else if (eatPrefix(name, "segment$end$")) |segname| {
                if (self.getSegmentByName(segname) == null) { // TODO check segname is valid
                    const prot = getSegmentProt(segname);
                    _ = try self.segments.append(gpa, .{
                        .cmdsize = @sizeOf(macho.segment_command_64),
                        .segname = makeStaticString(segname),
                        .initprot = prot,
                        .maxprot = prot,
                    });
                }
            } else if (eatPrefix(name, "section$start$")) |actual_name| {
                const sep = mem.findScalar(u8, actual_name, '$') orelse {
                    self.base.comp.link_diags.addError("symbol '{s}' has no section name: expected SEGMENT$SECTION", .{name});
                    continue;
                };
                const segname = actual_name[0..sep]; // TODO check segname is valid
                const sectname = actual_name[sep + 1 ..]; // TODO check sectname is valid
                if (self.getSectionByName(segname, sectname) == null) {
                    _ = try self.addSection(segname, sectname, .{});
                }
            } else if (eatPrefix(name, "section$end$")) |actual_name| {
                const sep = mem.findScalar(u8, actual_name, '$') orelse {
                    self.base.comp.link_diags.addError("symbol '{s}' has no section name: expected SEGMENT$SECTION", .{name});
                    continue;
                };
                const segname = actual_name[0..sep]; // TODO check segname is valid
                const sectname = actual_name[sep + 1 ..]; // TODO check sectname is valid
                if (self.getSectionByName(segname, sectname) == null) {
                    _ = try self.addSection(segname, sectname, .{});
                }
            } else unreachable;
        }
    }
}

fn getSegmentProt(segname: []const u8) macho.vm_prot_t {
    if (mem.eql(u8, segname, "__PAGEZERO")) return .{};
    if (mem.eql(u8, segname, "__TEXT")) return .{ .READ = true, .EXEC = true };
    if (mem.eql(u8, segname, "__LINKEDIT")) return .{ .READ = true };
    return .{ .READ = true, .WRITE = true };
}

fn getSegmentRank(segname: []const u8) u8 {
    if (mem.eql(u8, segname, "__PAGEZERO")) return 0x0;
    if (mem.eql(u8, segname, "__LINKEDIT")) return 0xf;
    // The code of the `ZigObject` comes right behind the rest of the code (and the stubs), so that
    // calls between them stay in reach however much data the program has.
    if (mem.eql(u8, segname, "__TEXT_ZIG")) return 0x2;
    if (mem.eql(u8, segname, "__CONST_ZIG")) return 0xb;
    if (mem.eql(u8, segname, "__DATA_ZIG")) return 0xc;
    if (mem.eql(u8, segname, "__BSS_ZIG")) return 0xd;
    if (mem.startsWith(u8, segname, "__TEXT")) return 0x1;
    if (mem.startsWith(u8, segname, "__DATA_CONST")) return 0x3;
    if (mem.startsWith(u8, segname, "__DATA")) return 0x4;
    return 0x5;
}

fn segmentLessThan(ctx: void, lhs: []const u8, rhs: []const u8) bool {
    _ = ctx;
    const lhs_rank = getSegmentRank(lhs);
    const rhs_rank = getSegmentRank(rhs);
    if (lhs_rank == rhs_rank) {
        return mem.order(u8, lhs, rhs) == .lt;
    }
    return lhs_rank < rhs_rank;
}

fn getSectionRank(section: macho.section_64) u8 {
    if (section.isCode()) {
        if (mem.eql(u8, "__text", section.sectName())) return 0x0;
        if (section.type() == macho.S_SYMBOL_STUBS) return 0x1;
        return 0x2;
    }
    switch (section.type()) {
        macho.S_NON_LAZY_SYMBOL_POINTERS,
        macho.S_LAZY_SYMBOL_POINTERS,
        => return 0x0,

        macho.S_MOD_INIT_FUNC_POINTERS => return 0x1,
        macho.S_MOD_TERM_FUNC_POINTERS => return 0x2,
        macho.S_ZEROFILL => return 0xf,
        macho.S_THREAD_LOCAL_REGULAR => return 0xd,
        macho.S_THREAD_LOCAL_ZEROFILL => return 0xe,

        else => {
            if (mem.eql(u8, "__unwind_info", section.sectName())) return 0xe;
            if (mem.eql(u8, "__compact_unwind", section.sectName())) return 0xe;
            if (mem.eql(u8, "__eh_frame", section.sectName())) return 0xf;
            return 0x3;
        },
    }
}

fn sectionLessThan(ctx: void, lhs: macho.section_64, rhs: macho.section_64) bool {
    if (mem.eql(u8, lhs.segName(), rhs.segName())) {
        const lhs_rank = getSectionRank(lhs);
        const rhs_rank = getSectionRank(rhs);
        if (lhs_rank == rhs_rank) {
            return mem.order(u8, lhs.sectName(), rhs.sectName()) == .lt;
        }
        return lhs_rank < rhs_rank;
    }
    return segmentLessThan(ctx, lhs.segName(), rhs.segName());
}

pub fn sortSections(self: *MachO) !void {
    const Entry = struct {
        index: u8,

        pub fn lessThan(macho_file: *MachO, lhs: @This(), rhs: @This()) bool {
            return sectionLessThan(
                {},
                macho_file.sections.items(.header)[lhs.index],
                macho_file.sections.items(.header)[rhs.index],
            );
        }
    };

    const gpa = self.base.comp.gpa;

    var entries: std.ArrayList(Entry) = try .initCapacity(gpa, self.sections.slice().len);
    defer entries.deinit(gpa);
    for (0..self.sections.slice().len) |index| {
        entries.appendAssumeCapacity(.{ .index = @intCast(index) });
    }

    mem.sort(Entry, entries.items, self, Entry.lessThan);

    const backlinks = try gpa.alloc(u8, entries.items.len);
    defer gpa.free(backlinks);
    for (entries.items, 0..) |entry, i| {
        backlinks[entry.index] = @intCast(i);
    }

    var slice = self.sections.toOwnedSlice();
    defer slice.deinit(gpa);

    try self.sections.ensureTotalCapacity(gpa, slice.len);
    for (entries.items) |sorted| {
        self.sections.appendAssumeCapacity(slice.get(sorted.index));
    }

    for (&[_]*?u8{
        &self.text_sect_index,
        &self.data_sect_index,
        &self.got_sect_index,
        &self.zig_text_sect_index,
        &self.zig_const_sect_index,
        &self.zig_data_sect_index,
        &self.zig_bss_sect_index,
        &self.stubs_sect_index,
        &self.stubs_helper_sect_index,
        &self.la_symbol_ptr_sect_index,
        &self.tlv_ptr_sect_index,
        &self.eh_frame_sect_index,
        &self.unwind_info_sect_index,
        &self.objc_stubs_sect_index,
        &self.debug_str_sect_index,
        &self.debug_info_sect_index,
        &self.debug_abbrev_sect_index,
        &self.debug_aranges_sect_index,
        &self.debug_line_sect_index,
        &self.debug_line_str_sect_index,
        &self.debug_loclists_sect_index,
        &self.debug_rnglists_sect_index,
    }) |maybe_index| {
        if (maybe_index.*) |*index| {
            index.* = backlinks[index.*];
        }
    }

    if (self.getZigObject()) |zo| {
        for (zo.getAtoms()) |atom_index| {
            const atom = zo.getAtom(atom_index) orelse continue;
            if (!atom.isAlive()) continue;
            atom.out_n_sect = backlinks[atom.out_n_sect];
        }
        if (zo.dwarf) |*dwarf| dwarf.reloadSectionMetadata();
    }

    for (self.objects.items) |index| {
        const file = self.getFile(index).?;
        for (file.getAtoms()) |atom_index| {
            const atom = file.getAtom(atom_index) orelse continue;
            if (!atom.isAlive()) continue;
            atom.out_n_sect = backlinks[atom.out_n_sect];
        }
    }

    if (self.getInternalObject()) |object| {
        for (object.getAtoms()) |atom_index| {
            const atom = object.getAtom(atom_index) orelse continue;
            if (!atom.isAlive()) continue;
            atom.out_n_sect = backlinks[atom.out_n_sect];
        }
    }
}

pub fn addAtomsToSections(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const gpa = self.base.comp.gpa;

    if (self.getZigObject()) |zo| {
        for (zo.getAtoms()) |atom_index| {
            const atom = zo.getAtom(atom_index) orelse continue;
            if (!atom.isAlive()) continue;
            if (self.isZigSection(atom.out_n_sect)) continue;
            const atoms = &self.sections.items(.atoms)[atom.out_n_sect];
            try atoms.append(gpa, .{ .index = atom_index, .file = zo.index });
        }
    }
    for (self.objects.items) |index| {
        const file = self.getFile(index).?;
        for (file.getAtoms()) |atom_index| {
            const atom = file.getAtom(atom_index) orelse continue;
            if (!atom.isAlive()) continue;
            const atoms = &self.sections.items(.atoms)[atom.out_n_sect];
            try atoms.append(gpa, .{ .index = atom_index, .file = index });
        }
    }
    if (self.getInternalObject()) |object| {
        for (object.getAtoms()) |atom_index| {
            const atom = object.getAtom(atom_index) orelse continue;
            if (!atom.isAlive()) continue;
            const atoms = &self.sections.items(.atoms)[atom.out_n_sect];
            try atoms.append(gpa, .{ .index = atom_index, .file = object.index });
        }
    }
}

fn calcSectionSizes(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const diags = &self.base.comp.link_diags;
    const cpu_arch = self.getTarget().cpu.arch;

    if (self.data_sect_index) |idx| {
        const header = &self.sections.items(.header)[idx];
        header.size += @sizeOf(u64);
        header.@"align" = 3;
    }

    {
        const slice = self.sections.slice();
        for (slice.items(.header), slice.items(.atoms), 0..) |header, atoms, i| {
            if (atoms.items.len == 0) continue;
            if (self.requiresThunks() and header.isCode()) continue;
            calcSectionSizeWorker(self, @as(u8, @intCast(i)));
        }

        if (self.requiresThunks()) {
            for (slice.items(.header), slice.items(.atoms), 0..) |header, atoms, i| {
                if (!header.isCode()) continue;
                if (atoms.items.len == 0) continue;
                createThunksWorker(self, @as(u8, @intCast(i)));
            }
        }

        if (self.requiresThunks()) try self.createZigThunks();

        // At this point, we can also calculate most of the symtab and data-in-code linkedit section sizes
        if (self.getZigObject()) |zo| {
            File.calcSymtabSize(zo.asFile(), self);
        }
        for (self.objects.items) |index| {
            File.calcSymtabSize(self.getFile(index).?, self);
        }
        for (self.dylibs.items) |index| {
            File.calcSymtabSize(self.getFile(index).?, self);
        }
        if (self.getInternalObject()) |obj| {
            File.calcSymtabSize(obj.asFile(), self);
        }
    }

    if (diags.hasErrors()) return error.AlreadyReported;

    try self.calcSymtabSize();

    if (self.got_sect_index) |idx| {
        const header = &self.sections.items(.header)[idx];
        header.size = self.got.size();
        header.@"align" = 3;
    }

    if (self.stubs_sect_index) |idx| {
        const header = &self.sections.items(.header)[idx];
        header.size = self.stubs.size(self);
        header.@"align" = switch (cpu_arch) {
            .x86_64 => 1,
            .aarch64 => 2,
            else => 0,
        };
    }

    if (self.stubs_helper_sect_index) |idx| {
        const header = &self.sections.items(.header)[idx];
        header.size = self.stubs_helper.size(self);
        header.@"align" = 2;
    }

    if (self.la_symbol_ptr_sect_index) |idx| {
        const header = &self.sections.items(.header)[idx];
        header.size = self.la_symbol_ptr.size(self);
        header.@"align" = 3;
    }

    if (self.tlv_ptr_sect_index) |idx| {
        const header = &self.sections.items(.header)[idx];
        header.size = self.tlv_ptr.size();
        header.@"align" = 3;
    }

    if (self.objc_stubs_sect_index) |idx| {
        const header = &self.sections.items(.header)[idx];
        header.size = self.objc_stubs.size(self);
        header.@"align" = switch (cpu_arch) {
            .x86_64 => 0,
            .aarch64 => 2,
            else => 0,
        };
    }
}

fn calcSectionSizeWorker(self: *MachO, sect_id: u8) void {
    const tracy = trace(@src());
    defer tracy.end();

    const diags = &self.base.comp.link_diags;

    const doWork = struct {
        fn doWork(macho_file: *MachO, header: *macho.section_64, atoms: []const Ref) !void {
            for (atoms) |ref| {
                const atom = ref.getAtom(macho_file).?;
                const atom_alignment = atom.alignment.toByteUnits() orelse 1;
                const offset = mem.alignForward(u64, header.size, atom_alignment);
                const padding = offset - header.size;
                atom.value = offset;
                header.size += padding + atom.size;
                header.@"align" = @max(header.@"align", atom.alignment.toLog2Units());
            }
        }
    }.doWork;
    const slice = self.sections.slice();
    const header = &slice.items(.header)[sect_id];
    const atoms = slice.items(.atoms)[sect_id].items;
    doWork(self, header, atoms) catch |err| {
        try diags.addError("failed to calculate size of section '{s},{s}': {s}", .{
            header.segName(), header.sectName(), @errorName(err),
        });
    };
}

fn createThunksWorker(self: *MachO, sect_id: u8) void {
    const tracy = trace(@src());
    defer tracy.end();
    const diags = &self.base.comp.link_diags;
    self.createThunks(sect_id) catch |err| {
        const header = self.sections.items(.header)[sect_id];
        diags.addError("failed to create thunks and calculate size of section '{s},{s}': {s}", .{
            header.segName(), header.sectName(), @errorName(err),
        });
    };
}

fn generateUnwindInfo(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const diags = &self.base.comp.link_diags;

    if (self.eh_frame_sect_index) |index| {
        const sect = &self.sections.items(.header)[index];
        sect.size = try eh_frame.calcSize(self);
        sect.@"align" = 3;
    }
    if (self.unwind_info_sect_index) |index| {
        const sect = &self.sections.items(.header)[index];
        self.unwind_info.generate(self) catch |err| switch (err) {
            error.TooManyPersonalities => return diags.fail("too many personalities in unwind info", .{}),
            else => |e| return e,
        };
        sect.size = self.unwind_info.calcSize();
        sect.@"align" = 2;
    }
}

fn initSegments(self: *MachO) !void {
    const gpa = self.base.comp.gpa;
    const slice = self.sections.slice();

    // Add __PAGEZERO if required
    const pagezero_size = self.pagezero_size orelse default_pagezero_size;
    const aligned_pagezero_size = mem.alignBackward(u64, pagezero_size, self.getSegmentAlignment());
    if (!self.base.isDynLib() and aligned_pagezero_size > 0) {
        if (aligned_pagezero_size != pagezero_size) {
            // TODO convert into a warning
            log.warn("requested __PAGEZERO size (0x{x}) is not page aligned", .{pagezero_size});
            log.warn("  rounding down to 0x{x}", .{aligned_pagezero_size});
        }
        self.pagezero_seg_index = try self.addSegment("__PAGEZERO", .{ .vmsize = aligned_pagezero_size });
    }

    // __TEXT segment is non-optional
    self.text_seg_index = try self.addSegment("__TEXT", .{ .prot = getSegmentProt("__TEXT") });

    // Next, create segments required by sections
    for (slice.items(.header)) |header| {
        const segname = header.segName();
        if (self.getSegmentByName(segname) == null) {
            _ = try self.addSegment(segname, .{ .prot = getSegmentProt(segname) });
        }
    }

    // Code of the program that has a segment of its own
    for (slice.items(.header)) |header| {
        const segname = header.segName();
        if (!header.isCode() or mem.endsWith(u8, segname, "_ZIG") or mem.startsWith(u8, segname, "__DATA")) continue;
        const segment = &self.segments.items[self.getSegmentByName(segname).?];
        segment.initprot = getSegmentProt("__TEXT");
        segment.maxprot = segment.initprot;
    }

    // Add __LINKEDIT
    self.linkedit_seg_index = try self.addSegment("__LINKEDIT", .{ .prot = getSegmentProt("__LINKEDIT") });

    // Sort segments
    const Entry = struct {
        index: u8,

        pub fn lessThan(macho_file: *MachO, lhs: @This(), rhs: @This()) bool {
            return segmentLessThan(
                {},
                macho_file.segments.items[lhs.index].segName(),
                macho_file.segments.items[rhs.index].segName(),
            );
        }
    };

    var entries: std.ArrayList(Entry) = try .initCapacity(gpa, self.segments.items.len);
    defer entries.deinit(gpa);
    for (0..self.segments.items.len) |index| {
        entries.appendAssumeCapacity(.{ .index = @intCast(index) });
    }

    mem.sort(Entry, entries.items, self, Entry.lessThan);

    const backlinks = try gpa.alloc(u8, entries.items.len);
    defer gpa.free(backlinks);
    for (entries.items, 0..) |entry, i| {
        backlinks[entry.index] = @intCast(i);
    }

    const segments = try self.segments.toOwnedSlice(gpa);
    defer gpa.free(segments);

    try self.segments.ensureTotalCapacityPrecise(gpa, segments.len);
    for (entries.items) |sorted| {
        self.segments.appendAssumeCapacity(segments[sorted.index]);
    }

    for (&[_]*?u8{
        &self.pagezero_seg_index,
        &self.text_seg_index,
        &self.linkedit_seg_index,
        &self.zig_text_seg_index,
        &self.zig_const_seg_index,
        &self.zig_data_seg_index,
        &self.zig_bss_seg_index,
    }) |maybe_index| {
        if (maybe_index.*) |*index| {
            index.* = backlinks[index.*];
        }
    }

    // Attach sections to segments
    for (slice.items(.header), slice.items(.segment_id)) |header, *seg_id| {
        const segname = header.segName();
        const segment_id = self.getSegmentByName(segname) orelse blk: {
            const segment_id = @as(u8, @intCast(self.segments.items.len));
            const protection = getSegmentProt(segname);
            try self.segments.append(gpa, .{
                .cmdsize = @sizeOf(macho.segment_command_64),
                .segname = makeStaticString(segname),
                .maxprot = protection,
                .initprot = protection,
            });
            break :blk segment_id;
        };
        const segment = &self.segments.items[segment_id];
        segment.cmdsize += @sizeOf(macho.section_64);
        segment.nsects += 1;
        seg_id.* = segment_id;
    }

    // Set __DATA_CONST as READ_ONLY
    if (self.getSegmentByName("__DATA_CONST")) |seg_id| {
        const seg = &self.segments.items[seg_id];
        seg.flags |= macho.SG_READ_ONLY;
    }
}

fn allocateSections(self: *MachO) !void {
    const header_size = try load_commands.calcMinHeaderSize(self);
    self.header_size = header_size;
    var vmaddr: u64 = if (self.pagezero_seg_index) |index|
        self.segments.items[index].vmaddr + self.segments.items[index].vmsize
    else
        0;
    vmaddr += header_size;
    var fileoff = header_size;
    var prev_seg_id: u8 = if (self.pagezero_seg_index) |index| index + 1 else 0;

    const page_size = self.getSegmentAlignment();
    const slice = self.sections.slice();

    // The offset of a thread-local variable counts from the start of the first of these sections,
    // and dyld aligns only that start: every one of them must keep the strictest alignment.
    {
        var tls_align: u32 = 0;
        for (slice.items(.header)) |header| {
            if (isThreadLocalSection(header)) tls_align = @max(tls_align, header.@"align");
        }
        for (slice.items(.header)) |*header| {
            if (isThreadLocalSection(header.*)) header.@"align" = tls_align;
        }
    }

    // dyld wants the segments in the same order in the file as in memory. The sections are sorted
    // by segment already, so that each segment simply follows the one before it. The addresses of
    // the segments of the `ZigObject` are free to change up to this point, since everything that
    // refers to them is a relocation; their contents however are in the file by now.
    const packed_ = try self.takeZigSections();
    defer if (packed_) |x| self.base.comp.gpa.free(x);
    var taken: usize = 0;
    for (
        slice.items(.header),
        slice.items(.segment_id),
        0..,
    ) |*header, curr_seg_id, sect_id| {
        const alignment = try self.alignPow(header.@"align");

        if (self.isZigSection(@intCast(sect_id))) {
            // The only section of its segment.
            const seg = &self.segments.items[curr_seg_id];
            vmaddr = mem.alignForward(u64, vmaddr, @max(page_size, alignment));
            header.addr = vmaddr;
            seg.vmaddr = vmaddr;
            seg.vmsize = header.size;
            vmaddr += header.size;

            if (!header.isZerofill()) {
                fileoff = mem.alignForward(u32, fileoff, page_size);
                if (packed_) |bytes| {
                    const size = try self.cast(usize, header.size);
                    header.offset = fileoff;
                    try self.base.file.?.writePositionalAll(self.base.comp.io, bytes[taken..][0..size], fileoff);
                    taken += size;
                } else if (header.offset < fileoff) try self.moveZigSectionToEnd(header, fileoff);
                seg.fileoff = header.offset;
                seg.filesize = header.size;
                fileoff = try self.cast(u32, header.offset + header.size);
            }

            prev_seg_id = curr_seg_id;
            continue;
        }

        if (prev_seg_id != curr_seg_id) {
            vmaddr = mem.alignForward(u64, vmaddr, page_size);
            fileoff = mem.alignForward(u32, fileoff, page_size);
        }

        vmaddr = mem.alignForward(u64, vmaddr, alignment);
        header.addr = vmaddr;
        vmaddr += header.size;

        if (!header.isZerofill()) {
            fileoff = mem.alignForward(u32, fileoff, alignment);
            header.offset = fileoff;
            fileoff = try self.cast(u32, @as(u64, fileoff) + header.size);
        }

        prev_seg_id = curr_seg_id;
    }
}

fn isThreadLocalSection(header: macho.section_64) bool {
    return switch (header.type()) {
        macho.S_THREAD_LOCAL_REGULAR, macho.S_THREAD_LOCAL_ZEROFILL => true,
        else => false,
    };
}

/// A section of the `ZigObject` moved whenever it had no more space, and left a hole in the file. Takes all
/// of them out of it, in order, so that `allocateSections` puts them back without the holes. Null where
/// the program is updated later: then there has to be space.
fn takeZigSections(self: *MachO) !?[]u8 {
    const comp = self.base.comp;
    if (comp.config.incremental) return null;
    var total: usize = 0;
    for (self.sections.items(.header), 0..) |header, i| {
        if (self.isZigSection(@intCast(i)) and !header.isZerofill()) total += try self.cast(usize, header.size);
    }
    const bytes = try comp.gpa.alloc(u8, total);
    errdefer comp.gpa.free(bytes);
    var n: usize = 0;
    for (self.sections.items(.header), 0..) |header, i| {
        if (!self.isZigSection(@intCast(i)) or header.isZerofill()) continue;
        const size = try self.cast(usize, header.size);
        const got = try self.base.file.?.readPositionalAll(comp.io, bytes[n..][0..size], header.offset);
        // What was never written is zero.
        @memset(bytes[n..][got..size], 0);
        n += size;
    }
    // The rest is not written yet. What is between the sections has to be zero.
    try self.base.file.?.setLength(comp.io, 0);
    return bytes;
}

/// A section of the `ZigObject` grew wherever there was space in the file. Moves one that comes
/// before `min_offset` behind everything that has a place already.
fn moveZigSectionToEnd(self: *MachO, header: *macho.section_64, min_offset: u32) !void {
    var end: u64 = min_offset;
    for (self.sections.items(.header)) |other| {
        if (!other.isZerofill()) end = @max(end, other.offset + other.size);
    }
    for (self.segments.items) |seg| end = @max(end, seg.fileoff + seg.filesize);
    const new_offset = try self.cast(u32, mem.alignForward(u64, end, self.getSegmentAlignment()));
    try self.base.file.?.setLength(self.base.comp.io, new_offset + header.size);

    log.debug("moving '{s},{s}' from 0x{x} to 0x{x}", .{
        header.segName(),
        header.sectName(),
        header.offset,
        new_offset,
    });

    try self.copyRangeAllZeroOut(header.offset, new_offset, header.size);
    header.offset = new_offset;
}

/// We allocate segments in a separate step to also consider segments that have no sections.
/// The segments of the `ZigObject` have their place already, see `allocateSections`.
fn allocateSegments(self: *MachO) void {
    const first_index = if (self.pagezero_seg_index) |index| index + 1 else 0;

    var vmaddr: u64 = if (self.pagezero_seg_index) |index|
        self.segments.items[index].vmaddr + self.segments.items[index].vmsize
    else
        0;
    var fileoff: u64 = 0;

    const page_size = self.getSegmentAlignment();
    const slice = self.sections.slice();

    var next_sect_id: u8 = 0;
    for (self.segments.items[first_index..], first_index..) |*seg, seg_id| {
        if (!self.isZigSegment(@intCast(seg_id))) {
            seg.vmaddr = vmaddr;
            seg.fileoff = fileoff;
        }

        // The header and the load commands are part of __TEXT, even when it has no sections.
        if (seg_id == self.text_seg_index.?) {
            vmaddr += self.header_size.?;
            fileoff += self.header_size.?;
        }

        while (next_sect_id < slice.items(.header).len) : (next_sect_id += 1) {
            const header = slice.items(.header)[next_sect_id];
            const sid = slice.items(.segment_id)[next_sect_id];

            if (seg_id != sid) break;

            vmaddr = header.addr + header.size;
            if (!header.isZerofill()) {
                fileoff = header.offset + header.size;
            }
        }

        if (!self.isZigSegment(@intCast(seg_id))) {
            seg.vmsize = vmaddr - seg.vmaddr;
            seg.filesize = fileoff - seg.fileoff;
        }

        vmaddr = mem.alignForward(u64, vmaddr, page_size);
        fileoff = mem.alignForward(u64, fileoff, page_size);
    }
}

fn allocateSyntheticSymbols(self: *MachO) void {
    if (self.getInternalObject()) |obj| {
        obj.allocateSyntheticSymbols(self);

        const text_seg = self.getTextSegment();

        for (obj.boundary_symbols.items) |sym_index| {
            const ref = obj.getSymbolRef(sym_index, self);
            const sym = ref.getSymbol(self).?;
            const name = sym.getName(self);

            sym.value = text_seg.vmaddr;

            if (mem.startsWith(u8, name, "segment$start$")) {
                const segname = name["segment$start$".len..];
                if (self.getSegmentByName(segname)) |seg_id| {
                    const seg = self.segments.items[seg_id];
                    sym.value = seg.vmaddr;
                }
            } else if (mem.startsWith(u8, name, "segment$end$")) {
                const segname = name["segment$end$".len..];
                if (self.getSegmentByName(segname)) |seg_id| {
                    const seg = self.segments.items[seg_id];
                    sym.value = seg.vmaddr + seg.vmsize;
                }
            } else if (mem.startsWith(u8, name, "section$start$")) {
                const actual_name = name["section$start$".len..];
                const sep = mem.findScalar(u8, actual_name, '$') orelse continue; // already reported
                const segname = actual_name[0..sep];
                const sectname = actual_name[sep + 1 ..];
                if (self.getSectionByName(segname, sectname)) |sect_id| {
                    const sect = self.sections.items(.header)[sect_id];
                    sym.value = sect.addr;
                    sym.out_n_sect = sect_id;
                }
            } else if (mem.startsWith(u8, name, "section$end$")) {
                const actual_name = name["section$end$".len..];
                const sep = mem.findScalar(u8, actual_name, '$') orelse continue; // already reported
                const segname = actual_name[0..sep];
                const sectname = actual_name[sep + 1 ..];
                if (self.getSectionByName(segname, sectname)) |sect_id| {
                    const sect = self.sections.items(.header)[sect_id];
                    sym.value = sect.addr + sect.size;
                    sym.out_n_sect = sect_id;
                }
            } else unreachable;
        }

        if (self.objc_stubs.symbols.items.len > 0) {
            const addr = self.sections.items(.header)[self.objc_stubs_sect_index.?].addr;

            for (self.objc_stubs.symbols.items, 0..) |ref, idx| {
                const sym = ref.getSymbol(self).?;
                sym.value = addr + idx * ObjcStubsSection.entrySize(self.getTarget().cpu.arch);
                sym.out_n_sect = self.objc_stubs_sect_index.?;
            }
        }
    }
}

fn allocateLinkeditSegment(self: *MachO) !void {
    var fileoff: u64 = 0;
    var vmaddr: u64 = 0;

    for (self.segments.items) |seg| {
        if (fileoff < seg.fileoff + seg.filesize) fileoff = seg.fileoff + seg.filesize;
        if (vmaddr < seg.vmaddr + seg.vmsize) vmaddr = seg.vmaddr + seg.vmsize;
    }

    const page_size = self.getSegmentAlignment();
    const seg = self.getLinkeditSegment();
    seg.vmaddr = mem.alignForward(u64, vmaddr, page_size);
    seg.fileoff = mem.alignForward(u64, fileoff, page_size);

    var off = try self.cast(u32, seg.fileoff);
    if (self.uses_chained_fixups) {
        // DYLD_CHAINED_FIXUPS
        self.chained_fixups_cmd.dataoff = off;
        self.chained_fixups_cmd.datasize = try self.cast(u32, self.chained_fixups.buffer.items.len);
        off += self.chained_fixups_cmd.datasize;
        // DYLD_EXPORTS_TRIE
        self.exports_trie_cmd.dataoff = off;
        self.exports_trie_cmd.datasize = self.dyld_info_cmd.export_size;
        off += self.exports_trie_cmd.datasize;
        off = mem.alignForward(u32, off, @alignOf(u64));
    } else {
        // DYLD_INFO_ONLY
        const cmd = &self.dyld_info_cmd;
        cmd.rebase_off = off;
        off += cmd.rebase_size;
        cmd.bind_off = off;
        off += cmd.bind_size;
        cmd.weak_bind_off = off;
        off += cmd.weak_bind_size;
        cmd.lazy_bind_off = off;
        off += cmd.lazy_bind_size;
        cmd.export_off = off;
        off += cmd.export_size;
        off = mem.alignForward(u32, off, @alignOf(u64));
    }

    // FUNCTION_STARTS
    {
        const cmd = &self.function_starts_cmd;
        cmd.dataoff = off;
        off += cmd.datasize;
        off = mem.alignForward(u32, off, @alignOf(u64));
    }

    // DATA_IN_CODE
    {
        const cmd = &self.data_in_code_cmd;
        cmd.dataoff = off;
        off += cmd.datasize;
        off = mem.alignForward(u32, off, @alignOf(u64));
    }

    // SYMTAB (symtab)
    {
        const cmd = &self.symtab_cmd;
        cmd.symoff = off;
        off += cmd.nsyms * @sizeOf(macho.nlist_64);
        off = mem.alignForward(u32, off, @alignOf(u32));
    }

    // DYSYMTAB
    {
        const cmd = &self.dysymtab_cmd;
        cmd.indirectsymoff = off;
        off += cmd.nindirectsyms * @sizeOf(u32);
        off = mem.alignForward(u32, off, @alignOf(u64));
    }

    // SYMTAB (strtab)
    {
        const cmd = &self.symtab_cmd;
        cmd.stroff = off;
        off += cmd.strsize;
    }

    seg.filesize = off - seg.fileoff;
}

fn resizeSections(self: *MachO) !void {
    const slice = self.sections.slice();
    for (slice.items(.header), slice.items(.out), 0..) |header, *out, n_sect| {
        if (header.isZerofill()) continue;
        if (self.isZigSection(@intCast(n_sect))) continue; // TODO this is horrible
        const cpu_arch = self.getTarget().cpu.arch;
        const size = try self.cast(usize, header.size);
        try out.resize(self.base.comp.gpa, size);
        const padding_byte: u8 = if (header.isCode() and cpu_arch == .x86_64) 0xcc else 0;
        @memset(out.items, padding_byte);
    }
}

fn writeSectionsAndUpdateLinkeditSizes(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const gpa = self.base.comp.gpa;
    const diags = &self.base.comp.link_diags;

    const cmd = self.symtab_cmd;
    try self.symtab.resize(gpa, cmd.nsyms);
    try self.strtab.resize(gpa, cmd.strsize);
    self.strtab.items[0] = 0;

    {
        for (self.objects.items) |index| {
            writeAtomsWorker(self, self.getFile(index).?);
        }
        if (self.getZigObject()) |zo| {
            writeAtomsWorker(self, zo.asFile());
        }
        if (self.getInternalObject()) |obj| {
            writeAtomsWorker(self, obj.asFile());
        }
        for (self.thunks.items) |thunk| {
            writeThunkWorker(self, thunk);
        }

        const slice = self.sections.slice();
        for (&[_]?u8{
            self.eh_frame_sect_index,
            self.unwind_info_sect_index,
            self.got_sect_index,
            self.stubs_sect_index,
            self.la_symbol_ptr_sect_index,
            self.tlv_ptr_sect_index,
            self.objc_stubs_sect_index,
        }) |maybe_sect_id| {
            if (maybe_sect_id) |sect_id| {
                const out = slice.items(.out)[sect_id].items;
                writeSyntheticSectionWorker(self, sect_id, out);
            }
        }

        if (self.la_symbol_ptr_sect_index) |_| {
            updateLazyBindSizeWorker(self);
        }

        updateLinkeditSizeWorker(self, .rebase);
        updateLinkeditSizeWorker(self, .bind);
        updateLinkeditSizeWorker(self, .weak_bind);
        if (self.uses_chained_fixups) updateLinkeditSizeWorker(self, .chained_fixups);
        updateLinkeditSizeWorker(self, .export_trie);
        updateLinkeditSizeWorker(self, .data_in_code);

        if (self.getZigObject()) |zo| {
            File.writeSymtab(zo.asFile(), self, self);
        }
        for (self.objects.items) |index| {
            File.writeSymtab(self.getFile(index).?, self, self);
        }
        for (self.dylibs.items) |index| {
            File.writeSymtab(self.getFile(index).?, self, self);
        }
        if (self.getInternalObject()) |obj| {
            File.writeSymtab(obj.asFile(), self, self);
        }
        if (self.requiresThunks()) for (self.thunks.items) |th| {
            Thunk.writeSymtab(th, self, self);
        };
    }

    if (diags.hasErrors()) return error.AlreadyReported;
}

fn writeAtomsWorker(self: *MachO, file: File) void {
    const tracy = trace(@src());
    defer tracy.end();
    file.writeAtoms(self) catch |err| {
        self.reportParseError2(file.getIndex(), "failed to resolve relocations and write atoms: {s}", .{
            @errorName(err),
        }) catch {};
    };
}

fn writeThunkWorker(self: *MachO, thunk: Thunk) void {
    const tracy = trace(@src());
    defer tracy.end();

    const diags = &self.base.comp.link_diags;

    const doWork = struct {
        fn doWork(th: Thunk, buffer: []u8, macho_file: *MachO) !void {
            const size = th.size();
            if (macho_file.isZigSection(th.out_n_sect)) {
                // The contents of these are in the file only.
                const gpa = macho_file.base.comp.gpa;
                const code = try gpa.alloc(u8, size);
                defer gpa.free(code);
                var stream: Writer = .fixed(code);
                try th.write(macho_file, &stream);
                const header = macho_file.sections.items(.header)[th.out_n_sect];
                return macho_file.pwriteAll(code, header.offset + th.value);
            }
            const off = try macho_file.cast(usize, th.value);
            var stream: Writer = .fixed(buffer[off..][0..size]);
            try th.write(macho_file, &stream);
        }
    }.doWork;
    const out = self.sections.items(.out)[thunk.out_n_sect].items;
    doWork(thunk, out, self) catch |err| {
        diags.addError("failed to write contents of thunk: {s}", .{@errorName(err)});
    };
}

fn writeSyntheticSectionWorker(self: *MachO, sect_id: u8, out: []u8) void {
    const tracy = trace(@src());
    defer tracy.end();

    const diags = &self.base.comp.link_diags;

    const Tag = enum {
        eh_frame,
        unwind_info,
        got,
        stubs,
        la_symbol_ptr,
        tlv_ptr,
        objc_stubs,
    };

    const doWork = struct {
        fn doWork(macho_file: *MachO, tag: Tag, buffer: []u8) !void {
            var stream: Writer = .fixed(buffer);
            switch (tag) {
                .eh_frame => eh_frame.write(macho_file, buffer),
                .unwind_info => try macho_file.unwind_info.write(macho_file, buffer),
                .got => try macho_file.got.write(macho_file, &stream),
                .stubs => try macho_file.stubs.write(macho_file, &stream),
                .la_symbol_ptr => try macho_file.la_symbol_ptr.write(macho_file, &stream),
                .tlv_ptr => try macho_file.tlv_ptr.write(macho_file, &stream),
                .objc_stubs => try macho_file.objc_stubs.write(macho_file, &stream),
            }
        }
    }.doWork;

    const header = self.sections.items(.header)[sect_id];
    const tag: Tag = tag: {
        if (self.eh_frame_sect_index != null and
            self.eh_frame_sect_index.? == sect_id) break :tag .eh_frame;
        if (self.unwind_info_sect_index != null and
            self.unwind_info_sect_index.? == sect_id) break :tag .unwind_info;
        if (self.got_sect_index != null and
            self.got_sect_index.? == sect_id) break :tag .got;
        if (self.stubs_sect_index != null and
            self.stubs_sect_index.? == sect_id) break :tag .stubs;
        if (self.la_symbol_ptr_sect_index != null and
            self.la_symbol_ptr_sect_index.? == sect_id) break :tag .la_symbol_ptr;
        if (self.tlv_ptr_sect_index != null and
            self.tlv_ptr_sect_index.? == sect_id) break :tag .tlv_ptr;
        if (self.objc_stubs_sect_index != null and
            self.objc_stubs_sect_index.? == sect_id) break :tag .objc_stubs;
        unreachable;
    };
    doWork(self, tag, out) catch |err| {
        diags.addError("could not write section '{s},{s}': {s}", .{
            header.segName(), header.sectName(), @errorName(err),
        });
    };
}

fn updateLazyBindSizeWorker(self: *MachO) void {
    const tracy = trace(@src());
    defer tracy.end();

    const diags = &self.base.comp.link_diags;

    const doWork = struct {
        fn doWork(macho_file: *MachO) !void {
            try macho_file.lazy_bind_section.updateSize(macho_file);
            if (macho_file.uses_chained_fixups) return;
            const sect_id = macho_file.stubs_helper_sect_index.?;
            const out = &macho_file.sections.items(.out)[sect_id];
            var stream: Writer = .fixed(out.items);
            try macho_file.stubs_helper.write(macho_file, &stream);
        }
    }.doWork;
    doWork(self) catch |err|
        diags.addError("could not calculate size of lazy binding section: {s}", .{@errorName(err)});
}

pub fn updateLinkeditSizeWorker(self: *MachO, tag: enum {
    rebase,
    bind,
    weak_bind,
    chained_fixups,
    export_trie,
    data_in_code,
}) void {
    const diags = &self.base.comp.link_diags;
    const res = switch (tag) {
        .rebase => self.rebase_section.updateSize(self),
        .bind => self.bind_section.updateSize(self),
        .weak_bind => self.weak_bind_section.updateSize(self),
        .chained_fixups => self.chained_fixups.updateSize(self),
        .export_trie => self.export_trie.updateSize(self),
        .data_in_code => self.data_in_code.updateSize(self),
    };
    res catch |err|
        diags.addError("could not calculate size of {s} section: {s}", .{ @tagName(tag), @errorName(err) });
}

fn writeSectionsToFile(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const slice = self.sections.slice();
    for (slice.items(.header), slice.items(.out)) |header, out| {
        try self.pwriteAll(out.items, header.offset);
    }
}

fn writeLinkeditSectionsToFile(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();
    try self.writeDyldInfo();
    try self.writeDataInCode();
    try self.writeSymtabToFile();
    try self.writeIndsymtab();
}

fn writeDyldInfo(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const gpa = self.base.comp.gpa;
    if (self.uses_chained_fixups) {
        try self.pwriteAll(self.chained_fixups.buffer.items, self.chained_fixups_cmd.dataoff);
        const trie_buffer = try gpa.alloc(u8, self.exports_trie_cmd.datasize);
        defer gpa.free(trie_buffer);
        @memset(trie_buffer, 0);
        var trie_writer: Writer = .fixed(trie_buffer);
        try self.export_trie.write(&trie_writer);
        return self.pwriteAll(trie_buffer, self.exports_trie_cmd.dataoff);
    }
    const base_off = self.getLinkeditSegment().fileoff;
    const cmd = self.dyld_info_cmd;
    var needed_size: u32 = 0;
    needed_size += cmd.rebase_size;
    needed_size += cmd.bind_size;
    needed_size += cmd.weak_bind_size;
    needed_size += cmd.lazy_bind_size;
    needed_size += cmd.export_size;

    const buffer = try gpa.alloc(u8, needed_size);
    defer gpa.free(buffer);
    @memset(buffer, 0);

    var writer: Writer = .fixed(buffer);

    try self.rebase_section.write(&writer);
    writer.end = @intCast(cmd.bind_off - base_off);
    try self.bind_section.write(&writer);
    writer.end = @intCast(cmd.weak_bind_off - base_off);
    try self.weak_bind_section.write(&writer);
    writer.end = @intCast(cmd.lazy_bind_off - base_off);
    try self.lazy_bind_section.write(&writer);
    writer.end = @intCast(cmd.export_off - base_off);
    try self.export_trie.write(&writer);
    try self.pwriteAll(buffer, cmd.rebase_off);
}

pub fn writeDataInCode(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();
    const gpa = self.base.comp.gpa;
    const cmd = self.data_in_code_cmd;
    var buffer = try std.Io.Writer.Allocating.initCapacity(gpa, self.data_in_code.size());
    defer buffer.deinit();
    self.data_in_code.write(self, &buffer.writer) catch return error.OutOfMemory;
    try self.pwriteAll(buffer.written(), cmd.dataoff);
}

fn writeIndsymtab(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();
    const gpa = self.base.comp.gpa;
    const cmd = self.dysymtab_cmd;
    const needed_size = cmd.nindirectsyms * @sizeOf(u32);
    const buffer = try gpa.alloc(u8, needed_size);
    defer gpa.free(buffer);
    var writer: Writer = .fixed(buffer);
    try self.indsymtab.write(self, &writer);
    try self.pwriteAll(buffer, cmd.indirectsymoff);
}

pub fn writeSymtabToFile(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();
    const cmd = self.symtab_cmd;
    try self.pwriteAll(@ptrCast(self.symtab.items), cmd.symoff);
    try self.pwriteAll(self.strtab.items, cmd.stroff);
}

fn writeUnwindInfo(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const gpa = self.base.comp.gpa;

    if (self.eh_frame_sect_index) |index| {
        const header = self.sections.items(.header)[index];
        const size = try self.cast(usize, header.size);
        const buffer = try gpa.alloc(u8, size);
        defer gpa.free(buffer);
        eh_frame.write(self, buffer);
        try self.pwriteAll(buffer, header.offset);
    }

    if (self.unwind_info_sect_index) |index| {
        const header = self.sections.items(.header)[index];
        const size = try self.cast(usize, header.size);
        const buffer = try gpa.alloc(u8, size);
        defer gpa.free(buffer);
        try self.unwind_info.write(self, buffer);
        try self.pwriteAll(buffer, header.offset);
    }
}

fn calcSymtabSize(self: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const gpa = self.base.comp.gpa;

    var files: std.ArrayList(File.Index) = try .initCapacity(gpa, self.objects.items.len + self.dylibs.items.len + 2);
    defer files.deinit(gpa);
    if (self.zig_object) |index| files.appendAssumeCapacity(index);
    for (self.objects.items) |index| files.appendAssumeCapacity(index);
    for (self.dylibs.items) |index| files.appendAssumeCapacity(index);
    if (self.internal_object) |index| files.appendAssumeCapacity(index);

    var nlocals: u32 = 0;
    var nstabs: u32 = 0;
    var nexports: u32 = 0;
    var nimports: u32 = 0;
    var strsize: u32 = 1;

    if (self.requiresThunks()) for (self.thunks.items) |*th| {
        th.output_symtab_ctx.ilocal = nlocals;
        th.output_symtab_ctx.stroff = strsize;
        th.calcSymtabSize(self);
        nlocals += th.output_symtab_ctx.nlocals;
        strsize += th.output_symtab_ctx.strsize;
    };

    for (files.items) |index| {
        const file = self.getFile(index).?;
        const ctx = switch (file) {
            inline else => |x| &x.output_symtab_ctx,
        };
        ctx.ilocal = nlocals;
        ctx.istab = nstabs;
        ctx.iexport = nexports;
        ctx.iimport = nimports;
        ctx.stroff = strsize;
        nlocals += ctx.nlocals;
        nstabs += ctx.nstabs;
        nexports += ctx.nexports;
        nimports += ctx.nimports;
        strsize += ctx.strsize;
    }

    for (files.items) |index| {
        const file = self.getFile(index).?;
        const ctx = switch (file) {
            inline else => |x| &x.output_symtab_ctx,
        };
        ctx.istab += nlocals;
        ctx.iexport += nlocals + nstabs;
        ctx.iimport += nlocals + nstabs + nexports;
    }

    try self.indsymtab.updateSize(self);

    {
        const cmd = &self.symtab_cmd;
        cmd.nsyms = nlocals + nstabs + nexports + nimports;
        cmd.strsize = strsize;
    }

    {
        const cmd = &self.dysymtab_cmd;
        cmd.ilocalsym = 0;
        cmd.nlocalsym = nlocals + nstabs;
        cmd.iextdefsym = nlocals + nstabs;
        cmd.nextdefsym = nexports;
        cmd.iundefsym = nlocals + nstabs + nexports;
        cmd.nundefsym = nimports;
    }
}

fn writeLoadCommands(self: *MachO) !struct { usize, usize, u64 } {
    const comp = self.base.comp;
    const gpa = comp.gpa;
    const needed_size = try load_commands.calcLoadCommandsSize(self, false);
    const buffer = try gpa.alloc(u8, needed_size);
    defer gpa.free(buffer);

    var writer: Writer = .fixed(buffer);

    var ncmds: usize = 0;

    // Segment and section load commands
    {
        const slice = self.sections.slice();
        var sect_id: usize = 0;
        for (self.segments.items) |segment| {
            // Whole pages, as Apple's linker writes them. The next segment starts at a page anyway.
            var seg = segment;
            seg.vmsize = mem.alignForward(u64, seg.vmsize, self.getSegmentAlignment());
            try writer.writeStruct(seg, .little);
            for (slice.items(.header)[sect_id..][0..seg.nsects]) |header| {
                try writer.writeStruct(header, .little);
            }
            sect_id += seg.nsects;
        }
        ncmds += self.segments.items.len;
    }

    if (self.uses_chained_fixups) {
        try writer.writeStruct(self.chained_fixups_cmd, .little);
        try writer.writeStruct(self.exports_trie_cmd, .little);
        ncmds += 2;
    } else {
        try writer.writeStruct(self.dyld_info_cmd, .little);
        ncmds += 1;
    }
    try writer.writeStruct(self.function_starts_cmd, .little);
    ncmds += 1;
    try writer.writeStruct(self.data_in_code_cmd, .little);
    ncmds += 1;
    try writer.writeStruct(self.symtab_cmd, .little);
    ncmds += 1;
    try writer.writeStruct(self.dysymtab_cmd, .little);
    ncmds += 1;
    try load_commands.writeDylinkerLC(&writer);
    ncmds += 1;

    if (self.getInternalObject()) |obj| {
        if (obj.getEntryRef(self)) |ref| {
            const sym = ref.getSymbol(self).?;
            const seg = self.getTextSegment();
            const entryoff: u32 = if (sym.getFile(self) == null)
                0
            else
                @as(u32, @intCast(sym.getAddress(.{ .stubs = true }, self) - seg.vmaddr));
            try writer.writeStruct(@as(macho.entry_point_command, .{
                .entryoff = entryoff,
                .stacksize = self.base.stack_size,
            }), .little);
            ncmds += 1;
        }
    }

    if (self.base.isDynLib() and !self.options.bundle) {
        try load_commands.writeDylibIdLC(self, &writer);
        ncmds += 1;
    }

    if (self.needsEncryptionInfo()) {
        try load_commands.writeEncryptionInfoLC(self, &writer);
        ncmds += 1;
    }

    for (self.rpath_list) |rpath| {
        try load_commands.writeRpathLC(rpath, &writer);
        ncmds += 1;
    }
    if (comp.config.any_sanitize_thread) {
        const path = try comp.tsan_lib.?.full_object_path.toString(gpa);
        defer gpa.free(path);
        const rpath = std.fs.path.dirname(path) orelse ".";
        try load_commands.writeRpathLC(rpath, &writer);
        ncmds += 1;
    }

    try writer.writeStruct(@as(macho.source_version_command, .{ .version = 0 }), .little);
    ncmds += 1;

    if (self.platform.isBuildVersionCompatible()) {
        try load_commands.writeBuildVersionLC(self.platform, self.sdk_version, &writer);
        ncmds += 1;
    } else {
        try load_commands.writeVersionMinLC(self.platform, self.sdk_version, &writer);
        ncmds += 1;
    }

    const uuid_cmd_offset = @sizeOf(macho.mach_header_64) + writer.end;
    try writer.writeStruct(self.uuid_cmd, .little);
    ncmds += 1;

    for (self.dylibs.items) |index| {
        const dylib = self.getFile(index).?.dylib;
        if (dylib.executable) continue;
        assert(dylib.isAlive(self));
        const dylib_id = dylib.id.?;
        try load_commands.writeDylibLC(.{
            .cmd = if (dylib.weak)
                .LOAD_WEAK_DYLIB
            else if (dylib.reexport)
                .REEXPORT_DYLIB
            else
                .LOAD_DYLIB,
            .name = dylib_id.name,
            .timestamp = dylib_id.timestamp,
            .current_version = dylib_id.current_version,
            .compatibility_version = dylib_id.compatibility_version,
        }, &writer);
        ncmds += 1;
    }

    if (self.requiresCodeSig()) {
        try writer.writeStruct(self.codesig_cmd, .little);
        ncmds += 1;
    }

    assert(writer.end == needed_size);

    try self.pwriteAll(buffer, @sizeOf(macho.mach_header_64));

    return .{ ncmds, buffer.len, uuid_cmd_offset };
}

fn writeHeader(self: *MachO, ncmds: usize, sizeofcmds: usize) !void {
    var header: macho.mach_header_64 = .{};
    header.flags = macho.MH_DYLDLINK;

    // Only set MH_NOUNDEFS if we're not allowing undefined symbols via dynamic lookup.
    // When dynamic_lookup is enabled, undefined symbols are resolved at runtime by dyld.
    if (self.undefined_treatment != .dynamic_lookup and self.options.dynamic_lookup.count() == 0) {
        header.flags |= macho.MH_NOUNDEFS;
    }

    // TODO: if (self.options.namespace == .two_level) {
    header.flags |= macho.MH_TWOLEVEL;
    // }

    switch (self.getTarget().cpu.arch) {
        .aarch64 => {
            header.cputype = macho.CPU_TYPE_ARM64;
            header.cpusubtype = macho.CPU_SUBTYPE_ARM_ALL;
        },
        .x86_64 => {
            header.cputype = macho.CPU_TYPE_X86_64;
            header.cpusubtype = macho.CPU_SUBTYPE_X86_64_ALL;
        },
        else => {},
    }

    if (self.base.isDynLib()) {
        header.filetype = if (self.options.bundle) macho.MH_BUNDLE else macho.MH_DYLIB;
    } else {
        header.filetype = macho.MH_EXECUTE;
        header.flags |= macho.MH_PIE;
    }

    const has_reexports = for (self.dylibs.items) |index| {
        if (self.getFile(index).?.dylib.reexport) break true;
    } else false;
    if (!has_reexports) {
        header.flags |= macho.MH_NO_REEXPORTED_DYLIBS;
    }

    if (self.has_tlv.load(.seq_cst)) {
        header.flags |= macho.MH_HAS_TLV_DESCRIPTORS;
    }
    if (self.binds_to_weak.load(.seq_cst)) {
        header.flags |= macho.MH_BINDS_TO_WEAK;
    }
    if (self.weak_defines.load(.seq_cst)) {
        header.flags |= macho.MH_WEAK_DEFINES;
    }

    header.ncmds = @intCast(ncmds);
    header.sizeofcmds = @intCast(sizeofcmds);

    log.debug("writing Mach-O header {}", .{header});

    try self.pwriteAll(mem.asBytes(&header), 0);
}

fn writeUuid(self: *MachO, uuid_cmd_offset: u64, has_codesig: bool) !void {
    const file_size = if (!has_codesig) blk: {
        const seg = self.getLinkeditSegment();
        break :blk seg.fileoff + seg.filesize;
    } else self.codesig_cmd.dataoff;
    try calcUuid(self.base.comp, self.base.file.?, file_size, &self.uuid_cmd.uuid);
    const offset = uuid_cmd_offset + @sizeOf(macho.load_command);
    try self.pwriteAll(&self.uuid_cmd.uuid, offset);
}

pub fn writeCodeSignaturePadding(self: *MachO, code_sig: *CodeSignature) !void {
    const seg = self.getLinkeditSegment();
    // Code signature data has to be 16-bytes aligned for Apple tools to recognize the file
    // https://github.com/opensource-apple/cctools/blob/fdb4825f303fd5c0751be524babd32958181b3ed/libstuff/checkout.c#L271
    const offset = mem.alignForward(u64, seg.fileoff + seg.filesize, 16);
    const needed_size = code_sig.estimateSize(offset);
    seg.filesize = offset + needed_size - seg.fileoff;
    seg.vmsize = mem.alignForward(u64, seg.filesize, self.getSegmentAlignment());
    log.debug("writing code signature padding from 0x{x} to 0x{x}", .{ offset, offset + needed_size });
    // Pad out the space. We need to do this to calculate valid hashes for everything in the file
    // except for code signature data.
    try self.pwriteAll(&[_]u8{0}, offset + needed_size - 1);

    self.codesig_cmd.dataoff = @as(u32, @intCast(offset));
    self.codesig_cmd.datasize = @as(u32, @intCast(needed_size));
}

pub fn writeCodeSignature(self: *MachO, code_sig: *CodeSignature) !void {
    const seg = self.getTextSegment();
    const offset = self.codesig_cmd.dataoff;
    const gpa = self.base.comp.gpa;

    var buffer: std.Io.Writer.Allocating = .init(gpa);
    defer buffer.deinit();
    // The writeAdhocSignature function internally changes code_sig.size()
    // during the execution.
    try buffer.ensureUnusedCapacity(code_sig.size());

    code_sig.writeAdhocSignature(self, .{
        .file = self.base.file.?,
        .exec_seg_base = seg.fileoff,
        .exec_seg_limit = seg.filesize,
        .file_size = offset,
        .dylib = self.base.isDynLib(),
    }, &buffer.writer) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    assert(buffer.written().len == code_sig.size());

    log.debug("writing code signature from 0x{x} to 0x{x}", .{
        offset,
        offset + buffer.written().len,
    });

    try self.pwriteAll(buffer.written(), offset);
}

pub fn updateFunc(
    self: *MachO,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    mir: *const codegen.AnyMir,
) link.Error!void {
    return self.getZigObject().?.updateFunc(self, pt, func_index, mir);
}

pub fn updateNav(self: *MachO, pt: Zcu.PerThread, nav: InternPool.Nav.Index) link.Error!void {
    return self.getZigObject().?.updateNav(self, pt, nav);
}

pub fn updateLineNumber(self: *MachO, pt: Zcu.PerThread, inst: InternPool.TrackedInst.Index, line: u32) link.Error!void {
    return self.getZigObject().?.updateLineNumber(pt, inst, line);
}

pub fn updateExports(
    self: *MachO,
    pt: Zcu.PerThread,
    export_indices: []const Zcu.Export.Index,
) link.Error!void {
    return self.getZigObject().?.updateExports(self, pt, export_indices);
}

pub fn freeNav(self: *MachO, nav: InternPool.Nav.Index) void {
    return self.getZigObject().?.freeNav(self, nav);
}

pub fn navSymbol(self: *MachO, nav: InternPool.Nav.Index) link.Error!link.File.SymbolId {
    return self.getZigObject().?.navSymbol(self, nav);
}

pub fn relocSymAddr(self: *MachO, reloc_info: link.File.RelocInfo) link.Error!void {
    return self.getZigObject().?.relocSymAddr(self, reloc_info);
}

pub fn uavSymbol(
    self: *MachO,
    pt: Zcu.PerThread,
    uav: InternPool.Index,
    explicit_alignment: InternPool.Alignment,
) !link.File.SymbolId {
    return self.getZigObject().?.uavSymbol(self, pt, uav, explicit_alignment);
}

pub fn getGlobalSymbol(self: *MachO, name: []const u8, lib_name: ?[]const u8) !u32 {
    return self.getZigObject().?.getGlobalSymbol(self, name, lib_name);
}

pub fn padToIdeal(actual_size: anytype) @TypeOf(actual_size) {
    return actual_size +| (actual_size / ideal_factor);
}

fn detectAllocCollision(self: *MachO, start: u64, size: u64) !?u64 {
    // Conservatively commit one page size as reserved space for the headers as we
    // expect it to grow and everything else be moved in flush anyhow.
    const header_size = self.getPageSize();
    if (start < header_size)
        return header_size;

    var at_end = true;
    const end = start + padToIdeal(size);

    for (self.sections.items(.header)) |header| {
        if (header.isZerofill()) continue;
        const increased_size = padToIdeal(header.size);
        const test_end = header.offset +| increased_size;
        if (start < test_end) {
            if (end > header.offset) return test_end;
            if (test_end < std.math.maxInt(u64)) at_end = false;
        }
    }

    for (self.segments.items) |seg| {
        const increased_size = padToIdeal(seg.filesize);
        const test_end = seg.fileoff +| increased_size;
        if (start < test_end) {
            if (end > seg.fileoff) return test_end;
            if (test_end < std.math.maxInt(u64)) at_end = false;
        }
    }

    const comp = self.base.comp;
    const io = comp.io;
    if (at_end) try self.base.file.?.setLength(io, end);
    return null;
}

fn detectAllocCollisionVirtual(self: *MachO, start: u64, size: u64) ?u64 {
    // Conservatively commit one page size as reserved space for the headers as we
    // expect it to grow and everything else be moved in flush anyhow.
    const header_size = self.getPageSize();
    if (start < header_size)
        return header_size;

    const end = start + padToIdeal(size);

    for (self.sections.items(.header)) |header| {
        const increased_size = padToIdeal(header.size);
        const test_end = header.addr +| increased_size;
        if (end > header.addr and start < test_end) {
            return test_end;
        }
    }

    for (self.segments.items) |seg| {
        const increased_size = padToIdeal(seg.vmsize);
        const test_end = seg.vmaddr +| increased_size;
        if (end > seg.vmaddr and start < test_end) {
            return test_end;
        }
    }

    return null;
}

pub fn allocatedSize(self: *MachO, start: u64) u64 {
    if (start == 0) return 0;

    var min_pos: u64 = std.math.maxInt(u64);

    for (self.sections.items(.header)) |header| {
        if (header.offset <= start) continue;
        if (header.offset < min_pos) min_pos = header.offset;
    }

    for (self.segments.items) |seg| {
        if (seg.fileoff <= start) continue;
        if (seg.fileoff < min_pos) min_pos = seg.fileoff;
    }

    return min_pos - start;
}

pub fn allocatedSizeVirtual(self: *MachO, start: u64) u64 {
    if (start == 0) return 0;

    var min_pos: u64 = std.math.maxInt(u64);

    for (self.sections.items(.header)) |header| {
        if (header.addr <= start) continue;
        if (header.addr < min_pos) min_pos = header.addr;
    }

    for (self.segments.items) |seg| {
        if (seg.vmaddr <= start) continue;
        if (seg.vmaddr < min_pos) min_pos = seg.vmaddr;
    }

    return min_pos - start;
}

pub fn findFreeSpace(self: *MachO, object_size: u64, min_alignment: u32) !u64 {
    var start: u64 = 0;
    while (try self.detectAllocCollision(start, object_size)) |item_end| {
        start = mem.alignForward(u64, item_end, min_alignment);
    }
    return start;
}

pub fn findFreeSpaceVirtual(self: *MachO, object_size: u64, min_alignment: u32) u64 {
    var start: u64 = 0;
    while (self.detectAllocCollisionVirtual(start, object_size)) |item_end| {
        start = mem.alignForward(u64, item_end, min_alignment);
    }
    return start;
}

pub fn copyRangeAll(self: *MachO, old_offset: u64, new_offset: u64, size: u64) !void {
    return self.base.copyRangeAll(old_offset, new_offset, size);
}

/// Like copyRangeAll but also ensures the source region is zeroed out after copy.
/// This is so that we guarantee zeroed out regions for mapping of zerofill sections by the loader.
fn copyRangeAllZeroOut(self: *MachO, old_offset: u64, new_offset: u64, size: u64) !void {
    const comp = self.base.comp;
    const io = comp.io;
    const file = self.base.file.?;
    var write_buffer: [1 << 16]u8 = undefined;
    var file_reader = file.reader(io, &.{});
    file_reader.pos = old_offset;
    var file_writer = file.writer(io, &write_buffer);
    file_writer.pos = new_offset;
    const size_u = math.cast(usize, size) orelse return error.Overflow;
    const n = file_writer.interface.sendFileAll(&file_reader, .limited(size_u)) catch |err| switch (err) {
        error.ReadFailed => switch (file_reader.err.?) {
            error.ConnectionRefused => return error.Unexpected, // not a socket
            error.ConnectionResetByPeer => return error.Unexpected, // not a socket
            error.SocketUnconnected => return error.Unexpected, // not a socket
            else => |e| return e,
        },
        error.WriteFailed => return file_writer.err.?,
    };
    assert(n == size_u);
    file_writer.seekTo(old_offset) catch |err| switch (err) {
        error.WriteFailed => return file_writer.err.?,
        else => |e| return e,
    };
    file_writer.interface.splatByteAll(0, size_u) catch |err| switch (err) {
        error.WriteFailed => return file_writer.err.?,
    };
    file_writer.interface.flush() catch |err| switch (err) {
        error.WriteFailed => return file_writer.err.?,
    };
}

const InitMetadataOptions = struct {
    emit: Path,
    zo: *ZigObject,
    symbol_count_hint: u64,
    program_code_size_hint: u64,
};

pub fn closeDebugInfo(self: *MachO) bool {
    const comp = self.base.comp;
    const io = comp.io;
    const d_sym = &(self.d_sym orelse return false);
    d_sym.file.?.close(io);
    d_sym.file = null;
    return true;
}

pub fn reopenDebugInfo(self: *MachO) !void {
    assert(self.d_sym.?.file == null);

    assert(self.base.comp.config.debug_format == .dwarf);

    const comp = self.base.comp;
    const io = comp.io;
    const gpa = comp.gpa;
    const sep = fs.path.sep_str;
    const d_sym_path = try gpa.print(
        "{s}.dSYM" ++ sep ++ "Contents" ++ sep ++ "Resources" ++ sep ++ "DWARF",
        .{self.base.emit.sub_path},
    );
    defer gpa.free(d_sym_path);

    var d_sym_bundle = try self.base.emit.root_dir.handle.createDirPathOpen(io, d_sym_path, .{});
    defer d_sym_bundle.close(io);

    self.d_sym.?.file = try d_sym_bundle.createFile(io, fs.path.basename(self.base.emit.sub_path), .{
        .truncate = false,
        .read = true,
    });
}

// TODO: move to ZigObject
fn initMetadata(self: *MachO, options: InitMetadataOptions) !void {
    const comp = self.base.comp;
    const gpa = comp.gpa;
    const io = comp.io;

    if (!self.base.isRelocatable()) {
        // `allocateSections` assigns the addresses of these segments once their sizes are final.
        {
            const filesize = options.program_code_size_hint;
            const off = try self.findFreeSpace(filesize, self.getSegmentAlignment());
            self.zig_text_seg_index = try self.addSegment("__TEXT_ZIG", .{
                .fileoff = off,
                .filesize = filesize,
                .vmsize = filesize,
                .prot = .{ .READ = true, .EXEC = true },
            });
        }

        {
            const filesize: u64 = 1024;
            const off = try self.findFreeSpace(filesize, self.getSegmentAlignment());
            self.zig_const_seg_index = try self.addSegment("__CONST_ZIG", .{
                .fileoff = off,
                .filesize = filesize,
                .vmsize = filesize,
                .prot = .{ .READ = true, .WRITE = true },
            });
        }

        {
            const filesize: u64 = 1024;
            const off = try self.findFreeSpace(filesize, self.getSegmentAlignment());
            self.zig_data_seg_index = try self.addSegment("__DATA_ZIG", .{
                .fileoff = off,
                .filesize = filesize,
                .vmsize = filesize,
                .prot = .{ .READ = true, .WRITE = true },
            });
        }

        {
            const memsize: u64 = 1024;
            self.zig_bss_seg_index = try self.addSegment("__BSS_ZIG", .{
                .vmsize = memsize,
                .prot = .{ .READ = true, .WRITE = true },
            });
        }

        if (options.zo.dwarf) |*dwarf| {
            // Create dSYM bundle.
            log.debug("creating {s}.dSYM bundle", .{options.emit.sub_path});
            self.d_sym = .{
                .io = io,
                .allocator = gpa,
                .file = null,
            };
            try self.reopenDebugInfo();
            try self.d_sym.?.initMetadata(self);
            try dwarf.initMetadata();
        }
    }

    const appendSect = struct {
        fn appendSect(macho_file: *MachO, sect_id: u8, seg_id: u8) void {
            const sect = &macho_file.sections.items(.header)[sect_id];
            const seg = macho_file.segments.items[seg_id];
            sect.addr = seg.vmaddr;
            sect.offset = @intCast(seg.fileoff);
            sect.size = seg.vmsize;
            macho_file.sections.items(.segment_id)[sect_id] = seg_id;
        }
    }.appendSect;

    const allocSect = struct {
        fn allocSect(macho_file: *MachO, sect_id: u8, size: u64) !void {
            const sect = &macho_file.sections.items(.header)[sect_id];
            const alignment = try macho_file.alignPow(sect.@"align");
            if (!sect.isZerofill()) {
                sect.offset = try macho_file.cast(u32, try macho_file.findFreeSpace(size, alignment));
            }
            sect.addr = macho_file.findFreeSpaceVirtual(size, alignment);
            sect.size = size;
        }
    }.allocSect;

    {
        self.zig_text_sect_index = try self.addSection("__TEXT_ZIG", "__text_zig", .{
            .alignment = switch (self.getTarget().cpu.arch) {
                .aarch64 => 2,
                .x86_64 => 0,
                else => unreachable,
            },
            .flags = macho.S_REGULAR | macho.S_ATTR_PURE_INSTRUCTIONS | macho.S_ATTR_SOME_INSTRUCTIONS,
        });
        if (self.base.isRelocatable()) {
            try allocSect(self, self.zig_text_sect_index.?, options.program_code_size_hint);
        } else {
            appendSect(self, self.zig_text_sect_index.?, self.zig_text_seg_index.?);
        }
    }

    {
        self.zig_const_sect_index = try self.addSection("__CONST_ZIG", "__const_zig", .{});
        if (self.base.isRelocatable()) {
            try allocSect(self, self.zig_const_sect_index.?, 1024);
        } else {
            appendSect(self, self.zig_const_sect_index.?, self.zig_const_seg_index.?);
        }
    }

    {
        self.zig_data_sect_index = try self.addSection("__DATA_ZIG", "__data_zig", .{});
        if (self.base.isRelocatable()) {
            try allocSect(self, self.zig_data_sect_index.?, 1024);
        } else {
            appendSect(self, self.zig_data_sect_index.?, self.zig_data_seg_index.?);
        }
    }

    {
        self.zig_bss_sect_index = try self.addSection("__BSS_ZIG", "__bss_zig", .{
            .flags = macho.S_ZEROFILL,
        });
        if (self.base.isRelocatable()) {
            try allocSect(self, self.zig_bss_sect_index.?, 1024);
        } else {
            appendSect(self, self.zig_bss_sect_index.?, self.zig_bss_seg_index.?);
        }
    }

    if (self.base.isRelocatable()) if (options.zo.dwarf) |*dwarf| {
        self.debug_str_sect_index = try self.addSection("__DWARF", "__debug_str", .{
            .flags = macho.S_ATTR_DEBUG,
        });
        self.debug_info_sect_index = try self.addSection("__DWARF", "__debug_info", .{
            .flags = macho.S_ATTR_DEBUG,
        });
        self.debug_abbrev_sect_index = try self.addSection("__DWARF", "__debug_abbrev", .{
            .flags = macho.S_ATTR_DEBUG,
        });
        self.debug_aranges_sect_index = try self.addSection("__DWARF", "__debug_aranges", .{
            .alignment = 4,
            .flags = macho.S_ATTR_DEBUG,
        });
        self.debug_line_sect_index = try self.addSection("__DWARF", "__debug_line", .{
            .flags = macho.S_ATTR_DEBUG,
        });
        self.debug_line_str_sect_index = try self.addSection("__DWARF", "__debug_line_str", .{
            .flags = macho.S_ATTR_DEBUG,
        });
        self.debug_loclists_sect_index = try self.addSection("__DWARF", "__debug_loclists", .{
            .flags = macho.S_ATTR_DEBUG,
        });
        self.debug_rnglists_sect_index = try self.addSection("__DWARF", "__debug_rnglists", .{
            .flags = macho.S_ATTR_DEBUG,
        });
        try dwarf.initMetadata();
    };
}

pub fn growSection(self: *MachO, sect_index: u8, needed_size: u64) !void {
    if (self.base.isRelocatable()) {
        try self.growSectionRelocatable(sect_index, needed_size);
    } else {
        try self.growSectionNonRelocatable(sect_index, needed_size);
    }
}

fn growSectionNonRelocatable(self: *MachO, sect_index: u8, needed_size: u64) !void {
    const sect = &self.sections.items(.header)[sect_index];

    const seg_id = self.sections.items(.segment_id)[sect_index];
    const seg = &self.segments.items[seg_id];

    const comp = self.base.comp;
    const io = comp.io;

    if (!sect.isZerofill()) {
        const allocated_size = self.allocatedSize(sect.offset);
        if (needed_size > allocated_size) {
            const existing_size = sect.size;
            sect.size = 0;

            // Must move the entire section.
            const alignment = self.getSegmentAlignment();
            const new_offset = try self.findFreeSpace(needed_size, alignment);

            log.debug("moving '{s},{s}' from 0x{x} to 0x{x}", .{
                sect.segName(),
                sect.sectName(),
                sect.offset,
                new_offset,
            });

            // `takeZigSections` leaves nothing of the old place otherwise.
            if (comp.config.incremental)
                try self.copyRangeAllZeroOut(sect.offset, new_offset, existing_size)
            else
                try self.copyRangeAll(sect.offset, new_offset, existing_size);

            sect.offset = @intCast(new_offset);
        } else if (sect.offset + allocated_size == std.math.maxInt(u64)) {
            try self.base.file.?.setLength(io, sect.offset + needed_size);
        }
        seg.filesize = needed_size;
    }
    sect.size = needed_size;
    seg.fileoff = sect.offset;

    // `allocateSections` gives the segment its address once all sizes are final.
    seg.vmsize = needed_size;
}

fn growSectionRelocatable(self: *MachO, sect_index: u8, needed_size: u64) !void {
    const comp = self.base.comp;
    const io = comp.io;
    const sect = &self.sections.items(.header)[sect_index];

    if (!sect.isZerofill()) {
        const allocated_size = self.allocatedSize(sect.offset);
        if (needed_size > allocated_size) {
            const existing_size = sect.size;
            sect.size = 0;

            // Must move the entire section.
            const alignment = try math.powi(u32, 2, sect.@"align");
            const new_offset = try self.findFreeSpace(needed_size, alignment);
            const new_addr = self.findFreeSpaceVirtual(needed_size, alignment);

            log.debug("new '{s},{s}' file offset 0x{x} to 0x{x} (0x{x} - 0x{x})", .{
                sect.segName(),
                sect.sectName(),
                new_offset,
                new_offset + existing_size,
                new_addr,
                new_addr + existing_size,
            });

            try self.copyRangeAll(sect.offset, new_offset, existing_size);

            sect.offset = @intCast(new_offset);
            sect.addr = new_addr;
        } else if (sect.offset + allocated_size == std.math.maxInt(u64)) {
            try self.base.file.?.setLength(io, sect.offset + needed_size);
        }
    }
    sect.size = needed_size;
}

pub fn markDirty(self: *MachO, sect_index: u8) void {
    if (self.getZigObject()) |zo| {
        if (self.debug_info_sect_index.? == sect_index) {
            zo.debug_info_header_dirty = true;
        } else if (self.debug_line_sect_index.? == sect_index) {
            zo.debug_line_header_dirty = true;
        } else if (self.debug_abbrev_sect_index.? == sect_index) {
            zo.debug_abbrev_dirty = true;
        } else if (self.debug_str_sect_index.? == sect_index) {
            zo.debug_strtab_dirty = true;
        } else if (self.debug_aranges_sect_index.? == sect_index) {
            zo.debug_aranges_dirty = true;
        }
    }
}

pub fn getTarget(self: *const MachO) *const std.Target {
    return &self.base.comp.root_mod.resolved_target.result;
}

/// XNU starting with Big Sur running on arm64 is caching inodes of running binaries.
/// Any change to the binary will effectively invalidate the kernel's cache
/// resulting in a SIGKILL on each subsequent run. Since when doing incremental
/// linking we're modifying a binary in-place, this will end up with the kernel
/// killing it on every subsequent run. To circumvent it, we will copy the file
/// into a new inode, remove the original file, and rename the copy to match
/// the original file. This is super messy, but there doesn't seem any other
/// way to please the XNU.
pub fn invalidateKernelCache(io: Io, dir: Io.Dir, sub_path: []const u8) !void {
    const tracy = trace(@src());
    defer tracy.end();
    if (builtin.target.os.tag.isDarwin() and builtin.target.cpu.arch == .aarch64) {
        try dir.copyFile(sub_path, dir, sub_path, io, .{});
    }
}

inline fn conformUuid(out: *[Md5.digest_length]u8) void {
    // LC_UUID uuids should conform to RFC 4122 UUID version 4 & UUID version 5 formats
    out[6] = (out[6] & 0x0F) | (3 << 4);
    out[8] = (out[8] & 0x3F) | 0x80;
}

pub inline fn getPageSize(self: MachO) u16 {
    return switch (self.getTarget().cpu.arch) {
        .aarch64 => 0x4000,
        .x86_64 => 0x1000,
        else => unreachable,
    };
}

/// Where segments start, in the file and in memory. The pages of x86-64 are smaller, but Rosetta runs
/// its programs on a system with pages of 16 KiB, where a segment without contents in the file may not
/// share one with a segment that has some: a library crashed at its first access to such a variable.
pub inline fn getSegmentAlignment(self: MachO) u16 {
    return @max(self.getPageSize(), 0x4000);
}

pub fn requiresCodeSig(self: MachO) bool {
    if (self.entitlements) |_| return true;
    if (self.options.adhoc_codesign) |sign| return sign;
    const target = self.getTarget();
    return switch (target.cpu.arch) {
        .aarch64 => switch (target.os.tag) {
            .driverkit, .maccatalyst, .macos => true,
            .ios, .tvos, .visionos, .watchos => target.abi == .simulator,
            else => false,
        },
        .x86_64 => false,
        else => unreachable,
    };
}

inline fn requiresThunks(self: MachO) bool {
    return self.getTarget().cpu.arch == .aarch64;
}

pub fn isZigSegment(self: MachO, seg_id: u8) bool {
    inline for (&[_]?u8{
        self.zig_text_seg_index,
        self.zig_const_seg_index,
        self.zig_data_seg_index,
        self.zig_bss_seg_index,
    }) |maybe_index| {
        if (maybe_index) |index| {
            if (index == seg_id) return true;
        }
    }
    return false;
}

pub fn isZigSection(self: MachO, sect_id: u8) bool {
    inline for (&[_]?u8{
        self.zig_text_sect_index,
        self.zig_const_sect_index,
        self.zig_data_sect_index,
        self.zig_bss_sect_index,
    }) |maybe_index| {
        if (maybe_index) |index| {
            if (index == sect_id) return true;
        }
    }
    return false;
}

pub fn isDebugSection(self: MachO, sect_id: u8) bool {
    inline for (&[_]?u8{
        self.debug_info_sect_index,
        self.debug_abbrev_sect_index,
        self.debug_str_sect_index,
        self.debug_aranges_sect_index,
        self.debug_line_sect_index,
        self.debug_line_str_sect_index,
        self.debug_loclists_sect_index,
        self.debug_rnglists_sect_index,
    }) |maybe_index| {
        if (maybe_index) |index| {
            if (index == sect_id) return true;
        }
    }
    return false;
}

pub fn addSegment(self: *MachO, name: []const u8, opts: struct {
    vmaddr: u64 = 0,
    vmsize: u64 = 0,
    fileoff: u64 = 0,
    filesize: u64 = 0,
    prot: macho.vm_prot_t = .{},
}) error{OutOfMemory}!u8 {
    const gpa = self.base.comp.gpa;
    const index = @as(u8, @intCast(self.segments.items.len));
    try self.segments.append(gpa, .{
        .segname = makeStaticString(name),
        .vmaddr = opts.vmaddr,
        .vmsize = opts.vmsize,
        .fileoff = opts.fileoff,
        .filesize = opts.filesize,
        .maxprot = opts.prot,
        .initprot = opts.prot,
        .nsects = 0,
        .cmdsize = @sizeOf(macho.segment_command_64),
    });
    return index;
}

const AddSectionOpts = struct {
    alignment: u32 = 0,
    flags: u32 = macho.S_REGULAR,
    reserved1: u32 = 0,
    reserved2: u32 = 0,
};

pub fn addSection(
    self: *MachO,
    segname: []const u8,
    sectname: []const u8,
    opts: AddSectionOpts,
) !u8 {
    const gpa = self.base.comp.gpa;
    const index = @as(u8, @intCast(try self.sections.addOne(gpa)));
    self.sections.set(index, .{
        .segment_id = 0, // Segments will be created automatically later down the pipeline.
        .header = .{
            .sectname = makeStaticString(sectname),
            .segname = makeStaticString(segname),
            .@"align" = opts.alignment,
            .flags = opts.flags,
            .reserved1 = opts.reserved1,
            .reserved2 = opts.reserved2,
        },
    });
    return index;
}

pub fn makeStaticString(bytes: []const u8) [16]u8 {
    var buf: [16]u8 = @splat(0);
    @memcpy(buf[0..bytes.len], bytes);
    return buf;
}

pub fn getSegmentByName(self: MachO, segname: []const u8) ?u8 {
    for (self.segments.items, 0..) |seg, i| {
        if (mem.eql(u8, segname, seg.segName())) return @as(u8, @intCast(i));
    } else return null;
}

pub fn getSectionByName(self: MachO, segname: []const u8, sectname: []const u8) ?u8 {
    for (self.sections.items(.header), 0..) |header, i| {
        if (mem.eql(u8, header.segName(), segname) and mem.eql(u8, header.sectName(), sectname))
            return @as(u8, @intCast(i));
    } else return null;
}

pub fn getTlsAddress(self: MachO) u64 {
    for (self.sections.items(.header)) |header| switch (header.type()) {
        macho.S_THREAD_LOCAL_REGULAR,
        macho.S_THREAD_LOCAL_ZEROFILL,
        => return header.addr,
        else => {},
    };
    return 0;
}

pub inline fn getTextSegment(self: *MachO) *macho.segment_command_64 {
    return &self.segments.items[self.text_seg_index.?];
}

pub inline fn getLinkeditSegment(self: *MachO) *macho.segment_command_64 {
    return &self.segments.items[self.linkedit_seg_index.?];
}

pub fn getFile(self: *MachO, index: File.Index) ?File {
    const tag = self.files.items(.tags)[index];
    return switch (tag) {
        .null => null,
        .zig_object => .{ .zig_object = &self.files.items(.data)[index].zig_object },
        .internal => .{ .internal = &self.files.items(.data)[index].internal },
        .object => .{ .object = &self.files.items(.data)[index].object },
        .dylib => .{ .dylib = &self.files.items(.data)[index].dylib },
    };
}

pub fn getZigObject(self: *MachO) ?*ZigObject {
    const index = self.zig_object orelse return null;
    return self.getFile(index).?.zig_object;
}

pub fn getInternalObject(self: *MachO) ?*InternalObject {
    const index = self.internal_object orelse return null;
    return self.getFile(index).?.internal;
}

pub fn addFileHandle(self: *MachO, file: Io.File) !File.HandleIndex {
    const gpa = self.base.comp.gpa;
    const index: File.HandleIndex = @intCast(self.file_handles.items.len);
    const fh = try self.file_handles.addOne(gpa);
    fh.* = file;
    return index;
}

pub fn getFileHandle(self: MachO, index: File.HandleIndex) File.Handle {
    assert(index < self.file_handles.items.len);
    return self.file_handles.items[index];
}

pub fn addThunk(self: *MachO) !Thunk.Index {
    const index = @as(Thunk.Index, @intCast(self.thunks.items.len));
    const thunk = try self.thunks.addOne(self.base.comp.gpa);
    thunk.* = .{};
    return index;
}

pub fn getThunk(self: *MachO, index: Thunk.Index) *Thunk {
    assert(index < self.thunks.items.len);
    return &self.thunks.items[index];
}

pub fn eatPrefix(path: []const u8, prefix: []const u8) ?[]const u8 {
    if (mem.startsWith(u8, path, prefix)) return path[prefix.len..];
    return null;
}

pub fn reportParseError2(
    self: *MachO,
    file_index: File.Index,
    comptime format: []const u8,
    args: anytype,
) error{OutOfMemory}!void {
    const diags = &self.base.comp.link_diags;
    var err = try diags.addErrorWithNotes(1);
    try err.addMsg(format, args);
    err.addNote("while parsing {f}", .{self.getFile(file_index).?.fmtPath()});
}

fn reportMissingDependencyError(
    self: *MachO,
    parent: File.Index,
    path: []const u8,
    checked_paths: []const []const u8,
    comptime format: []const u8,
    args: anytype,
) error{OutOfMemory}!void {
    const diags = &self.base.comp.link_diags;
    var err = try diags.addErrorWithNotes(2 + checked_paths.len);
    try err.addMsg(format, args);
    err.addNote("while resolving {s}", .{path});
    err.addNote("a dependency of {f}", .{self.getFile(parent).?.fmtPath()});
    for (checked_paths) |p| {
        err.addNote("tried {s}", .{p});
    }
}

fn reportDependencyError(
    self: *MachO,
    parent: File.Index,
    path: []const u8,
    comptime format: []const u8,
    args: anytype,
) error{OutOfMemory}!void {
    const diags = &self.base.comp.link_diags;
    var err = try diags.addErrorWithNotes(2);
    try err.addMsg(format, args);
    err.addNote("while parsing {s}", .{path});
    err.addNote("a dependency of {f}", .{self.getFile(parent).?.fmtPath()});
}

fn reportDuplicates(self: *MachO) error{ HasDuplicates, OutOfMemory }!void {
    const tracy = trace(@src());
    defer tracy.end();

    if (self.dupes.keys().len == 0) return; // Nothing to do

    const gpa = self.base.comp.gpa;
    const diags = &self.base.comp.link_diags;
    const max_notes = 3;

    // We will sort by name, and then by file to ensure deterministic output.
    var keys: std.ArrayList(SymbolResolver.Index) = try .initCapacity(gpa, self.dupes.keys().len);
    defer keys.deinit(gpa);
    keys.appendSliceAssumeCapacity(self.dupes.keys());
    self.sortGlobalSymbolsByName(keys.items);

    for (self.dupes.values()) |*refs| {
        mem.sort(File.Index, refs.items, {}, std.sort.asc(File.Index));
    }

    for (keys.items) |key| {
        const sym = self.resolver.keys.items[key - 1];
        const notes = self.dupes.get(key).?;
        const nnotes = @min(notes.items.len, max_notes) + @intFromBool(notes.items.len > max_notes);

        var err = try diags.addErrorWithNotes(nnotes + 1);
        try err.addMsg("duplicate symbol definition: {s}", .{sym.getName(self)});
        err.addNote("defined by {f}", .{sym.getFile(self).?.fmtPath()});

        var inote: usize = 0;
        while (inote < @min(notes.items.len, max_notes)) : (inote += 1) {
            const file = self.getFile(notes.items[inote]).?;
            err.addNote("defined by {f}", .{file.fmtPath()});
        }

        if (notes.items.len > max_notes) {
            const remaining = notes.items.len - max_notes;
            err.addNote("defined {d} more times", .{remaining});
        }
    }
    return error.HasDuplicates;
}

pub fn getDebugSymbols(self: *MachO) ?*DebugSymbols {
    if (self.d_sym) |*ds| return ds;
    return null;
}

pub fn ptraceAttach(self: *MachO, pid: std.posix.pid_t) !void {
    if (!is_hot_update_compatible) return;

    const mach_task = try machTaskForPid(pid);
    log.debug("Mach task for pid {d}: {any}", .{ pid, mach_task });
    self.hot_state.mach_task = mach_task;

    // TODO start exception handler in another thread

    // TODO enable ones we register for exceptions
    // try std.os.ptrace(std.os.darwin.PT.ATTACHEXC, pid, 0, 0);
}

pub fn ptraceDetach(self: *MachO, pid: std.posix.pid_t) !void {
    if (!is_hot_update_compatible) return;

    _ = pid;

    // TODO stop exception handler

    // TODO see comment in ptraceAttach
    // try std.os.ptrace(std.os.darwin.PT.DETACH, pid, 0, 0);

    self.hot_state.mach_task = null;
}

pub fn dumpState(self: *MachO) std.fmt.Alt(*MachO, fmtDumpState) {
    return .{ .data = self };
}

fn fmtDumpState(self: *MachO, w: *Writer) Writer.Error!void {
    if (self.getZigObject()) |zo| {
        try w.print("zig_object({d}) : {s}\n", .{ zo.index, zo.basename });
        try w.print("{f}{f}\n", .{
            zo.fmtAtoms(self),
            zo.fmtSymtab(self),
        });
    }
    for (self.objects.items) |index| {
        const object = self.getFile(index).?.object;
        try w.print("object({d}) : {f} : has_debug({})", .{
            index,
            object.fmtPath(),
            object.hasDebugInfo(),
        });
        if (!object.alive) try w.writeAll(" : ([*])");
        try w.writeByte('\n');
        try w.print("{f}{f}{f}{f}{f}\n", .{
            object.fmtAtoms(self),
            object.fmtCies(self),
            object.fmtFdes(self),
            object.fmtUnwindRecords(self),
            object.fmtSymtab(self),
        });
    }
    for (self.dylibs.items) |index| {
        const dylib = self.getFile(index).?.dylib;
        try w.print("dylib({d}) : {f} : needed({}) : weak({})", .{
            index,
            @as(Path, dylib.path),
            dylib.needed,
            dylib.weak,
        });
        if (!dylib.isAlive(self)) try w.writeAll(" : ([*])");
        try w.writeByte('\n');
        try w.print("{f}\n", .{dylib.fmtSymtab(self)});
    }
    if (self.getInternalObject()) |internal| {
        try w.print("internal({d}) : internal\n", .{internal.index});
        try w.print("{f}{f}\n", .{ internal.fmtAtoms(self), internal.fmtSymtab(self) });
    }
    try w.writeAll("thunks\n");
    for (self.thunks.items, 0..) |thunk, index| {
        try w.print("thunk({d}) : {f}\n", .{ index, thunk.fmt(self) });
    }
    try w.print("stubs\n{f}\n", .{self.stubs.fmt(self)});
    try w.print("objc_stubs\n{f}\n", .{self.objc_stubs.fmt(self)});
    try w.print("got\n{f}\n", .{self.got.fmt(self)});
    try w.print("tlv_ptr\n{f}\n", .{self.tlv_ptr.fmt(self)});
    try w.writeByte('\n');
    try w.print("sections\n{f}\n", .{self.fmtSections()});
    try w.print("segments\n{f}\n", .{self.fmtSegments()});
}

fn fmtSections(self: *MachO) std.fmt.Alt(*MachO, formatSections) {
    return .{ .data = self };
}

fn formatSections(self: *MachO, w: *Writer) Writer.Error!void {
    const slice = self.sections.slice();
    for (slice.items(.header), slice.items(.segment_id), 0..) |header, seg_id, i| {
        try w.print(
            "sect({d}) : seg({d}) : {s},{s} : @{x} ({x}) : align({x}) : size({x}) : relocs({x};{d})\n",
            .{
                i,               seg_id,      header.segName(), header.sectName(), header.addr, header.offset,
                header.@"align", header.size, header.reloff,    header.nreloc,
            },
        );
    }
}

fn fmtSegments(self: *MachO) std.fmt.Alt(*MachO, formatSegments) {
    return .{ .data = self };
}

fn formatSegments(self: *MachO, w: *Writer) Writer.Error!void {
    for (self.segments.items, 0..) |seg, i| {
        try w.print("seg({d}) : {s} : @{x}-{x} ({x}-{x})\n", .{
            i,           seg.segName(),              seg.vmaddr, seg.vmaddr + seg.vmsize,
            seg.fileoff, seg.fileoff + seg.filesize,
        });
    }
}

pub fn fmtSectType(tt: u8) std.fmt.Alt(u8, formatSectType) {
    return .{ .data = tt };
}

fn formatSectType(tt: u8, w: *Writer) Writer.Error!void {
    const name = switch (tt) {
        macho.S_REGULAR => "REGULAR",
        macho.S_ZEROFILL => "ZEROFILL",
        macho.S_CSTRING_LITERALS => "CSTRING_LITERALS",
        macho.S_4BYTE_LITERALS => "4BYTE_LITERALS",
        macho.S_8BYTE_LITERALS => "8BYTE_LITERALS",
        macho.S_16BYTE_LITERALS => "16BYTE_LITERALS",
        macho.S_LITERAL_POINTERS => "LITERAL_POINTERS",
        macho.S_NON_LAZY_SYMBOL_POINTERS => "NON_LAZY_SYMBOL_POINTERS",
        macho.S_LAZY_SYMBOL_POINTERS => "LAZY_SYMBOL_POINTERS",
        macho.S_SYMBOL_STUBS => "SYMBOL_STUBS",
        macho.S_MOD_INIT_FUNC_POINTERS => "MOD_INIT_FUNC_POINTERS",
        macho.S_MOD_TERM_FUNC_POINTERS => "MOD_TERM_FUNC_POINTERS",
        macho.S_COALESCED => "COALESCED",
        macho.S_GB_ZEROFILL => "GB_ZEROFILL",
        macho.S_INTERPOSING => "INTERPOSING",
        macho.S_DTRACE_DOF => "DTRACE_DOF",
        macho.S_THREAD_LOCAL_REGULAR => "THREAD_LOCAL_REGULAR",
        macho.S_THREAD_LOCAL_ZEROFILL => "THREAD_LOCAL_ZEROFILL",
        macho.S_THREAD_LOCAL_VARIABLES => "THREAD_LOCAL_VARIABLES",
        macho.S_THREAD_LOCAL_VARIABLE_POINTERS => "THREAD_LOCAL_VARIABLE_POINTERS",
        macho.S_THREAD_LOCAL_INIT_FUNCTION_POINTERS => "THREAD_LOCAL_INIT_FUNCTION_POINTERS",
        macho.S_INIT_FUNC_OFFSETS => "INIT_FUNC_OFFSETS",
        else => |x| return w.print("UNKNOWN({x})", .{x}),
    };
    try w.print("{s}", .{name});
}

const is_hot_update_compatible = switch (builtin.target.os.tag) {
    .maccatalyst, .macos => true,
    else => false,
};

const default_entry_symbol_name = "_main";

const Section = struct {
    header: macho.section_64,
    segment_id: u8,
    atoms: std.ArrayList(Ref) = .empty,
    free_list: std.ArrayList(Atom.Index) = .empty,
    last_atom_index: Atom.Index = 0,
    thunks: std.ArrayList(Thunk.Index) = .empty,
    out: std.ArrayList(u8) = .empty,
    relocs: std.ArrayList(macho.relocation_info) = .empty,
};

pub const LiteralPool = struct {
    table: std.array_hash_map.Auto(void, void) = .empty,
    keys: std.ArrayList(Key) = .empty,
    values: std.ArrayList(MachO.Ref) = .empty,
    data: std.ArrayList(u8) = .empty,

    pub fn deinit(lp: *LiteralPool, allocator: Allocator) void {
        lp.table.deinit(allocator);
        lp.keys.deinit(allocator);
        lp.values.deinit(allocator);
        lp.data.deinit(allocator);
    }

    const InsertResult = struct {
        found_existing: bool,
        index: Index,
        ref: *MachO.Ref,
    };

    pub fn getSymbolRef(lp: LiteralPool, index: Index) MachO.Ref {
        assert(index < lp.values.items.len);
        return lp.values.items[index];
    }

    pub fn getSymbol(lp: LiteralPool, index: Index, macho_file: *MachO) *Symbol {
        return lp.getSymbolRef(index).getSymbol(macho_file).?;
    }

    const Kind = enum(u32) {
        /// The bytes of the literal, or of what it points to.
        contents,
        /// Which atom or symbol it points to.
        atom,
        symbol,
    };

    /// Literals of different sections stay apart, since programs look for them by section.
    pub fn insert(
        lp: *LiteralPool,
        allocator: Allocator,
        section: macho.section_64,
        kind: Kind,
        string: []const u8,
    ) !InsertResult {
        const size: u32 = @intCast(string.len);
        try lp.data.ensureUnusedCapacity(allocator, size);
        const off: u32 = @intCast(lp.data.items.len);
        lp.data.appendSliceAssumeCapacity(string);
        const adapter = Adapter{ .lp = lp };
        const key = Key{ .off = off, .size = size, .seed = seed(section, kind) };
        const gop = try lp.table.getOrPutAdapted(allocator, key, adapter);
        if (!gop.found_existing) {
            try lp.keys.append(allocator, key);
            _ = try lp.values.addOne(allocator);
        }
        return .{
            .found_existing = gop.found_existing,
            .index = @intCast(gop.index),
            .ref = &lp.values.items[gop.index],
        };
    }

    fn seed(section: macho.section_64, kind: Kind) u64 {
        var hasher = Hash.init(section.type());
        hasher.update(&section.segname);
        hasher.update(&section.sectname);
        hasher.update(mem.asBytes(&@backingInt(kind)));
        return hasher.final();
    }

    test insert {
        const gpa = std.testing.allocator;
        const cstring: macho.section_64 = .{
            .segname = makeStaticString("__TEXT"),
            .sectname = makeStaticString("__cstring"),
            .flags = macho.S_CSTRING_LITERALS,
        };
        var methname = cstring;
        methname.sectname = makeStaticString("__objc_methname");

        var lp: LiteralPool = .{};
        defer lp.deinit(gpa);
        const first = try lp.insert(gpa, cstring, .contents, "init\x00");
        try std.testing.expect(!first.found_existing);
        const second = try lp.insert(gpa, cstring, .contents, "init\x00");
        try std.testing.expect(second.found_existing);
        try std.testing.expectEqual(first.index, second.index);
        try std.testing.expect(!(try lp.insert(gpa, methname, .contents, "init\x00")).found_existing);
        try std.testing.expect(!(try lp.insert(gpa, cstring, .atom, "init\x00")).found_existing);
        try std.testing.expect(!(try lp.insert(gpa, cstring, .contents, "in\x00")).found_existing);
    }

    const Key = struct {
        off: u32,
        size: u32,
        seed: u64,

        fn getData(key: Key, lp: *const LiteralPool) []const u8 {
            return lp.data.items[key.off..][0..key.size];
        }

        fn eql(key: Key, other: Key, lp: *const LiteralPool) bool {
            if (key.seed != other.seed) return false;
            const key_data = key.getData(lp);
            const other_data = other.getData(lp);
            return mem.eql(u8, key_data, other_data);
        }

        fn hash(key: Key, lp: *const LiteralPool) u32 {
            const data = key.getData(lp);
            return @truncate(Hash.hash(key.seed, data));
        }
    };

    const Adapter = struct {
        lp: *const LiteralPool,

        pub fn eql(ctx: @This(), key: Key, b_void: void, b_map_index: usize) bool {
            _ = b_void;
            const other = ctx.lp.keys.items[b_map_index];
            return key.eql(other, ctx.lp);
        }

        pub fn hash(ctx: @This(), key: Key) u32 {
            return key.hash(ctx.lp);
        }
    };

    pub const Index = u32;
};

const HotUpdateState = struct {
    mach_task: ?MachTask = null,
};

pub const SymtabCtx = struct {
    ilocal: u32 = 0,
    istab: u32 = 0,
    iexport: u32 = 0,
    iimport: u32 = 0,
    nlocals: u32 = 0,
    nstabs: u32 = 0,
    nexports: u32 = 0,
    nimports: u32 = 0,
    stroff: u32 = 0,
    strsize: u32 = 0,
};

pub const null_sym = macho.nlist_64{
    .n_strx = 0,
    .n_type = @bitCast(@as(u8, 0)),
    .n_sect = 0,
    .n_desc = @bitCast(@as(u16, 0)),
    .n_value = 0,
};

pub const Platform = struct {
    os_tag: std.Target.Os.Tag,
    abi: std.Target.Abi,
    version: link.DarwinSdkVersion,

    /// Using Apple's ld64 as our blueprint, `min_version` as well as `sdk_version` are set to
    /// the extracted minimum platform version. Null for systems that are not known.
    pub fn fromLoadCommand(lc: macho.LoadCommandIterator.LoadCommand) ?Platform {
        switch (lc.hdr.cmd) {
            .BUILD_VERSION => {
                const cmd = lc.cast(macho.build_version_command) orelse return null;
                return .{
                    .os_tag = switch (cmd.platform) {
                        .DRIVERKIT => .driverkit,
                        .IOS, .IOSSIMULATOR => .ios,
                        .MACCATALYST => .maccatalyst,
                        .MACOS => .macos,
                        .TVOS, .TVOSSIMULATOR => .tvos,
                        .VISIONOS, .VISIONOSSIMULATOR => .visionos,
                        .WATCHOS, .WATCHOSSIMULATOR => .watchos,
                        else => return null,
                    },
                    .abi = switch (cmd.platform) {
                        .IOSSIMULATOR,
                        .TVOSSIMULATOR,
                        .VISIONOSSIMULATOR,
                        .WATCHOSSIMULATOR,
                        => .simulator,
                        else => .none,
                    },
                    .version = @fromBackingInt(cmd.minos),
                };
            },
            .VERSION_MIN_IPHONEOS,
            .VERSION_MIN_MACOSX,
            .VERSION_MIN_TVOS,
            .VERSION_MIN_WATCHOS,
            => {
                // We can't distinguish Mac Catalyst here, but this is legacy stuff anyway.
                const cmd = lc.cast(macho.version_min_command) orelse return null;
                return .{
                    .os_tag = switch (lc.hdr.cmd) {
                        .VERSION_MIN_IPHONEOS => .ios,
                        .VERSION_MIN_MACOSX => .macos,
                        .VERSION_MIN_TVOS => .tvos,
                        .VERSION_MIN_WATCHOS => .watchos,
                        else => unreachable,
                    },
                    .abi = .none,
                    .version = @fromBackingInt(cmd.version),
                };
            },
            else => unreachable,
        }
    }

    pub fn fromTarget(target: *const std.Target) Platform {
        const semver = target.os.version_range.semver.min;
        return .{
            .os_tag = target.os.tag,
            .abi = target.abi,
            .version = .{
                .major = @intCast(semver.major),
                .minor = @intCast(semver.minor),
                .patch = @intCast(semver.patch),
            },
        };
    }

    pub fn toApplePlatform(plat: Platform) macho.PLATFORM {
        return switch (plat.os_tag) {
            .driverkit => .DRIVERKIT,
            .ios => if (plat.abi == .simulator) .IOSSIMULATOR else .IOS,
            .maccatalyst => .MACCATALYST,
            .macos => .MACOS,
            .tvos => if (plat.abi == .simulator) .TVOSSIMULATOR else .TVOS,
            .visionos => if (plat.abi == .simulator) .VISIONOSSIMULATOR else .VISIONOS,
            .watchos => if (plat.abi == .simulator) .WATCHOSSIMULATOR else .WATCHOS,
            else => unreachable,
        };
    }

    pub fn isBuildVersionCompatible(plat: Platform) bool {
        inline for (supported_platforms) |sup_plat| {
            if (sup_plat[0] == plat.os_tag and sup_plat[1] == plat.abi) {
                return sup_plat[2] <= @backingInt(plat.version);
            }
        }
        return false;
    }

    pub fn isVersionMinCompatible(plat: Platform) bool {
        inline for (supported_platforms) |sup_plat| {
            if (sup_plat[0] == plat.os_tag and sup_plat[1] == plat.abi) {
                return sup_plat[3] <= @backingInt(plat.version);
            }
        }
        return false;
    }

    pub fn fmtTarget(plat: Platform, cpu_arch: std.Target.Cpu.Arch) std.fmt.Alt(Format, Format.target) {
        return .{ .data = .{ .platform = plat, .cpu_arch = cpu_arch } };
    }

    const Format = struct {
        platform: Platform,
        cpu_arch: std.Target.Cpu.Arch,

        pub fn target(f: Format, w: *Writer) Writer.Error!void {
            try w.print("{s}-{s}", .{ @tagName(f.cpu_arch), @tagName(f.platform.os_tag) });
            if (f.platform.abi != .none) {
                try w.print("-{s}", .{@tagName(f.platform.abi)});
            }
        }
    };

    /// Caller owns the memory.
    pub fn allocPrintTarget(plat: Platform, gpa: Allocator, cpu_arch: std.Target.Cpu.Arch) error{OutOfMemory}![]u8 {
        return gpa.print("{f}", .{plat.fmtTarget(cpu_arch)});
    }

    pub fn eqlTarget(plat: Platform, other: Platform) bool {
        return plat.os_tag == other.os_tag and (plat.abi == .simulator) == (other.abi == .simulator);
    }

    /// Whether programs for this platform can use a dynamic library for the other one.
    pub fn canLink(plat: Platform, library: Platform) bool {
        if (plat.eqlTarget(library)) return true;
        // Both run on the kernel of the Mac, with some of its libraries; see `Dylib.TargetMatcher`.
        return library.os_tag == .macos and (plat.os_tag == .maccatalyst or plat.abi == .simulator);
    }
};

const SupportedPlatforms = struct {
    std.Target.Os.Tag,
    std.Target.Abi,
    u32, // Min platform version for which to emit LC_BUILD_VERSION
    u32, // Min supported platform version
};

// Source: https://github.com/apple-oss-distributions/ld64/blob/59a99ab60399c5e6c49e6945a9e1049c42b71135/src/ld/PlatformSupport.cpp#L52
// zig fmt: off
const supported_platforms = [_]SupportedPlatforms{
    .{ .driverkit,   .none,      0x130000, 0x130000 },
    .{ .ios,         .none,      0x0C0000, 0x070000 },
    .{ .ios,         .simulator, 0x0D0000, 0x080000 },
    .{ .maccatalyst, .none,      0x0D0000, 0x0D0000 },
    .{ .macos,       .none,      0x0A0E00, 0x0A0800 },
    .{ .tvos,        .none,      0x0C0000, 0x070000 },
    .{ .tvos,        .simulator, 0x0D0000, 0x080000 },
    .{ .visionos,    .none,      0x010000, 0x010000 },
    .{ .visionos,    .simulator, 0x010000, 0x010000 },
    .{ .watchos,     .none,      0x050000, 0x020000 },
    .{ .watchos,     .simulator, 0x060000, 0x020000 },
};
// zig fmt: on

pub fn setDarwinSdkVersion(self: *MachO, version: link.DarwinSdkVersion) link.Error!void {
    // An explicit one wins.
    if (self.options.platform_version) |explicit| if (explicit.sdk != null) return;
    self.sdk_version = version;
}

/// When allocating, the ideal_capacity is calculated by
/// actual_capacity + (actual_capacity / ideal_factor)
const ideal_factor = 3;

/// In order for a slice of bytes to be considered eligible to keep metadata pointing at
/// it as a possible place to put new symbols, it must have enough room for this many bytes
/// (plus extra for reserved capacity).
const minimum_text_block_size = 64;
pub const min_text_capacity = padToIdeal(minimum_text_block_size);

/// Default virtual memory offset corresponds to the size of __PAGEZERO segment and
/// start of __TEXT segment.
pub const default_pagezero_size: u64 = 0x100000000;

/// We commit 0x1000 = 4096 bytes of space to the header and
/// the table of load commands. This should be plenty for any
/// potential future extensions.
pub const default_headerpad_size: u32 = 0x1000;

const SystemLib = struct {
    path: Path,
    needed: bool = false,
    weak: bool = false,
    hidden: bool = false,
    reexport: bool = false,
    must_link: bool = false,

    fn fromLinkInput(link_input: link.Input) SystemLib {
        return switch (link_input) {
            .res => unreachable,
            .object, .archive => |obj| .{
                .path = obj.path,
                .must_link = obj.must_link,
                .hidden = obj.hidden,
            },
            inline .dso, .tbd => |dso| .{
                .path = dso.path,
                .needed = dso.needed,
                .weak = dso.weak,
                .reexport = dso.reexport,
            },
        };
    }
};

const UndefinedTreatment = enum {
    @"error",
    warn,
    suppress,
    dynamic_lookup,
};

/// A reference to atom or symbol in an input file.
/// If file == 0, symbol is an undefined global.
pub const Ref = struct {
    index: u32,
    file: File.Index,

    pub fn eql(ref: Ref, other: Ref) bool {
        return ref.index == other.index and ref.file == other.file;
    }

    pub fn lessThan(ref: Ref, other: Ref) bool {
        if (ref.file == other.file) {
            return ref.index < other.index;
        }
        return ref.file < other.file;
    }

    pub fn getFile(ref: Ref, macho_file: *MachO) ?File {
        return macho_file.getFile(ref.file);
    }

    pub fn getAtom(ref: Ref, macho_file: *MachO) ?*Atom {
        const file = ref.getFile(macho_file) orelse return null;
        return file.getAtom(ref.index);
    }

    pub fn getSymbol(ref: Ref, macho_file: *MachO) ?*Symbol {
        const file = ref.getFile(macho_file) orelse return null;
        return switch (file) {
            inline else => |x| &x.symbols.items[ref.index],
        };
    }

    pub fn format(ref: Ref, bw: *Writer) Writer.Error!void {
        try bw.print("%{d} in file({d})", .{ ref.index, ref.file });
    }
};

pub const SymbolResolver = struct {
    keys: std.ArrayList(Key) = .empty,
    values: std.ArrayList(Ref) = .empty,
    table: std.array_hash_map.Auto(void, void) = .empty,

    const Result = struct {
        found_existing: bool,
        index: Index,
        ref: *Ref,
    };

    pub fn deinit(resolver: *SymbolResolver, allocator: Allocator) void {
        resolver.keys.deinit(allocator);
        resolver.values.deinit(allocator);
        resolver.table.deinit(allocator);
    }

    pub fn getOrPut(
        resolver: *SymbolResolver,
        allocator: Allocator,
        ref: Ref,
        macho_file: *MachO,
    ) !Result {
        const adapter = Adapter{ .keys = resolver.keys.items, .macho_file = macho_file };
        const key = Key{ .index = ref.index, .file = ref.file };
        const gop = try resolver.table.getOrPutAdapted(allocator, key, adapter);
        if (!gop.found_existing) {
            try resolver.keys.append(allocator, key);
            _ = try resolver.values.addOne(allocator);
        }
        return .{
            .found_existing = gop.found_existing,
            .index = @intCast(gop.index + 1),
            .ref = &resolver.values.items[gop.index],
        };
    }

    pub fn get(resolver: SymbolResolver, index: Index) ?Ref {
        if (index == 0) return null;
        return resolver.values.items[index - 1];
    }

    pub fn reset(resolver: *SymbolResolver) void {
        resolver.keys.clearRetainingCapacity();
        resolver.values.clearRetainingCapacity();
        resolver.table.clearRetainingCapacity();
    }

    const Key = struct {
        index: Symbol.Index,
        file: File.Index,

        fn getName(key: Key, macho_file: *MachO) [:0]const u8 {
            const ref = Ref{ .index = key.index, .file = key.file };
            return ref.getSymbol(macho_file).?.getName(macho_file);
        }

        pub fn getFile(key: Key, macho_file: *MachO) ?File {
            const ref = Ref{ .index = key.index, .file = key.file };
            return ref.getFile(macho_file);
        }

        fn eql(key: Key, other: Key, macho_file: *MachO) bool {
            const key_name = key.getName(macho_file);
            const other_name = other.getName(macho_file);
            return mem.eql(u8, key_name, other_name);
        }

        fn hash(key: Key, macho_file: *MachO) u32 {
            const name = key.getName(macho_file);
            return @truncate(Hash.hash(0, name));
        }
    };

    const Adapter = struct {
        keys: []const Key,
        macho_file: *MachO,

        pub fn eql(ctx: @This(), key: Key, b_void: void, b_map_index: usize) bool {
            _ = b_void;
            const other = ctx.keys[b_map_index];
            return key.eql(other, ctx.macho_file);
        }

        pub fn hash(ctx: @This(), key: Key) u32 {
            return key.hash(ctx.macho_file);
        }
    };

    pub const Index = u32;
};

pub const String = struct {
    pos: u32 = 0,
    len: u32 = 0,
};

pub const UndefRefs = union(enum) {
    force_undefined,
    entry,
    dyld_stub_binder,
    objc_msgsend,
    refs: std.ArrayList(Ref),

    pub fn deinit(self: *UndefRefs, allocator: Allocator) void {
        switch (self.*) {
            .refs => |*refs| refs.deinit(allocator),
            else => {},
        }
    }
};

pub const MachError = error{
    /// Not enough permissions held to perform the requested kernel
    /// call.
    PermissionDenied,
} || std.Io.UnexpectedError;

pub const MachTask = extern struct {
    port: std.c.mach_port_name_t,

    pub fn isValid(self: MachTask) bool {
        return self.port != std.c.TASK_NULL;
    }

    pub fn pidForTask(self: MachTask) MachError!std.c.pid_t {
        var pid: std.c.pid_t = undefined;
        switch (getKernError(std.c.pid_for_task(self.port, &pid))) {
            .SUCCESS => return pid,
            .FAILURE => return error.PermissionDenied,
            else => |err| return unexpectedKernError(err),
        }
    }

    pub fn allocatePort(self: MachTask, right: std.c.MACH_PORT_RIGHT) MachError!MachTask {
        var out_port: std.c.mach_port_name_t = undefined;
        switch (getKernError(std.c.mach_port_allocate(
            self.port,
            @backingInt(right),
            &out_port,
        ))) {
            .SUCCESS => return .{ .port = out_port },
            .FAILURE => return error.PermissionDenied,
            else => |err| return unexpectedKernError(err),
        }
    }

    pub fn deallocatePort(self: MachTask, port: MachTask) void {
        _ = getKernError(std.c.mach_port_deallocate(self.port, port.port));
    }

    pub fn insertRight(self: MachTask, port: MachTask, msg: std.c.MACH_MSG_TYPE) !void {
        switch (getKernError(std.c.mach_port_insert_right(
            self.port,
            port.port,
            port.port,
            @backingInt(msg),
        ))) {
            .SUCCESS => return,
            .FAILURE => return error.PermissionDenied,
            else => |err| return unexpectedKernError(err),
        }
    }

    pub const PortInfo = struct {
        mask: std.c.exception_mask_t,
        masks: [std.c.EXC.TYPES_COUNT]std.c.exception_mask_t,
        ports: [std.c.EXC.TYPES_COUNT]std.c.mach_port_t,
        behaviors: [std.c.EXC.TYPES_COUNT]std.c.exception_behavior_t,
        flavors: [std.c.EXC.TYPES_COUNT]std.c.thread_state_flavor_t,
        count: std.c.mach_msg_type_number_t,
    };

    pub fn getExceptionPorts(self: MachTask, mask: std.c.exception_mask_t) !PortInfo {
        var info: PortInfo = .{
            .mask = mask,
            .masks = undefined,
            .ports = undefined,
            .behaviors = undefined,
            .flavors = undefined,
            .count = 0,
        };
        info.count = info.ports.len / @sizeOf(std.c.mach_port_t);

        switch (getKernError(std.c.task_get_exception_ports(
            self.port,
            info.mask,
            &info.masks,
            &info.count,
            &info.ports,
            &info.behaviors,
            &info.flavors,
        ))) {
            .SUCCESS => return info,
            .FAILURE => return error.PermissionDenied,
            else => |err| return unexpectedKernError(err),
        }
    }

    pub fn setExceptionPorts(
        self: MachTask,
        mask: std.c.exception_mask_t,
        new_port: MachTask,
        behavior: std.c.exception_behavior_t,
        new_flavor: std.c.thread_state_flavor_t,
    ) !void {
        switch (getKernError(std.c.task_set_exception_ports(
            self.port,
            mask,
            new_port.port,
            behavior,
            new_flavor,
        ))) {
            .SUCCESS => return,
            .FAILURE => return error.PermissionDenied,
            else => |err| return unexpectedKernError(err),
        }
    }

    pub const RegionInfo = struct {
        pub const Tag = enum {
            basic,
            extended,
            top,
        };

        base_addr: u64,
        tag: Tag,
        info: union {
            basic: std.c.vm_region_basic_info_64,
            extended: std.c.vm_region_extended_info,
            top: std.c.vm_region_top_info,
        },
    };

    pub fn getRegionInfo(
        task: MachTask,
        address: u64,
        len: usize,
        tag: RegionInfo.Tag,
    ) MachError!RegionInfo {
        var info: RegionInfo = .{
            .base_addr = address,
            .tag = tag,
            .info = undefined,
        };
        switch (tag) {
            .basic => info.info = .{ .basic = undefined },
            .extended => info.info = .{ .extended = undefined },
            .top => info.info = .{ .top = undefined },
        }
        var base_len: std.c.mach_vm_size_t = if (len == 1) 2 else len;
        var objname: std.c.mach_port_t = undefined;
        var count: std.c.mach_msg_type_number_t = switch (tag) {
            .basic => std.c.VM.REGION.BASIC_INFO_COUNT,
            .extended => std.c.VM.REGION.EXTENDED_INFO_COUNT,
            .top => std.c.VM.REGION.TOP_INFO_COUNT,
        };
        switch (getKernError(std.c.mach_vm_region(
            task.port,
            &info.base_addr,
            &base_len,
            switch (tag) {
                .basic => std.c.VM.REGION.BASIC_INFO_64,
                .extended => std.c.VM.REGION.EXTENDED_INFO,
                .top => std.c.VM.REGION.TOP_INFO,
            },
            switch (tag) {
                .basic => @as(std.c.vm_region_info_t, @ptrCast(&info.info.basic)),
                .extended => @as(std.c.vm_region_info_t, @ptrCast(&info.info.extended)),
                .top => @as(std.c.vm_region_info_t, @ptrCast(&info.info.top)),
            },
            &count,
            &objname,
        ))) {
            .SUCCESS => return info,
            .FAILURE => return error.PermissionDenied,
            else => |err| return unexpectedKernError(err),
        }
    }

    pub const RegionSubmapInfo = struct {
        pub const Tag = enum {
            short,
            full,
        };

        tag: Tag,
        base_addr: u64,
        info: union {
            short: std.c.vm_region_submap_short_info_64,
            full: std.c.vm_region_submap_info_64,
        },
    };

    pub fn getRegionSubmapInfo(
        task: MachTask,
        address: u64,
        len: usize,
        nesting_depth: u32,
        tag: RegionSubmapInfo.Tag,
    ) MachError!RegionSubmapInfo {
        var info: RegionSubmapInfo = .{
            .base_addr = address,
            .tag = tag,
            .info = undefined,
        };
        switch (tag) {
            .short => info.info = .{ .short = undefined },
            .full => info.info = .{ .full = undefined },
        }
        var nesting = nesting_depth;
        var base_len: std.c.mach_vm_size_t = if (len == 1) 2 else len;
        var count: std.c.mach_msg_type_number_t = switch (tag) {
            .short => std.c.VM.REGION.SUBMAP_SHORT_INFO_COUNT_64,
            .full => std.c.VM.REGION.SUBMAP_INFO_COUNT_64,
        };
        switch (getKernError(std.c.mach_vm_region_recurse(
            task.port,
            &info.base_addr,
            &base_len,
            &nesting,
            switch (tag) {
                .short => @as(std.c.vm_region_recurse_info_t, @ptrCast(&info.info.short)),
                .full => @as(std.c.vm_region_recurse_info_t, @ptrCast(&info.info.full)),
            },
            &count,
        ))) {
            .SUCCESS => return info,
            .FAILURE => return error.PermissionDenied,
            else => |err| return unexpectedKernError(err),
        }
    }

    pub fn getCurrProtection(task: MachTask, address: u64, len: usize) MachError!std.c.vm_prot_t {
        const info = try task.getRegionSubmapInfo(address, len, 0, .short);
        return info.info.short.protection;
    }

    pub fn setMaxProtection(task: MachTask, address: u64, len: usize, prot: std.c.vm_prot_t) MachError!void {
        return task.setProtectionImpl(address, len, true, prot);
    }

    pub fn setCurrProtection(task: MachTask, address: u64, len: usize, prot: std.c.vm_prot_t) MachError!void {
        return task.setProtectionImpl(address, len, false, prot);
    }

    fn setProtectionImpl(task: MachTask, address: u64, len: usize, set_max: bool, prot: std.c.vm_prot_t) MachError!void {
        switch (getKernError(std.c.mach_vm_protect(task.port, address, len, @intFromBool(set_max), prot))) {
            .SUCCESS => return,
            .FAILURE => return error.PermissionDenied,
            else => |err| return unexpectedKernError(err),
        }
    }

    /// Will write to VM even if current protection attributes specifically prohibit
    /// us from doing so, by temporarily setting protection level to a level with VM_PROT_COPY
    /// variant, and resetting after a successful or unsuccessful write.
    pub fn writeMemProtected(task: MachTask, address: u64, buf: []const u8, arch: std.Target.Cpu.Arch) MachError!usize {
        const curr_prot = try task.getCurrProtection(address, buf.len);
        try task.setCurrProtection(
            address,
            buf.len,
            .{ .READ = true, .WRITE = true, .COPY = true },
        );
        defer {
            task.setCurrProtection(address, buf.len, curr_prot) catch {};
        }
        return task.writeMem(address, buf, arch);
    }

    pub fn writeMem(task: MachTask, address: u64, buf: []const u8, arch: std.Target.Cpu.Arch) MachError!usize {
        const count = buf.len;
        var total_written: usize = 0;
        var curr_addr = address;
        const page_size = try MachTask.getPageSize(task); // TODO we probably can assume value here
        var out_buf = buf[0..];

        while (total_written < count) {
            const curr_size = maxBytesLeftInPage(page_size, curr_addr, count - total_written);
            switch (getKernError(std.c.mach_vm_write(
                task.port,
                curr_addr,
                @intFromPtr(out_buf.ptr),
                @as(std.c.mach_msg_type_number_t, @intCast(curr_size)),
            ))) {
                .SUCCESS => {},
                .FAILURE => return error.PermissionDenied,
                else => |err| return unexpectedKernError(err),
            }

            switch (arch) {
                .aarch64 => {
                    var mattr_value: std.c.vm_machine_attribute_val_t = std.c.MATTR.VAL_CACHE_FLUSH;
                    switch (getKernError(std.c.vm_machine_attribute(
                        task.port,
                        curr_addr,
                        curr_size,
                        std.c.MATTR.CACHE,
                        &mattr_value,
                    ))) {
                        .SUCCESS => {},
                        .FAILURE => return error.PermissionDenied,
                        else => |err| return unexpectedKernError(err),
                    }
                },
                .x86_64 => {},
                else => unreachable,
            }

            out_buf = out_buf[curr_size..];
            total_written += curr_size;
            curr_addr += curr_size;
        }

        return total_written;
    }

    pub fn readMem(task: MachTask, address: u64, buf: []u8) MachError!usize {
        const count = buf.len;
        var total_read: usize = 0;
        var curr_addr = address;
        const page_size = try MachTask.getPageSize(task); // TODO we probably can assume value here
        var out_buf = buf[0..];

        while (total_read < count) {
            const curr_size = maxBytesLeftInPage(page_size, curr_addr, count - total_read);
            var curr_bytes_read: std.c.mach_msg_type_number_t = 0;
            var vm_memory: std.c.vm_offset_t = undefined;
            switch (getKernError(std.c.mach_vm_read(task.port, curr_addr, curr_size, &vm_memory, &curr_bytes_read))) {
                .SUCCESS => {},
                .FAILURE => return error.PermissionDenied,
                else => |err| return unexpectedKernError(err),
            }

            @memcpy(out_buf[0..curr_bytes_read], @as([*]const u8, @ptrFromInt(vm_memory)));
            _ = std.c.vm_deallocate(std.c.mach_task_self(), vm_memory, curr_bytes_read);

            out_buf = out_buf[curr_bytes_read..];
            curr_addr += curr_bytes_read;
            total_read += curr_bytes_read;
        }

        return total_read;
    }

    fn maxBytesLeftInPage(page_size: usize, address: u64, count: usize) usize {
        var left = count;
        if (page_size > 0) {
            const page_offset = address % page_size;
            const bytes_left_in_page = page_size - page_offset;
            if (count > bytes_left_in_page) {
                left = bytes_left_in_page;
            }
        }
        return left;
    }

    fn getPageSize(task: MachTask) MachError!usize {
        if (task.isValid()) {
            var info_count = std.c.TASK_VM_INFO_COUNT;
            var vm_info: std.c.task_vm_info_data_t = undefined;
            switch (getKernError(std.c.task_info(
                task.port,
                std.c.TASK_VM_INFO,
                @as(std.c.task_info_t, @ptrCast(&vm_info)),
                &info_count,
            ))) {
                .SUCCESS => return @as(usize, @intCast(vm_info.page_size)),
                else => {},
            }
        }
        var page_size: std.c.vm_size_t = undefined;
        switch (getKernError(std.c._host_page_size(std.c.mach_host_self(), &page_size))) {
            .SUCCESS => return page_size,
            else => |err| return unexpectedKernError(err),
        }
    }

    pub fn basicTaskInfo(task: MachTask) MachError!std.c.mach_task_basic_info {
        var info: std.c.mach_task_basic_info = undefined;
        var count = std.c.MACH_TASK_BASIC_INFO_COUNT;
        switch (getKernError(std.c.task_info(
            task.port,
            std.c.MACH_TASK_BASIC_INFO,
            @as(std.c.task_info_t, @ptrCast(&info)),
            &count,
        ))) {
            .SUCCESS => return info,
            else => |err| return unexpectedKernError(err),
        }
    }

    pub fn @"resume"(task: MachTask) MachError!void {
        switch (getKernError(std.c.task_resume(task.port))) {
            .SUCCESS => {},
            else => |err| return unexpectedKernError(err),
        }
    }

    pub fn @"suspend"(task: MachTask) MachError!void {
        switch (getKernError(std.c.task_suspend(task.port))) {
            .SUCCESS => {},
            else => |err| return unexpectedKernError(err),
        }
    }

    const ThreadList = struct {
        buf: []MachThread,

        pub fn deinit(list: ThreadList) void {
            const self_task = machTaskForSelf();
            _ = std.c.vm_deallocate(
                self_task.port,
                @intFromPtr(list.buf.ptr),
                @as(std.c.vm_size_t, @intCast(list.buf.len * @sizeOf(std.c.mach_port_t))),
            );
        }
    };

    pub fn getThreads(task: MachTask) MachError!ThreadList {
        var thread_list: std.c.mach_port_array_t = undefined;
        var thread_count: std.c.mach_msg_type_number_t = undefined;
        switch (getKernError(std.c.task_threads(task.port, &thread_list, &thread_count))) {
            .SUCCESS => return ThreadList{ .buf = @as([*]MachThread, @ptrCast(thread_list))[0..thread_count] },
            else => |err| return unexpectedKernError(err),
        }
    }
};

pub const MachThread = extern struct {
    port: std.c.mach_port_t,

    pub fn isValid(thread: MachThread) bool {
        return thread.port != std.c.THREAD_NULL;
    }

    pub fn getBasicInfo(thread: MachThread) MachError!std.c.thread_basic_info {
        var info: std.c.thread_basic_info = undefined;
        var count = std.c.THREAD_BASIC_INFO_COUNT;
        switch (getKernError(std.c.thread_info(
            thread.port,
            std.c.THREAD_BASIC_INFO,
            @as(std.c.thread_info_t, @ptrCast(&info)),
            &count,
        ))) {
            .SUCCESS => return info,
            else => |err| return unexpectedKernError(err),
        }
    }

    pub fn getIdentifierInfo(thread: MachThread) MachError!std.c.thread_identifier_info {
        var info: std.c.thread_identifier_info = undefined;
        var count = std.c.THREAD_IDENTIFIER_INFO_COUNT;
        switch (getKernError(std.c.thread_info(
            thread.port,
            std.c.THREAD_IDENTIFIER_INFO,
            @as(std.c.thread_info_t, @ptrCast(&info)),
            &count,
        ))) {
            .SUCCESS => return info,
            else => |err| return unexpectedKernError(err),
        }
    }
};

pub fn machTaskForPid(pid: std.c.pid_t) MachError!MachTask {
    var port: std.c.mach_port_name_t = undefined;
    switch (getKernError(std.c.task_for_pid(std.c.mach_task_self(), pid, &port))) {
        .SUCCESS => {},
        .FAILURE => return error.PermissionDenied,
        else => |err| return unexpectedKernError(err),
    }
    return MachTask{ .port = port };
}

pub fn machTaskForSelf() MachTask {
    return .{ .port = std.c.mach_task_self() };
}

pub fn getKernError(err: std.c.kern_return_t) KernE {
    return @as(KernE, @fromBackingInt(@intCast(@as(u32, @truncate(@as(usize, @intCast(err)))))));
}

pub fn unexpectedKernError(err: KernE) std.Io.UnexpectedError {
    if (std.options.unexpected_error_tracing) {
        std.debug.print("unexpected error: {d}\n", .{@backingInt(err)});
        std.debug.dumpCurrentStackTrace(.{});
    }
    return error.Unexpected;
}

/// Kernel return values
pub const KernE = enum(u32) {
    SUCCESS = 0,
    /// Specified address is not currently valid
    INVALID_ADDRESS = 1,
    /// Specified memory is valid, but does not permit the
    /// required forms of access.
    PROTECTION_FAILURE = 2,
    /// The address range specified is already in use, or
    /// no address range of the size specified could be
    /// found.
    NO_SPACE = 3,
    /// The function requested was not applicable to this
    /// type of argument, or an argument is invalid
    INVALID_ARGUMENT = 4,
    /// The function could not be performed.  A catch-all.
    FAILURE = 5,
    /// A system resource could not be allocated to fulfill
    /// this request.  This failure may not be permanent.
    RESOURCE_SHORTAGE = 6,
    /// The task in question does not hold receive rights
    /// for the port argument.
    NOT_RECEIVER = 7,
    /// Bogus access restriction.
    NO_ACCESS = 8,
    /// During a page fault, the target address refers to a
    /// memory object that has been destroyed.  This
    /// failure is permanent.
    MEMORY_FAILURE = 9,
    /// During a page fault, the memory object indicated
    /// that the data could not be returned.  This failure
    /// may be temporary; future attempts to access this
    /// same data may succeed, as defined by the memory
    /// object.
    MEMORY_ERROR = 10,
    /// The receive right is already a member of the portset.
    ALREADY_IN_SET = 11,
    /// The receive right is not a member of a port set.
    NOT_IN_SET = 12,
    /// The name already denotes a right in the task.
    NAME_EXISTS = 13,
    /// The operation was aborted.  Ipc code will
    /// catch this and reflect it as a message error.
    ABORTED = 14,
    /// The name doesn't denote a right in the task.
    INVALID_NAME = 15,
    /// Target task isn't an active task.
    INVALID_TASK = 16,
    /// The name denotes a right, but not an appropriate right.
    INVALID_RIGHT = 17,
    /// A blatant range error.
    INVALID_VALUE = 18,
    /// Operation would overflow limit on user-references.
    UREFS_OVERFLOW = 19,
    /// The supplied (port) capability is improper.
    INVALID_CAPABILITY = 20,
    /// The task already has send or receive rights
    /// for the port under another name.
    RIGHT_EXISTS = 21,
    /// Target host isn't actually a host.
    INVALID_HOST = 22,
    /// An attempt was made to supply "precious" data
    /// for memory that is already present in a
    /// memory object.
    MEMORY_PRESENT = 23,
    /// A page was requested of a memory manager via
    /// memory_object_data_request for an object using
    /// a MEMORY_OBJECT_COPY_CALL strategy, with the
    /// VM_PROT_WANTS_COPY flag being used to specify
    /// that the page desired is for a copy of the
    /// object, and the memory manager has detected
    /// the page was pushed into a copy of the object
    /// while the kernel was walking the shadow chain
    /// from the copy to the object. This error code
    /// is delivered via memory_object_data_error
    /// and is handled by the kernel (it forces the
    /// kernel to restart the fault). It will not be
    /// seen by users.
    MEMORY_DATA_MOVED = 24,
    /// A strategic copy was attempted of an object
    /// upon which a quicker copy is now possible.
    /// The caller should retry the copy using
    /// vm_object_copy_quickly. This error code
    /// is seen only by the kernel.
    MEMORY_RESTART_COPY = 25,
    /// An argument applied to assert processor set privilege
    /// was not a processor set control port.
    INVALID_PROCESSOR_SET = 26,
    /// The specified scheduling attributes exceed the thread's
    /// limits.
    POLICY_LIMIT = 27,
    /// The specified scheduling policy is not currently
    /// enabled for the processor set.
    INVALID_POLICY = 28,
    /// The external memory manager failed to initialize the
    /// memory object.
    INVALID_OBJECT = 29,
    /// A thread is attempting to wait for an event for which
    /// there is already a waiting thread.
    ALREADY_WAITING = 30,
    /// An attempt was made to destroy the default processor
    /// set.
    DEFAULT_SET = 31,
    /// An attempt was made to fetch an exception port that is
    /// protected, or to abort a thread while processing a
    /// protected exception.
    EXCEPTION_PROTECTED = 32,
    /// A ledger was required but not supplied.
    INVALID_LEDGER = 33,
    /// The port was not a memory cache control port.
    INVALID_MEMORY_CONTROL = 34,
    /// An argument supplied to assert security privilege
    /// was not a host security port.
    INVALID_SECURITY = 35,
    /// thread_depress_abort was called on a thread which
    /// was not currently depressed.
    NOT_DEPRESSED = 36,
    /// Object has been terminated and is no longer available
    TERMINATED = 37,
    /// Lock set has been destroyed and is no longer available.
    LOCK_SET_DESTROYED = 38,
    /// The thread holding the lock terminated before releasing
    /// the lock
    LOCK_UNSTABLE = 39,
    /// The lock is already owned by another thread
    LOCK_OWNED = 40,
    /// The lock is already owned by the calling thread
    LOCK_OWNED_SELF = 41,
    /// Semaphore has been destroyed and is no longer available.
    SEMAPHORE_DESTROYED = 42,
    /// Return from RPC indicating the target server was
    /// terminated before it successfully replied
    RPC_SERVER_TERMINATED = 43,
    /// Terminate an orphaned activation.
    RPC_TERMINATE_ORPHAN = 44,
    /// Allow an orphaned activation to continue executing.
    RPC_CONTINUE_ORPHAN = 45,
    /// Empty thread activation (No thread linked to it)
    NOT_SUPPORTED = 46,
    /// Remote node down or inaccessible.
    NODE_DOWN = 47,
    /// A signalled thread was not actually waiting.
    NOT_WAITING = 48,
    /// Some thread-oriented operation (semaphore_wait) timed out
    OPERATION_TIMED_OUT = 49,
    /// During a page fault, indicates that the page was rejected
    /// as a result of a signature check.
    CODESIGN_ERROR = 50,
    /// The requested property cannot be changed at this time.
    POLICY_STATIC = 51,
    /// The provided buffer is of insufficient size for the requested data.
    INSUFFICIENT_BUFFER_SIZE = 52,
    /// Denied by security policy
    DENIED = 53,
    /// The KC on which the function is operating is missing
    MISSING_KC = 54,
    /// The KC on which the function is operating is invalid
    INVALID_KC = 55,
    /// A search or query operation did not return a result
    NOT_FOUND = 56,
    _,
};

fn createThunks(macho_file: *MachO, sect_id: u8) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const gpa = macho_file.base.comp.gpa;
    const slice = macho_file.sections.slice();
    const header = &slice.items(.header)[sect_id];
    const thnks = &slice.items(.thunks)[sect_id];
    const atoms = slice.items(.atoms)[sect_id].items;
    assert(atoms.len > 0);

    for (atoms) |ref| {
        ref.getAtom(macho_file).?.value = @bitCast(@as(i64, -1));
    }

    var i: usize = 0;
    while (i < atoms.len) {
        const start = i;
        const start_atom = atoms[start].getAtom(macho_file).?;
        assert(start_atom.isAlive());
        start_atom.value = advanceSection(header, start_atom.size, start_atom.alignment);
        i += 1;

        while (i < atoms.len and
            header.size - start_atom.value < max_allowed_distance) : (i += 1)
        {
            const atom = atoms[i].getAtom(macho_file).?;
            assert(atom.isAlive());
            atom.value = advanceSection(header, atom.size, atom.alignment);
        }

        // Insert a thunk at the group end
        const thunk_index = try macho_file.addThunk();
        const thunk = macho_file.getThunk(thunk_index);
        thunk.out_n_sect = sect_id;
        try thnks.append(gpa, thunk_index);

        // Scan relocs in the group and create trampolines for any unreachable callsite
        try scanThunkRelocs(thunk_index, gpa, atoms[start..i], macho_file);
        thunk.value = advanceSection(header, thunk.size(), Thunk.alignment);

        log.debug("thunk({d}) : {f}", .{ thunk_index, thunk.fmt(macho_file) });
    }
}

/// The code of the `ZigObject` has its place in the file already. If the program is so large that some
/// of its calls may be out of reach, a thunk comes behind every `max_allowed_distance` of it, for
/// which the code behind it moves.
fn createZigThunks(macho_file: *MachO) !void {
    const zo = macho_file.getZigObject() orelse return;
    const sect_id = macho_file.zig_text_sect_index.?;
    const comp = macho_file.base.comp;
    const gpa = comp.gpa;

    // Not all sections have their final size yet: be generous. A superfluous thunk does not hurt.
    var span: u64 = 0;
    for (macho_file.sections.items(.header)) |header| {
        if (mem.startsWith(u8, header.segName(), "__TEXT")) span += header.size + macho_file.getSegmentAlignment();
    }
    // Three instructions each for the stub and its helper.
    span += macho_file.stubs.symbols.items.len * 24;
    span += macho_file.objc_stubs.size(macho_file);
    if (span + span / 2 < max_allowed_distance) return;

    var atoms: std.ArrayList(*Atom) = .empty;
    defer atoms.deinit(gpa);
    for (zo.getAtoms()) |atom_index| {
        const atom = zo.getAtom(atom_index) orelse continue;
        if (atom.isAlive() and atom.out_n_sect == sect_id) try atoms.append(gpa, atom);
    }
    if (atoms.items.len == 0) return;
    mem.sort(*Atom, atoms.items, {}, struct {
        fn lessThan(_: void, lhs: *Atom, rhs: *Atom) bool {
            return lhs.value < rhs.value;
        }
    }.lessThan);

    const Group = struct {
        /// The atoms of the group.
        start: usize,
        end: usize,
        thunk: Thunk.Index,
        /// How far the atoms move.
        shift: u64,
    };
    var groups: std.ArrayList(Group) = .empty;
    defer groups.deinit(gpa);

    const old_size = macho_file.sections.items(.header)[sect_id].size;
    const section_alignment = Atom.Alignment.fromLog2Units(@intCast(macho_file.sections.items(.header)[sect_id].@"align"));
    var shift: u64 = 0;
    var needed_size: u64 = 0;
    var start: usize = 0;
    while (start < atoms.items.len) {
        const group_start = atoms.items[start].value;
        var end = start + 1;
        while (end < atoms.items.len and
            atoms.items[end].value + atoms.items[end].size - group_start < max_allowed_distance) end += 1;

        const thunk_index = try macho_file.addThunk();
        try macho_file.sections.items(.thunks)[sect_id].append(gpa, thunk_index);
        const thunk = macho_file.getThunk(thunk_index);
        thunk.out_n_sect = sect_id;
        for (atoms.items[start..end]) |atom| {
            for (atom.getRelocs(macho_file)) |rel| {
                if (rel.type != .branch) continue;
                if (isNear(atom, rel, macho_file)) continue;
                try thunk.symbols.put(gpa, rel.getTargetSymbolRef(atom.*, macho_file), {});
            }
            atom.addExtra(.{ .thunk = thunk_index }, macho_file);
        }

        // Everything behind the last group is free.
        const code_end = if (end < atoms.items.len)
            atoms.items[end - 1].value + atoms.items[end - 1].size
        else
            old_size;
        thunk.value = Thunk.alignment.forward(code_end + shift);
        try groups.append(gpa, .{ .start = start, .end = end, .thunk = thunk_index, .shift = shift });
        log.debug("thunk({d}) : {f}", .{ thunk_index, thunk.fmt(macho_file) });

        needed_size = if (thunk.size() > 0) thunk.value + thunk.size() else code_end + shift;
        if (end < atoms.items.len) {
            const next = atoms.items[end].value;
            if (needed_size > next + shift) shift = section_alignment.forward(needed_size - next);
        }
        start = end;
    }

    if (needed_size > old_size) macho_file.growSection(sect_id, needed_size) catch |err|
        return comp.link_diags.fail("failed to make space for thunks: {t}", .{err});

    // From the last to the first, since they move towards the end.
    const file_offset = macho_file.sections.items(.header)[sect_id].offset;
    var i = groups.items.len;
    while (i > 0) {
        i -= 1;
        const group = groups.items[i];
        if (group.shift == 0) continue;
        const group_atoms = atoms.items[group.start..group.end];
        const last = group_atoms[group_atoms.len - 1];
        const from = file_offset + group_atoms[0].value;
        macho_file.moveTowardsEnd(from, from + group.shift, last.value + last.size - group_atoms[0].value) catch |err|
            return comp.link_diags.fail("failed to make space for thunks: {t}", .{err});
        for (group_atoms) |atom| atom.value += group.shift;
    }

    // `isNear` left enough room for the thunks between a call and its target, unless there is
    // something unusual, such as a single function with more than all other calls reach.
    for (groups.items) |group| {
        const thunk = macho_file.getThunk(group.thunk);
        for (atoms.items[group.start..group.end]) |atom| {
            for (atom.getRelocs(macho_file)) |rel| {
                if (rel.type != .branch) continue;
                const source = atom.value + rel.offset - atom.off;
                const target_ref = rel.getTargetSymbolRef(atom.*, macho_file);
                const reaches = if (thunk.symbols.getIndex(target_ref) != null)
                    thunk.value + thunk.size() - source <= max_distance
                else
                    isReachable(atom, rel, macho_file);
                if (!reaches) return comp.link_diags.fail(
                    "a call in {s} does not reach {s}: calls reach {d} MiB, the code has {d} MiB",
                    .{
                        atom.getName(macho_file),
                        target_ref.getSymbol(macho_file).?.getName(macho_file),
                        max_distance / (1024 * 1024),
                        needed_size / (1024 * 1024),
                    },
                );
            }
        }
    }
}

/// Whether the call reaches its target even if thunks come between them.
fn isNear(atom: *const Atom, rel: Relocation, macho_file: *MachO) bool {
    const target = rel.getTargetSymbol(atom.*, macho_file);
    if (target.getSectionFlags().stubs or target.getSectionFlags().objc_stubs) return false;
    const target_atom = target.getAtom(macho_file) orelse return false;
    if (target_atom.out_n_sect != atom.out_n_sect) return false;
    const source = atom.value + rel.offset - atom.off;
    const destination = target_atom.value + target.value;
    const distance = if (source < destination) destination - source else source - destination;
    return distance < max_allowed_distance;
}

/// Moves a part of the file. The two places may overlap.
fn moveTowardsEnd(self: *MachO, old_offset: u64, new_offset: u64, size: u64) !void {
    assert(new_offset >= old_offset);
    const comp = self.base.comp;
    const file = self.base.file.?;
    const buffer = try comp.gpa.alloc(u8, @intCast(@min(size, 1024 * 1024)));
    defer comp.gpa.free(buffer);
    var left = size;
    while (left > 0) {
        const chunk = buffer[0..@intCast(@min(left, buffer.len))];
        left -= chunk.len;
        const amt = try file.readPositionalAll(comp.io, chunk, old_offset + left);
        if (amt != chunk.len) return error.UnexpectedEndOfFile;
        try self.pwriteAll(chunk, new_offset + left);
    }
}

fn advanceSection(sect: *macho.section_64, adv_size: u64, alignment: Atom.Alignment) u64 {
    const offset = alignment.forward(sect.size);
    const padding = offset - sect.size;
    sect.size += padding + adv_size;
    sect.@"align" = @max(sect.@"align", alignment.toLog2Units());
    return offset;
}

fn scanThunkRelocs(thunk_index: Thunk.Index, gpa: Allocator, atoms: []const MachO.Ref, macho_file: *MachO) !void {
    const tracy = trace(@src());
    defer tracy.end();

    const thunk = macho_file.getThunk(thunk_index);

    for (atoms) |ref| {
        const atom = ref.getAtom(macho_file).?;
        log.debug("atom({d}) {s}", .{ atom.atom_index, atom.getName(macho_file) });
        for (atom.getRelocs(macho_file)) |rel| {
            if (rel.type != .branch) continue;
            if (isReachable(atom, rel, macho_file)) continue;
            try thunk.symbols.put(gpa, rel.getTargetSymbolRef(atom.*, macho_file), {});
        }
        atom.addExtra(.{ .thunk = thunk_index }, macho_file);
    }
}

fn isReachable(atom: *const Atom, rel: Relocation, macho_file: *MachO) bool {
    const target = rel.getTargetSymbol(atom.*, macho_file);
    if (target.getSectionFlags().stubs or target.getSectionFlags().objc_stubs) return false;
    if (atom.out_n_sect != target.getOutputSectionIndex(macho_file)) return false;
    const target_atom = target.getAtom(macho_file).?;
    if (target_atom.value == @as(u64, @bitCast(@as(i64, -1)))) return false;
    const saddr = @as(i64, @intCast(atom.getAddress(macho_file))) + @as(i64, @intCast(rel.offset - atom.off));
    const taddr: i64 = @intCast(rel.getTargetAddress(atom.*, macho_file));
    _ = math.cast(i28, taddr + rel.addend - saddr) orelse return false;
    return true;
}

pub fn pwriteAll(macho_file: *MachO, bytes: []const u8, offset: u64) error{AlreadyReported}!void {
    const comp = macho_file.base.comp;
    const io = comp.io;
    const diags = &comp.link_diags;
    macho_file.base.file.?.writePositionalAll(io, bytes, offset) catch |err|
        return diags.fail("failed to write: {t}", .{err});
}

pub fn setLength(macho_file: *MachO, length: u64) error{AlreadyReported}!void {
    const comp = macho_file.base.comp;
    const io = comp.io;
    const diags = &comp.link_diags;
    macho_file.base.file.?.setLength(io, length) catch |err|
        return diags.fail("failed to set file end pos: {t}", .{err});
}

pub fn cast(macho_file: *MachO, comptime T: type, x: anytype) error{AlreadyReported}!T {
    return std.math.cast(T, x) orelse {
        const comp = macho_file.base.comp;
        const diags = &comp.link_diags;
        return diags.fail("encountered {d}, overflowing {d}-bit value", .{ x, @bitSizeOf(T) });
    };
}

pub fn alignPow(macho_file: *MachO, x: u32) error{AlreadyReported}!u32 {
    const result, const ov = @shlWithOverflow(@as(u32, 1), try cast(macho_file, u5, x));
    if (ov != 0) {
        const comp = macho_file.base.comp;
        const diags = &comp.link_diags;
        return diags.fail("alignment overflow", .{});
    }
    return result;
}

pub fn needsEncryptionInfo(macho_file: *MachO) bool {
    const target = macho_file.getTarget();
    return switch (target.os.tag) {
        .ios,
        .tvos,
        .visionos,
        .watchos,
        => target.abi != .simulator,
        else => false,
    };
}

/// Branch instruction has 26 bits immediate but is 4 byte aligned.
const jump_bits = @bitSizeOf(i28);
const max_distance = (1 << (jump_bits - 1));

/// A branch will need an extender if its target is larger than
/// `2^(jump_bits - 1) - margin` where margin is some arbitrary number.
/// mold uses 5MiB margin, while ld64 uses 4MiB margin. We will follow mold
/// and assume margin to be 5MiB.
const max_allowed_distance = max_distance - 0x500_000;

const MachO = @This();
const build_options = @import("build_options");
const builtin = @import("builtin");

const std = @import("std");
const Io = std.Io;
const assert = std.safety.assert;
const fs = std.fs;
const log = std.log.scoped(.link);
const state_log = std.log.scoped(.link_state);
const macho = std.macho;
const math = std.math;
const mem = std.mem;
const meta = std.meta;
const Writer = std.Io.Writer;
const AtomicBool = std.atomic.Value(bool);
const Cache = std.Build.Cache;
const Hash = std.hash.Wyhash;
const Md5 = std.crypto.hash.Md5;
const Allocator = std.mem.Allocator;

const aarch64 = codegen.aarch64.encoding;
const bind = @import("MachO/dyld_info/bind.sig");
const calcUuid = @import("MachO/uuid.sig").calcUuid;
const codegen = @import("../codegen.sig");
const dead_strip = @import("MachO/dead_strip.sig");
const eh_frame = @import("MachO/eh_frame.sig");
const fat = @import("MachO/fat.sig");
const link = @import("../link.sig");
const ignored_options = @import("ignored_options.sig");
const auto_link = @import("MachO/linker_options.sig");
const load_commands = @import("MachO/load_commands.sig");
const map = @import("MachO/map.sig");
const relocatable = @import("MachO/relocatable.sig");
const tapi = @import("tapi.sig");
const target_util = @import("../target.sig");
const trace = @import("../tracy.sig").trace;
const synthetic = @import("MachO/synthetic.sig");

const Alignment = Atom.Alignment;
const Archive = @import("MachO/Archive.sig");
const Bind = bind.Bind;
const CodeSignature = @import("MachO/CodeSignature.sig");
const Compilation = @import("../Compilation.sig");
const DataInCode = synthetic.DataInCode;
const Directory = Cache.Directory;
const Dylib = @import("MachO/Dylib.sig");
const Options = @import("MachO/options.sig").Options;
const Chained = @import("MachO/dyld_info/Chained.sig");
const ExportTrie = @import("MachO/dyld_info/Trie.sig");
const Path = Cache.Path;
const File = @import("MachO/file.sig").File;
const GotSection = synthetic.GotSection;
const Indsymtab = synthetic.Indsymtab;
const InternalObject = @import("MachO/InternalObject.sig");
const ObjcStubsSection = synthetic.ObjcStubsSection;
const Object = @import("MachO/Object.sig");
const LazyBind = bind.LazyBind;
const LaSymbolPtrSection = synthetic.LaSymbolPtrSection;
const Zcu = @import("../Zcu.sig");
const InternPool = @import("../InternPool.sig");
const Rebase = @import("MachO/dyld_info/Rebase.sig");
const StringTable = @import("StringTable.sig");
const StubsSection = synthetic.StubsSection;
const StubsHelperSection = synthetic.StubsHelperSection;
const Symbol = @import("MachO/Symbol.sig");
const Thunk = @import("MachO/Thunk.sig");
const TlvPtrSection = synthetic.TlvPtrSection;
const Value = @import("../Value.sig");
const UnwindInfo = @import("MachO/UnwindInfo.sig");
const WeakBind = bind.WeakBind;
const ZigObject = @import("MachO/ZigObject.sig");

test {
    _ = @import("MachO/section_spec.sig");
    _ = @import("MachO/dyld_info/Rebase.sig");
    _ = @import("MachO/dyld_info/Chained.sig");
    _ = @import("MachO/dyld_info/Trie.sig");
    _ = @import("MachO/dyld_info/bind.sig");
    _ = @import("MachO/zig_unwind.sig");
    _ = @import("MachO/options.sig");
    _ = @import("MachO/fat.sig");
    _ = @import("MachO/ld_symbols.sig");
    _ = @import("MachO/linker_options.sig");
    _ = @import("MachO/eh_frame.sig");
    _ = InternalObject;
    _ = LiteralPool;
    _ = @import("tapi.sig");
}
