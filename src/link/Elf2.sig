const Elf = @This();

const std = @import("std");
const Io = std.Io;
const assert = std.safety.assert;
const log = std.log.scoped(.link);

const codegen = @import("../codegen.sig");
const arm_attributes = @import("../codegen/arm/attributes.sig");
const Archives = @import("Elf2/Archives.sig");
const Libraries = @import("Elf2/Libraries.sig");
const gnu_hash = @import("Elf2/gnu_hash.sig");
const Options = @import("Elf2/Options.sig");
const rewrite = @import("Elf2/rewrite.sig");
const unwind = @import("Elf2/unwind.sig");
const finish = @import("Elf/finish.sig");
const segments = @import("Elf/segments.sig");
const Compilation = @import("../Compilation.sig");
const Dwarf = @import("Dwarf2.sig");
const InternPool = @import("../InternPool.sig");
const link = @import("../link.sig");
const MappedFile = link.MappedFile;
const target_util = @import("../target.sig");
const tracy = @import("../tracy.sig");
const Type = @import("../Type.sig");
const Value = @import("../Value.sig");
const Zcu = @import("../Zcu.sig");
const Alignment = MappedFile.Alignment;

base: link.File,
options: link.File.OpenOptions,
opts: Options,
archives: Archives,
libraries: Libraries,
mf: MappedFile,

/// These fields could simply be read from the ehdr node when needed, but it turns out that they are
/// accessed frequently enough that we see measurable performance gains from caching them here.
ehdr_fields: struct {
    class: std.elf.CLASS,
    type: EhdrType,
    machine: EhdrMachine,
},

ni: struct {
    elf: MappedFile.Node.Index,
    ehdr: MappedFile.Node.Index,
    shdr: MappedFile.Node.Index,
    rodata: MappedFile.Node.Index,
    phdr: MappedFile.Node.Index,
    text: MappedFile.Node.Index,
    data: MappedFile.Node.Index,
    data_rel_ro: MappedFile.Node.Index,
    tls: MappedFile.Node.Index.Optional,
    gnu_eh_frame: MappedFile.Node.Index.Optional,
},
/// The program headers that `finishPhdrs` fills in.
extra_phdrs: struct { start: u32, len: u32 },
/// `.UNDEF` without `--build-id`.
build_id_shndx: Section.Index,
/// Set once our own debug information has begun.
after_prelink: bool,
archive: ?Archive,
nodes: std.MultiArrayList(Node),
/// Does not contain an item for `SHN_UNDEF`.
shdrs: std.ArrayList(Section),
phdrs: []MappedFile.Node.Index.Optional,
shndx: struct {
    got: Section.Index,
    /// Always `.UNDEF` on some targets (e.g. SPARC).
    got_plt: Section.Index,
    plt: Section.Index,
    /// Only created for x86 targets; `.UNDEF` everywhere else.
    plt_sec: Section.Index,
    dynsym: Section.Index,
    dynstr: Section.Index,
    dynamic: Section.Index,
    hash: Section.Index,
    tdata: Section.Index,
    rela_dyn: Section.Index,
    rela_plt: Section.Index,
    gnu_version: Section.Index,
    gnu_version_d: Section.Index,
    gnu_version_r: Section.Index,
    debug_abbrev: Section.Index,
    debug_addr: Section.Index,
    eh_frame_hdr: Section.Index,
    eh_frame: Section.Index,
    debug_frame: Section.Index,
    debug_info: Section.Index,
    debug_line: Section.Index,
    debug_rnglists: Section.Index,
    debug_str_offsets: Section.Index,
    bss: Section.Index,
    tbss: Section.Index,
    // These sections are created only as needed, and are initially `.UNDEF`.
    init_array: Section.Index,
    fini_array: Section.Index,
    preinit_array: Section.Index,
    symtab_shndx: Section.Index,
},
dynamic: struct {
    flags: u32,
    flags_1: u32,
    rpath: Section.Merge.Entry.Ref(.dynstr),
    soname: Section.Merge.Entry.Ref(.dynstr),
},
symtab: std.ArrayList(Symbol),
globals: std.ArrayList(Symbol.Global),
/// Accessed with `Symbol.Global.VersionedName.Adapter`. Items map 1--1 to `globals`.
globals_by_name: std.array_hash_map.Custom(void, void, void, true),
/// Accessed with `Symbol.Global.DefaultVersionAdapter`.
default_version_globals: std.array_hash_map.Custom(Symbol.Global.Index, void, void, true),
/// Set of all strong undef globals which we have also not yet seen defined in any input DSO. We
/// maintain this set to allow efficient reporting of "undefined global symbol" errors.
unknown_globals: std.array_hash_map.Auto(Symbol.Global.Index, void),
/// Key is a global which has multiple definitions, one an actual definition for that global, and
/// the other because it is an alias for another global (see `Symbol.Global.Index.resolveAlias`).
defined_alias_globals: std.array_hash_map.Auto(Symbol.Global.Index, void),
/// Key is an undef global for which we have created a "copy relocation" (`R_*_COPY`).
///
/// These globals are **not** in `bss_globals`, even though the copies are placed in `.bss`.
copied_globals: std.array_hash_map.Auto(Symbol.Global.Index, struct {
    /// The index of this global's runtime relocation in `.rela.dyn`.
    rela_index: Section.RelaIndex,
    bss_offset: u64,
    bss_size: u64,
}),
/// These globals are also in `bss_globals`.
common_globals: std.array_hash_map.Auto(Symbol.Global.Index, struct {
    size: u64,
    @"align": Alignment,
}),
/// When rearranging entries in the dynamic symbol table, we need to map a dynamic symbol index to
/// the corresponding `Symbol.Global.Index` which "owns" that dynsym entry. Usually this is usually
/// by simply looking up the dynamic symbol's name in `globals_by_name`, but versioned symbols may
/// have different names in the dynamic symbol table than the normal symbol table. If they do, they
/// are added to this map, which is checked in `Elf.globalByDynsym` before doing the aforementioned
/// name lookup.
///
/// Key is index into `.dynsym`.
versioned_dynsym_owners: std.array_hash_map.Auto(u32, Symbol.Global.Index),
/// Accessed with `VerdefAdapter`. Entries in `.gnu.version_d` are contiguous verdef/verdaux pairs
/// (see `VerdefEntry`), and the "base" version is not in this map, so a given `index` in this map
/// refers to the version defined at offset `(index + 1) * @sizeOf(VerdefEntry)` into the section.
verdef: std.array_hash_map.Custom(void, void, void, true),
/// Accessed with `VerneedAdapter`. Entries in `.gnu.version_r` are either `std.elf.Verneed` or
/// `std.elf.Vernaux`---these types are the same size, and the entry at a given `index` in this map
/// refers to the verneed/vernaux at offset `index * @sizeOf(VerneedEntry)`. The stored key
/// indicates whether the entry is a verneed or a vernaux.
verneed: std.array_hash_map.Custom(VerneedAdapter.StoredKey, void, void, true),
/// Index into `Elf.verneed` of the last entry which represented a file. Tracked so that new files
/// can be added to the linked list in the verneed section.
last_verneed_file_index: usize,
/// The next unused symbol version ID, referenced by entries in the `.gnu.version` section and
/// defined by entries in the `.gnu.version_d` and `.gnu.version_r` sections. Initially 2, because
/// 0 and 1 are reserved. When `verdefId` or `verneedId` adds a new version, they will assign it
/// the ID stored here (and increment this field).
///
/// Note that documentation and ELF headers call these "version indices" rather than "version IDs",
/// but that's a misnomer: they are opaque IDs with no requirement to be contiguous or to be defined
/// in order. That said, dynamic linker implementations may internally create a version lookup table
/// indexed by the ID, so for efficiency it's good to keep them dense.
next_version_id: u16,
/// See the definition of `DsoGlobals`.
dso_globals: DsoGlobals,

/// Indicates that the address of the `.bss` section needs to be updated.
///
/// Equivalent to a `PROGBITS` section's `MappedFile.Node` being marked as "moved".
bss_moved: bool,
/// The head of a linked list of relocations targeting a section. This is stored out-of-line because
/// it only applies to input `SHT.NOBITS` and a few other fixed sections.
section_first_target_reloc: std.array_hash_map.Auto(Section.Index, Reloc.Index),

/// Arena-allocated.
init_array_priorities: *InitFiniPriorities,
/// Arena-allocated.
fini_array_priorities: *InitFiniPriorities,

/// Indices map 1--1 to indices into the actual `.got` section.
///
/// Value is the output relocation in `.rela.dyn` for the GOT entry.
got: std.array_hash_map.Auto(GotKey, Section.RelaIndex.Optional),
/// Key is a global with a PLT entry.
///
/// Indices map 1--1 to indices into the actual `.got.plt` section. These also equal indices into
/// the relocations in `.rela.plt`, because every PLT entry has one output relocation (if a runtime
/// relocation is no longer necessary, then neither is the corresponding PLT entry!).
///
/// PLT entries in this map may be "dead", meaning the PLT entry has been deemed unnecessary so is
/// available for reuse---see `Elf.pltEntryIsDead`. Such entries must not be targeted by relocs.
plt: std.array_hash_map.Auto(Symbol.Global.Index, void),
/// The `.plt` section contains zero or more symbol relocations starting at this index.
plt_first_reloc: Reloc.Index,
/// The `.eh_frame_hdr` section contains zero or more symbol relocations starting at this index.
eh_frame_hdr_first_reloc: Reloc.Index,
/// ARM: whether `.ARM.exidx` and `.ARM.extab` are kept, see `finishArmUnwind`.
arm_unwinds: bool,
/// The program header for the former.
arm_exidx_phndx: u32,

/// The shared libraries. True for those that are needed even if no symbol comes from them.
needed: std.array_hash_map.Auto(Section.Merge.Entry.Ref(.dynstr), bool),
inputs: std.ArrayList(Input),
input_pending_index: u32,
input_sections: std.ArrayList(Input.Section),
input_section_pending_index: u32,
/// The names of `input_sections`, with a zero after each.
input_section_names: std.ArrayList(u8),
/// For `--emit-relocs`: how the inputs call the types of `relocs`, or `Reloc.no_raw_type`.
raw_reloc_types: std.ArrayList(u32),
/// For `--emit-relocs`: the numbers of the symbols that sections have for it.
section_symbols: std.array_hash_map.Auto(Section.Index, Symbol.Id),
/// What `removeSymbols` made of the numbers in `.symtab`, if it did anything.
symbol_numbers: []u32,
/// The symbols that nothing needs any more, see `removeUnused`.
removed_globals: std.ArrayList(Symbol.Global.Index),
merge_sections: std.array_hash_map.Custom(Section.Merge.Key, Section.Merge, void, true),
zav_ranges: std.EnumArray(Zav.Range.Key, std.array_hash_map.Custom(void, Zav.Range, void, true)),
/// SPARC has some weird relocations which involve setting some bits to fixed constant values. When
/// we encounter such a relocation, we queue the action here, and apply them during `idle`.
one_shot_fixups: std.ArrayList(struct {
    node: MappedFile.Node.Index,
    offset: u64,
    /// The syntax in these tag names matches the syntax used in `SymbolReloc.Type.Simple.dest`.
    action: enum {
        @"32[12:10] = 0b000",
        @"32[12:10] = 0b111",
        @"32[12:12] = 0b0",
    },
}),
navs: std.array_hash_map.Auto(InternPool.Nav.Index, Zav),
uavs: std.array_hash_map.Auto(InternPool.Index, Zav),
lazy: std.EnumArray(link.File.LazySymbol.Kind, struct {
    map: std.array_hash_map.Auto(InternPool.Index, Zav),
    pending_index: u32,
}),
pending_uavs: std.ArrayList(Node.UavMapIndex),
relocs: std.ArrayList(Reloc),
got_relocs: std.array_hash_map.Auto(Reloc.Index, void),
/// MIPS, 32 bits: `_gp_disp`, which stands for the distance to `_gp`. `.null` in object files.
mips_gp_disp: Symbol.Id,
/// `_GLOBAL_OFFSET_TABLE_`, or null in object files. Relocations of the 68000 family treat it apart.
got_symbol: Symbol.Id,
/// Set of relocations which must be re-applied if the size of the TLS segment changes.
tls_size_relocs: std.array_hash_map.Auto(Reloc.Index, void),
/// Index matches the index into `shdrs`. Like `shdrs`, this map excludes `SHN_UNDEF`.
section_by_name: std.array_hash_map.Auto(Section.Merge.Entry.Ref(.shstrtab), void),
/// Key is a global symbol which has been moved to a new index in the symbol table. Any relocation
/// entries which target that symbol must be updated to reference the correct symbol index.
///
/// * In an `ET_REL`, this means the index in `.symtab` has changed.
/// * In a DSO (or static PIE), this means the index in `.dynsym` has changed.
/// * Otherwise this is always empty.
changed_symtab_index: std.array_hash_map.Auto(Symbol.Global.Index, void),
/// Counts how many relocations are currently in `.rela.dyn` which would require a `DT.TEXTREL`
/// entry in the `.dynamic` section. This allows adding `DT.TEXTREL` to the output `.dynamic`
/// section in `flush` only when it is actually necessary. See also `nodeAllowsDynamicReloc`.
textrel_count: u32,
entry_gsi: Symbol.Global.Index.Optional,
linker_symbols: std.ArrayList(LinkerSymbol),

dwarf: Dwarf,
debug_abbrev_first_target_reloc: Reloc.Index,
debug_addr_first_target_reloc: Reloc.Index,
debug_addr_relocs: std.ArrayList(Reloc.Index),
debug_frame_cie_first_target_reloc: Reloc.Index,
debug_info_header_first_reloc: Reloc.Index,
debug_line_header_first_target_reloc: Reloc.Index,
debug_line_header_first_reloc: Reloc.Index,
debug_line_str_msi: Section.Merge.Index,
debug_rnglists_header_first_target_reloc: Reloc.Index,
debug_rnglists_compile_unit_relocs: std.ArrayList(Reloc.Index),
debug_str_msi: Section.Merge.Index,
debug_str_offsets_first_target_reloc: Reloc.Index,
debug_str_offsets_relocs: std.ArrayList(Reloc.Index),
debug_consts: std.array_hash_map.Auto(link.ConstPool.Index, DebugConst),
debug_globals: std.ArrayList(DebugGlobal),
debug_funcs: std.ArrayList(DebugFunc),
debug_decls: std.array_hash_map.Auto(Dwarf.Decl.Index, DebugDecl),

overflowed_reloc_count: u32,
misaligned_reloc_count: u32,
illegal_dynamic_type_reloc_count: u32,
illegal_dynamic_section_reloc_count: u32,

const_prog_node: std.Progress.Node,
input_prog_node: std.Progress.Node,

const Error = link.Error || error{MappedFileIo};

const Node = union(enum) {
    deleted,

    /// Only used when emitting a static library.
    ///
    /// Contains a header node which is an `.archive_header`.
    ///
    /// Contains the following footer nodes:
    /// * One `.archive_input_member` for each external input in the archive
    /// * One `.archive_elf_member_header` containing the `ar_hdr` for the ZCU
    /// * One `.elf` containing the ZCU's actual ELF object
    ///
    /// Padding between the headers and footers is absorbed into the "//" member (whose actual
    /// content is in the `.archive_header` node).
    archive,
    /// Only used when emitting a static library.
    ///
    /// Contains the archive magic (`ARMAG`), as well as the `ar_hdr` and content for the long file
    /// name string table member ("//").
    archive_header,
    /// Only used when emitting a static library.
    ///
    /// Contains the `ar_hdr` and content for one non-ZCU archive member (external link input). Also
    /// includes the single byte '\n' padding at the end of this archive member, if necessary.
    archive_input_member: Input.Index,
    /// Only used when emitting a static library.
    ///
    /// Contains the `ar_hdr` for the `.elf` node.
    archive_elf_member_header,

    elf,
    ehdr,
    shdr,
    segment: u32,
    well_known_section: Section.Index,
    /// The section '.plt' may contain relocations via `elf.plt_first_reloc`.
    custom_section: Section.Index,
    /// May contain relocations.
    input_section: Input.Section.Index,
    merge_section: Section.Merge.Index,
    compile_unit_range: Zav.Range.Index(.compile_unit_ranges),
    zav_range_end,
    /// May contain relocations.
    nav: NavMapIndex,
    /// May contain relocations.
    uav: UavMapIndex,
    /// May contain relocations.
    lazy_code: LazyMapRef.Index(.code),
    /// May contain relocations.
    lazy_const_data: LazyMapRef.Index(.const_data),

    debug_abbrev,
    debug_addr,
    eh_frame_cie,
    eh_frame_fde: Dwarf.Func.Index,
    eh_frame_footer,
    debug_frame_cie,
    debug_frame_fde: Dwarf.Func.Index,
    debug_info_header,
    debug_info_module: Dwarf.Module.Index,
    debug_info_module_header: Dwarf.Module.Index,
    debug_info_qualified_type: Dwarf.QualifiedType.Index,
    debug_info_const: link.ConstPool.Index,
    debug_info_global: Dwarf.Global.Index,
    debug_info_func: Dwarf.Func.Index,
    debug_info_decl: Dwarf.Decl.Index,
    debug_info_footer,
    debug_line_header,
    debug_line_func: Dwarf.Func.Index,
    debug_rnglists_header,
    debug_rnglists_compile_unit,
    debug_rnglists_module: Dwarf.Module.Index,
    debug_str_offsets,

    const NavMapIndex = enum(u32) {
        _,

        fn nav(nmi: NavMapIndex, elf: *const Elf) InternPool.Nav.Index {
            return elf.navs.keys()[@backingInt(nmi)];
        }

        fn zav(nmi: NavMapIndex, elf: *const Elf) *Zav {
            return &elf.navs.values()[@backingInt(nmi)];
        }
    };

    const UavMapIndex = enum(u32) {
        _,

        fn value(umi: UavMapIndex, elf: *const Elf) InternPool.Index {
            return elf.uavs.keys()[@backingInt(umi)];
        }

        fn zav(umi: UavMapIndex, elf: *const Elf) *Zav {
            return &elf.uavs.values()[@backingInt(umi)];
        }
    };

    const LazyMapRef = struct {
        kind: link.File.LazySymbol.Kind,
        index: u32,

        fn Index(comptime kind: link.File.LazySymbol.Kind) type {
            return enum(u32) {
                _,

                fn ref(lmi: @This()) LazyMapRef {
                    return .{ .kind = kind, .index = @backingInt(lmi) };
                }

                fn lazySymbol(lmi: @This(), elf: *const Elf) link.File.LazySymbol {
                    return lmi.ref().lazySymbol(elf);
                }

                fn zav(lmi: @This(), elf: *const Elf) *Zav {
                    return lmi.ref().zav(elf);
                }
            };
        }

        fn lazySymbol(lmr: LazyMapRef, elf: *const Elf) link.File.LazySymbol {
            return .{ .kind = lmr.kind, .ty = elf.lazy.getPtrConst(lmr.kind).map.keys()[lmr.index] };
        }

        fn zav(lmr: LazyMapRef, elf: *const Elf) *Zav {
            return &elf.lazy.getPtrConst(lmr.kind).map.values()[lmr.index];
        }
    };

    comptime {
        if (!std.debug.runtime_safety) assert(@sizeOf(Node) == 8);
    }

    /// In this linker implementation, `link.File.AtomId` is a type-erased `MappedFile.Node.Index`.
    fn toAtom(ni: MappedFile.Node.Index) link.File.AtomId {
        return @bitCast(ni);
    }
    /// In this linker implementation, `link.File.AtomId` is a type-erased `MappedFile.Node.Index`.
    fn fromAtom(atom: link.File.AtomId) MappedFile.Node.Index {
        return @bitCast(atom);
    }

    fn fmtDebug(ni: MappedFile.Node.Index, elf: *const Elf) FormatDebug {
        return .{ .ni = ni, .elf = elf };
    }
    const FormatDebug = struct {
        ni: MappedFile.Node.Index,
        elf: *const Elf,
        pub fn format(ctx: FormatDebug, w: *Io.Writer) Io.Writer.Error!void {
            const elf = ctx.elf;
            const node = elf.getNode(ctx.ni);
            try w.writeAll(@tagName(node));
            try w.writeByte('(');
            switch (node) {
                .deleted,
                .archive,
                .archive_header,
                .archive_elf_member_header,
                .elf,
                .ehdr,
                .shdr,
                .zav_range_end,
                .debug_abbrev,
                .debug_addr,
                .eh_frame_cie,
                .eh_frame_footer,
                .debug_frame_cie,
                .debug_info_header,
                .debug_info_footer,
                .debug_line_header,
                .debug_rnglists_header,
                .debug_rnglists_compile_unit,
                .debug_str_offsets,
                => |no_payload| no_payload,

                .archive_input_member => |ii| {
                    const input = ii.ptr(elf);
                    try w.print("\"{f}{f}\"", .{
                        input.path.fmtEscapeString(),
                        fmtMemberString(input.member),
                    });
                },
                .segment => |phndx| switch (elf.phdrSlice()) {
                    inline else => |phdr| {
                        const ph = &phdr[phndx];
                        const pt = elf.targetLoad(&ph.type);
                        if (std.enums.tagName(std.elf.PT, pt)) |pt_name|
                            try w.writeAll(pt_name)
                        else inline for (@typeInfo(std.elf.PT).@"enum".decl_names) |decl_name| {
                            const decl_val = @field(std.elf.PT, decl_name);
                            if (@TypeOf(decl_val) != std.elf.PT) continue;
                            if (pt == @field(std.elf.PT, decl_name)) break try w.writeAll(decl_name);
                        } else try w.print("0x{x}", .{pt});
                        try w.writeAll(", ");
                        const pf = elf.targetLoad(&ph.flags);
                        if (pf.R) try w.writeByte('R');
                        if (pf.W) try w.writeByte('W');
                        if (pf.X) try w.writeByte('X');
                    },
                },
                .well_known_section, .custom_section => |shndx| try w.print("{q}", .{
                    shndx.name(elf).slice(elf),
                }),
                .input_section => |isi| {
                    const section = isi.ptr(elf);
                    const input = section.input.ptr(elf);
                    try w.print("\"{f}{f}\", {q}", .{
                        input.path.fmtEscapeString(),
                        fmtMemberString(input.member),
                        elf.getNodeShndx(section.node).name(elf).slice(elf),
                    });
                },
                .merge_section => |msi| {
                    const key = msi.key(elf);
                    try w.print("{}, {d}, {q}", .{
                        key.kind,
                        key.entrySize(),
                        msi.shndx(elf).name(elf).slice(elf),
                    });
                },
                inline .compile_unit_range => |zri| try w.print("{q}", .{
                    zri.shndx(elf).name(elf).slice(elf),
                }),
                .nav => |nmi| {
                    const ip = &elf.base.comp.zcu.?.intern_pool;
                    try w.print("{qf}", .{ip.getNav(nmi.nav(elf)).fqn.fmt(ip)});
                },
                .uav => |umi| {
                    const zcu = elf.base.comp.zcu.?;
                    const val: Value = .fromInterned(umi.value(elf));
                    try w.print("{f}, {f}", .{ val.typeOf(zcu).fmt(zcu), val.fmtValue(zcu) });
                },
                inline .lazy_code, .lazy_const_data => |lmi| try w.print("{f}", .{
                    Type.fromInterned(lmi.lazySymbol(elf).ty).fmt(elf.base.comp.zcu.?),
                }),
                .debug_info_module,
                .debug_info_module_header,
                .debug_rnglists_module,
                => |mi| try w.print("{q}", .{mi.zigModule(&elf.dwarf).fully_qualified_name}),
                .debug_info_qualified_type => |qti| {
                    const key = qti.key(&elf.dwarf);
                    const qt = qti.ptr(&elf.dwarf);
                    if (key.@"align".toByteUnits()) |a| try w.print("align({d}) ", .{a});
                    if (key.@"const") try w.writeAll("const ");
                    if (key.@"volatile") try w.writeAll("volatile ");
                    try w.print("{f}", .{Type.fromInterned(qt.type).fmt(elf.base.comp.zcu.?)});
                },
                .debug_info_const => |cpi| switch (cpi.val(&elf.dwarf.const_pool)) {
                    .generic_poison_type => try w.writeAll("anytype"),
                    else => |val| try w.print("{f}", .{
                        Value.fromInterned(val).fmtValue(elf.base.comp.zcu.?),
                    }),
                },
                .debug_info_global => |gi| {
                    const ip = &elf.base.comp.zcu.?.intern_pool;
                    try w.print("{qf}", .{ip.getNav(gi.nav(&elf.dwarf)).fqn.fmt(ip)});
                },
                .eh_frame_fde, .debug_frame_fde, .debug_info_func, .debug_line_func => |fi| {
                    const ip = &elf.base.comp.zcu.?.intern_pool;
                    try w.print("{qf}", .{ip.getNav(fi.nav(&elf.dwarf)).fqn.fmt(ip)});
                },
                .debug_info_decl => |di| {
                    const comp = elf.base.comp;
                    const zcu = comp.zcu.?;
                    const ip = &zcu.intern_pool;
                    const src_inst = di.srcInst(&elf.dwarf);
                    const path = zcu.fileByIndex(src_inst.resolveFile(ip)).path;
                    try w.print("{f}, ", .{path.fmt(comp)});
                    if (src_inst.resolve(ip)) |inst| {
                        try w.print("%{d}", .{inst});
                    } else {
                        try w.writeAll("lost");
                    }
                },
            }
            try w.writeByte(')');
        }
    };
};

const InitFiniPriorities = struct {
    all: [1 << 16]MappedFile.Node.Index.Optional,
    /// Indexed by `priority >> 8`; holds the last non-`.none` element of `all[priority..][0..256]`.
    ///
    /// This avoids large 65k-element iterations to find the right place to insert a node.
    last_in_chunk: [256]MappedFile.Node.Index.Optional,

    fn create(arena: std.mem.Allocator) std.mem.Allocator.Error!*InitFiniPriorities {
        const ptr = try arena.create(InitFiniPriorities);
        @memset(&ptr.all, .none);
        @memset(&ptr.last_in_chunk, .none);
        return ptr;
    }
};

const Input = struct {
    path: std.Build.Cache.Path,
    member: ?[]const u8,
    extra: union {
        /// Active for static libraries.
        node: MappedFile.Node.Index,
        /// Active otherwise.
        file_symbol: Symbol.LocalIndex,
    },

    const Index = enum(u32) {
        _,

        fn ptr(ii: Index, elf: *const Elf) *Input {
            return &elf.inputs.items[@backingInt(ii)];
        }
    };

    fn flush(input: *const Input, elf: *Elf) Error!void {
        const comp = elf.base.comp;
        const io = comp.io;
        const diags = &comp.link_diags;
        const path = input.path;
        const file = path.root_dir.handle.openFile(io, path.sub_path, .{}) catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| return diags.fail("failed to open input file \"{f}\": {t}", .{
                path.fmtEscapeString(), e,
            }),
        };
        defer file.close(io);

        const slice = input.extra.node.slice(&elf.mf);

        const member_ar_hdr: *const std.elf.ar_hdr = @ptrCast(slice[0..@sizeOf(std.elf.ar_hdr)]);
        const input_size: u32 = member_ar_hdr.size() catch |err| switch (err) {
            // We wrote the `ar_hdr` ourselves (in `loadObject`), so it is definitely valid.
            error.Overflow, error.InvalidCharacter => unreachable,
        };

        switch (slice.len - @sizeOf(std.elf.ar_hdr) - input_size) {
            0 => {},
            1 => {
                // Alignment added one padding byte, which the format requires to have value '\n'.
                slice[slice.len - 1] = '\n';
            },
            else => unreachable, // node size should agree with the value we wrote into `ar_hdr.ar_size`
        }

        var fr = file.reader(io, &.{});
        var w: Io.Writer = .fixed(slice[@sizeOf(std.elf.ar_hdr)..]);
        const n_bytes_read = w.sendFileAll(&fr, .limited(input_size)) catch |err| switch (err) {
            error.ReadFailed => return diags.fail("failed to read input \"{f}{f}\": {t}", .{
                path.fmtEscapeString(),
                fmtMemberString(input.member),
                fr.err.?,
            }),
            error.WriteFailed => unreachable, // `.limited(input_size)` prevents us writing too many bytes
        };
        if (n_bytes_read != input_size) {
            return diags.fail("failed to load input \"{f}{f}\": file truncated during compilation", .{
                path.fmtEscapeString(),
                fmtMemberString(input.member),
            });
        }
    }

    const Section = struct {
        input: Input.Index,
        file_location: MappedFile.Node.FileLocation,
        vaddr: u64,
        size: u64,
        compression: Compression,
        /// The node corresponding to this input section.
        node: MappedFile.Node.Index,
        /// The head of a linked list of symbols in this input section.
        first_symbol: Symbol.Id,
        /// The head of a linked list of relocations targeting this input section.
        first_target_reloc: Reloc.Index,
        /// The start index of the contiguous sequence of relocations in this input section.
        first_reloc: Reloc.Index,
        /// Where in `input_section_names` the name is.
        name: u32,
        flags: bitpack struct(u8) {
            /// Part of the program even if nothing refers to it.
            keep: bool,
            /// `SHT.NOBITS`: the file with the input has no contents for it.
            zero: bool = false,
            /// It is in the program no more, see `removeUnused`.
            removed: bool = false,
            _: u5 = 0,
        },
        /// Of the code before relocations change it, if identical functions are to share it.
        hash: [2]u64 = @splat(0),

        const Compression = enum { none, zlib, zstd };

        const Index = enum(u32) {
            _,

            fn ptr(isi: Input.Section.Index, elf: *const Elf) *Input.Section {
                return &elf.input_sections.items[@backingInt(isi)];
            }
        };

        fn sectionName(section: *const Input.Section, elf: *const Elf) []const u8 {
            return std.mem.sliceTo(elf.input_section_names.items[section.name..], 0);
        }

        /// Whether a section with this name is part of the program even if nothing refers to it.
        fn isKept(name: []const u8, shf: std.elf.SHF) bool {
            if (!shf.ALLOC or shf.OS.GNU.RETAIN) return true;
            for ([_][]const u8{ ".init", ".fini", ".preinit_array", ".ctors", ".dtors", ".jcr", ".note", ".openbsd." }) |start| {
                if (std.mem.startsWith(u8, name, start)) return true;
            }
            // A program finds these with `__start_` and `__stop_`.
            return isCIdentifier(name) or std.mem.eql(u8, name, ".eh_frame");
        }

        fn flush(section: *Input.Section, elf: *Elf) Error!void {
            if (section.flags.zero) @memset(section.node.slice(&elf.mf)[0..@intCast(section.size)], 0);
            if (section.file_location.size == 0) return;

            const comp = elf.base.comp;
            const io = comp.io;
            const gpa = comp.gpa;
            const diags = &comp.link_diags;
            const input = section.input.ptr(elf);
            const shndx = elf.getNodeShndx(section.node);

            const file = input.path.root_dir.handle.openFile(
                io,
                input.path.sub_path,
                .{},
            ) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => |e| return diags.fail("failed to open input file \"{f}\": {t}", .{
                    input.path.fmtEscapeString(), e,
                }),
            };
            defer file.close(io);

            var fr = file.reader(io, &.{});
            fr.seekTo(section.file_location.offset) catch |err| switch (err) {
                error.Canceled => |e| return e,
                else => |e| return diags.fail(
                    "failed to read input section {q} from \"{f}{f}\": {t}",
                    .{
                        shndx.name(elf).slice(elf),
                        input.path.fmtEscapeString(),
                        fmtMemberString(input.member),
                        e,
                    },
                ),
            };

            var nw: MappedFile.Node.Writer = undefined;
            section.node.writer(gpa, &elf.mf, &nw);
            defer nw.deinit();
            stream(
                elf,
                input,
                section.compression,
                &fr,
                section.file_location.size,
                shndx,
                &nw.interface,
                section.size,
            ) catch |err| switch (err) {
                error.ReadFailed => return diags.fail(
                    "failed to read input section {q} from \"{f}{f}\": {t}",
                    .{
                        shndx.name(elf).slice(elf),
                        input.path.fmtEscapeString(),
                        fmtMemberString(input.member),
                        fr.err.?,
                    },
                ),
                error.WriteFailed => return nw.err.?,
                else => |e| return e,
            };
            if (elf.foldsIdentical() and shndx.flags(elf).EXECINSTR) {
                const code = section.node.slice(&elf.mf)[0..@intCast(section.size)];
                for (&section.hash, 0..) |*hash, seed| hash.* = std.hash.Wyhash.hash(seed, code);
            }
            try section.node.moved(gpa, &elf.mf);
        }

        fn stream(
            elf: *Elf,
            input: *const Input,
            compression: Compression,
            fr: *Io.File.Reader,
            input_size: u64,
            shndx: Elf.Section.Index,
            w: *Io.Writer,
            output_size: u64,
        ) (Error || Io.Writer.Error || error{ReadFailed})!void {
            const comp = elf.base.comp;
            const gpa = comp.gpa;
            const diags = &comp.link_diags;

            var buf: [4096]u8 = undefined;
            switch (compression) {
                .none => if (try w.sendFileAll(fr, .limited64(output_size)) != input_size) {
                    return diags.fail("failed to read input section {q} from \"{f}{f}\": unexpected eof", .{
                        shndx.name(elf).slice(elf),
                        input.path.fmtEscapeString(),
                        fmtMemberString(input.member),
                    });
                },
                .zlib => {
                    const flate = std.compress.flate;
                    var r = fr.interface.limited(.limited64(input_size), &buf);
                    var decomp_buf: [flate.max_window_len]u8 = undefined;
                    var decomp: flate.Decompress = .init(&r.interface, .zlib, &decomp_buf);
                    decomp.reader.streamExact64(w, output_size) catch |err| switch (err) {
                        error.WriteFailed => |e| return e,
                        error.EndOfStream => return diags.fail(
                            "failed to load input section {q} from \"{f}{f}\": decompressed contents too short",
                            .{
                                shndx.name(elf).slice(elf),
                                input.path.fmtEscapeString(),
                                fmtMemberString(input.member),
                            },
                        ),
                        error.ReadFailed => switch (decomp.err.?) {
                            error.ReadFailed => |e| return e,
                            error.EndOfStream => return diags.fail(
                                "failed to decompress zlib input section {q} from \"{f}{f}\": unexpected eof",
                                .{
                                    shndx.name(elf).slice(elf),
                                    input.path.fmtEscapeString(),
                                    fmtMemberString(input.member),
                                },
                            ),
                            else => |e| return diags.fail(
                                "failed to decompress zlib input section {q} from \"{f}{f}\": {t}",
                                .{
                                    shndx.name(elf).slice(elf),
                                    input.path.fmtEscapeString(),
                                    fmtMemberString(input.member),
                                    e,
                                },
                            ),
                        },
                    };
                },
                .zstd => {
                    const zstd = std.compress.zstd;
                    var r = fr.interface.limited(.limited64(input_size), &buf);

                    // Allocating on heap since recommended window size is ~8MiB.
                    const decomp_buf = try gpa.alloc(u8, zstd.default_window_len + zstd.block_size_max);
                    defer gpa.free(decomp_buf);

                    var decomp: zstd.Decompress = .init(&r.interface, decomp_buf, .{});
                    decomp.reader.streamExact64(w, output_size) catch |err| switch (err) {
                        error.WriteFailed => |e| return e,
                        error.EndOfStream => return diags.fail(
                            "failed to load input section {q} from \"{f}{f}\": decompressed contents too short",
                            .{
                                shndx.name(elf).slice(elf),
                                input.path.fmtEscapeString(),
                                fmtMemberString(input.member),
                            },
                        ),
                        // This `orelse` is because `zstd.Decompress.stream` can directly propagate
                        // `error.ReadFailed` from its input reader in some cases.
                        error.ReadFailed => switch (decomp.err orelse error.ReadFailed) {
                            error.ReadFailed => |e| return e,
                            error.EndOfStream => return diags.fail(
                                "failed to decompress zstd input section {q} from \"{f}{f}\": unexpected eof",
                                .{
                                    shndx.name(elf).slice(elf),
                                    input.path.fmtEscapeString(),
                                    fmtMemberString(input.member),
                                },
                            ),
                            else => |e| return diags.fail(
                                "failed to decompress zstd input section {q} from \"{f}{f}\": {t}",
                                .{
                                    shndx.name(elf).slice(elf),
                                    input.path.fmtEscapeString(),
                                    fmtMemberString(input.member),
                                    e,
                                },
                            ),
                        },
                    };
                },
            }
        }
    };
};

const Archive = struct {
    ni: MappedFile.Node.Index,
    header_ni: MappedFile.Node.Index,
    elf_member_header_ni: MappedFile.Node.Index,

    elf_member_too_big: bool,
    strtab_member_too_big: bool,
};

const Section = struct {
    /// File-backed node corresponding to this section.
    /// This is `.none` for `SHT.NOBITS` sections.
    node: MappedFile.Node.Index.Optional,
    /// The head of a linked list of symbols in this section. This first symbol is the section
    /// symbol for relocatables.
    first_symbol: Symbol.Id,
    rela: union {
        /// This field is active if and only if this section is *not* a `SHT.RELA` section.
        ///
        /// This field's value refers to this section's corresponding relocation section, if it
        /// currently has one. If this section does not currently have a relocation section, the
        /// value is `.UNDEF`.
        ///
        /// This field is only ever non-`.UNDEF` when emitting a relocatable (`ET_REL`). While there
        /// are also output relocations in DSOs, they are all placed in the `.rela.dyn`
        /// (`elf.shdnx.rela_dyn`) and `.rela.plt` (`elf.shndx.rela_plt`) sections, rather than
        /// having separate relocation sections for each section.
        shndx: Section.Index,

        /// This field is active if and only if this section *is* a `SHT.RELA` section.
        ///
        /// This is the head of a single-linked list of free `ElfN.Rela` entries in this section.
        /// Entries in this list have `info.type` set to `R_*_NONE`, have `info.sym` set to 0, and
        /// have `offset` set to `@enumFromInt(next)` where `next` is `RelaIndex.Optional`. Also,
        /// `addend` is set to the length of the list starting from this point; so the last node in
        /// the list has `addend = 1`, the one before it has `addend = 2`, etc. This is so that the
        /// head node always contains the current length of the list.
        ///
        /// It would be okay to store these values (in the `offset` and `addend` fields) in the
        /// compiler's host endianness, because they will never be read by other tooling. However,
        /// we nonetheless use target endianness, because using host endianness would introduce an
        /// unnecessary dependency of the output binary on the compiler's host architecture.
        free_head: RelaIndex.Optional,
    },

    const NodeTag = enum { well_known, custom };

    const RelaIndex = enum(u32) {
        none,
        _,

        const Optional = enum(u32) {
            none = std.math.maxInt(u32),
            _,

            fn unwrap(opt: RelaIndex.Optional) ?RelaIndex {
                return switch (opt) {
                    .none => null,
                    _ => @bitCast(opt),
                };
            }
        };

        fn toOptional(i: RelaIndex) RelaIndex.Optional {
            return @bitCast(i);
        }
    };

    const Index = enum(Tag) {
        UNDEF = std.elf.SHN_UNDEF,
        LIVEPATCH = reserve(std.elf.SHN_LIVEPATCH),
        ABS = reserve(std.elf.SHN_ABS),
        COMMON = reserve(std.elf.SHN_COMMON),
        XINDEX = reserve(std.elf.SHN_XINDEX),

        symtab = 1,
        shstrtab,
        strtab,
        rodata,
        text,
        data,
        data_rel_ro,
        _,

        const Tag = u32;

        const LORESERVE: Index = .fromSection(std.elf.SHN_LORESERVE);
        const HIRESERVE: Index = .fromSection(std.elf.SHN_HIRESERVE);
        comptime {
            assert(@backingInt(HIRESERVE) == std.math.maxInt(Tag));
        }

        fn reserve(sec: std.elf.Section) Tag {
            assert(sec >= std.elf.SHN_LORESERVE and sec <= std.elf.SHN_HIRESERVE);
            return @as(Tag, std.math.maxInt(Tag) - std.elf.SHN_HIRESERVE) + sec;
        }

        fn fromSection(sec: std.elf.Section) Index {
            return switch (sec) {
                std.elf.SHN_UNDEF...std.elf.SHN_LORESERVE - 1 => @fromBackingInt(sec),
                std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE => @fromBackingInt(reserve(sec)),
            };
        }
        fn toSection(shndx: Index, elf: *Elf) Error!std.elf.Section {
            return switch (@backingInt(shndx)) {
                std.elf.SHN_UNDEF...std.elf.SHN_LORESERVE - 1 => |sec| @intCast(sec),
                std.elf.SHN_LORESERVE...reserve(std.elf.SHN_LORESERVE) - 1 => {
                    if (elf.shndx.symtab_shndx == .UNDEF) {
                        @branchHint(.unlikely);
                        const section_size = @sizeOf(u32) * elf.symtab.items.len;
                        elf.shndx.symtab_shndx = try elf.addSection(elf.ni.elf, .{
                            .name = ".symtab_shndx",
                            .type = .SYMTAB_SHNDX,
                            .size = section_size,
                            .addralign = .@"4",
                            .entsize = @sizeOf(u32),
                            .node_align = elf.mf.flags.block_size,
                            .link = Section.Index.symtab.toSectionIndex().?,
                            .node_tag = .custom,
                        });
                        @memset(elf.shndx.symtab_shndx.node(elf).slice(&elf.mf)[0..section_size], 0);
                    }
                    return std.elf.SHN_XINDEX;
                },
                reserve(std.elf.SHN_LORESERVE)...reserve(std.elf.SHN_HIRESERVE) => |sec| @intCast(
                    sec - reserve(std.elf.SHN_LORESERVE) + std.elf.SHN_LORESERVE,
                ),
            };
        }
        fn toSectionIndex(shndx: Index) ?u32 {
            return switch (@backingInt(shndx)) {
                std.elf.SHN_UNDEF,
                reserve(std.elf.SHN_LORESERVE)...reserve(std.elf.SHN_HIRESERVE),
                => null,
                std.elf.SHN_UNDEF + 1...reserve(std.elf.SHN_LORESERVE) - 1 => |sec| sec,
            };
        }

        fn ptr(shndx: Index, elf: *const Elf) *Section {
            return &elf.shdrs.items[@backingInt(shndx) - 1]; // overflow means you tried to get the `.UNDEF` section
        }

        /// Convenience function for accessing a section's `MappedFile` node.
        ///
        /// Asserts that the section's `ni` is not `.none` (so, the section type is not `SHT.NOBITS`).
        pub fn node(shndx: Index, elf: *const Elf) MappedFile.Node.Index {
            return shndx.ptr(elf).node.unwrap().?;
        }

        fn getOrCreateSymbol(shndx: Index, elf: *Elf) Error!Symbol.Id {
            assert(elf.ehdrType() == .REL);
            const section_ptr = shndx.ptr(elf);
            switch (section_ptr.first_symbol.index(elf).type(elf)) {
                else => {
                    const section_symbol = try elf.addLocalSymbol(.{
                        .node = section_ptr.node,
                        .name = "",
                        .value = shndx.vaddr(elf),
                        .size = 0,
                        .type = .SECTION,
                        .shndx = shndx,
                    });
                    return section_symbol.id();
                },
                .SECTION => return section_ptr.first_symbol,
            }
        }

        fn flags(s: Index, elf: *const Elf) std.elf.SHF {
            return switch (elf.shdrPtr(s)) {
                inline else => |shdr| elf.targetLoad(&shdr.flags).shf,
            };
        }

        fn offset(s: Index, elf: *const Elf) u64 {
            return switch (elf.shdrPtr(s)) {
                inline else => |shdr| elf.targetLoad(&shdr.flags).offset,
            };
        }

        fn name(shndx: Index, elf: *const Elf) Section.Merge.Entry.Ref(.shstrtab) {
            return .{ .entry = @fromBackingInt(switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| elf.targetLoad(&shdr.name),
            }) };
        }

        fn rename(shndx: Index, elf: *Elf, new_name: []const u8) Error!void {
            const name_ref: Section.Merge.Entry.Ref(.shstrtab) = try .fromSlice(.@"1", new_name, elf);
            switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| elf.targetStore(&shdr.name, @backingInt(name_ref)),
            }
        }

        fn vaddr(shndx: Index, elf: *const Elf) u64 {
            return switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| elf.targetLoad(&shdr.addr),
            };
        }

        fn size(shndx: Index, elf: *const Elf) u64 {
            return switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| elf.targetLoad(&shdr.size),
            };
        }

        fn setSize(shndx: Index, elf: *const Elf, new_size: u64) void {
            return switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| {
                    switch (elf.targetLoad(&shdr.type)) {
                        else => unreachable,
                        .NULL => if (new_size > 0) elf.targetStore(&shdr.type, .PROGBITS),
                        .PROGBITS => if (new_size == 0) elf.targetStore(&shdr.type, .NULL),
                        .STRTAB, .X86_64_UNWIND, .NOTE => {},
                    }
                    elf.targetStore(&shdr.size, @intCast(new_size));
                },
            };
        }

        fn entsize(shndx: Index, elf: *const Elf) u64 {
            return switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| elf.targetLoad(&shdr.entsize),
            };
        }

        fn ensureAligned(shndx: Index, elf: *Elf, min_align: Alignment) Error!void {
            switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| {
                    if (elf.targetLoad(&shdr.addralign) >= min_align.toByteUnits()) {
                        return; // already aligned
                    }
                    elf.targetStore(&shdr.addralign, @intCast(min_align.toByteUnits()));
                },
            }

            if (shndx.ptr(elf).node.unwrap()) |ni| {
                if (min_align.compare(.gt, ni.alignment(&elf.mf))) {
                    try ni.realign(elf.base.comp.gpa, &elf.mf, min_align);
                }
                switch (elf.getNode(ni.parent(&elf.mf).unwrap().?)) {
                    .elf => {},
                    .segment => |phndx| try elf.ensureSegmentAligned(phndx, min_align),
                    else => unreachable,
                }
            } else {
                // For sections without nodes (NOBITS), propagate alignment to the parent.
                switch (elf.shdrPtr(shndx)) {
                    inline else => |shdr| assert(elf.targetLoad(&shdr.type) == .NOBITS),
                }

                if (elf.ehdrType() == .REL) return;

                const segment_ni: MappedFile.Node.Index = seg: {
                    if (shndx == elf.shndx.bss) break :seg elf.ni.data;
                    if (shndx == elf.shndx.tbss) break :seg elf.ni.tls.unwrap().?;
                    // NOBITS sections other than `.bss` and `.tbss` are only emitted in `ET_REL`s.
                    unreachable;
                };

                try elf.ensureSegmentAligned(elf.getNode(segment_ni).segment, min_align);
            }
        }

        /// Asserts that `rela_shndx` is a `SHT.RELA` section and ensures that its node has enough
        /// unused space to hold `n` additional `ElfN.Rela` entries.
        fn relaEnsureAdditionalCapacity(rela_shndx: Index, elf: *Elf, n: usize) Error!void {
            const ni = rela_shndx.node(elf);
            const need_size: u64 = switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| need_size: {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    const cur_size = elf.targetLoad(&shdr.size);
                    const ent_size = @sizeOf(class.ElfN().Rela);
                    assert(elf.targetLoad(&shdr.entsize) == ent_size);
                    const free_len: u32 = free_len: {
                        const opt_free_head = rela_shndx.ptr(elf).rela.free_head;
                        const free_head = opt_free_head.unwrap() orelse break :free_len 0;
                        const relas: []const class.ElfN().Rela = @ptrCast(@alignCast(
                            ni.slice(&elf.mf)[0..@intCast(cur_size)],
                        ));
                        const free_len = elf.targetLoad(&relas[@backingInt(free_head)].addend);
                        assert(free_len > 0);
                        break :free_len @intCast(free_len);
                    };
                    const need_additional = n -| free_len;
                    break :need_size cur_size + need_additional * ent_size;
                },
            };
            try ni.ensureMinimumSize(elf.base.comp.gpa, &elf.mf, need_size);
        }

        /// Asserts that `rela_shndx` is a `SHT.RELA` section and deletes the `ElfN.Rela` entry at
        /// the given `index` in it. The entry is added to the free-list for reuse later. Asserts
        /// that the relocation entry at `index` is not already free.
        fn relaDeleteOne(rela_shndx: Index, elf: *const Elf, index: RelaIndex) void {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    assert(elf.targetLoad(&shdr.entsize) == @sizeOf(class.ElfN().Rela));
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    const opt_free_head = rela_shndx.ptr(elf).rela.free_head;
                    const old_free_len: u32 = free_len: {
                        const free_head = opt_free_head.unwrap() orelse break :free_len 0;
                        const free_len = elf.targetLoad(&relas[@backingInt(free_head)].addend);
                        assert(free_len > 0);
                        break :free_len @intCast(free_len);
                    };
                    const none_reloc_type = MachineRelocType.none(elf).unwrap(elf);
                    {
                        const old_type = elf.targetLoad(&relas[@backingInt(index)].info).type;
                        assert(old_type != none_reloc_type); // bug: `index` is already in the free-list
                    }
                    relas[@backingInt(index)] = .{
                        .offset = @backingInt(opt_free_head), // next
                        .info = .{
                            .type = @intCast(none_reloc_type),
                            .sym = 0,
                        },
                        .addend = @intCast(old_free_len + 1), // list length
                    };
                    if (elf.targetEndian() != std.lang.Endian.native) {
                        std.mem.byteSwap(class.ElfN().Rela, &relas[@backingInt(index)]);
                    }
                },
            }
            rela_shndx.ptr(elf).rela.free_head = index.toOptional();
        }

        /// Asserts that `rela_shndx` is a `SHT.RELA` section and adds a new `ElfN.Rela` entry to it
        /// with the given field values. Returns the index of the populated entry. Asserts that
        /// capacity for this operation was already guaranteed using `relaEnsureAdditionalCapacity`.
        fn relaAddOneAssumeCapacity(rela_shndx: Index, elf: *const Elf, opts: struct {
            type: MachineRelocType,
            offset: u64,
            /// This is a raw `u32` because whether this is an index into `.symtab` (`Symbol.Index`)
            /// or an index into `.dynsym` is contextual.
            raw_sym_index: u32,
            addend: i64,
        }) RelaIndex {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    const ent_size = @sizeOf(class.ElfN().Rela);
                    assert(elf.targetLoad(&shdr.entsize) == ent_size);
                    const new_index: RelaIndex = if (rela_shndx.ptr(elf).rela.free_head.unwrap()) |free_head| new_index: {
                        const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                            rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                        ));
                        const next: RelaIndex.Optional = @fromBackingInt(@intCast(elf.targetLoad(
                            &relas[@backingInt(free_head)].offset,
                        )));
                        rela_shndx.ptr(elf).rela.free_head = next;

                        const old_free_len: u32 = @intCast(
                            elf.targetLoad(&relas[@backingInt(free_head)].addend),
                        );
                        const new_free_len: u32 = if (next.unwrap()) |i| @intCast(
                            elf.targetLoad(&relas[@backingInt(i)].addend),
                        ) else 0;
                        assert(new_free_len == old_free_len - 1);

                        break :new_index free_head;
                    } else new_index: {
                        const old_size = elf.targetLoad(&shdr.size);
                        const new_size = old_size + ent_size;
                        elf.targetStore(&shdr.size, new_size);
                        break :new_index @fromBackingInt(@intCast(@divExact(old_size, ent_size)));
                    };
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    relas[@backingInt(new_index)] = .{
                        .offset = @intCast(opts.offset),
                        .info = .{
                            .type = @intCast(opts.type.unwrap(elf)),
                            .sym = @intCast(opts.raw_sym_index),
                        },
                        .addend = @intCast(opts.addend),
                    };
                    if (elf.targetEndian() != std.lang.Endian.native) {
                        std.mem.byteSwap(class.ElfN().Rela, &relas[@backingInt(new_index)]);
                    }
                    return new_index;
                },
            }
        }

        /// Asserts that `rela_shndx` is a `SHT.RELA` section and updates the `info.sym` field of
        /// the `ElfN.Rela` entry at the given index. As with `relaAddOneAssumeCapacity`, the symbol
        /// index is a raw `u32`, because it may be an index into `.symtab` or an index into
        /// `.dynsym`. Asserts that `index` is not in the free-list (i.e. is not deleted).
        fn relaUpdateSym(rela_shndx: Index, elf: *const Elf, index: RelaIndex, raw_sym_index: u32) void {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    assert(elf.targetLoad(&shdr.entsize) == @sizeOf(class.ElfN().Rela));
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    const rela_info = elf.targetLoad(&relas[@backingInt(index)].info);
                    {
                        const none_reloc_type = MachineRelocType.none(elf).unwrap(elf);
                        assert(rela_info.type != none_reloc_type); // bug: `index` is in the free-list
                    }
                    elf.targetStore(&relas[@backingInt(index)].info, .{
                        .type = rela_info.type,
                        .sym = @intCast(raw_sym_index),
                    });
                },
            }
        }

        /// Asserts that `rela_shndx` is a `SHT.RELA` section and updates the `offset` field of the
        /// `ElfN.Rela` entry at the given index. Asserts that `index` is not in the free-list (i.e.
        /// it is not deleted).
        fn relaSetOffset(rela_shndx: Index, elf: *const Elf, index: RelaIndex, new_offset: u64) void {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    assert(elf.targetLoad(&shdr.entsize) == @sizeOf(class.ElfN().Rela));
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    {
                        const rela_info = elf.targetLoad(&relas[@backingInt(index)].info);
                        const none_reloc_type = MachineRelocType.none(elf).unwrap(elf);
                        assert(rela_info.type != none_reloc_type); // bug: `index` is in the free-list
                    }
                    elf.targetStore(&relas[@backingInt(index)].offset, @intCast(new_offset));
                },
            }
        }

        /// Asserts that `rela_shndx` is a `SHT.RELA` section and updates the `offset` field of the
        /// `ElfN.Rela` entry at the given index, by subtracting `old_base` and adding `new_base`.
        /// Asserts that `index` is not in the free-list (i.e. it is not deleted).
        fn relaAdjustOffset(rela_shndx: Index, elf: *const Elf, index: RelaIndex, old_base: u64, new_base: u64) void {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    assert(elf.targetLoad(&shdr.entsize) == @sizeOf(class.ElfN().Rela));
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    {
                        const rela_info = elf.targetLoad(&relas[@backingInt(index)].info);
                        const none_reloc_type = MachineRelocType.none(elf).unwrap(elf);
                        assert(rela_info.type != none_reloc_type); // bug: `index` is in the free-list
                    }
                    const old_offset = elf.targetLoad(&relas[@backingInt(index)].offset);
                    elf.targetStore(&relas[@backingInt(index)].offset, @intCast(
                        old_offset - old_base + new_base,
                    ));
                },
            }
        }

        /// Asserts that `rela_shndx` is a `SHT.RELA` section and updates the `addend` field of the
        /// `ElfN.Rela` entry at the given index. Asserts that `index` is not in the free-list (i.e.
        /// it is not deleted).
        fn relaSetAddend(rela_shndx: Index, elf: *const Elf, index: RelaIndex, new_addend: u64) void {
            switch (elf.shdrPtr(rela_shndx)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.type) == .RELA);
                    assert(elf.targetLoad(&shdr.entsize) == @sizeOf(class.ElfN().Rela));
                    const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                        rela_shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))],
                    ));
                    {
                        const rela_info = elf.targetLoad(&relas[@backingInt(index)].info);
                        const none_reloc_type = MachineRelocType.none(elf).unwrap(elf);
                        assert(rela_info.type != none_reloc_type); // bug: `index` is in the free-list
                    }
                    const unsigned: class.ElfN().Addr = @truncate(new_addend); // it may be negative
                    elf.targetStore(&relas[@backingInt(index)].addend, @bitCast(unsigned));
                },
            }
        }

        fn hasRuntimeLoadAddress(shndx: Index, elf: *const Elf) bool {
            return switch (elf.ehdrType()) {
                .REL => unreachable,
                // An sBPF program is ET_DYN, but the Solana loader maps it at fixed addresses.
                .DYN => elf.ehdrMachine() != .BPF and
                    shndx != .UNDEF and
                    shndx != .ABS and
                    shndx != .COMMON and
                    shndx.flags(elf).ALLOC and
                    !shndx.flags(elf).TLS,
                .EXEC => false,
            };
        }
    };

    const Merge = struct {
        node: MappedFile.Node.Index,
        vaddr: u64,
        entry_map: std.array_hash_map.Custom(u32, void, void, true),
        free_list: std.PriorityQueue(FreeRange, void, FreeRange.order),
        free_offset: u32,
        /// The head of a linked list of symbols in this merge section.
        first_symbol: Symbol.Id,
        /// The head of a linked list of relocations targeting this merge section.
        first_target_reloc: Reloc.Index,

        const FreeRange = struct {
            offset: u32,
            size: u32,

            fn order(_: void, lhs: FreeRange, rhs: FreeRange) std.math.Order {
                return std.math.order(lhs.size, rhs.size);
            }
        };

        const Adapter = struct {
            elf: *const Elf,
            shndx: Section.Index,

            pub fn eql(
                adapter: Section.Merge.Adapter,
                lhs_key: Section.Merge.Key,
                rhs_key: Section.Merge.Key,
                rhs_index: usize,
            ) bool {
                const rhs_msi: Section.Merge.Index = @fromBackingInt(@intCast(rhs_index));
                return lhs_key == rhs_key and adapter.shndx == rhs_msi.shndx(adapter.elf);
            }

            pub fn hash(adapter: Section.Merge.Adapter, key: Section.Merge.Key) u32 {
                return @truncate(std.hash.Wyhash.hash(@backingInt(key), @ptrCast(&adapter.shndx)));
            }
        };

        const Key = bitpack struct(u4) {
            log2_entry_size: u3,
            kind: Section.Merge.Key.Kind,

            const Kind = enum(u1) { cst, str };

            const strtab: Key = .{ .log2_entry_size = 0, .kind = .str };

            fn get(entry_size: u64, kind: Section.Merge.Key.Kind) ?Section.Merge.Key {
                if (entry_size == 0) return null;
                const key: Section.Merge.Key = .{
                    .log2_entry_size = std.math.log2_int(
                        u8,
                        std.math.cast(u8, entry_size) orelse return null,
                    ),
                    .kind = kind,
                };
                return if (key.entrySize() == entry_size) key else null;
            }

            fn entrySize(key: Section.Merge.Key) u8 {
                return @as(u8, 1) << key.log2_entry_size;
            }
        };

        const Entry = enum(u32) {
            empty = 0,
            null = std.math.maxInt(u32),
            _,

            fn slice(mse: Section.Merge.Entry, msi: Section.Merge.Index, elf: *const Elf) []const u8 {
                const merge_key = msi.key(elf);
                const entry_size = merge_key.entrySize();
                const entry = msi.ptr(elf).node.sliceConst(&elf.mf)[@backingInt(mse)..];
                return switch (merge_key.kind) {
                    .cst => entry[0..entry_size],
                    .str => {
                        if (entry_size == 1) {
                            @branchHint(.likely);
                            return std.mem.sliceTo(entry, 0);
                        }
                        var end: u32 = 0;
                        while (true) : (end += entry_size)
                            if (std.mem.allEqual(u8, entry[end..][0..entry_size], 0))
                                return entry[0..end];
                    },
                };
            }

            fn Ref(comptime msi: Section.Merge.Index) type {
                return bitpack struct(u32) {
                    entry: Section.Merge.Entry,

                    const empty: @This() = .{ .entry = .empty };
                    const @"null": @This() = .{ .entry = .null };

                    fn fromString(entry: []const u8, elf: *Elf) Error!@This() {
                        return fromSlice(.@"1", entry, elf);
                    }
                    fn fromStringAssumeCapacity(entry: []const u8, elf: *Elf) @This() {
                        return fromSliceAssumeCapacity(.@"1", entry, elf);
                    }

                    fn fromSlice(need_align: Alignment, entry: []const u8, elf: *Elf) Error!@This() {
                        try msi.ensureAdditionalCapacity(need_align, entry.len, elf);
                        return fromSliceAssumeCapacity(need_align, entry, elf);
                    }
                    fn fromSliceAssumeCapacity(
                        need_align: Alignment,
                        entry: []const u8,
                        elf: *Elf,
                    ) @This() {
                        return .{ .entry = msi.getOrPutEntryAssumeCapacity(need_align, entry, elf) };
                    }

                    fn slice(mse_ref: @This(), elf: *const Elf) []const u8 {
                        return mse_ref.entry.slice(msi, elf);
                    }
                };
            }

            const Adapter = struct {
                key: Section.Merge.Key,
                slice: []const u8,

                pub fn eql(
                    adapter: Section.Merge.Entry.Adapter,
                    lhs_key: []const u8,
                    rhs_key: u32,
                    rhs_index: usize,
                ) bool {
                    _ = rhs_index;
                    return std.mem.startsWith(u8, adapter.slice[rhs_key..], lhs_key) and
                        switch (adapter.key.kind) {
                            .cst => true,
                            .str => std.mem.allEqual(
                                u8,
                                adapter.slice[rhs_key + lhs_key.len ..][0..adapter.key.entrySize()],
                                0,
                            ),
                        };
                }

                pub fn hash(_: Section.Merge.Entry.Adapter, key: []const u8) u32 {
                    return std.array_hash_map.hashString(key);
                }
            };
        };

        const Index = enum(u32) {
            shstrtab,
            strtab,
            dynstr,
            _,

            fn key(msi: Section.Merge.Index, elf: *const Elf) Section.Merge.Key {
                return elf.merge_sections.keys()[@backingInt(msi)];
            }

            pub fn ptr(msi: Section.Merge.Index, elf: *const Elf) *Section.Merge {
                return &elf.merge_sections.values()[@backingInt(msi)];
            }

            fn shndx(msi: Section.Merge.Index, elf: *const Elf) Section.Index {
                return elf.getNodeShndx(msi.ptr(elf).node);
            }

            pub fn ensureAdditionalCapacity(
                msi: Section.Merge.Index,
                need_align: Alignment,
                entry_len: usize,
                elf: *Elf,
            ) Error!void {
                const gpa = elf.base.comp.gpa;
                const merge_key = msi.key(elf);
                const merge = msi.ptr(elf);
                try merge.entry_map.ensureUnusedCapacity(gpa, 1);
                try merge.free_list.ensureUnusedCapacity(gpa, 1);
                try merge.node.ensureMinimumSize(
                    gpa,
                    &elf.mf,
                    need_align.forward(merge.free_offset) + entry_len + switch (merge_key.kind) {
                        .cst => 0,
                        .str => merge_key.entrySize(),
                    },
                );
                try elf.mf.updates.ensureUnusedCapacity(gpa, 1);
            }

            pub fn getOrPutEntryAssumeCapacity(
                msi: Section.Merge.Index,
                need_align: Alignment,
                entry: []const u8,
                elf: *Elf,
            ) Section.Merge.Entry {
                const merge_key = msi.key(elf);
                const merge = msi.ptr(elf);
                const entry_size = merge_key.entrySize();
                switch (merge_key.kind) {
                    .cst => assert(entry.len == entry_size),
                    .str => {
                        var char_it = std.mem.window(u8, entry, entry_size, entry_size);
                        while (char_it.next()) |char| {
                            assert(char.len == entry_size);
                            assert(!std.mem.allEqual(u8, char[0..entry_size], 0));
                        }
                    },
                }

                const entry_gop = merge.entry_map.getOrPutAssumeCapacityAdapted(
                    entry,
                    Section.Merge.Entry.Adapter{
                        .key = merge_key,
                        .slice = merge.node.sliceConst(&elf.mf),
                    },
                );
                if (entry_gop.found_existing and need_align.check(entry_gop.key_ptr.*))
                    return @fromBackingInt(entry_gop.key_ptr.*);

                const slice = merge.node.slice(&elf.mf);
                const offset = offset: {
                    if (merge.free_list.peek()) |free_range| free_list: {
                        const offset: u32 = @intCast(need_align.forward(free_range.offset));
                        const end_offset: u32 = @intCast(offset + entry.len + switch (merge_key.kind) {
                            .cst => 0,
                            .str => entry_size,
                        });

                        const new_free_ranges: [2]FreeRange = .{
                            .{ .offset = free_range.offset, .size = offset - free_range.offset },
                            .{ .offset = end_offset, .size = std.math.sub(
                                u32,
                                free_range.size,
                                end_offset - free_range.offset,
                            ) catch |err| switch (err) {
                                error.Overflow => break :free_list,
                            } },
                        };
                        _ = merge.free_list.pop().?;
                        for (new_free_ranges) |new_free_range| if (new_free_range.size > 0)
                            merge.free_list.pushAssumeCapacity(new_free_range);
                        break :offset offset;
                    }

                    const offset: u32 = @intCast(need_align.forward(merge.free_offset));
                    const end_offset: u32 = @intCast(offset + entry.len + switch (merge_key.kind) {
                        .cst => 0,
                        .str => entry_size,
                    });

                    @memset(slice[merge.free_offset..offset], 0);
                    const new_free_range: FreeRange = .{
                        .offset = merge.free_offset,
                        .size = offset - merge.free_offset,
                    };
                    if (new_free_range.size > 0) merge.free_list.pushAssumeCapacity(new_free_range);

                    merge.free_offset = end_offset;
                    merge.node.resizedAssumeCapacity(&elf.mf);
                    break :offset offset;
                };

                @memcpy(slice[offset..][0..entry.len], entry);
                switch (merge_key.kind) {
                    .cst => {},
                    .str => @memset(slice[offset + entry.len ..][0..entry_size], 0),
                }

                entry_gop.key_ptr.* = offset;
                return @fromBackingInt(offset);
            }
        };

        fn deinit(merge: *Section.Merge, gpa: std.mem.Allocator) void {
            merge.entry_map.deinit(gpa);
            merge.free_list.deinit(gpa);
            merge.* = undefined;
        }

        fn getOrCreateAssumeCapacity(
            shndx: Section.Index,
            merge_key: Section.Merge.Key,
            need_align: Alignment,
            elf: *Elf,
        ) Error!Section.Merge.Index {
            const gpa = elf.base.comp.gpa;
            const entry_size = merge_key.entrySize();

            const merge_gop = elf.merge_sections.getOrPutAssumeCapacityAdapted(
                merge_key,
                Section.Merge.Adapter{ .elf = elf, .shndx = shndx },
            );
            const msi: Section.Merge.Index = @fromBackingInt(@intCast(merge_gop.index));
            if (merge_gop.found_existing) {
                const merge_ni = merge_gop.value_ptr.node;
                if (need_align.compare(.gt, merge_ni.alignment(&elf.mf)))
                    try merge_ni.realign(gpa, &elf.mf, need_align);
                return msi;
            }
            errdefer _ = elf.merge_sections.pop().?;

            merge_gop.key_ptr.* = merge_key;
            merge_gop.value_ptr.* = .{
                .node = undefined,
                // The section vaddr is initially 0, because the symbol
                // addresses are zero-based. This will eventually be updated
                // by `flushMoved`.
                .vaddr = 0,
                .entry_map = .empty,
                .free_list = .empty,
                .free_offset = entry_size,
                .first_symbol = .null,
                .first_target_reloc = .none,
            };
            errdefer merge_gop.value_ptr.deinit(gpa);
            try merge_gop.value_ptr.entry_map.ensureUnusedCapacity(gpa, 1);

            merge_gop.value_ptr.node = elf.addNodeAssumeCapacity(
                try shndx.node(elf).addFloatingChild(gpa, &elf.mf, .{
                    .size = need_align.forward(entry_size),
                    .alignment = need_align,
                    .moved = true,
                }),
                .{ .merge_section = msi },
            );
            errdefer comptime unreachable;

            const slice = merge_gop.value_ptr.node.slice(&elf.mf);
            @memset(slice[0..entry_size], 0);
            const entry_gop = merge_gop.value_ptr.entry_map.getOrPutAssumeCapacityAdapted(
                slice[0..switch (merge_key.kind) {
                    .cst => entry_size,
                    .str => 0,
                }],
                Section.Merge.Entry.Adapter{ .key = merge_key, .slice = slice },
            );
            assert(!entry_gop.found_existing);
            entry_gop.key_ptr.* = 0;
            return msi;
        }
    };
};

/// nav, uav, or lazy symbol
const Zav = struct {
    /// The head of a linked list of symbols in this zav. This first symbol is a local symbol
    /// representing this zav.
    first_symbol: Symbol.Id,
    /// The start index of the contiguous sequence of relocations in this zav.
    first_reloc: Reloc.Index,

    /// The local symbol representing this zav.
    fn symbol(zav: *const Zav) Symbol.LocalIndex {
        return zav.first_symbol.unwrap().local;
    }

    fn node(zav: *const Zav, elf: *const Elf) MappedFile.Node.Index {
        return zav.symbol().index().ptr(elf).node.unwrap().?;
    }

    const Range = struct {
        node: MappedFile.Node.Index,
        first_target_reloc: Reloc.Index,
        end_first_target_reloc: Reloc.Index,

        const Key = enum { compile_unit_ranges };

        const Adapter = struct {
            elf: *const Elf,
            key: Key,

            pub fn eql(
                adapter: Zav.Range.Adapter,
                lhs_key: Section.Index,
                rhs_key: void,
                rhs_index: usize,
            ) bool {
                rhs_key;
                return lhs_key == adapter.elf.getNodeShndx(
                    adapter.elf.zav_ranges.getPtrConst(adapter.key).values()[rhs_index].node,
                );
            }

            pub fn hash(_: Zav.Range.Adapter, key: Section.Index) u32 {
                return std.hash.int(@backingInt(key));
            }
        };

        fn Index(comptime key: Key) type {
            return enum(u32) {
                _,

                fn ptr(zri: @This(), elf: *const Elf) *Range {
                    return &elf.zav_ranges.getPtrConst(key).values()[@backingInt(zri)];
                }

                fn shndx(zri: @This(), elf: *const Elf) Section.Index {
                    return elf.getNodeShndx(zri.ptr(elf).node);
                }
            };
        }

        fn getOrCreate(
            elf: *Elf,
            ni: MappedFile.Node.Index,
            key: Key,
            need_align: Alignment,
        ) Error!MappedFile.Node.Index {
            const debug_rnglists_ni =
                elf.dwarf.debug_rnglists.compile_unit_ni.unwrap() orelse return ni;
            const gpa = elf.base.comp.gpa;
            const alignment = elf.mf.flags.block_size.max(need_align);
            var parent_ni = ni;
            const shndx = while (true) {
                switch (elf.getNode(parent_ni)) {
                    else => unreachable,
                    .well_known_section, .custom_section => |shndx| break shndx,
                    .compile_unit_range => if (alignment.compare(.gt, parent_ni.alignment(&elf.mf)))
                        try parent_ni.realign(gpa, &elf.mf, alignment),
                }
                parent_ni = parent_ni.parent(&elf.mf).unwrap().?;
            };
            const range_gop = try elf.zav_ranges.getPtr(key).getOrPutAdapted(
                gpa,
                shndx,
                Zav.Range.Adapter{ .elf = elf, .key = key },
            );
            if (range_gop.found_existing) {
                const range_ni = range_gop.value_ptr.node;
                assert(range_ni.parent(&elf.mf).unwrap().? == ni);
                if (alignment.compare(.gt, range_ni.alignment(&elf.mf)))
                    try range_ni.realign(gpa, &elf.mf, alignment);
                return range_ni;
            }
            errdefer _ = elf.zav_ranges.getPtr(key).pop().?;
            const range_ni = elf.addNodeAssumeCapacity(try ni.addFloatingChild(gpa, &elf.mf, .{
                .alignment = alignment,
            }), switch (key) {
                .compile_unit_ranges => .{
                    .compile_unit_range = @fromBackingInt(@intCast(range_gop.index)),
                },
            });
            const range_end_ni = elf.addNodeAssumeCapacity(
                try range_ni.addOnlyFooterChild(gpa, &elf.mf, .{}),
                .zav_range_end,
            );
            range_gop.key_ptr.* = {};
            range_gop.value_ptr.* = .{
                .node = range_ni,
                .first_target_reloc = .none,
                .end_first_target_reloc = .none,
            };
            {
                try debug_rnglists_ni.nextMoved(gpa, &elf.mf);
                var dr_nw: MappedFile.Node.Writer = undefined;
                debug_rnglists_ni.writer(gpa, &elf.mf, &dr_nw);
                defer dr_nw.deinit();
                const first_ri = elf.relocs.items.len;
                elf.dwarf.genDebugRnglistsCompileUnitRange(
                    &dr_nw,
                    range_ni,
                    range_end_ni,
                ) catch |err| switch (err) {
                    else => |e| return e,
                    error.WriteFailed => return dr_nw.err.?,
                };
                try elf.debug_rnglists_compile_unit_relocs
                    .ensureUnusedCapacity(gpa, elf.relocs.items.len - first_ri);
                for (first_ri..elf.relocs.items.len) |ri| elf.debug_rnglists_compile_unit_relocs
                    .appendAssumeCapacity(@fromBackingInt(@intCast(ri)));
            }
            return range_ni;
        }
    };
};

const DebugConst = struct {
    debug_info_first_target_reloc: Reloc.Index,
    debug_info_first_reloc: Reloc.Index,

    fn ptr(cpi: link.ConstPool.Index, elf: *const Elf) *DebugConst {
        return elf.debug_consts.getPtr(cpi).?;
    }
};
const DebugGlobal = struct {
    debug_info_first_target_reloc: Reloc.Index,
    debug_info_first_reloc: Reloc.Index,

    fn ptr(gi: Dwarf.Global.Index, elf: *const Elf) *DebugGlobal {
        return &elf.debug_globals.items[@backingInt(gi)];
    }
};
const DebugFunc = struct {
    fde: union {
        eh_frame: struct {
            first_target_reloc: Reloc.Index,
            first_reloc: Reloc.Index,
        },
        debug_frame: struct {
            first_reloc: Reloc.Index,
        },
    },
    debug_info_first_reloc: Reloc.Index,
    debug_line_first_reloc: Reloc.Index,
    /// Of a Thumb function: a symbol without the bit that says so, as debuggers want addresses.
    code: Symbol.LocalIndex = .null,

    fn ptr(fi: Dwarf.Func.Index, elf: *const Elf) *DebugFunc {
        return &elf.debug_funcs.items[@backingInt(fi)];
    }
};
const DebugDecl = struct {
    debug_info_first_reloc: Reloc.Index,

    fn ptr(di: Dwarf.Decl.Index, elf: *const Elf) *DebugDecl {
        return elf.debug_decls.getPtr(di).?;
    }
};

const MachineRelocType = union {
    AARCH64: std.elf.R_AARCH64,
    LARCH: std.elf.R_LARCH,
    PPC64: std.elf.R_PPC64,
    PPC: std.elf.R_PPC,
    RISCV: std.elf.R_RISCV,
    SPARC: std.elf.R_SPARC,
    X86_64: std.elf.R_X86_64,
    @"386": std.elf.R_386,
    S390: std.elf.R_390,
    MIPS: std.elf.R_MIPS,
    ARM: std.elf.R_ARM,
    BPF: std.elf.R_BPF,
    AVR: std.elf.R_AVR,
    @"68K": std.elf.R_68K,

    const Format = struct {
        rt: MachineRelocType,
        elf: *const Elf,

        pub fn format(f: Format, w: *Io.Writer) Io.Writer.Error!void {
            switch (f.elf.ehdrMachine()) {
                .AARCH64 => try w.print("R_AARCH64_{t}", .{f.rt.AARCH64}),
                .LOONGARCH => try w.print("R_LARCH_{t}", .{f.rt.LARCH}),
                .PPC64 => try w.print("R_PPC64_{t}", .{f.rt.PPC64}),
                .PPC => try w.print("R_PPC_{t}", .{f.rt.PPC}),
                .RISCV => try w.print("R_RISCV_{t}", .{f.rt.RISCV}),
                .SPARCV9, .SPARC => try w.print("R_SPARC_{t}", .{f.rt.SPARC}),
                .X86_64 => try w.print("R_X86_64_{t}", .{f.rt.X86_64}),
                .@"386" => try w.print("R_386_{t}", .{f.rt.@"386"}),
                .S390 => try w.print("R_390_{t}", .{f.rt.S390}),
                .MIPS => if (std.enums.tagName(std.elf.R_MIPS, f.rt.MIPS)) |name|
                    try w.print("R_MIPS_{s}", .{name})
                else
                    try w.print("R_MIPS_({x})", .{@backingInt(f.rt.MIPS)}),
                .ARM => try w.print("R_ARM_{t}", .{f.rt.ARM}),
                .BPF => try w.print("R_BPF_{t}", .{f.rt.BPF}),
                .AVR => try w.print("R_AVR_{t}", .{f.rt.AVR}),
                .@"68K" => if (std.enums.tagName(std.elf.R_68K, f.rt.@"68K")) |name|
                    try w.print("R_68K_{s}", .{name})
                else
                    try w.print("R_68K_({x})", .{@backingInt(f.rt.@"68K")}),
            }
        }
    };

    fn fmt(rt: MachineRelocType, elf: *const Elf) Format {
        return .{ .rt = rt, .elf = elf };
    }

    fn none(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .NONE },
            .LOONGARCH => .{ .LARCH = .NONE },
            .PPC64 => .{ .PPC64 = .NONE },
            .PPC => .{ .PPC = .NONE },
            .@"68K" => .{ .@"68K" = .NONE },
            .RISCV => .{ .RISCV = .NONE },
            .SPARCV9, .SPARC => .{ .SPARC = .NONE },
            .X86_64 => .{ .X86_64 = .NONE },
            .@"386" => .{ .@"386" = .NONE },
            .S390 => .{ .S390 = .NONE },
            .MIPS => .{ .MIPS = .NONE },
            .ARM => .{ .ARM = .NONE },
            .BPF => .{ .BPF = .NONE },
            .AVR => .{ .AVR = .NONE },
        };
    }
    fn copy(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .COPY },
            .LOONGARCH => .{ .LARCH = .COPY },
            .PPC64 => .{ .PPC64 = .COPY },
            .PPC => .{ .PPC = .COPY },
            .@"68K" => .{ .@"68K" = .COPY },
            .RISCV => .{ .RISCV = .COPY },
            .SPARCV9, .SPARC => .{ .SPARC = .COPY },
            .X86_64 => .{ .X86_64 = .COPY },
            .@"386" => .{ .@"386" = .COPY },
            .S390 => .{ .S390 = .COPY },
            .MIPS => .{ .MIPS = .COPY },
            .ARM => .{ .ARM = .COPY },
            // sBPF has no COPY relocation: on-chain programs import no shared-library
            // data, so copy relocations are never produced.
            .BPF => unreachable,
            .AVR => unreachable, // nothing there loads programs
        };
    }
    fn relative(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .RELATIVE },
            .LOONGARCH => .{ .LARCH = .RELATIVE },
            .PPC64 => .{ .PPC64 = .RELATIVE },
            .PPC => .{ .PPC = .RELATIVE },
            .@"68K" => .{ .@"68K" = .RELATIVE },
            .RISCV => .{ .RISCV = .RELATIVE },
            .SPARCV9, .SPARC => .{ .SPARC = .RELATIVE },
            .X86_64 => .{ .X86_64 = .RELATIVE },
            .@"386" => .{ .@"386" = .RELATIVE },
            .S390 => .{ .S390 = .RELATIVE },
            .MIPS => .{ .MIPS = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .REL32,
                .@"64" => .REL32_64,
            } },
            .ARM => .{ .ARM = .RELATIVE },
            // sBPF has no base-relative dynamic relocation: the deployed artifact is
            // static and relocation-free (FEAT-001 PC2/PC3), so every absolute
            // address is resolved at link time rather than left for the loader.
            .BPF, .AVR => unreachable,
        };
    }
    fn jumpSlot(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .JUMP_SLOT },
            .LOONGARCH => .{ .LARCH = .JUMP_SLOT },
            .PPC64 => .{ .PPC64 = .JMP_SLOT },
            .PPC => .{ .PPC = .JMP_SLOT },
            .@"68K" => .{ .@"68K" = .JMP_SLOT },
            .RISCV => .{ .RISCV = .JUMP_SLOT },
            .SPARCV9, .SPARC => .{ .SPARC = .JMP_SLOT },
            .X86_64 => .{ .X86_64 = .JUMP_SLOT },
            .@"386" => .{ .@"386" = .JMP_SLOT },
            .S390 => .{ .S390 = .JMP_SLOT },
            .MIPS => .{ .MIPS = .JUMP_SLOT },
            .ARM => .{ .ARM = .JUMP_SLOT },
            // No PLT on sBPF.
            .BPF, .AVR => unreachable,
        };
    }
    fn globDat(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .GLOB_DAT },
            .LOONGARCH => .{ .LARCH = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .@"32",
                .@"64" => .@"64",
            } },
            .PPC64 => .{ .PPC64 = .GLOB_DAT },
            .PPC => .{ .PPC = .GLOB_DAT },
            .@"68K" => .{ .@"68K" = .GLOB_DAT },
            .RISCV => .{ .RISCV = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .@"32",
                .@"64" => .@"64",
            } },
            .SPARCV9, .SPARC => .{ .SPARC = .GLOB_DAT },
            .X86_64 => .{ .X86_64 = .GLOB_DAT },
            .@"386" => .{ .@"386" = .GLOB_DAT },
            .S390 => .{ .S390 = .GLOB_DAT },
            // Not `REL32` with a symbol: that needs a part of the GOT in the order of the symbols.
            .MIPS => .{ .MIPS = .JUMP_SLOT },
            .ARM => .{ .ARM = .GLOB_DAT },
            // No GOT on sBPF.
            .BPF, .AVR => unreachable,
        };
    }
    fn dtpMod(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .P32_TLS_DTPMOD,
                .@"64" => .TLS_DTPMOD,
            } },
            .LOONGARCH => .{ .LARCH = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPMOD32,
                .@"64" => .TLS_DTPMOD64,
            } },
            .PPC64 => .{ .PPC64 = .DTPMOD64 },
            .PPC => .{ .PPC = .DTPMOD32 },
            .@"68K" => .{ .@"68K" = .TLS_DTPMOD32 },
            .RISCV => .{ .RISCV = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPMOD32,
                .@"64" => .TLS_DTPMOD64,
            } },
            .SPARCV9, .SPARC => .{ .SPARC = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPMOD32,
                .@"64" => .TLS_DTPMOD64,
            } },
            .X86_64 => .{ .X86_64 = .DTPMOD64 },
            .@"386" => .{ .@"386" = .TLS_DTPMOD32 },
            .S390 => .{ .S390 = .TLS_DTPMOD },
            .MIPS => .{ .MIPS = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPMOD32,
                .@"64" => .TLS_DTPMOD64,
            } },
            .ARM => .{ .ARM = .TLS_DTPMOD32 },
            // No TLS on sBPF: on-chain code is single-threaded.
            .BPF, .AVR => unreachable,
        };
    }
    fn dtpOff(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .P32_TLS_DTPREL,
                .@"64" => .TLS_DTPREL,
            } },
            .LOONGARCH => .{ .LARCH = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPREL32,
                .@"64" => .TLS_DTPREL64,
            } },
            .PPC64 => .{ .PPC64 = .DTPREL64 },
            .PPC => .{ .PPC = .DTPREL32 },
            .@"68K" => .{ .@"68K" = .TLS_DTPREL32 },
            .RISCV => .{ .RISCV = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPREL32,
                .@"64" => .TLS_DTPREL64,
            } },
            .SPARCV9, .SPARC => .{ .SPARC = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPOFF32,
                .@"64" => .TLS_DTPOFF64,
            } },
            .X86_64 => .{ .X86_64 = .DTPOFF64 },
            .@"386" => .{ .@"386" = .TLS_DTPOFF32 },
            .S390 => .{ .S390 = .TLS_DTPOFF },
            .MIPS => .{ .MIPS = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DTPREL32,
                .@"64" => .TLS_DTPREL64,
            } },
            .ARM => .{ .ARM = .TLS_DTPOFF32 },
            // No TLS on sBPF.
            .BPF, .AVR => unreachable,
        };
    }
    fn tpOff(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .P32_TLS_TPREL,
                .@"64" => .TLS_TPREL,
            } },
            .LOONGARCH => .{ .LARCH = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_TPREL32,
                .@"64" => .TLS_TPREL64,
            } },
            .PPC64 => .{ .PPC64 = .TPREL64 },
            .PPC => .{ .PPC = .TPREL32 },
            .@"68K" => .{ .@"68K" = .TLS_TPREL32 },
            .RISCV => .{ .RISCV = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_TPREL32,
                .@"64" => .TLS_TPREL64,
            } },
            .SPARCV9, .SPARC => .{ .SPARC = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_TPOFF32,
                .@"64" => .TLS_TPOFF64,
            } },
            .X86_64 => .{ .X86_64 = .TPOFF64 },
            .@"386" => .{ .@"386" = .TLS_TPOFF },
            .S390 => .{ .S390 = .TLS_TPOFF },
            .MIPS => .{ .MIPS = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_TPREL32,
                .@"64" => .TLS_TPREL64,
            } },
            .ARM => .{ .ARM = .TLS_TPOFF32 },
            // No TLS on sBPF.
            .BPF, .AVR => unreachable,
        };
    }
    fn tlsDesc(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .P32_TLSDESC,
                .@"64" => .TLSDESC,
            } },
            .LOONGARCH => .{ .LARCH = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .TLS_DESC32,
                .@"64" => .TLS_DESC64,
            } },
            .RISCV => .{ .RISCV = .TLSDESC },
            .X86_64 => .{ .X86_64 = .TLSDESC },
            .@"386" => .{ .@"386" = .TLS_DESC },
            .ARM => .{ .ARM = .TLS_DESC },
            // Their psABIs have no TLS descriptors.
            .PPC64, .PPC, .@"68K", .SPARCV9, .SPARC, .S390, .MIPS => unreachable,
            // No TLS on sBPF.
            .BPF, .AVR => unreachable,
        };
    }
    pub fn absAddr(elf: *const Elf) MachineRelocType {
        return switch (elf.identClass()) {
            .NONE, _ => unreachable,
            .@"32" => .abs32(elf),
            .@"64" => .abs64(elf),
        };
    }
    pub fn abs32(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .P32_ABS32 },
            .LOONGARCH => .{ .LARCH = .@"32" },
            .PPC64 => .{ .PPC64 = .ADDR32 },
            .PPC => .{ .PPC = .ADDR32 },
            .@"68K" => .{ .@"68K" = .@"32" },
            .RISCV => .{ .RISCV = .@"32" },
            .SPARCV9, .SPARC => .{ .SPARC = .@"32" },
            .X86_64 => .{ .X86_64 = .@"32" },
            .@"386" => .{ .@"386" = .@"32" },
            .S390 => .{ .S390 = .@"32" },
            .MIPS => .{ .MIPS = .@"32" },
            .ARM => .{ .ARM = .ABS32 },
            // `R_SBF_64_32` is for the second half of an instruction.
            .BPF => .{ .BPF = bpf_abs32 },
            .AVR => .{ .AVR = .@"32" },
        };
    }
    pub fn abs64(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .ABS64 },
            .LOONGARCH => .{ .LARCH = .@"64" },
            .PPC64 => .{ .PPC64 = .ADDR64 },
            .RISCV => .{ .RISCV = .@"64" },
            .SPARCV9, .SPARC => .{ .SPARC = .@"64" },
            .X86_64 => .{ .X86_64 = .@"64" },
            .S390 => .{ .S390 = .@"64" },
            .MIPS => .{ .MIPS = .@"64" },
            .@"386", .ARM, .PPC, .AVR, .@"68K" => unreachable,
            .BPF => .{ .BPF = .@"64_ABS64" },
        };
    }
    pub fn rel32(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .PREL32 },
            .LOONGARCH => .{ .LARCH = .@"32_PCREL" },
            .PPC64 => .{ .PPC64 = .REL32 },
            .PPC => .{ .PPC = .REL32 },
            .@"68K" => .{ .@"68K" = .PC32 },
            .RISCV => .{ .RISCV = .@"32_PCREL" },
            .SPARCV9, .SPARC => .{ .SPARC = .DISP32 },
            .X86_64 => .{ .X86_64 = .PC32 },
            .@"386" => .{ .@"386" = .PC32 },
            .S390 => .{ .S390 = .PC32 },
            .MIPS => .{ .MIPS = .PC32 },
            .ARM => .{ .ARM = .REL32 },
            // sBPF has no PC-relative data relocation; addresses go through the
            // `lddw` pair (R_SBF_64_64) resolved at link time.
            .BPF => unreachable,
            .AVR => .{ .AVR = .@"32_PCREL" },
        };
    }
    pub fn rel64(elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = .PREL64 },
            .LOONGARCH => unreachable,
            .PPC64 => .{ .PPC64 = .REL64 },
            .RISCV => unreachable,
            .SPARCV9, .SPARC => .{ .SPARC = .DISP64 },
            .X86_64 => .{ .X86_64 = .PC64 },
            .S390 => .{ .S390 = .PC64 },
            .@"386", .ARM, .MIPS, .PPC, .@"68K" => unreachable,
            // No PC-relative data relocation on sBPF.
            .BPF, .AVR => unreachable,
        };
    }
    fn size32(elf: *const Elf) ?MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64,
            .LOONGARCH,
            .PPC64,
            .PPC,
            .RISCV,
            .ARM,
            .S390,
            .MIPS,
            .BPF,
            .AVR,
            .@"68K",
            => null,

            .SPARCV9, .SPARC => .{ .SPARC = .SIZE32 },
            .X86_64 => .{ .X86_64 = .SIZE32 },
            .@"386" => .{ .@"386" = .SIZE32 },
        };
    }
    fn size64(elf: *const Elf) ?MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64,
            .LOONGARCH,
            .PPC64,
            .PPC,
            .RISCV,
            .@"386",
            .ARM,
            .S390,
            .MIPS,
            .BPF,
            .AVR,
            .@"68K",
            => null,

            .SPARCV9, .SPARC => .{ .SPARC = .SIZE64 },
            .X86_64 => .{ .X86_64 = .SIZE64 },
        };
    }

    fn wrap(int: u32, elf: *const Elf) MachineRelocType {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => .{ .AARCH64 = @fromBackingInt(int) },
            .LOONGARCH => .{ .LARCH = @fromBackingInt(int) },
            .PPC64 => .{ .PPC64 = @fromBackingInt(int) },
            .PPC => .{ .PPC = @fromBackingInt(int) },
            .RISCV => .{ .RISCV = @fromBackingInt(int) },
            .SPARCV9, .SPARC => .{ .SPARC = @fromBackingInt(int) },
            .X86_64 => .{ .X86_64 = @fromBackingInt(int) },
            .@"386" => .{ .@"386" = @fromBackingInt(int) },
            .S390 => .{ .S390 = @fromBackingInt(int) },
            .MIPS => .{ .MIPS = @fromBackingInt(int) },
            .ARM => .{ .ARM = @fromBackingInt(int) },
            .BPF => .{ .BPF = @fromBackingInt(int) },
            .AVR => .{ .AVR = @fromBackingInt(int) },
            .@"68K" => .{ .@"68K" = @fromBackingInt(int) },
        };
    }
    fn unwrap(rt: MachineRelocType, elf: *const Elf) u32 {
        return switch (elf.ehdrMachine()) {
            .AARCH64 => @backingInt(rt.AARCH64),
            .LOONGARCH => @backingInt(rt.LARCH),
            .PPC64 => @backingInt(rt.PPC64),
            .PPC => @backingInt(rt.PPC),
            .RISCV => @backingInt(rt.RISCV),
            .SPARCV9, .SPARC => @backingInt(rt.SPARC),
            .X86_64 => @backingInt(rt.X86_64),
            .@"386" => @backingInt(rt.@"386"),
            .S390 => @backingInt(rt.S390),
            .MIPS => @backingInt(rt.MIPS),
            .ARM => @backingInt(rt.ARM),
            .BPF => @backingInt(rt.BPF),
            .AVR => @backingInt(rt.AVR),
            .@"68K" => @backingInt(rt.@"68K"),
        };
    }
};

/// A relocation with a fixed addend targeting either:
/// * a symbol
/// * a section
/// * a node (within a section) representing a relocation against the section symbol containing the
///   node with a variable addend that depends on the node's location
const Reloc = struct {
    /// The node containing this relocation. Possible values are:
    /// * An input section
    /// * A section
    /// * A NAV, UAV, or lazy code/data
    node: MappedFile.Node.Index,
    /// The offset of the relocation inside of `node`.
    offset: u64,
    /// The target of the relocation.
    ///
    /// Precise meaning depends on `bits.@"type"`.
    target_payload: Reloc.Target.Payload,
    /// A signed constant used to compute the relocated value.
    ///
    /// Precise meaning depends on `bits.@"type"`.
    addend: Reloc.Addend,
    bits: bitpack struct(u32) {
        deleted: bool,
        target_tag: Reloc.Target.Tag,
        /// Specifies how to apply the relocation.
        ///
        /// When emitting a relocatable, this field is `.none`.
        type: Reloc.Type,

        result: enum(u3) {
            ok,
            overflowed,
            misaligned,
            illegal_dynamic_type,
            illegal_dynamic_section,
        },

        relaxation: Relaxation,

        _: u7 = 0,
    },
    /// Forms a linked list of all relocations with the same `target`. This list exists so that all
    /// relocations targeting a particular symbol can be re-applied if that symbol moves.
    /// Doubly-linked so that relocations can be removed.
    next: Reloc.Index,
    /// Back-reference in a doubly-linked list---see `next`.
    prev: Reloc.Index,
    /// If this relocation has a corresponding output relocation, this is its index within the
    /// appropriate SHT.RELA section (see `relaSection`). If there is no output relocation
    /// corresponding to this relocation, this is `.none`.
    ///
    /// If we are producing a relocatable, this field is always populated, because all relocations
    /// are emitted as output relocations.
    ///
    /// If we are producing a DSO, this field is populated if this relocation requires a runtime
    /// relocation entry. The entry will be removed if we discover a definition which allows us to
    /// statically resolve the relocation.
    rela_index: Section.RelaIndex.Optional,

    const no_raw_type = std.math.maxInt(u32);

    const Target = union(enum(u2)) {
        symbol: Symbol.Id,
        section: Section.Index,
        node: MappedFile.Node.Index,

        const @"null": Reloc.Target = .{ .symbol = .null };

        const Tag = @typeInfo(Reloc.Target).@"union".tag_type.?;
        const Payload = Payload: {
            const info = @typeInfo(Reloc.Target).@"union";
            break :Payload @Union(.auto, null, info.field_names, info.field_types, &@splat(.{}));
        };

        fn hasMoved(reloc_target: Reloc.Target, elf: *const Elf) bool {
            return switch (reloc_target) {
                .symbol => |sym_id| sym_id.hasMoved(elf),
                .section => |shndx| if (shndx.ptr(elf).node.unwrap()) |node|
                    node.hasMoved(&elf.mf)
                else
                    false,
                .node => |ni| ni.hasMoved(&elf.mf),
            };
        }

        fn getOrCreateSymbol(reloc_target: Reloc.Target, elf: *Elf) Error!Symbol.Id {
            const shndx = switch (reloc_target) {
                .symbol => |sym_id| return sym_id,
                .section => |shndx| shndx,
                .node => |ni| elf.getNodeShndx(ni),
            };
            return shndx.getOrCreateSymbol(elf);
        }

        fn classifyValue(reloc_target: Reloc.Target, elf: *const Elf) Symbol.ValueClass {
            const shndx = switch (reloc_target) {
                .symbol => |sym_id| return sym_id.classifyValue(elf),
                .section => |shndx| shndx,
                .node => |ni| elf.getNodeShndx(ni),
            };
            if (shndx.hasRuntimeLoadAddress(elf)) {
                // This symbol's value is a virtual address relative to a runtime-known load
                // address.
                return .static_relative;
            }
            return .static;
        }

        fn value(reloc_target: Reloc.Target, elf: *const Elf) u64 {
            return switch (reloc_target) {
                .symbol => |sym_id| sym_id.value(elf),
                .section => |shndx| shndx.vaddr(elf),
                .node => |ni| elf.getNodeVAddr(ni),
            };
        }

        fn pltEntry(reloc_target: Reloc.Target, elf: *const Elf) ?PltEntry {
            return switch (reloc_target) {
                .symbol => |sym_id| switch (sym_id.unwrap()) {
                    .local => null,
                    .global => |gsi| gsi.pltEntry(elf),
                },
                .section, .node => null, // uses a local section symbol
            };
        }

        fn firstReloc(reloc_target: Reloc.Target, elf: *Elf) *Reloc.Index {
            return switch (reloc_target) {
                .symbol => |sym_id| &sym_id.index(elf).ptr(elf).first_target_reloc,
                .section => |shndx| elf.section_first_target_reloc.getPtr(shndx).?,
                .node => |ni| switch (elf.getNode(ni)) {
                    else => unreachable,
                    inline .input_section, .merge_section => |si| &si.ptr(elf).first_target_reloc,
                    inline .compile_unit_range => |zri| &zri.ptr(elf).first_target_reloc,
                    .zav_range_end => switch (elf.getNode(ni.parent(&elf.mf).unwrap().?)) {
                        else => unreachable,
                        inline .compile_unit_range => |zri| &zri.ptr(elf).end_first_target_reloc,
                    },
                    .debug_abbrev => &elf.debug_abbrev_first_target_reloc,
                    .debug_addr => &elf.debug_addr_first_target_reloc,
                    .eh_frame_fde => |fi| &DebugFunc.ptr(fi, elf).fde.eh_frame.first_target_reloc,
                    .debug_frame_cie => &elf.debug_frame_cie_first_target_reloc,
                    .debug_info_const => |cpi| &DebugConst.ptr(cpi, elf).debug_info_first_target_reloc,
                    .debug_info_global => |gi| &DebugGlobal.ptr(gi, elf).debug_info_first_target_reloc,
                    .debug_line_header => &elf.debug_line_header_first_target_reloc,
                    .debug_rnglists_header => &elf.debug_rnglists_header_first_target_reloc,
                    .debug_str_offsets => &elf.debug_str_offsets_first_target_reloc,
                },
            };
        }
    };

    const Addend = bitpack union(u64) {
        signed: i64,
        unsigned: u64,
        /// Only valid for `Type.special(.sparc_olo10)`.
        sparc_olo10: bitpack struct {
            /// The first addend from `r_addend`.
            a: u10,
            /// The second addend from the upper `r_info` type bits.
            o: i24,
            unused: u30 = 0,
        },
    };

    /// Instead of using the ELF relocation enums, we have our own internal representation for
    /// relocation types. This representation is more compact (requiring only 16 bits), and allows
    /// sharing a lot of relocation handling between multiple relocs and target architectures.
    ///
    /// A relocation type can be "simple" or "special".
    ///
    /// "Simple" relocations are designed to cover the majority of cases. They can represent most
    /// relocations which either write 8-bit, 16-bit, 32-bit, or 64-bit integers, or which write one
    /// contiguous bit-field within such an integer (e.g. an instruction operand). For more details,
    /// see `Reloc.Type.Simple`.
    ///
    /// "Special" relocations handle anything which does not fit into the above category, such as
    /// relocations which write multiple sequences of bits or which need to do unusual arithmetic on
    /// a symbol value. The representation is simply a big enum containing all of these exceptional
    /// cases---see `Reloc.Type.Special`. This representation is in use when
    /// `Reloc.Type.target == .special`.
    const Type = bitpack struct(u18) {
        const none: Reloc.Type = .{ .target = .special, .action = .{ .special = .none } };

        /// Helper function for constructing a "simple" relocation type. This mainly exists to
        /// improve readability in the relocation lowering logic in `addRelocAssumeCapacity`.
        fn simple(type_target: Reloc.Type.Target, action: Reloc.Type.Simple) Reloc.Type {
            assert(type_target != .special);
            return .{ .target = type_target, .action = .{ .simple = action } };
        }

        /// Helper function for constructing a "special" relocation type. This mainly exists to
        /// improve readability in the relocation lowering logic in `addRelocAssumeCapacity`.
        fn special(s: Reloc.Type.Special) Reloc.Type {
            return .{ .target = .special, .action = .{ .special = s } };
        }

        /// See doc comment on `Reloc.Type.Target`.
        target: Reloc.Type.Target,
        /// If `target == .special`, the `special` field is used.
        ///
        /// Otherwise, the `.simple` field is used.
        action: bitpack union {
            simple: Reloc.Type.Simple,
            special: Reloc.Type.Special,
            /// With `target == .ppc`.
            ppc: Reloc.Type.Ppc,
            /// With `target == .avr`: `std.elf.R_AVR`.
            avr: bitpack struct(u13) { kind: u8, _: u5 = 0 },
        },

        /// If a relocation is "special", indicates that using the value `.@"special"`.
        ///
        /// Otherwise (for "simple" relocations), `Reloc.Type.Target` indicates the first step in
        /// computing the relocation---whether we care about the target symbol's absolute address,
        /// its PC-relative address, its PLT entry, etc.
        const Target = enum(u5) {
            /// This is a "special" relocation whose specific type is in the `action.special` field.
            special,

            /// Absolute value of the target symbol.
            abs,
            /// Offset from the relocation itself to the target symbol ("PC-relative").
            rel,

            /// Address of the target symbol's PLT entry.
            ///
            /// If the target symbol does not have a PLT entry, equivalent to `.abs`.
            pltabs,
            /// Offset from the relocation itself to the target symbol's PLT entry ("PC-relative").
            ///
            /// If the target symbol does not have a PLT entry, equivalent to `.rel`.
            pltrel,

            /// Offset of the target TLS symbol from the base of this DSO's own TLS region.
            dtpoff,
            /// Offset of the target TLS symbol from the raw thread pointer.
            tpoff,

            /// Size of the target symbol.
            size,

            /// Address of the GOT entry with key `.{ .symbol = target_symbol }`.
            gotabs_symbol,
            /// Offset from the relocation to the GOT entry with key `.{ .symbol = target_symbol }`.
            gotrel_symbol,
            /// Offset from the GOT base to the GOT entry with key `.{ .symbol = target_symbol }`.
            gotoff_symbol,

            /// Address of the GOT entry with key `.{ .tpoff = target_symbol }`.
            gotabs_tpoff,
            /// Offset from the relocation to the GOT entry with key `.{ .tpoff = target_symbol }`.
            gotrel_tpoff,
            /// Offset from the GOT base to the GOT entry with key `.{ .tpoff = target_symbol }`.
            gotoff_tpoff,

            /// Address of the GOT entry with key `.{ .tlsgd0 = target_symbol }`.
            gotabs_tlsgd,
            /// Offset from the relocation to the GOT entry with key `.{ .tlsgd0 = target_symbol }`.
            gotrel_tlsgd,
            /// Offset from the GOT base to the GOT entry with key `.{ .tlsgd0 = target_symbol }`.
            gotoff_tlsgd,

            /// Address of the GOT entry with key `.{ .tlsdesc0 = target_symbol }`.
            gotabs_tlsdesc,
            /// Offset from the relocation to the GOT entry with key `.{ .tlsdesc0 = target_symbol }`.
            gotrel_tlsdesc,
            /// Offset from the GOT base to the GOT entry with key `.{ .tlsdesc0 = target_symbol }`.
            gotoff_tlsdesc,

            /// PowerPC: what is computed is in the `action.ppc` field too.
            ppc,

            /// AVR: `finalizeAvr` applies it, when it lays out the final file.
            avr,
        };

        /// PowerPC takes any of the usual values apart into halves of 32 bits, of which the lower
        /// one is a number with a sign. An offset in the field of an instruction leaves the bits
        /// around it alone.
        const Ppc = bitpack struct(u13) {
            of: enum(u4) {
                /// The symbol, and how far it is.
                abs,
                rel,
                /// From the base of the table of contents, 0x8000 into the GOT.
                toc,
                /// The GOT entries, from the same place; 32 bits: from the start of the GOT.
                got,
                got_tpoff,
                got_tlsgd,
                tpoff,
                dtpoff,
                /// A jump, over the PLT if it has to be, and behind a function's instructions that
                /// find the table of contents.
                branch,
            },
            part: enum(u4) { whole, lo, hi, ha, high, higha, higher, highera, highest, highesta } = .whole,
            /// 16 bits; the same but the lower two; the offset of `bc`, and of `b`.
            field: enum(u3) { half, ds, b14, b24 } = .half,
            _: u2 = 0,

            fn value(x: Ppc, elf: *const Elf, reloc_target: Reloc.Target, addend: u64, place: u64) u64 {
                const S = struct {
                    fn entry(e: *const Elf, key: GotKey) u64 {
                        const offset = e.got.getIndex(key).? * e.targetPtrSize();
                        return switch (e.identClass()) {
                            .NONE, _ => unreachable,
                            .@"32" => offset,
                            .@"64" => offset -% ppc_toc_bias,
                        };
                    }
                };
                return switch (x.of) {
                    .abs => reloc_target.value(elf),
                    .rel => reloc_target.value(elf) -% place,
                    .toc => reloc_target.value(elf) -% elf.shndx.got.vaddr(elf) -% ppc_toc_bias,
                    .got => S.entry(elf, .{ .symbol = reloc_target.symbol }),
                    .got_tpoff => S.entry(elf, .{ .tpoff = reloc_target.symbol }),
                    .got_tlsgd => S.entry(elf, .{ .tlsgd0 = reloc_target.symbol }),
                    .tpoff => elf.tpOffset(reloc_target.value(elf)),
                    .dtpoff => reloc_target.value(elf) -% elf.dtpBias(),
                    .branch => {
                        if (reloc_target.pltEntry(elf)) |entry| return entry.targetAddr(elf) +% addend -% place;
                        const to = reloc_target.value(elf);
                        // Nobody defines this weak function: go on.
                        if (to == 0) return 4;
                        return to +% elf.ppcLocalEntry(reloc_target) +% addend -% place;
                    },
                } +% addend;
            }

            fn write(x: Ppc, val: u64, long: bool, dest_slice: []u8, target_endian: std.lang.Endian) error{ RelocationMisaligned, RelocationOverflow }!void {
                // Addresses of 32 bits are taken modulo 2^32.
                const signed: i64 = if (long) @bitCast(val) else @as(i32, @bitCast(@as(u32, @truncate(val))));
                const part: i64 = switch (x.part) {
                    .whole, .lo => signed,
                    .hi, .high => signed >> 16,
                    .ha, .higha => (signed +% 0x8000) >> 16,
                    .higher => signed >> 32,
                    .highera => (signed +% 0x8000) >> 32,
                    .highest => signed >> 48,
                    .highesta => (signed +% 0x8000) >> 48,
                };
                switch (x.part) {
                    // Both halves together reach as far as 32 bits with a sign.
                    .hi, .ha => if (long and std.math.cast(i16, part) == null) return error.RelocationOverflow,
                    .whole => switch (x.field) {
                        .half, .ds, .b14 => if (std.math.cast(i16, part) == null) return error.RelocationOverflow,
                        .b24 => if (std.math.cast(i26, part) == null) return error.RelocationOverflow,
                    },
                    else => {},
                }
                if (x.field != .half and part & 3 != 0) return error.RelocationMisaligned;
                const bits: u64 = @bitCast(part);
                switch (x.field) {
                    .half, .ds => {
                        const mask: u16 = if (x.field == .ds) 3 else 0;
                        const old = std.mem.readInt(u16, dest_slice[0..2], target_endian);
                        std.mem.writeInt(u16, dest_slice[0..2], (old & mask) | (@as(u16, @truncate(bits)) & ~mask), target_endian);
                    },
                    .b14, .b24 => {
                        const mask: u32 = if (x.field == .b14) 0xfffc else 0x3ff_fffc;
                        const old = std.mem.readInt(u32, dest_slice[0..4], target_endian);
                        std.mem.writeInt(u32, dest_slice[0..4], (old & ~mask) | (@as(u32, @truncate(bits)) & mask), target_endian);
                    },
                }
            }
        };
        fn avrType(kind: std.elf.R_AVR) Reloc.Type {
            return .{ .target = .avr, .action = .{ .avr = .{ .kind = @intCast(@backingInt(kind)) } } };
        }
        fn ppcType(x: Ppc) Reloc.Type {
            return .{ .target = .ppc, .action = .{ .ppc = x } };
        }

        /// For a "simple" relocation, after the initial value is computed according to
        /// `Reloc.Type.Target`, a `Reloc.Type.Simple` value communicates how to shift, truncate,
        /// and store that value into memory.
        const Simple = bitpack struct(u13) {
            /// The field being written to, represented as a sequence of bits in a backing integer
            /// of 8, 16, 32, or 64 bits.
            ///
            /// The `.@"8"`, `.@"16"`, `.@"32"`, and `.@"64"` fields simply write to all bits of the
            /// backing integer; i.e. the existing value is entirely overwritten.
            ///
            /// Other fields are named like "B[H:L]", where "B" is the backing integer type, and
            /// "H" and "L" are the indices of the highest and lowest bits in the bit field (in
            /// other words, an inclusive bit range). This notation was chosen because it seems to
            /// be one of the more common ways that bit relocations are written in ABIs.
            ///
            /// e.g. 8[6:3] writes the relocated value to this 4-bit field in an 8-bit integer:
            ///
            ///        MSB ___ ### ### ### ### ___ ___ ___ LSB
            ///             7   6   5   4   3   2   1   0
            ///                       bit index
            ///
            /// This enum is not intended to be able to represent every possible bit field in the
            /// backing integer types. Instead, to keep `Reloc.Type` compact, fields are added to
            /// this enum only as needed. If the enum ever becomes full, some lesser-used tags can
            /// have their handling moved into `Reloc.Type.Special` to free up space.
            dest: enum(u6) {
                @"8",
                @"16",
                @"32",
                @"64",

                @"16[11:0]",
                @"32[4:0]",
                @"32[5:0]",
                @"32[6:0]",
                @"32[9:0]",
                @"32[10:0]",
                @"32[11:0]",
                @"32[12:0]",
                @"32[18:0]",
                @"32[21:0]",
                @"32[21:10]",
                @"32[24:5]",
                @"32[25:10]",
                @"32[29:0]",

                /// Returns `true` iff `dest` writes a full address for the target.
                ///
                /// i.e. checks for `.@"32"` on 32-bit targets; for `.@"64"` on 64-bit targets.
                fn isAddr(dest: @This(), elf: *const Elf) bool {
                    return switch (elf.identClass()) {
                        .NONE, _ => unreachable,
                        .@"32" => dest == .@"32",
                        .@"64" => dest == .@"64",
                    };
                }
            },

            /// After the relocation value is shifted (see `shift`), it is truncated to the size of
            /// the bit field (see `dest`). This field specifies whether the linker will check for,
            /// and error in the case of, truncated bits (in other words, relocation overflow).
            cast: enum(u2) {
                /// Do not perform any check when truncating unused bits.
                trunc,
                /// Error if the truncated value cannot be zero-extended back to the original value,
                /// i.e. if the truncated value is different when interpreted as unsigned.
                unsigned,
                /// Error if the truncated value cannot be sign-extended back to the original value.
                /// i.e. if the truncated value is different when interpreted as signed.
                signed,
            },

            /// The relocation value (computed based on the `Reloc.Type.Target`) gets shifted to the
            /// right by this amount. By default, the shifted-out bits can be anything, but tags
            /// ending in "_exact" introduce a check that the shifted-out bits are all zeroes (an
            /// error is emitted if not), similar to the behavior of `@shrExact`.
            shift: enum(u5) {
                @"0",
                @"1_exact",
                @"2_exact",
                @"10",
                @"12",
                @"22",
                @"32",
                @"42",
                @"52",
            },

            /// Given a value (computed based on the `Reloc.Type.Target`), applies the shift and
            /// truncation operations specified by `s`, then writes the result to the start of
            /// `dest_slice` as specified by `s.dest`.
            fn write(
                s: Reloc.Type.Simple,
                val: u64,
                dest_slice: []u8,
                target_endian: std.lang.Endian,
            ) error{ RelocationMisaligned, RelocationOverflow }!void {
                const shift: u6, const shift_exact: bool = switch (s.shift) {
                    .@"0" => .{ 0, false },
                    .@"1_exact" => .{ 1, true },
                    .@"2_exact" => .{ 2, true },
                    .@"10" => .{ 10, false },
                    .@"12" => .{ 12, false },
                    .@"22" => .{ 22, false },
                    .@"32" => .{ 32, false },
                    .@"42" => .{ 42, false },
                    .@"52" => .{ 52, false },
                };

                if (shift_exact and (val >> shift) << shift != val) {
                    return error.RelocationMisaligned;
                }

                const dest_word_bits: u8, const dest_high_bit: u6, const dest_low_bit: u6 = switch (s.dest) {
                    // zig fmt: off
                    .@"8"  => .{  8,  7, 0 },
                    .@"16" => .{ 16, 15, 0 },
                    .@"32" => .{ 32, 31, 0 },
                    .@"64" => .{ 64, 63, 0 },
                    .@"16[11:0]"  => .{ 16, 11,  0 },
                    .@"32[4:0]"   => .{ 32,  4,  0 },
                    .@"32[5:0]"   => .{ 32,  5,  0 },
                    .@"32[6:0]"   => .{ 32,  6,  0 },
                    .@"32[9:0]"   => .{ 32,  9,  0 },
                    .@"32[10:0]"  => .{ 32, 10,  0 },
                    .@"32[11:0]"  => .{ 32, 11,  0 },
                    .@"32[12:0]"  => .{ 32, 12,  0 },
                    .@"32[18:0]"  => .{ 32, 18,  0 },
                    .@"32[21:0]"  => .{ 32, 21,  0 },
                    .@"32[21:10]" => .{ 32, 21, 10 },
                    .@"32[24:5]"  => .{ 32, 24,  5 },
                    .@"32[25:10]" => .{ 32, 25, 10 },
                    .@"32[29:0]"  => .{ 32, 29,  0 },
                    // zig fmt: on
                };

                // The number of bits we are truncating from the full 64-bit relocation value.
                const trunc_bits: u6 = 63 - dest_high_bit + dest_low_bit;

                // When we shift, whether we do an arithmetic or logical shift depends on what cast
                // behavior we are going to use. If we'll be doing a signed int cast, we must shift
                // in sign bits so that we don't incorrectly cause a failure, and vice versa for an
                // unsigned int cast. Either is fine when truncating (here we pick logical shift).
                const shifted_val: u64 = switch (s.cast) {
                    .trunc => val >> shift,
                    inline else => |cast| shifted: {
                        const ShiftInt = if (cast == .signed) i64 else u64;
                        const x: ShiftInt = @bitCast(val);
                        const shifted: ShiftInt = x >> shift;

                        if ((shifted << trunc_bits) >> trunc_bits != shifted) {
                            return error.RelocationOverflow;
                        }

                        break :shifted @bitCast(shifted);
                    },
                };

                // Create a bit-mask for the field being populated, e.g. 8[3:1] -> 0b00001110
                const field_mask = (~@as(u64, 0) >> trunc_bits) << dest_low_bit;

                // Shift and mask the value to be in the correct bits, leaving the others zeroed.
                const masked_field: u64 = (shifted_val << dest_low_bit) & field_mask;

                // Now we just need to actually apply the relocation by loading a word, replacing
                // the field bits with those in `masked_field`, and storing the result back.
                switch (dest_word_bits) {
                    inline 8, 16, 32, 64 => |bits| {
                        const word_slice = dest_slice[0..@divExact(bits, 8)];
                        const Int = @Int(.unsigned, bits);
                        const old: u64 = std.mem.readInt(Int, word_slice, target_endian);
                        const new: u64 = (old & ~field_mask) | masked_field;
                        std.mem.writeInt(Int, word_slice, @intCast(new), target_endian);
                    },
                    else => unreachable,
                }
            }
        };

        /// Enum representing "special" relocation types, i.e. those which cannot be represented
        /// just with `Reloc.Type.Target` and `Reloc.Type.Simple`. These relocations have completely
        /// custom handling in the `Reloc.Type.Special.applyInner` function.
        const Special = enum(u13) {
            none,

            larch_pcala_hi20,
            larch_pcala64_lo20,
            larch_pcala64_hi12,
            larch_b21,
            larch_b26,
            larch_call36,
            larch_got_pcala_hi20,
            larch_got_pcala64_lo20,
            larch_got_pcala64_hi12,
            larch_got_tpoff_pcala_hi20,

            sparc_olo10,
            sparc_hix22,
            sparc_le_hix22,
            sparc_wdisp10,
            sparc_wdisp16,
            sparc_got_op_lox10,
            sparc_got_op_hix22,

            x86_64_gotpc32_tlsdesc,
            x86_64_tlsdesc_call,

            /// sBPF `R_SBF_64_64`: the 64-bit value `S + A` is split across the two
            /// 8-byte instruction slots of an `lddw` pair. The low 32 bits go into the
            /// first slot's imm field (bytes [4..8)) and the high 32 bits into the
            /// following slot's imm field (bytes [12..16)); the opcode/registers in
            /// bytes [0..4) and [8..12) are left untouched (FEAT-001 PC2).
            sbf_lddw,
            /// sBPF: the imm field of a call of a function of this program, see `sbf_call`.
            sbf_call,

            // One for each of `link.arm.Kind`, with its name.
            arm_branch,
            arm_thumb_branch,
            arm_thumb_jump19,
            arm_thumb_jump11,
            arm_thumb_jump8,
            arm_movw,
            arm_movt,
            arm_movw_pc,
            arm_movt_pc,
            arm_thumb_movw,
            arm_thumb_movt,
            arm_thumb_movw_pc,
            arm_thumb_movt_pc,
            arm_prel31,

            /// `R_386_GOTOFF`: the offset of the symbol from the start of the GOT.
            i386_gotoff,
            /// `R_386_GOT32` and `R_386_GOT32X`: the offset of the GOT entry of the symbol from the
            /// start of the GOT or, if the instruction has no base register, its address.
            i386_got32,

            /// `R_390_GOT20` and `R_390_GOTPLT20`: the offset of the GOT entry of the symbol from
            /// the start of the GOT, in a displacement of 20 bits.
            s390_got20,
            /// `R_390_TLS_GOTIE20`: the same for the entry with the offset from the thread pointer.
            s390_gotie20,
            /// `R_390_GOTOFF64`: the offset of the symbol from the start of the GOT.
            s390_gotoff64,

            // One for each of `link.mips.Kind`, with its name.
            mips_jump26,
            mips_hi16,
            mips_lo16,
            mips_higher,
            mips_highest,
            mips_pc16,
            mips_pc21,
            mips_pc26,
            mips_pc19,
            mips_pc18,
            mips_pchi16,
            mips_pclo16,
            mips_gprel16,
            mips_gprel32,
            mips_gprel64,
            mips_gpneg_hi,
            mips_gpneg_lo,
            mips_gpdisp_hi,
            mips_gpdisp_lo,
            mips_got,
            mips_got_hi,
            mips_got_lo,
            mips_got_sum,
            mips_got_tprel,
            mips_got_gd,
            mips_ofst,
            mips_tprel_hi,
            mips_tprel_lo,
            mips_dtprel_hi,
            mips_dtprel_lo,

            fn fromMips(kind: link.mips.Kind) Special {
                return switch (kind) {
                    inline else => |k| @field(Special, "mips_" ++ @tagName(k)),
                };
            }
            fn toMips(s: Special) ?link.mips.Kind {
                return switch (s) {
                    inline else => |x| comptime if (std.mem.startsWith(u8, @tagName(x), "mips_"))
                        @field(link.mips.Kind, @tagName(x)["mips_".len..])
                    else
                        null,
                };
            }

            fn fromArm(kind: link.arm.Kind) Special {
                return switch (kind) {
                    inline else => |k| @field(Special, "arm_" ++ @tagName(k)),
                };
            }
            fn toArm(s: Special) ?link.arm.Kind {
                return switch (s) {
                    inline else => |x| comptime if (std.mem.startsWith(u8, @tagName(x), "arm_"))
                        @field(link.arm.Kind, @tagName(x)["arm_".len..])
                    else
                        null,
                };
            }

            /// May return a further simple relocation to be applied.
            fn applyInner(
                s: Reloc.Type.Special,
                elf: *Elf,
                reloc_target: Reloc.Target,
                reloc_addend: Reloc.Addend,
                dest_vaddr: u64,
                dest_slice: []u8,
            ) error{ RelocationMisaligned, RelocationOverflow }!?struct { Reloc.Type, Reloc.Addend } {
                if (s.toArm()) |kind| {
                    const plt_entry = if (kind.calls()) reloc_target.pltEntry(elf) else null;
                    const address = if (plt_entry) |x| address: {
                        const code = x.targetAddr(elf);
                        // `bl` can change to ARM code, as which the entry is made; jumps cannot.
                        const jumps = switch (kind) {
                            .thumb_branch => dest_slice[3] & 0x40 == 0,
                            .thumb_jump19 => true,
                            else => false,
                        };
                        break :address if (jumps) (code - arm_plt_way_in) | 1 else code;
                    } else reloc_target.value(elf);
                    try link.arm.apply(kind, dest_slice, address +% reloc_addend.unsigned, dest_vaddr, address == 0);
                    return null;
                }
                if (s.toMips()) |kind| {
                    const a = reloc_addend.unsigned;
                    const gp = elf.shndx.got.vaddr(elf) +% link.mips.gp_offset;
                    const address: u64 = switch (kind.base()) {
                        .call => if (reloc_target.pltEntry(elf)) |x| x.targetAddr(elf) else reloc_target.value(elf),
                        .address, .from_gp, .to_gp, .tprel, .dtprel => reloc_target.value(elf),
                        .gp, .got, .got_sum, .got_tprel, .got_gd, .addend => 0, // not needed
                    };
                    try link.mips.apply(kind, dest_slice, switch (kind.base()) {
                        .address, .call => address +% a,
                        .from_gp => address +% a -% gp,
                        .to_gp => gp -% (address +% a),
                        .gp => gp +% a,
                        .addend => a,
                        .got => elf.mipsGotOffset(.{ .symbol = reloc_target.symbol }),
                        .got_sum => sum: {
                            const key: GotKey = .{ .sum = .{ .target = reloc_target, .addend = reloc_addend.signed } };
                            // Nothing else updates it when the target moves.
                            elf.updateGotEntry(elf.got.getIndex(key).?);
                            break :sum elf.mipsGotOffset(key);
                        },
                        .got_tprel => elf.mipsGotOffset(.{ .tpoff = reloc_target.symbol }),
                        .got_gd => elf.mipsGotOffset(.{ .tlsgd0 = reloc_target.symbol }),
                        .tprel => elf.tpOffset(address) +% a,
                        .dtprel => address +% a -% link.mips.dtp_offset,
                    }, dest_vaddr, address == 0, elf.identClass() == .@"64", elf.targetEndian());
                    return null;
                }
                switch (s) {
                    else => unreachable, // above
                    .none => unreachable,
                    .i386_gotoff => {
                        const val = reloc_target.value(elf) +% reloc_addend.unsigned -% elf.shndx.got.vaddr(elf);
                        std.mem.writeInt(u32, dest_slice[0..4], @truncate(val), .little);
                    },
                    .s390_gotoff64 => {
                        const val = reloc_target.value(elf) +% reloc_addend.unsigned -% elf.shndx.got.vaddr(elf);
                        std.mem.writeInt(u64, dest_slice[0..8], val, .big);
                    },
                    .s390_got20, .s390_gotie20 => {
                        const index = switch (s) {
                            .s390_got20 => elf.got.getIndex(.{ .symbol = reloc_target.symbol }).?,
                            else => elf.got.getIndex(.{ .tpoff = reloc_target.symbol }).?,
                        };
                        const val: i64 = @bitCast((index * elf.targetPtrSize()) +% reloc_addend.unsigned);
                        const disp = std.math.cast(i20, val) orelse return error.RelocationOverflow;
                        const bits: u20 = @bitCast(disp);
                        // The base register, the low 12 bits, the high 8 bits, and the opcode.
                        const old = std.mem.readInt(u32, dest_slice[0..4], .big);
                        std.mem.writeInt(u32, dest_slice[0..4], (old & 0xf000_00ff) |
                            (@as(u32, @as(u12, @truncate(bits))) << 16) |
                            (@as(u32, bits >> 12) << 8), .big);
                    },
                    .i386_got32 => unreachable, // needs the byte before it, see `Reloc.applyInner`
                    .larch_pcala_hi20 => {
                        const val = reloc_target.value(elf) +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.J20 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_4 = elf.targetLoad(inst).b0_4,
                            .j20 = link.loongarch.pcalaHi20(val, dest_vaddr),
                            .b25_31 = elf.targetLoad(inst).b25_31,
                        });
                    },
                    .larch_pcala64_lo20 => {
                        const val = reloc_target.value(elf) +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.J20 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_4 = elf.targetLoad(inst).b0_4,
                            .j20 = link.loongarch.pcala64Lo20(val, dest_vaddr),
                            .b25_31 = elf.targetLoad(inst).b25_31,
                        });
                    },
                    .larch_pcala64_hi12 => {
                        const val = reloc_target.value(elf) +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.K12 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_9 = elf.targetLoad(inst).b0_9,
                            .k12 = link.loongarch.pcala64Hi12(val, dest_vaddr),
                            .b22_31 = elf.targetLoad(inst).b22_31,
                        });
                    },
                    .larch_b21, .larch_b26, .larch_call36 => {
                        const target_vaddr = if (reloc_target.pltEntry(elf)) |plt_entry|
                            plt_entry.targetAddr(elf)
                        else
                            reloc_target.value(elf);
                        const jump_offset: i64 = @bitCast(target_vaddr +% reloc_addend.unsigned -% dest_vaddr);
                        if ((jump_offset >> 2) << 2 != jump_offset) {
                            return error.RelocationMisaligned;
                        }
                        const shifted_jump_offset: i64 = @shrExact(jump_offset, 2);
                        switch (s) {
                            .larch_b21 => {
                                if ((shifted_jump_offset << (64 - 21)) >> (64 - 21) != shifted_jump_offset) {
                                    return error.RelocationOverflow;
                                }
                                const truncated: i21 = @intCast(shifted_jump_offset);
                                const parts: bitpack struct { lo16: u16, hi5: u5 } = @bitCast(truncated);
                                const inst: *align(1) link.loongarch.D5K16 = @ptrCast(dest_slice[0..4]);
                                elf.targetStore(inst, .{
                                    .d5 = parts.hi5,
                                    .b5_9 = elf.targetLoad(inst).b5_9,
                                    .k16 = parts.lo16,
                                    .b26_31 = elf.targetLoad(inst).b26_31,
                                });
                            },
                            .larch_b26 => {
                                if ((shifted_jump_offset << (64 - 26)) >> (64 - 26) != shifted_jump_offset) {
                                    return error.RelocationOverflow;
                                }
                                const truncated: i26 = @intCast(shifted_jump_offset);
                                const parts: bitpack struct { lo16: u16, hi10: u10 } = @bitCast(truncated);
                                const inst: *align(1) link.loongarch.D10K16 = @ptrCast(dest_slice[0..4]);
                                elf.targetStore(inst, .{
                                    .d10 = parts.hi10,
                                    .k16 = parts.lo16,
                                    .b26_31 = elf.targetLoad(inst).b26_31,
                                });
                            },
                            .larch_call36 => {
                                // The allowed range of destination addresses here is non-trivial:
                                // [PC - 128 GiB - 0x20_000, PC + 128 GiB - 0x20_000 - 4]
                                const gib = 1024 * 1024 * 1024;
                                if (jump_offset < -128 * gib - 0x20_000 or
                                    jump_offset > 128 * gib - 0x20_000 - 4)
                                {
                                    return error.RelocationOverflow;
                                }
                                // The values we write into the instructions are a little weird too:
                                const hi: i20 = @intCast((shifted_jump_offset +% 0x8000) >> 16);
                                const lo: i16 = @truncate(shifted_jump_offset);

                                const inst0: *align(1) link.loongarch.J20 = @ptrCast(dest_slice[0..4]);
                                const inst1: *align(1) link.loongarch.K16 = @ptrCast(dest_slice[4..8]);

                                const old0 = elf.targetLoad(inst0);
                                elf.targetStore(inst0, .{ .b0_4 = old0.b0_4, .j20 = @bitCast(hi), .b25_31 = old0.b25_31 });

                                const old1 = elf.targetLoad(inst1);
                                elf.targetStore(inst1, .{ .b0_9 = old1.b0_9, .k16 = @bitCast(lo), .b26_31 = old1.b26_31 });
                            },
                            else => unreachable,
                        }
                    },

                    .larch_got_pcala_hi20, .larch_got_tpoff_pcala_hi20 => {
                        const got_vaddr = elf.shndx.got.vaddr(elf);
                        const got_index = if (s == .larch_got_pcala_hi20)
                            elf.got.getIndex(.{ .symbol = reloc_target.symbol }).?
                        else
                            elf.got.getIndex(.{ .tpoff = reloc_target.symbol }).?;
                        const got_offset = got_index * elf.targetPtrSize();
                        const val = got_vaddr +% got_offset +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.J20 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_4 = elf.targetLoad(inst).b0_4,
                            .j20 = link.loongarch.pcalaHi20(val, dest_vaddr),
                            .b25_31 = elf.targetLoad(inst).b25_31,
                        });
                    },
                    .larch_got_pcala64_lo20 => {
                        const got_vaddr = elf.shndx.got.vaddr(elf);
                        const got_offset = elf.got.getIndex(.{ .symbol = reloc_target.symbol }).? * elf.targetPtrSize();
                        const val = got_vaddr +% got_offset +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.J20 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_4 = elf.targetLoad(inst).b0_4,
                            .j20 = link.loongarch.pcala64Lo20(val, dest_vaddr),
                            .b25_31 = elf.targetLoad(inst).b25_31,
                        });
                    },
                    .larch_got_pcala64_hi12 => {
                        const got_vaddr = elf.shndx.got.vaddr(elf);
                        const got_offset = elf.got.getIndex(.{ .symbol = reloc_target.symbol }).? * elf.targetPtrSize();
                        const val = got_vaddr +% got_offset +% reloc_addend.unsigned;
                        const inst: *align(1) link.loongarch.K12 = @ptrCast(dest_slice[0..4]);
                        elf.targetStore(inst, .{
                            .b0_9 = elf.targetLoad(inst).b0_9,
                            .k12 = link.loongarch.pcala64Hi12(val, dest_vaddr),
                            .b22_31 = elf.targetLoad(inst).b22_31,
                        });
                    },

                    .sparc_olo10 => {
                        const addends = reloc_addend.sparc_olo10;
                        const lo10: i64 = @as(u10, @truncate(reloc_target.value(elf) +% addends.a));
                        const simm13 = std.math.cast(i13, lo10 + addends.o) orelse return error.RelocationOverflow;
                        const dest_ptr: *align(1) bitpack struct(u32) {
                            simm13: u13,
                            b13_31: u19,
                        } = @ptrCast(dest_slice);
                        elf.targetStore(dest_ptr, .{
                            .simm13 = @bitCast(simm13),
                            .b13_31 = elf.targetLoad(dest_ptr).b13_31,
                        });
                    },
                    .sparc_hix22 => {
                        const dest_ptr: *align(1) bitpack struct(u32) {
                            imm22: u22,
                            b22_31: u10,
                        } = @ptrCast(dest_slice);
                        elf.targetStore(dest_ptr, .{
                            .imm22 = @truncate(~(reloc_target.value(elf) +% reloc_addend.unsigned) >> 10),
                            .b22_31 = elf.targetLoad(dest_ptr).b22_31,
                        });
                    },
                    .sparc_le_hix22 => {
                        const tls_phndx = elf.getNode(elf.ni.tls.unwrap().?).segment;
                        const tls_size: u64 = switch (elf.phdrSlice()) {
                            inline else => |phdr| tls_size: {
                                assert(elf.targetLoad(&phdr[tls_phndx].type) == .TLS);
                                break :tls_size elf.targetLoad(&phdr[tls_phndx].memsz);
                            },
                        };
                        const dest_ptr: *align(1) bitpack struct(u32) {
                            imm22: u22,
                            b22_31: u10,
                        } = @ptrCast(dest_slice);
                        elf.targetStore(dest_ptr, .{
                            .imm22 = @truncate(~(reloc_target.value(elf) +% reloc_addend.unsigned -% tls_size) >> 10),
                            .b22_31 = elf.targetLoad(dest_ptr).b22_31,
                        });
                    },
                    .sbf_lddw => {
                        const val = reloc_target.value(elf) +% reloc_addend.unsigned;
                        bpfLddwSplit(val, dest_slice, elf.targetEndian());
                    },
                    .sbf_call => {
                        const val = reloc_target.value(elf) +% reloc_addend.unsigned;
                        std.mem.writeInt(i32, dest_slice[4..8], try bpfCallImm(val, dest_vaddr), elf.targetEndian());
                    },
                    .sparc_wdisp16, .sparc_wdisp10 => {
                        const target_vaddr = if (reloc_target.pltEntry(elf)) |plt_entry|
                            plt_entry.targetAddr(elf)
                        else
                            reloc_target.value(elf);
                        const jump_offset: i64 = @bitCast(target_vaddr +% reloc_addend.unsigned -% dest_vaddr);
                        if ((jump_offset >> 2) << 2 != jump_offset) {
                            return error.RelocationMisaligned;
                        }
                        const shifted_jump_offset: i64 = @shrExact(jump_offset, 2);
                        switch (s) {
                            .sparc_wdisp10 => {
                                if ((shifted_jump_offset << (64 - 10)) >> (64 - 10) != shifted_jump_offset) {
                                    return error.RelocationOverflow;
                                }
                                const truncated: i10 = @intCast(shifted_jump_offset);
                                const parts: bitpack struct { lo8: u8, hi2: u2 } = @bitCast(truncated);
                                const inst: *align(1) bitpack struct(u32) {
                                    b0_4: u5,
                                    disp10: u8,
                                    b13_18: u6,
                                    d2: u2,
                                    b21_31: u11,
                                } = @ptrCast(dest_slice[0..4]);
                                elf.targetStore(inst, .{
                                    .b0_4 = elf.targetLoad(inst).b0_4,
                                    .disp10 = parts.lo8,
                                    .b13_18 = elf.targetLoad(inst).b13_18,
                                    .d2 = parts.hi2,
                                    .b21_31 = elf.targetLoad(inst).b21_31,
                                });
                            },
                            .sparc_wdisp16 => {
                                if ((shifted_jump_offset << (64 - 16)) >> (64 - 16) != shifted_jump_offset) {
                                    return error.RelocationOverflow;
                                }
                                const truncated: i16 = @intCast(shifted_jump_offset);
                                const parts: bitpack struct { lo14: u14, hi2: u2 } = @bitCast(truncated);
                                const inst: *align(1) bitpack struct(u32) {
                                    disp14: u14,
                                    b14_19: u6,
                                    d2: u2,
                                    b22_31: u10,
                                } = @ptrCast(dest_slice[0..4]);
                                elf.targetStore(inst, .{
                                    .disp14 = parts.lo14,
                                    .b14_19 = elf.targetLoad(inst).b14_19,
                                    .d2 = parts.hi2,
                                    .b22_31 = elf.targetLoad(inst).b22_31,
                                });
                            },
                            else => unreachable,
                        }
                    },

                    .sparc_got_op_lox10 => {
                        const got_offset = elf.got.getIndex(.{ .symbol = reloc_target.symbol }).? * elf.targetPtrSize();
                        const dest_ptr: *align(1) bitpack struct(u32) {
                            imm13: u13,
                            b13_31: u19,
                        } = @ptrCast(dest_slice);
                        elf.targetStore(dest_ptr, .{
                            .imm13 = @as(u10, @truncate(got_offset)),
                            .b13_31 = elf.targetLoad(dest_ptr).b13_31,
                        });
                    },
                    .sparc_got_op_hix22 => {
                        const got_offset = elf.got.getIndex(.{ .symbol = reloc_target.symbol }).? * elf.targetPtrSize();
                        const dest_ptr: *align(1) bitpack struct(u32) {
                            imm22: u22,
                            b22_31: u10,
                        } = @ptrCast(dest_slice);
                        elf.targetStore(dest_ptr, .{
                            .imm22 = @truncate(got_offset >> 10),
                            .b22_31 = elf.targetLoad(dest_ptr).b22_31,
                        });
                    },

                    .x86_64_gotpc32_tlsdesc => {
                        const Rex = bitpack struct(u8) {
                            b: u1,
                            x: u1,
                            r: u1,
                            w: u1,
                            encoded: u4 = 0b0100,
                        };
                        const ModRm = bitpack struct(u8) { rm: u3, r: u3, mod: u2 };
                        const inst = (dest_slice.ptr - 3)[0..3];
                        const rex: Rex = @fromBackingInt(inst[0]);
                        const mod_rm: ModRm = @fromBackingInt(inst[2]);
                        // TODO error reporting instead of assert/unreachable
                        assert(rex.x == 0 and rex.w == 1 and rex.encoded == 0b0100);
                        const reg_ext, const reg = switch (inst[1]) { // opcode
                            else => unreachable,
                            0xc7 => reg: { // movq $???, %rax
                                assert(mod_rm.mod == 0b11); // register
                                assert(mod_rm.r == 0b000); // group opcode
                                break :reg .{ rex.b, mod_rm.rm };
                            },
                            0x8d => reg: { // leaq ???(%rip), %rax
                                assert(mod_rm.mod == 0b00 and mod_rm.rm == 0b101); // rip-relative
                                break :reg .{ rex.r, mod_rm.r };
                            },
                        };
                        switch (reloc_target.classifyValue(elf)) {
                            .static => {
                                inst.* = .{ // movq $???, %reg
                                    @backingInt(Rex{ .b = reg_ext, .x = 0, .r = 0, .w = 1 }),
                                    0xc7,
                                    @backingInt(ModRm{
                                        .rm = reg,
                                        .r = 0b000, // group opcode
                                        .mod = 0b11, // register
                                    }),
                                };
                                return .{ .simple(
                                    .tpoff,
                                    .{ .dest = .@"32", .cast = .signed, .shift = .@"0" },
                                ), .{ .unsigned = 0 } };
                            },
                            .static_relative => unreachable,
                            .dynamic => {
                                inst.* = .{ // leaq ???(%rip), %reg
                                    @backingInt(Rex{ .b = 0, .x = 0, .r = reg_ext, .w = 1 }),
                                    0x8d,
                                    @backingInt(ModRm{
                                        .rm = 0b101, // rip-relative
                                        .r = reg,
                                        .mod = 0b00, // rip-relative
                                    }),
                                };
                                return .{ .simple(
                                    .gotrel_tlsdesc,
                                    .{ .dest = .@"32", .cast = .signed, .shift = .@"0" },
                                ), reloc_addend };
                            },
                        }
                    },
                    .x86_64_tlsdesc_call => switch (reloc_target.classifyValue(elf)) {
                        .static => dest_slice[0..2].* = .{
                            0x66, 0x90, // nopw
                        },
                        .static_relative => unreachable,
                        .dynamic => dest_slice[0..2].* = .{
                            0xff, 0x10, // callq *(%rax)
                        },
                    },
                }
                return null;
            }
        };

        /// The lower 12 bits of an address, which are the same wherever the output is loaded. (The
        /// rest comes from an instruction that knows its own address, or is refused by itself.)
        fn isPageOffset(t: Reloc.Type, elf: *const Elf) bool {
            const action = t.action.simple;
            return elf.ehdrMachine() == .LOONGARCH and action.dest == .@"32[21:10]" and action.shift == .@"0";
        }

        fn needsGotEntry(t: Reloc.Type) ?enum { symbol, sum, tpoff, tlsgd, tlsdesc } {
            return switch (t.target) {
                .abs,
                .rel,
                .pltabs,
                .pltrel,
                .dtpoff,
                .tpoff,
                .size,
                => null,

                .gotabs_symbol, .gotrel_symbol, .gotoff_symbol => .symbol,
                .gotabs_tpoff, .gotrel_tpoff, .gotoff_tpoff => .tpoff,
                .gotabs_tlsgd, .gotrel_tlsgd, .gotoff_tlsgd => .tlsgd,
                .gotabs_tlsdesc, .gotrel_tlsdesc, .gotoff_tlsdesc => .tlsdesc,

                .avr => null,
                .ppc => switch (t.action.ppc.of) {
                    .got => .symbol,
                    .got_tpoff => .tpoff,
                    .got_tlsgd => .tlsgd,
                    .abs, .rel, .toc, .tpoff, .dtpoff, .branch => null,
                },

                .special => switch (t.action.special) {
                    .none => unreachable,

                    .larch_pcala_hi20,
                    .larch_pcala64_lo20,
                    .larch_pcala64_hi12,
                    .larch_b21,
                    .larch_b26,
                    .larch_call36,
                    .arm_branch,
                    .arm_thumb_branch,
                    .arm_thumb_jump19,
                    .arm_thumb_jump11,
                    .arm_thumb_jump8,
                    .arm_movw_pc,
                    .arm_movt_pc,
                    .arm_thumb_movw_pc,
                    .arm_thumb_movt_pc,
                    .arm_prel31,
                    .arm_movw,
                    .arm_movt,
                    .arm_thumb_movw,
                    .arm_thumb_movt,
                    .sbf_lddw,
                    .i386_gotoff,
                    .s390_gotoff64,
                    .mips_jump26, .mips_hi16, .mips_lo16, .mips_higher, .mips_highest, .mips_pc16,
                    .mips_pc21, .mips_pc26, .mips_pc19, .mips_pc18, .mips_pchi16, .mips_pclo16,
                    .mips_gprel16, .mips_gprel32, .mips_gprel64, .mips_gpneg_hi, .mips_gpneg_lo,
                    .mips_gpdisp_hi, .mips_gpdisp_lo, .mips_ofst, .mips_tprel_hi, .mips_tprel_lo,
                    .mips_dtprel_hi, .mips_dtprel_lo,
                    .sbf_call,
                    .sparc_olo10,
                    .sparc_hix22,
                    .sparc_le_hix22,
                    .sparc_wdisp10,
                    .sparc_wdisp16,
                    .x86_64_tlsdesc_call,
                    => null,

                    .larch_got_pcala_hi20,
                    .larch_got_pcala64_lo20,
                    .larch_got_pcala64_hi12,
                    .sparc_got_op_lox10,
                    .sparc_got_op_hix22,
                    .i386_got32,
                    .s390_got20,
                    .mips_got,
                    .mips_got_hi,
                    .mips_got_lo,
                    => .symbol,

                    .mips_got_sum => .sum,
                    .mips_got_gd => .tlsgd,

                    .larch_got_tpoff_pcala_hi20, .s390_gotie20, .mips_got_tprel => .tpoff,

                    .x86_64_gotpc32_tlsdesc => .tlsdesc,
                },
            };
        }

        fn dependsOnGotAddress(t: Reloc.Type, reloc_target: Reloc.Target, elf: *const Elf) bool {
            return switch (t.target) {
                .abs,
                .rel,
                .pltabs,
                .pltrel,
                .dtpoff,
                .tpoff,
                .size,
                => false,

                .gotabs_symbol,
                .gotrel_symbol,
                .gotabs_tpoff,
                .gotrel_tpoff,
                .gotabs_tlsgd,
                .gotrel_tlsgd,
                .gotabs_tlsdesc,
                .gotrel_tlsdesc,
                => true,

                .gotoff_symbol,
                .gotoff_tpoff,
                .gotoff_tlsgd,
                .gotoff_tlsdesc,
                => false,

                .ppc => t.action.ppc.of == .toc,
                .avr => false,

                .special => switch (t.action.special) {
                    .none => unreachable,

                    .larch_pcala_hi20,
                    .larch_pcala64_lo20,
                    .larch_pcala64_hi12,
                    .larch_b21,
                    .larch_b26,
                    .larch_call36,
                    .arm_branch,
                    .arm_thumb_branch,
                    .arm_thumb_jump19,
                    .arm_thumb_jump11,
                    .arm_thumb_jump8,
                    .arm_movw_pc,
                    .arm_movt_pc,
                    .arm_thumb_movw_pc,
                    .arm_thumb_movt_pc,
                    .arm_prel31,
                    .arm_movw,
                    .arm_movt,
                    .arm_thumb_movw,
                    .arm_thumb_movt,
                    .sbf_lddw,
                    .sbf_call,
                    .mips_jump26, .mips_hi16, .mips_lo16, .mips_higher, .mips_highest, .mips_pc16,
                    .mips_pc21, .mips_pc26, .mips_pc19, .mips_pc18, .mips_pchi16, .mips_pclo16,
                    .mips_got, .mips_got_hi, .mips_got_lo, .mips_got_sum, .mips_got_tprel,
                    .mips_got_gd, .mips_ofst, .mips_tprel_hi, .mips_tprel_lo, .mips_dtprel_hi,
                    .mips_dtprel_lo,
                    .sparc_olo10,
                    .sparc_hix22,
                    .sparc_le_hix22,
                    .sparc_wdisp10,
                    .sparc_wdisp16,
                    .x86_64_tlsdesc_call,
                    => false,

                    .larch_got_pcala_hi20,
                    .larch_got_pcala64_lo20,
                    .larch_got_pcala64_hi12,
                    .larch_got_tpoff_pcala_hi20,
                    .sparc_got_op_lox10,
                    .sparc_got_op_hix22,
                    .i386_gotoff,
                    .i386_got32,
                    .s390_gotoff64,
                    .mips_gprel16, .mips_gprel32, .mips_gprel64, .mips_gpneg_hi, .mips_gpneg_lo,
                    .mips_gpdisp_hi, .mips_gpdisp_lo,
                    => true,

                    .s390_got20, .s390_gotie20 => false,

                    .x86_64_gotpc32_tlsdesc => switch (reloc_target.classifyValue(elf)) {
                        .static => false,
                        .static_relative => unreachable,
                        .dynamic => true,
                    },
                },
            };
        }

        /// Whether this is part of a jump or a call: it says nothing about who compares addresses.
        fn isBranch(t: Reloc.Type) bool {
            return switch (t.target) {
                .pltrel => true,
                .ppc => t.action.ppc.of == .branch,
                .special => switch (t.action.special) {
                    .larch_b21,
                    .larch_b26,
                    .larch_call36,
                    .sparc_wdisp10,
                    .sparc_wdisp16,
                    .mips_jump26,
                    .mips_pc16,
                    .mips_pc21,
                    .mips_pc26,
                    => true,
                    else => false,
                },
                else => false,
            };
        }

        fn dependsOnTlsSize(t: Reloc.Type, reloc_target: Reloc.Target, elf: *const Elf) bool {
            // sBPF has no TLS at all (single-threaded on-chain code), so no
            // relocation can depend on a TLS block size. Return false before
            // consulting targetTlsVariant (which is `unreachable` for BPF).
            if (elf.ehdrMachine() == .BPF or elf.ehdrMachine() == .AVR) return false;
            return switch (elf.targetTlsVariant()) {
                // In TLS variant I, the executable's TLS block starts at a fixed offset from the
                // thread pointer, so everything is fine...
                // (on ARM it depends on the block's alignment, which changes with its contents)
                .I_original => elf.ehdrMachine() == .ARM and t.target == .tpoff,
                .I_modified => false,
                // ...but in variant II, the executable's TLS block *ends* at a fixed offset from
                // the thread pointer, so the offset from the thread pointer to the *start* of the
                // TLS block depends on the size of the block, and we need that offset to resolve
                // 'tpoff' relocations.
                .II => switch (t.target) {
                    .abs,
                    .rel,
                    .pltabs,
                    .pltrel,
                    .dtpoff,
                    .size,
                    .gotabs_symbol,
                    .gotrel_symbol,
                    .gotoff_symbol,
                    .gotabs_tpoff,
                    .gotrel_tpoff,
                    .gotoff_tpoff,
                    .gotabs_tlsgd,
                    .gotrel_tlsgd,
                    .gotoff_tlsgd,
                    .gotabs_tlsdesc,
                    .gotrel_tlsdesc,
                    .gotoff_tlsdesc,
                    => false,

                    .tpoff => true,
                    .ppc => unreachable, // variant I
                    .avr => unreachable, // see above

                    .special => switch (t.action.special) {
                        .none => unreachable,

                        .sparc_le_hix22 => true,

                        .larch_pcala_hi20,
                        .larch_pcala64_lo20,
                        .larch_pcala64_hi12,
                        .larch_b21,
                        .larch_b26,
                        .larch_call36,
                        .arm_branch,
                        .arm_thumb_branch,
                        .arm_thumb_jump19,
                        .arm_thumb_jump11,
                        .arm_thumb_jump8,
                        .arm_movw_pc,
                        .arm_movt_pc,
                        .arm_thumb_movw_pc,
                        .arm_thumb_movt_pc,
                        .arm_prel31,
                        .arm_movw,
                        .arm_movt,
                        .arm_thumb_movw,
                        .arm_thumb_movt,
                        .sbf_lddw,
                        .i386_gotoff,
                        .i386_got32,
                        .s390_got20,
                        .s390_gotie20,
                        .s390_gotoff64,
                        .sbf_call,
                        .mips_jump26, .mips_hi16, .mips_lo16, .mips_higher, .mips_highest,
                        .mips_pc16, .mips_pc21, .mips_pc26, .mips_pc19, .mips_pc18, .mips_pchi16,
                        .mips_pclo16, .mips_gprel16, .mips_gprel32, .mips_gprel64, .mips_gpneg_hi,
                        .mips_gpneg_lo, .mips_gpdisp_hi, .mips_gpdisp_lo, .mips_got, .mips_got_hi,
                        .mips_got_lo, .mips_got_sum, .mips_got_tprel, .mips_got_gd, .mips_ofst,
                        .mips_tprel_hi, .mips_tprel_lo, .mips_dtprel_hi, .mips_dtprel_lo,
                        .larch_got_pcala_hi20,
                        .larch_got_pcala64_lo20,
                        .larch_got_pcala64_hi12,
                        .larch_got_tpoff_pcala_hi20,

                        .sparc_olo10,
                        .sparc_hix22,
                        .sparc_wdisp10,
                        .sparc_wdisp16,
                        .sparc_got_op_lox10,
                        .sparc_got_op_hix22,

                        .x86_64_tlsdesc_call,
                        => false,

                        .x86_64_gotpc32_tlsdesc => switch (reloc_target.classifyValue(elf)) {
                            .static => true,
                            .static_relative => unreachable,
                            .dynamic => false,
                        },
                    },
                },
            };
        }
    };

    const Relaxation = enum(u1) {
        none,
    };
    /// Updates `reloc.type` and `reloc.offset` as needed based on `reloc.bits.relaxation`. It is
    /// possible that `reloc` is already relaxed, and may need to be un-relaxed due to a change in
    /// the symbol definition.
    fn processRelaxation(reloc: *Reloc, elf: *Elf) void {
        _ = elf;
        switch (reloc.bits.relaxation) {
            .none => return,
        }
    }

    const Index = enum(u32) {
        none = std.math.maxInt(u32),
        _,

        fn ptr(ri: Reloc.Index, elf: *const Elf) *Reloc {
            return &elf.relocs.items[@backingInt(ri)];
        }

        fn delete(ri: Reloc.Index, elf: *Elf) void {
            const reloc = ri.ptr(elf);
            assert(!reloc.bits.deleted);
            reloc.deleteOutputRel(elf);
            const reloc_target = reloc.target();
            if (elf.ehdrType() != .REL) {
                if (reloc.bits.type.dependsOnTlsSize(reloc_target, elf)) {
                    assert(elf.tls_size_relocs.swapRemove(ri));
                }
                if (reloc.bits.type.dependsOnGotAddress(reloc_target, elf)) {
                    assert(elf.got_relocs.swapRemove(ri));
                }
            }

            switch (reloc.prev) {
                .none => {
                    const first_target_reloc = reloc_target.firstReloc(elf);
                    assert(first_target_reloc.* == ri);
                    first_target_reloc.* = reloc.next;
                },
                _ => |prev| prev.ptr(elf).next = reloc.next,
            }
            switch (reloc.next) {
                .none => {},
                _ => |next| next.ptr(elf).prev = reloc.prev,
            }
            switch (reloc.bits.result) {
                .ok => {},
                .overflowed => elf.overflowed_reloc_count -= 1,
                .misaligned => elf.misaligned_reloc_count -= 1,
                .illegal_dynamic_type => elf.illegal_dynamic_type_reloc_count -= 1,
                .illegal_dynamic_section => elf.illegal_dynamic_section_reloc_count -= 1,
            }

            reloc.* = undefined;
            reloc.bits = @fromBackingInt(0);
            reloc.bits.deleted = true;
        }

        /// Makes the relocation refer to something else.
        fn setTarget(ri: Reloc.Index, elf: *Elf, new_target: Reloc.Target, addend: Reloc.Addend) Error!void {
            assert(elf.ehdrType() != .REL);
            const gpa = elf.base.comp.gpa;
            const old = ri.ptr(elf).*;
            ri.delete(elf);
            const first_target_reloc = new_target.firstReloc(elf);
            const next = first_target_reloc.*;
            first_target_reloc.* = ri;
            if (next != .none) next.ptr(elf).prev = ri;
            ri.ptr(elf).* = .{
                .node = old.node,
                .offset = old.offset,
                .target_payload = switch (new_target) {
                    inline else => |payload, tag| @unionInit(Reloc.Target.Payload, @tagName(tag), payload),
                },
                .addend = addend,
                .bits = .{
                    .deleted = false,
                    .target_tag = new_target,
                    .type = old.bits.type,
                    .result = .ok,
                    .relaxation = .none,
                },
                .next = next,
                .prev = .none,
                .rela_index = .none,
            };
            if (old.bits.type.dependsOnTlsSize(new_target, elf)) try elf.tls_size_relocs.put(gpa, ri, {});
            if (old.bits.type.dependsOnGotAddress(new_target, elf)) try elf.got_relocs.put(gpa, ri, {});
            try ri.updateDynamicReloc(elf);
            ri.ptr(elf).apply(elf);
        }

        /// Called when the classification of the target symbol changes.
        fn updateDynamicReloc(ri: Reloc.Index, elf: *Elf) Error!void {
            const trace = tracy.trace(@src());
            defer trace.end();

            assert(elf.ehdrType() != .REL);
            const reloc = ri.ptr(elf);
            assert(!reloc.bits.deleted);

            // Delete any current output relocation or error.
            switch (reloc.bits.result) {
                .ok, .overflowed, .misaligned => {
                    reloc.deleteOutputRel(elf);
                },
                .illegal_dynamic_type => {
                    elf.illegal_dynamic_type_reloc_count -= 1;
                    reloc.bits.result = .ok;
                },
                .illegal_dynamic_section => {
                    elf.illegal_dynamic_section_reloc_count -= 1;
                    reloc.bits.result = .ok;
                },
            }

            const reloc_target = reloc.target();
            {
                const gpa = elf.base.comp.gpa;

                const old_depends_on_got_address = reloc.bits.type.dependsOnGotAddress(reloc_target, elf);
                const old_depends_on_tls_size = reloc.bits.type.dependsOnTlsSize(reloc_target, elf);

                reloc.processRelaxation(elf);

                const new_depends_on_got_address = reloc.bits.type.dependsOnGotAddress(reloc_target, elf);
                const new_depends_on_tls_size = reloc.bits.type.dependsOnTlsSize(reloc_target, elf);

                if (old_depends_on_got_address and !new_depends_on_got_address) {
                    assert(elf.got_relocs.swapRemove(ri));
                } else if (!old_depends_on_got_address and new_depends_on_got_address) {
                    try elf.got_relocs.putNoClobber(gpa, ri, {});
                }

                if (old_depends_on_tls_size and !new_depends_on_tls_size) {
                    assert(elf.tls_size_relocs.swapRemove(ri));
                } else if (!old_depends_on_tls_size and new_depends_on_tls_size) {
                    try elf.tls_size_relocs.putNoClobber(gpa, ri, {});
                }
            }

            assert(reloc.rela_index == .none);

            const value_class = reloc_target.classifyValue(elf);
            switch (reloc_target) {
                .symbol => |target_sym_id| switch (target_sym_id.unwrap()) {
                    .local => {},
                    .global => |gsi| {
                        const status = &gsi.ptr(elf).status;
                        switch (value_class) {
                            .static => status.any_static_target_relocs = true,
                            .static_relative => status.any_static_relative_target_relocs = true,
                            .dynamic => status.any_dynamic_target_relocs = true,
                        }
                    },
                },
                .section, .node => {}, // uses a local section symbol
            }

            const want_dynamic_reloc: enum {
                /// `reloc` cannot be statically resolved, but is not an allowed dynamic relocation.
                illegal,
                relative,
                abs_addr,
                dtp_off,
                tp_off,
                size32,
                size64,
            } = switch (value_class) {
                .static => return,

                .static_relative => switch (reloc.bits.type.target) {
                    // We need a runtime relocation if the relocation depends on our load address, which
                    // is the case iff the relocation resolves to the absolute value of a symbol. Relocs
                    // which are PC-relative, or which resolve to something other than a symbol address
                    // (e.g. a symbol's size), are fine.

                    .pltrel,
                    .gotrel_symbol,
                    .gotoff_symbol,
                    .gotrel_tpoff,
                    .gotoff_tpoff,
                    .gotrel_tlsgd,
                    .gotoff_tlsgd,
                    .gotrel_tlsdesc,
                    .gotoff_tlsdesc,
                    .rel,
                    .size,
                    .dtpoff,
                    .tpoff,
                    => return,

                    .ppc => if (reloc.bits.type.action.ppc.of == .abs) .illegal else return,
                    .avr => .illegal,

                    .abs,
                    .pltabs,
                    .gotabs_symbol,
                    .gotabs_tpoff,
                    .gotabs_tlsgd,
                    .gotabs_tlsdesc,
                    => switch (reloc.bits.type.action.simple.dest.isAddr(elf)) {
                        true => .relative,
                        false => if (reloc.bits.type.isPageOffset(elf)) return else .illegal,
                    },

                    .special => switch (reloc.bits.type.action.special) {
                        .none => unreachable,

                        .larch_pcala_hi20,
                        .larch_pcala64_lo20,
                        .larch_pcala64_hi12,
                        .larch_b21,
                        .larch_b26,
                        .larch_call36,
                        .arm_branch,
                        .arm_thumb_branch,
                        .arm_thumb_jump19,
                        .arm_thumb_jump11,
                        .arm_thumb_jump8,
                        .arm_movw_pc,
                        .arm_movt_pc,
                        .arm_thumb_movw_pc,
                        .arm_thumb_movt_pc,
                        .arm_prel31,
                        .sbf_lddw,
                        .i386_gotoff,
                        .i386_got32,
                        .s390_got20,
                        .s390_gotie20,
                        .s390_gotoff64,
                        .sbf_call,
                        .sparc_wdisp10,
                        .sparc_wdisp16,
                        .sparc_le_hix22,
                        .larch_got_pcala_hi20,
                        .larch_got_pcala64_lo20,
                        .larch_got_pcala64_hi12,
                        .larch_got_tpoff_pcala_hi20,
                        .sparc_got_op_lox10,
                        .sparc_got_op_hix22,
                        .mips_pc16, .mips_pc21, .mips_pc26, .mips_pc19, .mips_pc18, .mips_pchi16,
                        .mips_pclo16, .mips_gprel16, .mips_gprel32, .mips_gprel64, .mips_gpneg_hi,
                        .mips_gpneg_lo, .mips_gpdisp_hi, .mips_gpdisp_lo, .mips_got, .mips_got_hi,
                        .mips_got_lo, .mips_got_sum, .mips_got_tprel, .mips_got_gd, .mips_ofst,
                        .mips_tprel_hi, .mips_tprel_lo, .mips_dtprel_hi, .mips_dtprel_lo,
                        .x86_64_gotpc32_tlsdesc,
                        .x86_64_tlsdesc_call,
                        => return,

                        .sparc_olo10,
                        .sparc_hix22,
                        .arm_movw,
                        .arm_movt,
                        .arm_thumb_movw,
                        .arm_thumb_movt,
                        .mips_jump26, .mips_hi16, .mips_lo16, .mips_higher, .mips_highest,
                        => .illegal,
                    },
                },

                .dynamic => switch (reloc.bits.type.target) {
                    // PLT/GOT relocations targeting dynamic symbols actually target that symbol's PLT
                    // or GOT entry, so we should emit an `R_*_RELATIVE` relocation instead.
                    .pltabs,
                    .gotabs_symbol,
                    .gotabs_tpoff,
                    .gotabs_tlsgd,
                    .gotabs_tlsdesc,
                    => switch (reloc.bits.type.action.simple.dest.isAddr(elf)) {
                        true => .relative,
                        false => if (reloc.bits.type.isPageOffset(elf)) return else .illegal,
                    },
                    // ...although PC-relative PLT/GOT relocations don't even need that that!
                    .pltrel,
                    .gotrel_symbol,
                    .gotoff_symbol,
                    .gotrel_tpoff,
                    .gotoff_tpoff,
                    .gotrel_tlsgd,
                    .gotoff_tlsgd,
                    .gotrel_tlsdesc,
                    .gotoff_tlsdesc,
                    => return,
                    // PC-relative relocations are not valid dynamic relocations.
                    .rel => .illegal,
                    .avr => .illegal,
                    .ppc => switch (reloc.bits.type.action.ppc.of) {
                        .got, .got_tpoff, .got_tlsgd, .branch => return,
                        .abs, .rel, .toc, .tpoff, .dtpoff => .illegal,
                    },
                    // On the few targets supporting size relocations, they are valid at runtime.
                    .size => switch (reloc.bits.type.action.simple.dest) {
                        .@"32" => .size32,
                        .@"64" => .size64,
                        else => .illegal,
                    },
                    // Absolute addresses and TLS offsets can be lowered at runtime provided they
                    // are address-sized.
                    .dtpoff => switch (reloc.bits.type.action.simple.dest.isAddr(elf)) {
                        true => .dtp_off,
                        false => .illegal,
                    },
                    .tpoff => switch (reloc.bits.type.action.simple.dest.isAddr(elf)) {
                        true => .tp_off,
                        false => .illegal,
                    },
                    .abs => switch (reloc.bits.type.action.simple.dest.isAddr(elf)) {
                        true => .abs_addr,
                        false => .illegal,
                    },

                    .special => switch (reloc.bits.type.action.special) {
                        .none => unreachable,

                        // The PLT is not position-independent (before release 6).
                        .mips_jump26, .mips_pc16, .mips_pc21, .mips_pc26,
                        => if (elf.ehdrType() == .EXEC) return else .illegal,

                        .larch_b21,
                        .larch_b26,
                        .larch_call36,
                        .arm_branch,
                        .arm_thumb_branch,
                        .arm_thumb_jump19,
                        .sbf_lddw,
                        .i386_got32,
                        .s390_got20,
                        .s390_gotie20,
                        .sbf_call,
                        .sparc_wdisp10,
                        .sparc_wdisp16,
                        .larch_got_pcala_hi20,
                        .larch_got_pcala64_lo20,
                        .larch_got_pcala64_hi12,
                        .larch_got_tpoff_pcala_hi20,
                        .sparc_got_op_lox10,
                        .sparc_got_op_hix22,
                        .mips_got, .mips_got_hi, .mips_got_lo, .mips_got_sum, .mips_got_tprel,
                        .mips_got_gd, .mips_gpdisp_hi, .mips_gpdisp_lo, .mips_ofst,
                        .x86_64_gotpc32_tlsdesc,
                        .x86_64_tlsdesc_call,
                        => return,

                        .larch_pcala_hi20,
                        .larch_pcala64_lo20,
                        .larch_pcala64_hi12,
                        .sparc_olo10,
                        .sparc_hix22,
                        .sparc_le_hix22,
                        .arm_thumb_jump11,
                        .arm_thumb_jump8,
                        .arm_movw_pc,
                        .arm_movt_pc,
                        .arm_thumb_movw_pc,
                        .arm_thumb_movt_pc,
                        .arm_prel31,
                        .arm_movw,
                        .arm_movt,
                        .arm_thumb_movw,
                        .arm_thumb_movt,
                        .i386_gotoff,
                        .s390_gotoff64,
                        .mips_hi16, .mips_lo16, .mips_higher, .mips_highest, .mips_pc19,
                        .mips_pc18, .mips_pchi16, .mips_pclo16, .mips_gprel16, .mips_gprel32,
                        .mips_gprel64, .mips_gpneg_hi, .mips_gpneg_lo, .mips_tprel_hi,
                        .mips_tprel_lo, .mips_dtprel_hi, .mips_dtprel_lo,
                        => .illegal,
                    },
                },
            };

            const is_textrel: bool = switch (elf.nodeAllowsDynamicReloc(reloc.node)) {
                .not_alloc => {
                    // The section containing the relocation is not loaded into memory. These sections
                    // have slightly different rules. In other ELF linkers, they basically just let any
                    // relocation through at any time---they will bind to a local symbol definition if
                    // it exists, or just to 0 otherwise. I think that's a little scary though, so until
                    // I come across a compelling reason for us to mimic that behaviour, let's be more
                    // conservative and only allow what seems necessary:
                    const allow: bool = switch (want_dynamic_reloc) {
                        // Relocations which target the value/[d]tpoff of a symbol with a local
                        // definition, and which write their result to a full address-sized word, have
                        // clear use cases (e.g. DWARF uses these), so let them through.
                        .relative, .abs_addr, .dtp_off, .tp_off => switch (reloc_target) {
                            .symbol => |target_symbol| switch (target_symbol.unwrap()) {
                                .local => true,
                                .global => |gsi| gsi.resolveAlias(elf).defined(elf),
                            },
                            .section, .node => true, // uses a local section symbol
                        },

                        // Everything else I'm going to disallow for now. Remember that we're already in
                        // the dynamic case here, so this isn't disallowing (e.g.) all size relocations
                        // in these sections, just size relocations *targeting dynamic symbols*!
                        .size32, .size64, .illegal => false,
                    };
                    if (!allow) {
                        // ...but in this case we actually do need to trigger an error.
                        reloc.bits.result = .illegal_dynamic_section;
                        elf.illegal_dynamic_section_reloc_count += 1;
                    }
                    return;
                },
                .ok => false,
                .ok_textrel => true,
            };

            const rel_type: MachineRelocType = rel: switch (want_dynamic_reloc) {
                .illegal => {
                    reloc.bits.result = .illegal_dynamic_type;
                    elf.illegal_dynamic_type_reloc_count += 1;
                    return;
                },
                .relative => .relative(elf),
                .abs_addr => if (elf.ehdrMachine() != .MIPS)
                    .absAddr(elf)
                else if (reloc.addend.signed == 0)
                    .globDat(elf) // see there
                else
                    continue :rel .illegal,
                .dtp_off => .dtpOff(elf),
                .tp_off => .tpOff(elf),
                .size32 => MachineRelocType.size32(elf) orelse continue :rel .illegal,
                .size64 => MachineRelocType.size64(elf) orelse continue :rel .illegal,
            };
            const target_dynsym: u32 = switch (want_dynamic_reloc) {
                .illegal => unreachable, // handled above
                .relative => 0,
                else => reloc_target.symbol.unwrap().global.dynsymIndex(elf).?,
            };

            try elf.shndx.rela_dyn.relaEnsureAdditionalCapacity(elf, 1);
            reloc.rela_index = elf.shndx.rela_dyn.relaAddOneAssumeCapacity(elf, .{
                .type = rel_type,
                .offset = elf.getNodeVAddr(reloc.node) + reloc.offset,
                .raw_sym_index = target_dynsym,
                .addend = reloc.addend.signed,
            }).toOptional();
            if (is_textrel) elf.textrel_count += 1;
        }
    };

    fn target(reloc: *const Reloc) Reloc.Target {
        return switch (reloc.bits.target_tag) {
            inline else => |tag| @unionInit(
                Reloc.Target,
                @tagName(tag),
                @field(reloc.target_payload, @tagName(tag)),
            ),
        };
    }

    fn apply(reloc: *Reloc, elf: *Elf) void {
        assert(!reloc.bits.deleted);
        if (reloc.node.hasMoved(&elf.mf)) {
            // There's no point applying the relocation now, because it will be re-applied by
            // `flushMoved` at some point anyway.
            return;
        }
        const reloc_target = reloc.target();
        if (reloc_target.hasMoved(elf)) {
            // There's no point applying the relocation now, because it will be re-applied by
            // `flushMoved` at some point anyway.
            return;
        }
        if (elf.ehdrType() == .REL) {
            // All we need to do is update the output relocation.
            const rela_shndx = reloc.relaSection(elf);
            const rela_index = reloc.rela_index.unwrap().?;
            rela_shndx.relaSetOffset(elf, rela_index, elf.getNodeVAddr(reloc.node) + reloc.offset);
            switch (reloc_target) {
                .symbol => {},
                .section => |target_shndx| rela_shndx.relaSetAddend(
                    elf,
                    rela_index,
                    target_shndx.vaddr(elf) +% reloc.addend.unsigned,
                ),
                .node => |target_ni| rela_shndx.relaSetAddend(
                    elf,
                    rela_index,
                    elf.getNodeVAddr(target_ni) +% reloc.addend.unsigned,
                ),
            }
            return;
        }
        switch (reloc.bits.result) {
            .ok => {},
            .overflowed => elf.overflowed_reloc_count -= 1,
            .misaligned => elf.misaligned_reloc_count -= 1,
            .illegal_dynamic_type, .illegal_dynamic_section => {
                // This status won't change until a call to `updateDynamicReloc`.
                return;
            },
        }
        if (reloc.applyInner(elf)) {
            @branchHint(.likely);
            reloc.bits.result = .ok;
        } else |err| switch (err) {
            error.RelocationOverflow => {
                reloc.bits.result = .overflowed;
                elf.overflowed_reloc_count += 1;
            },
            error.RelocationMisaligned => {
                reloc.bits.result = .misaligned;
                elf.misaligned_reloc_count += 1;
            },
        }
    }
    fn applyInner(reloc: *const Reloc, elf: *Elf) error{
        RelocationOverflow,
        RelocationMisaligned,
    }!void {
        const dest_vaddr = elf.getNodeVAddr(reloc.node) + reloc.offset;
        const dest_slice = reloc.node.slice(&elf.mf)[@intCast(reloc.offset)..];

        const reloc_target = reloc.target();
        var reloc_type = reloc.bits.type;
        var reloc_addend = reloc.addend;
        const target_value: u64 = target: switch (reloc_type.target) {
            .abs => reloc_target.value(elf) +% reloc_addend.unsigned,
            .rel => reloc_target.value(elf) +% reloc_addend.unsigned -% dest_vaddr,
            .pltabs => {
                const plt_entry = reloc_target.pltEntry(elf) orelse continue :target .abs;
                break :target plt_entry.targetAddr(elf) +% reloc_addend.unsigned;
            },
            .pltrel => {
                const plt_entry = reloc_target.pltEntry(elf) orelse continue :target .rel;
                break :target plt_entry.targetAddr(elf) +% reloc_addend.unsigned -% dest_vaddr;
            },
            .dtpoff => reloc_target.value(elf) -% elf.dtpBias() +% reloc_addend.unsigned,
            .tpoff => elf.tpOffset(reloc_target.value(elf)) +% reloc_addend.unsigned,
            .size => switch (reloc.target()) {
                .symbol => |target_sym_id| target_sym_id.size(elf),
                .section, .node => 0, // uses a section symbol which always have a size of 0
            } +% reloc_addend.unsigned,

            .gotabs_symbol => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .symbol = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target (got_vaddr + got_offset) +% reloc_addend.unsigned;
            },
            .gotrel_symbol => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .symbol = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target (got_vaddr + got_offset) +% reloc_addend.unsigned -% dest_vaddr;
            },
            .gotoff_symbol => {
                const got_offset = elf.got.getIndex(.{ .symbol = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target got_offset +% reloc_addend.unsigned;
            },
            .gotabs_tpoff => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .tpoff = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target (got_vaddr + got_offset) +% reloc_addend.unsigned;
            },
            .gotrel_tpoff => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .tpoff = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target (got_vaddr + got_offset) +% reloc_addend.unsigned -% dest_vaddr;
            },
            .gotoff_tpoff => {
                const got_offset = elf.got.getIndex(.{ .tpoff = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target got_offset +% reloc_addend.unsigned;
            },
            .gotabs_tlsgd => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .tlsgd0 = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target (got_vaddr + got_offset) +% reloc_addend.unsigned;
            },
            .gotrel_tlsgd => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .tlsgd0 = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target (got_vaddr + got_offset) +% reloc_addend.unsigned -% dest_vaddr;
            },
            .gotoff_tlsgd => {
                const got_offset = elf.got.getIndex(.{ .tlsgd0 = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target got_offset +% reloc_addend.unsigned;
            },
            .gotabs_tlsdesc => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .tlsdesc0 = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target (got_vaddr + got_offset) +% reloc_addend.unsigned;
            },
            .gotrel_tlsdesc => {
                const got_vaddr = elf.shndx.got.vaddr(elf);
                const got_offset = elf.got.getIndex(.{ .tlsdesc0 = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target (got_vaddr + got_offset) +% reloc_addend.unsigned -% dest_vaddr;
            },
            .gotoff_tlsdesc => {
                const got_offset = elf.got.getIndex(.{ .tlsdesc0 = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                break :target got_offset +% reloc_addend.unsigned;
            },

            .avr => {
                // What a section for the debugger says about another one of them is final already.
                if (reloc_type.action.avr.kind == @backingInt(std.elf.R_AVR.@"32"))
                    std.mem.writeInt(u32, dest_slice[0..4], @truncate(reloc_target.value(elf) +% reloc_addend.unsigned), .little);
                return;
            },
            .ppc => {
                const how = reloc_type.action.ppc;
                if (how.of == .branch and how.field == .b24 and elf.ehdrMachine() == .PPC64)
                    try elf.ppcRestoreToc(dest_slice, reloc_target.pltEntry(elf) != null);
                return how.write(how.value(elf, reloc_target, reloc_addend.unsigned, dest_vaddr), elf.identClass() == .@"64", dest_slice, elf.targetEndian());
            },

            .special => {
                if (reloc_type.action.special == .i386_got32) {
                    const got_vaddr = elf.shndx.got.vaddr(elf);
                    const got_offset = elf.got.getIndex(.{ .symbol = reloc.target_payload.symbol }).? * elf.targetPtrSize();
                    const val = got_offset +% reloc_addend.unsigned;
                    // Mode 0 with register 5 is an address without a base register. Such code is not
                    // position-independent, so there is nothing right to write in a PIE or a DSO.
                    const absolute = reloc.offset > 0 and
                        reloc.node.slice(&elf.mf)[@intCast(reloc.offset - 1)] & 0xc7 == 0x05;
                    if (absolute and elf.ehdrType() != .EXEC) return error.RelocationOverflow;
                    std.mem.writeInt(
                        u32,
                        dest_slice[0..4],
                        @truncate(if (absolute) got_vaddr +% val else val),
                        .little,
                    );
                    return;
                }
                reloc_type, reloc_addend = try reloc_type.action.special.applyInner(
                    elf,
                    reloc_target,
                    reloc_addend,
                    dest_vaddr,
                    dest_slice,
                ) orelse return;
                continue :target reloc_type.target;
            },
        };

        // Check for the `R_*_RELATIVE` case now, because it is possible only when no shift or cast
        // is required, meaning we can handle it now and return early.
        if (reloc.rela_index.unwrap()) |rela_index| switch (reloc_target.classifyValue(elf)) {
            .static => unreachable,
            .dynamic => {
                // The relocation happens at runtime; we just need to update its offset.
                elf.shndx.rela_dyn.relaSetOffset(elf, rela_index, dest_vaddr);
                return;
            },
            .static_relative => {
                // We have emitted an R_*_RELATIVE relocation to help lower an absolute-address
                // relocation. The value computed above is valid, but instead of writing it to the
                // destination slice, we actually want to write it to the runtime relocation entry.
                switch (elf.identClass()) {
                    .NONE, _ => unreachable,
                    .@"32" => assert(reloc_type.action.simple.dest == .@"32"),
                    .@"64" => assert(reloc_type.action.simple.dest == .@"64"),
                }
                assert(reloc_type.action.simple.shift == .@"0");
                elf.shndx.rela_dyn.relaSetOffset(elf, rela_index, dest_vaddr);
                elf.shndx.rela_dyn.relaSetAddend(elf, rela_index, switch (reloc_type.action.simple.cast) {
                    .unsigned => target_value,
                    // Addresses are taken modulo 2^32 for 32-bit x86.
                    .trunc => switch (elf.identClass()) {
                        .NONE, _ => unreachable,
                        .@"32" => @as(u32, @truncate(target_value)),
                        .@"64" => target_value,
                    },
                    .signed => unreachable,
                });
                return;
            },
        };

        try reloc_type.action.simple.write(target_value, dest_slice, elf.targetEndian());
    }

    /// Determines the section in which this relocation will be placed if it is outstanding.
    ///
    /// When producing a relocatable (ET_REL), the relocation section is `Section.rela.shndx` for
    /// the section of `node`, and this function asserts that the aforementioned `rela.shndx` field
    /// is populated.
    ///
    /// When producing a DSO, the relocation section is always `.rela.dyn`. It is not `.rela.plt`
    /// because relocations in the GOTPLT are handled specially, without `SymbolReloc` entries.
    fn relaSection(reloc: *const Reloc, elf: *const Elf) Section.Index {
        assert(!reloc.bits.deleted);
        const shndx = switch (elf.ehdrType()) {
            .REL => elf.getNodeShndx(reloc.node).ptr(elf).rela.shndx,
            .EXEC, .DYN => elf.shndx.rela_dyn,
        };
        assert(shndx != .UNDEF);
        return shndx;
    }

    /// If `reloc.rela_index` is populated, reset it to `.none` and delete the relocation, updating
    /// `elf.textrel_count` if necessary.
    fn deleteOutputRel(reloc: *Reloc, elf: *Elf) void {
        assert(!reloc.bits.deleted);
        const rela_index = reloc.rela_index.unwrap() orelse return;
        reloc.relaSection(elf).relaDeleteOne(elf, rela_index);
        switch (elf.ehdrType()) {
            .REL => {},
            .EXEC, .DYN => switch (elf.nodeAllowsDynamicReloc(reloc.node)) {
                .not_alloc => unreachable, // there *was* a dynamic relocation!
                .ok => {},
                .ok_textrel => elf.textrel_count -= 1,
            },
        }
        reloc.rela_index = .none;
    }
};

/// Identifies a single entry in the GOT.
const GotKey = union(enum) {
    /// The entry is a reserved word, initialized to zero. `initHeaders` will add as many of these
    /// as the target machine ABI requires.
    ///
    /// This `u32` value exists to allow reserving multiple words with distinct keys.
    reserved: u32,

    /// Value is the address of the given symbol.
    symbol: Symbol.Id,

    /// Value is the section virtual address.
    section: Section.Index,

    /// Value is the address of the target, which is not a global symbol, with the addend (MIPS).
    sum: struct { target: Reloc.Target, addend: i64 },

    /// Value is the signed offset of the given symbol from the TLS pointer.
    tpoff: Symbol.Id,

    /// Value is the TLS module ID for the given STT.TLS symbol. Alternatively, it may be set to
    /// `Symbol.Id.null` to resolve to the TLS module ID of this module (for TLSLD relocations).
    ///
    /// Used for the first of the two GOT entries generated by a TLSGD relocation.
    tlsgd0: Symbol.Id,
    /// Value is the offset of the given STT.TLS symbol from the base of the per-module TLS area.
    /// Alternatively, it may be set to `Symbol.Id.null` to resolve to 0 (for TLSLD relocations).
    ///
    /// Used for the second of the two GOT entries generated by a TLSGD relocation.
    tlsgd1: Symbol.Id,

    /// Value of the function pointer for the given STT.TLS symbol.
    ///
    /// Used for the first of the two GOT entries generated by a TLSDESC relocation.
    tlsdesc0: Symbol.Id,
    /// Value of the function argument for the given STT.TLS symbol.
    ///
    /// Used for the first of the two GOT entries generated by a TLSDESC relocation.
    tlsdesc1: Symbol.Id,
};

/// Records all global symbols defined in any DSO we depend on. For each symbol, its name, version,
/// type, size, and alignment are all stored, as well as the soname of the DSO defining it. If one
/// of these symbols ends up being referenced by the ELF module we are producing, we need this
/// information for a few reasons:
///
/// * If an undefined symbol has an external definition with type `STT.FUNC`, we know to create a
///   PLT entry for it.
///
/// * If an undefined symbol has an external definition with type `STT.OBJECT`, we can create a copy
///   relocation for it if necessary.
///
/// * If an undefined versioned symbol has an external definition, we can add the required entry to
///   `.gnu.version_r` because we know the soname of the DSO defining it.
///
/// * Similarly, if an undefined unversioned symbol matches an external definition of a default
///   symbol version, we know to emit the default version for the dynamic symbol table entry even
///   though that symbol version was not explicitly requested.
///
/// * If an undefined symbol does *not* have any external definition, when emitting a dynamic
///   executable, we can emit an "undefined global symbol" link error for it.
const DsoGlobals = struct {
    string_bytes: std.ArrayList(u8),

    /// Contains all global symbols defined in any needed DSO.
    ///
    /// Accessed using `DsoGlobals.Symbol.Adapter`. Adapted key type is `DsoGlobals.Symbol.Key`.
    symbols: std.array_hash_map.Custom(DsoGlobals.Symbol, void, void, true),

    /// Contains all default-version global symbols defined in any needed DSO.
    ///
    /// Accessed using `DsoGlobals.Symbol.DefaultVersionAdapter`. Adapted key type is `[]const u8`.
    ///
    /// Stored key is an index into `DsoGlobals.symbols`.
    default_sym_vers: std.array_hash_map.Custom(u32, void, void, true),

    /// Index into `DsoGlobals.string_bytes`. This is a different type than `Elf.String` because
    /// these string bytes are in a `std.ArrayList` rather than a section of the output binary.
    const String = enum(u32) {
        _,
        fn slice(s: DsoGlobals.String, dso_globals: *const DsoGlobals) [:0]const u8 {
            const overlong = dso_globals.string_bytes.items[@backingInt(s)..];
            return overlong[0..std.mem.findScalar(u8, overlong, 0).? :0];
        }
        const Optional = enum(u32) {
            none = std.math.maxInt(u32),
            _,
            fn unwrap(os: DsoGlobals.String.Optional) ?DsoGlobals.String {
                return switch (os) {
                    .none => null,
                    _ => @bitCast(os),
                };
            }
            fn wrap(s: DsoGlobals.String) DsoGlobals.String.Optional {
                return @bitCast(s);
            }
        };
    };

    const Symbol = struct {
        name: DsoGlobals.String,
        /// `.none` if the symbol is unversioned.
        version: DsoGlobals.String.Optional,
        type: std.elf.STT,
        soname: Section.Merge.Entry.Ref(.dynstr),
        size: u64,
        /// This is usually unnecessary, but if a symbol is given a copy relocation (`R_*_COPY`) and
        /// so becomes a part of the executable's address space despite being defined by a different
        /// DSO, we need to know its alignment requirement so that we don't break other code. This
        /// isn't actually stored on the symbol---instead we compute a maximum alignment from the
        /// alignment of the section containing the symbol, and the symbol's offset within the
        /// section. I know this sounds like a terrible hack, but it is *genuinely* how you're
        /// supposed to do this. Copy relocations suck.
        alignment: Alignment,

        const Key = struct {
            name: []const u8,
            version: ?[]const u8,
        };

        const Adapter = struct {
            dso_globals: *const DsoGlobals,
            pub fn eql(ctx: Adapter, lhs_key: Key, rhs_symbol: DsoGlobals.Symbol, _: usize) bool {
                const dso_globals = ctx.dso_globals;
                const rhs_name = rhs_symbol.name.slice(dso_globals);
                if (!std.mem.eql(u8, lhs_key.name, rhs_name)) return false;
                if (lhs_key.version) |lhs_version| {
                    const rhs_version = rhs_symbol.version.unwrap() orelse return false;
                    if (!std.mem.eql(u8, lhs_version, rhs_version.slice(dso_globals))) return false;
                } else {
                    if (rhs_symbol.version != .none) return false;
                }
                return true;
            }

            pub fn hash(ctx: Adapter, key: Key) u32 {
                _ = ctx;
                var h: std.hash.Wyhash = .init(key.name.len);
                h.update(key.name);
                if (key.version) |version| {
                    h.update(&.{1});
                    h.update(version);
                } else {
                    h.update(&.{0});
                }
                return @truncate(h.final());
            }
        };

        const DefaultVersionAdapter = struct {
            dso_globals: *const DsoGlobals,
            pub fn eql(ctx: DefaultVersionAdapter, lhs_name: []const u8, rhs_symbol_index: u32, _: usize) bool {
                const rhs_symbol = &ctx.dso_globals.symbols.keys()[rhs_symbol_index];
                return std.mem.eql(u8, lhs_name, rhs_symbol.name.slice(ctx.dso_globals));
            }
            pub fn hash(ctx: DefaultVersionAdapter, name: []const u8) u32 {
                _ = ctx;
                return std.array_hash_map.hashString(name);
            }
        };
    };

    fn find(dso_globals: *const DsoGlobals, name: []const u8, version: ?[]const u8) ?*const DsoGlobals.Symbol {
        if (dso_globals.symbols.getIndexAdapted(@as(DsoGlobals.Symbol.Key, .{
            .name = name,
            .version = version,
        }), @as(DsoGlobals.Symbol.Adapter, .{
            .dso_globals = dso_globals,
        }))) |index| {
            return &dso_globals.symbols.keys()[index];
        } else {
            return null;
        }
    }

    fn findDefaultVersion(dso_globals: *const DsoGlobals, name: []const u8) ?*const DsoGlobals.Symbol {
        const adapter: DsoGlobals.Symbol.DefaultVersionAdapter = .{
            .dso_globals = dso_globals,
        };
        if (dso_globals.default_sym_vers.getIndexAdapted(name, adapter)) |default_index| {
            const symbol_index = dso_globals.default_sym_vers.keys()[default_index];
            return &dso_globals.symbols.keys()[symbol_index];
        } else {
            return null;
        }
    }
};

fn ensureDynsymHashCapacity(elf: *Elf, max_dynsym_count: u32) Error!void {
    const gpa = elf.base.comp.gpa;

    const min_buckets = max_dynsym_count / 2;

    const cur_dynsym_count: u32 = switch (elf.shdrPtr(elf.shndx.dynsym)) {
        inline else => |shdr, class| @intCast(@divExact(
            elf.targetLoad(&shdr.size),
            @sizeOf(class.ElfN().Sym),
        )),
    };

    switch (elf.targetDynsymHashInfo()) {
        inline else => |info| {
            {
                const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
                const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
                assert(elf.targetLoad(&header.nchain) == cur_dynsym_count);
                const nbucket = elf.targetLoad(&header.nbucket);
                if (nbucket >= min_buckets) {
                    // We don't need to add any buckets, but we still need to make sure the section is large
                    // enough to fit `max_dynsym_count` chains.
                    const need_size = @sizeOf(info.Header()) + (nbucket + max_dynsym_count) * @sizeOf(info.Int());
                    try elf.shndx.hash.node(elf).ensureMinimumSize(gpa, &elf.mf, need_size);
                    return;
                }
                // We need more buckets, so we'll have to rebuild the hash table.
            }

            // Rebuilding the hash table is quite expensive, so to avoid doing it too often we use a large
            // growth factor (* 2) for `nbucket`.
            const new_nbucket = min_buckets * 2;

            {
                const need_size = @sizeOf(info.Header()) + (new_nbucket + max_dynsym_count) * @sizeOf(info.Int());
                try elf.shndx.hash.node(elf).ensureMinimumSize(gpa, &elf.mf, need_size);
            }

            elf.mf.nodes_lock.lock();
            defer elf.mf.nodes_lock.unlock();

            const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
            const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
            const trailing: []info.Int() = @ptrCast(section_slice[@sizeOf(info.Header())..]);

            header.* = .{ .nbucket = new_nbucket, .nchain = cur_dynsym_count };
            if (elf.targetEndian() != std.lang.Endian.native) {
                std.mem.byteSwap(info.Header(), header);
            }
            const buckets: []info.Int() = trailing[0..@intCast(elf.targetLoad(&header.nbucket))];
            const chains: []info.Int() = trailing[@intCast(elf.targetLoad(&header.nbucket))..][0..@intCast(elf.targetLoad(&header.nchain))];

            @memset(buckets, 0);
            chains[0] = 0;
            for (1..cur_dynsym_count, chains[1..]) |dynsym_index_usize, *chain| {
                const dynsym_index: u32 = @intCast(dynsym_index_usize);
                const dynsym_name_ref: Section.Merge.Entry.Ref(.dynstr) =
                    @fromBackingInt(switch (elf.dynsymPtr(dynsym_index)) {
                        inline else => |sym| elf.targetLoad(&sym.name),
                    });
                const b = std.elf.hash.calculate(dynsym_name_ref.slice(elf)) % buckets.len;
                // Make this symbol the head of that bucket, and chain to the old head.
                chain.* = buckets[b];
                elf.targetStore(&buckets[b], dynsym_index);
            }
        },
    }
}

fn appendDynsymHashEntry(elf: *Elf, dynsym_index: u32) void {
    switch (elf.targetDynsymHashInfo()) {
        inline else => |info| {
            const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
            const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
            assert(elf.targetLoad(&header.nchain) == dynsym_index);
            elf.targetStore(&header.nchain, dynsym_index + 1);

            switch (elf.shdrPtr(elf.shndx.hash)) {
                inline else => |shdr| elf.targetStore(&shdr.size, elf.targetLoad(&shdr.size) + @sizeOf(info.Int())),
            }
        },
    }

    elf.populateDynsymHashEntry(dynsym_index);
}
fn populateDynsymHashEntry(elf: *Elf, dynsym_index: u32) void {
    elf.mf.nodes_lock.lock();
    defer elf.mf.nodes_lock.unlock();

    assert(dynsym_index != 0);

    switch (elf.targetDynsymHashInfo()) {
        inline else => |info| {
            const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
            const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
            const trailing: []info.Int() = @ptrCast(section_slice[@sizeOf(info.Header())..]);

            const buckets: []info.Int() = trailing[0..@intCast(elf.targetLoad(&header.nbucket))];
            const chains: []info.Int() = trailing[@intCast(elf.targetLoad(&header.nbucket))..][0..@intCast(elf.targetLoad(&header.nchain))];

            const dynsym_name_ref: Section.Merge.Entry.Ref(.dynstr) =
                @fromBackingInt(switch (elf.dynsymPtr(dynsym_index)) {
                    inline else => |sym| elf.targetLoad(&sym.name),
                });
            const b = std.elf.hash.calculate(dynsym_name_ref.slice(elf)) % buckets.len;
            // Make this symbol the head of that bucket, and chain to the old head.
            chains[dynsym_index] = buckets[b];
            elf.targetStore(&buckets[b], dynsym_index);
        },
    }
}
fn popDynsymHashEntry(elf: *Elf, dynsym_index: u32) void {
    elf.clearDynsymHashEntry(dynsym_index);

    switch (elf.targetDynsymHashInfo()) {
        inline else => |info| {
            const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
            const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
            assert(elf.targetLoad(&header.nchain) == dynsym_index + 1);
            elf.targetStore(&header.nchain, dynsym_index);

            switch (elf.shdrPtr(elf.shndx.hash)) {
                inline else => |shdr| elf.targetStore(&shdr.size, elf.targetLoad(&shdr.size) - @sizeOf(info.Int())),
            }
        },
    }
}
fn clearDynsymHashEntry(elf: *Elf, dynsym_index: u32) void {
    elf.mf.nodes_lock.lock();
    defer elf.mf.nodes_lock.unlock();

    assert(dynsym_index != 0);

    switch (elf.targetDynsymHashInfo()) {
        inline else => |info| {
            const section_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
            const header: *info.Header() = @ptrCast(section_slice[0..@sizeOf(info.Header())]);
            const trailing: []info.Int() = @ptrCast(section_slice[@sizeOf(info.Header())..]);

            const buckets: []info.Int() = trailing[0..@intCast(elf.targetLoad(&header.nbucket))];
            const chains: []info.Int() = trailing[@intCast(elf.targetLoad(&header.nbucket))..][0..@intCast(elf.targetLoad(&header.nchain))];

            const dynsym_name_ref: Section.Merge.Entry.Ref(.dynstr) =
                @fromBackingInt(switch (elf.dynsymPtr(dynsym_index)) {
                    inline else => |sym| elf.targetLoad(&sym.name),
                });
            const b = std.elf.hash.calculate(dynsym_name_ref.slice(elf)) % buckets.len;

            const next_dynsym_index = elf.targetLoad(&chains[dynsym_index]);
            elf.targetStore(&chains[dynsym_index], 0);

            // To remove `dynsym_index` from the singly-linked list, we need to iterate the chain to find
            // and replace it. But since this is, well, a hash table, that's actually fine.
            if (elf.targetLoad(&buckets[b]) == dynsym_index) {
                elf.targetStore(&buckets[b], next_dynsym_index);
            } else {
                var cur: usize = @intCast(elf.targetLoad(&buckets[b]));
                while (true) {
                    assert(cur != 0); // `dynsym_index` is definitely somewhere in the chain
                    if (elf.targetLoad(&chains[cur]) == dynsym_index) break;
                    cur = @intCast(elf.targetLoad(&chains[cur]));
                }
                // We found `dynsym_index`; replace it with `next_dynsym_index`.
                elf.targetStore(&chains[cur], next_dynsym_index);
            }
        },
    }
}

const AddLocalSymbolOptions = struct {
    node: MappedFile.Node.Index.Optional,
    name: []const u8,
    value: u64,
    size: u64,
    type: std.elf.STT,
    shndx: Section.Index,
    /// The upper bits of `st_other`: the processor's.
    other: u5 = 0,
};
fn addLocalSymbol(elf: *Elf, opts: AddLocalSymbolOptions) Error!Symbol.LocalIndex {
    const gpa = elf.base.comp.gpa;

    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addText(opts.name);

    log.debug("addLocalSymbol({q})", .{switch (opts.type) {
        .SECTION => opts.shndx.name(elf).slice(elf),
        else => opts.name,
    }});

    assert(opts.shndx != .UNDEF);
    const shndx = try opts.shndx.toSection(elf);

    try elf.symtab.ensureUnusedCapacity(gpa, 1);
    const new_symtab_len = elf.symtab.items.len + 1;
    try elf.changed_symtab_index.ensureTotalCapacity(gpa, new_symtab_len);
    try Section.Index.symtab.node(elf).ensureMinimumSize(
        gpa,
        &elf.mf,
        @as(usize, switch (elf.identClass()) {
            .NONE, _ => unreachable,
            inline else => |class| @sizeOf(class.ElfN().Sym),
        }) * new_symtab_len,
    );
    switch (elf.shndx.symtab_shndx) {
        .UNDEF => {},
        else => |symtab_shndx| try symtab_shndx.node(elf).ensureMinimumSize(
            gpa,
            &elf.mf,
            @sizeOf(u32) * new_symtab_len,
        ),
    }

    const name_ref: Section.Merge.Entry.Ref(.strtab) = try .fromString(opts.name, elf);

    const new_index: Symbol.Index = @fromBackingInt(@intCast(elf.symtab.items.len));
    switch (elf.shdrPtr(.symtab)) {
        inline else => |shdr, class| {
            const Sym = class.ElfN().Sym;
            const old_size = @as(usize, @sizeOf(Sym)) * @backingInt(new_index);
            assert(old_size == elf.targetLoad(&shdr.size));
            const new_size = old_size + @sizeOf(Sym);
            const maybe_symtab_shndx: ?[]u32 = switch (elf.shndx.symtab_shndx) {
                .UNDEF => null,
                else => |symtab_shndx| symtab_shndx: {
                    const shndx_size_ptr = &@field(elf.shdrPtr(symtab_shndx), @tagName(class)).size;
                    const shndx_old_size = @as(usize, @sizeOf(u32)) * @backingInt(new_index);
                    assert(shndx_old_size == elf.targetLoad(shndx_size_ptr));
                    const shndx_new_size = shndx_old_size + @sizeOf(u32);
                    elf.targetStore(shndx_size_ptr, @intCast(shndx_new_size));
                    break :symtab_shndx @ptrCast(@alignCast(
                        symtab_shndx.node(elf).slice(&elf.mf)[0..shndx_new_size],
                    ));
                },
            };

            // `shdr.info` stores the index of the first global symbol. We will replace it with our
            // new local symbol, and move the global symbol to a new index at the end of the symtab.
            const local_index: Symbol.LocalIndex = @fromBackingInt(elf.targetLoad(&shdr.info));
            const target_index = local_index.index();

            elf.targetStore(&shdr.info, @backingInt(target_index) + 1);
            elf.targetStore(&shdr.size, @intCast(new_size));

            _ = elf.symtab.addOneAssumeCapacity();

            const target_sym = @field(elf.symPtr(target_index), @tagName(class));

            if (target_index != new_index) {
                // Move the global at `target_index` to `new_index`. First the symtab entry...
                const new_sym = @field(elf.symPtr(new_index), @tagName(class));
                new_sym.* = target_sym.*;
                if (maybe_symtab_shndx) |symtab_shndx|
                    symtab_shndx[@backingInt(new_index)] = symtab_shndx[@backingInt(target_index)];
                // ...then the `elf.symtab` metadata...
                new_index.ptr(elf).* = target_index.ptr(elf).*;
                // ...then update the `elf.globals` tracking.
                const gsi = elf.globalBySym(new_index);
                gsi.ptr(elf).symtab_index = new_index;

                if (elf.ehdrType() == .REL and target_index.ptr(elf).first_target_reloc != .none) {
                    // This symbol's index is changing, so queue an update of relocs targeting it.
                    elf.changed_symtab_index.putAssumeCapacity(gsi, {});
                }
            }

            const target_ptr = target_index.ptr(elf);
            target_ptr.* = .{
                .node = opts.node,
                .first_target_reloc = .none,
                .next_sibling = .null,
            };
            target_sym.* = .{
                .name = @backingInt(name_ref),
                .value = @intCast(opts.value),
                .size = @intCast(opts.size),
                .info = .{ .type = opts.type, .bind = .LOCAL },
                .other = .{ .visibility = .DEFAULT, .unused = opts.other },
                .shndx = shndx,
            };
            if (elf.targetEndian() != std.lang.Endian.native) {
                std.mem.byteSwap(Sym, target_sym);
            }
            if (maybe_symtab_shndx) |symtab_shndx| elf.targetStore(
                &symtab_shndx[@backingInt(target_index)],
                switch (shndx) {
                    else => 0,
                    std.elf.SHN_XINDEX => opts.shndx.toSectionIndex().?,
                },
            ) else assert(shndx != std.elf.SHN_XINDEX);

            if (target_index.firstSibling(elf)) |first_sibling| {
                switch (first_sibling.unwrap()) {
                    .local => {}, // includes `.null`
                    .global => |next_gsi| {
                        const next_global_ptr = next_gsi.ptr(elf);
                        assert(next_global_ptr.prev_sibling == Symbol.Id.null);
                        next_global_ptr.prev_sibling = local_index.id();
                    },
                }
                target_ptr.next_sibling = first_sibling.*;
                first_sibling.* = local_index.id();
            }

            return @bitCast(target_index);
        },
    }
}

fn addGlobalSymbol(elf: *Elf, input_opts: Symbol.Global.AddOptions) (error{
    MultipleDefinitions,
    MultipleDefaultVersions,
    UndefinedDefaultVersion,
} || Error)!Symbol.Global.Index {
    _ = input_opts.lib_name; // TODO

    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addText(input_opts.name);

    log.debug("addGlobalSymbol({q})", .{input_opts.name});

    const gpa = elf.base.comp.gpa;

    const resolved_name = try elf.opts.resolveName(gpa, input_opts.name, input_opts.shndx != .UNDEF, input_opts.visibility);
    var opts = input_opts;
    opts.name = resolved_name.name;

    const new_symtab_len = elf.symtab.items.len + 1;
    try elf.symtab.ensureTotalCapacity(gpa, new_symtab_len);
    try elf.globals.ensureUnusedCapacity(gpa, 1);
    try elf.globals_by_name.ensureUnusedCapacity(gpa, 1);
    try Section.Index.symtab.node(elf).ensureMinimumSize(
        gpa,
        &elf.mf,
        @as(usize, switch (elf.identClass()) {
            .NONE, _ => unreachable,
            inline else => |class| @sizeOf(class.ElfN().Sym),
        }) * new_symtab_len,
    );
    switch (elf.shndx.symtab_shndx) {
        .UNDEF => {},
        else => |symtab_shndx| try symtab_shndx.node(elf).ensureMinimumSize(
            gpa,
            &elf.mf,
            @sizeOf(u32) * new_symtab_len,
        ),
    }

    const name = parseVersionedSymbolName(opts.name);

    if (name.version != null and name.is_default_version) {
        if (opts.shndx == .UNDEF) {
            return error.UndefinedDefaultVersion;
        }
    }

    const gop = elf.globals_by_name.getOrPutAssumeCapacityAdapted(@as(Symbol.Global.VersionedName, .{
        .name = name.name,
        .version = name.version,
    }), @as(Symbol.Global.VersionedName.Adapter, .{ .elf = elf }));
    const gsi: Symbol.Global.Index = @fromBackingInt(@intCast(gop.index));

    if (gop.found_existing) {
        var force_apply_relocs: bool = false;

        if (name.version != null and name.is_default_version) {
            const default_gop = try elf.default_version_globals.getOrPutAdapted(
                elf.base.comp.gpa,
                name.name,
                @as(Symbol.Global.DefaultVersionAdapter, .{ .elf = elf }),
            );
            if (!default_gop.found_existing) {
                // This symbol is becoming a default version.
                default_gop.key_ptr.* = gsi;
                const name_ref: Section.Merge.Entry.Ref(.strtab) = try .fromString(opts.name, elf);
                switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| elf.targetStore(&sym.name, @backingInt(name_ref)),
                }
                force_apply_relocs = true;
            } else if (default_gop.key_ptr.* != gsi) {
                return error.MultipleDefaultVersions;
            }
        }

        elf.mergeGlobalSymbolVisibility(gsi, opts.visibility);
        elf.mergeGlobalSymbolVisibility(gsi, resolved_name.visibility);

        // There's already a symbol with this name, we just need to potentially set its value, and
        // to update its bind and visibility.
        if (opts.shndx == .UNDEF) {
            // We are not defining the symbol, so we won't set its value and we should only
            // update its bind if it is undefined and we won't weaken it.
            if (!gsi.defined(elf) and
                gsi.ptr(elf).status.bind == .weak and
                opts.bind == .strong)
            {
                elf.setGlobalSymbolBind(gsi, .strong);
            }
        } else if (opts.shndx == .COMMON) {
            assert(opts.node == .none);
            assert(opts.bind == .strong);
            const new_common_align: Alignment = .fromByteUnits(
                std.math.ceilPowerOfTwoAssert(u64, @max(opts.value, 1)),
            );
            const common_gop = try elf.common_globals.getOrPut(gpa, gsi);
            const common_changed: bool = changed: {
                if (!common_gop.found_existing) {
                    common_gop.value_ptr.* = .{
                        .size = opts.size,
                        .@"align" = new_common_align,
                    };
                    break :changed true;
                }
                var changed: bool = false;
                if (new_common_align.compare(.gt, common_gop.value_ptr.@"align")) {
                    common_gop.value_ptr.@"align" = new_common_align;
                    changed = true;
                }
                if (opts.size > common_gop.value_ptr.size) {
                    common_gop.value_ptr.size = opts.size;
                    changed = true;
                }
                break :changed changed;
            };

            const set_value: bool =
                !gsi.defined(elf) or // common definitions override undefined references
                gsi.ptr(elf).status.bind == .weak or // common definitions override weak definitions
                (gsi.ptr(elf).status.is_common and common_changed); // update to new size/alignment

            if (set_value) {
                elf.setGlobalSymbolBind(gsi, .strong);
                switch (elf.ehdrType()) {
                    .REL => try elf.setGlobalSymbolValue(gsi, .{
                        .node = .none,
                        .value = common_gop.value_ptr.@"align".toByteUnits(),
                        .size = common_gop.value_ptr.size,
                        .type = opts.type,
                        .shndx = .COMMON,
                        .is_common = true,
                    }),
                    .DYN, .EXEC => try elf.setGlobalSymbolValue(gsi, .{
                        .node = .none,
                        .value = elf.shndx.bss.vaddr(elf) + try elf.allocNobitsSpace(
                            elf.shndx.bss,
                            common_gop.value_ptr.@"align",
                            common_gop.value_ptr.size,
                        ),
                        .size = common_gop.value_ptr.size,
                        .type = opts.type,
                        .shndx = elf.shndx.bss,
                        .is_common = true,
                    }),
                }
                force_apply_relocs = true;
            }
        } else if (!gsi.defined(elf)) {
            elf.setGlobalSymbolBind(gsi, opts.bind);
            try elf.setGlobalSymbolValue(gsi, .{
                .node = opts.node,
                .value = opts.value,
                .size = opts.size,
                .type = opts.type,
                .shndx = opts.shndx,
                .is_common = false,
                .other = opts.other,
            });
            force_apply_relocs = true;
        } else switch (opts.bind) {
            .strong => switch (gsi.ptr(elf).status.bind) {
                .strong => if (gsi.ptr(elf).status.is_common) {
                    // The new definition overrides the common definition.
                    try elf.setGlobalSymbolValue(gsi, .{
                        .node = opts.node,
                        .value = opts.value,
                        .size = opts.size,
                        .type = opts.type,
                        .shndx = opts.shndx,
                        .is_common = false,
                        .other = opts.other,
                    });
                    force_apply_relocs = true;
                } else {
                    return error.MultipleDefinitions;
                },
                .weak => {
                    elf.setGlobalSymbolBind(gsi, .strong);
                    try elf.setGlobalSymbolValue(gsi, .{
                        .node = opts.node,
                        .value = opts.value,
                        .size = opts.size,
                        .type = opts.type,
                        .shndx = opts.shndx,
                        .is_common = false,
                        .other = opts.other,
                    });
                    force_apply_relocs = true;
                },
            },
            .weak => {},
        }

        try elf.updateGlobalDynamic(gsi, force_apply_relocs);

        return gsi;
    }

    assert(elf.globals.items.len == @backingInt(gsi));
    assert(elf.globals.addOneAssumeCapacity() == gsi.ptr(elf)); // populated later

    const name_ref: Section.Merge.Entry.Ref(.strtab) = try .fromString(opts.name, elf);

    // Create a symbol in a default state: SHN_UNDEF STB.WEAK STV_DEFAULT. After that we'll populate
    // the correct values using `mergeGlobalSymbolVisibility` and `setGlobalSymbolValue`.
    const sym_index: Symbol.Index = @fromBackingInt(@intCast(elf.symtab.items.len));
    elf.symtab.appendAssumeCapacity(.{
        .node = .none,
        .first_target_reloc = .none,
        .next_sibling = .null,
    });
    switch (elf.shdrPtr(.symtab)) {
        inline else => |shdr, class| {
            const Sym = class.ElfN().Sym;
            // Increase the symtab size...
            const old_size = @as(usize, @sizeOf(Sym)) * @backingInt(sym_index);
            assert(old_size == elf.targetLoad(&shdr.size));
            elf.targetStore(&shdr.size, @intCast(old_size + @sizeOf(Sym)));
            // ...then populate the newly-valid symbol pointer
            const sym = @field(elf.symPtr(sym_index), @tagName(class));
            sym.* = .{
                .name = @backingInt(name_ref),
                .value = 0,
                .size = 0,
                .info = .{ .type = .NOTYPE, .bind = .WEAK },
                .other = .{ .visibility = .DEFAULT },
                .shndx = std.elf.SHN_UNDEF,
            };
            if (elf.targetEndian() != std.lang.Endian.native) {
                std.mem.byteSwap(Sym, sym);
            }
            switch (elf.shndx.symtab_shndx) {
                .UNDEF => {},
                else => |symtab_shndx| {
                    const shndx_size_ptr = &@field(elf.shdrPtr(symtab_shndx), @tagName(class)).size;
                    const shndx_old_size = @as(usize, @sizeOf(u32)) * @backingInt(sym_index);
                    assert(shndx_old_size == elf.targetLoad(shndx_size_ptr));
                    const shndx_new_size = shndx_old_size + @sizeOf(u32);
                    elf.targetStore(shndx_size_ptr, @intCast(shndx_new_size));
                    @memset(symtab_shndx.node(elf).slice(&elf.mf)[shndx_old_size..shndx_new_size], 0);
                },
            }
        },
    }
    gsi.ptr(elf).* = .{
        .status = .{
            .bind = .weak,
            .is_common = false,
            .want_static_value = false,
            .owns_dynsym = false,
            .any_static_target_relocs = false,
            .any_static_relative_target_relocs = false,
            .any_dynamic_target_relocs = false,
        },
        .dynsym_index = 0,
        .symtab_index = sym_index,
        .prev_sibling = .null,
    };

    elf.mergeGlobalSymbolVisibility(gsi, opts.visibility);
    elf.mergeGlobalSymbolVisibility(gsi, resolved_name.visibility);
    elf.setGlobalSymbolBind(gsi, opts.bind);
    if (opts.shndx == .COMMON) {
        assert(opts.node == .none);
        assert(opts.bind == .strong);
        const common_align: Alignment = .fromByteUnits(
            std.math.ceilPowerOfTwoAssert(u64, @max(opts.value, 1)),
        );
        try elf.common_globals.putNoClobber(gpa, gsi, .{
            .size = opts.size,
            .@"align" = common_align,
        });
        switch (elf.ehdrType()) {
            .REL => try elf.setGlobalSymbolValue(gsi, .{
                .node = .none,
                .value = common_align.toByteUnits(),
                .size = opts.size,
                .type = opts.type,
                .shndx = .COMMON,
                .is_common = true,
            }),
            .DYN, .EXEC => try elf.setGlobalSymbolValue(gsi, .{
                .node = .none,
                .value = elf.shndx.bss.vaddr(elf) + try elf.allocNobitsSpace(
                    elf.shndx.bss,
                    common_align,
                    opts.size,
                ),
                .size = opts.size,
                .type = opts.type,
                .shndx = elf.shndx.bss,
                .is_common = true,
            }),
        }
    } else {
        try elf.setGlobalSymbolValue(gsi, .{
            .node = opts.node,
            .value = opts.value,
            .size = opts.size,
            .type = opts.type,
            .shndx = opts.shndx,
            .is_common = false,
            .other = opts.other,
        });
    }

    if (name.version != null and name.is_default_version) {
        const default_gop = try elf.default_version_globals.getOrPutAdapted(
            elf.base.comp.gpa,
            name.name,
            @as(Symbol.Global.DefaultVersionAdapter, .{ .elf = elf }),
        );
        if (!default_gop.found_existing) {
            // This symbol is becoming a default version.
            default_gop.key_ptr.* = gsi;
        } else if (default_gop.key_ptr.* != gsi) {
            return error.MultipleDefaultVersions;
        }
    }

    // We must pass `force_apply_relocs` as `true` here, because even though `gsi` itself was only
    // just created (so there are no relocations targeting it yet), it is possible that another
    // symbol is now an alias of it, in which case that symbol *does* need target relocations to be
    // re-applied.
    try elf.updateGlobalDynamic(gsi, true);

    return gsi;
}

/// Updates the dynsym index associated with the given global symbol; populates that dynsym entry if
/// necessary; removes unnecessary dynamic relocations; creates/removes PLT entries as needed; and
/// creates/removes copy relocations as needed. Put simply, updates all state related to dynamic
/// linking for the given symbol.
///
/// As well as on creation, this function should be called whenever any of the following properties
/// of a global symbol changes:
///
/// * visibility
/// * type
/// * whether a copy relocation is required
/// * whether a PLT entry is required
/// * whether it is defined
/// * whether there is a matching symbol in `dso_globals`
/// * for versioned symbols, whether it is the default symbol version
/// * for unversioned symbols, this symbol's default version in `dso_globals`
///
/// This function may re-apply relocations targeting the global. If the caller has itself performed
/// some operation which requires relocations to be re-applied, it can pass `force_apply_relocs` as
/// `true` to guarantee this function to do so.
fn updateGlobalDynamic(elf: *Elf, orig_gsi: Symbol.Global.Index, force_apply_relocs: bool) Error!void {
    const trace = tracy.trace(@src());
    defer trace.end();

    const gpa = elf.base.comp.gpa;

    const gsi = orig_gsi.resolveAlias(elf);

    trace.addText(gsi.rawName(elf).slice(elf));

    const maybe_alias_gsi = gsi.findAliaser(elf);

    var apply_relocs: bool = force_apply_relocs;

    _ = elf.defined_alias_globals.swapRemove(gsi); // not an alias

    if (maybe_alias_gsi) |alias_gsi| {
        if (gsi.defined(elf) and
            alias_gsi.defined(elf) and
            gsi.ptr(elf).status.bind == .strong and
            alias_gsi.ptr(elf).status.bind == .strong)
        {
            // `gsi` and `alias_gsi` both have strong definitions. For now we've arbitrarily decided
            // that `gsi`'s definition wins, but this needs to cause a "multiple definitions" error!
            try elf.defined_alias_globals.put(gpa, alias_gsi, {});
        } else {
            _ = elf.defined_alias_globals.swapRemove(alias_gsi);
        }

        _ = elf.unknown_globals.swapRemove(alias_gsi);
        if (try elf.deleteOwnedDynsym(alias_gsi)) {
            apply_relocs = true;
        }
    }

    const maybe_dso_global: ?*const DsoGlobals.Symbol = dso_global: {
        if (gsi.defined(elf)) {
            break :dso_global null;
        }
        if (elf.dso_globals.find(gsi.name(elf), gsi.version(elf))) |dso_global| {
            break :dso_global dso_global;
        }
        if (gsi.version(elf) == null) {
            if (elf.dso_globals.findDefaultVersion(gsi.name(elf))) |dso_global| {
                break :dso_global dso_global;
            }
        }
        break :dso_global null;
    };

    const visibility: std.elf.STV, const sym_type: std.elf.STT = switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
        inline else => |sym| info: {
            // If the symbol is undefined with type `STT.NOTYPE`, but there is a type available in
            // an input DSO, then use that symbol type!
            if (maybe_dso_global) |dso_global| {
                if (elf.targetLoad(&sym.shndx) == std.elf.SHN_UNDEF and
                    elf.targetLoad(&sym.info).type == .NOTYPE and
                    dso_global.type != .NOTYPE)
                {
                    elf.targetStore(&sym.info, .{
                        .type = dso_global.type,
                        .bind = elf.targetLoad(&sym.info).bind,
                    });
                }
            }

            break :info .{
                elf.targetLoad(&sym.other).visibility,
                elf.targetLoad(&sym.info).type,
            };
        },
    };

    const have_dynsym: bool = switch (elf.shndx.dynsym) {
        .UNDEF => false,
        else => switch (visibility) {
            .HIDDEN, .INTERNAL => false,
            // An undefined protected dynamic symbol would be pointless, because protected symbols
            // don't bind to external definitions; so only add to dynsym if we have a definition.
            .PROTECTED => gsi.defined(elf),
            // Executables conventionally do not put symbols in their dynamic symbol table unless a
            // definition is seen, while dynamic libraries just chuck 'em all in.
            .DEFAULT => switch (elf.base.comp.config.output_mode) {
                .Exe => gsi.defined(elf) or maybe_dso_global != null,
                .Lib => true,
                .Obj => unreachable, // we have a dynamic symbol table
            },
        },
    };
    if (!have_dynsym) {
        if (try elf.deleteOwnedDynsym(gsi)) {
            apply_relocs = true;
        }
        if (gsi.ptr(elf).dynsym_index != 0) {
            gsi.ptr(elf).dynsym_index = 0;
            try elf.changed_symtab_index.put(gpa, gsi, {});
        }
        if (maybe_alias_gsi) |alias_gsi| {
            if (alias_gsi.ptr(elf).dynsym_index != 0) {
                alias_gsi.ptr(elf).dynsym_index = 0;
                try elf.changed_symtab_index.put(gpa, alias_gsi, {});
            }
        }

        if (!gsi.defined(elf) and
            gsi.ptr(elf).status.bind == .strong and
            maybe_dso_global == null)
        {
            try elf.unknown_globals.put(gpa, gsi, {});
        } else {
            _ = elf.unknown_globals.swapRemove(gsi);
        }

        if (elf.ehdrType() != .REL) {
            assert(gsi.id().classifyValue(elf) != .dynamic);
        }

        if (try gsi.updateDynamicTargetRelocs(elf)) {
            apply_relocs = true;
        }
        if (maybe_alias_gsi) |alias_gsi| {
            if (try alias_gsi.updateDynamicTargetRelocs(elf)) {
                apply_relocs = true;
            }
        }

        if (apply_relocs) {
            gsi.id().applyTargetRelocs(elf);
            if (maybe_alias_gsi) |alias_gsi| {
                alias_gsi.id().applyTargetRelocs(elf);
            }
        }
        return;
    }

    // We need an owned dynsym entry. We can either reuse an existing one or create a new one.
    const new_dynsym_index: u32 = owned_dynsym_index: {
        if (gsi.ptr(elf).status.owns_dynsym) {
            break :owned_dynsym_index gsi.ptr(elf).dynsym_index;
        }

        // We're going to add a new entry to dynsym; ensure there's space in the relevant sections.
        const dynsym_size: u64, const dynsym_ent_size: u32 = switch (elf.shdrPtr(elf.shndx.dynsym)) {
            inline else => |shdr, class| .{
                elf.targetLoad(&shdr.size),
                @sizeOf(class.ElfN().Sym),
            },
        };
        const need_dynsym_len: u32 = @intCast(@divExact(dynsym_size, dynsym_ent_size) + 1);

        try elf.shndx.dynsym.node(elf).ensureMinimumSize(gpa, &elf.mf, need_dynsym_len * dynsym_ent_size);
        try elf.shndx.gnu_version.node(elf).ensureMinimumSize(gpa, &elf.mf, need_dynsym_len * 2);
        try elf.ensureDynsymHashCapacity(need_dynsym_len);

        // Explicitly reserve space first because that reservation could invalidate the name slice.
        try Section.Merge.Index.dynstr.ensureAdditionalCapacity(.@"1", gsi.name(elf).len, elf);
        const name_ref: Section.Merge.Entry.Ref(.dynstr) =
            .fromStringAssumeCapacity(gsi.name(elf), elf);

        const dynsym_index: u32 = switch (elf.shdrPtr(elf.shndx.dynsym)) {
            inline else => |shdr, class| new_dynsym_index: {
                const Sym = class.ElfN().Sym;

                // Increase the dynamic symbol table size...
                const old_size = elf.targetLoad(&shdr.size);
                elf.targetStore(&shdr.size, old_size + @sizeOf(Sym));
                const dynsym_index: u32 = @intCast(@divExact(old_size, @sizeOf(Sym)));

                // ...and the same for the symbol version table.
                const versym_shdr = @field(elf.shdrPtr(elf.shndx.gnu_version), @tagName(class));
                assert(elf.targetLoad(&versym_shdr.size) == dynsym_index * 2);
                elf.targetStore(&versym_shdr.size, (dynsym_index + 1) * 2);

                // Populate the symbol name (the other fields are set later).
                const sym = @field(elf.dynsymPtr(dynsym_index), @tagName(class));
                elf.targetStore(&sym.name, @backingInt(name_ref));

                break :new_dynsym_index dynsym_index;
            },
        };

        elf.appendDynsymHashEntry(dynsym_index);

        if (gsi.version(elf) != null) {
            try elf.versioned_dynsym_owners.putNoClobber(gpa, dynsym_index, gsi);
        }

        break :owned_dynsym_index dynsym_index;
    };

    gsi.ptr(elf).status.owns_dynsym = true;

    if (gsi.ptr(elf).dynsym_index != new_dynsym_index) {
        gsi.ptr(elf).dynsym_index = new_dynsym_index;
        try elf.changed_symtab_index.put(gpa, gsi, {});
    }
    if (maybe_alias_gsi) |alias_gsi| {
        if (alias_gsi.ptr(elf).dynsym_index != new_dynsym_index) {
            alias_gsi.ptr(elf).dynsym_index = new_dynsym_index;
            try elf.changed_symtab_index.put(gpa, alias_gsi, {});
        }
    }

    // Populate the dynsym info from the symtab.
    switch (elf.dynsymPtr(new_dynsym_index)) {
        inline else => |dynsym, class| {
            const sym = @field(elf.symPtr(gsi.ptr(elf).symtab_index), @tagName(class));
            // No byte swaps needed here because src values are already in target endian.
            dynsym.* = .{
                .name = dynsym.name,
                .value = sym.value,
                .size = sym.size,
                .info = sym.info,
                .other = sym.other,
                .shndx = sym.shndx,
            };
        },
    }

    const need_plt_entry: bool = plt: {
        switch (sym_type) {
            .FUNC, .GNU_IFUNC => {},
            else => {
                // Only functions can have PLT entries.
                break :plt false;
            },
        }
        if (visibility == .PROTECTED) {
            // No need for a PLT entry, since any definition is guaranteed to be defined locally.
            break :plt false;
        }
        if (gsi.defined(elf) and elf.base.comp.config.output_mode == .Exe) {
            // No need for a PLT entry, since there's already a non-preemptible local definition.
            break :plt false;
        }
        break :plt true;
    };
    if (need_plt_entry) {
        if (try elf.ensurePltEntry(gsi)) {
            apply_relocs = true;
        }
    } else if (gsi.pltEntry(elf)) |plt_entry| {
        elf.shndx.rela_plt.relaDeleteOne(elf, plt_entry.rela());
        assert(plt_entry.isDead(elf));
        apply_relocs = true;
    }

    const copy: enum { no, copy_reloc, canonical_plt } = copy: {
        if (elf.base.comp.config.output_mode != .Exe) {
            // Only executables can contain copy relocations.
            break :copy .no;
        }
        if (gsi.defined(elf)) {
            // No need for a copy relocation when there's a local definition (which we know is not
            // preemptible because this is the executable).
            break :copy .no;
        }
        if (!gsi.ptr(elf).status.want_static_value) {
            // Nobody's actually requesting a copy relocation, so no need to make one... unless the
            // alias is actually the one who needs it!
            const alias_gsi = maybe_alias_gsi orelse break :copy .no;
            if (!alias_gsi.ptr(elf).status.want_static_value) break :copy .no;
        }
        if (need_plt_entry) {
            break :copy .canonical_plt;
        }
        const dso_global = maybe_dso_global orelse {
            // We cannot create a copy relocation until we see the symbol in an input DSO.
            break :copy .no;
        };
        if (dso_global.type != .OBJECT) {
            // We can only create copy relocations for `STT.OBJECT` symbols.
            break :copy .no;
        }
        // A copy relocation was requested and is possible!
        if (elf.options.z_nocopyreloc) return elf.base.comp.link_diags.fail(
            "the program needs a copy of {q}, which '-z nocopyreloc' forbids; recompile with -fPIC",
            .{gsi.name(elf)},
        );
        break :copy .copy_reloc;
    };
    switch (copy) {
        .no => {
            if (elf.copied_globals.fetchSwapRemove(gsi)) |copied_global_kv| {
                // We previously made a copy relocation, but now have deemed it unnecessary.
                elf.shndx.rela_dyn.relaDeleteOne(elf, copied_global_kv.value.rela_index);
                apply_relocs = true;
            }
            if (!gsi.defined(elf)) {
                // The symbol is undefined, so its value in the symtab should be nonzero iff it has
                // a canonical PLT entry. We don't want one of those, so set the value to 0.
                switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| {
                        elf.targetStore(&sym.size, 0);
                        elf.targetStore(&sym.value, 0);
                    },
                }
                switch (elf.dynsymPtr(new_dynsym_index)) {
                    inline else => |sym| {
                        elf.targetStore(&sym.size, 0);
                        elf.targetStore(&sym.value, 0);
                    },
                }
            }
        },
        .copy_reloc => {
            const bss_shndx = try elf.shndx.bss.toSection(elf);
            const dso_global = maybe_dso_global.?;

            try elf.shndx.bss.ensureAligned(elf, dso_global.alignment);

            switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                inline else => |sym| elf.targetStore(&sym.size, @intCast(dso_global.size)),
            }
            switch (elf.dynsymPtr(new_dynsym_index)) {
                inline else => |dynsym| elf.targetStore(&dynsym.size, @intCast(dso_global.size)),
            }

            const gop = try elf.copied_globals.getOrPut(gpa, gsi);
            if (!gop.found_existing or
                !dso_global.alignment.check(gop.value_ptr.bss_offset) or
                dso_global.size > gop.value_ptr.bss_size)
            {
                // Either we haven't created this copy relocation yet, or we have but it now needs
                // to be bigger or to have a greater alignment.

                errdefer if (!gop.found_existing) assert(elf.copied_globals.pop().?.key == gsi);

                const bss_offset = try elf.allocNobitsSpace(
                    elf.shndx.bss,
                    dso_global.alignment,
                    dso_global.size,
                );
                const vaddr = elf.shndx.bss.vaddr(elf) + bss_offset;

                const rela_index: Section.RelaIndex = if (gop.found_existing) rela_index: {
                    elf.shndx.rela_dyn.relaSetOffset(elf, gop.value_ptr.rela_index, vaddr);
                    break :rela_index gop.value_ptr.rela_index;
                } else rela_index: {
                    try elf.shndx.rela_dyn.relaEnsureAdditionalCapacity(elf, 1);
                    break :rela_index elf.shndx.rela_dyn.relaAddOneAssumeCapacity(elf, .{
                        .type = .copy(elf),
                        .offset = vaddr,
                        .raw_sym_index = new_dynsym_index,
                        .addend = 0,
                    });
                };

                gop.value_ptr.* = .{
                    .rela_index = rela_index,
                    .bss_offset = bss_offset,
                    .bss_size = dso_global.size,
                };

                // We have added a copy relocation so we now own the canonical address of the symbol.
                switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| elf.targetStore(&sym.value, @intCast(vaddr)),
                }
                switch (elf.dynsymPtr(new_dynsym_index)) {
                    inline else => |sym| elf.targetStore(&sym.value, @intCast(vaddr)),
                }
                apply_relocs = true;
            }
            assert(dso_global.alignment.check(gop.value_ptr.bss_offset));
            // For a copy relocation we should also set the shndx to `.bss` in the dynamic symbol
            // table. We don't do it in the symtab, because if we did, `Symbol.Global.Index.defined`
            // would incorrectly believe there was actually a local definition.
            switch (elf.dynsymPtr(new_dynsym_index)) {
                inline else => |dynsym| elf.targetStore(&dynsym.shndx, bss_shndx),
            }
        },
        .canonical_plt => {
            const old_sym_val = gsi.id().value(elf);
            const plt_entry_addr = gsi.pltEntry(elf).?.targetAddr(elf) +
                @as(u64, if (elf.ehdrMachine() == .PPC64) ppc_plt_canonical else 0);
            if (old_sym_val != plt_entry_addr) {
                switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| {
                        elf.targetStore(&sym.size, 0);
                        elf.targetStore(&sym.value, @intCast(plt_entry_addr));
                    },
                }
                switch (elf.dynsymPtr(new_dynsym_index)) {
                    inline else => |sym| {
                        elf.targetStore(&sym.size, 0);
                        elf.targetStore(&sym.value, @intCast(plt_entry_addr));
                    },
                }
                apply_relocs = true;
            }
        },
    }

    // We couldn't set up the symbol versioning entry until now because it could be affected by the
    // choice of whether we emit a copy relocation.
    {
        const dynsym_versym: std.elf.Versym = versym: {
            // If there's a definition, just use the version in the symbol name.
            if (gsi.defined(elf)) {
                if (gsi.version(elf)) |version| {
                    // We want to add the version to dynstr, but we need to explicitly reserve space
                    // first because that reservation could invalidate the version slice.
                    try Section.Merge.Index.dynstr.ensureAdditionalCapacity(.@"1", version.len, elf);
                    break :versym .{
                        .VERSION = try elf.verdefId(.fromStringAssumeCapacity(gsi.version(elf).?, elf)),
                        .HIDDEN = !gsi.isDefaultDefinition(elf),
                    };
                }
                break :versym .GLOBAL;
            }

            // ...but if it's undefined, we need to consult the matching input DSO global.
            if (maybe_dso_global) |dso_global| {
                if (dso_global.version.unwrap()) |version| break :versym .{
                    .VERSION = try elf.verneedId(
                        dso_global.soname,
                        try .fromString(version.slice(&elf.dso_globals), elf),
                    ),
                    .HIDDEN = false,
                };
            }

            // Otherwise, use `.LOCAL`, unless we emitted a copy relocation or canonical PLT entry,
            // in which case the symbol is technically defined so should be `.GLOBAL`.
            break :versym switch (copy) {
                .no => .LOCAL,
                .copy_reloc, .canonical_plt => .GLOBAL,
            };
        };

        elf.targetStore(&elf.versymSlice()[new_dynsym_index], dynsym_versym);
    }

    if (!gsi.defined(elf) and
        gsi.ptr(elf).status.bind == .strong and
        maybe_dso_global == null)
    {
        try elf.unknown_globals.put(gpa, gsi, {});
    } else {
        _ = elf.unknown_globals.swapRemove(gsi);
    }

    if (try gsi.updateDynamicTargetRelocs(elf)) {
        apply_relocs = true;
    }
    if (maybe_alias_gsi) |alias_gsi| {
        if (try alias_gsi.updateDynamicTargetRelocs(elf)) {
            apply_relocs = true;
        }
    }

    if (apply_relocs) {
        gsi.id().applyTargetRelocs(elf);
        if (maybe_alias_gsi) |alias_gsi| {
            alias_gsi.id().applyTargetRelocs(elf);
        }
    }
}
/// Every call to this function *must* be followed by a call to `updateGlobalDynamic` with the
/// `force_apply_relocs` argument set to `true`. This ensures that the dynamic symbol table is kept
/// up-to-date, unnecessary PLT entries or copy relocations are removed, and that relocations are
/// applied when necessary.
fn setGlobalSymbolValue(elf: *Elf, gsi: Symbol.Global.Index, new: struct {
    node: MappedFile.Node.Index.Optional,
    value: u64,
    size: ?u64,
    type: ?std.elf.STT,
    shndx: Section.Index,
    is_common: bool,
    other: u5 = 0,
}) Error!void {
    const shndx = try new.shndx.toSection(elf);
    const global_ptr = gsi.ptr(elf);
    const symbol_ptr = global_ptr.symtab_index.ptr(elf);

    if (global_ptr.symtab_index.firstSibling(elf)) |first_sibling| {
        switch (symbol_ptr.next_sibling.unwrap()) {
            .local => {}, // includes `.null`
            .global => |next_gsi| {
                const next_global_ptr = next_gsi.ptr(elf);
                assert(next_global_ptr.prev_sibling.unwrap().global == gsi);
                next_global_ptr.prev_sibling = global_ptr.prev_sibling;
            },
        }
        switch (global_ptr.prev_sibling) {
            else => |prev_sibling| {
                const prev_symbol_ptr = prev_sibling.index(elf).ptr(elf);
                assert(prev_symbol_ptr.next_sibling.unwrap().global == gsi);
                prev_symbol_ptr.next_sibling = symbol_ptr.next_sibling;
            },
            .null => {
                assert(first_sibling.* == gsi.id());
                first_sibling.* = symbol_ptr.next_sibling;
            },
        }
    } else {
        assert(symbol_ptr.next_sibling == Symbol.Id.null);
        assert(global_ptr.prev_sibling == Symbol.Id.null);
    }

    global_ptr.status.is_common = new.is_common;
    symbol_ptr.node = new.node;
    switch (elf.symPtr(global_ptr.symtab_index)) {
        inline else => |sym| {
            elf.targetStore(&sym.value, @intCast(new.value));
            if (new.size) |size| elf.targetStore(&sym.size, @intCast(size));
            elf.targetStore(&sym.shndx, shndx);
            elf.targetStore(&sym.other, .{ .visibility = elf.targetLoad(&sym.other).visibility, .unused = new.other });
            switch (elf.shndx.symtab_shndx) {
                .UNDEF => assert(shndx != std.elf.SHN_XINDEX),
                else => |symtab_shndx| elf.targetStore(
                    @as(*u32, @ptrCast(@alignCast(
                        symtab_shndx.node(elf).slice(&elf.mf)[@as(usize, @sizeOf(u32)) *
                            @backingInt(global_ptr.symtab_index) ..][0..4],
                    ))),
                    switch (shndx) {
                        else => 0,
                        std.elf.SHN_XINDEX => new.shndx.toSectionIndex().?,
                    },
                ),
            }
            if (new.type) |@"type"| {
                const old_bind = elf.targetLoad(&sym.info).bind;
                elf.targetStore(&sym.info, .{
                    .type = @"type",
                    .bind = old_bind,
                });
            }
        },
    }

    if (global_ptr.symtab_index.firstSibling(elf)) |first_sibling| {
        symbol_ptr.next_sibling = first_sibling.*;
        switch (first_sibling.unwrap()) {
            .local => {}, // includes `.null`
            .global => |next_gsi| {
                const next_global_ptr = next_gsi.ptr(elf);
                assert(next_global_ptr.prev_sibling == Symbol.Id.null);
                next_global_ptr.prev_sibling = gsi.id();
            },
        }
        first_sibling.* = gsi.id();
    } else symbol_ptr.next_sibling = .null;
    global_ptr.prev_sibling = .null;
}

fn setGlobalSymbolBind(
    elf: *Elf,
    gsi: Symbol.Global.Index,
    bind: Symbol.Global.Bind,
) void {
    gsi.ptr(elf).status.bind = bind;
    switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
        inline else => |sym| {
            const old_info = elf.targetLoad(&sym.info);
            elf.targetStore(&sym.info, .{
                .type = old_info.type,
                .bind = switch (old_info.bind) {
                    .LOCAL => .LOCAL, // demoted global
                    else => switch (bind) {
                        .strong => .GLOBAL,
                        .weak => .WEAK,
                    },
                },
            });
        },
    }
}

/// When the same global symbol appears in two inputs---even if one symbol is defined and the other
/// undefined---their visibility values are combined to determine the resulting visibility.
///
/// Every call to this function *must* be followed by a call to `updateGlobalDynamic` since changes
/// to symbol visibility can affect the dynamic symbol table entry.
fn mergeGlobalSymbolVisibility(
    elf: *Elf,
    gsi: Symbol.Global.Index,
    other_visibility: std.elf.STV,
) void {
    const old_visibility: std.elf.STV = switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
        inline else => |sym| elf.targetLoad(&sym.other).visibility,
    };

    // The new visibility is basically whichever of the old and new is "stricter", with the most
    // strict being INTERNAL, followed by HIDDEN, PROTECTED, DEFAULT.
    const new_visibility: std.elf.STV = switch (old_visibility) {
        .INTERNAL => .INTERNAL,
        .HIDDEN => switch (other_visibility) {
            .INTERNAL => .INTERNAL,
            .HIDDEN, .PROTECTED, .DEFAULT => .HIDDEN,
        },
        .PROTECTED => switch (other_visibility) {
            .INTERNAL => .INTERNAL,
            .HIDDEN => .HIDDEN,
            .PROTECTED, .DEFAULT => .PROTECTED,
        },
        .DEFAULT => switch (other_visibility) {
            .INTERNAL => .INTERNAL,
            .HIDDEN => .HIDDEN,
            .PROTECTED => .PROTECTED,
            .DEFAULT => .DEFAULT,
        },
    };
    switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
        inline else => |sym| elf.targetStore(
            &sym.other,
            .{ .visibility = new_visibility, .unused = elf.targetLoad(&sym.other).unused },
        ),
    }

    if (elf.ehdrType() == .REL) return;

    // We also need to deal with a concept I call "symbol demotion". If a symbol is `STV_HIDDEN` or
    // `STV_INTERNAL`, and we're emitting an ELF module (executable or shared object, as opposed to
    // a relocatable), then the symbol should be "demoted" to binding `STB.LOCAL` in the output.
    // TODO: after the latest batch of refactors, I'm unsure if this logic should be here anymore. I
    // think it should probably live in `updateGlobalDynamic` instead.
    const old_demoted: bool = switch (old_visibility) {
        .INTERNAL, .HIDDEN => true,
        .DEFAULT, .PROTECTED => false,
    };
    const new_demoted: bool = switch (new_visibility) {
        .INTERNAL, .HIDDEN => true,
        .DEFAULT, .PROTECTED => false,
    };
    if (!old_demoted and new_demoted) {
        switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
            inline else => |sym| elf.targetStore(&sym.info, .{
                .type = elf.targetLoad(&sym.info).type,
                .bind = .LOCAL,
            }),
        }
        elf.moveDemotedGlobal(gsi);
    }
}
/// If a symbol which was STB.GLOBAL/STB.WEAK becomes STB.LOCAL (see `mergeGlobalSymbolVisibility`),
/// the symbol must be moved from the "globals" part of the symtab to the "locals" part, because ELF
/// requires that all STB.LOCAL symbols in a symbol table appear before any global symbols.
fn moveDemotedGlobal(elf: *Elf, gsi: Symbol.Global.Index) void {
    assert(elf.ehdrType() != .REL); // demotion only happens when emitting an ELF module
    const global_ptr = gsi.ptr(elf);
    switch (elf.shdrPtr(.symtab)) {
        inline else => |shdr, class| {
            // `shdr.info` stores the index of the first global symbol. We are going to swap the
            // demoted symbol with that first global symbol, then increment that start index.
            const dest_index: Symbol.Index = @fromBackingInt(elf.targetLoad(&shdr.info));
            const src_index = global_ptr.symtab_index;

            // This global should currently be in the "global symbols" part of the symtab, since our
            // job is to move it *out* of that part:
            assert(@backingInt(src_index) >= @backingInt(dest_index));

            elf.targetStore(&shdr.info, @backingInt(dest_index) + 1);

            if (src_index != dest_index) {
                // The demoted global was not the first global in the symtab, so we need to swap it
                // to its new location.

                const src_sym_ptr = @field(elf.symPtr(src_index), @tagName(class));
                const dest_sym_ptr = @field(elf.symPtr(dest_index), @tagName(class));

                const other_gsi = elf.globalBySym(dest_index);
                assert(other_gsi.ptr(elf).symtab_index == dest_index);

                // First swap the symtab entries...
                std.mem.swap(class.ElfN().Sym, src_sym_ptr, dest_sym_ptr);
                // ...then the `elf.symtab` metadata...
                std.mem.swap(Symbol, src_index.ptr(elf), dest_index.ptr(elf));
                // ...then update the `elf.globals` tracking.
                global_ptr.symtab_index = dest_index;
                other_gsi.ptr(elf).symtab_index = src_index;
            }
        },
    }
}
/// If `gsi` owns a dynsym entry, deletes that entry from the `.dynsym` section and marks `gsi` as
/// no longer owning it. All state depending on the dynamic symbol is also deleted. To keep the
/// dynamic symbol table compact, the last entry in the table is swapped into the place of the
/// removed one (all associated bookkeeping is handled by this function).
///
/// Returns `true` if a PLT entry or copy relocation for the global symbol was removed, indicating
/// that the caller must at some point re-apply relocations targeting `gsi`.
fn deleteOwnedDynsym(elf: *Elf, gsi: Symbol.Global.Index) std.mem.Allocator.Error!bool {
    if (!gsi.ptr(elf).status.owns_dynsym) {
        return false;
    }

    const gpa = elf.base.comp.gpa;

    const dynsym_index = gsi.ptr(elf).dynsym_index;
    assert(dynsym_index != 0);
    gsi.ptr(elf).status.owns_dynsym = false;

    var apply_relocs: bool = false;
    if (elf.copied_globals.fetchSwapRemove(gsi)) |copied_global_kv| {
        elf.shndx.rela_dyn.relaDeleteOne(elf, copied_global_kv.value.rela_index);
        apply_relocs = true;
    }
    if (gsi.pltEntry(elf)) |plt_entry| {
        elf.shndx.rela_plt.relaDeleteOne(elf, plt_entry.rela());
        assert(plt_entry.isDead(elf));
        apply_relocs = true;
    }

    switch (elf.shdrPtr(elf.shndx.dynsym)) {
        inline else => |dynsym_shdr, class| {
            const ent_size = @sizeOf(class.ElfN().Sym);
            assert(elf.targetLoad(&dynsym_shdr.entsize) == ent_size);

            // We're going to decrease the size of `.dynsym`, thereby removing its last index.
            const old_size = elf.targetLoad(&dynsym_shdr.size);
            const new_size = old_size - ent_size;
            const pop_dynsym_index: u32 = @intCast(@divExact(new_size, ent_size));

            elf.popDynsymHashEntry(pop_dynsym_index);

            _ = elf.versioned_dynsym_owners.swapRemove(dynsym_index);

            if (dynsym_index != pop_dynsym_index) {
                // The demoted global wasn't the last entry, so move whatever entry we just
                // truncated out of dynsym into its place.

                const moved_gsi = elf.globalByDynsym(pop_dynsym_index);

                elf.clearDynsymHashEntry(dynsym_index);

                const src_dynsym_ptr = @field(elf.dynsymPtr(pop_dynsym_index), @tagName(class));
                const dest_dynsym_ptr = @field(elf.dynsymPtr(dynsym_index), @tagName(class));

                const versym = elf.versymSlice();

                dest_dynsym_ptr.* = src_dynsym_ptr.*;
                versym[dynsym_index] = versym[pop_dynsym_index];

                moved_gsi.ptr(elf).dynsym_index = @intCast(dynsym_index);

                elf.populateDynsymHashEntry(dynsym_index);

                if (elf.versioned_dynsym_owners.getIndex(pop_dynsym_index)) |map_index| {
                    elf.versioned_dynsym_owners.setKey(map_index, dynsym_index);
                }

                // Since that symbol's dynsym index has changed, we'll have to update any
                // relocation entries targeting it.
                try elf.changed_symtab_index.put(gpa, moved_gsi, {});

                // If `moved_gsi` is a versioned symbol, then it may have an unversioned
                // alias with the same dynsym index.
                if (moved_gsi.version(elf) != null) {
                    if (elf.globalByName(.{
                        .name = moved_gsi.name(elf),
                        .version = null,
                    })) |unversioned_gsi| {
                        if (unversioned_gsi.ptr(elf).dynsym_index == pop_dynsym_index) {
                            assert(!unversioned_gsi.ptr(elf).status.owns_dynsym);
                            unversioned_gsi.ptr(elf).dynsym_index = @intCast(dynsym_index);
                            try elf.changed_symtab_index.put(gpa, unversioned_gsi, {});
                        }
                    }
                }
            }

            // Now that we've given that symbol a new home, actually decrease the section size.
            elf.targetStore(&dynsym_shdr.size, new_size);

            const versym_shdr = @field(elf.shdrPtr(elf.shndx.gnu_version), @tagName(class));
            assert(elf.targetLoad(&versym_shdr.size) == (pop_dynsym_index + 1) * 2);
            elf.targetStore(&versym_shdr.size, pop_dynsym_index * 2);
        },
    }

    return apply_relocs;
}

const Symbol = struct {
    /// The node which this symbol's value is defined relative to. Possible values are:
    /// * `.none` for a SHN_ABS or SHN_COMMON or SHN_UNDEF symbol, *or* a symbol in `.bss`/`.tbss`
    /// * A section (the symbol's value is some vaddr in that section)
    /// * An input section (the symbol's value is some vaddr in that input section)
    /// * A NAV, UAV, or lazy code/data (the symbol's value is exactly the vaddr of that node)
    node: MappedFile.Node.Index.Optional,

    /// The head of a linked list of relocations targeting this symbol.
    first_target_reloc: Reloc.Index,

    /// The next entry in a linked list of symbols.
    /// If `node` is not `.none`, this list contains all symbols within that node.
    /// Otherwise if this is a bss/tbss symbol, this list contains all bss/tbss symbols.
    /// Otherwise this is `.null` for absolute and undefined symbols.
    next_sibling: Symbol.Id,

    const Global = struct {
        status: bitpack struct(u8) {
            /// We cannot reliably recover this information from the symbol table, because symbols
            /// with visibility `STV_HIDDEN` are "demoted" to `STB.LOCAL` binding, yet we must still
            /// consider them strong or weak for the purposes of the link.
            bind: Symbol.Global.Bind,
            is_common: bool,
            /// Initially set to `false`. If a relocation is added which targets this symbol and
            /// wants it to have a statically-known value, this flag is set to signal to
            /// `updateGlobalDynamic` that it may need to create a copy relocation.
            want_static_value: bool,
            /// Every entry in `.dynsym` is "owned" by exactly one `Symbol.Global`. If this flag is
            /// set, then `Symbol.Global.dynsym_index` is non-zero and refers to a dynsym entry
            /// owned by this global. Otherwise, if `Symbol.Global.dynsym_index` is non-zero, this
            /// `Symbol.Global` is an "alias" of a default version of this symbol (e.g. 'foo' is an
            /// alias of 'foo@@version') and `Symbol.Global.dynsym_index` refers to that symbol's
            /// dynsym entry
            owns_dynsym: bool,
            any_static_target_relocs: bool,
            any_static_relative_target_relocs: bool,
            any_dynamic_target_relocs: bool,
            _: u1 = 0,
        },

        dynsym_index: u32,

        /// The current index of the symtab entry for this global symbol.
        symtab_index: Symbol.Index,

        /// The previous entry in the same linked list as `Symbol.next_sibling`. This only exists
        /// for global symbols because local symbols never need to be removed.
        prev_sibling: Symbol.Id,

        /// The logical key of `Elf.globals_by_name`. Although versioned symbol names are stored in
        /// the form "foo@version" or "foo@@version" in the symbol table, it is generally convenient
        /// to consider the name and version as separate values.
        const VersionedName = struct {
            name: []const u8,
            version: ?[]const u8,

            const Adapter = struct {
                elf: *const Elf,
                pub fn eql(ctx: Adapter, lhs_key: VersionedName, _: void, rhs_index: usize) bool {
                    const elf = ctx.elf;
                    const rhs_gsi: Symbol.Global.Index = @fromBackingInt(@intCast(rhs_index));

                    if (!std.mem.eql(u8, lhs_key.name, rhs_gsi.name(elf))) return false;

                    if (lhs_key.version) |lhs_version| {
                        const rhs_version = rhs_gsi.version(elf) orelse return false;
                        return std.mem.eql(u8, lhs_version, rhs_version);
                    } else {
                        return rhs_gsi.version(elf) == null;
                    }
                }
                pub fn hash(ctx: Adapter, key: VersionedName) u32 {
                    _ = ctx;
                    var h: std.hash.Wyhash = .init(0);
                    h.update(key.name);
                    if (key.version) |version| {
                        h.update("@");
                        h.update(version);
                    }
                    return @truncate(h.final());
                }
            };
        };

        const DefaultVersionAdapter = struct {
            elf: *const Elf,
            pub fn eql(
                ctx: DefaultVersionAdapter,
                lhs_name: []const u8,
                rhs_gsi: Symbol.Global.Index,
                _: usize,
            ) bool {
                const elf = ctx.elf;
                return std.mem.eql(u8, lhs_name, rhs_gsi.name(elf));
            }
            pub fn hash(ctx: DefaultVersionAdapter, name: []const u8) u32 {
                _ = ctx;
                return std.array_hash_map.hashString(name);
            }
        };

        const Index = enum(u32) {
            _,

            fn ptr(gsi: Symbol.Global.Index, elf: *const Elf) *Symbol.Global {
                return &elf.globals.items[@backingInt(gsi)];
            }

            fn id(gsi: Symbol.Global.Index) Symbol.Id {
                return .{ .kind = .global, .raw = @intCast(@backingInt(gsi)) };
            }

            fn pltEntry(gsi: Symbol.Global.Index, elf: *const Elf) ?PltEntry {
                const plt_entry: PltEntry = @fromBackingInt(@intCast(
                    elf.plt.getIndex(gsi.resolveAlias(elf)) orelse return null,
                ));
                return if (plt_entry.isDead(elf)) null else plt_entry;
            }

            /// Does not traverse aliases: if 'foo' is an alias for 'foo@@version', then `false`
            /// will be returned for 'foo', even though 'foo@@version' is defined.
            fn defined(gsi: Symbol.Global.Index, elf: *const Elf) bool {
                return gsi.ptr(elf).symtab_index.shndx(elf) != .UNDEF;
            }

            fn rawName(gsi: Symbol.Global.Index, elf: *const Elf) Section.Merge.Entry.Ref(.strtab) {
                return @fromBackingInt(switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| elf.targetLoad(&sym.name),
                });
            }
            fn name(gsi: Symbol.Global.Index, elf: *const Elf) []const u8 {
                return parseVersionedSymbolName(gsi.rawName(elf).slice(elf)).name;
            }
            fn version(gsi: Symbol.Global.Index, elf: *const Elf) ?[]const u8 {
                return parseVersionedSymbolName(gsi.rawName(elf).slice(elf)).version;
            }
            fn isDefaultDefinition(gsi: Symbol.Global.Index, elf: *const Elf) bool {
                return parseVersionedSymbolName(gsi.rawName(elf).slice(elf)).is_default_version;
            }

            fn dynsymIndex(gsi: Symbol.Global.Index, elf: *const Elf) ?u32 {
                const dynsym_index = gsi.ptr(elf).dynsym_index;
                if (dynsym_index == 0) {
                    return null;
                } else {
                    return dynsym_index;
                }
            }

            /// One global symbol may be an "alias" of another, which means that the global's value
            /// is defined to be equal to the value of the other. The original global's symbol table
            /// entry is effectively ignored while it is acting as an alias, and it will not own an
            /// entry in the dynamic symbol table.
            ///
            /// This function will return the symbol for which `gsi` is an alias. If `gsi` is not an
            /// alias, then `gsi` itself is returned.
            ///
            /// At the time of writing, there is only one situation in which one global may alias
            /// another: if an unversioned symbol "foo" is undefined, and a default-versioned symbol
            /// "foo@@version" is defined, then "foo" is considered an alias for "foo@@version". We
            /// cannot simply combine the globals, because it is possible that a future incremental
            /// update would cause the globals to become separate again (e.g. due to a definition of
            /// "foo@@version" being replaced with a definition for "foo@version", which is the same
            /// symbol but no longer acting as a default version).
            ///
            /// See also `findAliaser`, which maps in the opposite direction, i.e. given a global,
            /// returns all globals which alias it.
            fn resolveAlias(gsi: Symbol.Global.Index, elf: *const Elf) Symbol.Global.Index {
                if (elf.ehdrType() == .REL) {
                    // It's too early to combine 'foo@@v' with 'foo'---let the final static linker
                    // invocation do that.
                    return gsi;
                }

                if (gsi.version(elf) != null) {
                    // An explicitly versioned symbol is not overriden by a default version.
                    return gsi;
                }

                const default_gsi: Symbol.Global.Index = default_gsi: {
                    if (elf.default_version_globals.getIndexAdapted(
                        gsi.name(elf),
                        @as(Symbol.Global.DefaultVersionAdapter, .{ .elf = elf }),
                    )) |index| {
                        break :default_gsi elf.default_version_globals.keys()[index];
                    }
                    if (elf.dso_globals.findDefaultVersion(gsi.name(elf))) |dso_global| {
                        if (elf.globalByName(.{
                            .name = gsi.name(elf),
                            .version = dso_global.version.unwrap().?.slice(&elf.dso_globals),
                        })) |default_gsi| {
                            break :default_gsi default_gsi;
                        }
                    }
                    return gsi; // no default symbol version exists
                };

                if (!gsi.defined(elf)) {
                    // Always use the default version if the unversioned symbol isn't defined.
                    return default_gsi;
                } else if (!default_gsi.defined(elf)) {
                    // If the unverisoned symbol is defined and the default version is undefined,
                    // then ignore the default version: local definitions always take priority.
                    return gsi;
                }

                // `gsi` and `default_gsi` are both defined: the winner depends on the symbol binds.
                // If both are strong, there will be an error, so the answer doesn't matter. In that
                // case, we arbitrarily choose to consider the versioned symbol the winner. This is
                // useful because it makes it easier for `updateGlobalDynamic` to detect this case
                // and track it in `elf.defined_alias_globals`.
                return switch (gsi.ptr(elf).status.bind) {
                    .strong => switch (default_gsi.ptr(elf).status.bind) {
                        .strong => default_gsi,
                        .weak => gsi,
                    },
                    .weak => default_gsi,
                };
            }

            /// Effectively the opposite of `resolveAlias`; given a global symbol, returns the index
            /// of the single other global which aliases it, if any. The signature of this function
            /// implies that each global may have at most one global which is an alias for it.
            fn findAliaser(gsi: Symbol.Global.Index, elf: *Elf) ?Symbol.Global.Index {
                if (gsi.version(elf) == null) {
                    return null;
                }
                const unversioned_gsi = elf.globalByName(.{
                    .name = gsi.name(elf),
                    .version = null,
                }) orelse {
                    return null;
                };
                assert(unversioned_gsi != gsi);
                if (unversioned_gsi.resolveAlias(elf) == gsi) {
                    return unversioned_gsi;
                }
                return null;
            }

            /// Like `dynsymIndex`, except also returns `null` if `gsi` is the unversioned alias for
            /// a default symbol version. This means that for each dynsym entry, there is exactly
            /// one `Symbol.Global` which will return that dynsym index here.
            fn ownedDynsymIndex(gsi: Symbol.Global.Index, elf: *Elf) ?u32 {
                if (gsi.ptr(elf).status.owns_dynsym) {
                    const dynsym_index = gsi.ptr(elf).dynsym_index;
                    assert(dynsym_index != 0);
                    return dynsym_index;
                }
                return null;
            }

            /// Updates the dynamic relocations associated with relocations targeting `gsi`, adding
            /// or removing them as needed based on the current classification of `gsi`.
            ///
            /// Returns `true` if any relocations were updated, in which case relocations targeting
            /// `gsi` must be re-applied by the caller.
            fn updateDynamicTargetRelocs(gsi: Symbol.Global.Index, elf: *Elf) Error!bool {
                const trace = tracy.trace(@src());
                defer trace.end();

                if (elf.shndx.dynamic == .UNDEF) return false;

                const status = &gsi.ptr(elf).status;
                switch (gsi.id().classifyValue(elf)) {
                    .static => {
                        if (!status.any_dynamic_target_relocs and
                            !status.any_static_relative_target_relocs)
                        {
                            return false;
                        }
                    },
                    .static_relative => {
                        if (!status.any_dynamic_target_relocs and
                            !status.any_static_target_relocs)
                        {
                            return false;
                        }
                    },
                    .dynamic => {
                        if (!status.any_static_target_relocs and
                            !status.any_static_relative_target_relocs)
                        {
                            return false;
                        }
                    },
                }
                status.any_static_target_relocs = false;
                status.any_static_relative_target_relocs = false;
                status.any_dynamic_target_relocs = false;

                var ri = gsi.ptr(elf).symtab_index.ptr(elf).first_target_reloc;
                while (ri != .none) {
                    const reloc = ri.ptr(elf);
                    assert(reloc.target_payload.symbol == gsi.id());
                    try ri.updateDynamicReloc(elf);
                    ri = reloc.next;
                }

                return true;
            }

            const Optional = enum(u32) {
                none = std.math.maxInt(u32),
                _,

                fn wrap(gsi: Symbol.Global.Index) Symbol.Global.Index.Optional {
                    return @bitCast(gsi);
                }
                fn unwrap(ogsi: Symbol.Global.Index.Optional) ?Symbol.Global.Index {
                    return switch (ogsi) {
                        .none => null,
                        _ => @bitCast(ogsi),
                    };
                }
            };
        };

        const Bind = enum(u1) { strong, weak };

        const AddOptions = struct {
            node: MappedFile.Node.Index.Optional,
            name: []const u8,
            lib_name: ?[]const u8 = null,
            value: u64,
            size: u64,
            type: std.elf.STT,
            bind: Symbol.Global.Bind,
            visibility: std.elf.STV,
            shndx: Section.Index,
            /// The upper bits of `st_other`: the processor's.
            other: u5 = 0,
        };
    };

    /// An index directly into the symtab. These values are not stable (global symbols are sometimes
    /// moved to new locations in the symtab) and therefore should only be used ephemerally.
    ///
    /// Local symbols *do* have stable indices into the symtab; see `Symbol.LocalIndex`.
    ///
    /// For a stable reference to an arbitrary symbol, see `Symbol.Id`.
    const Index = enum(u32) {
        null = 0,
        _,

        fn ptr(si: Symbol.Index, elf: *const Elf) *Symbol {
            return &elf.symtab.items[@backingInt(si)];
        }

        fn shndx(si: Symbol.Index, elf: *const Elf) Section.Index {
            return switch (elf.symPtr(si)) {
                inline else => |sym| .fromSection(elf.targetLoad(&sym.shndx)),
            };
        }

        fn @"type"(si: Symbol.Index, elf: *const Elf) std.elf.STT {
            return switch (elf.symPtr(si)) {
                inline else => |sym| elf.targetLoad(&sym.info).type,
            };
        }

        /// Returns the head of the linked list of symbols containing this symbol.
        fn firstSibling(symbol: Symbol.Index, elf: *const Elf) ?*Symbol.Id {
            const symbol_ptr = symbol.ptr(elf);
            const parent_shndx = parent_shndx: {
                const symbol_ni = symbol_ptr.node.unwrap() orelse switch (symbol.shndx(elf)) {
                    .UNDEF, .ABS, .COMMON => return null,
                    else => |parent_shndx| break :parent_shndx parent_shndx,
                };
                switch (elf.getNode(symbol_ni)) {
                    else => unreachable,
                    .well_known_section,
                    .custom_section,
                    => |parent_shndx| break :parent_shndx parent_shndx,
                    inline .input_section, .merge_section => |si| return &si.ptr(elf).first_symbol,
                    inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| {
                        const zav = mi.zav(elf);
                        return switch (zav.symbol()) {
                            .null => &zav.first_symbol,
                            else => |zav_symbol| &zav_symbol.index().ptr(elf).next_sibling,
                        };
                    },
                }
            };
            // We want the section symbol to remain the first entry, so if it exists treat *its*
            // `next_sibling` as the linked list head.
            const first_symbol = &parent_shndx.ptr(elf).first_symbol;
            const first_index = first_symbol.index(elf);
            return switch (first_index.type(elf)) {
                else => first_symbol,
                .SECTION => &first_index.ptr(elf).next_sibling,
            };
        }
    };

    /// A `Symbol.LocalIndex` is a raw index into the symtab like `Symbol.Index`, but it guarantees
    /// that the symbol in question has STB.LOCAL binding, which guarantees that its symtab index is
    /// stable so can be stored long-term without needing to be updated
    ///
    /// This is because symbols which have STB.LOCAL binding in the output file gain fixed symtab
    /// indices, thanks to a combination of a few factors:
    /// * We never remove STB.LOCAL symbols
    /// * There is no symbol ordering requirement *within* the leading range of STB.LOCAL symbols
    /// * A symbol visibility which demotes a global to STB.LOCAL binding can never be reverted by
    ///   a subsequent operation (different visibilities resolve to the "strictest" one)
    const LocalIndex = enum(u32) {
        null = 0,
        _,

        fn index(lsi: Symbol.LocalIndex) Symbol.Index {
            return @bitCast(lsi);
        }

        fn id(lsi: Symbol.LocalIndex) Symbol.Id {
            return .{ .kind = .local, .raw = @intCast(@backingInt(lsi)) };
        }
    };

    /// Opaque, stable identifier for a symbol. Does not necessarily equal the index into the symtab.
    const Id = bitpack struct(u32) {
        kind: enum(u1) { local, global },
        raw: u31,

        const @"null" = Symbol.LocalIndex.null.id();

        fn unwrap(symbol: Symbol.Id) union(enum) {
            local: Symbol.LocalIndex,
            global: Symbol.Global.Index,
        } {
            return switch (symbol.kind) {
                .local => .{ .local = @fromBackingInt(symbol.raw) },
                .global => .{ .global = @fromBackingInt(symbol.raw) },
            };
        }

        fn toTypeErased(symbol: Symbol.Id) link.File.SymbolId {
            return @bitCast(symbol);
        }
        pub fn fromTypeErased(symbol: link.File.SymbolId) Symbol.Id {
            return @bitCast(symbol);
        }

        fn index(symbol: Symbol.Id, elf: *const Elf) Symbol.Index {
            return switch (symbol.unwrap()) {
                .local => |lsi| lsi.index(),
                .global => |gsi| gsi.ptr(elf).symtab_index,
            };
        }

        /// Returns the `Symbol.Id` which determines the resolved value, size, etc of `s`.
        ///
        /// See `Symbol.Global.Index.resolveAlias` for details.
        fn resolveAlias(symbol: Symbol.Id, elf: *const Elf) Symbol.Id {
            return switch (symbol.unwrap()) {
                .local => |lsi| lsi.id(),
                .global => |gsi| gsi.resolveAlias(elf).id(),
            };
        }

        /// Returns the value of this symbol, or 0 if it is undefined. If the symbol is an undefined
        /// global for which we have emitted a copy relocation, returns the virtual address of that
        /// copy relocation, which the symbol is guaranteed to resolve to at runtime.
        fn value(symbol: Symbol.Id, elf: *const Elf) u64 {
            return switch (elf.symPtr(symbol.resolveAlias(elf).index(elf))) {
                inline else => |sym| elf.targetLoad(&sym.value),
            };
        }

        fn size(symbol: Symbol.Id, elf: *const Elf) u64 {
            return switch (elf.symPtr(symbol.resolveAlias(elf).index(elf))) {
                inline else => |sym| elf.targetLoad(&sym.size),
            };
        }

        fn flushMoved(sym_id: Symbol.Id, elf: *Elf, new_value: u64) void {
            assert(sym_id != Symbol.Id.null);
            const sym_index = sym_id.index(elf);

            switch (elf.symPtr(sym_index)) {
                inline else => |sym| elf.targetStore(&sym.value, @intCast(new_value)),
            }

            switch (sym_id.unwrap()) {
                .local => {},
                .global => |gsi| if (gsi.ownedDynsymIndex(elf)) |dynsym_index| {
                    switch (elf.dynsymPtr(dynsym_index)) {
                        inline else => |sym| elf.targetStore(&sym.value, @intCast(new_value)),
                    }
                },
            }

            sym_id.applyTargetRelocs(elf);

            switch (sym_id.unwrap()) {
                .local => {},
                .global => |gsi| if (gsi.findAliaser(elf)) |alias_gsi| {
                    alias_gsi.id().applyTargetRelocs(elf);
                },
            }
        }

        fn applyTargetRelocs(sym_id: Symbol.Id, elf: *Elf) void {
            const trace = tracy.trace(@src());
            defer trace.end();

            var ri = sym_id.index(elf).ptr(elf).first_target_reloc;
            while (ri != .none) {
                const reloc = ri.ptr(elf);
                assert(reloc.target_payload.symbol == sym_id);
                reloc.apply(elf);
                ri = reloc.next;
            }

            if (elf.got.getIndex(.{ .symbol = sym_id })) |got_index| {
                elf.updateGotEntry(got_index);
            }
            if (elf.got.getIndex(.{ .tpoff = sym_id })) |got_index| {
                elf.updateGotEntry(got_index);
            }
            if (elf.got.getIndex(.{ .tlsgd0 = sym_id })) |got_index| {
                assert(elf.got.keys()[got_index + 1].tlsgd1 == sym_id);
                elf.updateGotEntry(got_index);
                elf.updateGotEntry(got_index + 1);
            }
            if (elf.got.getIndex(.{ .tlsdesc0 = sym_id })) |got_index| {
                assert(elf.got.keys()[got_index + 1].tlsdesc1 == sym_id);
                elf.updateGotEntry(got_index);
                elf.updateGotEntry(got_index + 1);
            }
        }

        /// Returns `true` if the target of `s` has moved, meaning the symbol's value will change at
        /// some point due to a call to `flushMoved`.
        fn hasMoved(symbol: Symbol.Id, elf: *const Elf) bool {
            const resolved = symbol.resolveAlias(elf);
            if (resolved.index(elf).ptr(elf).node.unwrap()) |node| {
                return node.hasMoved(&elf.mf);
            }
            switch (resolved.unwrap()) {
                .local => {},
                .global => |gsi| if (elf.copied_globals.contains(gsi)) {
                    return elf.bss_moved or elf.ni.data.hasMoved(&elf.mf);
                },
            }
            return false;
        }

        fn classifyValue(symbol: Symbol.Id, elf: *const Elf) Symbol.ValueClass {
            const comp = elf.base.comp;

            const resolved_sym = symbol.resolveAlias(elf);

            const symtab_shndx: Section.Index, const visibility: std.elf.STV = switch (elf.symPtr(resolved_sym.index(elf))) {
                inline else => |sym_ptr| .{
                    .fromSection(elf.targetLoad(&sym_ptr.shndx)),
                    elf.targetLoad(&sym_ptr.other).visibility,
                },
            };

            const shndx = switch (resolved_sym.unwrap()) {
                .local => |lsi| shndx: {
                    assert(lsi == .null or symtab_shndx != .UNDEF);
                    assert(visibility == .DEFAULT);
                    break :shndx symtab_shndx;
                },
                .global => |gsi| shndx: {
                    const shndx: Section.Index = s: {
                        if (symtab_shndx == .UNDEF and gsi.dynsymIndex(elf) != null) {
                            // canonical PLT entry?
                            if (resolved_sym.value(elf) != 0) break :s elf.shndx.plt;
                            // copy relocation?
                            if (elf.copied_globals.contains(gsi)) break :s .data;
                        } else {
                            assert(!elf.copied_globals.contains(gsi));
                        }
                        break :s symtab_shndx;
                    };

                    // Check for dynamic symbols before falling into the static path.
                    if (gsi.dynsymIndex(elf) != null and visibility == .DEFAULT) {
                        if (shndx == .UNDEF) {
                            // There is no local definition of this symbol.
                            return .dynamic;
                        } else if (comp.config.output_mode != .Exe) {
                            // There is a local definition, but it is preemptible at runtime.
                            return .dynamic;
                        }
                    }

                    break :shndx shndx;
                },
            };

            if (shndx.hasRuntimeLoadAddress(elf)) {
                // This symbol's value is a virtual address relative to a runtime-known load address.
                return .static_relative;
            }

            return .static;
        }
    };

    const ValueClass = enum {
        /// This symbol's value is guaranteed to equal `sym.value(elf)`.
        static,
        /// This symbol's value is an offset of `sym.value(elf)` from the runtime-known load address of
        /// this DSO (which is position-independent).
        static_relative,
        /// This symbol's definition does not necessarily come from this DSO, so is not known until RTLD
        /// runs. Therefore, a dynamic (runtime) relocation is necessary.
        dynamic,
    };
};

fn globalByName(elf: *const Elf, name: Symbol.Global.VersionedName) ?Symbol.Global.Index {
    const adapter: Symbol.Global.VersionedName.Adapter = .{ .elf = elf };
    const index_raw = elf.globals_by_name.getIndexAdapted(name, adapter) orelse return null;
    return @fromBackingInt(@intCast(index_raw));
}
fn globalBySym(elf: *Elf, sym_index: Symbol.Index) Symbol.Global.Index {
    const name_ref: Section.Merge.Entry.Ref(.strtab) = @fromBackingInt(switch (elf.symPtr(sym_index)) {
        inline else => |sym| elf.targetLoad(&sym.name),
    });
    const name = parseVersionedSymbolName(name_ref.slice(elf));
    return elf.globalByName(.{ .name = name.name, .version = name.version }).?;
}
fn globalByDynsym(elf: *Elf, dynsym_index: u32) Symbol.Global.Index {
    // Versioned symbols have different names in the normal symbol table vs the dynamic symbol
    // table. In those cases, a hash map holds an "override":
    if (elf.versioned_dynsym_owners.get(dynsym_index)) |gsi| {
        assert(gsi.ownedDynsymIndex(elf) == dynsym_index);
        return gsi;
    }
    // For all other symbols, we can just take the name of the dynamic symbol table entry, and look
    // up the global with that name.
    const name_ref: Section.Merge.Entry.Ref(.dynstr) =
        @fromBackingInt(switch (elf.dynsymPtr(dynsym_index)) {
            inline else => |dynsym| elf.targetLoad(&dynsym.name),
        });
    const gsi = elf.globalByName(.{ .name = name_ref.slice(elf), .version = null }).?;
    assert(gsi.ownedDynsymIndex(elf) == dynsym_index);
    return gsi;
}

pub fn symbolForAtom(elf: *Elf, atom: link.File.AtomId) link.File.SymbolId {
    const lsi: Symbol.LocalIndex = switch (elf.getNode(Node.fromAtom(atom))) {
        .deleted,
        .archive,
        .archive_header,
        .archive_input_member,
        .archive_elf_member_header,
        .elf,
        .ehdr,
        .shdr,
        .segment,
        .well_known_section,
        .custom_section,
        .input_section,
        .merge_section,
        .compile_unit_range,
        .zav_range_end,
        .debug_abbrev,
        .debug_addr,
        .eh_frame_cie,
        .eh_frame_fde,
        .eh_frame_footer,
        .debug_frame_cie,
        .debug_frame_fde,
        .debug_str_offsets,
        .debug_info_header,
        .debug_info_qualified_type,
        .debug_info_const,
        .debug_info_global,
        .debug_info_func,
        .debug_info_decl,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_footer,
        .debug_line_header,
        .debug_line_func,
        .debug_rnglists_header,
        .debug_rnglists_compile_unit,
        .debug_rnglists_module,
        => unreachable,
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| mi.zav(elf).symbol(),
    };
    return lsi.id().toTypeErased();
}
pub fn lazySymbol(elf: *Elf, lazy: link.File.LazySymbol) link.Error!link.File.SymbolId {
    return elf.lazySymbolInner(lazy) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
    };
}
fn lazySymbolInner(elf: *Elf, lazy: link.File.LazySymbol) Error!link.File.SymbolId {
    const comp = elf.base.comp;
    const gpa = comp.gpa;

    try elf.nodes.ensureUnusedCapacity(gpa, 3); // range, range end, node
    try elf.lazy.getPtr(lazy.kind).map.ensureUnusedCapacity(gpa, 1);

    const gop = elf.lazy.getPtr(lazy.kind).map.getOrPutAssumeCapacity(lazy.ty);
    if (!gop.found_existing) {
        const shndx: Section.Index, const sym_type: std.elf.STT = switch (lazy.kind) {
            .code => .{ .text, .FUNC },
            .const_data => .{ .rodata, .OBJECT },
        };
        const shndx_ni = shndx.node(elf);
        const alignment: Alignment = switch (lazy.kind) {
            .code => a: {
                const target = comp.getTarget();
                break :a .fromIp(switch (comp.root_mod.optimize_mode) {
                    .debug, .safe, .fast => target_util.defaultFunctionAlignment(target),
                    .small => target_util.minFunctionAlignment(target),
                });
            },
            .const_data => elf.dataAlign(.@"1"),
        };
        const parent_ni = switch (lazy.kind) {
            .code => try Zav.Range.getOrCreate(elf, shndx_ni, .compile_unit_ranges, alignment),
            .const_data => shndx_ni,
        };
        try shndx.ensureAligned(elf, alignment);
        const node = elf.addNodeAssumeCapacity(
            try parent_ni.addFloatingChild(gpa, &elf.mf, .{
                .alignment = alignment,
                // At the start of its parent it would otherwise count as in place already, and
                // its symbol would keep the value 0.
                .moved = true,
            }),
            switch (lazy.kind) {
                .code => .{ .lazy_code = @fromBackingInt(@intCast(gop.index)) },
                .const_data => .{ .lazy_const_data = @fromBackingInt(@intCast(gop.index)) },
            },
        );
        var name_buf: [std.fmt.count("__lazy_const_data_{d}", .{std.math.maxInt(u32)})]u8 = undefined;
        const name = std.mem.print(&name_buf, "__lazy_{t}_{d}", .{ lazy.kind, gop.index }) catch
            unreachable;
        gop.value_ptr.* = .{
            .first_symbol = .null,
            .first_reloc = .none,
        };
        _ = try elf.addLocalSymbol(.{
            .node = .wrap(node),
            .name = name,
            .value = 0,
            .size = 0,
            .type = sym_type,
            .shndx = shndx,
        });
        elf.base.comp.link_prog_node.increaseEstimatedTotalItems(1);
    }
    return gop.value_ptr.first_symbol.toTypeErased();
}
pub const ExternSymbolOpts = struct {
    name: []const u8,
    lib_name: ?[]const u8,
    type: std.elf.STT,
    linkage: std.lang.GlobalLinkage = .strong,
    visibility: std.lang.SymbolVisibility = .default,
};
pub fn externSymbol(elf: *Elf, opts: ExternSymbolOpts) link.Error!link.File.SymbolId {
    const diags = &elf.base.comp.link_diags;
    return (elf.externSymbolInner(opts) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
    }).toTypeErased();
}
fn externSymbolInner(elf: *Elf, opts: ExternSymbolOpts) Error!Symbol.Id {
    const gsi = elf.addGlobalSymbol(.{
        .node = .none,
        .name = opts.name,
        .lib_name = opts.lib_name,
        .value = 0,
        .size = 0,
        .type = opts.type,
        .bind = switch (opts.linkage) {
            .strong => .strong,
            .weak => .weak,
        },
        .visibility = switch (opts.visibility) {
            .default => .DEFAULT,
            .hidden => .HIDDEN,
            .protected => .PROTECTED,
        },
        .shndx = .UNDEF,
    }) catch |err| switch (err) {
        error.MultipleDefinitions => unreachable, // shndx is undef
        error.MultipleDefaultVersions => unreachable, // shndx is undef
        error.UndefinedDefaultVersion => return elf.base.comp.link_diags.fail(
            "symbol {q} specifies default version without defining it",
            .{opts.name},
        ),
        else => |e| return e,
    };
    return gsi.id();
}
pub fn addAtomReloc(
    elf: *Elf,
    atom: link.File.AtomId,
    offset: u64,
    target: link.File.SymbolId,
    addend: i64,
    @"type": MachineRelocType,
) link.Error!void {
    return elf.addReloc(
        Node.fromAtom(atom),
        offset,
        .{ .symbol = .fromTypeErased(target) },
        addend,
        @"type",
    );
}
pub fn addReloc(
    elf: *Elf,
    node: MappedFile.Node.Index,
    offset: u64,
    target: Reloc.Target,
    addend: i64,
    @"type": MachineRelocType,
) link.Error!void {
    const diags = &elf.base.comp.link_diags;
    elf.ensureUnusedRelocCapacity(node, 1) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
    };
    elf.addRelocAssumeCapacity(node, offset, target, addend, @"type") catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
        error.UnknownRelocation => unreachable, // codegen bug
        error.NonStaticRelocation => unreachable, // codegen bug
        // Inline assembly can ask for any.
        error.UnimplementedRelocation => return diags.fail("relocation type '{f}' is not supported for this symbol", .{@"type".fmt(elf)}),
    };
}
pub fn navSymbol(elf: *Elf, nav_index: InternPool.Nav.Index) link.Error!link.File.SymbolId {
    const diags = &elf.base.comp.link_diags;
    const zcu = elf.base.comp.zcu.?;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);
    if (nav.getExtern(ip)) |@"extern"| {
        return elf.externSymbol(.{
            .name = @"extern".name.toSlice(ip),
            .lib_name = @"extern".lib_name.toSlice(ip),
            .type = elf.navType(nav.resolved.?),
            .linkage = @"extern".linkage,
            .visibility = @"extern".visibility,
        });
    }
    const nmi = elf.navMapIndex(zcu, nav_index) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
    };
    return nmi.zav(elf).symbol().id().toTypeErased();
}
pub fn relocSymAddr(elf: *Elf, reloc_info: link.File.RelocInfo) link.Error!void {
    const target: Symbol.Id = .fromTypeErased(reloc_info.target);
    try elf.addReloc(
        switch (reloc_info.parent) {
            .none => unreachable,
            .atom_index => |atom_id| Node.fromAtom(atom_id),
            .debug_output => |debug_output| debug_output.dwarf2.info_writer.node,
        },
        reloc_info.offset,
        .{ .symbol = target },
        reloc_info.addend,
        // Pointers have half the size of what the file's format calls an address, and those to
        // functions count words.
        if (elf.ehdrMachine() == .AVR)
            .{ .AVR = if (target.index(elf).type(elf) == .FUNC) .@"16_PM" else .@"16" }
        else
            .absAddr(elf),
    );
}
pub fn uavSymbol(
    elf: *Elf,
    pt: Zcu.PerThread,
    uav_val: InternPool.Index,
    uav_align: InternPool.Alignment,
) link.Error!link.File.SymbolId {
    _ = pt;
    const diags = &elf.base.comp.link_diags;
    const umi = elf.uavMapIndex(uav_val, uav_align) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
    };
    return umi.zav(elf).symbol().id().toTypeErased();
}

pub fn open(
    arena: std.mem.Allocator,
    comp: *Compilation,
    path: std.Build.Cache.Path,
    options: link.File.OpenOptions,
) !*Elf {
    return create(arena, comp, path, options);
}
pub fn createEmpty(
    arena: std.mem.Allocator,
    comp: *Compilation,
    path: std.Build.Cache.Path,
    options: link.File.OpenOptions,
) !*Elf {
    return create(arena, comp, path, options);
}
fn create(
    arena: std.mem.Allocator,
    comp: *Compilation,
    path: std.Build.Cache.Path,
    options: link.File.OpenOptions,
) !*Elf {
    const io = comp.io;
    const target = &comp.root_mod.resolved_target.result;
    assert(target.ofmt == .elf);
    const class: std.elf.CLASS = switch (target.ptrBitWidth()) {
        0...32 => .@"32",
        33...64 => .@"64",
        else => return error.UnsupportedELFArchitecture,
    };
    const data: std.elf.DATA = switch (target.cpu.arch.endian()) {
        .little => .@"2LSB",
        .big => .@"2MSB",
    };
    const osabi: std.elf.OSABI = switch (target.os.tag) {
        else => .NONE, // might be changed to `.GNU` by `checkInputIdent`
        .freestanding, .other => .STANDALONE,
        .netbsd => .NETBSD,
        .illumos => .SOLARIS,
        .freebsd, .ps4 => .FREEBSD,
        .openbsd => .OPENBSD,
        .cuda => .CUDA,
        .amdhsa => .AMDGPU_HSA,
    };
    const @"type": EhdrType = switch (comp.config.output_mode) {
        .Exe => if (comp.config.pie or target.os.tag == .haiku) .DYN else .EXEC,
        .Lib => switch (comp.config.link_mode) {
            .static => .REL,
            .dynamic => .DYN,
        },
        .Obj => .REL,
    };
    const machine = EhdrMachine.fromElf(target.toElfMachine()) orelse {
        std.debug.panic("TODO(Elf2): add support for target machine '{t}'", .{target.toElfMachine()});
    };
    if (machine == .ARM and @"type" != .REL and comp.config.link_mode == .dynamic and target.cpu.has(.arm, .mclass)) {
        // The table of linked functions is ARM code.
        return comp.link_diags.fail("microcontrollers have no dynamic linking", .{});
    }
    if (machine == .AVR and @"type" != .REL) {
        if (comp.config.link_mode == .dynamic) return comp.link_diags.fail("AVR has no dynamic linking", .{});
        if (comp.config.incremental) return comp.link_diags.fail("AVR: only object files can be updated incrementally, not programs", .{});
        if (target.cpu.arch.endian() != std.lang.Endian.native) return comp.link_diags.fail("AVR: no programs on a big-endian computer, only object files", .{});
    }
    if (machine == .MIPS and target.abi.isN32()) {
        return comp.link_diags.fail("MIPS: the ABI N32 is not supported without LLD", .{});
    }
    if (machine == .MIPS and comp.config.incremental and
        (@"type" != .EXEC or comp.config.link_mode == .dynamic))
    {
        // `finishRel` and `finishMipsInfo`.
        return comp.link_diags.fail("MIPS: only static executables can be updated incrementally, not outputs with relocations", .{});
    }
    if (hasRel(machine, @"type") and comp.config.incremental and
        (@"type" != .EXEC or comp.config.link_mode == .dynamic))
    {
        // `finishRel` turns the relocation sections into their final form, which is not updatable.
        return comp.link_diags.fail("32-bit {s}: only static executables can be updated incrementally, not outputs with relocations", .{
            if (machine == .ARM) "ARM" else "x86",
        });
    }
    const maybe_interp = switch (comp.config.link_mode) {
        .static => null,
        .dynamic => switch (comp.config.output_mode) {
            .Exe => target.dynamic_linker.get(),
            .Lib => if (comp.root_mod.resolved_target.is_explicit_dynamic_linker)
                target.dynamic_linker.get()
            else
                null,
            .Obj => null,
        },
    };

    const opts: Options = try .init(arena, comp, &options, @"type".toElf(), defaultPageSize(machine));

    const elf = try arena.create(Elf);
    elf.* = .{
        .base = .{
            .tag = .elf2,

            .comp = comp,
            .emit = path,

            .file = null,
            .gc_sections = false,
            .print_gc_sections = false,
            .build_id = if (@"type" == .REL) .none else options.build_id,
            .allow_shlib_undefined = false,
            .stack_size = 0,
        },
        .options = options,
        .opts = opts,
        .archives = .init(comp.gpa),
        .libraries = .init(comp.gpa),
        .mf = .init,
        .ehdr_fields = .{
            .class = class,
            .type = @"type",
            .machine = machine,
        },
        .ni = .{
            .elf = undefined,
            .ehdr = undefined,
            .shdr = undefined,
            .rodata = undefined,
            .phdr = undefined,
            .text = undefined,
            .data = undefined,
            .data_rel_ro = undefined,
            .tls = .none,
            .gnu_eh_frame = .none,
        },
        .extra_phdrs = .{ .start = 0, .len = 0 },
        .build_id_shndx = .UNDEF,
        .after_prelink = false,
        .archive = null,
        .nodes = .empty,
        .shdrs = .empty,
        .phdrs = &.{},
        .shndx = .{
            .got = .UNDEF,
            .got_plt = .UNDEF,
            .plt = .UNDEF,
            .plt_sec = .UNDEF,
            .dynsym = .UNDEF,
            .dynstr = .UNDEF,
            .dynamic = .UNDEF,
            .hash = .UNDEF,
            .tdata = .UNDEF,
            .rela_dyn = .UNDEF,
            .rela_plt = .UNDEF,
            .gnu_version = .UNDEF,
            .gnu_version_d = .UNDEF,
            .gnu_version_r = .UNDEF,
            .debug_abbrev = .UNDEF,
            .debug_addr = .UNDEF,
            .eh_frame_hdr = .UNDEF,
            .eh_frame = .UNDEF,
            .debug_frame = .UNDEF,
            .debug_info = .UNDEF,
            .debug_line = .UNDEF,
            .debug_rnglists = .UNDEF,
            .debug_str_offsets = .UNDEF,
            .bss = .UNDEF,
            .tbss = .UNDEF,
            .init_array = .UNDEF,
            .fini_array = .UNDEF,
            .preinit_array = .UNDEF,
            .symtab_shndx = .UNDEF,
        },
        .dynamic = .{
            .flags = 0,
            .flags_1 = 0,
            .rpath = .empty,
            .soname = .empty,
        },
        .symtab = .empty,
        .globals = .empty,
        .globals_by_name = .empty,
        .default_version_globals = .empty,
        .unknown_globals = .empty,
        .defined_alias_globals = .empty,
        .copied_globals = .empty,
        .common_globals = .empty,
        .versioned_dynsym_owners = .empty,
        .verdef = .empty,
        .verneed = .empty,
        .last_verneed_file_index = 0,
        // This is initially 2 because that is the first user-defined version index.
        // 0 and 1 are reserved for `VER_NDX_LOCAL` and `VER_NDX_GLOBAL`.
        .next_version_id = 2,
        .dso_globals = .{
            .string_bytes = .empty,
            .symbols = .empty,
            .default_sym_vers = .empty,
        },

        .bss_moved = false,
        .section_first_target_reloc = .empty,

        .init_array_priorities = try .create(arena),
        .fini_array_priorities = try .create(arena),

        .got = .empty,
        .plt = .empty,
        .plt_first_reloc = .none,
        .eh_frame_hdr_first_reloc = .none,
        .arm_unwinds = false,
        .arm_exidx_phndx = 0,
        .needed = .empty,
        .inputs = .empty,
        .input_pending_index = 0,
        .input_sections = .empty,
        .input_section_names = .empty,
        .raw_reloc_types = .empty,
        .section_symbols = .empty,
        .symbol_numbers = &.{},
        .removed_globals = .empty,
        .input_section_pending_index = 0,
        .merge_sections = .empty,
        .zav_ranges = comptime .initFill(.empty),
        .one_shot_fixups = .empty,
        .navs = .empty,
        .uavs = .empty,
        .lazy = comptime .initFill(.{
            .map = .empty,
            .pending_index = 0,
        }),
        .pending_uavs = .empty,
        .relocs = .empty,
        .got_relocs = .empty,
        .mips_gp_disp = .null,
        .got_symbol = .null,
        .tls_size_relocs = .empty,
        .section_by_name = .empty,
        .changed_symtab_index = .empty,
        .textrel_count = 0,
        .entry_gsi = undefined,
        .linker_symbols = .empty,

        .dwarf = .init(&elf.base, switch (comp.config.debug_format) {
            .strip => .@"32", // for .eh_frame
            .dwarf => |v| v,
            .code_view, .nsdi => unreachable,
        }),
        .debug_abbrev_first_target_reloc = .none,
        .debug_addr_first_target_reloc = .none,
        .debug_addr_relocs = .empty,
        .debug_frame_cie_first_target_reloc = .none,
        .debug_info_header_first_reloc = .none,
        .debug_line_header_first_target_reloc = .none,
        .debug_line_header_first_reloc = .none,
        .debug_line_str_msi = undefined,
        .debug_rnglists_header_first_target_reloc = .none,
        .debug_rnglists_compile_unit_relocs = .empty,
        .debug_str_msi = undefined,
        .debug_str_offsets_first_target_reloc = .none,
        .debug_str_offsets_relocs = .empty,
        .debug_consts = .empty,
        .debug_globals = .empty,
        .debug_funcs = .empty,
        .debug_decls = .empty,

        .overflowed_reloc_count = 0,
        .misaligned_reloc_count = 0,
        .illegal_dynamic_type_reloc_count = 0,
        .illegal_dynamic_section_reloc_count = 0,

        .const_prog_node = .none,
        .input_prog_node = .none,
    };
    errdefer elf.base.destroy();

    const file = try path.root_dir.handle.createFile(io, path.sub_path, .{
        .read = true,
        .permissions = link.File.determinePermissions(comp.config.output_mode, comp.config.link_mode),
    });
    elf.base.file = file;
    try elf.mf.map(comp.gpa, io, file);
    elf.mf.compacts = !comp.config.incremental and !options.enable_link_snapshots;

    try elf.initHeaders(arena, class, data, osabi, @"type", machine, maybe_interp);
    if (elf.base.build_id != .none) try elf.addBuildIdSection();
    return elf;
}

pub fn deinit(elf: *Elf) void {
    const gpa = elf.base.comp.gpa;
    elf.opts.deinit(gpa);
    elf.archives.deinit(gpa);
    elf.libraries.deinit(gpa);
    elf.mf.deinit(gpa);
    elf.nodes.deinit(gpa);
    elf.shdrs.deinit(gpa);
    gpa.free(elf.phdrs);
    elf.symtab.deinit(gpa);
    elf.globals.deinit(gpa);
    elf.globals_by_name.deinit(gpa);
    elf.default_version_globals.deinit(gpa);
    elf.unknown_globals.deinit(gpa);
    elf.defined_alias_globals.deinit(gpa);
    elf.copied_globals.deinit(gpa);
    elf.common_globals.deinit(gpa);
    elf.versioned_dynsym_owners.deinit(gpa);
    elf.verdef.deinit(gpa);
    elf.verneed.deinit(gpa);
    elf.dso_globals.string_bytes.deinit(gpa);
    elf.dso_globals.symbols.deinit(gpa);
    elf.dso_globals.default_sym_vers.deinit(gpa);
    elf.section_first_target_reloc.deinit(gpa);
    elf.got.deinit(gpa);
    elf.plt.deinit(gpa);
    elf.needed.deinit(gpa);
    for (elf.inputs.items) |input| if (input.member) |m| gpa.free(m);
    elf.inputs.deinit(gpa);
    elf.input_sections.deinit(gpa);
    elf.input_section_names.deinit(gpa);
    elf.raw_reloc_types.deinit(gpa);
    elf.section_symbols.deinit(gpa);
    gpa.free(elf.symbol_numbers);
    elf.removed_globals.deinit(gpa);
    for (elf.merge_sections.values()) |*merge_section| merge_section.deinit(gpa);
    elf.merge_sections.deinit(gpa);
    for (&elf.zav_ranges.values) |*zav_range| zav_range.deinit(gpa);
    elf.one_shot_fixups.deinit(gpa);
    elf.navs.deinit(gpa);
    elf.uavs.deinit(gpa);
    for (&elf.lazy.values) |*lazy| lazy.map.deinit(gpa);
    elf.pending_uavs.deinit(gpa);
    elf.relocs.deinit(gpa);
    elf.got_relocs.deinit(gpa);
    elf.tls_size_relocs.deinit(gpa);
    elf.section_by_name.deinit(gpa);
    elf.changed_symtab_index.deinit(gpa);
    elf.linker_symbols.deinit(gpa);

    elf.dwarf.deinit();
    elf.debug_addr_relocs.deinit(gpa);
    elf.debug_rnglists_compile_unit_relocs.deinit(gpa);
    elf.debug_str_offsets_relocs.deinit(gpa);
    elf.debug_consts.deinit(gpa);
    elf.debug_globals.deinit(gpa);
    elf.debug_funcs.deinit(gpa);
    elf.debug_decls.deinit(gpa);

    elf.* = undefined;
}

/// `flushInner` writes the note once the rest of the file is complete.
fn addBuildIdSection(elf: *Elf) Error!void {
    const gpa = elf.base.comp.gpa;
    const name_ref: Section.Merge.Entry.Ref(.shstrtab) = try .fromString(build_id_name, elf);
    try elf.section_by_name.ensureUnusedCapacity(gpa, 1);
    const size = finish.build_id_header_size + finish.buildIdSize(elf.base.build_id);
    elf.build_id_shndx = try elf.addSection(elf.ni.rodata, .{
        .name = build_id_name,
        .type = .PROGBITS, // until `finishPhdrs`
        .flags = .{ .ALLOC = true },
        .size = std.mem.alignForward(u64, size, 4),
        .addralign = .@"4",
        .node_tag = .custom,
    });
    elf.section_by_name.putAssumeCapacityNoClobber(name_ref, {});
    try elf.updateSegmentLoadAddresses();
}
const build_id_name = ".note.gnu.build-id";

fn initHeaders(
    elf: *Elf,
    arena: std.mem.Allocator,
    class: std.elf.CLASS,
    data: std.elf.DATA,
    osabi: std.elf.OSABI,
    @"type": EhdrType,
    machine: EhdrMachine,
    maybe_interp: ?[]const u8,
) Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;

    const is_archive = comp.config.output_mode == .Lib and comp.config.link_mode == .static;
    const have_dynamic = switch (@"type") {
        .REL => false,
        .EXEC => comp.config.link_mode == .dynamic,
        // sBPF (Solana): the artifact is ET_DYN but, per the PC3-measured
        // loader contract (design §4.4), carries NO .dynamic/.dynsym/.hash/
        // relocation/PLT/GOT sections — every R_SBF_* reloc is resolved
        // statically at link time and the loader enters via e_entry. So the
        // BPF machine is driven through the non-dynamic emission path even
        // though its ELF type is DYN; this also avoids the no-PLT/no-GOT
        // panics (PltInfo.fromMachine etc.) that FEAT-003 left as markers.
        .DYN => machine != .BPF,
    };
    // Whether the GOT/PLT scaffold (and its sections/segments/symbols) is
    // emitted. Historically this was exactly `@"type" != .REL`. sBPF is the
    // sole exception: it is ET_DYN yet emits no GOT/PLT (design §4.4), so the
    // scaffold is suppressed ONLY for the BPF machine. All other targets —
    // including non-dynamic static executables — keep the original behavior.
    // AVR has none either: `finalizeAvr` makes the program.
    const emit_got_plt = @"type" != .REL and machine != .BPF and machine != .AVR;
    const have_arm_attributes = @"type" == .REL and machine == .ARM and arm_attributes.have;
    elf.arm_unwinds = @"type" != .REL and armUnwinds(comp);
    // Not a linked program of Solana: `finalizeBpfSolanaObject` keeps nothing for debuggers.
    const described = machine.debugArch(@"type") != null;
    const have_eh_frame = described and !machine.onlyDebugFrame() and comp.config.any_unwind_tables;
    const have_debug_frame = machine.onlyDebugFrame() or !comp.config.any_unwind_tables;
    const have_self_hosted_debug_info = described and switch (comp.config.debug_format) {
        .strip => false,
        .dwarf => comp.zcu != null and !comp.config.use_llvm,
        .code_view, .nsdi => unreachable,
    };
    const addr_align: Alignment = switch (class) {
        .NONE, _ => unreachable,
        .@"32" => .@"4",
        .@"64" => .@"8",
    };

    // Minimum alignment for an arbitrarily-chosen set of "large" nodes in the file (e.g. common
    // sections), to allow `MappedFile` to perform operations more efficiently. The downside to
    // using `elf.mf.flags.block_size` is that it causes outputs to be potentially unreproducible
    // across host filesystems, so in the future we may want to set this to `.@"1"` when using a
    // build mode that requires reproducibility.
    //
    // It can be handy to temporarily set this to `.@"1"` when working on the linker, because it
    // prevents alignment bugs from being hidden by your filesystem's block alignment.
    const node_block_align = elf.mf.flags.block_size;

    const plt: PltInfo = .fromMachine(machine);
    // Its entries only know how to jump to a function that is known.
    if (machine == .PPC64 or machine == .PPC or machine == .@"68K" or machine == .SPARC) elf.options.z_now = true;

    const shnum: u32 = shnum: {
        var shnum: u32 = 1; // reserved ("null") shdr
        shnum += 1; // .symtab
        shnum += 1; // .shstrtab
        shnum += 1; // .strtab
        shnum += @intFromBool(maybe_interp != null); // .interp
        shnum += 1; // .rodata
        shnum += 1; // .text
        shnum += 1; // .data
        shnum += 1; // .bss
        shnum += @intFromBool(comp.config.any_non_single_threaded); // .tdata
        shnum += @intFromBool(comp.config.any_non_single_threaded); // .tbss
        shnum += 1; // .data.rel.ro
        if (have_arm_attributes) shnum += 1; // .ARM.attributes
        if (have_dynamic) {
            shnum += 1; // .dynamic
            shnum += 1; // .dynstr
            shnum += 1; // .dynsym
            shnum += 1; // .hash
            shnum += 1; // .gnu.version
            shnum += 1; // .gnu.version_d
            shnum += 1; // .gnu.version_r
            shnum += 1; // .rela.dyn
            shnum += 1; // .rela.plt
        }
        if (have_eh_frame) {
            shnum += @intFromBool(@"type" != .REL); // .eh_frame_hdr
            shnum += 1; // .eh_frame
        }
        if (have_self_hosted_debug_info) {
            shnum += 1; // .debug_abbrev
            shnum += 1; // .debug_addr
            shnum += @intFromBool(have_debug_frame); // .debug_frame
            shnum += 1; // .debug_info
            shnum += 1; // .debug_line
            shnum += 1; // .debug_line_str
            shnum += 1; // .debug_rnglists
            shnum += 1; // .debug_str
            shnum += 1; // .debug_str_offsets
        }
        // sBPF emits no GOT/PLT sections (emit_got_plt == false); the scaffold
        // creation below is gated on emit_got_plt, so its section count must be
        // too (otherwise shnum over-counts and the node-count assert in
        // initHeaders fails). Non-BPF dynamic/exec outputs keep the GOT/PLT
        // sections exactly as before.
        if (emit_got_plt) {
            shnum += 1; // .got
            shnum += @intFromBool(plt.got_plt != null); // .got.plt
            shnum += 1; // .plt
            shnum += @intFromBool(plt.plt_sec != null); // .plt_sec
        }
        break :shnum shnum;
    };

    const is_netbsd = comp.getTarget().os.tag == .netbsd;
    if (is_netbsd or elf.options.nmagic) elf.options.z_relro = false;
    const extra_phnum: u32 = if (!emit_got_plt) 0 else note_phnum +
        @as(u32, if (comp.getTarget().os.tag == .openbsd) openbsd_phdrs.len + 1 else 0);
    const phndx: struct {
        phdr: u32,
        interp: u32,
        rodata: u32,
        text: u32,
        /// On most targets this is `undefined`, but on machines where JUMP_SLOT relocations write
        /// directly to the PLT, we place the PLT in its own segment in order to avoid making the
        /// general data segment RWX.
        plt: u32,
        data: u32,
        tls: u32,
        dynamic: u32,
        relro: u32,
        gnu_eh_frame: u32,
        gnu_stack: u32,
        /// `extra_phnum` headers for `finishPhdrs`.
        extra: u32,
        arm_exidx: u32,
    }, const phnum: u32 = ph: {
        switch (@"type") {
            .REL => break :ph .{ undefined, 0 },
            .EXEC, .DYN => {},
        }
        var phnum: u32 = 0;
        break :ph .{
            .{
                .phdr = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                .interp = if (maybe_interp) |_| phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
                .rodata = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                // `ld.elf_so` only takes libraries with exactly two loadable segments: constants and
                // code are together in the first one.
                .text = if (is_netbsd) phnum - 1 else phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                .plt = if (emit_got_plt and plt.got_plt == null) phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
                // `data` must be assigned after all other loadable segments so that it has the last
                // phndx of the loadable segments. This causes `updateSegmentLoadAddresses` to put
                // that segment's virtual address after the others, which is a de-facto requirement
                // on SPARC. More details are in a comment in `updateSegmentLoadAddresses`.
                .data = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                .tls = if (comp.config.any_non_single_threaded) phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
                .dynamic = if (have_dynamic) phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
                .relro = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                .gnu_eh_frame = if (have_eh_frame) phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
                .gnu_stack = phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                },
                .extra = phndx: {
                    defer phnum += extra_phnum;
                    break :phndx phnum;
                },
                .arm_exidx = if (elf.arm_unwinds) phndx: {
                    defer phnum += 1;
                    break :phndx phnum;
                } else undefined,
            },
            // (I don't actually want the trailing comma below, but a `zig fmt` bug forces it.)
            phnum,
        };
    };

    // NOBITS sections don't contribute nodes.
    const nobits_shnum: u32 =
        @as(u32, 1) + @intFromBool(comp.config.any_non_single_threaded);

    const expected_merge_sections_len = @as(usize, 2) + // .shstrtab, .strtab
        @intFromBool(have_dynamic) + // .dynstr
        @as(usize, if (have_self_hosted_debug_info) 2 else 0); // .debug_line_str, .debug_str
    const expected_nodes_len =
        @as(usize, if (is_archive) 3 else 0) + // .archive, .archive_header, .archive_elf_member_header
        3 + // `.elf`, `.ehdr`, and `.shdr` nodes
        (shnum - 1 - nobits_shnum) + // -1 because the SHN_UNDEF shdr does not have a `.section` node
        (phnum -| 1 -| extra_phnum -| @intFromBool(elf.arm_unwinds)) + // the phdrs GNU_STACK, ARM_EXIDX and those of `finishPhdrs` do not have a `.segment` node
        expected_merge_sections_len +
        @intFromBool(have_eh_frame and @"type" != .REL); // eh_frame_footer

    try elf.nodes.ensureTotalCapacity(gpa, expected_nodes_len);
    try elf.shdrs.ensureTotalCapacity(gpa, shnum - 1); // -1 to exclude SHN_UNDEF
    elf.phdrs = try gpa.alloc(MappedFile.Node.Index.Optional, phnum);
    try elf.symtab.ensureTotalCapacity(gpa, 1);
    try elf.section_first_target_reloc.ensureUnusedCapacity(gpa, 3); // .got_plt, .eh_frame, .got
    try elf.merge_sections.ensureUnusedCapacity(gpa, expected_merge_sections_len);
    try elf.section_by_name.ensureUnusedCapacity(gpa, shnum - 1); // -1 to exclude SHN_UNDEF

    if (is_archive) {
        const archive_ni = elf.addNodeAssumeCapacity(.root, .archive);

        const archive_header_ni = elf.addNodeAssumeCapacity(
            try archive_ni.addOnlyHeaderChild(gpa, &elf.mf, .{
                // We intentionally do not set `.alignment = .@"2"` here, because the string table data
                // in this node does not need to have an aligned length. (This node's offset is aligned
                // regardless by virtue of it being a header.)
                .size = std.elf.ARMAG.len + @sizeOf(std.elf.ar_hdr),
                // The archive header uses 'next_moved' events to resize the "//" member, so that it
                // absorbs all padding between `archive_header_ni` and the actual object file members.
                .enable_next_moved = true,
                .next_moved = true,
            }),
            .archive_header,
        );
        const archive_header_slice = archive_header_ni.slice(&elf.mf);
        @memcpy(archive_header_slice[0..std.elf.ARMAG.len], std.elf.ARMAG);
        const strtab_ar_hdr: *std.elf.ar_hdr = @ptrCast(archive_header_slice[std.elf.ARMAG.len..]);
        strtab_ar_hdr.* = .{
            .ar_name = std.elf.STRNAME.*,
            .ar_date = @splat(' '),
            .ar_uid = @splat(' '),
            .ar_gid = @splat(' '),
            .ar_mode = @splat(' '),
            .ar_size = undefined, // populated by `flushNextMoved` for `archive_header_ni`
            .ar_fmag = std.elf.ARFMAG.*,
        };

        elf.ni.elf = elf.addNodeAssumeCapacity(try archive_ni.addOnlyFooterChild(gpa, &elf.mf, .{
            .alignment = node_block_align.max(.@"2"),
            .bubbles_moved = false,
            .resized = true, // ensure that this node's `ar_hdr.ar_size` is updated at least once
        }), .elf);

        const elf_ar_hdr_ni = elf.addNodeAssumeCapacity(
            try archive_ni.addFooterChildBefore(gpa, &elf.mf, .wrap(elf.ni.elf), .{
                .alignment = .@"2",
                .size = @sizeOf(std.elf.ar_hdr),
            }),
            .archive_elf_member_header,
        );

        // Must be populated before we call `populateArchiveMemberName` below.
        elf.archive = .{
            .ni = archive_ni,
            .header_ni = archive_header_ni,
            .elf_member_header_ni = elf_ar_hdr_ni,

            .elf_member_too_big = false,
            .strtab_member_too_big = false,
        };

        const elf_ar_hdr: *std.elf.ar_hdr = @ptrCast(elf_ar_hdr_ni.slice(&elf.mf));
        elf_ar_hdr.* = .{
            .ar_name = undefined, // populated below
            .ar_date = "0           ".*,
            .ar_uid = "0     ".*,
            .ar_gid = "0     ".*,
            .ar_mode = "644     ".*,
            .ar_size = undefined, // populated by `flushResized` for the `.elf` node
            .ar_fmag = std.elf.ARFMAG.*,
        };
        // After this call returns, `elf_ar_hdr` is invalidated.
        try elf.populateArchiveMemberName(elf_ar_hdr, try arena.print("{s}_zcu.o", .{comp.root_name}));
    } else elf.ni.elf = elf.addNodeAssumeCapacity(.root, .elf);

    const entsize: struct { ph: u32, sh: u32 } = switch (class) {
        .NONE, _ => unreachable,
        inline else => |ct_class| .{
            .ph = @sizeOf(ct_class.ElfN().Phdr),
            .sh = @sizeOf(ct_class.ElfN().Shdr),
        },
    };

    // We want to create the segment nodes *before* the ehdr, because the ehdr should go inside of
    // the rodata segment. Although to my knowledge neither ELF nor any ELF-based OS strictly
    // requires this, it is highly conventional and therefore sometimes relied upon.
    if (@"type" != .REL) {
        // This node will contain the ehdr, which must be at the start of the ELF file, so this
        // node must itself be a header of the `.elf` node.
        elf.ni.rodata = elf.addNodeAssumeCapacity(try elf.ni.elf.addOnlyHeaderChild(gpa, &elf.mf, .{
            // Must be at least `addr_align` for `elf.ni.phdr` to be placed inside this node
            .alignment = node_block_align.max(addr_align),
            .moved = true,
            .bubbles_moved = false, // see loadable segment handling in `flushMoved`
        }), .{ .segment = phndx.rodata });
        elf.phdrs[phndx.rodata] = .wrap(elf.ni.rodata);

        elf.ni.phdr = elf.addNodeAssumeCapacity(try elf.ni.rodata.addFloatingChild(gpa, &elf.mf, .{
            .size = @as(u64, phnum) * entsize.ph,
            .alignment = addr_align, // keep in sync with `elf.ni.rodata` alignment above
            .moved = true,
            .resized = true,
        }), .{ .segment = phndx.phdr });
        elf.phdrs[phndx.phdr] = .wrap(elf.ni.phdr);

        elf.ni.text = if (is_netbsd) elf.ni.rodata else elf.addNodeAssumeCapacity(try elf.ni.elf.addFloatingChild(gpa, &elf.mf, .{
            .alignment = node_block_align,
            .moved = true,
            .bubbles_moved = false, // see loadable segment handling in `flushMoved`
        }), .{ .segment = phndx.text });
        elf.phdrs[phndx.text] = .wrap(elf.ni.text);

        elf.ni.data = elf.addNodeAssumeCapacity(try elf.ni.elf.addFloatingChild(gpa, &elf.mf, .{
            // Must be at least `addr_align` for `elf.ni.data_rel_ro` to be placed inside this node
            .alignment = node_block_align.max(addr_align),
            .moved = true,
            .bubbles_moved = false, // see loadable segment handling in `flushMoved`
        }), .{ .segment = phndx.data });
        elf.phdrs[phndx.data] = .wrap(elf.ni.data);

        if (emit_got_plt and plt.got_plt == null) elf.phdrs[phndx.plt] = .wrap(elf.addNodeAssumeCapacity(
            try elf.ni.elf.addFloatingChild(gpa, &elf.mf, .{
                .alignment = node_block_align,
                .moved = true,
                .bubbles_moved = false, // see loadable segment handling in `flushMoved`
            }),
            .{ .segment = phndx.plt },
        ));

        elf.ni.data_rel_ro = elf.addNodeAssumeCapacity(try elf.ni.data.addFloatingChild(gpa, &elf.mf, .{
            // Must be at least `addr_align` for the `PT_DYNAMIC` node to be placed inside this one
            // later (if `have_dynamic_section`). Keep in sync with `elf.ni.data` alignment above.
            .alignment = node_block_align.max(addr_align),
            .moved = true,
        }), .{ .segment = phndx.relro });
        elf.phdrs[phndx.relro] = .wrap(elf.ni.data_rel_ro);

        if (comp.config.any_non_single_threaded) {
            elf.ni.tls = .wrap(elf.addNodeAssumeCapacity(
                // The first values of variables can have relocations.
                try elf.ni.data_rel_ro.addFloatingChild(gpa, &elf.mf, .{
                    .alignment = node_block_align,
                    .moved = true,
                    .bubbles_moved = false, // see TLS segment handling in `flushMoved`
                }),
                .{ .segment = phndx.tls },
            ));
            elf.phdrs[phndx.tls] = elf.ni.tls;
        }

        elf.phdrs[phndx.gnu_stack] = .none;
        @memset(elf.phdrs[phndx.extra..][0..extra_phnum], .none);
        elf.extra_phdrs = .{ .start = phndx.extra, .len = extra_phnum };
        if (elf.arm_unwinds) {
            elf.phdrs[phndx.arm_exidx] = .none;
            elf.arm_exidx_phndx = phndx.arm_exidx;
        }
    } else {
        elf.ni.rodata = elf.ni.elf;
        elf.ni.text = elf.ni.elf;
        elf.ni.data = elf.ni.elf;
        elf.ni.data_rel_ro = elf.ni.elf;
        if (comp.config.any_non_single_threaded) {
            elf.ni.tls = .wrap(elf.ni.elf);
        }
    }

    switch (class) {
        .NONE, _ => unreachable,
        inline else => |ct_class| {
            const ElfN = ct_class.ElfN();
            // In loadable modules, the ehdr goes in the rodata segment, as described above.
            const parent_ni = switch (@"type") {
                .REL => elf.ni.elf,
                .DYN, .EXEC => elf.ni.rodata,
            };
            elf.ni.ehdr = elf.addNodeAssumeCapacity(try parent_ni.addOnlyHeaderChild(gpa, &elf.mf, .{
                .size = @sizeOf(ElfN.Ehdr),
                .alignment = addr_align,
            }), .ehdr);

            const ehdr: *ElfN.Ehdr = @ptrCast(@alignCast(elf.ni.ehdr.slice(&elf.mf)));
            ehdr.ident = .{
                .class = class,
                .data = data,
                .version = 1,
                .osabi = osabi,
                .abiversion = 0,
            };
            ehdr.type = @"type".toElf();
            ehdr.machine = if (machine == .SPARC and sparcPlus(comp)) .SPARC32PLUS else machine.toElf();
            ehdr.version = 1;
            ehdr.entry = 0;
            ehdr.phoff = 0;
            ehdr.shoff = 0;
            ehdr.flags = switch (machine) {
                .AARCH64 => .{ .int = 0 },
                .LOONGARCH => .{ .loongarch = .{
                    .base_abi_modifier = switch (comp.getTarget().abi.float()) {
                        .soft => .s,
                        .hard32 => .f,
                        .hard64 => .d,
                    },
                    .abi_extension = .base,
                    .abi_version = 1,
                } },
                .SPARCV9 => .{ .sparc = .{
                    .mm = .rmo,
                    .ext = .{
                        .@"32plus" = false,
                        .sun_us1 = false,
                        .hal_r1 = false,
                        .sun_us3 = false,
                        .le_data = false,
                    },
                } },
                // The registers have 64 bits, but for those that a window keeps.
                .SPARC => .{ .int = if (sparcPlus(comp)) 0x100 else 0 },
                .X86_64, .@"386", .S390 => .{ .int = 0 },
                // Version 5 of the EABI, and how floats are passed.
                .ARM => .{ .int = @as(u32, 0x0500_0000) | @as(u32, if (comp.getTarget().abi.float() == .soft) 0x200 else 0x400) },
                .MIPS => .{ .int = link.mips.flags(comp.getTarget(), comp.config.pic or @"type" == .DYN) },
                // sBPFv3 reference objects carry e_flags == 0x3 (FEAT-001 PC3).
                .BPF => .{ .int = 0x3 },
                .AVR => .{ .int = link.avr.flags(&comp.getTarget().cpu) },
                // The ABI with local entries (ELFv2).
                .PPC64 => .{ .int = 2 },
                // None of the flags is for a 68020 or later.
                .PPC, .@"68K" => .{ .int = 0 },
                .RISCV => @panic(@tagName(machine)),
            };
            ehdr.ehsize = @sizeOf(ElfN.Ehdr);
            ehdr.phentsize = @sizeOf(ElfN.Phdr);
            ehdr.phnum = @min(phnum, std.elf.PN_XNUM);
            ehdr.shentsize = @sizeOf(ElfN.Shdr);
            ehdr.shnum = 1; // Only the SHN_UNDEF shdr initially---will be incremented by `addSection`
            ehdr.shstrndx = std.elf.SHN_UNDEF;
            if (elf.targetEndian() != std.lang.Endian.native) std.mem.byteSwap(ElfN.Ehdr, ehdr);
        },
    }

    elf.ni.shdr = elf.addNodeAssumeCapacity(try elf.ni.elf.addFloatingChild(gpa, &elf.mf, .{
        .size = 1 * entsize.sh, // as above, only the null shdr initially
        .alignment = addr_align,
        .moved = true,
        .resized = true,
    }), .shdr);

    switch (class) {
        .NONE, _ => unreachable,
        inline else => |ct_class| {
            const ElfN = ct_class.ElfN();
            const target_endian = elf.targetEndian();

            if (@"type" != .REL) {
                // Initially we will give every `PT_LOAD` segment the base address. They will be
                // moved to non-overlapping addresses by `updateSegmentLoadAddresses`.
                const base_vaddr: u64 = elf.baseLoadableSegmentVAddr();

                // All `PT_LOAD` segments are given this `.@"align"`. However, to avoid bloating the
                // binary, their *nodes* are not aligned to this boundary---ELF only requires that
                // ecah segment's address equals its file offset modulo this alignment, not that its
                // file offset is actually aligned to this boundary. This property is maintained by
                // the segment virtual address space allocation logic.
                const page_align = elf.targetPageAlign();

                // We will populate elements in this slice (by index). The `PT_LOAD` segments are
                // actually `PT_NULL` for now, because we initialize `filesz` and `memsz` to zero.
                // Any which end up non-empty will have their size populated (and their type set to
                // `PT_LOAD`) by the segment virtual address space allocation logic.
                const phdr: []ElfN.Phdr = @ptrCast(@alignCast(
                    elf.ni.phdr.slice(&elf.mf)[0 .. @as(usize, @sizeOf(ElfN.Phdr)) * phnum],
                ));

                phdr[phndx.phdr] = .{
                    .type = .PHDR,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = @intCast(elf.ni.phdr.alignment(&elf.mf).toByteUnits()),
                };

                if (maybe_interp) |_| phdr[phndx.interp] = .{
                    .type = .INTERP,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = 1,
                };

                phdr[phndx.rodata] = .{
                    .type = .NULL,
                    .offset = 0,
                    .vaddr = @intCast(base_vaddr),
                    .paddr = @intCast(base_vaddr),
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = @intCast(page_align.toByteUnits()),
                };

                // On NetBSD the same header as that of the constants.
                phdr[phndx.text] = .{
                    .type = .NULL,
                    .offset = 0,
                    .vaddr = @intCast(base_vaddr),
                    .paddr = @intCast(base_vaddr),
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true, .X = true },
                    .@"align" = @intCast(page_align.toByteUnits()),
                };

                phdr[phndx.data] = .{
                    .type = .NULL,
                    .offset = 0,
                    .vaddr = @intCast(base_vaddr),
                    .paddr = @intCast(base_vaddr),
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true, .W = true },
                    .@"align" = @intCast(page_align.toByteUnits()),
                };

                if (emit_got_plt and plt.got_plt == null) phdr[phndx.plt] = .{
                    .type = .NULL,
                    .offset = 0,
                    .vaddr = @intCast(base_vaddr),
                    .paddr = @intCast(base_vaddr),
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true, .W = true, .X = true },
                    .@"align" = @intCast(page_align.toByteUnits()),
                };

                if (elf.ni.tls.unwrap()) |tls_segment_ni| phdr[phndx.tls] = .{
                    .type = .TLS,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = @intCast(tls_segment_ni.alignment(&elf.mf).toByteUnits()),
                };

                if (have_dynamic) phdr[phndx.dynamic] = .{
                    .type = .DYNAMIC,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true, .W = true },
                    .@"align" = @intCast(addr_align.toByteUnits()),
                };

                phdr[phndx.relro] = .{
                    .type = .GNU_RELRO,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = @intCast(elf.ni.data_rel_ro.alignment(&elf.mf).toByteUnits()),
                };

                if (have_eh_frame) phdr[phndx.gnu_eh_frame] = .{
                    .type = .GNU_EH_FRAME,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = @sizeOf(Dwarf.EhFrameHdr),
                    .memsz = @sizeOf(Dwarf.EhFrameHdr),
                    .flags = .{ .R = true },
                    .@"align" = 4,
                };

                phdr[phndx.gnu_stack] = .{
                    .type = .GNU_STACK,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = @intCast(elf.options.stack_size orelse 0),
                    .flags = .{ .R = true, .W = true },
                    .@"align" = 1,
                };

                // `finishPhdrs` fills them in.
                for (phdr[phndx.extra..][0..extra_phnum]) |*extra| extra.* = .{
                    .type = .NULL,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = 4,
                };

                // `finishArmUnwind` fills it in.
                if (elf.arm_unwinds) phdr[phndx.arm_exidx] = .{
                    .type = .NULL,
                    .offset = 0,
                    .vaddr = 0,
                    .paddr = 0,
                    .filesz = 0,
                    .memsz = 0,
                    .flags = .{ .R = true },
                    .@"align" = 4,
                };

                if (target_endian != std.lang.Endian.native) {
                    std.mem.byteSwapAllElements(ElfN.Phdr, phdr);
                }
            }

            const sh_undef: *ElfN.Shdr = @ptrCast(@alignCast(elf.ni.shdr.slice(&elf.mf)));
            sh_undef.* = .{
                .name = @backingInt(Section.Merge.Entry.Ref(.shstrtab).empty),
                .type = .NULL,
                .flags = .{ .shf = .{} },
                .addr = 0,
                .offset = 0,
                .size = if (shnum < std.elf.SHN_LORESERVE) 0 else shnum,
                .link = 0,
                .info = if (phnum < std.elf.PN_XNUM) 0 else phnum,
                .addralign = 0,
                .entsize = 0,
            };
            if (target_endian != std.lang.Endian.native) std.mem.byteSwap(ElfN.Shdr, sh_undef);

            elf.symtab.addOneAssumeCapacity().* = .{
                .node = .none,
                .first_target_reloc = .none,
                .next_sibling = .null,
            };
            assert(.symtab == try elf.addSection(elf.ni.elf, .{
                .name = "", // can't be set until shstrtab merge section exists
                .type = .SYMTAB,
                .size = @sizeOf(ElfN.Sym) * 1,
                .addralign = addr_align,
                .entsize = @sizeOf(ElfN.Sym),
                .node_align = node_block_align,
                .link = @backingInt(Section.Index.strtab),
                .info = 1, // index of first non-local symbol
                .node_tag = .custom,
            }));
            const symtab_null = @field(elf.symPtr(.null), @tagName(ct_class));
            symtab_null.* = .{
                .name = @backingInt(Section.Merge.Entry.Ref(.strtab).empty),
                .value = 0,
                .size = 0,
                .info = .{ .type = .NOTYPE, .bind = .LOCAL },
                .other = .{ .visibility = .DEFAULT },
                .shndx = std.elf.SHN_UNDEF,
            };
            if (target_endian != std.lang.Endian.native) std.mem.byteSwap(ElfN.Sym, symtab_null);

            const ehdr = @field(elf.ehdrPtr(), @tagName(ct_class));
            ehdr.shstrndx = ehdr.shnum;
        },
    }
    assert(.shstrtab == try elf.addSection(elf.ni.elf, .{
        .name = "", // can't be set until shstrtab merge section exists
        .type = .STRTAB,
        .size = 1,
        .entsize = 1,
        .node_align = node_block_align,
        .node_tag = .custom,
    }));
    assert(.shstrtab == try Section.Merge.getOrCreateAssumeCapacity(.shstrtab, .strtab, .@"1", elf));
    try Section.Index.symtab.rename(elf, ".symtab");
    try Section.Index.shstrtab.rename(elf, ".shstrtab");

    assert(.strtab == try elf.addSection(elf.ni.elf, .{
        .name = ".strtab",
        .type = .STRTAB,
        .size = 1,
        .entsize = 1,
        .node_align = node_block_align,
        .node_tag = .custom,
    }));
    assert(.strtab == try Section.Merge.getOrCreateAssumeCapacity(.strtab, .strtab, .@"1", elf));

    assert(.rodata == try elf.addSection(elf.ni.rodata, .{
        .name = ".rodata",
        .flags = .{ .ALLOC = true },
        .node_align = node_block_align,
        .node_tag = .well_known,
    }));
    assert(.text == try elf.addSection(elf.ni.text, .{
        .name = ".text",
        .flags = .{ .ALLOC = true, .EXECINSTR = true },
        .node_align = node_block_align,
        .node_tag = .well_known,
    }));
    assert(.data == try elf.addSection(elf.ni.data, .{
        .name = ".data",
        .flags = .{ .WRITE = true, .ALLOC = true },
        .node_align = node_block_align,
        .node_tag = .well_known,
    }));
    assert(.data_rel_ro == try elf.addSection(elf.ni.data_rel_ro, .{
        .name = ".data.rel.ro",
        .flags = .{ .WRITE = true, .ALLOC = true },
        .node_align = node_block_align,
        .node_tag = .well_known,
    }));

    elf.shndx.bss = try elf.addSection(elf.ni.data, .{
        .name = ".bss",
        .type = .NOBITS,
        .flags = .{ .WRITE = true, .ALLOC = true },
        .node_tag = null,
    });

    if (have_arm_attributes) {
        var buf: arm_attributes.Buffer = undefined;
        const contents = arm_attributes.contents(&comp.root_mod.resolved_target.result, &buf);
        const attributes_shndx = try elf.addSection(elf.ni.elf, .{
            .name = ".ARM.attributes",
            .type = std.elf.SHT.ARM_ATTRIBUTES,
            .size = contents.len,
            .node_tag = .custom,
        });
        @memcpy(attributes_shndx.node(elf).slice(&elf.mf)[0..contents.len], contents);
    }
    if (elf.ni.tls.unwrap()) |tls_segment_ni| {
        elf.shndx.tdata = try elf.addSection(tls_segment_ni, .{
            .name = ".tdata",
            .flags = .{ .WRITE = true, .ALLOC = true, .TLS = true },
            .node_align = node_block_align,
            .node_tag = .well_known,
        });
        elf.shndx.tbss = try elf.addSection(tls_segment_ni, .{
            .name = ".tbss",
            .type = .NOBITS,
            .flags = .{ .WRITE = true, .ALLOC = true, .TLS = true },
            .node_tag = null,
        });
    }
    if (@"type" != .REL) {
        // sBPF (Solana) emits a static, relocation-free ET_DYN with no GOT/PLT
        // and no dynamic sections (design §4.4 / FEAT-001 PC3: the artifact has
        // only .rodata + .text + the ELF/program headers). The whole GOT/PLT
        // scaffold below is therefore skipped for the BPF machine — gated on
        // emit_got_plt, which is false only for BPF — so addSection is never
        // asked to build a zero-size .got PROGBITS (which asserts size > 0) and
        // the no-PLT panics are never reached. Non-BPF static executables keep
        // the scaffold (emit_got_plt stays true for them).
        if (emit_got_plt) {
        elf.shndx.got = try elf.addSection(elf.ni.data_rel_ro, .{
            .name = ".got",
            .type = .PROGBITS,
            // Reserve space for the reserved words, populated later.
            .size = switch (machine) {
                .AARCH64, .RISCV => @panic(@tagName(machine)),
                .X86_64, .@"386", .PPC, .@"68K" => 3 * elf.targetPtrSize(),
                .LOONGARCH, .SPARCV9, .SPARC, .ARM, .S390, .PPC64 => elf.targetPtrSize(),
                .MIPS => 2 * elf.targetPtrSize(),
                // sBPF has no GOT (unreachable: BPF never enters this block).
                .BPF, .AVR => unreachable,
            },
            .flags = .{ .WRITE = true, .ALLOC = true },
            .addralign = addr_align,
            .entsize = @intCast(addr_align.toByteUnits()),
            .node_tag = .custom,
        });
        {
            const init_plt_size = plt.entry_size * plt.header_entries;
            if (plt.got_plt) |got_plt| {
                const got_plt_segment_ni = if (elf.options.z_now) elf.ni.data_rel_ro else elf.ni.data;
                elf.shndx.got_plt = try elf.addSection(got_plt_segment_ni, .{
                    .name = ".got.plt",
                    .type = .PROGBITS,
                    .flags = .{ .WRITE = true, .ALLOC = true },
                    .size = got_plt.header_entries * elf.targetPtrSize(),
                    .addralign = addr_align,
                    .entsize = @intCast(addr_align.toByteUnits()),
                    .node_tag = .custom,
                });
                elf.shndx.plt = try elf.addSection(elf.ni.text, .{
                    .name = ".plt",
                    .type = .PROGBITS,
                    .flags = .{ .ALLOC = true, .EXECINSTR = true },
                    .size = plt.@"align".forward(init_plt_size),
                    .addralign = plt.@"align",
                    .node_align = node_block_align,
                    .node_tag = .custom,
                });
            } else {
                elf.shndx.plt = try elf.addSection(elf.phdrs[phndx.plt].unwrap().?, .{
                    .name = ".plt",
                    .type = .PROGBITS,
                    .flags = .{ .ALLOC = true, .WRITE = true, .EXECINSTR = true },
                    .size = plt.@"align".forward(init_plt_size),
                    .addralign = plt.@"align",
                    .node_align = node_block_align,
                    .node_tag = .custom,
                });
            }
            // And the award for most annoying PLT requirement goes to SPARC, which decided that the
            // whole table should have a greater alignment than the size of the individual entries,
            // hence this bullshit:
            if (plt.@"align".forward(init_plt_size) != init_plt_size) {
                switch (elf.shdrPtr(elf.shndx.plt)) {
                    inline else => |shdr| elf.targetStore(&shdr.size, init_plt_size),
                }
            }
        }
        if (plt.plt_sec != null) elf.shndx.plt_sec = try elf.addSection(elf.ni.text, .{
            .name = ".plt.sec",
            .flags = .{ .ALLOC = true, .EXECINSTR = true },
            .addralign = plt.@"align",
            .node_align = node_block_align,
            .node_tag = .well_known,
        });
        } // end if (emit_got_plt): GOT/PLT scaffold (skipped for sBPF)
        if (maybe_interp) |interp| {
            const interp_ni = elf.addNodeAssumeCapacity(
                try elf.ni.rodata.addFloatingChild(gpa, &elf.mf, .{
                    .size = interp.len + 1,
                    .moved = true,
                    .resized = true,
                }),
                .{ .segment = phndx.interp },
            );
            elf.phdrs[phndx.interp] = .wrap(interp_ni);

            const sec_interp_shndx = try elf.addSection(interp_ni, .{
                .name = ".interp",
                .type = .PROGBITS,
                .flags = .{ .ALLOC = true },
                .size = @intCast(interp.len + 1),
                .node_tag = .custom,
            });
            const sec_interp = sec_interp_shndx.node(elf).slice(&elf.mf);
            @memcpy(sec_interp[0..interp.len], interp);
            sec_interp[interp.len] = 0;
        }
        if (have_dynamic) {
            assert(elf.ni.data_rel_ro.alignment(&elf.mf).compare(.gte, addr_align));
            const dynamic_ni = elf.addNodeAssumeCapacity(
                try elf.ni.data_rel_ro.addFloatingChild(gpa, &elf.mf, .{
                    .alignment = addr_align,
                    .moved = true,
                }),
                .{ .segment = phndx.dynamic },
            );
            elf.phdrs[phndx.dynamic] = .wrap(dynamic_ni);

            const dynstr_shndx = try elf.addSection(elf.ni.rodata, .{
                .name = ".dynstr",
                .type = .STRTAB,
                .flags = .{ .ALLOC = true },
                .size = 1,
                .entsize = 1,
                .node_align = node_block_align,
                .node_tag = .custom,
            });
            assert(.dynstr ==
                try Section.Merge.getOrCreateAssumeCapacity(dynstr_shndx, .strtab, .@"1", elf));
            elf.shndx.dynstr = dynstr_shndx;

            switch (class) {
                .NONE, _ => unreachable,
                inline else => |ct_class| {
                    const Sym = ct_class.ElfN().Sym;
                    elf.shndx.dynsym = try elf.addSection(elf.ni.rodata, .{
                        .name = ".dynsym",
                        .type = .DYNSYM,
                        .flags = .{ .ALLOC = true },
                        .size = @sizeOf(Sym) * 1,
                        .link = dynstr_shndx.toSectionIndex().?,
                        .info = 1,
                        .addralign = addr_align,
                        .entsize = @sizeOf(Sym),
                        .node_align = node_block_align,
                        .node_tag = .custom,
                    });
                    const dynsym_null = @field(elf.dynsymPtr(0), @tagName(ct_class));
                    dynsym_null.* = .{
                        .name = @backingInt(Section.Merge.Entry.Ref(.dynstr).empty),
                        .value = 0,
                        .size = 0,
                        .info = .{ .type = .NOTYPE, .bind = .LOCAL },
                        .other = .{ .visibility = .DEFAULT },
                        .shndx = std.elf.SHN_UNDEF,
                    };
                    if (elf.targetEndian() != std.lang.Endian.native) std.mem.byteSwap(
                        Sym,
                        dynsym_null,
                    );
                },
            }
            const rela_size: std.elf.Word = switch (class) {
                .NONE, _ => unreachable,
                inline else => |ct_class| @sizeOf(ct_class.ElfN().Rela),
            };
            elf.shndx.rela_dyn = try elf.addSection(elf.ni.rodata, .{
                .name = if (elf.outputsRel()) ".rel.dyn" else ".rela.dyn", // see `finishRel`
                .type = .RELA,
                .flags = .{ .ALLOC = true },
                .link = elf.shndx.dynsym.toSectionIndex().?,
                .addralign = addr_align,
                .entsize = rela_size,
                .node_align = node_block_align,
                .node_tag = .custom,
            });
            elf.shndx.rela_plt = try elf.addSection(elf.ni.rodata, .{
                .name = if (elf.outputsRel()) ".rel.plt" else ".rela.plt",
                .type = .RELA,
                .flags = .{ .ALLOC = true, .INFO_LINK = true },
                .link = elf.shndx.dynsym.toSectionIndex().?,
                .info = (if (plt.got_plt != null) elf.shndx.got_plt else elf.shndx.plt)
                    .toSectionIndex().?,
                .addralign = addr_align,
                .entsize = rela_size,
                .node_align = node_block_align,
                .node_tag = .custom,
            });
            elf.shndx.dynamic = try elf.addSection(dynamic_ni, .{
                .name = ".dynamic",
                .type = .DYNAMIC,
                .flags = .{ .ALLOC = true, .WRITE = true },
                .link = dynstr_shndx.toSectionIndex().?,
                .entsize = @intCast(addr_align.toByteUnits() * 2),
                .addralign = addr_align,
                .node_tag = .custom,
            });

            elf.shndx.gnu_version = try elf.addSection(elf.ni.rodata, .{
                .name = ".gnu.version",
                .type = .GNU_VERSYM,
                .flags = .{ .ALLOC = true },
                .size = @sizeOf(std.elf.Versym), // "null" dynsym entry
                .link = elf.shndx.dynsym.toSectionIndex().?,
                .addralign = .@"2",
                .entsize = @sizeOf(std.elf.Versym),
                .node_tag = .custom,
            });
            elf.targetStore(&elf.versymSlice()[0], .LOCAL); // "null" dynsym entry

            elf.shndx.gnu_version_d = try elf.addSection(elf.ni.rodata, .{
                .name = ".gnu.version_d",
                .type = .GNU_VERDEF,
                .flags = .{ .ALLOC = true },
                .link = elf.shndx.dynstr.toSectionIndex().?,
                // It's completely undocumented outside of source code, but `sh_info` for this
                // section must hold the number of `Verdef` entries.
                .info = 1,
                .addralign = .@"4",
                .size = @sizeOf(VerdefEntry), // "file" entry
                .node_tag = .custom,
            });
            {
                const base_version_name: []const u8 = elf.options.soname orelse comp.root_name;
                const base_version_name_ref: Section.Merge.Entry.Ref(.dynstr) =
                    try .fromString(base_version_name, elf);
                const entry_ptr = &elf.verdefSlice()[0];
                entry_ptr.* = .{
                    .def = .{
                        .version = 1,
                        .flags = std.elf.VER_FLG_BASE,
                        .ndx = .GLOBAL,
                        .cnt = 1,
                        .hash = std.elf.hash.calculate(base_version_name),
                        .aux = @offsetOf(VerdefEntry, "aux"),
                        .next = 0,
                    },
                    .aux = .{
                        .name = @backingInt(base_version_name_ref),
                        .next = 0,
                    },
                };
                if (elf.targetEndian() != std.lang.Endian.native) {
                    std.mem.byteSwap(VerdefEntry, entry_ptr);
                }
            }

            elf.shndx.gnu_version_r = try elf.addSection(elf.ni.rodata, .{
                .name = ".gnu.version_r",
                .type = .GNU_VERNEED,
                .flags = .{ .ALLOC = true },
                .link = elf.shndx.dynstr.toSectionIndex().?,
                // It's completely undocumented outside of source code, but `sh_info` for this
                // section must hold the number of `Verneed` entries.
                .info = 0,
                .addralign = .@"4",
                .size = 0,
                .node_tag = .custom,
            });

            switch (elf.targetDynsymHashInfo()) {
                inline else => |info| {
                    elf.shndx.hash = try elf.addSection(elf.ni.rodata, .{
                        // `finishGnuHash` replaces what is in it.
                        .name = if (elf.options.hash_style == .gnu) ".gnu.hash" else ".hash",
                        .type = if (elf.options.hash_style == .gnu) .GNU_HASH else .HASH,
                        .flags = .{ .ALLOC = true },
                        .link = elf.shndx.dynsym.toSectionIndex().?,
                        // It's unclear what value is correct for the alignment. binutils uses 8 everywhere,
                        // while lld uses 4 everywhere (but lld lacks support for the alpha/s390x special
                        // case). Matching the hash word (= entry) size seems like the actually sane choice,
                        // and is what mold does too.
                        .addralign = .fromByteUnits(if (elf.options.hash_style == .gnu) 8 else @sizeOf(info.Int())),
                        // initially: nbucket = 8 + nchain = 1
                        .size = @sizeOf(info.Header()) + @sizeOf(info.Int()) * (8 + 1),
                        .node_tag = .custom,
                    });
                    const hash_slice: []align(@sizeOf(info.Int())) u8 = @alignCast(elf.shndx.hash.node(elf).slice(&elf.mf));
                    const header: *info.Header() = @ptrCast(hash_slice[0..@sizeOf(info.Header())]);
                    header.* = .{ .nbucket = 8, .nchain = 1 };
                    if (elf.targetEndian() != std.lang.Endian.native) {
                        std.mem.byteSwap(info.Header(), header);
                    }
                    // The initial bucket and chain values are all 0.
                    @memset(hash_slice[@sizeOf(info.Header())..], 0);
                },
            }

            switch (machine) {
                // sBPF has no PLT (static, relocation-free artifact).
                .AARCH64, .RISCV, .BPF, .AVR => @panic(@tagName(machine)),
                // The first entry stays empty: `DF_BIND_NOW` leaves nothing to resolve later.
                .PPC64, .PPC, .@"68K" => {},
                .X86_64 => {
                    elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got_plt, .none);
                    const plt_ni = elf.shndx.plt.node(elf);
                    @memcpy(plt_ni.slice(&elf.mf)[0..16], &[16]u8{
                        0xff, 0x35, 0x00, 0x00, 0x00, 0x00, // push 0x0(%rip)
                        0xff, 0x25, 0x00, 0x00, 0x00, 0x00, // jmp *0x0(%rip)
                        0x0f, 0x1f, 0x40, 0x00, // nopl 0x0(%rax)
                    });
                    elf.plt_first_reloc = @fromBackingInt(@intCast(elf.relocs.items.len));
                    try elf.ensureUnusedRelocCapacity(plt_ni, 2);
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        2,
                        .{ .section = elf.shndx.got_plt },
                        8 * 1 - 4,
                        .{ .X86_64 = .PC32 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        8,
                        .{ .section = elf.shndx.got_plt },
                        8 * 2 - 4,
                        .{ .X86_64 = .PC32 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                },
                .LOONGARCH => {
                    elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got_plt, .none);
                    const plt_ni = elf.shndx.plt.node(elf);
                    @memcpy(plt_ni.slice(&elf.mf)[0..32], switch (class) {
                        .NONE, _ => unreachable,
                        .@"32" => &[32]u8{
                            0x1a, 0x00, 0x00, 0x0e, // pcalau12i $t2, %pc_hi20(.got.plt)
                            0x00, 0x11, 0x3d, 0xad, // sub.w     $t1, $t1, $t3
                            0x28, 0x80, 0x01, 0xcf, // ld.w      $t3, $t2, %lo12(.got.plt) # _dl_runtime_resolve
                            0x02, 0xbf, 0x51, 0xad, // addi.w    $t1, $t1, -44             # .plt entry
                            0x02, 0x80, 0x01, 0xcc, // addi.w    $t0, $t2, %lo12(.got.plt) # &.got.plt
                            0x00, 0x44, 0x89, 0xad, // srli.w    $t1, $t1, 2               # .plt entry offset
                            0x28, 0x80, 0x11, 0x8c, // ld.w      $t0, $t0, 4               # link map
                            0x4c, 0x00, 0x01, 0xe0, // jr        $t3
                        },
                        .@"64" => &[32]u8{
                            0x1a, 0x00, 0x00, 0x0e, // pcalau12i $t2, %pc_hi20(.got.plt)
                            0x00, 0x11, 0xbd, 0xad, // sub.d     $t1, $t1, $t3
                            0x28, 0xc0, 0x01, 0xcf, // ld.d      $t3, $t2, %lo12(.got.plt) # _dl_runtime_resolve
                            0x02, 0xff, 0x51, 0xad, // addi.d    $t1, $t1, -44             # .plt entry
                            0x02, 0xc0, 0x01, 0xcc, // addi.d    $t0, $t2, %lo12(.got.plt) # &.got.plt
                            0x00, 0x45, 0x05, 0xad, // srli.d    $t1, $t1, 1               # .plt entry offset
                            0x28, 0xc0, 0x21, 0x8c, // ld.d      $t0, $t0, 8               # link map
                            0x4c, 0x00, 0x01, 0xe0, // jr        $t3
                        },
                    });
                    elf.plt_first_reloc = @fromBackingInt(@intCast(elf.relocs.items.len));
                    try elf.ensureUnusedRelocCapacity(plt_ni, 3);
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        0,
                        .{ .section = elf.shndx.got_plt },
                        0,
                        .{ .LARCH = .PCALA_HI20 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        8,
                        .{ .section = elf.shndx.got_plt },
                        0,
                        .{ .LARCH = .PCALA_LO12 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        16,
                        .{ .section = elf.shndx.got_plt },
                        0,
                        .{ .LARCH = .PCALA_LO12 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                },
                .SPARCV9, .SPARC => {},
                // The dynamic loader binds all functions before anything runs. Nothing comes here.
                .MIPS => for (0..4) |i| {
                    const code = elf.shndx.plt.node(elf).slice(&elf.mf)[4 * i ..][0..4];
                    std.mem.writeInt(u32, code, 0x0000000d, elf.targetEndian()); // break
                },
                .S390 => {
                    elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got_plt, .none);
                    const plt_ni = elf.shndx.plt.node(elf);
                    // An entry comes here with the offset of its relocation in r1. The resolver takes
                    // the link map and that offset from the save area of the caller.
                    @memcpy(plt_ni.slice(&elf.mf)[0..32], &[32]u8{
                        0xe3, 0x10, 0xf0, 0x38, 0x00, 0x24, // stg  %r1,56(%r15)
                        0xc0, 0x10, 0x00, 0x00, 0x00, 0x00, // larl %r1,.got.plt
                        0xd2, 0x07, 0xf0, 0x30, 0x10, 0x08, // mvc  48(8,%r15),8(%r1)
                        0xe3, 0x10, 0x10, 0x10, 0x00, 0x04, // lg   %r1,16(%r1)
                        0x07, 0xf1, //                         br   %r1
                        0x07, 0x00, 0x07, 0x00, 0x07, 0x00, // nopr
                    });
                    elf.plt_first_reloc = @fromBackingInt(@intCast(elf.relocs.items.len));
                    try elf.ensureUnusedRelocCapacity(plt_ni, 1);
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        8,
                        .{ .section = elf.shndx.got_plt },
                        2,
                        .{ .S390 = .PC32DBL },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                },
                .ARM => {
                    elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got_plt, .none);
                    const plt_ni = elf.shndx.plt.node(elf);
                    // The entry that was called has the address of its slot in ip.
                    for ([5]u32{
                        0xe52d_e004, // str lr, [sp, #-4]!
                        0xe59f_e004, // ldr lr, [pc, #4]
                        0xe08f_e00e, // add lr, pc, lr
                        0xe5be_f008, // ldr pc, [lr, #8]!
                        0, // .word .got.plt - .
                    }, 0..) |word, k| {
                        std.mem.writeInt(u32, plt_ni.slice(&elf.mf)[4 * k ..][0..4], word, .little);
                    }
                    elf.plt_first_reloc = @fromBackingInt(@intCast(elf.relocs.items.len));
                    try elf.ensureUnusedRelocCapacity(plt_ni, 1);
                    elf.addRelocAssumeCapacity(
                        plt_ni,
                        16,
                        .{ .section = elf.shndx.got_plt },
                        0,
                        .{ .ARM = .REL32 },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                },
                .@"386" => {
                    elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got_plt, .none);
                    const plt_ni = elf.shndx.plt.node(elf);
                    // Position-independent code has the address of the GOT in ebx when it comes here.
                    @memcpy(plt_ni.slice(&elf.mf)[0..16], if (@"type" == .DYN) &[16]u8{
                        0xff, 0xb3, 0x00, 0x00, 0x00, 0x00, // push 0x0(%ebx)
                        0xff, 0xa3, 0x00, 0x00, 0x00, 0x00, // jmp *0x0(%ebx)
                        0x0f, 0x1f, 0x40, 0x00, // nopl 0x0(%eax)
                    } else &[16]u8{
                        0xff, 0x35, 0x00, 0x00, 0x00, 0x00, // push 0x0
                        0xff, 0x25, 0x00, 0x00, 0x00, 0x00, // jmp *0x0
                        0x0f, 0x1f, 0x40, 0x00, // nopl 0x0(%eax)
                    });
                    elf.plt_first_reloc = @fromBackingInt(@intCast(elf.relocs.items.len));
                    try elf.ensureUnusedRelocCapacity(plt_ni, 2);
                    for ([2]u8{ 2, 8 }, [2]i64{ 4, 8 }) |offset, addend| elf.addRelocAssumeCapacity(
                        plt_ni,
                        offset,
                        .{ .section = elf.shndx.got_plt },
                        addend,
                        .{ .@"386" = if (@"type" == .DYN) .GOTOFF else .@"32" },
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.UnknownRelocation => unreachable,
                        error.NonStaticRelocation => unreachable,
                        error.UnimplementedRelocation => unreachable,
                    };
                },
            }
        }
        if (have_eh_frame) {
            const gnu_eh_frame = elf.addNodeAssumeCapacity(
                try elf.ni.rodata.addFloatingChild(gpa, &elf.mf, .{
                    .size = @sizeOf(Dwarf.EhFrameHdr),
                    .alignment = .@"4",
                    .moved = true,
                }),
                .{ .segment = phndx.gnu_eh_frame },
            );
            elf.ni.gnu_eh_frame = .wrap(gnu_eh_frame);
            elf.phdrs[phndx.gnu_eh_frame] = elf.ni.gnu_eh_frame;

            elf.shndx.eh_frame_hdr = try elf.addSection(gnu_eh_frame, .{
                .name = ".eh_frame_hdr",
                .type = .PROGBITS,
                .flags = .{ .ALLOC = true },
                .size = @sizeOf(Dwarf.EhFrameHdr),
                .addralign = .@"4",
                .node_tag = .custom,
            });
            elf.shndx.eh_frame = try elf.addSection(elf.ni.rodata, .{
                .name = ".eh_frame",
                .flags = .{ .ALLOC = true },
                .addralign = addr_align,
                .node_align = elf.mf.flags.block_size,
                .node_tag = .custom,
            });

            elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.eh_frame, .none);
            const eh_frame_hdr_ni = elf.shndx.eh_frame_hdr.node(elf);
            elf.eh_frame_hdr_first_reloc = @fromBackingInt(@intCast(elf.relocs.items.len));
            const eh_frame_hdr: *Dwarf.EhFrameHdr =
                @ptrCast(@alignCast(eh_frame_hdr_ni.slice(&elf.mf)));
            eh_frame_hdr.* = .omit_table;
            try elf.addReloc(
                eh_frame_hdr_ni,
                @offsetOf(Dwarf.EhFrameHdr, "eh_frame_ptr"),
                .{ .section = elf.shndx.eh_frame },
                0,
                .rel32(elf),
            );
            _ = elf.addNodeAssumeCapacity(
                try elf.shndx.eh_frame.node(elf).addOnlyFooterChild(gpa, &elf.mf, .{
                    .size = addr_align.forward(4),
                    .alignment = addr_align,
                }),
                .eh_frame_footer,
            );
        }

        // Populate reserved GOT words.
        switch (machine) {
            .AARCH64, .RISCV => @panic(@tagName(machine)),
            .PPC64 => {
                // for `TOC`; the word is the address of the table of contents, see `updateGotEntry`
                elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got, .none);
                try elf.got.ensureUnusedCapacity(gpa, 1);
                elf.got.putAssumeCapacityNoClobber(.{ .reserved = 0 }, .none);
                elf.updateGotEntry(0);
            },
            // sBPF has no GOT, so there are no reserved words to populate (the .got
            // section was created with size 0 above).
            .BPF, .AVR => {},
            .X86_64, .@"386", .PPC, .@"68K" => {
                // used by `GOTPC64`/`GOTPC32`/`GOTPC` in `addRelocAssumeCapacity`
                elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got, .none);

                try elf.got.ensureUnusedCapacity(gpa, 3);
                elf.got.putAssumeCapacityNoClobber(switch (have_dynamic) {
                    true => .{ .section = elf.shndx.dynamic },
                    false => .{ .reserved = 0 },
                }, .none);
                elf.got.putAssumeCapacityNoClobber(.{ .reserved = 1 }, .none);
                elf.got.putAssumeCapacityNoClobber(.{ .reserved = 2 }, .none);
            },
            .MIPS => {
                // For the dynamic loader. The highest bit of the second says that it is one too.
                try elf.got.ensureUnusedCapacity(gpa, 2);
                elf.got.putAssumeCapacityNoClobber(.{ .reserved = 0 }, .none);
                elf.got.putAssumeCapacityNoClobber(.{ .reserved = 1 }, .none);
            },
            .LOONGARCH, .SPARCV9, .SPARC, .ARM, .S390 => {
                // for `BASE_PREL`, `GOTPC` and `GOTPCDBL` in `addRelocAssumeCapacity`
                if (machine == .ARM or machine == .S390) elf.section_first_target_reloc.putAssumeCapacityNoClobber(elf.shndx.got, .none);
                try elf.got.ensureUnusedCapacity(gpa, 1);
                elf.got.putAssumeCapacityNoClobber(switch (have_dynamic) {
                    true => .{ .section = elf.shndx.dynamic },
                    false => .{ .reserved = 0 },
                }, .none);
            },
        }
        // sBPF has no .got section (shndx.got == .UNDEF), so skip all GOT
        // sizing/updating. emit_got_plt is false only for BPF (design §4.4);
        // non-BPF outputs keep this exactly as before.
        if (emit_got_plt) {
            switch (elf.shdrPtr(elf.shndx.got)) {
                inline else => |shdr, ct_class| {
                    const Addr = ct_class.ElfN().Addr;
                    assert(elf.targetLoad(&shdr.size) == @as(usize, @sizeOf(Addr)) * elf.got.count());
                },
            }
            if (elf.shndx.dynamic != .UNDEF) {
                try elf.shndx.rela_dyn.relaEnsureAdditionalCapacity(elf, elf.got.count());
            }
            for (0..elf.got.count()) |got_index| {
                elf.updateGotEntry(got_index);
            }
        }

        // Create any always-provided linker-defined symbols. The symbols marking the `INIT_ARRAY`/
        // `FINI_ARRAY`/`PREINIT_ARRAY` sections are created here with initial values, then updated
        // by `getOrCreateInitFiniArraySection` if/when the corresponding sections are created.

        // Despite the name, `__dso_handle` is necessary even in static binaries.
        _ = elf.addGlobalSymbol(.{
            .node = .wrap(Section.Index.text.node(elf)),
            .name = "__dso_handle",
            .value = Section.Index.text.vaddr(elf),
            .size = 0,
            .type = .NOTYPE,
            .bind = .weak,
            .visibility = .HIDDEN,
            .shndx = .text,
        }) catch |err| switch (err) {
            else => |e| return e,
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
        };
        // The _PROCEDURE_LINKAGE_TABLE_ / _GLOBAL_OFFSET_TABLE_ linker-defined
        // symbols reference the .plt / .got sections, which do not exist for
        // sBPF (shndx.plt/.got == .UNDEF). They are dynamic-linking artifacts
        // the Solana loader neither needs nor consumes, so skip them for BPF.
        // Non-BPF outputs (incl. static executables) keep them (emit_got_plt).
        if (emit_got_plt) {
            _ = elf.addGlobalSymbol(.{
                .node = .wrap(elf.shndx.plt.node(elf)),
                .name = "_PROCEDURE_LINKAGE_TABLE_",
                .value = elf.shndx.plt.vaddr(elf),
                .size = 0,
                .type = .NOTYPE,
                .bind = .strong,
                .visibility = .HIDDEN,
                .shndx = elf.shndx.plt,
            }) catch |err| switch (err) {
                error.MultipleDefinitions => unreachable, // no inputs are processed yet
                error.MultipleDefaultVersions => unreachable, // not a versioned symbol
                error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
                else => |e| return e,
            };
            const got_symbol = elf.addGlobalSymbol(.{
                .node = .wrap(elf.shndx.got.node(elf)),
                .name = "_GLOBAL_OFFSET_TABLE_",
                .value = switch (machine) {
                    .AARCH64,
                    .LOONGARCH,
                    .PPC64,
                    .PPC,
                    .RISCV,
                    .SPARCV9, .SPARC,
                    // `GOTPC` and `GOT32` below agree with this, and those of ARM.
                    .@"386",
                    .ARM,
                    .S390,
                    .MIPS,
                    .@"68K",
                    => elf.shndx.got.vaddr(elf),
                    // sBPF never reaches here (have_dynamic is false).
                    .BPF, .AVR => unreachable,

                    //.QDSP6,
                    .X86_64,
                    => elf.shndx.got_plt.vaddr(elf),
                },
                .size = 0,
                .type = .NOTYPE,
                .bind = .strong,
                .visibility = .HIDDEN,
                .shndx = elf.shndx.got,
            }) catch |err| switch (err) {
                error.MultipleDefinitions => unreachable, // no inputs are processed yet
                error.MultipleDefaultVersions => unreachable, // not a versioned symbol
                error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
                else => |e| return e,
            };
            elf.got_symbol = got_symbol.id();
        }
        if (machine == .MIPS) {
            for ([_][]const u8{ "_gp", "__gnu_local_gp", "_gp_disp" }) |name| {
                // The last one has no address: see `addRelocAssumeCapacity`.
                const disp = name.len == "_gp_disp".len;
                const gsi = elf.addGlobalSymbol(.{
                    .node = if (disp) .none else .wrap(elf.shndx.got.node(elf)),
                    .name = name,
                    .value = if (disp) 0 else elf.shndx.got.vaddr(elf) + link.mips.gp_offset,
                    .size = 0,
                    .type = .NOTYPE,
                    .bind = .strong,
                    .visibility = .HIDDEN,
                    .shndx = if (disp) .ABS else elf.shndx.got,
                }) catch |err| switch (err) {
                    error.MultipleDefinitions => unreachable, // no inputs are processed yet
                    error.MultipleDefaultVersions => unreachable, // not a versioned symbol
                    error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
                    else => |e| return e,
                };
                if (disp) elf.mips_gp_disp = gsi.id();
            }
        }
        if (machine == .PPC64) _ = elf.addGlobalSymbol(.{
            .node = .wrap(elf.shndx.got.node(elf)),
            .name = ".TOC.",
            .value = elf.shndx.got.vaddr(elf) + ppc_toc_bias,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = elf.shndx.got,
        }) catch |err| switch (err) {
            else => |e| return e,
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__init_array_start",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            else => |e| return e,
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__init_array_end",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            else => |e| return e,
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__fini_array_start",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            else => |e| return e,
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__fini_array_end",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            else => |e| return e,
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__preinit_array_start",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            else => |e| return e,
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
        };
        _ = elf.addGlobalSymbol(.{
            .node = .none,
            .name = "__preinit_array_end",
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = .ABS,
        }) catch |err| switch (err) {
            else => |e| return e,
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
        };
        if (have_dynamic) _ = elf.addGlobalSymbol(.{
            .node = .wrap(elf.shndx.dynamic.node(elf)),
            .name = "_DYNAMIC",
            .value = elf.shndx.dynamic.vaddr(elf),
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .HIDDEN,
            .shndx = elf.shndx.dynamic,
        }) catch |err| switch (err) {
            else => |e| return e,
            error.MultipleDefinitions => unreachable, // no inputs are processed yet
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
        };
        switch (elf.shndx.tdata) {
            .UNDEF => {},
            else => |tdata_shndx| _ = elf.addGlobalSymbol(.{
                .node = .none,
                .name = "_TLS_MODULE_BASE_",
                .value = 0,
                .size = 0,
                .type = .TLS,
                .bind = .strong,
                .visibility = .HIDDEN,
                .shndx = tdata_shndx,
            }) catch |err| switch (err) {
                else => |e| return e,
                error.MultipleDefinitions => unreachable, // no inputs are processed yet
                error.MultipleDefaultVersions => unreachable, // not a versioned symbol
                error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            },
        }
    } else {
        assert(maybe_interp == null);
        assert(!have_dynamic);
        if (have_eh_frame) elf.shndx.eh_frame = try elf.addSection(elf.ni.rodata, .{
            .name = ".eh_frame",
            .type = if (machine == .X86_64) .X86_64_UNWIND else .NULL,
            .flags = .{ .ALLOC = true },
            .addralign = addr_align,
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
    }
    if (have_self_hosted_debug_info) {
        elf.shndx.debug_abbrev = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_abbrev",
            .node_tag = .custom,
        });
        elf.shndx.debug_addr = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_addr",
            .addralign = addr_align,
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
        if (have_debug_frame) elf.shndx.debug_frame = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_frame",
            .addralign = addr_align,
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
        elf.shndx.debug_info = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_info",
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
        elf.shndx.debug_line = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_line",
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
        const debug_line_str_shndx = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_line_str",
            .flags = .{ .MERGE = true, .STRINGS = true },
            .entsize = 1,
            .node_tag = .custom,
        });
        elf.debug_line_str_msi =
            try Section.Merge.getOrCreateAssumeCapacity(debug_line_str_shndx, .strtab, .@"1", elf);
        elf.shndx.debug_rnglists = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_rnglists",
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });
        const debug_str_shndx = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_str",
            .flags = .{ .MERGE = true, .STRINGS = true },
            .entsize = 1,
            .node_tag = .custom,
        });
        elf.debug_str_msi =
            try Section.Merge.getOrCreateAssumeCapacity(debug_str_shndx, .strtab, .@"1", elf);
        elf.shndx.debug_str_offsets = try elf.addSection(elf.ni.elf, .{
            .name = ".debug_str_offsets",
            .addralign = switch (elf.dwarf.format) {
                .@"32" => .@"4",
                .@"64" => .@"8",
            },
            .node_align = elf.mf.flags.block_size,
            .node_tag = .custom,
        });

        try elf.dwarf.initDebugInfo(arena);
    }

    // If we have an entry point symbol, create the undefined reference now.
    elf.entry_gsi = entry: switch (elf.options.entry) {
        .default => switch (comp.config.output_mode) {
            .Exe => continue :entry .enabled,
            // sBPF (Solana) programs are ET_DYN shared objects that the
            // loader enters via e_entry, which must point at the exported
            // `entrypoint` (FEAT-001 PC3: e_entry == &entrypoint, a GLOBAL
            // FUNC in .text). A normal Lib/Obj has no entry.
            .Lib => if (elf.ehdrMachine() == .BPF)
                continue :entry .{ .named = "entrypoint" }
            else
                continue :entry .disabled,
            .Obj => continue :entry .disabled,
        },
        .enabled => continue :entry .{ .named = if (elf.ehdrMachine() == .MIPS) "__start" else "_start" },
        .disabled => .none,
        .named => |sym_name| .wrap(elf.addGlobalSymbol(.{
            .node = .none,
            .name = sym_name,
            .value = 0,
            .size = 0,
            .type = .NOTYPE,
            .bind = .strong,
            .visibility = .DEFAULT,
            .shndx = .UNDEF,
        }) catch |err| switch (err) {
            error.MultipleDefinitions => unreachable, // shndx is undef
            error.MultipleDefaultVersions => unreachable, // not a versioned symbol
            error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            else => |e| return e,
        }),
    };

    assert(elf.nodes.len == expected_nodes_len);
    assert(elf.shdrs.items.len == shnum - 1); // -1 to exclude SHN_UNDEF
    assert(elf.merge_sections.count() == expected_merge_sections_len);

    for (1..shnum) |shndx_raw| { // start at 1 to exclude SHN_UNDEF
        const shndx: Section.Index = @fromBackingInt(@intCast(shndx_raw));
        elf.section_by_name.putAssumeCapacityNoClobber(shndx.name(elf), {});
    }

    if (have_dynamic) elf.dynamic = .{
        .flags = @backingInt(std.elf.DT.Flags{
            .BIND_NOW = elf.options.z_now or machine == .MIPS,
            .ORIGIN = elf.options.z_origin,
            .SYMBOLIC = elf.opts.bind_locally,
        }),
        .flags_1 = flags_1: {
            var flags_1: u32 = @backingInt(std.elf.DT.Flags1{
                .ORIGIN = elf.options.z_origin,
                .NODELETE = elf.options.z_nodelete,
            });
            if (elf.options.z_now or machine == .MIPS) flags_1 |= @backingInt(std.elf.DT.Flags1{ .NOW = true });
            if (comp.config.output_mode == .Exe and comp.config.pie) flags_1 |= @backingInt(std.elf.DT.Flags1{ .PIE = true });
            break :flags_1 flags_1;
        },
        .rpath = rpath: {
            var rpath: std.ArrayList(u8) = .empty;
            for (elf.options.rpath_list, 0..) |path, rpath_index| {
                if (rpath_index > 0) try rpath.append(arena, ':');
                try rpath.appendSlice(arena, path);
            }
            break :rpath try .fromString(rpath.items, elf);
        },
        .soname = soname: {
            const soname = elf.options.soname orelse break :soname .empty;
            break :soname try .fromString(soname, elf);
        },
    };

    try elf.updateSegmentLoadAddresses();
}

pub fn startProgress(elf: *Elf, prog_node: std.Progress.Node) void {
    prog_node.increaseEstimatedTotalItems(4);
    elf.const_prog_node = prog_node.start("Constants", elf.pending_uavs.items.len);
    elf.mf.update_prog_node = prog_node.start("Relocations", elf.mf.updates.items.len);
    elf.input_prog_node = prog_node.start("Inputs", (elf.inputs.items.len - elf.input_pending_index) +
        (elf.input_sections.items.len - elf.input_section_pending_index));
}

pub fn endProgress(elf: *Elf) void {
    elf.input_prog_node.end();
    elf.input_prog_node = .none;
    elf.mf.update_prog_node.end();
    elf.mf.update_prog_node = .none;
    elf.const_prog_node.end();
    elf.const_prog_node = .none;
}

pub fn getNode(elf: *const Elf, ni: MappedFile.Node.Index) Node {
    return elf.nodes.get(@backingInt(ni));
}
/// Asserts that `ni` is a section, input section, copied global, NAV, UAV, or lazy code/data.
fn getNodeShndx(elf: *const Elf, ni: MappedFile.Node.Index) Section.Index {
    return switch (elf.getNode(ni)) {
        .deleted,
        .archive,
        .archive_header,
        .archive_input_member,
        .archive_elf_member_header,
        .elf,
        .ehdr,
        .shdr,
        .segment,
        => unreachable,
        .well_known_section, .custom_section => |shndx| shndx,
        .input_section, .merge_section => switch (elf.getNode(ni.parent(&elf.mf).unwrap().?)) {
            else => unreachable,
            .well_known_section, .custom_section => |shndx| shndx,
        },
        .compile_unit_range, .zav_range_end, .nav, .uav, .lazy_code, .lazy_const_data => {
            var parent_ni = ni;
            while (true) {
                parent_ni = parent_ni.parent(&elf.mf).unwrap().?;
                switch (elf.getNode(parent_ni)) {
                    else => unreachable,
                    .well_known_section, .custom_section => |shndx| return shndx,
                    .compile_unit_range => {},
                }
            }
        },
        .debug_abbrev => elf.shndx.debug_abbrev,
        .debug_addr => elf.shndx.debug_addr,
        .eh_frame_cie, .eh_frame_fde, .eh_frame_footer => elf.shndx.eh_frame,
        .debug_frame_cie, .debug_frame_fde => elf.shndx.debug_frame,
        .debug_info_header,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_qualified_type,
        .debug_info_const,
        .debug_info_global,
        .debug_info_func,
        .debug_info_decl,
        .debug_info_footer,
        => elf.shndx.debug_info,
        .debug_line_header, .debug_line_func => elf.shndx.debug_line,
        .debug_rnglists_header,
        .debug_rnglists_module,
        .debug_rnglists_compile_unit,
        => elf.shndx.debug_rnglists,
        .debug_str_offsets => elf.shndx.debug_str_offsets,
    };
}
fn getNodeVAddr(elf: *const Elf, ni: MappedFile.Node.Index) u64 {
    return switch (elf.getNode(ni)) {
        .deleted,
        .archive,
        .archive_header,
        .archive_input_member,
        .archive_elf_member_header,
        .elf,
        .ehdr,
        .shdr,
        .segment,
        => unreachable,
        .well_known_section, .custom_section => |shndx| shndx.vaddr(elf),
        inline .input_section, .merge_section => |si| si.ptr(elf).vaddr,
        .compile_unit_range,
        .zav_range_end,
        .debug_abbrev,
        .debug_addr,
        .eh_frame_cie,
        .eh_frame_fde,
        .eh_frame_footer,
        .debug_frame_cie,
        .debug_frame_fde,
        .debug_info_header,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_qualified_type,
        .debug_info_const,
        .debug_info_global,
        .debug_info_func,
        .debug_info_decl,
        .debug_info_footer,
        .debug_line_header,
        .debug_line_func,
        .debug_rnglists_header,
        .debug_rnglists_compile_unit,
        .debug_rnglists_module,
        .debug_str_offsets,
        => elf.computeNodeVAddr(ni),
        // Where the bytes are: without the bit that a Thumb function's symbol has.
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| node: {
            const id = mi.zav(elf).symbol().id();
            break :node id.value(elf) & ~@as(u64, elf.thumbBit(id));
        },
    };
}

fn tbssOffset(elf: *const Elf) u64 {
    // The `.tbss` section is placed exactly at the end of the TLS segment.
    const tls_phndx = elf.getNode(elf.ni.tls.unwrap().?).segment;
    return switch (elf.phdrSlice()) {
        inline else => |phdr| elf.targetLoad(&phdr[tls_phndx].filesz),
    };
}

fn computeNodeVAddr(elf: *const Elf, ni: MappedFile.Node.Index) u64 {
    var parent_ni = ni;
    var section_offset: u64 = 0;
    while (true) {
        const offset, _ = parent_ni.location(&elf.mf).resolve(&elf.mf);
        parent_ni = parent_ni.parent(&elf.mf).unwrap().?;
        section_offset += offset;
        const section_vaddr = switch (elf.getNode(parent_ni)) {
            .deleted,
            .archive,
            .archive_header,
            .archive_input_member,
            .archive_elf_member_header,
            .ehdr,
            .shdr,
            .input_section,
            .merge_section,
            .nav,
            .uav,
            .lazy_code,
            .lazy_const_data,
            .debug_abbrev,
            .debug_addr,
            .eh_frame_cie,
            .eh_frame_fde,
            .eh_frame_footer,
            .debug_frame_cie,
            .debug_frame_fde,
            .debug_info_header,
            .debug_info_module_header,
            .debug_info_qualified_type,
            .debug_info_const,
            .debug_info_global,
            .debug_info_func,
            .debug_info_decl,
            .debug_info_footer,
            .debug_line_header,
            .debug_line_func,
            .debug_rnglists_header,
            .debug_rnglists_compile_unit,
            .debug_rnglists_module,
            .debug_str_offsets,
            => unreachable,
            .elf => return 0,
            .segment => |phndx| switch (elf.phdrSlice()) {
                inline else => |phdr| elf.targetLoad(&phdr[phndx].vaddr),
            },
            .well_known_section,
            .custom_section,
            => |shndx| if (shndx == elf.shndx.tdata) 0 else shndx.vaddr(elf),
            .compile_unit_range, .zav_range_end, .debug_info_module => continue,
        };
        return section_vaddr + section_offset;
    }
}
fn computeNodeElfOffset(elf: *const Elf, ni: MappedFile.Node.Index) u64 {
    return ni.fileLocation(&elf.mf, false).offset - elf.ni.elf.fileLocation(&elf.mf, false).offset;
}

/// Deletes any existing relocations in the given node, and marks the start of the node's contiguous
/// sequence of relocations, so that the caller may append the node's updated relocations.
///
/// Asserts that `ni` must be a node which supports relocations (see `Elf.Node`). Does not support
/// the special-case sections '.plt', '.dynamic', and '.eh_frame_hdr'.
pub fn resetNodeRelocs(elf: *Elf, ni: MappedFile.Node.Index) void {
    const opts: struct {
        first_reloc: *Reloc.Index,
        skip_nodes: [2]MappedFile.Node.Index.Optional = @splat(.none),
    } = switch (elf.getNode(ni)) {
        .deleted,
        .archive,
        .archive_header,
        .archive_input_member,
        .archive_elf_member_header,
        .elf,
        .ehdr,
        .shdr,
        .segment,
        .well_known_section,
        .custom_section,
        .merge_section,
        .compile_unit_range,
        .zav_range_end,
        .debug_abbrev,
        .debug_addr,
        .eh_frame_cie,
        .eh_frame_footer,
        .debug_frame_cie,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_qualified_type,
        .debug_info_footer,
        .debug_rnglists_header,
        .debug_rnglists_compile_unit,
        .debug_rnglists_module,
        .debug_str_offsets,
        => unreachable,
        .input_section => |isi| .{ .first_reloc = &isi.ptr(elf).first_reloc },
        .nav => |nmi| .{
            .first_reloc = &nmi.zav(elf).first_reloc,
            .skip_nodes = if (elf.dwarf.getFuncIfExists(nmi.nav(elf))) |fi| .{
                fi.ptr(&elf.dwarf).debug_info_ni,
                fi.ptr(&elf.dwarf).debug_line_ni,
            } else @splat(.none),
        },
        .uav => |umi| .{ .first_reloc = &umi.zav(elf).first_reloc },
        inline .lazy_code, .lazy_const_data => |lmi| .{
            .first_reloc = &elf.lazy.getPtr(lmi.ref().kind).map.values()[lmi.ref().index].first_reloc,
        },
        .eh_frame_fde => |fi| .{ .first_reloc = &DebugFunc.ptr(fi, elf).fde.eh_frame.first_reloc },
        .debug_frame_fde => |fi| .{
            .first_reloc = &DebugFunc.ptr(fi, elf).fde.debug_frame.first_reloc,
        },
        .debug_info_header => .{ .first_reloc = &elf.debug_info_header_first_reloc },
        .debug_info_const => |cpi| .{ .first_reloc = &DebugConst.ptr(cpi, elf).debug_info_first_reloc },
        .debug_info_global => |gi| .{ .first_reloc = &DebugGlobal.ptr(gi, elf).debug_info_first_reloc },
        .debug_info_func => |fi| .{
            .first_reloc = &DebugFunc.ptr(fi, elf).debug_info_first_reloc,
            .skip_nodes = .{
                if (elf.navs.getPtr(fi.nav(&elf.dwarf))) |zav| .wrap(zav.node(elf)) else .none,
                fi.ptr(&elf.dwarf).debug_line_ni,
            },
        },
        .debug_info_decl => |di| .{ .first_reloc = &DebugDecl.ptr(di, elf).debug_info_first_reloc },
        .debug_line_header => .{ .first_reloc = &elf.debug_line_header_first_reloc },
        .debug_line_func => |fi| .{
            .first_reloc = &DebugFunc.ptr(fi, elf).debug_line_first_reloc,
            .skip_nodes = .{
                if (elf.navs.getPtr(fi.nav(&elf.dwarf))) |zav| .wrap(zav.node(elf)) else .none,
                fi.ptr(&elf.dwarf).debug_info_ni,
            },
        },
    };
    switch (opts.first_reloc.*) {
        .none => {},
        _ => |first_ri| for (
            elf.relocs.items[@backingInt(first_ri)..],
            @backingInt(first_ri)..,
        ) |*reloc, reloc_index| {
            if (reloc.bits.deleted) continue;
            if (reloc.node != ni) {
                for (opts.skip_nodes) |skip_node| {
                    if (reloc.node.toOptional() == skip_node) break;
                } else if (elf.getNode(reloc.node) != .debug_rnglists_compile_unit) break;
                // The first symbol in a section adds a range to the compilation unit, and that may
                // happen between two relocations of the node that refers to it.
                continue;
            }
            const ri: Reloc.Index = @fromBackingInt(@intCast(reloc_index));
            ri.delete(elf);
        },
    }
    opts.first_reloc.* = @fromBackingInt(@intCast(elf.relocs.items.len));
}

/// Given that `node` has moved, updates all relocations in `node` as needed. In relocatables, this
/// means updating the relocations' offsets. In ELF modules, this means applying the relocations.
fn applyNodeRelocs(
    elf: *Elf,
    node: MappedFile.Node.Index,
    opts: struct {
        first_reloc: Reloc.Index,
        skip_nodes: [2]MappedFile.Node.Index.Optional = @splat(.none),
    },
) void {
    switch (opts.first_reloc) {
        .none => {},
        else => |first_reloc| for (elf.relocs.items[@backingInt(first_reloc)..]) |*reloc| {
            if (reloc.bits.deleted) continue;
            if (reloc.node != node) {
                for (opts.skip_nodes) |skip_node| {
                    if (reloc.node.toOptional() == skip_node) break;
                } else if (elf.getNode(reloc.node) != .debug_rnglists_compile_unit) break;
                // The first symbol in a section adds a range to the compilation unit, and that may
                // happen between two relocations of the node that refers to it.
                continue;
            }
            reloc.apply(elf);
        },
    }
}

fn applyNodeTargetRelocs(elf: *Elf, node: MappedFile.Node.Index, first_target_reloc: Reloc.Index) void {
    var reloc_it = first_target_reloc;
    while (reloc_it != .none) {
        const reloc = reloc_it.ptr(elf);
        assert(reloc.target_payload.node == node);
        reloc.apply(elf);
        reloc_it = reloc.next;
    }
}

fn identClass(elf: *const Elf) std.elf.CLASS {
    // We used to get this value from `elf.ni.ehdr`, but it turns out this function is called often
    // enough to see measurable performance gains from memoizing its result on `Elf`.
    return elf.ehdr_fields.class;
}

/// Like `std.elf.ET`, but only includes the ELF machine architectures we support, so that we can
/// use exhaustive `switch` statements in the linker implementation.
const EhdrMachine = enum(u16) {
    AARCH64 = @backingInt(std.elf.EM.AARCH64),
    LOONGARCH = @backingInt(std.elf.EM.LOONGARCH),
    PPC64 = @backingInt(std.elf.EM.PPC64),
    PPC = @backingInt(std.elf.EM.PPC),
    RISCV = @backingInt(std.elf.EM.RISCV),
    SPARCV9 = @backingInt(std.elf.EM.SPARCV9),
    /// 32 bits. Files for V9 processors have another number, see `sparcPlus`.
    SPARC = @backingInt(std.elf.EM.SPARC),
    X86_64 = @backingInt(std.elf.EM.X86_64),
    @"386" = @backingInt(std.elf.EM.@"386"),
    ARM = @backingInt(std.elf.EM.ARM),
    S390 = @backingInt(std.elf.EM.S390),
    MIPS = @backingInt(std.elf.EM.MIPS),
    BPF = @backingInt(std.elf.EM.BPF),
    AVR = @backingInt(std.elf.EM.AVR),
    @"68K" = @backingInt(std.elf.EM.@"68K"),

    fn toElf(m: EhdrMachine) std.elf.EM {
        return @bitCast(m);
    }
    /// Returns `null` if `m` is not a supported ELF machine architecture.
    fn fromElf(m: std.elf.EM) ?EhdrMachine {
        return std.enums.fromInt(EhdrMachine, @backingInt(m));
    }
    /// `null` if the code generator for `m` does not describe its frames and source positions yet.
    fn debugArch(m: EhdrMachine, file: EhdrType) ?std.Target.Cpu.Arch {
        return switch (m) {
            .X86_64 => .x86_64,
            .@"386" => .x86,
            .S390 => .s390x,
            .MIPS => .mips, // the tables are the same for all of them
            // Either order of bytes: the tables are the same.
            .PPC64 => .powerpc64,
            .PPC => .powerpc,
            .SPARCV9 => .sparc64,
            .SPARC => .sparc,
            .AVR => .avr,
            .@"68K" => .m68k,
            .LOONGARCH => .loongarch64,
            .ARM => .arm,
            .BPF => if (file == .REL) .bpfel else null,
            else => null,
        };
    }
    /// See `Dwarf.frameFormat`.
    fn onlyDebugFrame(m: EhdrMachine) bool {
        return m == .ARM or m == .BPF;
    }
};
/// Like `std.elf.ET`, but only includes the types of ELF file we can produce, so that we can use
/// exhaustive `switch` statements in the linker implementation.
const EhdrType = enum(u16) {
    REL = @backingInt(std.elf.ET.REL),
    EXEC = @backingInt(std.elf.ET.EXEC),
    DYN = @backingInt(std.elf.ET.DYN),
    fn toElf(t: EhdrType) std.elf.ET {
        return @bitCast(t);
    }
};
/// SPARC of 32 bits: whether the program needs a V9 processor.
fn sparcPlus(comp: *const Compilation) bool {
    return comp.getTarget().cpu.has(.sparc, .v9);
}
fn ehdrMachine(elf: *const Elf) EhdrMachine {
    // We used to get this value from `elf.ni.ehdr`, but it turns out this function is called often
    // enough to see measurable performance gains from memoizing its result on `Elf`.
    return elf.ehdr_fields.machine;
}
fn ehdrType(elf: *const Elf) EhdrType {
    // We used to get this value from `elf.ni.ehdr`, but it turns out this function is called often
    // enough to see measurable performance gains from memoizing its result on `Elf`.
    return elf.ehdr_fields.type;
}

fn baseLoadableSegmentVAddr(elf: *const Elf) u64 {
    // The addresses of a program for Solana are fixed, and `finalizeAvr` chooses those of AVR.
    if (elf.options.image_base) |base| if (elf.ehdrMachine() != .BPF and elf.ehdrMachine() != .AVR) return base;
    return switch (elf.ehdrType()) {
        .REL => unreachable,
        .DYN => 0,
        .EXEC => switch (elf.ehdrMachine()) {
            .AARCH64 => 0x200000,
            .LOONGARCH => 0x10000,
            .PPC64, .PPC => 0x10000000,
            .RISCV => 0x10000,
            .SPARCV9 => 0x100000,
            .SPARC => 0x10000,
            .X86_64 => 0x200000,
            .@"386" => 0x400000,
            .ARM => 0x10000,
            .S390 => 0x1000000,
            .MIPS => 0x400000,
            // sBPF deploys as ET_DYN (base 0); .text lives at the fixed high VA
            // 0x100000000 in the Solana contract (FEAT-001 PC3). EXEC output is
            // not produced for sBPF, but keep the arm consistent.
            .BPF => 0x100000000,
            // Not the final addresses: see `finalizeAvr`.
            .AVR => 0x10000,
            .@"68K" => 0x80000000,
        },
    };
}

/// The address of a Thumb function has its lowest bit set.
fn thumbBit(elf: *const Elf, symbol: Symbol.Id) u1 {
    if (elf.ehdrMachine() != .ARM or !elf.base.comp.getTarget().cpu.arch.isThumb()) return 0;
    return @intFromBool(symbol.index(elf).type(elf) == .FUNC);
}
fn targetPtrSize(elf: *const Elf) u8 {
    return elf.identClass().size();
}
/// Page alignment for the target platform.
/// Usually this returns the maximum page size supported on the
/// target to maximize compatibility but there can be exceptions.
fn targetPageAlign(elf: *const Elf) Alignment {
    // `--nmagic`: nobody maps the segments, so they follow each other.
    if (elf.options.nmagic) return .@"1";
    return .fromByteUnits(elf.options.z_max_page_size orelse defaultPageSize(elf.ehdrMachine()));
}
fn defaultPageSize(machine: EhdrMachine) u64 {
    return switch (machine) {
        .AARCH64 => 0x10000,
        .LOONGARCH => 0x10000,
        .PPC64, .PPC => 0x10000,
        .RISCV => 0x1000,
        .SPARCV9 => 0x100000,
        .SPARC => 0x10000,
        .X86_64, .@"386", .S390 => 0x1000,
        // Some kernels have pages of 64 KiB.
        .ARM => 0x10000,
        .MIPS => 0x10000,
        // sBPF segments are mapped by the Solana loader with 8-byte alignment, not
        // OS page granularity (FEAT-001 PC3: both LOAD segments have p_align 0x8).
        .BPF => 0x8,
        .AVR => 0x8,
        .@"68K" => 0x2000,

        //.AMDGPU => 0x10000,
        //.ARC_COMPACT2 => 0x2000,
        //.MSP430 => 0x4,
        //.QDSP6 => 0x10000,
    };
}
fn targetEndian(elf: *const Elf) std.lang.Endian {
    const ident_data: std.elf.DATA = @fromBackingInt(elf.ni.elf.sliceConst(&elf.mf)[std.elf.EI.DATA]);
    return ident_data.endian();
}
fn targetTlsVariant(elf: *const Elf) union(enum) {
    /// TP points to the start of the TCB, which immediately precedes the executable's TLS block.
    I_original: struct { tcb_size: u8 },
    /// TP points at a fixed offset from the start of the executable's TLS block.
    I_modified: struct { tp_off: u32 },
    /// TP points to the TCB, which immediately *succeeds* the executable's TLS block. (In other
    /// words, TP points to the *end* of the executable's TLS block.)
    II,
} {
    return switch (elf.ehdrMachine()) {
        .AARCH64 => .{ .I_original = .{ .tcb_size = 2 * elf.targetPtrSize() } },
        .LOONGARCH => .{ .I_modified = .{ .tp_off = 0 } },
        .PPC64, .PPC, .@"68K" => .{ .I_modified = .{ .tp_off = 0x7000 } },
        .RISCV => .{ .I_modified = .{ .tp_off = 0 } },
        .SPARCV9, .SPARC => .II,
        .X86_64, .@"386", .S390 => .II,
        .MIPS => .{ .I_modified = .{ .tp_off = link.mips.tp_offset } },
        .ARM => .{ .I_original = .{ .tcb_size = 2 * elf.targetPtrSize() } },
        // sBPF has no TLS: on-chain code is single-threaded.
        .BPF, .AVR => unreachable,
    };
}

/// Whether relocations keep their addends in the bytes that they change, see `finishRel`.
fn outputsRel(elf: *const Elf) bool {
    return switch (elf.ehdrMachine()) {
        .MIPS => elf.identClass() == .@"32",
        else => |machine| hasRel(machine, elf.ehdrType()),
    };
}
/// From `_gp` to an entry of the GOT.
fn mipsGotOffset(elf: *const Elf, key: GotKey) u64 {
    return @as(u64, elf.got.getIndex(key).?) * elf.targetPtrSize() -% link.mips.gp_offset;
}

/// From the thread pointer to `value` bytes into the executable's TLS block.
fn tpOffset(elf: *const Elf, value: u64) u64 {
    switch (elf.targetTlsVariant()) {
        .I_original => |tls| if (elf.ehdrMachine() != .ARM) return tls.tcb_size +% value,
        .I_modified => |tls| return value -% tls.tp_off,
        .II => {},
    }
    const tls_phndx = elf.getNode(elf.ni.tls.unwrap().?).segment;
    const size: u64, const alignment: u64 = switch (elf.phdrSlice()) {
        inline else => |phdr| tls: {
            assert(elf.targetLoad(&phdr[tls_phndx].type) == .TLS);
            break :tls .{ elf.targetLoad(&phdr[tls_phndx].memsz), elf.targetLoad(&phdr[tls_phndx].@"align") };
        },
    };
    return switch (elf.targetTlsVariant()) {
        // The block comes after two words, at the next multiple of its alignment.
        .I_original => |tls| std.mem.alignForward(u64, tls.tcb_size, @max(alignment, 1)) +% value,
        .I_modified => unreachable,
        .II => value -% size,
    };
}

const PltEntry = enum(u32) {
    _,

    fn symbol(plt_entry: PltEntry, elf: *const Elf) Symbol.Global.Index {
        return elf.plt.keys()[@backingInt(plt_entry)];
    }

    fn fromRela(ri: Section.RelaIndex) PltEntry {
        return @bitCast(ri);
    }
    fn rela(plt_entry: PltEntry) Section.RelaIndex {
        return @bitCast(plt_entry);
    }

    /// Returns the address of a PLT entry (specifically, the address which a branch to the PLT
    /// should target).
    fn targetAddr(plt_entry: PltEntry, elf: *const Elf) u64 {
        assert(!plt_entry.isDead(elf));
        const plt = elf.targetPltInfo();
        if (plt.plt_sec) |plt_sec| {
            return elf.shndx.plt_sec.vaddr(elf) +% @backingInt(plt_entry) * plt_sec.entry_size;
        } else {
            // On ARM, an entry begins with the way into it for jumps from Thumb code.
            const skip: u8 = if (elf.ehdrMachine() == .ARM) arm_plt_way_in else 0;
            return elf.shndx.plt.vaddr(elf) +% (plt.header_entries + @backingInt(plt_entry)) * plt.entry_size + skip;
        }
    }

    /// Given an index into the PLT, returns whether that PLT entry is dead, meaning it may be reused at
    /// any time and must not be targeted by relocations. See also the doc comment on `Elf.plt`.
    fn isDead(plt_entry: PltEntry, elf: *const Elf) bool {
        assert(elf.shndx.plt != .UNDEF);
        assert(@backingInt(plt_entry) <= elf.plt.count());
        // We track which PLT entries are alive based on the relocation entries, since there is a 1-1
        // mapping between PLT entries and `.rela.plt` entries and the relocation entries already have
        // a free-list mechanism.
        switch (elf.shdrPtr(elf.shndx.rela_plt)) {
            inline else => |rela_shdr, class| {
                const size = elf.targetLoad(&rela_shdr.size);
                const relas: []class.ElfN().Rela = @ptrCast(@alignCast(
                    elf.shndx.rela_plt.node(elf).slice(&elf.mf)[0..@intCast(size)],
                ));
                const rel_type = elf.targetLoad(&relas[@backingInt(plt_entry.rela())].info).type;
                return rel_type == MachineRelocType.none(elf).unwrap(elf);
            },
        }
    }
};

const PltInfo = struct {
    /// If not `null`, there is a `.got.plt` section containing the target addresses, and the PLT
    /// itself is immutable. If `false`, JUMP_SLOT relocations write directly to the `.plt` section,
    /// which must therefore be mutable.
    got_plt: ?struct { header_entries: u8 },
    /// If not `null`, there is a `.plt.sec` section, and every function in the PLT has both a
    /// `.plt` entry and a `.plt.sec` entry. Jumps targeting the PLT should jump to the `.plt.sec`
    /// entry, not the `.plt` entry. The `.plt.sec` section has no header entries, and is aligned to
    /// the same boundary as the `.plt` section.
    plt_sec: ?struct { entry_size: u8 },
    @"align": Alignment,
    entry_size: u8,
    header_entries: u8,

    fn fromMachine(machine: EhdrMachine) PltInfo {
        return switch (machine) {
            // sBPF has no PLT (static, relocation-free artifact). This value is
            // consulted during initHeaders before have_dynamic gating; returning
            // a zeroed no-PLT descriptor (rather than panicking) lets the BPF
            // non-dynamic path proceed. No .plt/.got.plt content is ever emitted
            // for BPF because have_dynamic is false (design §4.4).
            .BPF, .AVR => .{
                .got_plt = null,
                .plt_sec = null,
                .@"align" = .@"8",
                .entry_size = 0,
                .header_entries = 0,
            },
            .AARCH64 => .{
                .got_plt = .{ .header_entries = 3 },
                .plt_sec = null,
                .@"align" = .@"16",
                .entry_size = 16,
                .header_entries = 2,
            },
            // See `writePpcPltEntry`.
            .PPC64 => .{
                .got_plt = .{ .header_entries = 2 },
                .plt_sec = null,
                .@"align" = .@"16",
                .entry_size = 48,
                .header_entries = 1,
            },
            .PPC => .{
                .got_plt = .{ .header_entries = 3 },
                .plt_sec = null,
                .@"align" = .@"16",
                .entry_size = 32,
                .header_entries = 1,
            },
            // See `writeM68kPltEntry`.
            .@"68K" => .{
                .got_plt = .{ .header_entries = 3 },
                .plt_sec = null,
                .@"align" = .@"8",
                .entry_size = 8,
                .header_entries = 1,
            },
            .RISCV => @panic(@tagName(machine)),
            .LOONGARCH => .{
                .got_plt = .{ .header_entries = 2 },
                .plt_sec = null,
                .@"align" = .@"4",
                .entry_size = 16,
                .header_entries = 2,
            },
            .SPARCV9 => .{
                .got_plt = null,
                .plt_sec = null,
                .@"align" = .fromByteUnits(256),
                .entry_size = 32,
                .header_entries = 4,
            },
            // The dynamic loader writes them. One is three instructions; here there is room for what
            // stands behind the jump at its end.
            .SPARC => .{
                .got_plt = null,
                .plt_sec = null,
                .@"align" = .@"16",
                .entry_size = 16,
                .header_entries = 3,
            },
            .ARM => .{
                .got_plt = .{ .header_entries = 3 },
                .plt_sec = null,
                .@"align" = .@"4",
                .entry_size = 20,
                .header_entries = 1,
            },
            .@"386" => .{
                .got_plt = .{ .header_entries = 3 },
                .plt_sec = null,
                .@"align" = .@"16",
                .entry_size = 16,
                .header_entries = 1,
            },
            .S390 => .{
                .got_plt = .{ .header_entries = 3 },
                .plt_sec = null,
                .@"align" = .@"16",
                .entry_size = 32,
                .header_entries = 1,
            },
            .MIPS => .{
                .got_plt = .{ .header_entries = 2 },
                .plt_sec = null,
                .@"align" = .@"16",
                .entry_size = 16,
                .header_entries = 1,
            },
            .X86_64 => .{
                .got_plt = .{ .header_entries = 3 },
                .plt_sec = .{ .entry_size = 16 },
                .@"align" = .@"16",
                .entry_size = 16,
                .header_entries = 1,
            },
        };
    }
};
fn targetPltInfo(elf: *const Elf) PltInfo {
    return .fromMachine(elf.ehdrMachine());
}

const DynsymHashInfo = enum(u32) {
    @"4" = 4,
    @"8" = 8,

    fn Int(comptime dhi: DynsymHashInfo) type {
        return switch (dhi) {
            .@"4" => u32,
            .@"8" => u64,
        };
    }

    fn Header(comptime dhi: DynsymHashInfo) type {
        return switch (dhi) {
            .@"4" => std.elf.hash.Header32,
            .@"8" => std.elf.hash.Header64,
        };
    }
};
fn targetDynsymHashInfo(elf: *const Elf) DynsymHashInfo {
    return switch (elf.ehdrMachine()) {
        // Alpha would need this too.
        .S390 => .@"8",
        else => .@"4",
    };
}
fn targetLoad(elf: *const Elf, ptr: anytype) @typeInfo(@TypeOf(ptr)).pointer.child {
    const pointer_ty = @typeInfo(@TypeOf(ptr)).pointer;
    const Child = pointer_ty.child;
    const alignment = pointer_ty.attrs.@"align" orelse @alignOf(Child);
    return switch (@typeInfo(Child)) {
        else => @compileError(@typeName(Child)),
        .int => std.mem.toNative(Child, ptr.*, elf.targetEndian()),
        .@"enum" => |@"enum"| @fromBackingInt(elf.targetLoad(@as(*align(alignment) const @"enum".tag_type, @ptrCast(ptr)))),
        .@"struct" => |@"struct"| @bitCast(
            elf.targetLoad(@as(*align(alignment) const @"struct".backing_integer.?, @ptrCast(ptr))),
        ),
    };
}
fn targetStore(elf: *const Elf, ptr: anytype, val: @typeInfo(@TypeOf(ptr)).pointer.child) void {
    const pointer_ty = @typeInfo(@TypeOf(ptr)).pointer;
    const Child = pointer_ty.child;
    const alignment = pointer_ty.attrs.@"align" orelse @alignOf(Child);
    return switch (@typeInfo(Child)) {
        else => @compileError(@typeName(Child)),
        .int => ptr.* = std.mem.nativeTo(Child, val, elf.targetEndian()),
        .@"enum" => |@"enum"| elf.targetStore(
            @as(*align(alignment) @"enum".tag_type, @ptrCast(ptr)),
            @backingInt(val),
        ),
        .@"struct" => |@"struct"| elf.targetStore(
            @as(*align(alignment) @"struct".backing_integer.?, @ptrCast(ptr)),
            @bitCast(val),
        ),
    };
}

const EhdrPtr = union(std.elf.CLASS) {
    NONE: noreturn,
    @"32": *std.elf.Elf32.Ehdr,
    @"64": *std.elf.Elf64.Ehdr,
};
fn ehdrPtr(elf: *const Elf) EhdrPtr {
    const slice = elf.ni.ehdr.slice(&elf.mf);
    return switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| @unionInit(
            EhdrPtr,
            @tagName(class),
            @ptrCast(@alignCast(slice)),
        ),
    };
}

const PhdrSlice = union(std.elf.CLASS) {
    NONE: noreturn,
    @"32": []std.elf.Elf32.Phdr,
    @"64": []std.elf.Elf64.Phdr,
};
fn phdrSlice(elf: *const Elf) PhdrSlice {
    assert(elf.ehdrType() != .REL);
    return switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| @unionInit(PhdrSlice, @tagName(class), @ptrCast(@alignCast(
            elf.ni.phdr.slice(&elf.mf)[0 .. elf.phdrs.len * @sizeOf(class.ElfN().Phdr)],
        ))),
    };
}

const ShdrPtr = union(std.elf.CLASS) {
    NONE: noreturn,
    @"32": *std.elf.Elf32.Shdr,
    @"64": *std.elf.Elf64.Shdr,
};
fn shdrPtr(elf: *const Elf, shndx: Section.Index) ShdrPtr {
    const slice = elf.ni.shdr.slice(&elf.mf);
    switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| {
            const shdr_slice: []class.ElfN().Shdr = @ptrCast(@alignCast(
                slice[0 .. @sizeOf(class.ElfN().Shdr) * (1 + elf.shdrs.items.len)],
            ));
            const shdr_ptr = &shdr_slice[@backingInt(shndx)];
            return @unionInit(ShdrPtr, @tagName(class), shdr_ptr);
        },
    }
}

const SymPtr = union(std.elf.CLASS) {
    NONE: noreturn,
    @"32": *std.elf.Elf32.Sym,
    @"64": *std.elf.Elf64.Sym,
};
/// This function is marked as `inline` because performance measurements (specifically, using this
/// linker to link the Zig compiler against a static build of LLVM 23) show a measurable performance
/// improvement from doing so---it seems that this is one of the hottest functions in this linker!
inline fn symPtr(elf: *const Elf, index: Symbol.Index) SymPtr {
    const raw_slice = Section.Index.symtab.node(elf).slice(&elf.mf);
    // Avoid calling `shdrPtr` here: this function is extremely hot, so having to locate the shdr
    // actually noticably affects performance!
    switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| {
            const size = elf.symtab.items.len * @sizeOf(class.ElfN().Sym);
            const slice: []class.ElfN().Sym = @ptrCast(@alignCast(raw_slice[0..@intCast(size)]));
            return @unionInit(SymPtr, @tagName(class), &slice[@backingInt(index)]);
        },
    }
}
fn dynsymPtr(elf: *const Elf, index: u32) SymPtr {
    const raw_slice = elf.shndx.dynsym.node(elf).slice(&elf.mf);
    switch (elf.shdrPtr(elf.shndx.dynsym)) {
        inline else => |shdr, class| {
            const size = elf.targetLoad(&shdr.size);
            const slice: []class.ElfN().Sym = @ptrCast(@alignCast(raw_slice[0..@intCast(size)]));
            return @unionInit(SymPtr, @tagName(class), &slice[index]);
        },
    }
}

fn versymSlice(elf: *const Elf) []std.elf.Versym {
    const raw_slice = elf.shndx.gnu_version.node(elf).slice(&elf.mf);
    const size = elf.shndx.gnu_version.size(elf);
    return @ptrCast(@alignCast(raw_slice[0..@intCast(size)]));
}

/// Although `.gnu.version_d` (the `SHT.VERDEF` section) can have essentially any layout, we always
/// organize it as an array of contiguous entries where each entry is a single `std.elf.Verdef` with
/// a single `std.elf.Verdaux`. This type represents a single such entry; the section contents is
/// then effectively an array of these.
const VerdefEntry = extern struct {
    def: std.elf.Verdef,
    aux: std.elf.Verdaux,
};
fn verdefSlice(elf: *const Elf) []VerdefEntry {
    const raw_slice = elf.shndx.gnu_version_d.node(elf).slice(&elf.mf);
    const size = elf.shndx.gnu_version_d.size(elf);
    return @ptrCast(@alignCast(raw_slice[0..@intCast(size)]));
}

const VerneedEntry = extern union {
    verneed: std.elf.Verneed,
    vernaux: std.elf.Vernaux,
    comptime {
        assert(@sizeOf(std.elf.Verneed) == @sizeOf(std.elf.Vernaux));
    }
};
fn verneedSlice(elf: *const Elf) []VerneedEntry {
    const raw_slice = elf.shndx.gnu_version_r.node(elf).slice(&elf.mf);
    const size = elf.shndx.gnu_version_r.size(elf);
    return @ptrCast(@alignCast(raw_slice[0..@intCast(size)]));
}

fn navType(elf: *const Elf, nav_resolved: InternPool.Nav.Resolved) std.elf.STT {
    const comp = elf.base.comp;
    const any_non_single_threaded = comp.config.any_non_single_threaded;
    return if (any_non_single_threaded and nav_resolved.@"threadlocal")
        .TLS
    else if (comp.zcu.?.intern_pool.isFunctionType(nav_resolved.type))
        .FUNC
    else
        .OBJECT;
}
fn isBssName(name: []const u8) bool {
    for ([_][]const u8{ ".bss", ".tbss" }) |start| {
        const rest = std.mem.cutPrefix(u8, name, start) orelse continue;
        if (rest.len == 0 or rest[0] == '.') return true;
    }
    return false;
}
fn mapInputSection(elf: *Elf, opts: struct {
    name: []const u8,
    flags: std.elf.SHF,
    entsize: std.elf.Xword,
    /// Must be one of:
    /// * `.PROGBITS`
    /// * `.NOBITS`
    /// * `.X86_64_UNWIND`
    /// * `.INIT_ARRAY`
    /// * `.FINI_ARRAY`
    /// * `.PREINIT_ARRAY`
    type: std.elf.SHT,
}) (Error || error{
    UnsupportedSectionFlags,
    TlsSectionUnavailable,
    StripSection,
    SectionFlagsConflict,
    SectionTypeConflict,
    UnsupportedNobitsSection,
})!Section.Index {
    const gpa = elf.base.comp.gpa;
    if (opts.flags.INFO_LINK or
        opts.flags.LINK_ORDER or
        opts.flags.OS_NONCONFORMING or
        (opts.flags.EXECINSTR and opts.flags.WRITE) or
        (opts.flags.EXECINSTR and opts.flags.TLS))
    {
        return error.UnsupportedSectionFlags;
    }
    if (opts.flags.TLS and elf.ni.tls == .none) {
        assert(!elf.base.comp.config.any_non_single_threaded);
        return error.TlsSectionUnavailable;
    }

    // The units of our own code have begun, and there is no place in between for others.
    const strip_debug = elf.after_prelink and elf.shndx.debug_info != .UNDEF;
    if ((elf.base.comp.config.debug_format == .strip or strip_debug) and
        opts.type == .PROGBITS and
        std.mem.startsWith(u8, opts.name, ".debug_") and
        !opts.flags.ALLOC)
    {
        return error.StripSection;
    }

    if (!elf.base.comp.config.any_unwind_tables and
        (opts.type == .PROGBITS or opts.type == std.elf.SHT.X86_64_UNWIND) and
        std.mem.eql(u8, opts.name, ".eh_frame"))
    {
        return error.StripSection;
    }

    const existing_shndx: Section.Index = existing: {
        const name: []const u8 = switch (elf.ehdrType()) {
            .REL => opts.name,
            .EXEC, .DYN => switch (opts.type) {
                else => unreachable,
                .PROGBITS, .NOBITS, .X86_64_UNWIND => name: {
                    if (std.mem.startsWith(u8, opts.name, ".text.")) break :name ".text";
                    if (std.mem.startsWith(u8, opts.name, ".rodata.")) break :name ".rodata";
                    if (std.mem.startsWith(u8, opts.name, ".data.rel.ro.")) break :name ".data.rel.ro";
                    if (std.mem.startsWith(u8, opts.name, ".data.")) break :name ".data";
                    if (std.mem.startsWith(u8, opts.name, ".tdata.")) break :name ".tdata";
                    if (std.mem.startsWith(u8, opts.name, ".gcc_except_table.")) break :name ".gcc_except_table";
                    if (std.mem.startsWith(u8, opts.name, ".ARM.exidx.")) break :name ".ARM.exidx";
                    if (std.mem.startsWith(u8, opts.name, ".ARM.extab.")) break :name ".ARM.extab";
                    if (std.mem.eql(u8, opts.name, ".bss")) break :name ".bss";
                    if (std.mem.startsWith(u8, opts.name, ".bss.")) break :name ".bss";
                    if (std.mem.eql(u8, opts.name, ".tbss")) break :name ".tbss";
                    if (std.mem.startsWith(u8, opts.name, ".tbss.")) break :name ".tbss";
                    break :name opts.name;
                },
                .INIT_ARRAY => break :existing try elf.getOrCreateInitFiniArraySection(
                    &elf.shndx.init_array,
                    .INIT_ARRAY,
                    ".init_array",
                    "__init_array_start",
                    "__init_array_end",
                ),
                .FINI_ARRAY => break :existing try elf.getOrCreateInitFiniArraySection(
                    &elf.shndx.fini_array,
                    .FINI_ARRAY,
                    ".fini_array",
                    "__fini_array_start",
                    "__fini_array_end",
                ),
                .PREINIT_ARRAY => break :existing try elf.getOrCreateInitFiniArraySection(
                    &elf.shndx.preinit_array,
                    .PREINIT_ARRAY,
                    ".preinit_array",
                    "__preinit_array_start",
                    "__preinit_array_end",
                ),
            },
        };
        const name_ref: Section.Merge.Entry.Ref(.shstrtab) = try .fromString(name, elf);
        const gop = try elf.section_by_name.getOrPut(gpa, name_ref);
        if (gop.found_existing) {
            break :existing @fromBackingInt(@intCast(gop.index + 1)); // +1 to account for SHN_UDNEF
        }
        errdefer assert(elf.section_by_name.pop().?.key == name_ref);
        const parent_node: MappedFile.Node.Index = parent: {
            if (!opts.flags.ALLOC) break :parent elf.ni.elf;
            if (opts.flags.EXECINSTR) break :parent elf.ni.text;
            if (opts.flags.TLS) break :parent elf.ni.tls.unwrap().?;
            if (opts.flags.WRITE) break :parent elf.ni.data;
            break :parent elf.ni.rodata;
        };
        assert(gop.index == elf.shdrs.items.len);
        return elf.addSection(parent_node, .{
            .name = name,
            .type = switch (opts.type) {
                else => unreachable,
                .PROGBITS => .NULL, // size is 0
                .NOBITS => switch (elf.ehdrType()) {
                    .REL => .NOBITS,
                    .EXEC, .DYN => return error.UnsupportedNobitsSection,
                },
                .X86_64_UNWIND,
                .INIT_ARRAY,
                .FINI_ARRAY,
                .PREINIT_ARRAY,
                => |t| t,
            },
            .flags = flags: {
                // We need to decompress the section for linking.
                var flags = opts.flags;
                flags.COMPRESSED = false;
                break :flags flags;
            },
            .entsize = switch (opts.type) {
                else => unreachable,
                .PROGBITS, .NOBITS, .X86_64_UNWIND => std.math.lossyCast(u32, opts.entsize),
                .INIT_ARRAY, .FINI_ARRAY, .PREINIT_ARRAY => elf.targetPtrSize(),
            },
            .addralign = switch (opts.type) {
                else => unreachable,
                .PROGBITS, .NOBITS, .X86_64_UNWIND => .@"1",
                .INIT_ARRAY, .FINI_ARRAY, .PREINIT_ARRAY => .fromByteUnits(elf.targetPtrSize()),
            },
            .node_tag = switch (opts.type) {
                else => unreachable,
                .PROGBITS, .X86_64_UNWIND, .INIT_ARRAY, .FINI_ARRAY, .PREINIT_ARRAY => .custom,
                .NOBITS => null,
            },
        });
    };
    switch (elf.shdrPtr(existing_shndx)) {
        inline else => |shdr| {
            // Validate that the input is compatible with this section
            const cur_flags = elf.targetLoad(&shdr.flags).shf;
            if (cur_flags.EXECINSTR != opts.flags.EXECINSTR or
                cur_flags.WRITE != opts.flags.WRITE or
                cur_flags.TLS != opts.flags.TLS)
            {
                return error.SectionFlagsConflict;
            }

            const existing_type = elf.targetLoad(&shdr.type);

            switch (opts.type) {
                else => unreachable,
                .PROGBITS, .X86_64_UNWIND => switch (existing_type) {
                    .NULL, .PROGBITS, .X86_64_UNWIND, .NOTE => {},
                    else => return error.SectionTypeConflict,
                },
                .NOBITS,
                .INIT_ARRAY,
                .FINI_ARRAY,
                .PREINIT_ARRAY,
                => |t| if (existing_type != t) return error.SectionTypeConflict,
            }

            // All okay, combine the section flags
            elf.targetStore(&shdr.flags, .{ .shf = .{
                .EXECINSTR = cur_flags.EXECINSTR,
                .WRITE = cur_flags.WRITE,
                .TLS = cur_flags.TLS,
                .ALLOC = cur_flags.ALLOC or opts.flags.ALLOC,
                .STRINGS = cur_flags.STRINGS and opts.flags.STRINGS,
                .MERGE = cur_flags.MERGE and opts.flags.MERGE,
            } });
        },
    }
    return existing_shndx;
}
fn navMapIndex(elf: *Elf, zcu: *Zcu, nav_index: InternPool.Nav.Index) Error!Node.NavMapIndex {
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);

    try elf.nodes.ensureUnusedCapacity(gpa, 3); // shndx_ni, parent_ni, node
    try elf.navs.ensureUnusedCapacity(gpa, 1);

    const nav_gop = elf.navs.getOrPutAssumeCapacity(nav_index);
    const nmi: Node.NavMapIndex = @fromBackingInt(@intCast(nav_gop.index));
    if (!nav_gop.found_existing) {
        const is_code = ip.isFunctionType(nav.resolved.?.type);
        const shndx: Section.Index = section: {
            if (nav.resolved.?.@"linksection".toSlice(ip)) |@"linksection"| {
                if (elf.mapInputSection(.{
                    .name = @"linksection",
                    .flags = .{
                        .ALLOC = true,
                        .EXECINSTR = is_code,
                        .WRITE = !nav.resolved.?.@"const",
                        .TLS = elf.base.comp.config.any_non_single_threaded and
                            nav.resolved.?.@"threadlocal",
                    },
                    .entsize = 0,
                    .type = .PROGBITS,
                })) |shndx| {
                    break :section shndx;
                } else |err| switch (err) {
                    else => |e| return e,
                    error.StripSection,
                    error.TlsSectionUnavailable,
                    error.UnsupportedSectionFlags,
                    error.SectionTypeConflict,
                    error.SectionFlagsConflict,
                    error.UnsupportedNobitsSection,
                    => {}, // fall back to default behavior below

                }
            }
            // AVR: constants that stay in the program memory, by which 64 KB of it.
            const flash: ?[]const u8 = switch (nav.resolved.?.@"addrspace") {
                .flash => if (is_code) null else ".progmem.data",
                .flash1 => ".progmem1.data",
                .flash2 => ".progmem2.data",
                .flash3 => ".progmem3.data",
                .flash4 => ".progmem4.data",
                .flash5 => ".progmem5.data",
                else => null,
            };
            if (flash) |name| if (elf.mapInputSection(.{
                .name = name,
                .flags = .{ .ALLOC = true },
                .entsize = 0,
                .type = .PROGBITS,
            })) |shndx| {
                break :section shndx;
            } else |err| switch (err) {
                else => |e| return e,
                error.StripSection,
                error.TlsSectionUnavailable,
                error.UnsupportedSectionFlags,
                error.SectionTypeConflict,
                error.SectionFlagsConflict,
                error.UnsupportedNobitsSection,
                => return elf.base.comp.link_diags.fail("the section {q} holds something else than constants", .{name}),
            };
            if (elf.base.comp.config.any_non_single_threaded and nav.resolved.?.@"threadlocal") {
                break :section elf.shndx.tdata;
            } else if (!nav.resolved.?.@"const") {
                break :section .data;
            } else if (is_code) {
                break :section .text;
            } else {
                break :section .data_rel_ro; // TODO: it would be better to use `.rodata` if the NAV value doesn't have relocs
            }
        };
        const shndx_ni = shndx.node(elf);
        const alignment: Alignment = switch (Type.fromInterned(nav.resolved.?.type).zigTypeTag(zcu)) {
            .@"fn" => a: {
                const mod = zcu.navFileScope(nav_index).mod.?;
                const target = &mod.resolved_target.result;
                break :a .fromIp(switch (nav.resolved.?.@"align") {
                    else => |a| a.maxStrict(target_util.minFunctionAlignment(target)),
                    .none => switch (mod.optimize_mode) {
                        .debug, .safe, .fast => target_util.defaultFunctionAlignment(target),
                        .small => target_util.minFunctionAlignment(target),
                    }.maxStrict(Type.fromInterned(nav.resolved.?.type).abiAlignment(zcu)),
                });
            },
            else => elf.dataAlign(switch (nav.resolved.?.@"align") {
                .none => .fromIp(Type.fromInterned(nav.resolved.?.type).abiAlignment(zcu)),
                else => |a| .fromIp(a),
            }),
        };
        const parent_ni = if (is_code)
            try Zav.Range.getOrCreate(elf, shndx_ni, .compile_unit_ranges, alignment)
        else
            shndx_ni;
        try shndx.ensureAligned(elf, alignment);
        const node = elf.addNodeAssumeCapacity(try parent_ni.addFloatingChild(gpa, &elf.mf, .{
            .alignment = alignment,
            .moved = true, // as in `lazySymbolInner`
        }), .{ .nav = nmi });
        nav_gop.value_ptr.* = .{
            .first_symbol = .null,
            .first_reloc = .none,
        };
        _ = try elf.addLocalSymbol(.{
            .node = .wrap(node),
            .name = nav.fqn.toSlice(ip),
            .value = 0,
            .size = 0,
            .type = elf.navType(nav.resolved.?),
            .shndx = shndx,
        });
    }
    return nmi;
}

/// The alignment of a symbol for data. `larl` of s390x only forms even addresses, so that its ABI
/// aligns every symbol to at least 2 bytes.
fn dataAlign(elf: *const Elf, alignment: Alignment) Alignment {
    return if (elf.ehdrMachine() == .S390) alignment.max(.@"2") else alignment;
}
fn uavMapIndex(
    elf: *Elf,
    uav_val: InternPool.Index,
    uav_align: InternPool.Alignment,
) Error!Node.UavMapIndex {
    const gpa = elf.base.comp.gpa;
    const zcu = elf.base.comp.zcu.?;

    try elf.nodes.ensureUnusedCapacity(gpa, 1);
    try elf.uavs.ensureUnusedCapacity(gpa, 1);
    try elf.pending_uavs.ensureUnusedCapacity(gpa, 1);

    const abi_align = Value.fromInterned(uav_val).typeOf(zcu).abiAlignment(zcu);
    const resolved_align = elf.dataAlign(switch (uav_align) {
        .none => .fromIp(abi_align),
        else => |a| .fromIp(a.maxStrict(abi_align)),
    });

    const uav_gop = elf.uavs.getOrPutAssumeCapacity(uav_val);
    const umi: Node.UavMapIndex = @fromBackingInt(@intCast(uav_gop.index));
    if (!uav_gop.found_existing) {
        const shndx: Section.Index = .data_rel_ro; // TODO: it would be better to use `.rodata` if the UAV value doesn't have relocs
        try shndx.ensureAligned(elf, resolved_align);
        const node = elf.addNodeAssumeCapacity(try shndx.node(elf).addFloatingChild(gpa, &elf.mf, .{
            .moved = true, // see assert at end of `genUav`
            .alignment = resolved_align,
        }), .{ .uav = umi });
        var name_buf: [std.fmt.count("__anon_{d}", .{std.math.maxInt(u32)})]u8 = undefined;
        const name = std.mem.print(&name_buf, "__anon_{d}", .{umi}) catch unreachable;
        uav_gop.value_ptr.* = .{
            .first_symbol = .null,
            .first_reloc = .none,
        };
        _ = try elf.addLocalSymbol(.{
            .node = .wrap(node),
            .name = name,
            .value = 0,
            .size = 0,
            .type = .OBJECT,
            .shndx = shndx,
        });
        elf.const_prog_node.increaseEstimatedTotalItems(1);
        elf.pending_uavs.appendAssumeCapacity(umi);
    } else {
        const node = uav_gop.value_ptr.node(elf);
        const shndx = elf.getNodeShndx(node);
        try shndx.ensureAligned(elf, resolved_align);
        if (resolved_align.order(node.alignment(&elf.mf)).compare(.gt)) {
            try node.realign(gpa, &elf.mf, resolved_align);
        }
    }
    return umi;
}

/// Internal error set used by input parsing functions `loadObject`, `loadArchive`, `loadDso`.
const LoadParseInputError = Error || Io.File.SeekError || Io.Reader.Error;

/// Returns `error.BadMagic` if a DSO or static archive has an incorrect magic number, which
/// indicates to the frontend that the input could be a GNU ld script instead.
pub fn loadInput(elf: *Elf, input: link.Input) (link.Error || error{BadMagic})!void {
    const diags = &elf.base.comp.link_diags;
    elf.loadInputInner(input) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    try elf.updateSegmentLoadAddresses();
}
fn loadInputInner(elf: *Elf, input: link.Input) (Error || error{BadMagic})!void {
    const comp = elf.base.comp;
    const diags = &comp.link_diags;
    const io = comp.io;
    var buf: [4096]u8 = undefined;
    switch (input) {
        .object => |object| {
            var fr = object.file.reader(io, &buf);
            elf.loadObject(object.path, null, &fr, .{
                .offset = fr.logicalPos(),
                .size = fr.getSize() catch |err| switch (err) {
                    error.Canceled => |e| return e,
                    else => |e| return diags.fail(
                        "failed to stat \"{f}\": {t}",
                        .{ object.path.fmtEscapeString(), e },
                    ),
                },
            }) catch |err| switch (err) {
                else => |e| return e,
                error.EndOfStream => return diags.failParse(
                    object.path,
                    "unexpected eof",
                    .{},
                ),
                error.AccessDenied, error.Unexpected, error.Unseekable => |e| return diags.fail(
                    "failed to read \"{f}\": {t}",
                    .{ object.path.fmtEscapeString(), e },
                ),
                error.ReadFailed => switch (fr.err.?) {
                    error.Canceled => |e| return e,
                    else => |e| return diags.fail(
                        "failed to read \"{f}\": {t}",
                        .{ object.path.fmtEscapeString(), e },
                    ),
                },
            };
        },
        .archive => |archive| {
            var fr = archive.file.reader(io, &buf);
            elf.loadArchive(archive.path, archive.must_link, &fr) catch |err| switch (err) {
                else => |e| return e,
                error.EndOfStream => return diags.failParse(
                    archive.path,
                    "unexpected eof",
                    .{},
                ),
                error.AccessDenied, error.Unexpected, error.Unseekable => |e| return diags.fail(
                    "failed to read \"{f}\": {t}",
                    .{ archive.path.fmtEscapeString(), e },
                ),
                error.ReadFailed => switch (fr.err.?) {
                    error.Canceled => |e| return e,
                    else => |e| return diags.fail(
                        "failed to read \"{f}\": {t}",
                        .{ archive.path.fmtEscapeString(), e },
                    ),
                },
            };
        },
        .dso => |dso| {
            try elf.needed.ensureUnusedCapacity(elf.base.comp.gpa, 1);
            var fr = dso.file.reader(io, &buf);
            elf.loadDso(dso.path, dso.needed, dso.fallback_soname, &fr) catch |err| switch (err) {
                else => |e| return e,
                error.EndOfStream => return diags.failParse(dso.path, "unexpected eof", .{}),
                error.AccessDenied, error.Unexpected, error.Unseekable => |e| return diags.fail(
                    "failed to read {qf}: {t}",
                    .{ dso.path, e },
                ),
                error.ReadFailed => switch (fr.err.?) {
                    error.Canceled => |e| return e,
                    else => |e| return diags.fail("failed to read {qf}: {t}", .{ dso.path, e }),
                },
            };
        },
        .res => unreachable,
        .tbd => unreachable,
    }
    try elf.loadNeededMembers();
}
/// Links the members of static libraries that define what is still undefined.
fn loadNeededMembers(elf: *Elf) Error!void {
    for (elf.opts.wanted) |name| {
        if (elf.globalByName(.{ .name = name, .version = null })) |gsi| if (gsi.resolveAlias(elf).defined(elf)) continue;
        if (elf.archives.take(name)) |member| try elf.loadMember(member);
    }
    var progress = true;
    while (progress) {
        progress = false;
        var i: usize = 0;
        while (i < elf.unknown_globals.count()) {
            const gsi = elf.unknown_globals.keys()[i];
            const member = elf.archives.take(gsi.name(elf)) orelse {
                i += 1;
                continue;
            };
            // Changes the order of `unknown_globals`, so look at all of them again.
            try elf.loadMember(member);
            progress = true;
        }
    }
}
fn loadMember(elf: *Elf, member: Archives.Member) Error!void {
    const comp = elf.base.comp;
    const io = comp.io;
    const diags = &comp.link_diags;
    const path = member.path;
    const file = path.root_dir.handle.openFile(io, path.sub_path, .{}) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => |e| return diags.fail("failed to open input file \"{f}\": {t}", .{ path.fmtEscapeString(), e }),
    };
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var fr = file.reader(io, &buf);
    elf.loadMemberInner(member, &fr) catch |err| switch (err) {
        error.EndOfStream => return diags.failParse(path, "unexpected eof", .{}),
        error.AccessDenied, error.Unexpected, error.Unseekable => |e| return diags.fail(
            "failed to read \"{f}\": {t}",
            .{ path.fmtEscapeString(), e },
        ),
        error.ReadFailed => switch (fr.err.?) {
            error.Canceled => |e| return e,
            else => |e| return diags.fail("failed to read \"{f}\": {t}", .{ path.fmtEscapeString(), e }),
        },
        else => |e| return e,
    };
}
fn loadMemberInner(elf: *Elf, member: Archives.Member, fr: *Io.File.Reader) LoadParseInputError!void {
    try fr.seekTo(member.offset);
    try elf.loadObject(member.path, member.name, fr, .{ .offset = member.offset, .size = member.size });
}
fn loadArchive(elf: *Elf, path: std.Build.Cache.Path, must_link: bool, fr: *Io.File.Reader) (LoadParseInputError || error{BadMagic})!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}", .{path.fmtEscapeString()});

    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const r = &fr.interface;

    log.debug("loadArchive({f})", .{path.fmtEscapeString()});

    if (elf.ehdrType() == .REL) return; // this input does not affect the output artifact

    {
        const magic = r.take(std.elf.ARMAG.len) catch |err| switch (err) {
            error.ReadFailed => |e| return e,
            error.EndOfStream => return error.BadMagic,
        };
        if (!std.mem.eql(u8, magic, std.elf.ARMAG)) {
            return error.BadMagic;
        }
    }
    var strtab: Io.Writer.Allocating = .init(gpa);
    defer strtab.deinit();
    while (r.takeStruct(std.elf.ar_hdr, .native)) |header| {
        if (!std.mem.eql(u8, &header.ar_fmag, std.elf.ARFMAG))
            return diags.failParse(path, "bad file magic", .{});
        const offset = fr.logicalPos();
        const size = header.size() catch
            return diags.failParse(path, "bad member size", .{});
        if (std.mem.eql(u8, &header.ar_name, std.elf.STRNAME)) {
            strtab.clearRetainingCapacity();
            try strtab.ensureTotalCapacityPrecise(size);
            r.streamExact(&strtab.writer, size) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return error.OutOfMemory,
            };
            continue;
        }
        load_object: {
            if (std.mem.eql(u8, &header.ar_name, std.elf.SYMNAME) or
                std.mem.eql(u8, &header.ar_name, std.elf.SYM64NAME) or
                std.mem.eql(u8, &header.ar_name, std.elf.SYMDEFNAME) or
                std.mem.eql(u8, &header.ar_name, std.elf.SYMDEFSORTEDNAME))
            {
                break :load_object;
            }
            const member = header.name() orelse (member: {
                const strtab_offset = (header.nameOffset() catch |err| switch (err) {
                    error.Overflow => break :member error.Overflow,
                    error.InvalidCharacter => break :load_object,
                }) orelse break :load_object;
                const strtab_written = strtab.written();
                if (strtab_offset > strtab_written.len) break :member error.Overflow;
                const member = std.mem.sliceTo(strtab_written[strtab_offset..], '\n');
                break :member if (std.mem.endsWith(u8, member, "/"))
                    member[0 .. member.len - "/".len]
                else
                    member;
            } catch |err| switch (err) {
                error.Overflow => return diags.failParse(path, "bad member name offset", .{}),
            });
            if (must_link) {
                try elf.loadObject(path, member, fr, .{ .offset = offset, .size = size });
                break :load_object;
            }
            switch (elf.identClass()) {
                .NONE, _ => unreachable,
                inline else => |class| elf.archives.add(
                    gpa,
                    class.ElfN(),
                    elf.targetEndian(),
                    path,
                    member,
                    fr,
                    offset,
                    size,
                ) catch |err| switch (err) {
                    error.BadMember => return diags.failParse(path, "member {q} is not a valid object file", .{member}),
                    else => |e| return e,
                },
            }
        }
        try fr.seekTo(std.mem.alignForward(u64, offset + size, 2));
    } else |err| switch (err) {
        else => |e| return e,
        error.EndOfStream => if (!fr.atEnd()) return error.EndOfStream,
    }
}
fn fmtMemberString(member: ?[]const u8) std.fmt.Alt(?[]const u8, memberStringEscape) {
    return .{ .data = member };
}
fn memberStringEscape(member: ?[]const u8, w: *Io.Writer) Io.Writer.Error!void {
    try w.print("({f})", .{std.sig.fmtString(member orelse return)});
}
fn loadObject(
    elf: *Elf,
    path: std.Build.Cache.Path,
    member: ?[]const u8,
    fr: *Io.File.Reader,
    fl: MappedFile.Node.FileLocation,
) LoadParseInputError!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}{f}", .{ path.fmtEscapeString(), fmtMemberString(member) });

    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const r = &fr.interface;

    const ii: Input.Index = @fromBackingInt(@intCast(elf.inputs.items.len));
    log.debug("loadObject({f}{f})", .{ path.fmtEscapeString(), fmtMemberString(member) });
    elf.checkInputIdent(path, r) catch |err| switch (err) {
        else => |e| return e,
        error.BadMagic => return diags.failParse(path, "bad ELF magic", .{}),
    };

    const input = try elf.inputs.addOne(gpa);
    input.* = .{
        .path = path,
        .member = if (member) |m| try gpa.dupe(u8, m) else null,
        .extra = undefined,
    };
    if (elf.archive) |*archive| {
        // We're creating a static library, so just add this input as an archive member.
        assert(member == null); // don't try to put static library members into other static libraries

        const first_member_oni = archive.header_ni.next(&elf.mf);

        if (first_member_oni.unwrap()) |first_member_ni| switch (elf.getNode(first_member_ni)) {
            .archive_input_member, .archive_elf_member_header => {},
            .elf => unreachable, // always preceded by `.archive_elf_member_header`
            else => unreachable, // never a child of `.archive`
        };

        try elf.nodes.ensureUnusedCapacity(gpa, 1);
        const new_member_ni = elf.addNodeAssumeCapacity(
            try archive.ni.addFooterChildBefore(gpa, &elf.mf, first_member_oni, .{
                .size = Alignment.@"2".forward(@sizeOf(std.elf.ar_hdr) + fl.size),
                .alignment = .@"2",
            }),
            .{ .archive_input_member = ii },
        );
        input.extra = .{ .node = new_member_ni };
        elf.input_prog_node.increaseEstimatedTotalItems(1);

        // The contents of the input will be written to the file by an idle task (`flushInput`), but
        // we do need to write the input's archive member header (`ar_hdr`) now, for two reasons:
        //
        // * If the input file has a long name, we need to add it to the archive member name string
        //   table, which must happen deterministically (i.e. not in an idle task).
        //
        // * `flushInput` needs to know the actual file size (before padding to the alignment).
        const member_ar_hdr: *std.elf.ar_hdr = @ptrCast(
            new_member_ni.slice(&elf.mf)[0..@sizeOf(std.elf.ar_hdr)],
        );
        member_ar_hdr.* = .{
            .ar_name = undefined, // populated below
            .ar_date = "0           ".*,
            .ar_uid = "0     ".*,
            .ar_gid = "0     ".*,
            .ar_mode = "644     ".*,
            .ar_size = undefined, // populated below
            .ar_fmag = std.elf.ARFMAG.*,
        };

        if (std.mem.print(&member_ar_hdr.ar_size, "{d}", .{fl.size})) |size_str| {
            @memset(member_ar_hdr.ar_size[size_str.len..], ' ');
        } else |err| switch (err) {
            error.NoSpaceLeft => return diags.failParse(
                path,
                "file size of {Bi} exceeds maximum size of archive member",
                .{fl.size},
            ),
        }

        const member_name = std.fs.path.basename(path.sub_path);
        // After this call returns, `member_ar_hdr` is invalidated.
        try elf.populateArchiveMemberName(member_ar_hdr, member_name);

        // Since we are not emitting the archive symbol table (yet?) we do not need to parse
        // the symbols in this input.
        return;
    }

    elf.input_pending_index += 1;
    input.extra = .{ .file_symbol = try elf.addLocalSymbol(.{
        .node = .none,
        .name = std.fs.path.stem(member orelse path.sub_path),
        .value = 0,
        .size = 0,
        .type = .FILE,
        .shndx = .ABS,
    }) };

    var input_has_bss = false;
    var input_has_tbss = false;
    const target_endian = elf.targetEndian();
    switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| {
            const ElfN = class.ElfN();
            const ehdr = try r.peekStruct(ElfN.Ehdr, target_endian);

            if (ehdr.type != .REL) return diags.failParse(path, "unsupported object type", .{});
            if (ehdr.machine != elf.ehdrMachine().toElf() and !(ehdr.machine == .SPARC32PLUS and elf.ehdrMachine() == .SPARC and sparcPlus(elf.base.comp)))
                return diags.failParse(path, "bad machine", .{});
            if (ehdr.shoff == 0) return diags.failParse(path, "missing section headers", .{});
            try fr.seekTo(fl.offset + ehdr.shoff);
            const shnum = std.math.cast(usize, switch (ehdr.shnum) {
                0 => shnum: {
                    if (ehdr.shoff + @sizeOf(ElfN.Shdr) > fl.size) return error.EndOfStream;
                    const null_shdr = try r.peekStruct(ElfN.Shdr, target_endian);
                    break :shnum null_shdr.size;
                },
                1...std.elf.SHN_LORESERVE - 1 => |shnum| shnum,
                std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE => return,
            }) orelse return error.OutOfMemory;
            if (shnum <= 1) return;
            if (ehdr.shoff + @as(u64, ehdr.shentsize) * @as(u64, shnum) > fl.size)
                return error.EndOfStream;
            if (ehdr.shentsize < @sizeOf(ElfN.Shdr))
                return diags.failParse(path, "unsupported shentsize", .{});

            const OffsetMap = struct {
                entries: []const Entry,
                const Entry = struct { input_offset: u32, output_offset: Section.Merge.Entry };
                const FindEntryContext = struct {
                    input_offset: u32,
                    fn order(lhs: @This(), rhs: Entry) std.math.Order {
                        return std.math.order(lhs.input_offset, rhs.input_offset);
                    }
                };
                fn get(map: @This(), input_offset: u64) u64 {
                    const entry_index = std.sort.upperBound(Entry, map.entries, FindEntryContext{
                        .input_offset = std.math.lossyCast(u32, input_offset),
                    }, FindEntryContext.order) - 1; // safe because index 0 is at offset 0 so never >rhs
                    const entry = &map.entries[entry_index];
                    return input_offset - entry.input_offset + @backingInt(entry.output_offset);
                }
            };
            const InputSection = struct {
                shdr: ElfN.Shdr,
                /// In a COMDAT group that another input has brought already.
                discarded: bool = false,
                placement: union(enum) {
                    none,
                    progbits: Input.Section.Index,
                    merge: struct {
                        index: Section.Merge.Index,
                        map: OffsetMap,
                    },
                    nobits: struct {
                        shndx: Section.Index,
                        offset: u64,
                    },
                },
            };
            const sections = try gpa.alloc(InputSection, shnum);
            defer {
                for (sections) |section| switch (section.placement) {
                    else => {},
                    .merge => |merge| gpa.free(merge.map.entries),
                };
                gpa.free(sections);
            }

            for (sections) |*section| {
                section.* = .{
                    .shdr = try r.peekStruct(ElfN.Shdr, target_endian),
                    .placement = .none,
                };
                try r.discardAll(ehdr.shentsize);
                switch (section.shdr.type) {
                    .NULL, .NOBITS => {},
                    else => if (section.shdr.offset + section.shdr.size > fl.size)
                        return diags.failParse(path, "bad section location", .{}),
                }
            }
            const shstrtab = shstrtab: {
                const shstrndx = switch (ehdr.shstrndx) {
                    std.elf.SHN_UNDEF,
                    std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE - 1,
                    => return diags.failParse(path, "missing section names", .{}),
                    std.elf.SHN_UNDEF + 1...std.elf.SHN_LORESERVE - 1 => |shndx| shndx,
                    std.elf.SHN_XINDEX => sections[0].shdr.link,
                };
                if (shstrndx >= shnum) return diags.failParse(path, "missing section names", .{});
                const shdr = &sections[shstrndx].shdr;
                if (shdr.type != .STRTAB) return diags.failParse(path, "invalid shstrtab type", .{});
                const shstrtab = try gpa.alloc(u8, @intCast(shdr.size));
                errdefer gpa.free(shstrtab);
                try fr.seekTo(fl.offset + shdr.offset);
                try r.readSliceAll(shstrtab);
                break :shstrtab shstrtab;
            };
            defer gpa.free(shstrtab);

            try elf.nodes.ensureUnusedCapacity(gpa, shnum - 1);
            try elf.input_sections.ensureUnusedCapacity(gpa, shnum - 1);

            for (sections[1..]) |*group| {
                if (group.shdr.type != .GROUP) continue;
                const word_count = group.shdr.size / @sizeOf(u32);
                if (word_count == 0) continue;
                const words = words: {
                    try fr.seekTo(fl.offset + group.shdr.offset);
                    break :words try r.readSliceEndianAlloc(gpa, u32, @intCast(word_count), target_endian);
                };
                defer gpa.free(words);
                if (words[0] & std.elf.GRP_COMDAT == 0) continue;

                if (group.shdr.link >= shnum or sections[group.shdr.link].shdr.type != .SYMTAB)
                    return diags.failParse(path, "a section group has no symbol table", .{});
                const symtab = &sections[group.shdr.link].shdr;
                if (symtab.entsize < @sizeOf(ElfN.Sym) or group.shdr.info >= symtab.size / symtab.entsize or symtab.link >= shnum)
                    return diags.failParse(path, "a section group has an invalid signature", .{});
                try fr.seekTo(fl.offset + symtab.offset + @as(u64, symtab.entsize) * group.shdr.info);
                const signature_sym = try r.peekStruct(ElfN.Sym, target_endian);
                const signature = signature: {
                    // Some assemblers name the group after a section.
                    if (signature_sym.info.type == .SECTION) {
                        if (signature_sym.shndx >= shnum or sections[signature_sym.shndx].shdr.name >= shstrtab.len)
                            return diags.failParse(path, "a section group has an invalid signature", .{});
                        break :signature try gpa.dupe(u8, std.mem.sliceTo(shstrtab[sections[signature_sym.shndx].shdr.name..], 0));
                    }
                    const strtab = &sections[symtab.link].shdr;
                    if (signature_sym.name >= strtab.size)
                        return diags.failParse(path, "a section group has an invalid signature", .{});
                    try fr.seekTo(fl.offset + strtab.offset + signature_sym.name);
                    var signature: Io.Writer.Allocating = .init(gpa);
                    defer signature.deinit();
                    _ = r.streamDelimiterLimit(&signature.writer, 0, .limited64(strtab.size - signature_sym.name)) catch |err| switch (err) {
                        error.WriteFailed => return error.OutOfMemory,
                        error.ReadFailed => |e| return e,
                        error.StreamTooLong => return diags.failParse(path, "a section group has an invalid signature", .{}),
                    };
                    break :signature try signature.toOwnedSlice();
                };
                defer gpa.free(signature);
                if (try elf.archives.addGroup(gpa, signature)) continue;
                for (words[1..]) |shndx| {
                    if (shndx == 0 or shndx >= shnum) return diags.failParse(path, "a section group has an invalid member", .{});
                    sections[shndx].discarded = true;
                }
            }

            {
                const sections_trace = tracy.traceNamed(@src(), "scan input sections");
                defer sections_trace.end();

                for (sections[1..]) |*section| {
                    if (section.shdr.name >= shstrtab.len) continue;
                    const name = std.mem.sliceTo(shstrtab[section.shdr.name..], 0);

                    // The unwinder's index, and what the object needs of the processor
                    // (`SHT.X86_64_UNWIND` has the same number as the former).
                    if (elf.ehdrMachine() == .ARM) {
                        if (section.shdr.type == std.elf.SHT.ARM_ATTRIBUTES) continue;
                        const index = section.shdr.type == std.elf.SHT.ARM_EXIDX;
                        if (index or std.mem.startsWith(u8, name, ".ARM.extab")) {
                            if (!elf.arm_unwinds) continue;
                            if (index) {
                                section.shdr.type = .PROGBITS;
                                section.shdr.flags.shf.LINK_ORDER = false;
                                // Keeps its pairs of words in step where there is room between two of them.
                                section.shdr.addralign = 8;
                            }
                        }
                    }
                    if (elf.ehdrMachine() == .MIPS) switch (section.shdr.type) {
                        .MIPS_REGINFO, .MIPS_OPTIONS, .MIPS_ABIFLAGS => continue,
                        .MIPS_DWARF => section.shdr.type = .PROGBITS,
                        else => if (std.mem.eql(u8, name, ".pdr") or std.mem.eql(u8, name, ".gnu.attributes")) continue,
                    };

                    if (section.discarded) continue;
                    // `crtend.o` ends the table, but there can be more of it.
                    if (elf.ehdrType() != .REL and section.shdr.size == 4 and std.mem.eql(u8, name, ".eh_frame")) continue;
                    if (section.shdr.type == .NOTE) {
                        // A promise about the whole program (`.note.gnu.property`) that nobody
                        // checked for all inputs, and the ID of another link, are left out.
                        if (std.mem.startsWith(u8, name, ".note.gnu.")) continue;
                        // `finishPhdrs` changes it back.
                        section.shdr.type = .PROGBITS;
                    }

                    switch (section.shdr.type) {
                        .NULL,
                        .REL,
                        .RELA,
                        .STRTAB,
                        .SYMTAB,
                        .SYMTAB_SHNDX,
                        => continue, // special section, handled elsewhere

                        .HASH,
                        .DYNAMIC,
                        .SHLIB,
                        .DYNSYM,
                        .RELR,
                        .GNU_HASH,
                        .GNU_VERDEF,
                        .GNU_VERNEED,
                        .GNU_VERSYM,
                        => |sht| return diags.failParse(
                            path,
                            "section {q} has type SHT.{s} which is illegal in relocatables",
                            .{ name, std.enums.tagName(std.elf.SHT, sht) orelse switch (sht) {
                                .GNU_HASH => "GNU_HASH",
                                .GNU_VERDEF => "GNU_VERDEF",
                                .GNU_VERNEED => "GNU_VERNEED",
                                .GNU_VERSYM => "GNU_VERSYM",
                                else => unreachable,
                            } },
                        ),

                        else => |sht| return diags.failParse(
                            path,
                            "section {q} has unknown type '0x{x}'",
                            .{ name, sht },
                        ),

                        .GROUP, // handled above
                        .LLVM_ADDRSIG,
                        .LLVM_DEPENDENT_LIBRARIES,
                        .GNU_SFRAME,
                        => continue, // TODO

                        .PROGBITS,
                        .NOBITS,
                        .X86_64_UNWIND,
                        .INIT_ARRAY,
                        .FINI_ARRAY,
                        .PREINIT_ARRAY,
                        => {},
                    }

                    const section_trace = tracy.traceNamed(@src(), "input section");
                    defer section_trace.end();
                    section_trace.addText(name);

                    // Only `.bss` and `.tbss` take no space in the file: others can be anywhere, for
                    // example between constants (`.openbsd.mutable`).
                    const is_zero = section.shdr.type == .NOBITS and elf.ehdrType() != .REL and !isBssName(name);
                    if (is_zero) section.shdr.type = .PROGBITS;

                    const shndx = elf.mapInputSection(.{
                        .name = name,
                        .flags = section.shdr.flags.shf,
                        .entsize = section.shdr.entsize,
                        .type = section.shdr.type,
                    }) catch |err| switch (err) {
                        else => |e| return e,
                        error.StripSection => continue,
                        error.TlsSectionUnavailable => switch (section.shdr.size) {
                            0 => continue,
                            else => return diags.failParse(
                                path,
                                "thread-local storage section {q} is incompatible with -fsingle-threaded",
                                .{name},
                            ),
                        },
                        error.UnsupportedSectionFlags => return diags.failParse(
                            path,
                            "unsupported flags for section {q}",
                            .{name},
                        ),
                        error.SectionTypeConflict => return diags.failParse(
                            path,
                            "type of section {q} conflicts with other inputs",
                            .{name},
                        ),
                        error.SectionFlagsConflict => return diags.failParse(
                            path,
                            "flags of section {q} conflict with other inputs",
                            .{name},
                        ),
                        error.UnsupportedNobitsSection => return diags.failParse(
                            path,
                            "unsupported section type SHT.NOBITS for non-bss section {q}",
                            .{name},
                        ),
                    };

                    if (section.shdr.flags.shf.COMPRESSED) {
                        // SHF_COMPRESSED is only allowed on non-alloc sections.
                        if (section.shdr.flags.shf.ALLOC) return diags.failParse(
                            path,
                            "section {q} has conflicting flags SHF_ALLOC and SHF_COMPRESSED",
                            .{name},
                        );
                        if (section.shdr.type != .PROGBITS) return diags.failParse(
                            path,
                            "section {q} has flag SHF_COMPRESSED but is not SHT.PROGBITS",
                            .{name},
                        );
                    }

                    switch (section.shdr.type) {
                        else => unreachable, // handled above

                        .NOBITS => {
                            _ = try elf.section_first_target_reloc.getOrPutValue(gpa, shndx, .none);
                            section.placement = .{ .nobits = .{
                                .shndx = shndx,
                                .offset = try elf.allocNobitsSpace(
                                    shndx,
                                    .fromByteUnits(std.math.ceilPowerOfTwoAssert(
                                        u64,
                                        @max(section.shdr.addralign, 1),
                                    )),
                                    section.shdr.size,
                                ),
                            } };
                            if (shndx == elf.shndx.bss) {
                                input_has_bss = true;
                            } else if (shndx == elf.shndx.tbss) {
                                input_has_tbss = true;
                            } else {
                                assert(elf.ehdrType() == .REL);
                            }
                        },
                        .PROGBITS, .X86_64_UNWIND => {
                            const opts: struct {
                                compression: Input.Section.Compression,
                                addralign: u64,
                                offset: u64,
                                input_size: u64,
                                output_size: u64,
                            } = switch (section.shdr.flags.shf.COMPRESSED) {
                                false => .{
                                    .compression = .none,
                                    .addralign = section.shdr.addralign,
                                    .offset = section.shdr.offset,
                                    .input_size = if (is_zero) 0 else section.shdr.size,
                                    .output_size = section.shdr.size,
                                },
                                true => opts: {
                                    try fr.seekTo(fl.offset + section.shdr.offset);
                                    const chdr = try r.peekStruct(ElfN.Chdr, target_endian);
                                    break :opts .{
                                        .compression = switch (chdr.type) {
                                            .ZLIB => .zlib,
                                            .ZSTD => .zstd,
                                            else => return diags.failParse(
                                                path,
                                                "unsupported compression type for section `{s}`",
                                                .{name},
                                            ),
                                        },
                                        .addralign = chdr.addralign,
                                        .offset = section.shdr.offset + @sizeOf(ElfN.Chdr),
                                        .input_size = section.shdr.size - @sizeOf(ElfN.Chdr),
                                        .output_size = chdr.size,
                                    };
                                },
                            };
                            const need_align: Alignment = .fromByteUnits(
                                std.math.ceilPowerOfTwoAssert(u64, @max(opts.addralign, 1)),
                            );
                            try shndx.ensureAligned(elf, need_align);

                            if (merge_key: {
                                if (!section.shdr.flags.shf.MERGE) break :merge_key null;
                                if (Section.Merge.Key.get(
                                    section.shdr.entsize,
                                    if (section.shdr.flags.shf.STRINGS) .str else .cst,
                                )) |merge_key| break :merge_key merge_key;
                                section.shdr.flags.shf.MERGE = false;
                                section.shdr.entsize = 0;
                                break :merge_key null;
                            }) |merge_key| {
                                var w: Io.Writer =
                                    .fixed(try gpa.alloc(u8, @intCast(opts.output_size)));
                                defer gpa.free(w.buffer);
                                try fr.seekTo(fl.offset + opts.offset);
                                Input.Section.stream(
                                    elf,
                                    input,
                                    opts.compression,
                                    fr,
                                    opts.input_size,
                                    shndx,
                                    &w,
                                    opts.output_size,
                                ) catch |err| switch (err) {
                                    else => |e| return e,
                                    error.WriteFailed => unreachable,
                                };

                                try elf.merge_sections.ensureUnusedCapacity(gpa, 1);
                                const msi = try Section.Merge.getOrCreateAssumeCapacity(
                                    shndx,
                                    merge_key,
                                    need_align,
                                    elf,
                                );

                                var offset_map: std.ArrayList(OffsetMap.Entry) = .empty;
                                defer offset_map.deinit(gpa);

                                const entry_size = merge_key.entrySize();
                                var offset: u32 = 0;
                                while (offset + entry_size <= w.buffer.len) {
                                    const entry_align = need_align.offset(offset);
                                    const entry = switch (merge_key.kind) {
                                        .cst => w.buffer[offset..][0..entry_size],
                                        .str => entry: {
                                            var end = offset;
                                            while (end + entry_size <= w.buffer.len) : ({
                                                end += entry_size;
                                            }) if (std.mem.allEqual(
                                                u8,
                                                w.buffer[end..][0..entry_size],
                                                0,
                                            )) break;
                                            break :entry w.buffer[offset..end];
                                        },
                                    };
                                    try msi.ensureAdditionalCapacity(entry_align, entry.len, elf);
                                    try offset_map.append(gpa, .{
                                        .input_offset = offset,
                                        .output_offset = msi.getOrPutEntryAssumeCapacity(
                                            entry_align,
                                            entry,
                                            elf,
                                        ),
                                    });
                                    offset += @intCast(entry.len + switch (merge_key.kind) {
                                        .cst => 0,
                                        .str => entry_size,
                                    });
                                }

                                section.placement = .{ .merge = .{
                                    .index = msi,
                                    .map = .{ .entries = try offset_map.toOwnedSlice(gpa) },
                                } };
                                continue;
                            }

                            // For well-known sections, we know that it's fine to have e.g. random
                            // padding, so there's no need to make the sections fixed. For custom
                            // sections, however, we do want fixed nodes to avoid padding.
                            const shndx_ni = shndx.node(elf);
                            const section_node_tag: Section.NodeTag = switch (elf.getNode(shndx_ni)) {
                                else => unreachable,
                                .well_known_section => .well_known,
                                .custom_section => .custom,
                            };

                            const last_header: MappedFile.Node.Index.Optional = switch (section_node_tag) {
                                .well_known => .none,
                                .custom => last: {
                                    var node_it = shndx_ni.last(&elf.mf);
                                    break :last while (node_it.unwrap()) |ni| : (node_it = ni.prev(&elf.mf)) {
                                        if (ni.position(&elf.mf) == .header) break .wrap(ni);
                                    } else .none;
                                },
                            };
                            // Nodes with a fixed order are next to each other whatever their
                            // alignment is, so the one before makes room.
                            if (last_header.unwrap()) |last_ni| if (elf.getNode(last_ni) == .input_section) {
                                const last_offset, const last_size = last_ni.location(&elf.mf).resolve(&elf.mf);
                                const end = last_offset + last_size;
                                if (!need_align.check(end)) try last_ni.resizeLeaf(gpa, &elf.mf, need_align.forward(end) - last_offset);
                            };
                            const add_node_opts: MappedFile.Node.AddOptions = .{
                                .size = need_align.forward(opts.output_size),
                                .alignment = need_align,
                                .moved = true, // see assert at end of `Input.Section.flush`
                            };
                            const isi: Input.Section.Index = @fromBackingInt(@intCast(
                                elf.input_sections.items.len,
                            ));
                            const ni = elf.addNodeAssumeCapacity(
                                switch (section_node_tag) {
                                    .well_known => try shndx_ni
                                        .addFloatingChild(gpa, &elf.mf, add_node_opts),
                                    .custom => try shndx_ni.addHeaderChildAfter(gpa, &elf.mf, last_header, add_node_opts),
                                },
                                .{ .input_section = isi },
                            );
                            elf.input_sections.addOneAssumeCapacity().* = .{
                                .input = ii,
                                .file_location = .{
                                    .offset = fl.offset + opts.offset,
                                    .size = opts.input_size,
                                },
                                // The section vaddr is initially 0, because the symbol addresses are
                                // zero-based. This will eventually be updated by `flushMoved`.
                                .vaddr = 0,
                                .size = opts.output_size,
                                .compression = opts.compression,
                                .node = ni,
                                .first_symbol = .null,
                                .first_target_reloc = .none,
                                .first_reloc = .none,
                                .name = try elf.addInputSectionName(name),
                                .flags = .{
                                    .keep = Input.Section.isKept(name, section.shdr.flags.shf),
                                    .zero = is_zero,
                                },
                            };
                            elf.input_prog_node.increaseEstimatedTotalItems(1);
                            switch (section_node_tag) {
                                .well_known => {},
                                .custom => if (ni == shndx_ni.last(&elf.mf).unwrap().?) {
                                    const offset, const size = ni.location(&elf.mf).resolve(&elf.mf);
                                    shndx.setSize(elf, offset + size);
                                },
                            }
                            section.placement = .{ .progbits = isi };
                        },
                        .INIT_ARRAY => {
                            switch (section.shdr.entsize) {
                                0, class.size() => {},
                                else => return diags.failParse(path, "bad entsize on SHT.INIT_ARRAY shdr", .{}),
                            }
                            if (section.shdr.addralign > class.size()) {
                                return diags.failParse(path, "bad addralign on SHT.INIT_ARRAY shdr", .{});
                            }
                            if (section.shdr.size % class.size() != 0) {
                                return diags.failParse(path, "bad size on SHT.INIT_ARRAY shdr", .{});
                            }
                            const isi = try elf.addInitFiniArrayInputSectionAssumeCapacity(.{
                                .shndx = shndx,
                                .input = ii,
                                .input_section_file_location = .{
                                    .offset = fl.offset + section.shdr.offset,
                                    .size = section.shdr.size,
                                },
                                .input_section_name = name,
                                .priorities = switch (elf.ehdrType()) {
                                    .REL => null,
                                    .DYN, .EXEC => elf.init_array_priorities,
                                },
                            });
                            section.placement = .{ .progbits = isi };
                        },
                        .FINI_ARRAY => {
                            switch (section.shdr.entsize) {
                                0, class.size() => {},
                                else => return diags.failParse(path, "bad entsize on SHT.FINI_ARRAY shdr", .{}),
                            }
                            if (section.shdr.addralign > class.size()) {
                                return diags.failParse(path, "bad addralign on SHT.FINI_ARRAY shdr", .{});
                            }
                            if (section.shdr.size % class.size() != 0) {
                                return diags.failParse(path, "bad size on SHT.FINI_ARRAY shdr", .{});
                            }
                            const isi = try elf.addInitFiniArrayInputSectionAssumeCapacity(.{
                                .shndx = shndx,
                                .input = ii,
                                .input_section_file_location = .{
                                    .offset = fl.offset + section.shdr.offset,
                                    .size = section.shdr.size,
                                },
                                .input_section_name = name,
                                .priorities = switch (elf.ehdrType()) {
                                    .REL => null,
                                    .DYN, .EXEC => elf.fini_array_priorities,
                                },
                            });
                            section.placement = .{ .progbits = isi };
                        },
                        .PREINIT_ARRAY => {
                            switch (section.shdr.entsize) {
                                0, class.size() => {},
                                else => return diags.failParse(path, "bad entsize on SHT.PREINIT_ARRAY shdr", .{}),
                            }
                            if (section.shdr.addralign > class.size()) {
                                return diags.failParse(path, "bad addralign on SHT.PREINIT_ARRAY shdr", .{});
                            }
                            if (section.shdr.size % class.size() != 0) {
                                return diags.failParse(path, "bad size on SHT.PREINIT_ARRAY shdr", .{});
                            }
                            const isi = try elf.addInitFiniArrayInputSectionAssumeCapacity(.{
                                .shndx = shndx,
                                .input = ii,
                                .input_section_file_location = .{
                                    .offset = fl.offset + section.shdr.offset,
                                    .size = section.shdr.size,
                                },
                                .input_section_name = name,
                                // Unlike `SHT.INIT_ARRAY` and `SHT.FINI_ARRAY`, `SHT.PREINIT_ARRAY`
                                // does not support specifying "priority" values via section names
                                // like `.preinit_array.00000` and `.preinit_array.12345`.
                                .priorities = null,
                            });
                            section.placement = .{ .progbits = isi };
                        },
                    }
                }
            }

            // This array will exclude the "null" symbol (symtab index 0).
            var symmap: std.ArrayList(union(enum) {
                symbol: Symbol.Id,
                input_section: u32,
            }) = .empty;
            defer symmap.deinit(gpa);

            const symtab_shndx, const symtab_xindices: []const u32 = symtab: {
                var symtab_shndx: u32 = std.elf.SHN_UNDEF;
                var symtab_shndx_section: ?*const InputSection = null;
                for (sections[1..], 1..) |*section, shndx| switch (section.shdr.type) {
                    else => {},
                    .SYMTAB => {
                        if (symtab_shndx == std.elf.SHN_UNDEF) symtab_shndx = @intCast(shndx);
                        if (symtab_shndx != shndx) return diags.failParse(
                            path,
                            "multiple SHT.SYMTAB sections",
                            .{},
                        );
                    },
                    .SYMTAB_SHNDX => {
                        if (symtab_shndx == std.elf.SHN_UNDEF) {
                            if (section.shdr.link == std.elf.SHN_UNDEF) continue;
                            if (section.shdr.link >= shnum) continue;
                            if (sections[section.shdr.link].shdr.type != .SYMTAB) continue;
                            symtab_shndx = section.shdr.link;
                        } else if (section.shdr.link != symtab_shndx) continue;
                        if (symtab_shndx_section) |_| return diags.failParse(
                            path,
                            "multiple SHT.SYMTAB_SHNDX sections target the same SHT.SYMTAB section",
                            .{},
                        );
                        symtab_shndx_section = section;
                    },
                };
                if (symtab_shndx == std.elf.SHN_UNDEF) break :symtab .{ std.elf.SHN_UNDEF, &.{} };
                const section = symtab_shndx_section orelse break :symtab .{ symtab_shndx, &.{} };
                try fr.seekTo(fl.offset + section.shdr.offset);
                if (section.shdr.entsize != @sizeOf(u32)) return diags.failParse(
                    path,
                    "unsupported symtab shndx entsize '{d}'",
                    .{section.shdr.entsize},
                );
                const symnum = std.math.divExact(
                    u32,
                    @intCast(section.shdr.size),
                    @intCast(section.shdr.entsize),
                ) catch return diags.failParse(
                    path,
                    "symtab shndx section size (0x{x}) is not a multiple of entsize (0x{x})",
                    .{ section.shdr.size, section.shdr.entsize },
                );
                break :symtab .{
                    symtab_shndx,
                    try r.readSliceEndianAlloc(gpa, u32, symnum, target_endian),
                };
            };
            defer gpa.free(symtab_xindices);

            if (symtab_shndx != std.elf.SHN_UNDEF) {
                const symtab = &sections[symtab_shndx];

                const symbols_trace = tracy.traceNamed(@src(), "scan input symbols");
                defer symbols_trace.end();

                if (symtab.shdr.entsize < @sizeOf(ElfN.Sym)) return diags.failParse(
                    path,
                    "unsupported symtab entsize '{d}'",
                    .{symtab.shdr.entsize},
                );

                const strtab = strtab: {
                    if (symtab.shdr.link == std.elf.SHN_UNDEF or symtab.shdr.link >= shnum)
                        return diags.failParse(path, "missing symbol names", .{});
                    const shdr = &sections[symtab.shdr.link].shdr;
                    if (shdr.type != .STRTAB)
                        return diags.failParse(path, "invalid strtab type", .{});
                    const strtab = try gpa.alloc(u8, @intCast(shdr.size));
                    errdefer gpa.free(strtab);
                    try fr.seekTo(fl.offset + shdr.offset);
                    try r.readSliceAll(strtab);
                    break :strtab strtab;
                };
                defer gpa.free(strtab);

                const symnum = std.math.divExact(
                    u32,
                    @intCast(symtab.shdr.size),
                    @intCast(symtab.shdr.entsize),
                ) catch return diags.failParse(
                    path,
                    "symtab section size (0x{x}) is not a multiple of entsize (0x{x})",
                    .{ symtab.shdr.size, symtab.shdr.entsize },
                );
                if (symtab_xindices.len > 0 and symtab_xindices.len != symnum) return diags.failParse(
                    path,
                    "symtab shndx count '{d}' does not match symtab count '{d}'",
                    .{ symtab_xindices.len, symnum },
                );

                try symmap.resize(gpa, symnum -| 1); // -1 to exclude "null" symbol
                try fr.seekTo(fl.offset + symtab.shdr.offset + symtab.shdr.entsize); // +entsize to skip "null" symbol
                for (symmap.items, 1..) |*symbol, symndx| {
                    symbol.* = .{ .symbol = .null };
                    const input_symbol = try r.peekStruct(ElfN.Sym, target_endian);
                    try r.discardAll64(symtab.shdr.entsize);

                    if (input_symbol.name >= strtab.len) return diags.failParse(
                        path,
                        "symbol '{d}' invalid name",
                        .{symndx},
                    );

                    const input_shndx = switch (input_symbol.shndx) {
                        std.elf.SHN_UNDEF...std.elf.SHN_LORESERVE - 1 => |shndx| shndx,
                        std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE - 1 => std.elf.SHN_UNDEF,
                        std.elf.SHN_XINDEX => if (symtab_xindices.len > 0)
                            symtab_xindices[symndx]
                        else
                            return diags.failParse(path, "missing symtab shndx table", .{}),
                    };
                    if (input_shndx >= shnum) return diags.failParse(
                        path,
                        "invalid symbol '{d}' shndx '{d}'",
                        .{ symndx, input_symbol.shndx },
                    );

                    const name = std.mem.sliceTo(strtab[input_symbol.name..], 0);

                    const symbol_trace = tracy.traceNamed(@src(), "input symbol");
                    defer symbol_trace.end();
                    symbol_trace.addText(name);

                    const sym_type: std.elf.STT = switch (input_symbol.info.type) {
                        .NOTYPE, .OBJECT, .FUNC, .TLS => |t| t,
                        .SECTION => switch (input_symbol.shndx) {
                            std.elf.SHN_UNDEF, std.elf.SHN_ABS, std.elf.SHN_COMMON => {
                                return diags.failParse(
                                    path,
                                    "non-section symbol {q} has type STT.SECTION",
                                    .{
                                        std.mem.sliceTo(
                                            shstrtab[sections[input_symbol.shndx].shdr.name..],
                                            0,
                                        ),
                                    },
                                );
                            },
                            else => {
                                symbol.* = .{ .input_section = input_shndx };
                                continue;
                            },
                        },
                        .COMMON => switch (input_symbol.shndx) {
                            else => return diags.failParse(
                                path,
                                "non-common symbol {q} has type STT.COMMON",
                                .{name},
                            ),
                            std.elf.SHN_COMMON => .COMMON,
                        },
                        .FILE, _ => continue,
                    };

                    if (sections[input_shndx].discarded) switch (input_symbol.info.bind) {
                        // See the relocations below.
                        .LOCAL => {
                            symbol.* = .{ .input_section = input_shndx };
                            continue;
                        },
                        // The other input has the definition.
                        else => {
                            const gsi = elf.addGlobalSymbol(.{
                                .node = .none,
                                .name = parseVersionedSymbolName(name).name,
                                .value = 0,
                                .size = 0,
                                .type = sym_type,
                                .bind = .strong,
                                .visibility = input_symbol.other.visibility,
                                .shndx = .UNDEF,
                            }) catch |err| switch (err) {
                                error.MultipleDefinitions => unreachable, // shndx is .UNDEF
                                error.MultipleDefaultVersions => unreachable, // shndx is .UNDEF
                                error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
                                else => |e| return e,
                            };
                            symbol.* = .{ .symbol = gsi.id() };
                            continue;
                        },
                    };

                    const symbol_oni: MappedFile.Node.Index.Optional, const output_shndx: Section.Index, const symbol_value: u64 = switch (input_symbol.shndx) {
                        std.elf.SHN_UNDEF => switch (input_symbol.info.bind) {
                            else => |bind| return diags.failParse(
                                path,
                                "symbol {q} has unsupported binding (0x{x})",
                                .{ name, bind },
                            ),
                            .LOCAL => continue,
                            .GLOBAL, .WEAK, .GNU_UNIQUE => |bind| {
                                const gsi = elf.addGlobalSymbol(.{
                                    .node = .none,
                                    .name = name,
                                    .value = input_symbol.value,
                                    .size = input_symbol.size,
                                    .type = sym_type,
                                    .bind = switch (bind) {
                                        .WEAK, .GNU_UNIQUE => .weak,
                                        .GLOBAL => .strong,
                                        else => unreachable,
                                    },
                                    .visibility = input_symbol.other.visibility,
                                    .shndx = .UNDEF,
                                }) catch |err| switch (err) {
                                    error.MultipleDefinitions => unreachable, // shndx is .UNDEF
                                    error.MultipleDefaultVersions => unreachable, // shndx is .UNDEF
                                    error.UndefinedDefaultVersion => return diags.failParse(
                                        path,
                                        "symbol {q} specifies default version without defining it",
                                        .{name},
                                    ),
                                    else => |e| return e,
                                };
                                symbol.* = .{ .symbol = gsi.id() };
                                continue;
                            },
                        },

                        std.elf.SHN_COMMON => sym: {
                            if (input_symbol.info.bind != .GLOBAL) {
                                return diags.failParse(
                                    path,
                                    "common symbol {q} must have bind STB.GLOBAL",
                                    .{name},
                                );
                            }
                            if (sym_type != .COMMON and sym_type != .OBJECT) {
                                return diags.failParse(
                                    path,
                                    "common symbol {q} must have type STT.COMMON or STT.OBJECT",
                                    .{name},
                                );
                            }
                            break :sym .{ .none, .COMMON, input_symbol.value };
                        },

                        std.elf.SHN_ABS => .{ .none, .ABS, input_symbol.value },

                        else => sym: {
                            const node, const value = switch (sections[input_shndx].placement) {
                                .none => continue,
                                .progbits => |isi| .{ isi.ptr(elf).node, input_symbol.value },
                                .merge => |merge| .{
                                    merge.index.ptr(elf).node,
                                    merge.map.get(input_symbol.value),
                                },
                                .nobits => |nobits| {
                                    const section_base: u64 = switch (elf.ehdrType()) {
                                        .REL => 0,
                                        .EXEC, .DYN => base: {
                                            if (elf.ni.tls != .none and nobits.shndx == elf.shndx.tbss)
                                                break :base elf.tbssOffset();
                                            assert(nobits.shndx == elf.shndx.bss);
                                            break :base nobits.shndx.vaddr(elf);
                                        },
                                    };
                                    break :sym .{
                                        .none,
                                        nobits.shndx,
                                        section_base + nobits.offset + input_symbol.value,
                                    };
                                },
                            };
                            break :sym .{
                                .wrap(node),
                                elf.getNodeShndx(node),
                                elf.getNodeVAddr(node) + value,
                            };
                        },
                    };

                    switch (input_symbol.info.bind) {
                        else => |bind| return diags.failParse(
                            path,
                            "symbol {q} has unsupported binding (0x{x})",
                            .{ name, bind },
                        ),
                        .LOCAL => {
                            const lsi = try elf.addLocalSymbol(.{
                                .node = symbol_oni,
                                .name = name,
                                .value = symbol_value,
                                .size = input_symbol.size,
                                .type = sym_type,
                                .shndx = output_shndx,
                                .other = input_symbol.other.unused,
                            });
                            symbol.* = .{ .symbol = lsi.id() };
                        },
                        .GLOBAL, .WEAK, .GNU_UNIQUE => |bind| {
                            const gsi = elf.addGlobalSymbol(.{
                                .node = symbol_oni,
                                .name = name,
                                .value = symbol_value,
                                .size = input_symbol.size,
                                .type = sym_type,
                                .bind = switch (bind) {
                                    .WEAK, .GNU_UNIQUE => .weak,
                                    .GLOBAL => .strong,
                                    else => unreachable,
                                },
                                .visibility = input_symbol.other.visibility,
                                .shndx = output_shndx,
                                .other = input_symbol.other.unused,
                            }) catch |err| switch (err) {
                                error.MultipleDefinitions => return diags.failParse(
                                    path,
                                    "multiple definitions of {q}",
                                    .{name},
                                ),
                                error.MultipleDefaultVersions => return diags.failParse(
                                    path,
                                    "multiple default versions of {q}",
                                    .{parseVersionedSymbolName(name).name},
                                ),
                                error.UndefinedDefaultVersion => unreachable, // shndx is not `.UNDEF` (i.e. the symbol is defined)
                                else => |e| return e,
                            };
                            symbol.* = .{ .symbol = gsi.id() };
                        },
                    }
                }
            }

            {
                const all_relocs_trace = tracy.traceNamed(@src(), "scan input relocations");
                defer all_relocs_trace.end();
                for (sections[1..]) |*rel_sec| switch (rel_sec.shdr.type) {
                    else => {},
                    inline .REL, .RELA => |sht| {
                        const relocs_trace = tracy.traceNamed(@src(), "input relocation section");
                        defer relocs_trace.end();

                        if (symtab_shndx == std.elf.SHN_UNDEF or rel_sec.shdr.link != symtab_shndx) {
                            return diags.failParse(path, "relocation section does not link to SHT.SYMTAB section", .{});
                        }
                        if (rel_sec.shdr.info == std.elf.SHN_UNDEF or rel_sec.shdr.info >= shnum) {
                            return diags.failParse(
                                path,
                                "relocation section 'sh_info' refers to invalid section index '{d}'",
                                .{rel_sec.shdr.info},
                            );
                        }
                        const Rel = switch (sht) {
                            else => comptime unreachable,
                            .REL => ElfN.Rel,
                            .RELA => ElfN.Rela,
                        };
                        if (rel_sec.shdr.entsize < @sizeOf(Rel))
                            return diags.failParse(path, "unsupported rel entsize", .{});

                        const loc_sec = &sections[rel_sec.shdr.info];
                        relocs_trace.addText(std.mem.sliceTo(shstrtab[loc_sec.shdr.name..], 0));
                        const loc_node = switch (loc_sec.placement) {
                            .none => continue,
                            .progbits => |isi| isi.ptr(elf).node,
                            .merge, .nobits => |_, placement| return diags.failParse(
                                path,
                                "cannot apply relocation in {s} section {q}",
                                .{
                                    switch (placement) {
                                        else => unreachable,
                                        .merge => "SHF_MERGE",
                                        .nobits => "SHT.NOBITS",
                                    },
                                    std.mem.sliceTo(shstrtab[loc_sec.shdr.name..], 0),
                                },
                            ),
                        };
                        elf.resetNodeRelocs(loc_node);

                        const relnum = std.math.divExact(
                            u32,
                            @intCast(rel_sec.shdr.size),
                            @intCast(rel_sec.shdr.entsize),
                        ) catch return diags.failParse(
                            path,
                            "relocation section size (0x{x}) is not a multiple of entsize (0x{x})",
                            .{ rel_sec.shdr.size, rel_sec.shdr.entsize },
                        );
                        try elf.ensureUnusedRelocCapacity(loc_node, relnum);
                        // These keep the addends in the bytes that are relocated.
                        const in_place = sht == .REL and switch (elf.ehdrMachine()) {
                            .@"386", .ARM, .MIPS => true,
                            else => false,
                        };
                        const mips32 = elf.ehdrMachine() == .MIPS and ElfN == std.elf.Elf32;
                        if (in_place and elf.ehdrMachine() == .MIPS and !mips32) return diags.failParse(
                            path,
                            "relocations without addends in an object of 64-bit MIPS",
                            .{},
                        );
                        if (in_place and loc_sec.shdr.flags.shf.COMPRESSED) return diags.failParse(
                            path,
                            "relocations without addends in the compressed section {q}",
                            .{std.mem.sliceTo(shstrtab[loc_sec.shdr.name..], 0)},
                        );
                        const loc_bytes = try gpa.alloc(u8, if (in_place) @intCast(loc_sec.shdr.size) else 0);
                        defer gpa.free(loc_bytes);
                        if (in_place) {
                            try fr.seekTo(fl.offset + loc_sec.shdr.offset);
                            try r.readSliceAll(loc_bytes);
                        }
                        // Those of MIPS depend on others of the section.
                        const mips_entries = try gpa.alloc(link.mips.Entry, if (mips32) relnum else 0);
                        defer gpa.free(mips_entries);
                        if (mips32) {
                            try fr.seekTo(fl.offset + rel_sec.shdr.offset);
                            for (mips_entries) |*entry| {
                                const rel = try r.peekStruct(Rel, target_endian);
                                try r.discardAll64(rel_sec.shdr.entsize);
                                const sym: u32 = rel.info.sym;
                                entry.* = .{
                                    .kind = @fromBackingInt(@as(u32, rel.info.type)),
                                    .symbol = sym,
                                    .local = sym == 0 or sym > symmap.items.len or switch (symmap.items[sym - 1]) {
                                        .symbol => |symbol| symbol.kind == .local,
                                        .input_section => true,
                                    },
                                    .at = rel.offset -% loc_sec.shdr.addr,
                                    .addend = rel.addend,
                                };
                            }
                            if (!try link.mips.complete(gpa, mips_entries, if (in_place) loc_bytes else null, target_endian))
                                return diags.failParse(path, "relocation outside of its section", .{});
                        }
                        try fr.seekTo(fl.offset + rel_sec.shdr.offset);
                        for (0..relnum) |rel_index| {
                            var rel = try r.peekStruct(Rel, target_endian);
                            try r.discardAll64(rel_sec.shdr.entsize);
                            if (ElfN == std.elf.Elf64 and elf.ehdrMachine() == .MIPS and target_endian == .little)
                                rel.info = @bitCast(link.mips.unswapInfo(@bitCast(rel.info)));
                            if (rel.info.sym == 0) continue;
                            const rel_addend: i64 = if (mips32) mips_entries[rel_index].addend else if (in_place) implicit: {
                                const at = rel.offset -% loc_sec.shdr.addr;
                                const number: u32 = @intCast(rel.info.type);
                                const known = if (elf.ehdrMachine() == .ARM)
                                    link.arm.implicitAddend(@fromBackingInt(number), loc_bytes, at)
                                else
                                    implicitAddend386(@fromBackingInt(number), loc_bytes, at);
                                break :implicit known orelse
                                    return diags.failParse(path, "relocation outside of its section", .{});
                            } else rel.addend;
                            const si = rel.info.sym - 1;
                            if (si > symmap.items.len) return diags.failParse(
                                path,
                                "relocation target symbol index {d} exceeds symtab size",
                                .{rel.info.sym},
                            );
                            const target: Reloc.Target, const addend: i64 = switch (symmap.items[si]) {
                                .symbol => |symbol| switch (symbol) {
                                    .null => {
                                        diags.addParseError(
                                            path,
                                            "unsupported symbol at index {d} required for relocation",
                                            .{rel.info.sym},
                                        );
                                        continue;
                                    },
                                    else => .{ .{ .symbol = symbol }, rel_addend },
                                },
                                .input_section => |input_shndx| switch (sections[input_shndx].placement) {
                                    .none => {
                                        if (sections[input_shndx].shdr.type == .NOTE) {
                                            // TODO: don't emit this error for now, it breaks
                                            // linking libc on some systems
                                            continue;
                                        }
                                        if (sections[input_shndx].discarded) {
                                            // Debug and unwind information of a function that is
                                            // not there: it keeps the address zero.
                                            const loc_name = std.mem.sliceTo(shstrtab[loc_sec.shdr.name..], 0);
                                            if (!loc_sec.shdr.flags.shf.ALLOC or
                                                std.mem.eql(u8, loc_name, ".eh_frame") or
                                                std.mem.startsWith(u8, loc_name, ".gcc_except_table")) continue;
                                            diags.addParseError(
                                                path,
                                                "section {q} refers to a local symbol of a COMDAT group that another object has",
                                                .{loc_name},
                                            );
                                            continue;
                                        }
                                        diags.addParseError(
                                            path,
                                            "unsupported section symbol at index {d} required for relocation",
                                            .{rel.info.sym},
                                        );
                                        continue;
                                    },
                                    .progbits => |isi| .{
                                        .{ .node = isi.ptr(elf).node },
                                        rel_addend,
                                    },
                                    .merge => |merge| .{
                                        .{ .node = merge.index.ptr(elf).node },
                                        @bitCast(merge.map.get(std.math.cast(u32, rel_addend) orelse {
                                            diags.addParseError(
                                                path,
                                                "unsupported addend {d} for merge section",
                                                .{rel_addend},
                                            );
                                            continue;
                                        })),
                                    },
                                    .nobits => |nobits| .{
                                        .{ .section = nobits.shndx },
                                        @as(i64, @bitCast(nobits.offset)) +% rel_addend,
                                    },
                                },
                            };
                            const rt: MachineRelocType = .wrap(
                                if (mips32) @backingInt(mips_entries[rel_index].kind) else rel.info.type,
                                elf,
                            );
                            elf.addRelocAssumeCapacity(
                                loc_node,
                                rel.offset - loc_sec.shdr.addr,
                                target,
                                addend,
                                rt,
                            ) catch |err| switch (err) {
                                else => |e| return e,
                                error.UnknownRelocation => diags.addParseError(
                                    path,
                                    "unknown relocation type '{f}'",
                                    .{rt.fmt(elf)},
                                ),
                                error.NonStaticRelocation => diags.addParseError(
                                    path,
                                    "non-static relocation type '{f}'",
                                    .{rt.fmt(elf)},
                                ),
                                error.UnimplementedRelocation => diags.addParseError(
                                    path,
                                    "TODO(Elf2): unimplemented relocation type '{f}'",
                                    .{rt.fmt(elf)},
                                ),
                            };
                        }
                    },
                };
            }
            if (input_has_bss) try elf.ni.data.resized(gpa, &elf.mf);
            if (input_has_tbss) try elf.ni.tls.unwrap().?.resized(gpa, &elf.mf);
        },
    }
}
/// The addend of a relocation in an `SHT.REL` section, or null when it is not inside `bytes`.
fn implicitAddend386(kind: std.elf.R_386, bytes: []const u8, at: u64) ?i64 {
    const size: usize = switch (kind) {
        .NONE => return 0,
        .@"8", .PC8 => 1,
        .@"16", .PC16 => 2,
        else => 4,
    };
    if (at > bytes.len or bytes.len - at < size) return null;
    const x = bytes[@intCast(at)..];
    return switch (size) {
        1 => @as(i8, @bitCast(x[0])),
        2 => std.mem.readInt(i16, x[0..2], .little),
        else => std.mem.readInt(i32, x[0..4], .little),
    };
}
test implicitAddend386 {
    const bytes = [_]u8{ 0xe8, 0xfc, 0xff, 0xff, 0xff, 0x80 };
    try std.testing.expectEqual(-4, implicitAddend386(.PC32, &bytes, 1).?);
    try std.testing.expectEqual(-128, implicitAddend386(.PC8, &bytes, 5).?);
    try std.testing.expectEqual(null, implicitAddend386(.@"32", &bytes, 3));
}
/// This function may resize the archive header, so therefore invalidates `member_ar_hdr`.
fn populateArchiveMemberName(elf: *Elf, member_ar_hdr: *std.elf.ar_hdr, member_name: []const u8) Error!void {
    if (std.mem.print(&member_ar_hdr.ar_name, "{s}/", .{member_name})) |name_str| {
        @memset(member_ar_hdr.ar_name[name_str.len..], ' ');
        return;
    } else |err| switch (err) {
        error.NoSpaceLeft => {}, // handled below
    }

    const gpa = elf.base.comp.gpa;
    const archive_header_ni = elf.archive.?.header_ni;

    // The member's name is too big to put directly in the `ar_name` field, so it needs to go in the
    // "long name" string table instead (in the special member named "//").

    _, const old_archive_header_size = archive_header_ni.location(&elf.mf).resolve(&elf.mf);

    // We're going to add a new string at the end of the table. Update `member_ar_hdr` first,
    // because resizing the string table will invalidate it.
    const string_table_offset = old_archive_header_size - (std.elf.ARMAG.len + @sizeOf(std.elf.ar_hdr));
    if (std.mem.print(&member_ar_hdr.ar_name, "/{d}", .{string_table_offset})) |name_str| {
        @memset(member_ar_hdr.ar_name[name_str.len..], ' ');
    } else |inner_err| switch (inner_err) {
        error.NoSpaceLeft => {
            // The string table offset is itself too big to represent. This means the string table's
            // *size* is definitely too big to represent (we only get 10 bytes for that whereas we
            // get 16 here!), so as long as we still add the string, we're guaranteed to get a link
            // error for that reason. Therefore, we can just ignore this error and carry on.
        },
    }

    // We set the size of the archive header node exactly, because we want padding bytes to go into
    // the root `.archive` node. That way, those bytes could still be used to grow the string table
    // if necessary, but they could also be used for new archive members.
    try archive_header_ni.resizeLeaf(gpa, &elf.mf, old_archive_header_size + member_name.len + 2);

    const dest_slice = archive_header_ni.slice(&elf.mf)[@intCast(old_archive_header_size)..];
    @memcpy(dest_slice[0 .. dest_slice.len - 2], member_name);
    @memcpy(dest_slice[dest_slice.len - 2 ..], "/\n"); // yes, the terminator is weird
}
fn loadDso(
    elf: *Elf,
    path: std.Build.Cache.Path,
    needed: bool,
    fallback_soname: link.Input.Dso.FallbackSoname,
    fr: *Io.File.Reader,
) (LoadParseInputError || error{BadMagic})!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}", .{path.fmtEscapeString()});

    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const r = &fr.interface;

    log.debug("loadDso({f})", .{path.fmtEscapeString()});
    try elf.checkInputIdent(path, r);

    if (elf.ehdrType() == .REL) return; // this input does not affect the output artifact

    const target_endian = elf.targetEndian();
    switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| {
            const ElfN = class.ElfN();
            const ehdr = try r.peekStruct(ElfN.Ehdr, target_endian);
            if (ehdr.type != .DYN) return diags.failParse(path, "unsupported dso type", .{});
            if (ehdr.machine != elf.ehdrMachine().toElf() and !(ehdr.machine == .SPARC32PLUS and elf.ehdrMachine() == .SPARC and sparcPlus(elf.base.comp)))
                return diags.failParse(path, "bad machine", .{});
            if (ehdr.shoff == 0) return diags.failParse(path, "missing section headers", .{});
            try fr.seekTo(ehdr.shoff);
            const shnum = std.math.cast(usize, switch (ehdr.shnum) {
                0 => shnum: {
                    const null_shdr = try r.peekStruct(ElfN.Shdr, target_endian);
                    break :shnum null_shdr.size;
                },
                1...std.elf.SHN_LORESERVE - 1 => |shnum| shnum,
                std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE => return,
            }) orelse return error.OutOfMemory;
            // We're going to need to know the alignment of every section later.
            const section_aligns = try gpa.alloc(Alignment, shnum);
            defer gpa.free(section_aligns);
            const shdr: struct {
                dynamic: ElfN.Shdr,
                dynsym: ElfN.Shdr,
                dynstr: ElfN.Shdr,
                verdef: ?ElfN.Shdr,
                versym: ?ElfN.Shdr,
            } = shdr: {
                const InputSh = struct {
                    shndx: u32,
                    sh: ElfN.Shdr,
                };
                var opt_dynamic: ?InputSh = null;
                var opt_dynsym: ?InputSh = null;
                var opt_verdef: ?InputSh = null;
                var opt_versym: ?InputSh = null;
                for (section_aligns, 0..) |*section_align, shndx| {
                    const sh = try r.peekStruct(ElfN.Shdr, target_endian);
                    try r.discardAll(ehdr.shentsize);
                    section_align.* = .fromByteUnits(std.math.ceilPowerOfTwoAssert(
                        usize,
                        @intCast(@max(sh.addralign, 1)),
                    ));
                    const ptr: *?InputSh = switch (sh.type) {
                        else => continue,
                        .DYNAMIC => &opt_dynamic,
                        .DYNSYM => &opt_dynsym,
                        .GNU_VERDEF => &opt_verdef,
                        .GNU_VERSYM => &opt_versym,
                    };
                    if (ptr.* != null) {
                        return diags.failParse(path, "multiple SHT.{t} sections", .{sh.type});
                    }
                    ptr.* = .{ .shndx = @intCast(shndx), .sh = sh };
                }

                const dynamic = opt_dynamic orelse {
                    return diags.failParse(path, "missing SHT.DYNAMIC section", .{});
                };
                const dynsym = opt_dynsym orelse {
                    return diags.failParse(path, "missing SHT.DYNSYM section", .{});
                };

                const dynstr_shndx = dynamic.sh.link;
                if (dynstr_shndx >= shnum) {
                    return diags.failParse(path, "SHT.DYNAMIC section does not link to a valid section", .{});
                }
                try fr.seekTo(ehdr.shoff + dynstr_shndx * ehdr.shentsize);
                const dynstr_sh = try r.peekStruct(ElfN.Shdr, target_endian);
                if (dynstr_sh.type != .STRTAB) {
                    return diags.failParse(path, "SHT.DYNAMIC section does not link to a SHT.STRTAB section", .{});
                }

                // Validate all the other shdr `link` fields. After this we won't need the shndx
                // values for anything else.
                if (dynsym.sh.link != dynstr_shndx) {
                    return diags.failParse(path, "SHT.DYNSYM section does not link to the dynamic string table section", .{});
                }
                if (opt_verdef) |verdef| if (verdef.sh.link != dynstr_shndx) {
                    return diags.failParse(path, "SHT.GNU_VERDEF section does not link to the dynamic string table section", .{});
                };
                if (opt_versym) |versym| if (versym.sh.link != dynsym.shndx) {
                    return diags.failParse(path, "SHT.GNU_VERSYM section does not link to the dynamic symbol table section", .{});
                };

                break :shdr .{
                    .dynamic = dynamic.sh,
                    .dynsym = dynsym.sh,
                    .dynstr = dynstr_sh,
                    .verdef = if (opt_verdef) |verdef| verdef.sh else null,
                    .versym = if (opt_versym) |versym| versym.sh else null,
                };
            };

            if (shdr.dynamic.entsize != @sizeOf(ElfN.Addr) * 2) {
                return diags.failParse(path, "bad SHT.DYNAMIC section entsize", .{});
            }
            const dynnum = std.math.divExact(
                u32,
                @intCast(shdr.dynamic.size),
                @sizeOf(ElfN.Addr) * 2,
            ) catch return diags.failParse(
                path,
                "SHT.DYNAMIC section size (0x{x}) is not a multiple of entsize (0x{x})",
                .{ shdr.dynamic.size, @sizeOf(ElfN.Addr) * 2 },
            );

            if (shdr.dynsym.entsize < @sizeOf(ElfN.Sym)) {
                return diags.failParse(path, "dynamic symbol table has invalid entsize", .{});
            }
            const symnum = std.math.divExact(
                u32,
                @intCast(shdr.dynsym.size),
                @intCast(shdr.dynsym.entsize),
            ) catch return diags.failParse(
                path,
                "dynamic symbol table size (0x{x}) is not a multiple of entsize (0x{x})",
                .{ shdr.dynsym.size, shdr.dynsym.entsize },
            );

            const dynstr = try gpa.alloc(u8, @intCast(shdr.dynstr.size));
            defer gpa.free(dynstr);
            try fr.seekTo(shdr.dynstr.offset);
            try r.readSliceAll(dynstr);

            const versym: []std.elf.Versym = versym: {
                const versym_sh = shdr.versym orelse break :versym &.{};
                if (versym_sh.size != symnum * 2) return diags.failParse(
                    path,
                    "SHT.GNU_VERSYM section has invalid size (expected 0x{x}, got 0x{x})",
                    .{ symnum * 2, versym_sh.size },
                );
                const versym = try gpa.alloc(std.elf.Versym, symnum);
                errdefer gpa.free(versym);
                try fr.seekTo(versym_sh.offset);
                try r.readSliceEndian(std.elf.Versym, versym, target_endian);
                break :versym versym;
            };
            defer gpa.free(versym);

            const verdef: []DsoGlobals.String.Optional = verdef: {
                const verdef_sh = shdr.verdef orelse break :verdef &.{};

                const versions_trace = tracy.traceNamed(@src(), "dso versions");
                defer versions_trace.end();

                // This parsing is a bit of a mess because it appears that at this moment in history
                // nobody at GNU was yet aware of the concept of an "array".

                const num_versions = verdef_sh.info;
                if (num_versions > std.math.maxInt(u16)) {
                    return diags.failParse(path, "entry count of SHT.GNU_VERDEF section is too large", .{});
                }

                // First pass: find the largest version index, because they're not actually indices,
                // but rather arbitrary IDs. But it's okay to allocate memory proportional to the
                // largest ID, because (a) glibc does this which suggests that the values should be
                // dense in practice, and more importantly (b) the IDs are only 16 bits long anyway
                // so this will never allocate more than 65k entries.
                var max_ver_ndx: u16 = 0;
                var verdef_offset: u64 = 0;
                for (0..num_versions) |_| {
                    if (verdef_offset + @sizeOf(std.elf.Verdef) > verdef_sh.size) {
                        return diags.failParse(path, "verdef entry exceeds section bounds", .{});
                    }
                    try fr.seekTo(verdef_sh.offset + verdef_offset);
                    const def = try r.peekStruct(std.elf.Verdef, target_endian);
                    if (def.cnt != 0 and def.flags & std.elf.VER_FLG_BASE == 0) {
                        max_ver_ndx = @max(max_ver_ndx, @backingInt(def.ndx));
                    }
                    verdef_offset += def.next;
                }

                const verdef = try gpa.alloc(DsoGlobals.String.Optional, @intCast(max_ver_ndx + 1));
                errdefer gpa.free(verdef);

                @memset(verdef, .none);

                // Second pass: for each version definition, look at its first verdaux entry to get
                // the actual version name.
                verdef_offset = 0;
                for (0..num_versions) |_| {
                    try fr.seekTo(verdef_sh.offset + verdef_offset);
                    const def = try r.peekStruct(std.elf.Verdef, target_endian);
                    if (def.cnt != 0 and def.flags & std.elf.VER_FLG_BASE == 0) {
                        const ver_ndx = @backingInt(def.ndx);
                        if (verdef[ver_ndx] != .none) {
                            return diags.failParse(path, "multiple definitions for symbol version index '{d}'", .{ver_ndx});
                        }
                        if (verdef_offset + def.aux + @sizeOf(std.elf.Verdaux) > verdef_sh.size) {
                            return diags.failParse(path, "verdaux entry exceeds section bounds", .{});
                        }
                        try fr.seekTo(verdef_sh.offset + verdef_offset + def.aux);
                        const aux = try r.peekStruct(std.elf.Verdaux, target_endian);
                        if (aux.name >= shdr.dynstr.size) {
                            return diags.failParse(path, "bad verdaux entry name string", .{});
                        }
                        const version_name = std.mem.sliceTo(dynstr[aux.name..], 0);
                        verdef[ver_ndx] = @fromBackingInt(@intCast(elf.dso_globals.string_bytes.items.len));
                        try elf.dso_globals.string_bytes.ensureUnusedCapacity(gpa, version_name.len + 1);
                        elf.dso_globals.string_bytes.appendSliceAssumeCapacity(version_name);
                        elf.dso_globals.string_bytes.appendAssumeCapacity(0);
                    }
                    verdef_offset += def.next;
                }

                break :verdef verdef;
            };
            defer gpa.free(verdef);

            // Find the DT.SONAME dynamic entry so that it can become our DT.NEEDED entry.
            try fr.seekTo(shdr.dynamic.offset);
            var needed_names: std.ArrayList(u32) = .empty;
            defer needed_names.deinit(gpa);
            var maybe_soname: ?[]const u8 = null;
            for (0..dynnum) |_| {
                const tag = try r.takeInt(ElfN.Addr, target_endian);
                const val = try r.takeInt(ElfN.Addr, target_endian);
                if (tag == @backingInt(std.elf.DT.NULL)) break;
                const is_soname = tag == @backingInt(std.elf.DT.SONAME);
                if (!is_soname and tag != @backingInt(std.elf.DT.NEEDED)) continue;
                // val is a dynstr index
                if (val >= dynstr.len) {
                    return diags.failParse(path, "bad soname string", .{});
                }
                if (!is_soname)
                    try needed_names.append(gpa, @intCast(val))
                else if (maybe_soname == null)
                    maybe_soname = std.mem.sliceTo(dynstr[@intCast(val)..], 0);
            }
            const soname: []const u8 = maybe_soname orelse switch (fallback_soname) {
                .basename => std.fs.path.basename(path.sub_path),
                .full_path => try path.toString(comp.arena),
            };
            try elf.libraries.add(gpa, path, soname);
            for (needed_names.items) |offset| try elf.libraries.addNeeded(std.mem.sliceTo(dynstr[offset..], 0));
            const soname_ref: Section.Merge.Entry.Ref(.dynstr) = try .fromString(soname, elf);
            const needed_gop = try elf.needed.getOrPutValue(gpa, soname_ref, false);
            if (needed) needed_gop.value_ptr.* = true;

            const symbols_trace = tracy.traceNamed(@src(), "dso symbols");
            defer symbols_trace.end();

            // Scan the symbol table and populate `elf.dso_globals`.
            const first_global = @min(shdr.dynsym.info, symnum);
            try elf.dso_globals.symbols.ensureUnusedCapacity(gpa, symnum - first_global);
            try fr.seekTo(shdr.dynsym.offset + first_global * shdr.dynsym.entsize);
            for (first_global..symnum) |in_dynsym_index| {
                const sym = try r.peekStruct(ElfN.Sym, target_endian);
                try r.discardAll(@intCast(shdr.dynsym.entsize));

                switch (sym.info.bind) {
                    else => continue,
                    .GLOBAL, .WEAK, .GNU_UNIQUE => {},
                }
                // STV_HIDDEN/STV_INTERNAL symbols should be marked as STB.LOCAL and hence skipped
                // above, but we might as well double-check.
                switch (sym.other.visibility) {
                    .HIDDEN, .INTERNAL => continue,
                    .DEFAULT, .PROTECTED => {},
                }

                if (sym.shndx == std.elf.SHN_UNDEF) {
                    if (sym.name >= dynstr.len) return diags.failParse(path, "bad symbol name string", .{});
                    try elf.libraries.addUndefined(gpa, std.mem.sliceTo(dynstr[sym.name..], 0), sym.info.bind == .WEAK);
                    continue;
                }
                // Libraries of illumos have absolute symbols for functions of other libraries.
                if (sym.shndx >= shnum and sym.shndx != std.elf.SHN_ABS) continue;

                if (sym.name >= dynstr.len) {
                    return diags.failParse(path, "bad symbol name string", .{});
                }

                const maybe_version: DsoGlobals.String.Optional, const is_default_version: bool = if (versym.len > 0) switch (versym[in_dynsym_index]) {
                    .LOCAL, .GLOBAL => .{ .none, false },
                    else => |v| version: {
                        if (v.VERSION >= verdef.len or verdef[v.VERSION] == .none) {
                            return diags.failParse(path, "bad symbol version index '{d}'", .{v.VERSION});
                        }
                        break :version .{ verdef[v.VERSION], !v.HIDDEN };
                    },
                } else .{ .none, false };

                // We need to guess the worst-case alignment of the symbol. Yes, I know this seems
                // insane---refer to the doc comment on `DsoGlobals.Symbol.alignment`.
                const sym_align: Alignment = if (sym.shndx == std.elf.SHN_ABS) .@"16" else switch (sym.value) {
                    0 => section_aligns[sym.shndx],
                    else => section_aligns[sym.shndx].min(@fromBackingInt(@intCast(@ctz(sym.value)))),
                };

                const name = std.mem.sliceTo(dynstr[sym.name..], 0);

                const gop = elf.dso_globals.symbols.getOrPutAssumeCapacityAdapted(@as(DsoGlobals.Symbol.Key, .{
                    .name = name,
                    .version = if (maybe_version.unwrap()) |version| slice: {
                        break :slice version.slice(&elf.dso_globals);
                    } else null,
                }), @as(DsoGlobals.Symbol.Adapter, .{ .dso_globals = &elf.dso_globals }));

                if (gop.found_existing and gop.key_ptr.type != .NOTYPE) {
                    if (sym.size > gop.key_ptr.size or
                        sym_align.compare(.gt, gop.key_ptr.alignment))
                    {
                        gop.key_ptr.size = @max(gop.key_ptr.size, sym.size);
                        gop.key_ptr.alignment = gop.key_ptr.alignment.max(sym_align);
                    }
                } else {
                    gop.key_ptr.* = .{
                        .name = name: {
                            if (gop.found_existing) break :name gop.key_ptr.name;
                            const name_str_off = elf.dso_globals.string_bytes.items.len;
                            try elf.dso_globals.string_bytes.ensureUnusedCapacity(gpa, name.len + 1);
                            elf.dso_globals.string_bytes.appendSliceAssumeCapacity(name);
                            elf.dso_globals.string_bytes.appendAssumeCapacity(0);
                            break :name @fromBackingInt(@intCast(name_str_off));
                        },
                        .version = maybe_version,
                        .soname = soname_ref,
                        .type = sym.info.type,
                        .size = sym.size,
                        .alignment = sym_align,
                    };
                }

                if (is_default_version) {
                    const adapter: DsoGlobals.Symbol.DefaultVersionAdapter = .{
                        .dso_globals = &elf.dso_globals,
                    };
                    const default_gop = try elf.dso_globals.default_sym_vers.getOrPutAdapted(gpa, name, adapter);
                    if (!default_gop.found_existing) {
                        default_gop.key_ptr.* = @intCast(gop.index);
                    }
                }

                // Update any global(s) which may care about this input DSO global.
                if (maybe_version.unwrap()) |version| {
                    if (elf.globalByName(.{ .name = name, .version = version.slice(&elf.dso_globals) })) |gsi| {
                        try elf.updateGlobalDynamic(gsi, false);
                    }
                }
                if (maybe_version == .none or is_default_version) {
                    if (elf.globalByName(.{ .name = name, .version = null })) |gsi| {
                        try elf.updateGlobalDynamic(gsi, false);
                    }
                }
            }
        },
    }
}

/// Validates that the `std.elf.Ident` present at the start of `r` is a compatible link input.
///
/// Returns an error if it is incompatible, or if the ident is broken or missing---usually
/// `error.AlreadyReported`, but if the magic number is missing or incorrect, returns
/// `error.BadMagic` instead.
///
/// If necessary, modifies our own ident to use `ELF_OSABI_GNU` instead of `ELF_OSABI_NONE`.
///
/// Does not advance the position of `r`. Requires `r` to have a 16-byte buffer.
fn checkInputIdent(
    elf: *Elf,
    path: std.Build.Cache.Path,
    r: *Io.Reader,
) error{ BadMagic, EndOfStream, AlreadyReported, ReadFailed }!void {
    const diags = &elf.base.comp.link_diags;

    const magic = r.peek(std.elf.MAGIC.len) catch |err| switch (err) {
        error.ReadFailed => |e| return e,
        error.EndOfStream => return error.BadMagic,
    };
    if (!std.mem.eql(u8, magic, std.elf.MAGIC)) {
        return error.BadMagic;
    }

    const ident = try r.peekStructPointer(std.elf.Ident);
    const target: *std.elf.Ident = @ptrCast(
        elf.ni.elf.slice(&elf.mf)[0..@sizeOf(std.elf.Ident)],
    );

    if (ident.class != target.class) return diags.failParse(
        path,
        "bad ELF class ({?s})",
        .{std.enums.tagName(std.elf.CLASS, ident.class)},
    );
    if (ident.data != target.data) return diags.failParse(
        path,
        "bad ELF data encoding ({?s})",
        .{std.enums.tagName(std.elf.DATA, ident.data)},
    );
    if (ident.version != target.version) return diags.failParse(
        path,
        "bad ELF version ({d})",
        .{ident.version},
    );
    // OSABI is a bit more complex.
    const expect_abiversion: u8 = switch (ident.osabi) {
        .NONE => 0,
        .GNU => abiversion: {
            // If we're currently emitting `ELF_OSABI_NONE` then prefer `ELF_OSABI_GNU` to signify
            // the GNU-specific features, but if we're already emitting a target-specific osabi then
            // just leave it alone.
            if (target.osabi == .NONE) target.osabi = .GNU;
            // Either way, allow the `ELF_OSABI_GNU` input through.
            break :abiversion 0;
        },
        else => if (ident.osabi == target.osabi) abiversion: {
            break :abiversion target.abiversion;
        } else return diags.failParse(
            path,
            "bad ELF OS/ABI ({?s})",
            .{std.enums.tagName(std.elf.OSABI, ident.osabi)},
        ),
    };
    if (ident.abiversion != expect_abiversion) return diags.failParse(
        path,
        "bad ELF ABI version ({d})",
        .{ident.abiversion},
    );
}

fn getOrCreateInitFiniArraySection(
    elf: *Elf,
    shndx: *Section.Index,
    @"type": std.elf.SHT,
    name: []const u8,
    start_sym_name: []const u8,
    end_sym_name: []const u8,
) Error!Section.Index {
    assert(elf.ehdrType() != .REL);
    if (shndx.* == .UNDEF) {
        const gpa = elf.base.comp.gpa;
        assert(elf.section_by_name.count() == elf.shdrs.items.len);
        try elf.section_by_name.ensureUnusedCapacity(gpa, 1);
        shndx.* = try elf.addSection(elf.ni.data_rel_ro, .{
            .name = name,
            .type = @"type",
            .flags = .{ .WRITE = true, .ALLOC = true },
            .addralign = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .@"4",
                .@"64" => .@"8",
            },
            .entsize = elf.identClass().size(),
            .node_tag = .custom,
        });
        const shndx_ni = shndx.node(elf);
        const shndx_vaddr = shndx.vaddr(elf);
        elf.section_by_name.putAssumeCapacityNoClobber(shndx.name(elf), {});
        // These symbols definitely already exist with strong definitions, because we added them
        // alongside the other linker-defined symbols, all the way back in `initHeaders`.
        const start_gsi = elf.globalByName(.{ .name = start_sym_name, .version = null }).?;
        const end_gsi = elf.globalByName(.{ .name = end_sym_name, .version = null }).?;
        try elf.setGlobalSymbolValue(start_gsi, .{
            .node = .wrap(shndx_ni),
            .value = shndx_vaddr,
            .size = 0,
            .type = .NOTYPE,
            .shndx = shndx.*,
            .is_common = false,
        });
        try elf.updateGlobalDynamic(start_gsi, true);
        try elf.setGlobalSymbolValue(end_gsi, .{
            .node = .wrap(shndx_ni),
            .value = shndx_vaddr,
            .size = 0,
            .type = .NOTYPE,
            .shndx = shndx.*,
            .is_common = false,
        });
        try elf.updateGlobalDynamic(end_gsi, true);
    }
    return shndx.*;
}
fn addInputSectionName(elf: *Elf, name: []const u8) std.mem.Allocator.Error!u32 {
    const offset: u32 = @intCast(elf.input_section_names.items.len);
    try elf.input_section_names.ensureUnusedCapacity(elf.base.comp.gpa, name.len + 1);
    elf.input_section_names.appendSliceAssumeCapacity(name);
    elf.input_section_names.appendAssumeCapacity(0);
    return offset;
}
fn addInitFiniArrayInputSectionAssumeCapacity(elf: *Elf, opts: struct {
    shndx: Section.Index,
    input: Input.Index,
    input_section_file_location: MappedFile.Node.FileLocation,
    input_section_name: []const u8,
    priorities: ?*InitFiniPriorities,
}) Error!Input.Section.Index {
    const gpa = elf.base.comp.gpa;
    const shndx = opts.shndx;

    {
        const new_size: u64 = switch (elf.shdrPtr(shndx)) {
            inline else => |shdr| new_size: {
                const old_size = elf.targetLoad(&shdr.size);
                const new_size = old_size + opts.input_section_file_location.size;
                elf.targetStore(&shdr.size, @intCast(new_size));
                break :new_size new_size;
            },
        };
        if (elf.ehdrType() != .REL) {
            const section_end_sym: []const u8 = name: {
                if (shndx == elf.shndx.init_array) break :name "__init_array_end";
                if (shndx == elf.shndx.fini_array) break :name "__fini_array_end";
                if (shndx == elf.shndx.preinit_array) break :name "__preinit_array_end";
                unreachable;
            };
            // The symbol was created back in `initHeaders`, we just need to update its value to the new
            // end of the section.
            elf.globalByName(.{
                .name = section_end_sym,
                .version = null,
            }).?.id().flushMoved(
                elf,
                shndx.vaddr(elf) + new_size,
            );
        }
    }

    const priority: ?u16 = priority: {
        if (opts.priorities == null) {
            break :priority null;
        }
        const dot_index = std.mem.findScalarLast(u8, opts.input_section_name, '.') orelse {
            break :priority null;
        };
        break :priority std.fmt.parseInt(
            u16,
            opts.input_section_name[dot_index + 1 ..],
            10,
        ) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => null,
        };
    };

    const after_oni: MappedFile.Node.Index.Optional = after: {
        const p = priority orelse {
            break :after shndx.node(elf).last(&elf.mf);
        };
        const priorities = opts.priorities.?;

        const chunk_start = (p >> 8) << 8;
        var cur_priority = @as(u32, p) + 1;
        while (cur_priority > chunk_start) {
            cur_priority -= 1;
            if (priorities.all[cur_priority].unwrap()) |last| {
                break :after .wrap(last);
            }
        }

        var cur_chunk: u8 = @intCast(p >> 8);
        while (cur_chunk > 0) {
            cur_chunk -= 1;
            if (priorities.last_in_chunk[cur_chunk].unwrap()) |last| {
                break :after .wrap(last);
            }
        }

        break :after .none;
    };

    const isi: Input.Section.Index = @fromBackingInt(@intCast(
        elf.input_sections.items.len,
    ));
    const ni = elf.addNodeAssumeCapacity(
        try shndx.node(elf).addHeaderChildAfter(gpa, &elf.mf, after_oni, .{
            .size = opts.input_section_file_location.size,
            .alignment = .fromByteUnits(elf.targetPtrSize()),
            .moved = true, // see assert at end of `Input.Section.flush`
        }),
        .{ .input_section = isi },
    );
    elf.input_sections.addOneAssumeCapacity().* = .{
        .input = opts.input,
        .file_location = opts.input_section_file_location,
        // The section vaddr is initially 0, because the symbol addresses are
        // zero-based. This will eventually be updated by `flushMoved`.
        .vaddr = 0,
        .size = opts.input_section_file_location.size,
        .compression = .none,
        .node = ni,
        .first_symbol = .null,
        .first_target_reloc = .none,
        .first_reloc = .none,
        .name = try elf.addInputSectionName(opts.input_section_name),
        .flags = .{ .keep = true },
    };
    elf.input_prog_node.increaseEstimatedTotalItems(1);

    if (priority) |p| {
        const priorities = opts.priorities.?;
        priorities.all[p] = .wrap(ni);
        const chunk: u8 = @intCast(p >> 8);
        const chunk_end = (@as(u32, chunk) << 8) + 256;
        var cur = chunk_end;
        priorities.last_in_chunk[chunk] = while (cur > p) {
            cur -= 1;
            if (priorities.all[cur].unwrap()) |last| {
                break .wrap(last);
            }
        } else unreachable;
    }

    return isi;
}

pub fn prelink(elf: *Elf, prog_node: std.Progress.Node) link.Error!void {
    const prelink_prog_node = prog_node.start("ELF Prelink", 0);
    defer prelink_prog_node.end();

    const diags = &elf.base.comp.link_diags;
    elf.prelinkInner() catch |err| switch (err) {
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
        else => |e| return e,
    };
    try elf.updateSegmentLoadAddresses();
}
fn prelinkInner(elf: *Elf) Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const addr_align: Alignment = switch (elf.identClass()) {
        .NONE, _ => unreachable,
        .@"32" => .@"4",
        .@"64" => .@"8",
    };

    if (comp.zcu) |_| self_hosted_codegen: {
        if (comp.config.use_llvm) break :self_hosted_codegen;

        if (elf.archive == null) {
            // Self-hosted codegen is logically emitting a relocatable which is then immediately
            // being linked into the output file, so add that fictional Zig object file input.
            try elf.inputs.ensureUnusedCapacity(gpa, 1);
            const zcu_name = try gpa.print("{s}_zcu", .{comp.root_name});
            defer gpa.free(zcu_name);
            const zcu_file_symbol = try elf.addLocalSymbol(.{
                .node = .none,
                .name = zcu_name,
                .value = 0,
                .size = 0,
                .type = .FILE,
                .shndx = .ABS,
            });
            elf.inputs.addOneAssumeCapacity().* = .{
                .path = elf.base.emit,
                .member = null,
                .extra = .{ .file_symbol = zcu_file_symbol },
            };
            elf.input_pending_index += 1;
        }

        try elf.nodes.ensureUnusedCapacity(gpa, 10);
        switch (elf.shndx.debug_abbrev) {
            .UNDEF => {},
            else => |debug_abbrev_shndx| {
                const debug_abbrev_ni = debug_abbrev_shndx.node(elf);
                elf.dwarf.debug_abbrev.ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_abbrev_ni.addHeaderChildAfter(
                        gpa,
                        &elf.mf,
                        debug_abbrev_ni.last(&elf.mf),
                        .{ .moved = true },
                    ),
                    .debug_abbrev,
                ));
            },
        }
        switch (elf.shndx.debug_addr) {
            .UNDEF => {},
            else => |debug_addr_shndx| {
                const debug_addr_ni = debug_addr_shndx.node(elf);
                elf.dwarf.debug_addr.ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_addr_ni.addHeaderChildAfter(gpa, &elf.mf, debug_addr_ni.last(&elf.mf), .{
                        .alignment = addr_align,
                        .moved = true,
                    }),
                    .debug_addr,
                ));
            },
        }
        switch (elf.shndx.eh_frame) {
            .UNDEF => {},
            else => |eh_frame_shndx| if (elf.ehdrMachine().debugArch(elf.ehdrType()) != null) {
                const eh_frame_ni = eh_frame_shndx.node(elf);
                elf.dwarf.frame.eh_cie_ni = .wrap(elf.addNodeAssumeCapacity(
                    try eh_frame_ni.addHeaderChildAfter(gpa, &elf.mf, after: {
                        var node_it = eh_frame_ni.last(&elf.mf);
                        while (node_it.unwrap()) |ni| : ({
                            node_it = ni.prev(&elf.mf);
                        }) switch (ni.position(&elf.mf)) {
                            .header => break :after .wrap(ni), // last header
                            .footer => {},
                            .floating => unreachable,
                        };
                        break :after .none;
                    }, .{
                        .alignment = addr_align,
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }),
                    .eh_frame_cie,
                ));
            },
        }
        switch (elf.shndx.debug_frame) {
            .UNDEF => {},
            else => |debug_frame_shndx| {
                const debug_frame_ni = debug_frame_shndx.node(elf);
                elf.dwarf.frame.debug_cie_ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_frame_ni.addHeaderChildAfter(
                        gpa,
                        &elf.mf,
                        debug_frame_ni.last(&elf.mf),
                        .{
                            .alignment = addr_align,
                            .enable_next_moved = true,
                            .moved = true,
                            .next_moved = true,
                        },
                    ),
                    .debug_frame_cie,
                ));
            },
        }
        switch (elf.shndx.debug_info) {
            .UNDEF => {},
            else => |debug_info_shndx| {
                const debug_info_ni = debug_info_shndx.node(elf);
                elf.dwarf.debug_info.header_ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_info_ni.addHeaderChildAfter(gpa, &elf.mf, debug_info_ni.last(&elf.mf), .{
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }),
                    .debug_info_header,
                ));
                footer: {
                    if (debug_info_ni.last(&elf.mf).unwrap()) |last_child_ni| {
                        switch (last_child_ni.position(&elf.mf)) {
                            .footer => break :footer,
                            .header, .floating => {},
                        }
                    }
                    _ = elf.addNodeAssumeCapacity(try debug_info_ni.addOnlyFooterChild(gpa, &elf.mf, .{
                        .size = comptime std.leb.neededBytes(.unsigned, @backingInt(
                            Dwarf.AbbrevCode.null,
                        )),
                    }), .debug_info_footer);
                }
            },
        }
        switch (elf.shndx.debug_line) {
            .UNDEF => {},
            else => |debug_line_shndx| {
                const debug_line_ni = debug_line_shndx.node(elf);
                elf.dwarf.debug_line.header_ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_line_ni.addHeaderChildAfter(gpa, &elf.mf, debug_line_ni.last(&elf.mf), .{
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }),
                    .debug_line_header,
                ));
            },
        }
        switch (elf.shndx.debug_rnglists) {
            .UNDEF => {},
            else => |debug_rnglists_shndx| {
                const debug_rnglists_ni = debug_rnglists_shndx.node(elf);
                elf.dwarf.debug_rnglists.header_ni = .wrap(
                    elf.addNodeAssumeCapacity(try debug_rnglists_ni.addHeaderChildAfter(
                        gpa,
                        &elf.mf,
                        debug_rnglists_ni.last(&elf.mf),
                        .{
                            .enable_next_moved = true,
                            .moved = true,
                            .next_moved = true,
                        },
                    ), .debug_rnglists_header),
                );
                elf.dwarf.debug_rnglists.compile_unit_ni = .wrap(
                    elf.addNodeAssumeCapacity(try debug_rnglists_ni.addFloatingChild(gpa, &elf.mf, .{
                        .size = 1,
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }), .debug_rnglists_compile_unit),
                );
            },
        }
        switch (elf.shndx.debug_str_offsets) {
            .UNDEF => {},
            else => |debug_str_offsets_shndx| {
                const debug_str_offsets_ni = debug_str_offsets_shndx.node(elf);
                elf.dwarf.debug_str_offsets.ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_str_offsets_ni.addHeaderChildAfter(
                        gpa,
                        &elf.mf,
                        debug_str_offsets_ni.last(&elf.mf),
                        .{
                            .alignment = switch (elf.dwarf.format) {
                                .@"32" => .@"4",
                                .@"64" => .@"8",
                            },
                            .moved = true,
                        },
                    ),
                    .debug_str_offsets,
                ));
            },
        }

        if (elf.dwarf.debug_addr.ni.unwrap()) |debug_addr_ni| {
            var dah_nw: MappedFile.Node.Writer = undefined;
            debug_addr_ni.writer(gpa, &elf.mf, &dah_nw);
            defer dah_nw.deinit();
            const first_ri = elf.relocs.items.len;
            defer assert(first_ri == elf.relocs.items.len);
            elf.dwarf.genDebugAddrHeader(&dah_nw.interface) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return dah_nw.err.?,
            };
        }
        if (elf.dwarf.frame.eh_cie_ni.unwrap()) |eh_frame_cie_ni| {
            try eh_frame_cie_ni.nextMoved(gpa, &elf.mf);
            var efc_nw: MappedFile.Node.Writer = undefined;
            eh_frame_cie_ni.writer(gpa, &elf.mf, &efc_nw);
            defer efc_nw.deinit();
            const first_ri = elf.relocs.items.len;
            defer assert(first_ri == elf.relocs.items.len);
            elf.dwarf.genCie(&efc_nw.interface, elf.ehdrMachine().debugArch(elf.ehdrType()).?, .eh_frame) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return efc_nw.err.?,
            };
        }
        if (elf.dwarf.frame.debug_cie_ni.unwrap()) |debug_frame_cie_ni| {
            try debug_frame_cie_ni.nextMoved(gpa, &elf.mf);
            var dfc_nw: MappedFile.Node.Writer = undefined;
            debug_frame_cie_ni.writer(gpa, &elf.mf, &dfc_nw);
            defer dfc_nw.deinit();
            const first_ri = elf.relocs.items.len;
            defer assert(first_ri == elf.relocs.items.len);
            elf.dwarf.genCie(&dfc_nw.interface, elf.ehdrMachine().debugArch(elf.ehdrType()).?, .debug_frame) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return dfc_nw.err.?,
            };
        }
        if (elf.dwarf.debug_info.header_ni.unwrap()) |debug_info_header_ni| {
            try debug_info_header_ni.nextMoved(gpa, &elf.mf);
            var dih_nw: MappedFile.Node.Writer = undefined;
            debug_info_header_ni.writer(gpa, &elf.mf, &dih_nw);
            defer dih_nw.deinit();
            elf.resetNodeRelocs(debug_info_header_ni);
            elf.dwarf.genDebugInfoHeader(&dih_nw) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return dih_nw.err.?,
            };
        }
        if (elf.dwarf.debug_str_offsets.ni.unwrap()) |debug_str_offsets_ni| {
            try debug_str_offsets_ni.resized(gpa, &elf.mf);
            var dsoh_nw: MappedFile.Node.Writer = undefined;
            debug_str_offsets_ni.writer(gpa, &elf.mf, &dsoh_nw);
            defer dsoh_nw.deinit();
            const first_ri = elf.relocs.items.len;
            defer assert(first_ri == elf.relocs.items.len);
            elf.dwarf.genDebugStrOffsetsHeader(&dsoh_nw.interface) catch |err| switch (err) {
                else => |e| return e,
                error.WriteFailed => return dsoh_nw.err.?,
            };
        }
    }
}

pub fn zcuFilesReady(elf: *Elf, zcu: *const Zcu) link.Error!void {
    const gpa = zcu.gpa;
    if (elf.shndx.debug_line == .UNDEF) return;

    if (elf.dwarf.modules.len == 0) {
        @branchHint(.unlikely);
        try elf.dwarf.initModules(gpa, zcu.module_roots.count());
    }
    const umr = try elf.dwarf.updateModules(zcu);
    if (umr == Dwarf.UpdateModulesResult.nothing_changed) return;
    if (umr.modules_changed) elf.updateModules(zcu) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    if (umr.files_changed) if (elf.dwarf.debug_line.header_ni.unwrap()) |debug_line_header_ni| {
        try debug_line_header_ni.nextMoved(gpa, &elf.mf);
        var dlh_nw: MappedFile.Node.Writer = undefined;
        debug_line_header_ni.writer(gpa, &elf.mf, &dlh_nw);
        defer dlh_nw.deinit();
        elf.resetNodeRelocs(debug_line_header_ni);
        elf.dwarf.genDebugLineHeader(&dlh_nw, elf.base.comp.zcu.?) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => switch (dlh_nw.err.?) {
                else => |e| return e,
                error.MappedFileIo => return elf.base.comp.link_diags.fail(
                    "failed to write output file: {t}",
                    .{elf.mf.io_err.?},
                ),
            },
        };
    };
    try elf.updateSegmentLoadAddresses();
}
fn updateModules(elf: *Elf, zcu: *const Zcu) Error!void {
    const gpa = zcu.gpa;
    for (elf.dwarf.modules, 0..) |*module, module_index| if (module.alive) {
        try elf.nodes.ensureUnusedCapacity(gpa, 4);
        const mi: Dwarf.Module.Index = @fromBackingInt(@intCast(module_index));
        switch (elf.shndx.debug_info) {
            .UNDEF => {},
            else => |debug_info_shndx| {
                const debug_info_ni = module.debug_info_ni.unwrap() orelse debug_info_ni: {
                    const debug_info_ni = elf.addNodeAssumeCapacity(
                        try debug_info_shndx.node(elf).addFloatingChild(gpa, &elf.mf, .{
                            .alignment = elf.mf.flags.block_size,
                            .enable_next_moved = true,
                            .moved = true,
                        }),
                        .{ .debug_info_module = mi },
                    );
                    module.debug_info_ni = .wrap(debug_info_ni);
                    break :debug_info_ni debug_info_ni;
                };
                header: {
                    if (debug_info_ni.first(&elf.mf).unwrap()) |first_child_ni| {
                        switch (first_child_ni.position(&elf.mf)) {
                            .header => break :header,
                            .footer, .floating => {},
                        }
                    }
                    _ = elf.addNodeAssumeCapacity(try debug_info_ni.addOnlyHeaderChild(gpa, &elf.mf, .{
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }), .{ .debug_info_module_header = mi });
                }
                footer: {
                    if (debug_info_ni.last(&elf.mf).unwrap()) |last_child_ni| {
                        switch (last_child_ni.position(&elf.mf)) {
                            .footer => break :footer,
                            .header, .floating => {},
                        }
                    }
                    _ = elf.addNodeAssumeCapacity(try debug_info_ni.addOnlyFooterChild(gpa, &elf.mf, .{
                        .size = comptime std.leb.neededBytes(.unsigned, @backingInt(
                            Dwarf.AbbrevCode.null,
                        )),
                    }), .debug_info_footer);
                }
            },
        }
        switch (elf.shndx.debug_rnglists) {
            .UNDEF => {},
            else => |debug_rnglists_shndx| if (module.debug_rnglists_ni == .none) {
                module.debug_rnglists_ni = .wrap(elf.addNodeAssumeCapacity(
                    try debug_rnglists_shndx.node(elf).addFloatingChild(gpa, &elf.mf, .{
                        .size = 1,
                        .enable_next_moved = true,
                        .moved = true,
                        .next_moved = true,
                    }),
                    .{ .debug_rnglists_module = mi },
                ));
            },
        }
    };
    if (elf.dwarf.debug_rnglists.header_ni.unwrap()) |debug_rnglists_header_ni| {
        try debug_rnglists_header_ni.nextMoved(gpa, &elf.mf);
        var drh_nw: MappedFile.Node.Writer = undefined;
        debug_rnglists_header_ni.writer(gpa, &elf.mf, &drh_nw);
        defer drh_nw.deinit();
        const first_ri = elf.relocs.items.len;
        defer assert(first_ri == elf.relocs.items.len);
        elf.dwarf.genDebugRnglistsHeader(&drh_nw) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => return drh_nw.err.?,
        };
    }
}

pub fn zcuFileRootTypeReady(elf: *Elf, pt: Zcu.PerThread, zfi: Zcu.File.Index) link.Error!void {
    if (elf.dwarf.modules.len == 0) return;
    const mi = elf.dwarf.getModule(pt.zcu.fileByIndex(zfi).mod.?);
    const module = mi.ptr(&elf.dwarf);
    assert(module.alive);
    const debug_info_ni = module.debug_info_ni.unwrap() orelse return;
    if (mi.zigRootFile(&elf.dwarf) != zfi) return;
    elf.zcuFileRootTypeReadyInner(
        pt,
        mi,
        debug_info_ni.first(&elf.mf).unwrap().?,
    ) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    try elf.genPending(pt);
    try elf.dwarf.const_pool.flushPending(pt, .{ .elf2 = elf });
    try elf.updateSegmentLoadAddresses();
}
fn zcuFileRootTypeReadyInner(
    elf: *Elf,
    pt: Zcu.PerThread,
    mi: Dwarf.Module.Index,
    debug_info_header_ni: MappedFile.Node.Index,
) Error!void {
    assert(elf.getNode(debug_info_header_ni) == .debug_info_module_header);
    try debug_info_header_ni.nextMoved(elf.base.comp.gpa, &elf.mf);
    var dim_nw: MappedFile.Node.Writer = undefined;
    debug_info_header_ni.writer(elf.base.comp.gpa, &elf.mf, &dim_nw);
    defer dim_nw.deinit();
    elf.dwarf.genDebugInfoModule(pt, mi, &dim_nw) catch |err| switch (err) {
        else => |e| return e,
        error.WriteFailed => return dim_nw.err.?,
    };
}

/// `--as-needed`
fn dropUnusedLibraries(elf: *Elf) void {
    // The next update can need another one.
    if (elf.base.comp.config.incremental) return;
    for (0..elf.globals.items.len) |i| {
        const gsi: Symbol.Global.Index = @fromBackingInt(@intCast(i));
        if (!gsi.ptr(elf).status.owns_dynsym or gsi.defined(elf)) continue;
        const symbol = elf.dso_globals.find(gsi.name(elf), gsi.version(elf)) orelse symbol: {
            if (gsi.version(elf) != null) continue;
            break :symbol elf.dso_globals.findDefaultVersion(gsi.name(elf)) orelse continue;
        };
        if (elf.needed.getPtr(symbol.soname)) |needed| needed.* = true;
    }
    var i = elf.needed.count();
    while (i > 0) {
        i -= 1;
        if (elf.needed.values()[i]) continue;
        // The versions that are listed for it stay, so it has to stay as well.
        if (elf.verneed.getIndexAdapted(@as(VerneedAdapter.Key, .{
            .file = elf.needed.keys()[i],
            .version = .null,
        }), @as(VerneedAdapter, .{ .elf = elf })) != null) continue;
        elf.needed.orderedRemoveAt(i);
    }
}

/// `crti.o` begins these functions, in the sections `.init` and `.fini`.
fn initFunction(elf: *const Elf, name: []const u8) ?Symbol.Global.Index {
    const gsi = (elf.globalByName(.{ .name = name, .version = null }) orelse return null).resolveAlias(elf);
    return if (gsi.defined(elf)) gsi else null;
}

fn prepareDynamic(elf: *Elf) Error!void {
    const comp = elf.base.comp;

    if (elf.shndx.dynamic == .UNDEF) return;
    elf.dropUnusedLibraries();

    // Static PIEs don't need a PLT, so we shouldn't emit the associated dynamic entries.
    const use_plt = !(comp.config.output_mode == .Exe and
        comp.config.link_mode == .static and
        comp.config.pie);

    const dynamic_len: u64 = elf.needed.count() +
        @intFromBool(elf.dynamic.soname.entry != .empty) +
        @intFromBool(elf.dynamic.rpath.entry != .empty) +
        @intFromBool(elf.dynamic.flags != 0) + @intFromBool(elf.dynamic.flags_1 != 0) +
        @intFromBool(elf.initFunction("_init") != null) + @intFromBool(elf.initFunction("_fini") != null) +
        @as(usize, @intFromBool(elf.shndx.init_array != .UNDEF)) * 2 +
        @as(usize, @intFromBool(elf.shndx.fini_array != .UNDEF)) * 2 +
        @as(usize, @intFromBool(elf.shndx.preinit_array != .UNDEF)) * 2 +
        @as(usize, @intFromBool(use_plt)) * 4 +
        @as(usize, if (elf.ehdrMachine() == .MIPS) (if (use_plt) 6 else 7) else 0) +
        @as(usize, @intFromBool(elf.verneed.count() > 0)) * 2 +
        @intFromBool(comp.config.output_mode == .Exe) +
        @intFromBool(elf.ehdrMachine() == .PPC) +
        @intFromBool(elf.textrel_count > 0) + 12;

    const dynamic_size = dynamic_len * 2 * elf.targetPtrSize();

    if (elf.options.hash_style == .gnu) {
        // Nothing changes `.dynsym` from here on.
        const layout: gnu_hash.Layout = .init(@intCast(elf.versymSlice().len), elf.targetPtrSize());
        try elf.shndx.hash.node(elf).ensureMinimumSize(comp.gpa, &elf.mf, layout.size());
        switch (elf.shdrPtr(elf.shndx.hash)) {
            inline else => |shdr| elf.targetStore(&shdr.size, @intCast(layout.size())),
        }
    }

    try elf.shndx.dynamic.node(elf).resizeLeaf(comp.gpa, &elf.mf, dynamic_size);
    switch (elf.shdrPtr(elf.shndx.dynamic)) {
        inline else => |shdr| elf.targetStore(&shdr.size, @intCast(dynamic_size)),
    }
}

/// `--hash-style=gnu`: the symbols of `.dynsym` have to be in the order of the table, so this sorts
/// them and updates what refers to them.
fn finishGnuHash(elf: *Elf) Error!void {
    if (elf.shndx.dynamic == .UNDEF or elf.options.hash_style != .gnu) return;
    const gpa = elf.base.comp.gpa;
    const versym = elf.versymSlice();
    const count: u32 = @intCast(versym.len);
    const Entry = struct { index: u32, hash: u32, bucket: u32 };
    const entries = try gpa.alloc(Entry, count);
    defer gpa.free(entries);
    const none = std.math.maxInt(u32);
    var hashed: u32 = 0;
    for (entries, 0..) |*entry, i| {
        entry.* = .{ .index = @intCast(i), .hash = none, .bucket = none };
        if (i == 0) continue;
        const name: Section.Merge.Entry.Ref(.dynstr), const found = switch (elf.dynsymPtr(@intCast(i))) {
            inline else => |sym| .{
                @fromBackingInt(elf.targetLoad(&sym.name)),
                // An undefined function can have its address in our PLT.
                elf.targetLoad(&sym.shndx) != std.elf.SHN_UNDEF or elf.targetLoad(&sym.value) != 0,
            },
        };
        if (!found) continue;
        entry.hash = gnu_hash.hash(name.slice(elf));
        entry.bucket = 0;
        hashed += 1;
    }
    const layout: gnu_hash.Layout = .init(hashed, elf.targetPtrSize());
    for (entries) |*entry| {
        // Those that are not in the table come first.
        entry.bucket = if (entry.bucket == none) 0 else 1 + entry.hash % layout.buckets;
    }
    std.mem.sort(Entry, entries, {}, struct {
        fn lessThan(_: void, a: Entry, b: Entry) bool {
            return if (a.bucket != b.bucket) a.bucket < b.bucket else a.index < b.index;
        }
    }.lessThan);
    assert(entries[0].index == 0);

    const new_indexes = try gpa.alloc(u32, count);
    defer gpa.free(new_indexes);
    const hashes = try gpa.alloc(u32, hashed);
    defer gpa.free(hashes);
    for (entries, 0..) |*entry, i| {
        new_indexes[entry.index] = @intCast(i);
        if (i >= count - hashed) hashes[i - (count - hashed)] = entry.hash;
    }
    const old_versym = try gpa.dupe(std.elf.Versym, versym);
    defer gpa.free(old_versym);
    for (entries, versym) |*entry, *version| version.* = old_versym[entry.index];
    switch (elf.shdrPtr(elf.shndx.dynsym)) {
        inline else => |_, class| {
            const Sym = class.ElfN().Sym;
            const symbols: []Sym = @ptrCast(@alignCast(
                elf.shndx.dynsym.node(elf).slice(&elf.mf)[0 .. @as(usize, count) * @sizeOf(Sym)],
            ));
            const old_symbols = try gpa.dupe(Sym, symbols);
            defer gpa.free(old_symbols);
            for (entries, symbols) |*entry, *symbol| symbol.* = old_symbols[entry.index];
            for ([_]Section.Index{ elf.shndx.rela_dyn, elf.shndx.rela_plt }) |shndx| {
                const Rela = class.ElfN().Rela;
                const relas: []Rela = @ptrCast(@alignCast(
                    shndx.node(elf).slice(&elf.mf)[0..@intCast(shndx.size(elf))],
                ));
                for (relas) |*rela| {
                    const info = elf.targetLoad(&rela.info);
                    if (info.sym == 0) continue;
                    elf.targetStore(&rela.info, .{ .type = info.type, .sym = @intCast(new_indexes[info.sym]) });
                }
            }
        },
    }
    for (elf.globals.items) |*global| {
        if (global.dynsym_index != 0) global.dynsym_index = new_indexes[global.dynsym_index];
    }

    layout.write(
        elf.shndx.hash.node(elf).slice(&elf.mf)[0..@intCast(layout.size())],
        hashes,
        count - hashed,
        elf.targetEndian(),
    );
    switch (elf.shdrPtr(elf.shndx.hash)) {
        inline else => |shdr| elf.targetStore(&shdr.size, @intCast(layout.size())),
    }
}

fn flushDynamic(elf: *Elf) void {
    const comp = elf.base.comp;

    if (elf.shndx.dynamic == .UNDEF) return;

    switch (elf.identClass()) {
        .NONE, _ => unreachable,
        inline else => |class| {
            const ElfN = class.ElfN();

            // Static PIEs don't need a PLT, so we shouldn't emit the associated dynamic entries.
            const use_plt = !(comp.config.output_mode == .Exe and
                comp.config.link_mode == .static and
                comp.config.pie);

            const dynamic_size = elf.targetLoad(&@field(elf.shdrPtr(elf.shndx.dynamic), @tagName(class)).size);
            const dynamic_slice = elf.shndx.dynamic.node(elf).slice(&elf.mf)[0..@intCast(dynamic_size)];
            const dynamic_entries: [][2]ElfN.Addr = @ptrCast(@alignCast(dynamic_slice));

            var dynamic_index: usize = 0;

            const rel = elf.outputsRel(); // `finishRel` has run already

            for (
                dynamic_entries[dynamic_index..][0..elf.needed.count()],
                elf.needed.keys(),
            ) |*dynamic_entry, needed| {
                dynamic_entry.* = .{ @backingInt(std.elf.DT.NEEDED), @backingInt(needed) };
            }
            dynamic_index += elf.needed.count();

            if (elf.dynamic.soname.entry != .empty) {
                dynamic_entries[dynamic_index] = .{ @backingInt(std.elf.DT.SONAME), @backingInt(elf.dynamic.soname) };
                dynamic_index += 1;
            }
            if (elf.dynamic.rpath.entry != .empty) {
                const tag: std.elf.DT = if (elf.options.enable_new_dtags orelse true) .RUNPATH else .RPATH;
                dynamic_entries[dynamic_index] = .{ @backingInt(tag), @backingInt(elf.dynamic.rpath) };
                dynamic_index += 1;
            }
            if (elf.dynamic.flags != 0) {
                dynamic_entries[dynamic_index] = .{ @backingInt(std.elf.DT.FLAGS), elf.dynamic.flags };
                dynamic_index += 1;
            }
            if (elf.dynamic.flags_1 != 0) {
                dynamic_entries[dynamic_index] = .{ @backingInt(std.elf.DT.FLAGS_1), elf.dynamic.flags_1 };
                dynamic_index += 1;
            }
            if (comp.config.output_mode == .Exe) {
                dynamic_entries[dynamic_index] = .{ @backingInt(std.elf.DT.DEBUG), 0 };
                dynamic_index += 1;
            }
            if (elf.textrel_count > 0) {
                dynamic_entries[dynamic_index] = .{ @backingInt(std.elf.DT.TEXTREL), 0 };
                dynamic_index += 1;
            }
            for ([_][]const u8{ "_init", "_fini" }, [_]std.elf.DT{ .INIT, .FINI }) |name, tag| {
                const gsi = elf.initFunction(name) orelse continue;
                dynamic_entries[dynamic_index] = .{ @backingInt(tag), @intCast(gsi.id().value(elf)) };
                dynamic_index += 1;
            }
            if (elf.shndx.init_array != .UNDEF) {
                dynamic_entries[dynamic_index..][0..2].* = .{
                    .{ @backingInt(std.elf.DT.INIT_ARRAY), @intCast(elf.shndx.init_array.vaddr(elf)) },
                    .{ @backingInt(std.elf.DT.INIT_ARRAYSZ), @intCast(elf.shndx.init_array.size(elf)) },
                };
                dynamic_index += 2;
            }
            if (elf.shndx.fini_array != .UNDEF) {
                dynamic_entries[dynamic_index..][0..2].* = .{
                    .{ @backingInt(std.elf.DT.FINI_ARRAY), @intCast(elf.shndx.fini_array.vaddr(elf)) },
                    .{ @backingInt(std.elf.DT.FINI_ARRAYSZ), @intCast(elf.shndx.fini_array.size(elf)) },
                };
                dynamic_index += 2;
            }
            if (elf.shndx.preinit_array != .UNDEF) {
                dynamic_entries[dynamic_index..][0..2].* = .{
                    .{ @backingInt(std.elf.DT.PREINIT_ARRAY), @intCast(elf.shndx.preinit_array.vaddr(elf)) },
                    .{ @backingInt(std.elf.DT.PREINIT_ARRAYSZ), @intCast(elf.shndx.preinit_array.size(elf)) },
                };
                dynamic_index += 2;
            }
            if (use_plt) {
                // The `DT.PLTGOT` entry usually points to `.got.plt`, but on targets where that
                // section does not exist it instead points to `.plt`.
                const pltgot_shndx: Section.Index = if (elf.ehdrMachine() == .MIPS) elf.shndx.got else switch (elf.targetPltInfo().got_plt != null) {
                    true => elf.shndx.got_plt,
                    false => elf.shndx.plt,
                };
                dynamic_entries[dynamic_index..][0..4].* = .{
                    .{ @backingInt(std.elf.DT.JMPREL), @intCast(elf.shndx.rela_plt.vaddr(elf)) },
                    .{ @backingInt(std.elf.DT.PLTGOT), @intCast(pltgot_shndx.vaddr(elf)) },
                    .{ @backingInt(std.elf.DT.PLTRELSZ), @intCast(elf.shndx.rela_plt.size(elf)) },
                    .{ @backingInt(std.elf.DT.PLTREL), if (rel) @backingInt(std.elf.DT.REL) else @backingInt(std.elf.DT.RELA) },
                };
                dynamic_index += 4;
            }
            if (elf.ehdrMachine() == .MIPS) {
                if (!use_plt) {
                    dynamic_entries[dynamic_index] = .{ @backingInt(std.elf.DT.PLTGOT), @intCast(elf.shndx.got.vaddr(elf)) };
                    dynamic_index += 1;
                }
                // Only the reserved words of the GOT are for the dynamic loader. All others have
                // relocations if they need them, and none is for a symbol by its position.
                const symbols: u32 = @intCast(@divExact(elf.shndx.dynsym.size(elf), @sizeOf(ElfN.Sym)));
                dynamic_entries[dynamic_index..][0..6].* = .{
                    .{ std.elf.DT_MIPS_RLD_VERSION, 1 },
                    .{ std.elf.DT_MIPS_FLAGS, 2 }, // RHF_NOTPOT
                    .{ std.elf.DT_MIPS_BASE_ADDRESS, @intCast(elf.baseLoadableSegmentVAddr()) },
                    .{ std.elf.DT_MIPS_LOCAL_GOTNO, 2 },
                    .{ std.elf.DT_MIPS_SYMTABNO, symbols },
                    .{ std.elf.DT_MIPS_GOTSYM, symbols },
                };
                dynamic_index += 6;
            }
            if (elf.ehdrMachine() == .PPC) {
                // Says that the PLT is not code for the loader to write.
                dynamic_entries[dynamic_index] = .{ std.elf.DT_PPC_GOT, @intCast(elf.shndx.got.vaddr(elf)) };
                dynamic_index += 1;
            }
            if (elf.verneed.count() > 0) {
                dynamic_entries[dynamic_index..][0..2].* = .{
                    .{ @backingInt(std.elf.DT.VERNEED), @intCast(elf.shndx.gnu_version_r.vaddr(elf)) },
                    .{ @backingInt(std.elf.DT.VERNEEDNUM), verneed_num: {
                        const shdr = @field(elf.shdrPtr(elf.shndx.gnu_version_r), @tagName(class));
                        break :verneed_num elf.targetLoad(&shdr.info);
                    } },
                };
                dynamic_index += 2;
            }
            {
                // We need `verdef` even if no versioned symbols are defined because we are emitting
                // a `DT.VERSYM` which will define symbols using `VER_NDX_GLOBAL`. We could omit
                // this if we also omitted `DT.VERSYM`.
                dynamic_entries[dynamic_index..][0..2].* = .{
                    .{ @backingInt(std.elf.DT.VERDEF), @intCast(elf.shndx.gnu_version_d.vaddr(elf)) },
                    .{ @backingInt(std.elf.DT.VERDEFNUM), @intCast(elf.verdef.count() + 1) },
                };
                dynamic_index += 2;
            }

            dynamic_entries[dynamic_index..][0..10].* = .{
                .{ if (rel) @backingInt(std.elf.DT.REL) else @backingInt(std.elf.DT.RELA), @intCast(elf.shndx.rela_dyn.vaddr(elf)) },
                .{ if (rel) @backingInt(std.elf.DT.RELSZ) else @backingInt(std.elf.DT.RELASZ), @intCast(elf.shndx.rela_dyn.size(elf)) },
                if (rel)
                    .{ @backingInt(std.elf.DT.RELENT), @sizeOf(ElfN.Rel) }
                else
                    .{ @backingInt(std.elf.DT.RELAENT), @sizeOf(ElfN.Rela) },
                .{ @backingInt(std.elf.DT.SYMTAB), @intCast(elf.shndx.dynsym.vaddr(elf)) },
                .{ @backingInt(std.elf.DT.SYMENT), @sizeOf(ElfN.Sym) },
                .{ @backingInt(std.elf.DT.STRTAB), @intCast(elf.shndx.dynstr.vaddr(elf)) },
                .{ @backingInt(std.elf.DT.STRSZ), @intCast(elf.shndx.dynstr.size(elf)) },
                .{ @backingInt(std.elf.DT.VERSYM), @intCast(elf.shndx.gnu_version.vaddr(elf)) },
                .{
                    if (elf.options.hash_style == .gnu) @backingInt(std.elf.DT.GNU_HASH) else @backingInt(std.elf.DT.HASH),
                    @intCast(elf.shndx.hash.vaddr(elf)),
                },
                .{ @backingInt(std.elf.DT.NULL), 0 },
            };
            dynamic_index += 10;

            assert(dynamic_index == dynamic_entries.len);
            if (elf.targetEndian() != std.lang.Endian.native) for (dynamic_entries) |*dynamic_entry|
                std.mem.byteSwap(@TypeOf(dynamic_entry.*), dynamic_entry);
        },
    }
}

fn addSection(elf: *Elf, segment_ni: MappedFile.Node.Index, opts: struct {
    name: []const u8,
    /// If this is `.NOBITS`, then the section's address is initialized to 0, and it is the caller's
    /// responsibility to populate it.
    type: std.elf.SHT = .NULL,
    flags: std.elf.SHF = .{},
    size: std.elf.Xword = 0,
    link: std.elf.Word = 0,
    info: std.elf.Word = 0,
    addralign: Alignment = .@"1",
    entsize: std.elf.Word = 0,
    node_align: Alignment = .@"1",
    /// `null` means no `MappedFile.Node` should be created.
    node_tag: ?Section.NodeTag,
}) Error!Section.Index {
    switch (opts.type) {
        .NULL => assert(opts.size == 0),
        .PROGBITS => assert(opts.size > 0),
        else => {},
    }
    if (opts.flags.ALLOC and elf.ehdrType() != .REL) {
        const phndx = elf.getNode(segment_ni).segment;
        try elf.ensureSegmentAligned(phndx, opts.addralign);
    }
    const gpa = elf.base.comp.gpa;
    if (opts.type != .NOBITS) {
        // A relocation section can be created while a caller is between reserving nodes and adding
        // them. The node of the section must not use up that reservation, which is at most 16.
        const reserved = @min(elf.nodes.capacity - elf.nodes.len, 16);
        try elf.nodes.ensureUnusedCapacity(gpa, reserved + 1);
    }
    try elf.shdrs.ensureUnusedCapacity(gpa, 1);

    const shndx: Section.Index, const new_shdr_size = shndx: switch (elf.ehdrPtr()) {
        inline else => |ehdr, class| {
            const shndx, const shnum = alloc_shndx: switch (elf.targetLoad(&ehdr.shnum)) {
                1...std.elf.SHN_LORESERVE - 2 => |shndx| {
                    const shnum = shndx + 1;
                    elf.targetStore(&ehdr.shnum, shnum);
                    break :alloc_shndx .{ shndx, shnum };
                },
                std.elf.SHN_LORESERVE - 1 => |shndx| {
                    const shnum = shndx + 1;
                    elf.targetStore(&ehdr.shnum, 0);
                    elf.targetStore(&@field(elf.shdrPtr(.UNDEF), @tagName(class)).size, shnum);
                    break :alloc_shndx .{ shndx, shnum };
                },
                std.elf.SHN_LORESERVE...std.elf.SHN_HIRESERVE => unreachable,
                0 => {
                    const shnum_ptr = &@field(elf.shdrPtr(.UNDEF), @tagName(class)).size;
                    const shndx: u32 = @intCast(elf.targetLoad(shnum_ptr));
                    if (shndx >= @backingInt(Section.Index.LORESERVE))
                        return elf.base.comp.link_diags.fail("too many sections", .{});
                    const shnum = shndx + 1;
                    elf.targetStore(shnum_ptr, shnum);
                    break :alloc_shndx .{ shndx, shnum };
                },
            };
            break :shndx .{
                @fromBackingInt(shndx),
                @as(u64, elf.targetLoad(&ehdr.shentsize)) * @as(u64, shnum),
            };
        },
    };
    try elf.ni.shdr.ensureMinimumSize(gpa, &elf.mf, new_shdr_size);
    const name_ref: Section.Merge.Entry.Ref(.shstrtab) =
        if (opts.name.len > 0) try .fromString(opts.name, elf) else .empty;
    const parent_ni = switch (elf.ehdrType()) {
        .REL => elf.ni.elf,
        .EXEC, .DYN => segment_ni,
    };
    assert(opts.addralign.check(opts.size));
    const oni: MappedFile.Node.Index.Optional = if (opts.node_tag) |node_tag| oni: {
        assert(opts.type != .NOBITS);
        break :oni .wrap(elf.addNodeAssumeCapacity(try parent_ni.addFloatingChild(gpa, &elf.mf, .{
            .size = opts.node_align.forward(opts.size),
            .alignment = opts.addralign.max(opts.node_align),
            .resized = opts.size > 0,
            .bubbles_moved = opts.flags.ALLOC, // see handling in `flushMoved`
        }), switch (node_tag) {
            .well_known => .{ .well_known_section = shndx },
            .custom => .{ .custom_section = shndx },
        }));
    } else oni: {
        assert(opts.type == .NOBITS);
        break :oni .none;
    };
    const addr = if (oni.unwrap()) |ni| elf.computeNodeVAddr(ni) else 0;
    const offset = if (oni.unwrap()) |ni| elf.computeNodeElfOffset(ni) else 0;
    const section = elf.shdrs.addOneAssumeCapacity();
    section.* = .{
        .node = oni,
        .first_symbol = .null,
        .rela = switch (opts.type) {
            .REL => unreachable,
            .RELA => .{ .free_head = .none },
            else => .{ .shndx = .UNDEF },
        },
    };
    switch (elf.shdrPtr(shndx)) {
        inline else => |shdr, class| {
            shdr.* = .{
                .name = @backingInt(name_ref),
                .type = opts.type,
                .flags = .{ .shf = opts.flags },
                .addr = @intCast(addr),
                .offset = @intCast(offset),
                .size = @intCast(opts.size),
                .link = opts.link,
                .info = opts.info,
                .addralign = @intCast(opts.addralign.toByteUnits()),
                .entsize = opts.entsize,
            };
            if (elf.targetEndian() != std.lang.Endian.native) std.mem.byteSwap(class.ElfN().Shdr, shdr);
        },
    }
    return shndx;
}

fn ensureUnusedRelocCapacity(elf: *Elf, node: MappedFile.Node.Index, len: usize) Error!void {
    if (len == 0) return;
    const gpa = elf.base.comp.gpa;
    try elf.relocs.ensureUnusedCapacity(gpa, len);
    const class = elf.identClass();
    switch (elf.ehdrType()) {
        .REL => {
            const shndx = elf.getNodeShndx(node);
            if (shndx.ptr(elf).rela.shndx == .UNDEF) {
                var bfa_buf: [32]u8 = undefined;
                var bfa: std.heap.BufferFirstAllocator = .init(&bfa_buf, gpa);
                const allocator = bfa.allocator();

                const rela_name = try allocator.print("{s}{s}", .{
                    if (elf.outputsRel()) ".rel" else ".rela", // see `finishRel`
                    shndx.name(elf).slice(elf),
                });
                defer allocator.free(rela_name);

                assert(elf.section_by_name.count() == elf.shdrs.items.len);
                try elf.section_by_name.ensureUnusedCapacity(gpa, 1);
                const rela_shndx = try elf.addSection(elf.ni.elf, .{
                    .name = rela_name,
                    .type = .RELA,
                    .link = Section.Index.symtab.toSectionIndex().?,
                    .info = shndx.toSectionIndex().?,
                    .addralign = switch (class) {
                        .NONE, _ => unreachable,
                        .@"32" => .@"4",
                        .@"64" => .@"8",
                    },
                    .entsize = switch (class) {
                        .NONE, _ => unreachable,
                        inline else => |ct_class| @sizeOf(ct_class.ElfN().Rela),
                    },
                    .node_align = elf.mf.flags.block_size,
                    .node_tag = .custom,
                });
                elf.section_by_name.putAssumeCapacityNoClobber(rela_shndx.name(elf), {});
                shndx.ptr(elf).rela.shndx = rela_shndx;
            }
            try shndx.ptr(elf).rela.shndx.relaEnsureAdditionalCapacity(elf, len);
        },
        .EXEC, .DYN => {
            // sBPF (ET_DYN, EM_BPF) has no GOT and no TLS: syscalls lower to a
            // static `call imm` (SIMD-0178) and data refs resolve at link time,
            // so there are no GOT/TLSGD relocations to reserve capacity for.
            // shndx.got is .UNDEF here, so skip the GOT reservation entirely
            // (design §4.4). Only the symbol/node reloc arrays (reserved
            // above) are used; the BPF reloc apply path writes section contents
            // directly.
            if (elf.ehdrMachine() == .BPF or elf.ehdrMachine() == .AVR) return;

            const new_got_entries = len * 2; // at worst, every reloc is a new TLSGD
            try elf.got.ensureUnusedCapacity(gpa, new_got_entries);
            const need_got_size = switch (class) {
                .NONE, _ => unreachable,
                inline else => |ct_class| (elf.got.count() + new_got_entries) * @sizeOf(ct_class.ElfN().Addr),
            };
            try elf.shndx.got.node(elf).ensureMinimumSize(gpa, &elf.mf, need_got_size);

            if (elf.shndx.dynamic != .UNDEF) {
                try elf.shndx.rela_dyn.relaEnsureAdditionalCapacity(elf, new_got_entries);
            }
        },
    }
}
/// Although this function requires a preceding call to `ensureUnusedRelocCapacity`, it is still
/// fallible, because there are some rare cases for which we cannot reserve capacity upfront.
fn addRelocAssumeCapacity(
    elf: *Elf,
    node: MappedFile.Node.Index,
    offset: u64,
    target: Reloc.Target,
    addend: i64,
    @"type": MachineRelocType,
) (Error || error{ UnknownRelocation, NonStaticRelocation, UnimplementedRelocation })!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    switch (elf.ehdrType()) {
        .REL => {
            const target_symbol = try target.getOrCreateSymbol(elf);
            const rela_shndx = elf.getNodeShndx(node).ptr(elf).rela.shndx;
            const rela_index = rela_shndx.relaAddOneAssumeCapacity(elf, .{
                .type = @"type",
                // This field needs to equal the offset into the section, which is *not* necessarily
                // the same thing as our `offset`, which is the offset into `node`. We could compute
                // the section offset now, but there's no point, because `flushMovedNodeRelocs` will
                // eventually do it for us anyway, so just init to 0.
                .offset = 0,
                .raw_sym_index = @backingInt(target_symbol.index(elf)),
                .addend = addend,
            });
            const ri: Reloc.Index = @fromBackingInt(@intCast(elf.relocs.items.len));
            const first_target_reloc = target.firstReloc(elf);
            const next = first_target_reloc.*;
            first_target_reloc.* = ri;
            if (next != .none) next.ptr(elf).prev = ri;
            elf.relocs.appendAssumeCapacity(.{
                .node = node,
                .offset = offset,
                .bits = .{
                    .deleted = false,
                    .target_tag = target,
                    .type = .none,
                    .result = .ok,
                    .relaxation = .none,
                },
                .target_payload = switch (target) {
                    inline else => |payload, tag| @unionInit(
                        Reloc.Target.Payload,
                        @tagName(tag),
                        payload,
                    ),
                },
                .addend = .{ .signed = addend },
                .next = next,
                .prev = .none,
                .rela_index = rela_index.toOptional(),
            });
            ri.ptr(elf).apply(elf);
        },
        .DYN, .EXEC => {
            const start = elf.relocs.items.len;
            try elf.addImageReloc(node, offset, target, addend, @"type");
            if (elf.options.emit_relocs and elf.relocs.items.len > start) {
                const gpa = elf.base.comp.gpa;
                // Those before did not come this way.
                try elf.raw_reloc_types.appendNTimes(gpa, Reloc.no_raw_type, start - elf.raw_reloc_types.items.len);
                try elf.raw_reloc_types.append(gpa, @"type".unwrap(elf));
            }
        },
    }
}
fn addImageReloc(
    elf: *Elf,
    node: MappedFile.Node.Index,
    offset: u64,
    target: Reloc.Target,
    addend: i64,
    @"type": MachineRelocType,
) (Error || error{ UnknownRelocation, NonStaticRelocation, UnimplementedRelocation })!void {
    switch (elf.ehdrType()) {
        .REL => unreachable,
        .DYN, .EXEC => switch (elf.ehdrMachine()) {
            .AARCH64 => switch (@"type".AARCH64) {
                .NONE => {},
                _ => return error.UnknownRelocation,
                else => return error.UnimplementedRelocation,
            },
            .LOONGARCH => rel_type: switch (@"type".LARCH) {
                .NONE => {},
                _ => return error.UnknownRelocation,

                .COPY,
                .JUMP_SLOT,
                .RELATIVE,
                .IRELATIVE,
                => return error.NonStaticRelocation,

                else => return error.UnimplementedRelocation,

                // These relocations signal that certain relaxations are legal, but this linker does
                // not yet implement relaxation, so these are ignored.
                .RELAX, .TLS_LE_ADD_R => {},

                // Relaxable versions of other relocations. Since we don't yet implement relaxation,
                // just use the handling for the non-relaxable versions.
                .TLS_LE_LO12_R => continue :rel_type .TLS_LE_LO12,
                .TLS_LE_HI20_R => continue :rel_type .TLS_LE_HI20,

                // zig fmt: off
                .@"32"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32",        .cast = .unsigned, .shift = .@"0" })),
                .@"64"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"64",        .cast = .unsigned, .shift = .@"0" })),
                .@"32_PCREL"  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32",        .cast = .signed,   .shift = .@"0" })),
                .@"64_PCREL"  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"64",        .cast = .signed,   .shift = .@"0" })),
                .ABS_LO12     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[21:10]", .cast = .trunc,    .shift = .@"0" })),
                .ABS_HI20     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"12" })),
                .ABS64_LO20   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"32" })),
                .ABS64_HI12   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[21:10]", .cast = .unsigned, .shift = .@"52" })),
                .PCALA_LO12   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[21:10]", .cast = .trunc,    .shift = .@"0" })),
                .PCALA_HI20   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_pcala_hi20)),
                .PCALA64_LO20 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_pcala64_lo20)),
                .PCALA64_HI12 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_pcala64_hi12)),

                .B16    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32[25:10]", .cast = .signed, .shift = .@"2_exact" })),
                .B21    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_b21)),
                .B26    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_b26)),
                .CALL36 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_call36)),

                .TLS_LE_LO12   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32[21:10]", .cast = .trunc,    .shift = .@"0" })),
                .TLS_LE_HI20   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"12" })),
                .TLS_LE64_LO20 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"32" })),
                .TLS_LE64_HI12 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32[21:10]", .cast = .unsigned, .shift = .@"52" })),

                .TLS_IE_PC_LO12 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_tpoff, .{ .dest = .@"32[21:10]", .cast = .trunc, .shift = .@"0" })),
                .TLS_IE_PC_HI20 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_got_tpoff_pcala_hi20)),

                .GOT_PC_LO12   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_symbol, .{ .dest = .@"32[21:10]", .cast = .trunc, .shift = .@"0" })),
                .GOT_PC_HI20   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_got_pcala_hi20)),
                .GOT64_PC_LO20 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_got_pcala64_lo20)),
                .GOT64_PC_HI12 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.larch_got_pcala64_hi12)),
                .GOT_LO12      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_symbol, .{ .dest = .@"32[21:10]", .cast = .trunc,    .shift = .@"0" })),
                .GOT_HI20      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_symbol, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"12" })),
                .GOT64_LO20    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_symbol, .{ .dest = .@"32[24:5]",  .cast = .trunc,    .shift = .@"32" })),
                .GOT64_HI12    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_symbol, .{ .dest = .@"32[21:10]", .cast = .unsigned, .shift = .@"52" })),
                // zig fmt: on
            },
            .PPC64 => switch (@"type".PPC64) {
                .NONE => {},
                // These mark instructions for a change of the TLS model, which is not made.
                .TLS, .TLSGD, .TLSLD => {},
                _ => return error.UnknownRelocation,
                .COPY, .GLOB_DAT, .JMP_SLOT, .RELATIVE, .DTPMOD64 => return error.NonStaticRelocation,
                else => return error.UnimplementedRelocation,
                .ADDR32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .ADDR64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .UADDR64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .REL32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .REL64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .TPREL64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .DTPREL64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .ADDR16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs })),
                .ADDR16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .lo })),
                .ADDR16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .hi })),
                .ADDR16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .ha })),
                .REL16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .rel })),
                .REL16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .rel, .part = .lo })),
                .REL16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .rel, .part = .hi })),
                .REL16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .rel, .part = .ha })),
                .GOT16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got })),
                .GOT16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got, .part = .lo })),
                .GOT16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got, .part = .hi })),
                .GOT16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got, .part = .ha })),
                .TPREL16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff })),
                .TPREL16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .lo })),
                .TPREL16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .hi })),
                .TPREL16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .ha })),
                .DTPREL16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .dtpoff })),
                .DTPREL16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .dtpoff, .part = .lo })),
                .DTPREL16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .dtpoff, .part = .hi })),
                .DTPREL16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .dtpoff, .part = .ha })),
                .GOT_TLSGD16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd })),
                .GOT_TLSGD16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .lo })),
                .GOT_TLSGD16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .hi })),
                .GOT_TLSGD16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .ha })),
                .GOT_TLSLD16 => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd })),
                .GOT_TLSLD16_LO => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .lo })),
                .GOT_TLSLD16_HI => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .hi })),
                .GOT_TLSLD16_HA => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .ha })),
                .TOC16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .toc })),
                .TOC16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .toc, .part = .lo })),
                .TOC16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .toc, .part = .hi })),
                .TOC16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .toc, .part = .ha })),
                .ADDR16_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .field = .ds })),
                .ADDR16_LO_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .lo, .field = .ds })),
                .GOT16_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got, .field = .ds })),
                .GOT16_LO_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got, .part = .lo, .field = .ds })),
                .TOC16_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .toc, .field = .ds })),
                .TOC16_LO_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .toc, .part = .lo, .field = .ds })),
                .TPREL16_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .field = .ds })),
                .TPREL16_LO_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .lo, .field = .ds })),
                .DTPREL16_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .dtpoff, .field = .ds })),
                .DTPREL16_LO_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .dtpoff, .part = .lo, .field = .ds })),
                .GOT_TPREL16_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tpoff, .field = .ds })),
                .GOT_TPREL16_LO_DS => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tpoff, .part = .lo, .field = .ds })),
                .GOT_TPREL16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tpoff, .part = .hi })),
                .GOT_TPREL16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tpoff, .part = .ha })),
                .ADDR16_HIGHER => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .higher })),
                .ADDR16_HIGHERA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .highera })),
                .ADDR16_HIGHEST => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .highest })),
                .ADDR16_HIGHESTA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .highesta })),
                .TPREL16_HIGHER => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .higher })),
                .TPREL16_HIGHERA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .highera })),
                .TPREL16_HIGHEST => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .highest })),
                .TPREL16_HIGHESTA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .highesta })),
                .ADDR16_HIGH => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .high })),
                .ADDR16_HIGHA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .higha })),
                .TOC => try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend + ppc_toc_bias }, .simple(.abs, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .REL24 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .branch, .field = .b24 })),
                .REL14 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .branch, .field = .b14 })),
                .ADDR14 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .field = .b14 })),
            },
            .PPC => switch (@"type".PPC) {
                .NONE => {},
                .TLS, .TLSGD, .TLSLD => {},
                _ => return error.UnknownRelocation,
                .COPY, .GLOB_DAT, .JMP_SLOT, .RELATIVE, .DTPMOD32 => return error.NonStaticRelocation,
                else => return error.UnimplementedRelocation,
                .ADDR32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .REL32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .TPREL32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .DTPREL32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .ADDR16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs })),
                .ADDR16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .lo })),
                .ADDR16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .hi })),
                .ADDR16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .part = .ha })),
                .REL16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .rel })),
                .REL16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .rel, .part = .lo })),
                .REL16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .rel, .part = .hi })),
                .REL16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .rel, .part = .ha })),
                .GOT16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got })),
                .GOT16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got, .part = .lo })),
                .GOT16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got, .part = .hi })),
                .GOT16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got, .part = .ha })),
                .TPREL16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff })),
                .TPREL16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .lo })),
                .TPREL16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .hi })),
                .TPREL16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .tpoff, .part = .ha })),
                .DTPREL16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .dtpoff })),
                .DTPREL16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .dtpoff, .part = .lo })),
                .DTPREL16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .dtpoff, .part = .hi })),
                .DTPREL16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .dtpoff, .part = .ha })),
                .GOT_TLSGD16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd })),
                .GOT_TLSGD16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .lo })),
                .GOT_TLSGD16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .hi })),
                .GOT_TLSGD16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .ha })),
                .GOT_TLSLD16 => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd })),
                .GOT_TLSLD16_LO => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .lo })),
                .GOT_TLSLD16_HI => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .hi })),
                .GOT_TLSLD16_HA => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .ppcType(.{ .of = .got_tlsgd, .part = .ha })),
                .GOT_TPREL16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tpoff })),
                .GOT_TPREL16_LO => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tpoff, .part = .lo })),
                .GOT_TPREL16_HI => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tpoff, .part = .hi })),
                .GOT_TPREL16_HA => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .got_tpoff, .part = .ha })),
                .REL24 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .branch, .field = .b24 })),
                .PLTREL24 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = 0 }, .ppcType(.{ .of = .branch, .field = .b24 })),
                .LOCAL24PC => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .rel, .field = .b24 })),
                .REL14 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .branch, .field = .b14 })),
                .ADDR14 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .ppcType(.{ .of = .abs, .field = .b14 })),
            },
            .@"68K" => {
                // Of the table itself this is the distance, not that of an entry with its address.
                const table = elf.got_symbol != Symbol.Id.null and target == .symbol and target.symbol == elf.got_symbol;
                switch (@"type".@"68K") {
                    // The last two are hints about virtual tables.
                    .NONE, .GNU_VTINHERIT, .GNU_VTENTRY => {},
                    _ => return error.UnknownRelocation,
                    .COPY, .GLOB_DAT, .JMP_SLOT, .RELATIVE, .TLS_DTPMOD32, .TLS_DTPREL32, .TLS_TPREL32 => return error.NonStaticRelocation,
                    // From the table to an entry of the PLT: no compiler asks for it.
                    .PLT32O, .PLT16O, .PLT8O => return error.UnimplementedRelocation,
                    .@"32" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .@"16" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                    .@"8" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                    .PC32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .PC16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                    .PC8 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                    .PLT32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .PLT16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                    .PLT8 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                    .GOT32 => if (table) try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })) else try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_symbol, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .GOT16 => if (table) try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })) else try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_symbol, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                    .GOT8 => if (table) try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })) else try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_symbol, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                    .GOT32O => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .GOT16O => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                    .GOT8O => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                    .TLS_GD32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .TLS_GD16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                    .TLS_GD8 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                    .TLS_LDM32 => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .TLS_LDM16 => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                    .TLS_LDM8 => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                    .TLS_LDO32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .TLS_LDO16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                    .TLS_LDO8 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                    .TLS_IE32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .TLS_IE16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                    .TLS_IE8 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                    .TLS_LE32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .TLS_LE16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                    .TLS_LE8 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                }
            },
            .RISCV => switch (@"type".RISCV) {
                .NONE => {},
                _ => return error.UnknownRelocation,
                else => return error.UnimplementedRelocation,
            },
            // For SPARC, only the 8 lower bits represent the type. See the `R_SPARC_OLO10` prong below for more info.
            .SPARCV9, .SPARC => switch (@as(std.elf.R_SPARC, @fromBackingInt(@as(u8, @truncate(@backingInt(@"type".SPARC)))))) {
                .NONE => {},
                _ => return error.UnknownRelocation,

                .COPY,
                .GLOB_DAT,
                .JMP_SLOT,
                .RELATIVE,
                .IRELATIVE,
                .TLS_DTPMOD32,
                .TLS_DTPMOD64,
                .TLS_TPOFF32,
                .TLS_TPOFF64,
                => return error.NonStaticRelocation,

                // Nobody seems to support these.
                .HIPLT22,
                .LOPLT10,
                .PCPLT22,
                .PCPLT10,
                => return error.UnimplementedRelocation,

                // Does not patch any bytes. Together with `STT.SPARC_REGISTER`, this is used to indicate that an object
                // file owns a global register and what value it should be initialized to. I don't think this sees any
                // real-world use.
                .REGISTER => return error.UnimplementedRelocation,

                // These need similar handling to `R_X86_64_GOTOFF64`. No compiler seems to emit them though.
                .GOTDATA_HIX22,
                .GOTDATA_LOX10,
                => return error.UnimplementedRelocation,

                // These relocations signal that certain relaxations are legal, but this linker does
                // not yet implement relaxation, so these are ignored.
                .GOTDATA_OP,
                .TLS_GD_ADD,
                .TLS_LDM_ADD,
                .TLS_LDO_ADD,
                .TLS_IE_LD,
                .TLS_IE_LDX,
                .TLS_IE_ADD,
                => {},

                // zig fmt: off
                .@"8"         => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"8",  .cast = .unsigned, .shift = .@"0" })),
                .@"16", .UA16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"16", .cast = .unsigned, .shift = .@"0" })),
                .@"32", .UA32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .@"64", .UA64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),

                .@"5"         => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[4:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"6"         => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[5:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"7"         => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[6:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"10"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[9:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"11"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[10:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"13"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[12:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"22"        => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"0" })),

                .DISP8  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"8",  .cast = .signed, .shift = .@"0" })),
                .DISP16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                .DISP32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .DISP64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),

                .SIZE32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.size, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .SIZE64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.size, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),

                .PCPLT32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .PLT32   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltabs, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .PLT64   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltabs, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),

                .WDISP10          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_wdisp10)),
                .WDISP16          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_wdisp16)),
                .WDISP19          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32[18:0]", .cast = .signed,   .shift = .@"2_exact" })),
                .WDISP22          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32[21:0]", .cast = .signed,   .shift = .@"2_exact" })),
                .WDISP30, .WPLT30 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32[29:0]", .cast = .signed,   .shift = .@"2_exact" })),
                .PC22             => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"32[21:0]", .cast = .signed,   .shift = .@"10" })),
                .PC_LM22          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"32[21:0]", .cast = .trunc,    .shift = .@"10" })),
                .PC_HH22          => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"42" })),
                .HI22             => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"10" })),
                .LM22             => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[21:0]", .cast = .trunc,    .shift = .@"10" })),
                .HH22             => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"42" })),
                .HIX22            => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_hix22)),
                .H34              => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"12" })),
                .H44              => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[21:0]", .cast = .unsigned, .shift = .@"22" })),
                .M44              => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32[9:0]",  .cast = .trunc,    .shift = .@"12" })),

                .TLS_LDO_HIX22 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32[21:0]", .cast = .trunc, .shift = .@"10" })),
                .TLS_LE_HIX22  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_le_hix22)),
                .TLS_DTPOFF32  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .TLS_DTPOFF64  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),

                .GOT13            => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32[12:0]", .cast = .unsigned, .shift = .@"0" })),
                .GOT22            => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32[21:0]", .cast = .trunc,    .shift = .@"10" })),
                .GOTDATA_OP_LOX10 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_got_op_lox10)),
                .GOTDATA_OP_HIX22 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sparc_got_op_hix22)),
                .TLS_GD_HI22      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32[21:0]", .cast = .trunc, .shift = .@"10" })),
                .TLS_LDM_HI22     => try elf.addRelocAssumeCapacityInner(node, offset, .null,  .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32[21:0]", .cast = .trunc, .shift = .@"10" })),
                .TLS_IE_HI22      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"32[21:0]", .cast = .trunc, .shift = .@"10" })),
                // zig fmt: on

                .TLS_GD_CALL, .TLS_LDM_CALL => try elf.addRelocAssumeCapacityInner(node, offset, .{ .symbol = try elf.externSymbolInner(.{
                    .lib_name = null,
                    .name = "__tls_get_addr",
                    .type = .FUNC,
                }) }, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32[29:0]", .cast = .signed, .shift = .@"2_exact" })),

                // `R_SPARC_OLO10` packs a secondary addend into the upper 24 bits. Conceptually, this relocation is
                // just `R_SPARC_LO10` (with `r_addend`) + `R_SPARC_13` (with `r_info` addend) applied in sequence. We
                // can neatly fit both into the single `addend` value, to be handled by `SymbolReloc.Special.applyInner`.
                .OLO10 => |t| try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .sparc_olo10 = .{
                    .a = @truncate(@as(u64, @bitCast(addend))),
                    .o = @truncate(@as(i32, @bitCast(@backingInt(t) >> 8))),
                } }, .special(.sparc_olo10)),

                // The following relocations are all represented by the ABI as writing to a 13 bit
                // field (32[12:0]), but masking out some bits of the value. To simplify our logic
                // for applying relocations, we split this action up: we create a relocation writing
                // to the 10--12 bit long field which is actually variable, and queue a one-shot
                // task to set the constant bits. We can't just write the bits now unfortunately
                // because they may be in an input section which has not yet been loaded.
                .PC10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .PC_HM10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"32" }));
                },
                .LO10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .HM10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"32" }));
                },
                .LOX10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b111" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .L44 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:12] = 0b0" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32[11:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .TLS_LDO_LOX10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .TLS_LE_LOX10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b111" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .GOT10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .TLS_GD_LO10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .TLS_LDM_LO10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
                .TLS_IE_LO10 => {
                    try elf.one_shot_fixups.append(elf.base.comp.gpa, .{ .node = node, .offset = offset, .action = .@"32[12:10] = 0b000" });
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"32[9:0]", .cast = .trunc, .shift = .@"0" }));
                },
            },
            .X86_64 => rel_type: switch (@"type".X86_64) {
                .NONE => {},
                _ => return error.UnknownRelocation,

                .COPY,
                .GLOB_DAT,
                .JUMP_SLOT,
                .RELATIVE64,
                .RELATIVE,
                .IRELATIVE,
                .DTPMOD64,
                .TLSDESC,
                => return error.NonStaticRelocation,

                // TODO: these are the address of an arbitrary symbol (or PLT entry) relative to the
                // base of the GOT, which is quite annoying. Luckily, they seem to be rare, so I'm
                // probably just going to introduce a set (ArrayHashMap) of SymbolReloc.Index which
                // need to be re-applied whenever the GOT moves.
                .GOTOFF64 => return error.UnimplementedRelocation, // offset of symbol from GOT base
                .PLTOFF64 => return error.UnimplementedRelocation, // offset of PLT entry from GOT base (yes, I know, the name is stupid)

                // TODO: figure out how to do relaxations

                // Relaxable versions of other relocations. Since we don't yet implement relaxation,
                // just use the handling for the non-relaxable versions.
                .GOTPCRELX, .REX_GOTPCRELX => continue :rel_type .GOTPCREL,

                // This relocation was a historical attempt to help linkers optimize uses of symbols
                // which have both GOT entries and PLT entries, by encouraging the linker to create
                // a `.got.plt` entry instead of a `.got` entry. This makes no sense, because the
                // linker already has sufficient knowledge to do that optimization, while compilers
                // actually do *not* have sufficient knowledge (since the PLT and GOT relocations
                // may not be in the same compilation unit). This relocation has since been removed
                // from the psABI, but just in case it appears, we can easily support it by just
                // disregarding the PLT stuff and lowering to a normal GOT entry.
                //
                // More details: https://sourceware.org/pipermail/binutils/2014-November/086548.html
                .GOTPLT64 => continue :rel_type .GOT64,

                // zig fmt: off
                .@"8"     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"8",  .cast = .unsigned, .shift = .@"0" })),
                .@"16"    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"16", .cast = .unsigned, .shift = .@"0" })),
                .@"32"    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .@"32S"   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .@"64"    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs,    .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .PC8      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"8",  .cast = .signed,   .shift = .@"0" })),
                .PC16     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"16", .cast = .signed,   .shift = .@"0" })),
                .PC32     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .PC64     => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel,    .{ .dest = .@"64", .cast = .signed,   .shift = .@"0" })),
                .PLT32    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .SIZE32   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.size,   .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .SIZE64   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.size,   .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .DTPOFF32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .DTPOFF64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .TPOFF32  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff,  .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .TPOFF64  => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff,  .{ .dest = .@"64", .cast = .signed,   .shift = .@"0" })),

                .GOT32      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .GOT64      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .GOTPCREL   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_symbol, .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .GOTPCREL64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_symbol, .{ .dest = .@"64", .cast = .signed,   .shift = .@"0" })),
                .TLSGD      => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_tlsgd,  .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .TLSLD      => try elf.addRelocAssumeCapacityInner(node, offset, .null,  .{ .signed = addend }, .simple(.gotrel_tlsgd,  .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),
                .GOTTPOFF   => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_tpoff,  .{ .dest = .@"32", .cast = .signed,   .shift = .@"0" })),

                .GOTPC64 => try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .GOTPC32 => try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),

                .GOTPC32_TLSDESC => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed   = addend }, .special(.x86_64_gotpc32_tlsdesc)),
                .TLSDESC_CALL    => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .unsigned = 0      }, .special(.x86_64_tlsdesc_call   )),
                // zig fmt: on
            },
            // Addresses are taken modulo 2^32, as the processor does.
            .@"386" => switch (@"type".@"386") {
                .NONE => {},
                _ => return error.UnknownRelocation,
                .COPY,
                .GLOB_DAT,
                .JMP_SLOT,
                .RELATIVE,
                .IRELATIVE,
                .TLS_TPOFF,
                .TLS_DTPMOD32,
                .TLS_DTPOFF32,
                .TLS_TPOFF32,
                => return error.NonStaticRelocation,
                // `TLS_LE_32` and `TLS_IE_32` are the old forms with the opposite sign.
                .@"32PLT",
                .TLS_LE_32,
                .TLS_IE_32,
                .TLS_GOTDESC,
                .TLS_DESC_CALL,
                .TLS_DESC,
                => return error.UnimplementedRelocation,
                .@"32" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .@"16" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"16", .cast = .unsigned, .shift = .@"0" })),
                .@"8" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"8", .cast = .unsigned, .shift = .@"0" })),
                .PC32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .PC16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                .PC8 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"8", .cast = .signed, .shift = .@"0" })),
                .PLT32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .SIZE32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.size, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .GOT32, .GOT32X => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.i386_got32)),
                .GOTOFF => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.i386_gotoff)),
                .GOTPC => try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .TLS_LE => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .TLS_IE => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_tpoff, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .TLS_GOTIE => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .TLS_GD => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .TLS_LDM => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .TLS_LDO_32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
            },
            .MIPS => {
                const a: Reloc.Addend = .{ .signed = addend };
                const cast = @as(@FieldType(Reloc.Type.Simple, "cast"), if (elf.identClass() == .@"32") .trunc else .unsigned);
                if (elf.mips_gp_disp != Symbol.Id.null and target == .symbol and target.symbol == elf.mips_gp_disp) switch (@"type".MIPS) {
                    .HI16 => return elf.addRelocAssumeCapacityInner(node, offset, target, a, .special(.mips_gpdisp_hi)),
                    .LO16 => return elf.addRelocAssumeCapacityInner(node, offset, target, a, .special(.mips_gpdisp_lo)),
                    else => return error.UnimplementedRelocation,
                };
                const local = switch (target) {
                    .symbol => |id| id.kind == .local,
                    .section, .node => true,
                };
                switch (@"type".MIPS) {
                    // `JALR` marks a call that could be a direct one.
                    .NONE, .JALR => {},
                    .COPY,
                    .GLOB_DAT,
                    .JUMP_SLOT,
                    .REL32,
                    .REL32_64,
                    .TLS_DTPMOD32,
                    .TLS_DTPMOD64,
                    => return error.NonStaticRelocation,
                    .@"32" => try elf.addRelocAssumeCapacityInner(node, offset, target, a, .simple(.abs, .{ .dest = .@"32", .cast = cast, .shift = .@"0" })),
                    .@"64" => try elf.addRelocAssumeCapacityInner(node, offset, target, a, .simple(.abs, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                    .PC32 => try elf.addRelocAssumeCapacityInner(node, offset, target, a, .simple(.rel, .{ .dest = .@"32", .cast = if (cast == .trunc) .trunc else .signed, .shift = .@"0" })),
                    .TLS_DTPREL32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend - link.mips.dtp_offset }, .simple(.dtpoff, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .TLS_DTPREL64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend - link.mips.dtp_offset }, .simple(.dtpoff, .{ .dest = .@"64", .cast = .trunc, .shift = .@"0" })),
                    .TLS_TPREL32 => try elf.addRelocAssumeCapacityInner(node, offset, target, a, .simple(.tpoff, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                    .TLS_TPREL64 => try elf.addRelocAssumeCapacityInner(node, offset, target, a, .simple(.tpoff, .{ .dest = .@"64", .cast = .trunc, .shift = .@"0" })),
                    .GOT_PAGE => if (local) {
                        const page = (addend +% 0x8000) & ~@as(i64, 0xffff);
                        try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = page }, .special(.mips_got_sum));
                    } else {
                        // Somebody else may define it: the entry has its address, and `GOT_OFST` the rest.
                        if (std.math.cast(i16, addend) == null) return error.UnimplementedRelocation;
                        try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = 0 }, .special(.mips_got));
                    },
                    .GOT_OFST => {
                        if (!local and std.math.cast(i16, addend) == null) return error.UnimplementedRelocation;
                        try elf.addRelocAssumeCapacityInner(node, offset, target, a, .special(.mips_ofst));
                    },
                    .GOT_DISP, .CALL16 => if (addend == 0 and target == .symbol)
                        try elf.addRelocAssumeCapacityInner(node, offset, target, a, .special(.mips_got))
                    else if (local)
                        try elf.addRelocAssumeCapacityInner(node, offset, target, a, .special(.mips_got_sum))
                    else
                        return error.UnimplementedRelocation,
                    .GOT_HI16, .GOT_LO16, .CALL_HI16, .CALL_LO16, .TLS_GD, .TLS_GOTTPREL => |kind| {
                        if (addend != 0 or target != .symbol) return error.UnimplementedRelocation;
                        try elf.addRelocAssumeCapacityInner(node, offset, target, a, .special(.fromMips(link.mips.kind(kind).?)));
                    },
                    .TLS_LDM => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = 0 }, .special(.mips_got_gd)),
                    // `link.mips.complete` replaces it: what it means depends on the `LO16` behind it.
                    .GOT16 => return error.UnimplementedRelocation,
                    _ => return error.UnknownRelocation,
                    else => |kind| try elf.addRelocAssumeCapacityInner(node, offset, target, a, .special(.fromMips(
                        link.mips.kind(kind) orelse return error.UnimplementedRelocation,
                    ))),
                }
            },
            .S390 => switch (@"type".S390) {
                .NONE => {},
                // These mark instructions for a change of the TLS model, which is not made.
                .TLS_LOAD, .TLS_GDCALL, .TLS_LDCALL => {},
                _ => return error.UnknownRelocation,
                .COPY,
                .GLOB_DAT,
                .JMP_SLOT,
                .RELATIVE,
                .IRELATIVE,
                .TLS_DTPMOD,
                .TLS_DTPOFF,
                .TLS_TPOFF,
                => return error.NonStaticRelocation,
                .@"20",
                .GOTOFF16,
                .GOTOFF32,
                .PLTOFF16,
                .PLTOFF32,
                .PLTOFF64,
                .PC12DBL,
                .PLT12DBL,
                .PC24DBL,
                .PLT24DBL,
                => return error.UnimplementedRelocation,
                .@"8" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"8", .cast = .unsigned, .shift = .@"0" })),
                .@"12" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"16[11:0]", .cast = .unsigned, .shift = .@"0" })),
                .@"16" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"16", .cast = .unsigned, .shift = .@"0" })),
                .@"32" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .@"64" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .PC16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                .PC32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .PC64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .PC16DBL => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"16", .cast = .signed, .shift = .@"1_exact" })),
                .PC32DBL => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .signed, .shift = .@"1_exact" })),
                .PLT32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .PLT64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .PLT16DBL => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"16", .cast = .signed, .shift = .@"1_exact" })),
                .PLT32DBL => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.pltrel, .{ .dest = .@"32", .cast = .signed, .shift = .@"1_exact" })),
                .GOTPC => try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .GOTPCDBL => try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .signed, .shift = .@"1_exact" })),
                .GOT12, .GOTPLT12 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"16[11:0]", .cast = .unsigned, .shift = .@"0" })),
                .GOT16, .GOTPLT16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"16", .cast = .signed, .shift = .@"0" })),
                .GOT32, .GOTPLT32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .GOT64, .GOTPLT64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .GOTENT, .GOTPLTENT => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_symbol, .{ .dest = .@"32", .cast = .signed, .shift = .@"1_exact" })),
                .TLS_GD32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .TLS_GD64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .TLS_LDM32 => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .TLS_LDM64 => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .simple(.gotoff_tlsgd, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .TLS_GOTIE12 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"16[11:0]", .cast = .unsigned, .shift = .@"0" })),
                .TLS_GOTIE32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .TLS_GOTIE64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_tpoff, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .TLS_IE32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_tpoff, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .TLS_IE64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotabs_tpoff, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .TLS_IEENT => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_tpoff, .{ .dest = .@"32", .cast = .signed, .shift = .@"1_exact" })),
                .TLS_LE32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32", .cast = .signed, .shift = .@"0" })),
                .TLS_LE64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"64", .cast = .signed, .shift = .@"0" })),
                .TLS_LDO32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                .TLS_LDO64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                .GOT20, .GOTPLT20 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.s390_got20)),
                .TLS_GOTIE20 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.s390_gotie20)),
                .GOTOFF64 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.s390_gotoff64)),
            },
            // Addresses are taken modulo 2^32, as the processor does. A Thumb function's has its
            // lowest bit set, as symbols have it.
            .ARM => rel_type: switch (@"type".ARM) {
                // `V4BX` marks a `bx` for processors that have none.
                .NONE, .V4BX => {},
                _ => return error.UnknownRelocation,
                .COPY,
                .GLOB_DAT,
                .JUMP_SLOT,
                .RELATIVE,
                .IRELATIVE,
                .TLS_DTPMOD32,
                .TLS_DTPOFF32,
                .TLS_TPOFF32,
                => return error.NonStaticRelocation,
                // An entry of `.init_array`; and one of the unwinder's tables, on Linux.
                .TARGET1, .ABS32_NOI => continue :rel_type .ABS32,
                .TARGET2 => continue :rel_type .GOT_PREL,
                .REL32_NOI => continue :rel_type .REL32,
                .ABS32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .ABS16 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"16", .cast = .unsigned, .shift = .@"0" })),
                .ABS8 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"8", .cast = .unsigned, .shift = .@"0" })),
                .REL32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .BASE_PREL => try elf.addRelocAssumeCapacityInner(node, offset, .{ .section = elf.shndx.got }, .{ .signed = addend }, .simple(.rel, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .GOT_BREL => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotoff_symbol, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .GOT_PREL => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_symbol, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .TLS_GD32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_tlsgd, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .TLS_LDM32 => try elf.addRelocAssumeCapacityInner(node, offset, .null, .{ .signed = addend }, .simple(.gotrel_tlsgd, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .TLS_LDO32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.dtpoff, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .TLS_IE32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.gotrel_tpoff, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                .TLS_LE32 => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.tpoff, .{ .dest = .@"32", .cast = .trunc, .shift = .@"0" })),
                else => |x| {
                    const kind = link.arm.kind(x) orelse return error.UnimplementedRelocation;
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.fromArm(kind)));
                },
            },
            // sBPF (Solana) produces a static, relocation-free ET_DYN: because
            // the output has no `.dynamic` section, classifySymbolValue returns
            // `.static` for every symbol, so each R_SBF_* reloc is resolved to
            // `S + A` and written directly into the section contents — no
            // `.rela.dyn`/runtime relocation is emitted (design §4.4 / PC3).
            // The three types measured in a real sBPFv3 object (FEAT-001 PC2):
            //   R_SBF_64_64 (1)    : 64-bit addr split across a two-slot `lddw`
            //   R_SBF_64_ABS64 (2) : full 64-bit absolute at the data slot
            //   R_SBF_64_32 (10)   : 32-bit value in a single instruction's imm
            .BPF => switch (@"type".BPF) {
                .NONE => {},
                // The lddw immediate split (low32 -> slot1 imm, high32 -> slot2
                // imm) is the FEAT-003 `.sbf_lddw` Special action.
                .@"64_64" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sbf_lddw)),
                // Full 64-bit absolute written at the relocation offset.
                .@"64_ABS64" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"64", .cast = .unsigned, .shift = .@"0" })),
                // 32-bit value written into a single instruction's imm field.
                .@"64_32" => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" })),
                _ => {
                    if (@"type".BPF == bpf_abs32)
                        return elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .simple(.abs, .{ .dest = .@"32", .cast = .unsigned, .shift = .@"0" }));
                    if (@"type".BPF != sbf_call) return error.UnknownRelocation;
                    try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .special(.sbf_call));
                },
            },
            .AVR => switch (link.avr.size(@"type".AVR) orelse return error.UnimplementedRelocation) {
                0 => {},
                else => try elf.addRelocAssumeCapacityInner(node, offset, target, .{ .signed = addend }, .avrType(@"type".AVR)),
            },
        },
    }
}
fn addRelocAssumeCapacityInner(
    elf: *Elf,
    node: MappedFile.Node.Index,
    offset: u64,
    target: Reloc.Target,
    addend: Reloc.Addend,
    @"type": Reloc.Type,
) Error!void {
    assert(elf.ehdrType() != .REL);

    const trace = tracy.trace(@src());
    defer trace.end();

    const gpa = elf.base.comp.gpa;

    request_static_target: {
        if (elf.shndx.dynamic == .UNDEF) break :request_static_target;
        const gsi: Symbol.Global.Index = switch (target) {
            .symbol => |target_sym_id| switch (target_sym_id.unwrap()) {
                .local => break :request_static_target,
                .global => |gsi| gsi,
            },
            .section, .node => break :request_static_target, // uses a local section symbol
        };
        // The target symbol may be dynamic, in which case its value cannot be resolved statically.
        // However, there are strategies (such as copy relocations) the linker can employ which can
        // effectively convert dynamic symbols into static symbols. If statically resolving this
        // relocation would require knowing the symbol value, we can set a flag so that those
        // strategies are used when possible to make this relocation statically resolvable.
        //
        // (This `switch` should return `false` for TLS relocations, because we can't do anything
        // about TLS symbols being dynamic.)
        const want_static_value: bool = switch (@"type".target) {
            .rel, .abs => true,
            .avr => true,
            .ppc => switch (@"type".action.ppc.of) {
                .abs, .rel, .toc => true,
                .got, .got_tpoff, .got_tlsgd, .tpoff, .dtpoff, .branch => false,
            },

            .pltrel,
            .pltabs,
            .dtpoff,
            .tpoff,
            .size,
            .gotabs_symbol,
            .gotrel_symbol,
            .gotoff_symbol,
            .gotabs_tpoff,
            .gotrel_tpoff,
            .gotoff_tpoff,
            .gotabs_tlsgd,
            .gotrel_tlsgd,
            .gotoff_tlsgd,
            .gotabs_tlsdesc,
            .gotrel_tlsdesc,
            .gotoff_tlsdesc,
            => false,

            .special => switch (@"type".action.special) {
                .none => unreachable,

                .larch_pcala_hi20,
                .larch_pcala64_lo20,
                .larch_pcala64_hi12,

                .sparc_olo10,
                .sparc_hix22,
                .arm_thumb_jump11,
                .arm_thumb_jump8,
                .arm_movw_pc,
                .arm_movt_pc,
                .arm_thumb_movw_pc,
                .arm_thumb_movt_pc,
                .arm_prel31,
                .arm_movw,
                .arm_movt,
                .arm_thumb_movw,
                .arm_thumb_movt,
                .i386_gotoff,
                .s390_gotoff64,
                .mips_hi16, .mips_lo16, .mips_higher, .mips_highest, .mips_pc19, .mips_pc18,
                .mips_pchi16, .mips_pclo16, .mips_gprel16, .mips_gprel32, .mips_gprel64,
                .mips_gpneg_hi, .mips_gpneg_lo,
                => true,

                .larch_b21,
                .larch_b26,
                .larch_call36,
                .arm_branch,
                .arm_thumb_branch,
                .arm_thumb_jump19,
                .larch_got_pcala_hi20,
                .larch_got_pcala64_lo20,
                .larch_got_pcala64_hi12,
                .larch_got_tpoff_pcala_hi20,

                .sparc_le_hix22,
                .sbf_lddw,
                .i386_got32,
                .s390_got20,
                .s390_gotie20,
                .sbf_call,
                .sparc_wdisp10,
                .sparc_wdisp16,
                .sparc_got_op_lox10,
                .sparc_got_op_hix22,
                .mips_jump26, .mips_pc16, .mips_pc21, .mips_pc26, .mips_gpdisp_hi, .mips_gpdisp_lo,
                .mips_got, .mips_got_hi, .mips_got_lo, .mips_got_sum, .mips_got_tprel,
                .mips_got_gd, .mips_ofst, .mips_tprel_hi, .mips_tprel_lo, .mips_dtprel_hi,
                .mips_dtprel_lo,

                .x86_64_gotpc32_tlsdesc,
                .x86_64_tlsdesc_call,
                => false,
            },
        };
        if (!want_static_value) break :request_static_target;
        // Entries of the PLT only work in programs at fixed addresses, and so does this.
        if (elf.ehdrMachine() == .MIPS and elf.ehdrType() != .EXEC) break :request_static_target;

        if (!gsi.ptr(elf).status.want_static_value) {
            gsi.ptr(elf).status.want_static_value = true;
            try elf.updateGlobalDynamic(gsi, false);
        }
    }

    if (@"type".needsGotEntry()) |got_kind| {
        const new_index: usize, const new_len: u32 = switch (got_kind) {
            .symbol => new: {
                const gop = try elf.got.getOrPut(gpa, .{ .symbol = target.symbol });
                if (gop.found_existing) break :new .{ 0, 0 };
                gop.value_ptr.* = .none;
                break :new .{ gop.index, 1 };
            },
            .sum => new: {
                const gop = try elf.got.getOrPut(gpa, .{ .sum = .{ .target = target, .addend = addend.signed } });
                if (gop.found_existing) break :new .{ 0, 0 };
                gop.value_ptr.* = .none;
                break :new .{ gop.index, 1 };
            },
            .tpoff => new: {
                const gop = try elf.got.getOrPut(gpa, .{ .tpoff = target.symbol });
                if (gop.found_existing) break :new .{ 0, 0 };
                gop.value_ptr.* = .none;
                break :new .{ gop.index, 1 };
            },
            .tlsgd => new: {
                try elf.got.ensureUnusedCapacity(gpa, 2);
                const gop = elf.got.getOrPutAssumeCapacity(.{ .tlsgd0 = target.symbol });
                if (gop.found_existing) break :new .{ 0, 0 };
                gop.value_ptr.* = .none;
                elf.got.putAssumeCapacityNoClobber(.{ .tlsgd1 = target.symbol }, .none);
                break :new .{ gop.index, 2 };
            },
            .tlsdesc => new: {
                try elf.got.ensureUnusedCapacity(gpa, 2);
                const gop = elf.got.getOrPutAssumeCapacity(.{ .tlsdesc0 = target.symbol });
                if (gop.found_existing) break :new .{ 0, 0 };
                gop.value_ptr.* = .none;
                elf.got.putAssumeCapacityNoClobber(.{ .tlsdesc1 = target.symbol }, .none);
                break :new .{ gop.index, 2 };
            },
        };

        switch (elf.shdrPtr(elf.shndx.got)) {
            inline else => |got_shdr, class| {
                const new_size = elf.targetLoad(&got_shdr.size) + new_len * @sizeOf(class.ElfN().Addr);
                elf.targetStore(&got_shdr.size, new_size);
                try elf.shndx.got.node(elf).ensureMinimumSize(gpa, &elf.mf, new_size);
            },
        }
        for (new_index..new_index + new_len) |got_index| {
            elf.updateGotEntry(got_index);
        }
    }

    const ri: Reloc.Index = @fromBackingInt(@intCast(elf.relocs.items.len));
    const first_target_reloc = target.firstReloc(elf);
    const next = first_target_reloc.*;
    first_target_reloc.* = ri;
    if (next != .none) next.ptr(elf).prev = ri;
    elf.relocs.appendAssumeCapacity(.{
        .node = node,
        .offset = offset,
        .target_payload = switch (target) {
            inline else => |payload, tag| @unionInit(
                Reloc.Target.Payload,
                @tagName(tag),
                payload,
            ),
        },
        .addend = addend,
        .bits = .{
            .deleted = false,
            .target_tag = target,
            .type = @"type",
            .result = .ok,
            .relaxation = .none,
        },
        .next = next,
        .prev = .none,
        .rela_index = .none,
    });
    if (@"type".dependsOnTlsSize(target, elf)) {
        try elf.tls_size_relocs.putNoClobber(gpa, ri, {});
    }
    if (@"type".dependsOnGotAddress(target, elf)) {
        try elf.got_relocs.put(gpa, ri, {});
    }
    try ri.updateDynamicReloc(elf);
    ri.ptr(elf).apply(elf);
}

fn updateGotEntry(elf: *Elf, got_index: usize) void {
    assert(elf.ehdrType() != .REL);
    const entry_value: union(enum) {
        unsigned: u64,
        signed: i64,
        reloc: struct {
            type: MachineRelocType,
            dynsym_index: u32,
            addend: i64,
        },
    } = switch (elf.got.keys()[got_index]) {
        .reserved => |i| .{ .unsigned = if (elf.ehdrMachine() == .MIPS and i == 1)
            @as(u64, 1) << @intCast(@as(u8, 8) * elf.targetPtrSize() - 1)
        else if (elf.ehdrMachine() == .PPC64 and i == 0)
            elf.shndx.got.vaddr(elf) +% ppc_toc_bias
        else
            0 },
        .sum => |sum| switch (sum.target.classifyValue(elf)) {
            .static => .{ .unsigned = value: {
                const value = sum.target.value(elf) +% @as(u64, @bitCast(sum.addend));
                break :value if (elf.targetPtrSize() == 4) @as(u32, @truncate(value)) else value;
            } },
            .static_relative => .{ .reloc = .{
                .type = .relative(elf),
                .dynsym_index = 0,
                .addend = @bitCast(sum.target.value(elf) +% @as(u64, @bitCast(sum.addend))),
            } },
            .dynamic => unreachable, // not for global symbols
        },
        .symbol => |sym| switch (sym.classifyValue(elf)) {
            .static => .{ .unsigned = sym.value(elf) },
            .static_relative => .{ .reloc = .{
                .type = .relative(elf),
                .dynsym_index = 0,
                .addend = @bitCast(sym.value(elf)),
            } },
            .dynamic => .{ .reloc = .{
                .type = .globDat(elf),
                .dynsym_index = sym.unwrap().global.dynsymIndex(elf).?,
                .addend = 0,
            } },
        },
        .section => |shndx| if (shndx.hasRuntimeLoadAddress(elf)) .{ .reloc = .{
            .type = .relative(elf),
            .dynsym_index = 0,
            .addend = @bitCast(shndx.vaddr(elf)),
        } } else .{ .unsigned = shndx.vaddr(elf) },
        .tpoff => |symbol| val: {
            // Only the executable's per-module TLS block is at a known offset from the TLS pointer.
            if (elf.base.comp.config.output_mode == .Exe and symbol.classifyValue(elf) != .dynamic) {
                break :val .{ .signed = @bitCast(elf.tpOffset(symbol.value(elf))) };
            }
            switch (symbol.unwrap()) {
                .global => |gsi| if (gsi.dynsymIndex(elf)) |dynsym_index| {
                    // When there is a dynsym entry, just target that with no addend.
                    break :val .{ .reloc = .{
                        .type = .tpOff(elf),
                        .dynsym_index = dynsym_index,
                        .addend = 0,
                    } };
                },
                .local => {},
            }
            // Otherwise, we know the offset of the symbol into our own TLS block, so target the
            // null symbol (index 0) so we get the offset to the base of that block, and use the
            // addend to offset to the correct symbol.
            break :val .{ .reloc = .{
                .type = .tpOff(elf),
                .dynsym_index = 0,
                .addend = @intCast(symbol.value(elf)),
            } };
        },
        .tlsgd0 => |sym| switch (elf.base.comp.config.link_mode) {
            .static => val: {
                assert(elf.base.comp.config.output_mode == .Exe); // static libraries don't have GOTs
                break :val .{ .unsigned = 1 }; // TLS module ID for executable
            },
            .dynamic => .{ .reloc = .{
                .type = .dtpMod(elf),
                .dynsym_index = switch (sym) {
                    .null => 0,
                    else => switch (sym.classifyValue(elf)) {
                        .static, .static_relative => 0,
                        .dynamic => sym.unwrap().global.dynsymIndex(elf).?,
                    },
                },
                .addend = 0,
            } },
        },
        .tlsgd1 => |sym| switch (sym) {
            // The block of the module: the distances that are added to its address have the bias.
            .null => .{ .unsigned = 0 },
            else => switch (sym.classifyValue(elf)) {
                .static => .{ .signed = @bitCast(sym.value(elf) -% if (elf.ehdrMachine() == .MIPS) link.mips.dtp_offset else elf.dtpBias()) },
                .static_relative => unreachable, // TLS variables should be in TLS sections, which do not return `.static_relative`
                .dynamic => .{ .reloc = .{
                    .type = .dtpOff(elf),
                    .dynsym_index = sym.unwrap().global.dynsymIndex(elf).?,
                    .addend = 0,
                } },
            },
        },
        .tlsdesc0 => |sym| switch (sym.classifyValue(elf)) {
            .static => .{ .unsigned = 0 },
            .static_relative => unreachable,
            .dynamic => .{ .reloc = .{
                .type = .tlsDesc(elf),
                .dynsym_index = sym.unwrap().global.dynsymIndex(elf).?,
                .addend = 0,
            } },
        },
        .tlsdesc1 => .{ .unsigned = 0 },
    };

    // First, write to the GOT itself. If we're planning to use a relocation, we'll just write zeroes.
    const got_entry_addr: u64 = switch (elf.shdrPtr(elf.shndx.got)) {
        inline else => |got_shdr, class| got_entry_addr: {
            const addr_size = @sizeOf(class.ElfN().Addr);
            const offset = got_index * addr_size;
            const entry_ptr: *class.ElfN().Addr = @ptrCast(@alignCast(
                elf.shndx.got.node(elf).slice(&elf.mf)[offset..][0..addr_size],
            ));
            elf.targetStore(entry_ptr, switch (entry_value) {
                .unsigned => |x| @intCast(x),
                .signed => |x| switch (class) {
                    .NONE, _ => comptime unreachable,
                    .@"32" => @bitCast(@as(i32, @intCast(x))),
                    .@"64" => @bitCast(x),
                },
                .reloc => 0,
            });
            break :got_entry_addr elf.targetLoad(&got_shdr.addr) + offset;
        },
    };

    // Then, add or remove the relocation entry if needed.
    if (elf.shndx.dynamic == .UNDEF) {
        // There are no relocations in the output file, so there's no reloc to delete and we can't
        // add a reloc in any case. (If we *are* requesting a reloc, it'll be because the value of
        // this GOT entry is not yet known, e.g. because a symbol is currently undefined.)
        return;
    }
    if (elf.got.values()[got_index].unwrap()) |rela_index| {
        // Clear the old relocation entry (although we might immediately re-use it below).
        elf.shndx.rela_dyn.relaDeleteOne(elf, rela_index);
    }
    elf.got.values()[got_index] = switch (entry_value) {
        .unsigned, .signed => .none, // no relocation needed
        .reloc => |reloc| elf.shndx.rela_dyn.relaAddOneAssumeCapacity(elf, .{
            .type = reloc.type,
            .offset = got_entry_addr,
            .raw_sym_index = reloc.dynsym_index,
            .addend = reloc.addend,
        }).toOptional(),
    };
}

/// If `node` cannot contain dynamic relocations because it is not loaded into memory at runtime,
/// returns `.not_alloc`.
///
/// Otherwise, returns `.ok_textrel` if placing a dynamic relocation in this node requires the
/// presence of a `DT.TEXTREL` dynamic entry, or `.ok` otherwise.
fn nodeAllowsDynamicReloc(
    elf: *const Elf,
    node: MappedFile.Node.Index,
) enum { ok, ok_textrel, not_alloc } {
    const shndx = elf.getNodeShndx(node);
    const shf: std.elf.SHF = switch (elf.shdrPtr(shndx)) {
        inline else => |shdr| elf.targetLoad(&shdr.flags).shf,
    };
    if (!shf.ALLOC) return .not_alloc;
    if (!shf.WRITE) return .ok_textrel;
    return .ok;
}

pub fn updateNav(elf: *Elf, pt: Zcu.PerThread, nav_index: InternPool.Nav.Index) link.Error!void {
    elf.updateNavInner(pt, nav_index) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    try elf.updateSegmentLoadAddresses();
}
fn updateNavInner(elf: *Elf, pt: Zcu.PerThread, nav_index: InternPool.Nav.Index) Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const zcu = comp.zcu.?;
    const ip = &zcu.intern_pool;

    const nav = ip.getNav(nav_index);
    const mod = zcu.fileByIndex(nav.srcInst(ip).resolveFile(ip)).mod.?;
    switch (ip.indexToKey(nav.resolved.?.value)) {
        .@"extern" => {
            if (mod.strip or elf.ehdrMachine().debugArch(elf.ehdrType()) == null) return;
            const gi = try elf.dwarf.getGlobal(nav_index);
            const debug_info_ni = gi.ptr(&elf.dwarf).debug_info_ni.unwrap().?;
            try debug_info_ni.nextMoved(gpa, &elf.mf);
            var di_nw: MappedFile.Node.Writer = undefined;
            debug_info_ni.writer(gpa, &elf.mf, &di_nw);
            defer di_nw.deinit();
            elf.resetNodeRelocs(debug_info_ni);
            try elf.dwarf.updateExtern(pt, &di_nw, nav_index);
            gi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end;
        },
        else => if (Type.fromInterned(nav.resolved.?.type).hasRuntimeBits(zcu)) runtime: {
            const nmi = try elf.navMapIndex(zcu, nav_index);
            const zav = nmi.zav(elf);
            const lsi = zav.symbol();
            const ni = zav.node(elf);

            {
                var nw: MappedFile.Node.Writer = undefined;
                ni.writer(gpa, &elf.mf, &nw);
                defer nw.deinit();
                elf.resetNodeRelocs(ni);
                codegen.generateSymbol(
                    &elf.base,
                    pt,
                    .fromInterned(nav.resolved.?.value),
                    &nw.interface,
                    .{ .atom_index = Node.toAtom(ni) },
                ) catch |err| switch (err) {
                    else => |e| return e,
                    error.WriteFailed => return nw.err.?,
                };
                switch (elf.symPtr(lsi.index())) {
                    inline else => |sym| elf.targetStore(&sym.size, @intCast(nw.interface.end)),
                }
            }

            if (mod.strip or elf.ehdrMachine().debugArch(elf.ehdrType()) == null) break :runtime;
            const gi = try elf.dwarf.getGlobal(nav_index);
            const debug_info_ni = gi.ptr(&elf.dwarf).debug_info_ni.unwrap().?;
            try debug_info_ni.nextMoved(gpa, &elf.mf);
            var di_nw: MappedFile.Node.Writer = undefined;
            debug_info_ni.writer(gpa, &elf.mf, &di_nw);
            defer di_nw.deinit();
            elf.resetNodeRelocs(debug_info_ni);
            try elf.dwarf.updateGlobal(pt, &di_nw, elf.ehdrMachine().debugArch(elf.ehdrType()).?, lsi.id().toTypeErased(), nav_index);
            gi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end;
        } else {
            if (mod.strip or elf.ehdrMachine().debugArch(elf.ehdrType()) == null) return;
            try elf.dwarf.updateComptimeGlobal(pt, nav_index);
        },
    }

    // The NAV's node is done---now generate any UAVs or lazy code/data which the NAV needs.
    try elf.genPending(pt);
    try elf.dwarf.const_pool.flushPending(pt, .{ .elf2 = elf });
}

pub fn updateContainerType(
    elf: *Elf,
    pt: Zcu.PerThread,
    ty: InternPool.Index,
    success: bool,
) link.Error!void {
    elf.updateContainerTypeInner(pt, ty, success) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    try elf.updateSegmentLoadAddresses();
}
fn updateContainerTypeInner(
    elf: *Elf,
    pt: Zcu.PerThread,
    ty: InternPool.Index,
    success: bool,
) Error!void {
    switch (elf.base.comp.config.debug_format) {
        .strip => {},
        .dwarf => {
            try elf.dwarf.const_pool.updateContainerType(pt, .{ .elf2 = elf }, ty, success);
            try elf.dwarf.const_pool.flushPending(pt, .{ .elf2 = elf });
        },
        .code_view, .nsdi => unreachable,
    }
    if (!success) return;
    var lazy_it = elf.lazy.iterator();
    while (lazy_it.next()) |lazy| if (lazy.value.map.getIndex(ty)) |lmi| {
        if (lazy.value.pending_index <= lmi) continue;
        // This type has changed on this incremental update, so update the lazy code/data.
        try elf.genLazy(pt, .{ .kind = lazy.key, .index = @intCast(lmi) });
    };
}

pub fn addConst(
    elf: *Elf,
    _: Zcu.PerThread,
    cpi: link.ConstPool.Index,
    val: InternPool.Index,
) link.Error!void {
    switch (elf.base.comp.config.debug_format) {
        .strip => {},
        .dwarf => {
            const gpa = elf.base.comp.gpa;
            try elf.nodes.ensureUnusedCapacity(gpa, 1);
            try elf.dwarf.consts.ensureUnusedCapacity(gpa, 1);
            try elf.debug_consts.ensureUnusedCapacity(gpa, 1);
            try elf.dwarf.addConst(cpi, val, &addConstNode);
        },
        .code_view, .nsdi => unreachable,
    }
}
fn addConstNode(
    lf: *link.File,
    parent: ?Dwarf.Module.Index,
    cpi: link.ConstPool.Index,
) link.Error!MappedFile.Node.Index {
    const elf = lf.cast(.elf2).?;
    const parent_ni = if (parent) |mi|
        mi.ptr(&elf.dwarf).debug_info_ni.unwrap().?
    else
        elf.shndx.debug_info.node(elf);
    const debug_info_ni = elf.addNodeAssumeCapacity(parent_ni.addFloatingChild(lf.comp.gpa, &elf.mf, .{
        .enable_next_moved = true,
    }) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return lf.comp.link_diags.fail("failed to write output file: {t}", .{
            elf.mf.io_err.?,
        }),
    }, .{ .debug_info_const = cpi });
    elf.debug_consts.putAssumeCapacityNoClobber(cpi, .{
        .debug_info_first_target_reloc = .none,
        .debug_info_first_reloc = .none,
    });
    return debug_info_ni;
}

pub fn updateConst(
    elf: *Elf,
    pt: Zcu.PerThread,
    cpi: link.ConstPool.Index,
    val: InternPool.Index,
) link.Error!void {
    switch (val) {
        .anyerror_type => {}, // handled in `updateErrorData` instead
        else => try elf.updateConstInner(pt, cpi, val, .complete),
    }
}
pub fn updateConstIncomplete(
    elf: *Elf,
    pt: Zcu.PerThread,
    cpi: link.ConstPool.Index,
    val: InternPool.Index,
) link.Error!void {
    return elf.updateConstInner(pt, cpi, val, .incomplete);
}
fn updateConstInner(
    elf: *Elf,
    pt: Zcu.PerThread,
    cpi: link.ConstPool.Index,
    val: InternPool.Index,
    complete: enum { incomplete, complete },
) link.Error!void {
    switch (elf.base.comp.config.debug_format) {
        .strip => {},
        .dwarf => {
            switch (pt.zcu.intern_pool.indexToKey(val)) {
                else => {},
                .@"extern" => return,
                .func => |func| {
                    const fi = try elf.dwarf.getFunc(func.owner_nav);
                    switch (fi.ptr(&elf.dwarf).state) {
                        .unresolved => {},
                        .resolved => return,
                    }
                },
            }
            {
                const gpa = elf.base.comp.gpa;
                const debug_info_ni = Dwarf.Const.ptr(cpi, &elf.dwarf).debug_info_ni.unwrap().?;
                try debug_info_ni.nextMoved(gpa, &elf.mf);
                var di_nw: MappedFile.Node.Writer = undefined;
                debug_info_ni.writer(gpa, &elf.mf, &di_nw);
                defer di_nw.deinit();
                elf.resetNodeRelocs(debug_info_ni);
                switch (complete) {
                    .incomplete => try elf.dwarf.updateConstIncomplete(pt, &di_nw, val),
                    .complete => try elf.dwarf.updateConst(pt, &di_nw, val),
                }
                switch (elf.getNode(debug_info_ni)) {
                    else => unreachable,
                    .debug_info_const => Dwarf.Const.ptr(cpi, &elf.dwarf).debug_info_size =
                        di_nw.interface.end,
                    .debug_info_global => |gi| gi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end,
                    .debug_info_func => |fi| fi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end,
                }
            }
            try elf.genPending(pt);
        },
        .code_view, .nsdi => unreachable,
    }
}

pub fn updateFunc(
    elf: *Elf,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    mir: *const codegen.AnyMir,
) link.Error!void {
    elf.updateFuncInner(pt, func_index, mir) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
    try elf.updateSegmentLoadAddresses();
}
fn updateFuncInner(
    elf: *Elf,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    mir: *const codegen.AnyMir,
) Error!void {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    const func = zcu.funcInfo(func_index);
    const nav = ip.getNav(func.owner_nav);

    const nmi = try elf.navMapIndex(zcu, func.owner_nav);
    log.debug("updateFunc({f})", .{nav.fqn.fmt(ip)});
    const zav = nmi.zav(elf);
    const lsi = zav.symbol();
    const ni = zav.node(elf);

    {
        var nw: MappedFile.Node.Writer = undefined;
        ni.writer(gpa, &elf.mf, &nw);
        defer nw.deinit();
        var debug_output_buf: Dwarf.WipFunc.Debug = undefined;
        const debug_output: link.File.DebugInfoOutput, const dwarf_fi = debug_output: {
            if (elf.ehdrMachine().debugArch(elf.ehdrType()) == null) break :debug_output .{ .none, undefined };
            const dwarf = &elf.dwarf;
            const mod = zcu.fileByIndex(nav.srcInst(ip).resolveFile(ip)).mod.?;
            if (mod.strip and dwarf.frameFormat(mod) == .debug_frame) break :debug_output .{ .none, undefined };

            try elf.nodes.ensureUnusedCapacity(gpa, 4);
            const dwarf_fi = try dwarf.getFunc(func.owner_nav);

            const wip_func = &debug_output_buf.wip_func;
            wip_func.* = .{
                .dwarf = dwarf,
                .module = dwarf.getModule(mod),
                .func = dwarf_fi,
                .func_si = code: {
                    if (elf.thumbBit(lsi.id()) == 0) break :code lsi.id().toTypeErased();
                    if (DebugFunc.ptr(dwarf_fi, elf).code == .null) DebugFunc.ptr(dwarf_fi, elf).code = try elf.addLocalSymbol(.{
                        .node = .wrap(ni),
                        .name = "",
                        .value = elf.getNodeVAddr(ni),
                        .size = 0,
                        .type = .NOTYPE,
                        .shndx = elf.getNodeShndx(ni),
                    });
                    break :code DebugFunc.ptr(dwarf_fi, elf).code.id().toTypeErased();
                },
                .cfi = .{
                    .loc = 0,
                    .cfa = dwarf.frame.header.initial_instructions[0].def_cfa,
                },
                .frame_format = dwarf.frameFormat(mod),
                .fde_writer = undefined,
                .frame_func_length = undefined,
            };

            const frame_align: Alignment = switch (elf.identClass()) {
                .NONE, _ => unreachable,
                .@"32" => .@"4",
                .@"64" => .@"8",
            };
            const dwarf_func = dwarf_fi.ptr(dwarf);
            const fde_ni = if (dwarf_func.fde_ni.unwrap()) |fde_ni| fde_ni: {
                try fde_ni.nextMoved(gpa, &elf.mf);
                break :fde_ni fde_ni;
            } else fde_ni: {
                const fde_ni = elf.addNodeAssumeCapacity(try switch (wip_func.frame_format) {
                    .eh_frame => elf.shndx.eh_frame,
                    .debug_frame => elf.shndx.debug_frame,
                }.node(elf).addFloatingChild(gpa, &elf.mf, .{
                    .alignment = frame_align,
                    .enable_next_moved = true,
                    .next_moved = true,
                }), switch (wip_func.frame_format) {
                    .eh_frame => .{ .eh_frame_fde = dwarf_fi },
                    .debug_frame => .{ .debug_frame_fde = dwarf_fi },
                });
                dwarf_func.fde_ni = .wrap(fde_ni);
                break :fde_ni fde_ni;
            };
            fde_ni.writer(gpa, &elf.mf, &wip_func.fde_writer);

            if (mod.strip) break :debug_output .{ .{ .eh_frame = wip_func }, dwarf_fi };

            const debug = &debug_output_buf;
            debug.init(pt);
            dwarf_func.state = .resolved;

            const debug_info_ni = dwarf_func.debug_info_ni.unwrap().?;
            try debug_info_ni.nextMoved(gpa, &elf.mf);
            debug_info_ni.writer(gpa, &elf.mf, &debug.info_writer);

            const debug_line_ni =
                if (dwarf_func.debug_line_ni.unwrap()) |debug_line_ni| debug_line_ni: {
                    try debug_line_ni.nextMoved(gpa, &elf.mf);
                    break :debug_line_ni debug_line_ni;
                } else debug_line_ni: {
                    const debug_line_ni = elf.addNodeAssumeCapacity(
                        try elf.shndx.debug_line.node(elf).addFloatingChild(gpa, &elf.mf, .{
                            .enable_next_moved = true,
                            .moved = true,
                            .next_moved = true,
                        }),
                        .{ .debug_line_func = dwarf_fi },
                    );
                    dwarf_func.debug_line_ni = .wrap(debug_line_ni);
                    break :debug_line_ni debug_line_ni;
                };
            debug_line_ni.writer(gpa, &elf.mf, &debug.line_writer);

            break :debug_output .{ .{ .dwarf2 = debug }, dwarf_fi };
        };
        defer switch (debug_output) {
            .dwarf, .code_view => unreachable,
            inline .eh_frame, .dwarf2 => |dwarf| dwarf.deinit(),
            .none => {},
        };
        switch (debug_output) {
            .dwarf, .code_view => unreachable,
            .eh_frame => |wip_func| {
                const dwarf_func = dwarf_fi.ptr(&elf.dwarf);
                elf.resetNodeRelocs(dwarf_func.fde_ni.unwrap().?);
                try wip_func.startFde();
            },
            .dwarf2 => |debug| {
                const dwarf_func = dwarf_fi.ptr(&elf.dwarf);
                elf.resetNodeRelocs(dwarf_func.fde_ni.unwrap().?);
                try debug.wip_func.startFde();
                elf.resetNodeRelocs(dwarf_func.debug_line_ni.unwrap().?);
                try debug.startDebugLine();
                elf.resetNodeRelocs(dwarf_func.debug_info_ni.unwrap().?);
                try debug.startDebugInfo();
            },
            .none => {},
        }
        elf.resetNodeRelocs(ni);
        codegen.emitFunction(
            &elf.base,
            pt,
            func_index,
            Node.toAtom(ni),
            mir,
            &nw.interface,
            debug_output,
        ) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => if (nw.err) |e| return e,
        };
        const func_length = nw.interface.end;
        switch (elf.symPtr(lsi.index())) {
            inline else => |sym| elf.targetStore(&sym.size, @intCast(func_length)),
        }
        switch (debug_output) {
            .dwarf, .code_view => unreachable,
            .eh_frame => |wip_func| wip_func.finishFde(func_length),
            .dwarf2 => |debug| {
                const dwarf_func = dwarf_fi.ptr(&elf.dwarf);
                try debug.finishDebugInfo(func_length);
                dwarf_func.debug_line_size = debug.line_writer.interface.end;
                const dwarf_module = debug.wip_func.module.ptr(debug.wip_func.dwarf);
                {
                    const debug_rnglists_ni = dwarf_module.debug_rnglists_ni.unwrap().?;
                    try debug_rnglists_ni.nextMoved(gpa, &elf.mf);
                    var dr_nw: MappedFile.Node.Writer = undefined;
                    debug_rnglists_ni.writer(gpa, &elf.mf, &dr_nw);
                    defer dr_nw.deinit();
                    const first_ri = elf.relocs.items.len;
                    defer assert(first_ri == elf.relocs.items.len);
                    debug.wip_func.dwarf.genDebugRnglistsModuleRange(
                        dwarf_module,
                        dwarf_func,
                        &dr_nw,
                        debug.wip_func.func_si,
                        func_length,
                    ) catch |err| switch (err) {
                        else => |e| return e,
                        error.WriteFailed => return dr_nw.err.?,
                    };
                }
                debug.wip_func.finishFde(func_length);
                if (func.analysisUnordered(ip).inferred_error_set) {
                    const ies = ip.getIfExists(.{ .inferred_error_set_type = func_index }).?;
                    if (elf.dwarf.const_pool.getIfExists(ies)) |cpi|
                        try elf.updateConstInner(pt, cpi, ies, .complete);
                }
            },
            .none => {},
        }
    }

    try elf.mf.trim(gpa, ni, lsi.id().size(elf));

    // The NAV's node is done---now generate any UAVs or lazy code/data which the NAV needs.
    try elf.genPending(pt);
    try elf.dwarf.const_pool.flushPending(pt, .{ .elf2 = elf });
}

pub fn updateLineNumber(
    elf: *Elf,
    _: Zcu.PerThread,
    inst: InternPool.TrackedInst.Index,
    line: u32,
) void {
    elf.dwarf.updateLineNumber(&elf.mf, inst, line);
}

pub fn lostTracking(
    elf: *Elf,
    _: Zcu.PerThread,
    inst: InternPool.TrackedInst.Index,
) link.Error!void {
    const comp = elf.base.comp;
    const di = elf.dwarf.getDeclIfExists(inst) orelse return;
    const decl_ni = di.ptr(&elf.dwarf).debug_info_ni.unwrap() orelse return;
    try decl_ni.nextMoved(comp.gpa, &elf.mf);
    var di_nw: MappedFile.Node.Writer = undefined;
    decl_ni.writer(comp.gpa, &elf.mf, &di_nw);
    defer di_nw.deinit();
    elf.resetNodeRelocs(decl_ni);
    elf.dwarf.resetNodeRelocs(decl_ni);
    elf.dwarf.lostTracking(&di_nw) catch |err| switch (err) {
        else => |e| return e,
        error.WriteFailed => unreachable,
    };
    switch (elf.getNode(decl_ni)) {
        else => unreachable,
        .debug_info_const => |cpi| Dwarf.Const.ptr(cpi, &elf.dwarf).debug_info_size =
            di_nw.interface.end,
        .debug_info_global => |gi| gi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end,
        .debug_info_func => |fi| fi.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end,
        .debug_info_decl => di.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end,
    }
    decl_ni.resizeLeaf(comp.gpa, &elf.mf, di_nw.interface.end) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return comp.link_diags.fail("failed to write output file: {t}", .{
            elf.mf.io_err.?,
        }),
    };
    try elf.updateSegmentLoadAddresses();
}

pub fn updateErrorData(elf: *Elf, pt: Zcu.PerThread) link.Error!void {
    if (elf.lazy.getPtr(.const_data).map.getIndex(.anyerror_type)) |lmi| try elf.genLazyInner(pt, .{
        .kind = .const_data,
        .index = @intCast(lmi),
    });
    if (elf.dwarf.const_pool.getIfExists(.anyerror_type)) |cpi|
        try elf.updateConstInner(pt, cpi, .anyerror_type, .complete);
    try elf.updateSegmentLoadAddresses();
}

pub fn flush(
    elf: *Elf,
    arena: std.mem.Allocator,
    tid: Zcu.PerThread.Id,
    prog_node: std.Progress.Node,
) link.Error!void {
    _ = tid;
    elf.flushInner(arena, prog_node) catch |err| switch (err) {
        else => |e| return e,
        error.MappedFileIo => return elf.base.comp.link_diags.fail(
            "failed to write output file: {t}",
            .{elf.mf.io_err.?},
        ),
    };
}
/// Symbols that a program gets from the linker if nothing else defines them.
const LinkerSymbol = struct {
    gsi: Symbol.Global.Index,
    shndx: Section.Index,
    place: Place,

    const Place = enum {
        /// The ELF header.
        image_start,
        /// Behind the last byte of the code.
        text_end,
        /// Behind the last byte that the file has for the data, where `.bss` begins.
        data_end,
        /// Behind the last byte of the memory of the program.
        image_end,
        section_start,
        section_end,
        /// What RISC-V's `gp` is set to. Nothing is addressed relative to it.
        global_pointer,
        /// The start and the end of a table that we never have.
        zero,
    };

    const names = [_]struct { []const u8, Place }{
        .{ "__ehdr_start", .image_start },       .{ "__executable_start", .image_start },
        .{ "etext", .text_end },                 .{ "_etext", .text_end },
        .{ "__bss_start", .data_end },           .{ "edata", .data_end },
        .{ "_edata", .data_end },                .{ "end", .image_end },
        .{ "_end", .image_end },                 .{ "__global_pointer$", .global_pointer },
        .{ "__rela_iplt_start", .zero },         .{ "__rela_iplt_end", .zero },
        .{ "__rel_iplt_start", .zero },          .{ "__rel_iplt_end", .zero },
        .{ "__exidx_start", .section_start },    .{ "__exidx_end", .section_end },
    };

    fn value(symbol: *const LinkerSymbol, elf: *const Elf) u64 {
        return switch (symbol.place) {
            .image_start => switch (elf.phdrSlice()) {
                inline else => |phdr| elf.targetLoad(&phdr[elf.getNode(elf.ni.rodata).segment].vaddr),
            },
            .data_end, .section_start => symbol.shndx.vaddr(elf),
            .text_end, .image_end, .section_end => symbol.shndx.vaddr(elf) + symbol.shndx.size(elf),
            .global_pointer => symbol.shndx.vaddr(elf) + 0x800,
            .zero => 0,
        };
    }
};
fn sectionByName(elf: *const Elf, name: []const u8) ?Section.Index {
    return for (1..1 + elf.shdrs.items.len) |i| {
        const shndx: Section.Index = @fromBackingInt(@intCast(i));
        if (std.mem.eql(u8, shndx.name(elf).slice(elf), name)) break shndx;
    } else null;
}
fn isCIdentifier(name: []const u8) bool {
    for (name, 0..) |c, i| switch (c) {
        'a'...'z', 'A'...'Z', '_' => {},
        '0'...'9' => if (i == 0) return false,
        else => return false,
    };
    return name.len != 0;
}
fn defineLinkerSymbols(elf: *Elf) Error!void {
    const gpa = elf.base.comp.gpa;
    for (LinkerSymbol.names) |entry| {
        const name, const place = entry;
        // Some C libraries look for the end of the program.
        const for_library = elf.base.comp.config.output_mode == .Exe and elf.libraries.used.contains(name) and elf.dso_globals.find(name, null) == null;
        const gsi = elf.globalByName(.{ .name = name, .version = null }) orelse gsi: {
            if (!for_library) continue;
            break :gsi elf.addGlobalSymbol(.{
                .node = .none,
                .name = name,
                .value = 0,
                .size = 0,
                .type = .NOTYPE,
                .bind = .weak,
                .visibility = .DEFAULT,
                .shndx = .UNDEF,
            }) catch |err| switch (err) {
                else => |e| return e,
                error.MultipleDefinitions => unreachable, // not a definition
                error.MultipleDefaultVersions => unreachable, // not a versioned symbol
                error.UndefinedDefaultVersion => unreachable, // not a versioned symbol
            };
        };
        if (gsi.resolveAlias(elf).defined(elf)) continue;
        const symbol: LinkerSymbol = switch (place) {
            .image_start => .{ .gsi = gsi, .shndx = .rodata, .place = place },
            .text_end => .{ .gsi = gsi, .shndx = .text, .place = place },
            .data_end, .image_end => .{ .gsi = gsi, .shndx = elf.shndx.bss, .place = place },
            .global_pointer => .{ .gsi = gsi, .shndx = .data, .place = place },
            .zero => .{ .gsi = gsi, .shndx = .ABS, .place = place },
            .section_start, .section_end => if (elf.sectionByName(".ARM.exidx")) |shndx|
                .{ .gsi = gsi, .shndx = shndx, .place = place }
            else
                .{ .gsi = gsi, .shndx = .ABS, .place = .zero },
        };
        try elf.defineLinkerSymbol(gpa, symbol, if (for_library) .DEFAULT else .HIDDEN);
    }
    // The bounds of a section whose name is one in C as well.
    var i: usize = 0;
    while (i < elf.globals.items.len) : (i += 1) {
        const gsi: Symbol.Global.Index = @fromBackingInt(@intCast(i));
        const name = gsi.name(elf);
        const place: LinkerSymbol.Place, const section_name = if (std.mem.cutPrefix(u8, name, "__start_")) |rest|
            .{ .section_start, rest }
        else if (std.mem.cutPrefix(u8, name, "__stop_")) |rest|
            .{ .section_end, rest }
        else
            continue;
        if (!isCIdentifier(section_name) or gsi.version(elf) != null or gsi.resolveAlias(elf).defined(elf)) continue;
        const shndx = elf.sectionByName(section_name) orelse continue;
        try elf.defineLinkerSymbol(gpa, .{ .gsi = gsi, .shndx = shndx, .place = place }, .HIDDEN);
    }
}
fn defineLinkerSymbol(elf: *Elf, gpa: std.mem.Allocator, symbol: LinkerSymbol, visibility: std.elf.STV) Error!void {
    try elf.linker_symbols.append(gpa, symbol);
    elf.mergeGlobalSymbolVisibility(symbol.gsi, visibility);
    // A later update can bring a definition of the program's own.
    elf.setGlobalSymbolBind(symbol.gsi, .weak);
    try elf.setGlobalSymbolValue(symbol.gsi, .{
        .node = if (symbol.shndx == .ABS) .none else symbol.shndx.ptr(elf).node,
        .value = symbol.value(elf),
        .size = 0,
        .type = .NOTYPE,
        .shndx = symbol.shndx,
        .is_common = false,
    });
    try elf.updateGlobalDynamic(symbol.gsi, true);
}
/// All sections have their final addresses and sizes.
fn placeLinkerSymbols(elf: *Elf) void {
    for (elf.linker_symbols.items) |*symbol| {
        // Something else defines it by now.
        if (symbol.gsi.ptr(elf).status.bind == .strong) continue;
        symbol.gsi.id().flushMoved(elf, symbol.value(elf));
    }
}
/// The functions `_init` and `_fini` consist of pieces from several files, and run through what is
/// between them.
fn fillInitPadding(elf: *Elf) void {
    const nop: []const u8 = switch (elf.ehdrMachine()) {
        .X86_64, .@"386" => &.{0x90},
        .S390 => &.{ 0x07, 0x07 },
        .@"68K" => &.{ 0x4e, 0x71 },
        .RISCV => &.{ 0x01, 0x00 }, // pieces only have an odd size with compressed instructions
        .ARM => if (!elf.base.comp.getTarget().cpu.arch.isThumb()) &.{} else switch (elf.targetEndian()) {
            .little => &.{ 0x00, 0xbf },
            .big => &.{ 0xbf, 0x00 },
        },
        // All instructions have 4 bytes, and so do the pieces.
        else => &.{},
    };
    if (nop.len == 0 or elf.ehdrType() == .REL) return;
    for ([_][]const u8{ ".init", ".fini" }) |name| {
        const shndx = elf.sectionByName(name) orelse continue;
        var child_oni = shndx.node(elf).first(&elf.mf);
        while (child_oni.unwrap()) |child_ni| : (child_oni = child_ni.next(&elf.mf)) switch (elf.getNode(child_ni)) {
            .input_section => |isi| elf.mf.fillLeafPadding(child_ni, isi.ptr(elf).size, nop),
            else => {},
        };
    }
}

/// `--gc-sections`, which is the default for optimized programs.
fn collectsGarbage(elf: *const Elf) bool {
    return elf.mf.compacts and (elf.options.gc_sections orelse (elf.base.comp.root_mod.optimize_mode != .debug));
}
/// `--icf`. On ARM the table for unwinding would need its entries merged as well.
fn foldsIdentical(elf: *const Elf) bool {
    if (!elf.mf.compacts or elf.base.comp.config.icf == .none or elf.ehdrType() == .REL) return false;
    return switch (elf.ehdrMachine()) {
        .ARM, .BPF, .AVR => false,
        else => true,
    };
}

/// Which input sections are part of the program, and what `removeUnused` knows about them. Their
/// numbers are `Input.Section.Index`.
const Removal = struct {
    live: std.DynamicBitSetUnmanaged,
    /// The section whose code is used instead, or the same number.
    leaders: []u32,
    /// The relocations in a section are a list: the first of each section, and the next of each.
    first: []u32,
    next: []u32,
    functions: std.ArrayList(Function),
    function_relocs: std.ArrayList(u32),
    /// Sections that are left to look at.
    work: std.ArrayList(u32),

    const none = std.math.maxInt(u32);

    /// An entry in an input section `.eh_frame`.
    const Function = struct {
        entry: unwind.Entry,
        table: u32,
        /// The section with the function's code, or `none` if it is not from an input.
        section: u32,
        /// In `function_relocs`.
        relocs_start: u32,
        relocs_end: u32,
        /// Neither this entry nor its common part names anything but the function.
        plain: bool,
        marked: bool = false,
    };

    fn deinit(removal: *Removal, gpa: std.mem.Allocator) void {
        removal.live.deinit(gpa);
        gpa.free(removal.leaders);
        gpa.free(removal.first);
        gpa.free(removal.next);
        removal.functions.deinit(gpa);
        removal.function_relocs.deinit(gpa);
        removal.work.deinit(gpa);
    }

    fn isGone(removal: *const Removal, section: u32) bool {
        return !removal.live.isSet(section) or removal.leaders[section] != section;
    }

    fn push(removal: *Removal, gpa: std.mem.Allocator, section: ?u32) std.mem.Allocator.Error!void {
        const n = section orelse return;
        if (removal.live.isSet(n)) return;
        try removal.work.append(gpa, n);
        removal.live.set(n);
    }
};
/// The input section that has what a symbol stands for.
fn sectionOfSymbol(elf: *const Elf, id: Symbol.Id) ?u32 {
    const ni = id.resolveAlias(elf).index(elf).ptr(elf).node.unwrap() orelse return null;
    return switch (elf.getNode(ni)) {
        .input_section => |isi| @backingInt(isi),
        else => null,
    };
}
fn sectionOfTarget(elf: *const Elf, target: Reloc.Target) ?u32 {
    return switch (target) {
        .symbol => |id| elf.sectionOfSymbol(id),
        .section => null,
        .node => |ni| switch (elf.getNode(ni)) {
            .input_section => |isi| @backingInt(isi),
            else => null,
        },
    };
}
/// Takes the sections of inputs out of the program that nothing refers to and those that are copies
/// of others, and the unwind information of functions that are not there.
fn removeUnused(elf: *Elf) Error!void {
    const gpa = elf.base.comp.gpa;
    if (elf.ehdrType() == .REL or !elf.mf.compacts) return;
    // What is left of these is found when their files are written.
    if (elf.ehdrMachine() == .BPF or elf.ehdrMachine() == .AVR) return;
    const collects = elf.collectsGarbage();
    if (!collects and !elf.foldsIdentical() and elf.shndx.eh_frame == .UNDEF) return;

    // The contents of all sections are needed.
    while (try elf.idle()) {}

    const count = elf.input_sections.items.len;
    var removal: Removal = .{
        .live = if (collects) try .initEmpty(gpa, count) else try .initFull(gpa, count),
        .leaders = &.{},
        .first = &.{},
        .next = &.{},
        .functions = .empty,
        .function_relocs = .empty,
        .work = .empty,
    };
    defer removal.deinit(gpa);
    removal.leaders = try gpa.alloc(u32, count);
    for (removal.leaders, 0..) |*leader, n| leader.* = @intCast(n);
    removal.first = try gpa.alloc(u32, count);
    @memset(removal.first, Removal.none);
    removal.next = try gpa.alloc(u32, elf.relocs.items.len);
    var i = elf.relocs.items.len;
    while (i > 0) {
        i -= 1;
        const reloc = &elf.relocs.items[i];
        if (reloc.bits.deleted) continue;
        switch (elf.getNode(reloc.node)) {
            .input_section => |isi| {
                removal.next[i] = removal.first[@backingInt(isi)];
                removal.first[@backingInt(isi)] = @intCast(i);
            },
            else => {},
        }
    }

    try elf.readUnwindInfo(&removal);
    if (collects) try elf.markUsed(&removal);
    if (elf.foldsIdentical()) try elf.findIdentical(&removal);
    for (0..count) |n| {
        if (removal.isGone(@intCast(n))) break;
    } else return;
    try elf.listRemoved(&removal);

    for (removal.functions.items) |*function| {
        if (function.section == Removal.none or !removal.isGone(function.section)) continue;
        for (removal.function_relocs.items[function.relocs_start..function.relocs_end]) |ri| {
            const index: Reloc.Index = @fromBackingInt(ri);
            if (!index.ptr(elf).bits.deleted) index.delete(elf);
        }
        const table = &elf.input_sections.items[function.table];
        function.entry.clear(table.node.slice(&elf.mf)[0..@intCast(table.size)]);
    }
    for (0..count) |n| {
        if (!removal.isGone(@intCast(n))) continue;
        var r = removal.first[n];
        while (r != Removal.none) : (r = removal.next[r]) {
            const ri: Reloc.Index = @fromBackingInt(r);
            if (!ri.ptr(elf).bits.deleted) ri.delete(elf);
        }
    }
    try elf.redirectRelocs(&removal);

    var globals: std.ArrayList(Symbol.Global.Index) = .empty;
    defer globals.deinit(gpa);
    for (0..count) |n| {
        if (!removal.isGone(@intCast(n))) continue;
        const isi: Input.Section.Index = @fromBackingInt(@intCast(n));
        globals.clearRetainingCapacity();
        var id = isi.ptr(elf).first_symbol;
        while (id != Symbol.Id.null) : (id = id.index(elf).ptr(elf).next_sibling) switch (id.unwrap()) {
            .local => {}, // until `removeSymbols`
            .global => |gsi| try globals.append(gpa, gsi),
        };
        for (globals.items) |gsi| {
            if (removal.live.isSet(n)) {
                const old: *const Input.Section = isi.ptr(elf);
                const new = &elf.input_sections.items[removal.leaders[n]];
                const value: u64, const other: u5 = switch (elf.symPtr(gsi.ptr(elf).symtab_index)) {
                    inline else => |sym| .{ elf.targetLoad(&sym.value), elf.targetLoad(&sym.other).unused },
                };
                try elf.setGlobalSymbolValue(gsi, .{
                    .node = .wrap(new.node),
                    .value = value - old.vaddr + new.vaddr,
                    .size = null,
                    .type = null,
                    .shndx = elf.getNodeShndx(new.node),
                    .is_common = false,
                    .other = other,
                });
            } else {
                try elf.removed_globals.append(gpa, gsi);
                elf.setGlobalSymbolBind(gsi, .weak);
                elf.mergeGlobalSymbolVisibility(gsi, .HIDDEN);
                try elf.setGlobalSymbolValue(gsi, .{
                    .node = .none,
                    .value = 0,
                    .size = 0,
                    .type = .NOTYPE,
                    .shndx = .UNDEF,
                    .is_common = false,
                });
            }
            try elf.updateGlobalDynamic(gsi, true);
        }
    }
    if (collects) try elf.removeUnusedReferences();

    for (0..count) |n| {
        if (!removal.isGone(@intCast(n))) continue;
        const section = &elf.input_sections.items[n];
        section.flags.removed = true;
        section.size = 0;
        section.file_location.size = 0;
        try elf.mf.empty(gpa, section.node);
    }
    try elf.mf.compact(gpa, false);
}
/// Finds the functions that `.eh_frame` describes. What describes a function that another object
/// has instead (of a COMDAT group) refers to nothing: unwinders have to skip it.
fn readUnwindInfo(elf: *Elf, removal: *Removal) Error!void {
    if (elf.shndx.eh_frame == .UNDEF) return;
    const gpa = elf.base.comp.gpa;
    var list: std.ArrayList(u32) = .empty;
    defer list.deinit(gpa);
    // Where common parts are that name something, which is the function for exceptions.
    var special: std.ArrayList(usize) = .empty;
    defer special.deinit(gpa);
    for (elf.input_sections.items, 0..) |*table, n| {
        if (elf.getNodeShndx(table.node) != elf.shndx.eh_frame) continue;
        list.clearRetainingCapacity();
        special.clearRetainingCapacity();
        var r = removal.first[n];
        while (r != Removal.none) : (r = removal.next[r]) try list.append(gpa, r);
        std.mem.sort(u32, list.items, @as(*const Elf, elf), struct {
            fn lessThan(ctx: *const Elf, a: u32, b: u32) bool {
                return ctx.relocs.items[a].offset < ctx.relocs.items[b].offset;
            }
        }.lessThan);
        const bytes = table.node.slice(&elf.mf)[0..@intCast(table.size)];
        var it: unwind.Iterator = .{
            .bytes = bytes,
            .endian = elf.targetEndian(),
            .pointer_size = elf.targetPtrSize(),
        };
        var cursor: usize = 0;
        while (it.next()) |entry| {
            const begin = cursor;
            while (cursor < list.items.len and elf.relocs.items[list.items[cursor]].offset < entry.end) cursor += 1;
            const relocs = list.items[begin..cursor];
            if (entry.isCommon()) {
                if (relocs.len > 0) try special.append(gpa, entry.start);
                for (relocs) |ri| try removal.push(gpa, elf.sectionOfTarget(elf.relocs.items[ri].target()));
                continue;
            }
            const described: Reloc.Target = for (relocs) |ri| {
                const reloc = &elf.relocs.items[ri];
                if (reloc.offset == entry.address()) break reloc.target();
            } else {
                for (relocs) |ri| Reloc.Index.delete(@fromBackingInt(ri), elf);
                entry.clear(bytes);
                continue;
            };
            const start: u32 = @intCast(removal.function_relocs.items.len);
            try removal.function_relocs.appendSlice(gpa, relocs);
            try removal.functions.append(gpa, .{
                .entry = entry,
                .table = @intCast(n),
                .section = elf.sectionOfTarget(described) orelse Removal.none,
                .relocs_start = start,
                .relocs_end = @intCast(removal.function_relocs.items.len),
                .plain = relocs.len == 1 and std.mem.findScalar(usize, special.items, entry.common) == null,
            });
        }
        // Not understood: everything in it stays.
        for (list.items[cursor..]) |ri| try removal.push(gpa, elf.sectionOfTarget(elf.relocs.items[ri].target()));
    }
}
fn markUsed(elf: *Elf, removal: *Removal) Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    for (elf.input_sections.items, 0..) |*section, n| {
        if (!section.flags.keep or removal.live.isSet(n)) continue;
        const shndx = elf.getNodeShndx(section.node);
        // Debug and unwind information is about the program, but does not need any of it.
        if (shndx == elf.shndx.eh_frame or !shndx.flags(elf).ALLOC)
            removal.live.set(n)
        else
            try removal.push(gpa, @intCast(n));
    }
    // What our own code refers to.
    for (elf.relocs.items) |*reloc| {
        if (reloc.bits.deleted) continue;
        switch (elf.getNode(reloc.node)) {
            .nav, .uav, .lazy_code, .lazy_const_data, .well_known_section, .custom_section => {},
            else => continue,
        }
        try removal.push(gpa, elf.sectionOfTarget(reloc.target()));
    }
    if (elf.entry_gsi.unwrap()) |gsi| try removal.push(gpa, elf.sectionOfSymbol(gsi.id()));
    for ([_][]const []const u8{ elf.opts.wanted, &.{ "_init", "_fini" } }) |names| for (names) |name| {
        const gsi = elf.globalByName(.{ .name = name, .version = null }) orelse continue;
        try removal.push(gpa, elf.sectionOfSymbol(gsi.id()));
    };
    // What others can use when the program runs.
    const exports_all = comp.config.output_mode == .Lib or comp.config.rdynamic;
    for (0..elf.globals.items.len) |i| {
        const gsi: Symbol.Global.Index = @fromBackingInt(@intCast(i));
        if (!gsi.defined(elf) or gsi.dynsymIndex(elf) == null) continue;
        if (!exports_all) {
            const name = gsi.name(elf);
            if (!elf.libraries.used.contains(name) and
                elf.dso_globals.find(name, null) == null and
                elf.dso_globals.findDefaultVersion(name) == null) continue;
        }
        try removal.push(gpa, elf.sectionOfSymbol(gsi.id()));
    }

    // Tables for unwinding that live with the code they are about.
    var tables: std.ArrayList(u32) = .empty;
    defer tables.deinit(gpa);
    if (elf.arm_unwinds) if (elf.sectionByName(".ARM.exidx")) |shndx| {
        for (elf.input_sections.items, 0..) |*section, n| {
            if (elf.getNodeShndx(section.node) == shndx) try tables.append(gpa, @intCast(n));
        }
    };
    while (true) {
        while (removal.work.pop()) |n| {
            var r = removal.first[n];
            while (r != Removal.none) : (r = removal.next[r])
                try removal.push(gpa, elf.sectionOfTarget(elf.relocs.items[r].target()));
        }
        for (removal.functions.items) |*function| {
            if (function.marked) continue;
            if (function.section != Removal.none and !removal.live.isSet(function.section)) continue;
            function.marked = true;
            for (removal.function_relocs.items[function.relocs_start..function.relocs_end]) |ri|
                try removal.push(gpa, elf.sectionOfTarget(elf.relocs.items[ri].target()));
        }
        for (tables.items) |n| {
            if (removal.live.isSet(n)) continue;
            var r = removal.first[n];
            while (r != Removal.none) : (r = removal.next[r]) {
                const reloc = &elf.relocs.items[r];
                // Pairs of words: the function and how to unwind it.
                if (reloc.offset % 8 != 0) continue;
                const function = elf.sectionOfTarget(reloc.target()) orelse continue;
                if (!removal.live.isSet(function)) continue;
                try removal.push(gpa, n);
                break;
            }
        }
        if (removal.work.items.len == 0) break;
    }
}
/// `--print-gc-sections` and `--print-icf-sections`
fn listRemoved(elf: *Elf, removal: *const Removal) Error!void {
    if (!elf.options.print_gc_sections and !elf.options.print_icf_sections) return;
    var buffer: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(elf.base.comp.io, &buffer);
    elf.writeRemoved(removal, &stdout_writer.interface) catch
        return elf.base.comp.link_diags.fail("cannot write the list of removed sections", .{});
}
fn writeRemoved(elf: *const Elf, removal: *const Removal, w: *Io.Writer) Io.Writer.Error!void {
    for (elf.input_sections.items, removal.leaders, 0..) |*section, leader, n| {
        const input = section.input.ptr(elf);
        if (!removal.live.isSet(n)) {
            if (elf.options.print_gc_sections) try w.print("removing unused section {f}{f}:({s})\n", .{
                input.path, fmtMemberString(input.member), section.sectionName(elf),
            });
        } else if (leader != n and elf.options.print_icf_sections) {
            const other = &elf.input_sections.items[leader];
            const other_input = other.input.ptr(elf);
            try w.print("folding section {f}{f}:({s}) into {f}{f}:({s})\n", .{
                input.path,       fmtMemberString(input.member),       section.sectionName(elf),
                other_input.path, fmtMemberString(other_input.member), other.sectionName(elf),
            });
        }
    }
    try w.flush();
}
/// What still refers to removed sections gets the copy that is left, or an address that says that
/// there is nothing.
fn redirectRelocs(elf: *Elf, removal: *const Removal) Error!void {
    // In these two zeroes end a list.
    const ranges = elf.sectionByName(".debug_ranges") orelse .UNDEF;
    const locations = elf.sectionByName(".debug_loc") orelse .UNDEF;
    for (0..elf.relocs.items.len) |i| {
        const ri: Reloc.Index = @fromBackingInt(@intCast(i));
        const reloc = ri.ptr(elf);
        if (reloc.bits.deleted) continue;
        const target = reloc.target();
        const n = elf.sectionOfTarget(target) orelse continue;
        if (!removal.isGone(n)) continue;
        const user = elf.getNodeShndx(reloc.node);
        if (!user.flags(elf).ALLOC or !removal.live.isSet(n)) {
            try ri.setTarget(elf, .null, .{ .unsigned = @intFromBool(user == ranges or user == locations) });
            continue;
        }
        const leader = &elf.input_sections.items[removal.leaders[n]];
        const distance = switch (target) {
            .section => unreachable,
            .node => 0,
            .symbol => |id| switch (id.unwrap()) {
                .local => id.value(elf) - elf.input_sections.items[n].vaddr,
                .global => continue, // the symbol moves
            },
        };
        try ri.setTarget(elf, .{ .node = leader.node }, .{ .unsigned = reloc.addend.unsigned +% distance });
    }
}
/// Symbols that only removed sections referred to need no definition, and no library for one.
fn removeUnusedReferences(elf: *Elf) Error!void {
    const gpa = elf.base.comp.gpa;
    for (0..elf.globals.items.len) |i| {
        const gsi: Symbol.Global.Index = @fromBackingInt(@intCast(i));
        if (gsi.defined(elf) or gsi.ptr(elf).symtab_index.ptr(elf).first_target_reloc != .none) continue;
        if (elf.entry_gsi == Symbol.Global.Index.Optional.wrap(gsi)) continue;
        const name = gsi.name(elf);
        for (elf.opts.wanted) |wanted| {
            if (std.mem.eql(u8, wanted, name)) break;
        } else {
            // Two names for the same symbol.
            if (gsi.resolveAlias(elf) != gsi) continue;
            if (gsi.findAliaser(elf)) |alias| {
                if (alias.ptr(elf).symtab_index.ptr(elf).first_target_reloc != .none) continue;
            }
            try elf.removed_globals.append(gpa, gsi);
            elf.setGlobalSymbolBind(gsi, .weak);
            elf.mergeGlobalSymbolVisibility(gsi, .HIDDEN);
            try elf.updateGlobalDynamic(gsi, true);
        }
    }
}

/// Finds functions with the same instructions that refer to the same things. All that look the same
/// without the targets of their relocations start in one class; a class is split as long as two
/// members refer to different classes. So functions that call each other can be equal as well.
fn findIdentical(elf: *Elf, removal: *Removal) Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    var functions: Identical.Functions = .empty;
    defer functions.deinit(gpa);

    // The unwind information of each function, if there is one entry without anything special.
    const none = Removal.none;
    const descriptions = try gpa.alloc(u32, removal.leaders.len);
    defer gpa.free(descriptions);
    @memset(descriptions, none);
    var excluded: std.DynamicBitSetUnmanaged = try .initEmpty(gpa, removal.leaders.len);
    defer excluded.deinit(gpa);
    for (removal.functions.items, 0..) |*function, i| {
        if (function.section == none) continue;
        if (!function.plain or descriptions[function.section] != none) excluded.set(function.section);
        descriptions[function.section] = @intCast(i);
    }

    const safe = comp.config.icf == .safe;
    // These processors keep something about a function in its symbol, which a section does not have.
    const symbols_matter = switch (elf.ehdrMachine()) {
        .PPC64, .MIPS, .RISCV => true,
        else => false,
    };
    for (elf.relocs.items) |*reloc| {
        if (reloc.bits.deleted) continue;
        const target = reloc.target();
        const n = elf.sectionOfTarget(target) orelse continue;
        const user = elf.getNodeShndx(reloc.node);
        if (!user.flags(elf).ALLOC or user == elf.shndx.eh_frame) continue;
        const is_local = switch (target) {
            .symbol => |id| id.unwrap() == .local,
            .section, .node => true,
        };
        if (is_local and (symbols_matter or reloc.bits.type.needsGotEntry() != null)) excluded.set(n);
        // The program may compare the address with others.
        if (safe and !reloc.bits.type.isBranch()) excluded.set(n);
    }
    if (safe) for (0..elf.globals.items.len) |i| {
        const gsi: Symbol.Global.Index = @fromBackingInt(@intCast(i));
        if (!gsi.defined(elf) or gsi.dynsymIndex(elf) == null) continue;
        if (elf.sectionOfSymbol(gsi.id())) |n| excluded.set(n);
    };

    for (elf.input_sections.items, 0..) |*section, n| {
        if (!removal.live.isSet(n) or excluded.isSet(n) or section.flags.keep or section.size == 0) continue;
        const shf = elf.getNodeShndx(section.node).flags(elf);
        if (!shf.EXECINSTR or !shf.ALLOC or shf.WRITE) continue;
        var hasher: std.hash.Wyhash = .init(section.size);
        hasher.update(std.mem.asBytes(&section.hash));
        const shndx: u32 = @backingInt(elf.getNodeShndx(section.node));
        hasher.update(std.mem.asBytes(&shndx));
        if (descriptions[n] != none) {
            for (elf.unwindBytes(&removal.functions.items[descriptions[n]])) |bytes| hasher.update(bytes);
        }
        try functions.put(gpa, @intCast(n), .{ .class = hasher.final(), .description = descriptions[n] });
    }
    if (functions.count() < 2) return;

    var number_of_classes: usize = 0;
    var classes: std.array_hash_map.Auto(u64, u32) = .empty;
    defer classes.deinit(gpa);
    while (true) {
        classes.clearRetainingCapacity();
        for (functions.values()) |function| try classes.put(gpa, function.class, none);
        if (classes.count() == number_of_classes) break;
        number_of_classes = classes.count();
        if (number_of_classes == functions.count()) return;
        for (functions.keys(), functions.values()) |n, *function| {
            var hasher: std.hash.Wyhash = .init(function.class);
            var r = removal.first[n];
            while (r != none) : (r = removal.next[r]) {
                const words = Identical.words(elf, &functions, &elf.relocs.items[r]);
                hasher.update(std.mem.asBytes(&words));
            }
            function.next = hasher.final();
        }
        for (functions.values()) |*function| function.class = function.next;
    }

    for (functions.keys(), functions.values()) |n, *function| {
        const leader = classes.getPtr(function.class).?;
        if (leader.* == none) {
            leader.* = n;
            continue;
        }
        if (!elf.areIdentical(removal, &functions, leader.*, n)) continue;
        removal.leaders[n] = leader.*;
        const section = &elf.input_sections.items[n];
        const other = &elf.input_sections.items[leader.*];
        const alignment = section.node.alignment(&elf.mf);
        if (alignment.compare(.gt, other.node.alignment(&elf.mf))) try other.node.realign(gpa, &elf.mf, alignment);
    }
}
const Identical = struct {
    const Functions = std.array_hash_map.Auto(u32, struct {
        /// Equal for all functions that may be the same.
        class: u64,
        next: u64 = 0,
        /// In `Removal.functions`.
        description: u32,
    });

    /// A relocation and what it refers to.
    fn words(elf: *const Elf, functions: *const Functions, reloc: *const Reloc) [5]u64 {
        const Kind = enum(u64) { symbol, section, node, function };
        const kind: Kind, const what: u64, const offset: u64 = place: {
            const ni: MappedFile.Node.Index, const value: u64 = switch (reloc.target()) {
                .section => |shndx| break :place .{ .section, @backingInt(shndx), 0 },
                .node => |ni| .{ ni, 0 },
                .symbol => |id| symbol: {
                    const resolved = id.resolveAlias(elf);
                    const by_symbol: struct { Kind, u64, u64 } = .{ .symbol, @as(u32, @bitCast(resolved)), 0 };
                    // Another definition may take its place when the program starts.
                    if (resolved.classifyValue(elf) == .dynamic) break :place by_symbol;
                    const ni = resolved.index(elf).ptr(elf).node.unwrap() orelse break :place by_symbol;
                    break :symbol .{ ni, resolved.value(elf) };
                },
            };
            switch (elf.getNode(ni)) {
                .input_section => |isi| {
                    const distance = if (reloc.target() == .node) 0 else value -% isi.ptr(elf).vaddr;
                    if (functions.getPtr(@backingInt(isi))) |function| break :place .{ .function, function.class, distance };
                    break :place .{ .node, @backingInt(ni), distance };
                },
                else => break :place .{ .node, @backingInt(ni), value },
            }
        };
        const T = @typeInfo(Reloc.Type).@"struct".backing_integer.?;
        const type_bits: T = @bitCast(reloc.bits.type);
        return .{ reloc.offset << 24 | @as(u64, type_bits), reloc.addend.unsigned, @backingInt(kind), what, offset };
    }
};
/// All of an entry but where the function is.
fn unwindBytes(elf: *const Elf, function: *const Removal.Function) [2][]const u8 {
    const table = &elf.input_sections.items[function.table];
    const bytes = table.node.slice(&elf.mf)[0..@intCast(table.size)];
    const length = std.mem.readInt(u32, bytes[function.entry.common..][0..4], elf.targetEndian());
    return .{
        bytes[function.entry.common..][0 .. 4 + @as(usize, length)],
        bytes[function.entry.address() + function.entry.address_size .. function.entry.end],
    };
}
/// Compares what the hashes were made of.
fn areIdentical(elf: *const Elf, removal: *const Removal, functions: *const Identical.Functions, a: u32, b: u32) bool {
    const x = &elf.input_sections.items[a];
    const y = &elf.input_sections.items[b];
    if (x.size != y.size or x.hash[0] != y.hash[0] or x.hash[1] != y.hash[1]) return false;
    if (elf.getNodeShndx(x.node) != elf.getNodeShndx(y.node)) return false;
    const x_description = functions.get(a).?.description;
    const y_description = functions.get(b).?.description;
    if ((x_description == Removal.none) != (y_description == Removal.none)) return false;
    if (x_description != Removal.none) {
        const x_bytes = elf.unwindBytes(&removal.functions.items[x_description]);
        const y_bytes = elf.unwindBytes(&removal.functions.items[y_description]);
        for (x_bytes, y_bytes) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    }
    var i = removal.first[a];
    var j = removal.first[b];
    while (i != Removal.none and j != Removal.none) : ({
        i = removal.next[i];
        j = removal.next[j];
    }) {
        const p = Identical.words(elf, functions, &elf.relocs.items[i]);
        const q = Identical.words(elf, functions, &elf.relocs.items[j]);
        if (!std.mem.eql(u64, &p, &q)) return false;
    }
    return i == j;
}

/// Takes the symbols of removed sections out of `.symtab`. The numbers of the others change, so
/// this is the last thing that happens to them.
fn removeSymbols(elf: *Elf) Error!void {
    if (elf.removed_globals.items.len == 0) {
        for (elf.input_sections.items) |*section| {
            if (section.flags.removed) break;
        } else return;
    }
    const gpa = elf.base.comp.gpa;
    const count = elf.symtab.items.len;
    var gone: std.DynamicBitSetUnmanaged = try .initEmpty(gpa, count);
    defer gone.deinit(gpa);
    for (elf.input_sections.items) |*section| {
        if (!section.flags.removed) continue;
        var id = section.first_symbol;
        while (id != Symbol.Id.null) : (id = id.index(elf).ptr(elf).next_sibling) gone.set(@backingInt(id.index(elf)));
    }
    for (elf.removed_globals.items) |gsi| {
        const index = gsi.ptr(elf).symtab_index;
        if (!gsi.defined(elf) and index.ptr(elf).first_target_reloc == .none) gone.set(@backingInt(index));
    }
    elf.symbol_numbers = try gpa.alloc(u32, count);
    const indexes: ?[]u32 = switch (elf.shndx.symtab_shndx) {
        .UNDEF => null,
        else => |shndx| @as([]u32, @ptrCast(@alignCast(shndx.node(elf).slice(&elf.mf)[0 .. count * @sizeOf(u32)]))),
    };
    switch (elf.shdrPtr(.symtab)) {
        inline else => |shdr, class| {
            const Sym = class.ElfN().Sym;
            const symbols: []Sym = @ptrCast(@alignCast(
                Section.Index.symtab.node(elf).slice(&elf.mf)[0 .. count * @sizeOf(Sym)],
            ));
            const old_first_global = elf.targetLoad(&shdr.info);
            var first_global: u32 = 0;
            var kept: u32 = 0;
            for (elf.symbol_numbers, 0..) |*number, i| {
                number.* = if (gone.isSet(i)) 0 else kept;
                if (gone.isSet(i)) continue;
                symbols[kept] = symbols[i];
                if (indexes) |x| x[kept] = x[i];
                kept += 1;
                if (i < old_first_global) first_global += 1;
            }
            @memset(std.mem.sliceAsBytes(symbols[kept..]), 0);
            elf.targetStore(&shdr.info, first_global);
            elf.targetStore(&shdr.size, @intCast(kept * @as(u64, @sizeOf(Sym))));
        },
    }
    if (indexes) |_| switch (elf.shdrPtr(elf.shndx.symtab_shndx)) {
        inline else => |shdr| elf.targetStore(&shdr.size, @intCast((count - gone.count()) * @sizeOf(u32))),
    };
}

/// `--emit-relocs`: symbols for the sections that relocations name.
fn addSectionSymbols(elf: *Elf) Error!void {
    const gpa = elf.base.comp.gpa;
    for (0..@min(elf.relocs.items.len, elf.raw_reloc_types.items.len)) |i| {
        const reloc = &elf.relocs.items[i];
        if (reloc.bits.deleted or elf.raw_reloc_types.items[i] == Reloc.no_raw_type) continue;
        const shndx = switch (reloc.target()) {
            .symbol => continue,
            .section => |shndx| shndx,
            .node => |ni| elf.getNodeShndx(ni),
        };
        const gop = try elf.section_symbols.getOrPut(gpa, shndx);
        if (gop.found_existing) continue;
        errdefer _ = elf.section_symbols.pop();
        const symbol = try elf.addLocalSymbol(.{
            .node = shndx.ptr(elf).node,
            .name = "",
            .value = shndx.vaddr(elf),
            .size = 0,
            .type = .SECTION,
            .shndx = shndx,
        });
        gop.value_ptr.* = symbol.id();
    }
}
/// What `rewrite` adds to the file for `--emit-relocs`: one section for each one with relocations.
fn emittedRelocs(elf: *Elf, arena: std.mem.Allocator) Error![]const rewrite.Extra {
    var lists: std.array_hash_map.Auto(Section.Index, std.ArrayList(u32)) = .empty;
    for (0..@min(elf.relocs.items.len, elf.raw_reloc_types.items.len)) |i| {
        const reloc = &elf.relocs.items[i];
        if (reloc.bits.deleted or elf.raw_reloc_types.items[i] == Reloc.no_raw_type) continue;
        const gop = try lists.getOrPutValue(arena, elf.getNodeShndx(reloc.node), .empty);
        try gop.value_ptr.append(arena, @intCast(i));
    }
    const extra = try arena.alloc(rewrite.Extra, lists.count());
    for (extra, lists.keys(), lists.values()) |*result, shndx, *list| {
        const Order = struct {
            fn address(ctx: *const Elf, i: u32) u64 {
                const reloc = &ctx.relocs.items[i];
                return ctx.getNodeVAddr(reloc.node) +% reloc.offset;
            }
            fn lessThan(ctx: *const Elf, a: u32, b: u32) bool {
                return address(ctx, a) < address(ctx, b);
            }
        };
        std.mem.sort(u32, list.items, @as(*const Elf, elf), Order.lessThan);
        var contents: Io.Writer.Allocating = .init(arena);
        const alignment: u64, const entsize: u64 = switch (elf.shdrPtr(shndx)) {
            inline else => |_, class| entries: {
                const ElfN = class.ElfN();
                for (list.items) |i| {
                    const reloc = &elf.relocs.items[i];
                    const symbol: Symbol.Id, const distance: u64 = switch (reloc.target()) {
                        .symbol => |id| .{ id, 0 },
                        .section => |to| .{ elf.section_symbols.get(to) orelse Symbol.Id.null, 0 },
                        .node => |ni| .{
                            elf.section_symbols.get(elf.getNodeShndx(ni)) orelse Symbol.Id.null,
                            elf.getNodeVAddr(ni) -% elf.getNodeShndx(ni).vaddr(elf),
                        },
                    };
                    const old_number = @backingInt(symbol.index(elf));
                    const number = if (elf.symbol_numbers.len == 0) old_number else elf.symbol_numbers[old_number];
                    const addend = reloc.addend.unsigned +% distance;
                    contents.writer.writeStruct(@as(ElfN.Rela, .{
                        .offset = @intCast(Order.address(elf, i)),
                        .info = .{ .sym = @intCast(number), .type = @intCast(elf.raw_reloc_types.items[i]) },
                        .addend = @truncate(@as(i64, @bitCast(addend))),
                    }), elf.targetEndian()) catch return error.OutOfMemory;
                }
                break :entries .{ @alignOf(ElfN.Rela), @sizeOf(ElfN.Rela) };
            },
        };
        result.* = .{
            .name = try arena.print(".rela{s}", .{shndx.name(elf).slice(elf)}),
            .header = .{
                .name = 0,
                .type = .RELA,
                .flags = .{ .shf = .{ .INFO_LINK = true } },
                .addr = 0,
                .offset = 0,
                .size = 0,
                .link = Section.Index.symtab.toSectionIndex().?,
                .info = shndx.toSectionIndex().?,
                .addralign = alignment,
                .entsize = entsize,
            },
            .contents = contents.written(),
        };
    }
    return extra;
}
/// `--compress-debug-sections` and `--emit-relocs`, after everything else is in the file.
fn rewriteFile(elf: *Elf) Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const emits = elf.options.emit_relocs and elf.ehdrType() != .REL;
    if (!emits and elf.options.compress_debug_sections == .none) return;
    // The members of a library are not files of their own.
    if (elf.archive != null) return diags.fail("--compress-debug-sections is not for static libraries", .{});
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    if (elf.options.enable_link_snapshots) return diags.fail("--compress-debug-sections, --emit-relocs: not together with snapshots of the link", .{});
    const old = elf.mf.memory_map.memory;
    const new = rewrite.run(gpa, comp.io, old, .{
        .compress = switch (elf.options.compress_debug_sections) {
            .none => null,
            .zlib => .ZLIB,
            .zstd => .ZSTD,
        },
        .extra = if (emits) try elf.emittedRelocs(arena_state.allocator()) else &.{},
    }) catch |err| switch (err) {
        error.InvalidFile => return diags.fail("--compress-debug-sections, --emit-relocs: the file has another layout than expected", .{}),
        else => |e| return e,
    };
    defer gpa.free(new);
    elf.mf.unmap();
    const file = elf.base.file.?;
    file.writePositionalAll(comp.io, new, 0) catch |err| return diags.fail("failed to write output file: {t}", .{err});
    file.setLength(comp.io, new.len) catch |err| return diags.fail("failed to write output file: {t}", .{err});
}

/// `--print-map`: addresses, sizes and alignments of sections, of what is in them and of its symbols.
fn printMap(elf: *Elf) Error!void {
    if (!elf.options.print_map) return;
    var buffer: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(elf.base.comp.io, &buffer);
    elf.writeMap(&stdout_writer.interface) catch
        return elf.base.comp.link_diags.fail("--print-map: cannot write to the standard output", .{});
}
fn writeMap(elf: *const Elf, w: *Io.Writer) Io.Writer.Error!void {
    try w.writeAll("             VMA     Size Align Out     In      Symbol\n");
    for (1..1 + elf.shdrs.items.len) |i| {
        const shndx: Section.Index = @fromBackingInt(@intCast(i));
        if (shndx.size(elf) == 0) continue;
        const alignment: u64 = switch (elf.shdrPtr(shndx)) {
            inline else => |shdr| elf.targetLoad(&shdr.addralign),
        };
        try mapLine(w, shndx.vaddr(elf), shndx.size(elf), alignment);
        try w.print("{s}\n", .{shndx.name(elf).slice(elf)});
        const section_ni = shndx.ptr(elf).node.unwrap() orelse {
            try elf.writeMapSymbols(w, shndx.ptr(elf).first_symbol);
            continue;
        };
        try elf.writeMapNodes(w, section_ni);
    }
    try w.flush();
}
fn writeMapNodes(elf: *const Elf, w: *Io.Writer, parent_ni: MappedFile.Node.Index) Io.Writer.Error!void {
    var node_it = parent_ni.first(&elf.mf);
    while (node_it.unwrap()) |ni| : (node_it = ni.next(&elf.mf)) switch (elf.getNode(ni)) {
        .input_section => |isi| {
            const section = isi.ptr(elf);
            if (section.size == 0) continue;
            const input = section.input.ptr(elf);
            try mapLine(w, section.vaddr, section.size, ni.alignment(&elf.mf).toByteUnits());
            try w.print("        {f}{f}:({s})\n", .{ input.path, fmtMemberString(input.member), section.sectionName(elf) });
            try elf.writeMapSymbols(w, section.first_symbol);
        },
        .compile_unit_range => try elf.writeMapNodes(w, ni),
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| {
            const id = mi.zav(elf).symbol().id();
            try mapLine(w, elf.getNodeVAddr(ni), id.size(elf), ni.alignment(&elf.mf).toByteUnits());
            try w.print("                {s}\n", .{elf.symbolName(id)});
        },
        else => {},
    };
}
fn writeMapSymbols(elf: *const Elf, w: *Io.Writer, first: Symbol.Id) Io.Writer.Error!void {
    var id = first;
    while (id != Symbol.Id.null) : (id = id.index(elf).ptr(elf).next_sibling) {
        switch (id.index(elf).type(elf)) {
            .SECTION, .FILE => continue,
            else => {},
        }
        try mapLine(w, id.value(elf), id.size(elf), 1);
        try w.print("                {s}\n", .{elf.symbolName(id)});
    }
}
fn symbolName(elf: *const Elf, id: Symbol.Id) []const u8 {
    const name: Section.Merge.Entry.Ref(.strtab) = @fromBackingInt(switch (elf.symPtr(id.index(elf))) {
        inline else => |sym| elf.targetLoad(&sym.name),
    });
    return name.slice(elf);
}
fn mapLine(w: *Io.Writer, address: u64, size: u64, alignment: u64) Io.Writer.Error!void {
    try w.print("{x:>16} {x:>8} {d:>5} ", .{ address, size, alignment });
}

/// Static libraries can have what only a shared library needs. Afterwards nothing may be missing,
/// unless `--allow-shlib-undefined` is given.
fn checkLibraries(elf: *Elf) Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    if (comp.config.output_mode != .Exe or elf.libraries.list.items.len == 0) return;
    var names: std.array_hash_map.String(void) = .empty;
    defer names.deinit(gpa);
    // `elf.dso_globals` does not grow here: `loadMember` only reads objects.
    for (elf.dso_globals.symbols.keys()) |*symbol| try names.put(gpa, symbol.name.slice(&elf.dso_globals), {});

    var failed = false;
    for (elf.libraries.list.items) |*library| {
        const checks = !(elf.options.allow_shlib_undefined orelse false) and elf.libraries.isComplete(library);
        for (library.undefined.items) |name| {
            if (names.contains(name)) continue;
            if (elf.isDefinedByName(name)) continue;
            if (elf.archives.take(name)) |member| {
                try elf.loadMember(member);
                try elf.loadNeededMembers();
                if (elf.isDefinedByName(name)) continue;
            }
            if (!checks) continue;
            failed = true;
            var err = try comp.link_diags.addErrorWithNotes(2);
            try err.addMsg("undefined symbol: {s}", .{name});
            err.addNote("referenced by {f}", .{library.path});
            err.addNote("shared libraries may have undefined symbols with -fallow-shlib-undefined", .{});
        }
    }
    if (failed) return error.AlreadyReported;
}
fn isDefinedByName(elf: *const Elf, name: []const u8) bool {
    for (LinkerSymbol.names) |entry| if (std.mem.eql(u8, entry[0], name)) return true;
    const gsi = elf.globalByName(.{ .name = name, .version = null }) orelse return false;
    return gsi.resolveAlias(elf).defined(elf);
}

/// The dynamic loader would have to write to code or constants. Names what needs it.
fn reportTextRelocations(elf: *Elf) void {
    const diags = &elf.base.comp.link_diags;
    const hint = if (elf.base.comp.getTarget().os.tag == .openbsd)
        "recompile with -fPIC"
    else
        "recompile with -fPIC, or allow it with '-z notext'";
    var last: MappedFile.Node.Index.Optional = .none;
    for (elf.relocs.items) |*reloc| {
        if (reloc.bits.deleted or reloc.rela_index == .none or last == reloc.node.toOptional()) continue;
        if (elf.nodeAllowsDynamicReloc(reloc.node) != .ok_textrel) continue;
        last = reloc.node.toOptional();
        const section = elf.getNodeShndx(reloc.node).name(elf).slice(elf);
        switch (elf.getNode(reloc.node)) {
            .input_section => |isi| {
                const input = isi.ptr(elf).input.ptr(elf);
                diags.addError("\"{f}{f}\" needs a relocation in the read-only section {q}; {s}", .{
                    input.path.fmtEscapeString(), fmtMemberString(input.member), section, hint,
                });
            },
            else => diags.addError("{q} needs a relocation in the read-only section {q}; {s}", .{
                elf.bpfName(reloc.node), section, hint,
            }),
        }
    }
}

fn flushInner(elf: *Elf, arena: std.mem.Allocator, prog_node: std.Progress.Node) Error!void {
    const comp = elf.base.comp;
    const diags = &comp.link_diags;
    _ = arena;

    const flush_prog_node = prog_node.start("ELF Flush", 0);
    defer flush_prog_node.end();

    // Of a Solana program only what it uses is kept: `bpfImage` says what is missing there.
    const bpf_image = elf.ehdrMachine() == .BPF and !comp.config.use_llvm;
    // The same goes for a program for AVR: `finalizeAvr`.
    const avr_image = elf.ehdrMachine() == .AVR and elf.ehdrType() != .REL;
    if (elf.ehdrType() != .REL) {
        // What only our own code needs from static libraries.
        elf.after_prelink = true;
        try elf.loadNeededMembers();
        if (!elf.options.allow_undefined_version) try elf.opts.checkUnused(comp);
        if (!bpf_image and !avr_image) {
            try elf.checkLibraries();
            try elf.defineLinkerSymbols();
            try elf.removeUnused();
            if (elf.options.emit_relocs) try elf.addSectionSymbols();
        }
    }
    if ((comp.config.output_mode == .Exe or (elf.ehdrType() == .DYN and elf.options.z_defs)) and elf.unknown_globals.count() > 0 and !bpf_image and !avr_image) {
        for (elf.unknown_globals.keys()) |gsi| {
            diags.addError("undefined global symbol {q}", .{gsi.rawName(elf).slice(elf)});
        }
        return error.AlreadyReported;
    }

    if (elf.defined_alias_globals.count() > 0) {
        for (elf.defined_alias_globals.keys()) |gsi| {
            diags.addError("multiple definitions of {q}", .{gsi.name(elf)});
        }
        return error.AlreadyReported;
    }

    try elf.prepareDynamic();
    try elf.updateSegmentLoadAddresses();
    while (try elf.idle()) {}
    // What `bpfImage` makes is another file anyway.
    if (elf.mf.compacts and elf.ehdrMachine() != .BPF and !avr_image) try elf.compact();

    elf.placeLinkerSymbols();
    elf.fillInitPadding();

    assert(elf.input_pending_index == elf.inputs.items.len);
    assert(elf.input_section_pending_index == elf.input_sections.items.len);
    assert(elf.pending_uavs.items.len == 0);
    assert(elf.dwarf.const_pool.pending.items.len == 0);
    assert(!elf.dwarf.debug_addr.anyPending());
    assert(!elf.dwarf.debug_str_offsets.anyPending());

    // We've done the final `idle` loop, so everything is at its final place in the file. We have a
    // few more things to check and write now that addresses and offsets are finalized.
    elf.mf.nodes_lock.lock();
    defer elf.mf.nodes_lock.unlock();

    const overflowed_reloc_count = elf.overflowed_reloc_count + elf.dwarf.overflowed_reloc_count;
    if (overflowed_reloc_count > 0) diags.addError("failed to apply {d} relocations: overflow", .{
        overflowed_reloc_count,
    });
    if (elf.misaligned_reloc_count > 0) diags.addError(
        "failed to apply {d} relocations: misaligned value",
        .{elf.misaligned_reloc_count},
    );
    if (elf.illegal_dynamic_type_reloc_count > 0) diags.addError(
        "refusing to emit {d} dynamic relocations with illegal types",
        .{elf.illegal_dynamic_type_reloc_count},
    );
    if (elf.illegal_dynamic_section_reloc_count > 0) diags.addError(
        "refusing to emit {d} dynamic relocations in non-allocated sections",
        .{elf.illegal_dynamic_section_reloc_count},
    );

    if (elf.archive) |*archive| {
        if (archive.elf_member_too_big) diags.addError(
            "file size of {Bi} exceeds maximum size of archive member",
            .{elf.ni.elf.location(&elf.mf).resolve(&elf.mf)[1]},
        );
        if (archive.strtab_member_too_big) diags.addError(
            "archive file name string table exceeds maximum size",
            .{},
        );
    }

    if (elf.textrel_count > 0 and (!elf.options.z_notext or comp.getTarget().os.tag == .openbsd)) elf.reportTextRelocations();
    if (elf.arm_unwinds) try elf.finishArmUnwind();
    elf.finishPhdrs();
    try elf.finishGnuHash();
    if (elf.outputsRel()) elf.finishRel();
    if (elf.ehdrMachine() == .MIPS and elf.identClass() == .@"64" and elf.targetEndian() == .little) elf.finishMipsInfo();
    elf.flushDynamic();

    const entry_addr: u64 = entry: {
        const entry_gsi = elf.entry_gsi.unwrap() orelse break :entry 0;

        // Even though we already reported undefined globals earlier, we also need to check here
        // whether the entry point is defined. There are two reasons for this:
        //
        // * If we are emitting something other than an executable, we skipped the undefined globals
        //   check, but there could still be an entry point (e.g. due to `-fentry=foo` on the CLI).
        //
        // * The entry point might be defined in an input DSO, which would satisfy the undefined
        //   symbol reference but is insufficient here: the entry point needs a local definition.

        if (!entry_gsi.resolveAlias(elf).defined(elf)) {
            // The Solana entry point is implied, so a library without one is not an error.
            if (elf.ehdrMachine() == .BPF and elf.options.entry == .default) break :entry 0;
            return diags.fail("undefined entry point symbol {q}", .{entry_gsi.name(elf)});
        }

        break :entry entry_gsi.id().value(elf);
    };
    switch (elf.ehdrPtr()) {
        inline else => |ehdr| elf.targetStore(&ehdr.entry, @intCast(entry_addr)),
    }

    // Capture the sBPF/Solana layout inputs (section vaddrs/sizes + entrypoint)
    // while the file is still mapped; the SIMD-0189 rewrite below runs after the
    // generic flush and reads the section bytes out of the mapped nodes.
    const bpf_solana = elf.ehdrMachine() == .BPF;
    const bpf_entry_vaddr: u64 = if (bpf_solana) entry_addr else 0;

    const build_id_offset: ?u64 = if (elf.base.build_id == .none) null else offset: {
        break :offset switch (elf.shdrPtr(elf.build_id_shndx)) {
            inline else => |shdr| elf.targetLoad(&shdr.offset),
        };
    };

    try elf.printMap();
    try elf.removeSymbols();
    try elf.mf.flush();
    if (!bpf_solana and !avr_image) try elf.rewriteFile();

    if (build_id_offset) |offset| finish.writeBuildIdAt(&elf.base, offset) catch |err| switch (err) {
        error.AlreadyReported, error.OutOfMemory, error.Canceled => |e| return e,
        else => |e| return diags.fail("failed to write the build ID: {t}", .{e}),
    };

    // sBPF (Solana) requires a program-header layout that satisfies SIMD-0189
    // (e_phoff==64, exactly two ordered PT_LOAD headers at vaddr 0 / 0x1_0000_0000
    // with e_entry inside the bytecode segment). The generic ELF the linker just
    // flushed is relocation-free and correct in content, but its multi-segment,
    // page-aligned layout is rejected by the loader's strict header parser. Rewrite
    // the output into the SIMD-0189 shape (BPF only; no other target is touched).
    if (bpf_solana and (comp.config.use_llvm or elf.ehdrType() != .REL)) {
        elf.finalizeBpfSolanaObject(bpf_entry_vaddr) catch |err| switch (err) {
            error.AlreadyReported => |e| return e,
            else => |e| return diags.fail("sBPF SIMD-0189 program-header finalization failed: {t}", .{e}),
        };
    }

    if (avr_image) elf.finalizeAvr() catch |err| switch (err) {
        error.AlreadyReported, error.OutOfMemory => |e| return e,
        else => |e| return diags.fail("AVR: the program was not written: {t}", .{e}),
    };

    if (elf.options.enable_link_snapshots) {
        elf.dumpStderr() catch |err| switch (err) {
            error.Canceled => |e| return e,
            else => |e| return diags.fail("dumping link snapshot failed: {t}", .{e}),
        };
    }
}

/// Rewrite the just-flushed ELF output into the strict sBPFv3 shared-object layout
/// mandated by SIMD-0189 so the Solana loader accepts it. The generic linker emits
/// a correct, relocation-free `EM_BPF` `ET_DYN` with the program's `.rodata`/`.text`
/// content, but with a multi-segment, page-aligned layout the loader's header parser
/// rejects. This produces, in its place:
///
///   e_phoff = 64, e_phnum = 2, e_phentsize = 56, e_shoff = e_shnum = 0
///   phdr[0] = PT_LOAD PF_R  vaddr 0            (read-only data)
///   phdr[1] = PT_LOAD PF_X  vaddr 0x1_0000_0000 (bytecode), e_entry inside it
///   p_offset chained from 176 (= 64 + 2*56), each segment 8-byte aligned
///
/// Section headers are ignored by the loader, so none are emitted. Internal calls are
/// PC-relative, so moving `.text` to the fixed sBPF code VA does not require fixups;
/// `e_entry` is recomputed relative to the bytecode segment base. BPF-only: never
/// invoked for any other machine.
fn finalizeBpfSolanaObject(elf: *Elf, entry_vaddr: u64) !void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const io = comp.io;
    const Ehdr = std.elf.Elf64.Ehdr;
    const Phdr = std.elf.Elf64.Phdr;

    // sBPF is always little-endian; a big-endian host would need per-field
    // byte-swaps of the structs below. No Sig host is big-endian, but guard it.
    if (elf.targetEndian() != @import("builtin").cpu.arch.endian())
        return error.UnsupportedHostEndianForSbpf;

    // SIMD-0189 fixed constants.
    const ehdr_size: u64 = @sizeOf(Ehdr); // 64
    const phdr_size: u64 = @sizeOf(Phdr); // 56
    const phnum: u16 = 2;
    const phoff: u64 = ehdr_size; // 64
    const content_start: u64 = phoff + @as(u64, phnum) * phdr_size; // 176
    const text_vaddr_base: u64 = 0x1_0000_0000; // 1 << 32

    const align8 = struct {
        fn f(n: u64) u64 {
            return (n + 7) & ~@as(u64, 7);
        }
    }.f;

    // Without LLVM both segments are made function by function, already at their addresses.
    const own: ?BpfImage = if (comp.config.use_llvm) null else try elf.bpfImage();

    // Read the generic layout's section geometry while still mapped.
    const rodata_vaddr = Section.Index.rodata.vaddr(elf);
    const rodata_size: u64 = if (own) |x| x.rodata.len else Section.Index.rodata.size(elf);
    const text_vaddr = Section.Index.text.vaddr(elf);

    // Copy the section bytes out before we rebuild the file.
    const rodata_copy = if (own) |x| x.rodata else try gpa.dupe(
        u8,
        Section.Index.rodata.node(elf).slice(&elf.mf)[0..@intCast(rodata_size)],
    );
    defer gpa.free(rodata_copy);
    const text_copy = if (own) |x| x.text else try gpa.dupe(
        u8,
        Section.Index.text.node(elf).slice(&elf.mf)[0..@intCast(Section.Index.text.size(elf))],
    );
    defer gpa.free(text_copy);

    // Rebase absolute rodata pointers to the loader's rodata VA (0).
    //
    // The generic linker placed `.rodata` at `rodata_vaddr` and resolved every
    // absolute rodata reference (a `lddw rN, <abs>` immediate) against it via an
    // `R_SBF_64_64` relocation (the `.sbf_lddw` special action). But SIMD-0189
    // maps the read-only-data segment at VA 0, so those immediates must be made
    // rodata-relative. Rather than scan `.text` for a 0x18 opcode byte and guess
    // which slots are address-carrying `lddw`s — which can mis-handle a non-lddw
    // qword whose first byte happens to be 0x18, or a genuine `lddw` loading a
    // numeric constant that coincidentally falls in the rodata VA window — drive
    // the rebase from the recorded `.sbf_lddw` relocation sites. Those relocations
    // identify EXACTLY the `lddw` slots the linker resolved against `.rodata`, so
    // there is no heuristic and no false positive. (See `bpfRebaseRodataLddwAt`.)
    //
    // An `lddw` is a 16-byte instruction pair: opcode 0x18 in the first slot, the
    // low 32 bits of the immediate in bytes [4..8) and the high 32 bits in the
    // following slot's bytes [12..16); the second slot's opcode byte is the 0x00
    // pseudo marker (FEAT-001 PC2). Each matched reloc site is asserted to have
    // this shape before it is rewritten, so a reloc offset that does not land on a
    // real `lddw` pair is a hard linker-internal error rather than silent
    // corruption.
    if (own == null and rodata_size > 0) {
        for (elf.relocs.items) |*reloc| {
            // Only `.sbf_lddw` (R_SBF_64_64) relocations carry an rodata pointer in
            // an lddw pair. Everything else (ABS64 data, 64_32 call targets) is
            // either not in `.text` or not an address slot.
            if (reloc.bits.deleted) continue;
            if (reloc.bits.type.target != .special) continue;
            if (reloc.bits.type.action.special != .sbf_lddw) continue;

            // Map the reloc's destination vaddr to an offset within the copied
            // `.text` bytes. A `.sbf_lddw` reloc that resolved against `.rodata`
            // points at an lddw in `.text`; skip any that fall outside it.
            const dest_vaddr = elf.getNodeVAddr(reloc.node) + reloc.offset;
            if (dest_vaddr < text_vaddr) continue;
            const off = dest_vaddr - text_vaddr;
            if (off + 16 > text_copy.len) continue;

            try bpfRebaseRodataLddwAt(text_copy, @intCast(off), rodata_vaddr, rodata_size);
        }
    }

    // The generic linker over-allocates the `.text` node (block-aligned), so its
    // reported size includes trailing zero padding. The Solana bytecode verifier
    // walks the ENTIRE PF_X segment as instructions and rejects a zero opcode
    // (0x00 is not a valid eBPF opcode), so the bytecode segment must cover only
    // the real instruction stream. Trim trailing all-zero 8-byte instruction
    // slots: a valid final instruction (exit/jump/alu) is never all-zero, so any
    // trailing zero qword is padding. (rodata is data, not instructions — do NOT
    // trim it; its trailing zeros are legitimate and its filesz may be 0.)
    var text_used: u64 = text_copy.len;
    while (text_used >= 8) {
        const w = text_copy[@intCast(text_used - 8)..][0..8];
        if (!std.mem.allEqual(u8, w, 0)) break; // last real instruction found

        text_used -= 8;
    }

    // Invariant guard: after trimming, the final 8-byte slot must be a recognized
    // control-flow terminator so a future codegen change that legitimately emits
    // trailing zero-filled bytes inside `.text` cannot silently truncate real
    // instructions. sBPF functions end in `exit` (opcode 0x95) or a `ja` back-edge
    // (0x05); either is a valid last instruction. (A non-empty `.text` with no
    // recognized terminator means the trim ate into real code.)
    if (text_used >= 8) {
        const last_op = text_copy[@intCast(text_used - 8)];
        if (last_op != 0x95 and last_op != 0x05)
            return error.SbpfTextMissingTerminator;
    }

    // Lay out the new file: ehdr | phdr[0] | phdr[1] | rodata (pad8) | text (pad8).
    const rodata_filesz = align8(rodata_size);
    const text_filesz = align8(text_used);
    const rodata_off = content_start;
    const text_off = rodata_off + rodata_filesz;
    const total_len = text_off + text_filesz;

    const buf = try gpa.alloc(u8, @intCast(total_len));
    defer gpa.free(buf);
    @memset(buf, 0);

    // ── ELF header (typed; SIMD-0189 strict file-header constraints) ─────────
    const ehdr: Ehdr = .{
        .ident = .{
            .class = .@"64",
            .data = .@"2LSB",
            .version = 1,
            .osabi = .NONE,
            .abiversion = 0,
        },
        .type = .DYN,
        .machine = .BPF,
        .version = 1,
        // e_entry must fall within the bytecode segment: the generic layout put
        // `entrypoint` at `entry_vaddr` within `.text` (base `text_vaddr`);
        // relocate it onto the SIMD-0189 code VA base.
        .entry = text_vaddr_base + (if (own) |x| x.entry else entry_vaddr - text_vaddr),
        .phoff = phoff,
        .shoff = 0,
        .flags = .{ .int = 0x3 }, // sBPFv3 (FEAT-001 PC3)
        .ehsize = @intCast(ehdr_size),
        .phentsize = @intCast(phdr_size),
        .phnum = phnum,
        .shentsize = 0,
        .shnum = 0,
        .shstrndx = 0,
    };
    const ehdr_bytes = std.mem.asBytes(&ehdr);
    @memcpy(buf[0..ehdr_bytes.len], ehdr_bytes);

    // ── Program headers: [0] ro-data PF_R @0, [1] bytecode PF_X @1<<32 ───────
    const phdrs = [2]Phdr{
        .{
            .type = .LOAD,
            .flags = .{ .R = true },
            .offset = rodata_off,
            .vaddr = 0,
            .paddr = 0,
            .filesz = rodata_filesz,
            .memsz = rodata_filesz,
            .@"align" = 8,
        },
        .{
            .type = .LOAD,
            .flags = .{ .X = true },
            .offset = text_off,
            .vaddr = text_vaddr_base,
            .paddr = text_vaddr_base,
            .filesz = text_filesz,
            .memsz = text_filesz,
            .@"align" = 8,
        },
    };
    const phdr_bytes = std.mem.sliceAsBytes(phdrs[0..]);
    @memcpy(buf[@intCast(phoff)..][0..phdr_bytes.len], phdr_bytes);

    // ── Section payloads ────────────────────────────────────────────────────
    @memcpy(buf[@intCast(rodata_off)..][0..rodata_copy.len], rodata_copy);
    @memcpy(buf[@intCast(text_off)..][0..@intCast(text_used)], text_copy[0..@intCast(text_used)]);

    // Release the memory map before rewriting the file: `elf.mf` still holds an
    // active mapping of the (larger) generic image, and writing/truncating under
    // a live mmap aliases undefined. The section bytes are already copied to the
    // heap above, so unmapping now is safe. (This is the final flush of the link.)
    elf.mf.unmap();

    // Overwrite the output file with the SIMD-0189 image and truncate to length.
    const out_file = elf.base.file.?;
    try out_file.writePositionalAll(io, buf, 0);
    try out_file.setLength(io, total_len);
}

/// The two segments of a Solana program, with every address in them final.
const BpfImage = struct {
    rodata: []u8,
    text: []u8,
    /// In `text`.
    entry: u64,

    const text_base = 1 << 32;
    /// Address 0 stays unused: a pointer to a constant there would be null.
    const rodata_start = 8;

    /// A function or a constant.
    const Piece = struct {
        bytes: []const u8,
        /// In the file as the linker laid it out.
        vaddr: u64,
        code: bool,
        /// In its segment.
        at: u64,

        fn address(p: Piece) u64 {
            return p.at + @as(u64, if (p.code) text_base else 0);
        }
    };
};

/// Collects what the entry point needs (without one: what every exported function needs) and puts
/// it together. The code of functions nobody calls stays out, and with it their errors: a function
/// that has no translation is a call of one that does not exist (`codegen/bpf.sig`).
fn bpfImage(elf: *Elf) !BpfImage {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;

    // The relocations of a node.
    var first: std.AutoHashMapUnmanaged(MappedFile.Node.Index, usize) = .empty;
    defer first.deinit(gpa);
    const next = try gpa.alloc(usize, elf.relocs.items.len);
    defer gpa.free(next);
    const end = std.math.maxInt(usize);
    for (elf.relocs.items, next, 0..) |*reloc, *n, i| {
        n.* = end;
        if (reloc.bits.deleted) continue;
        const gop = try first.getOrPut(gpa, reloc.node);
        if (gop.found_existing) n.* = gop.value_ptr.*;
        gop.value_ptr.* = i;
    }

    var pieces: std.array_hash_map.Auto(MappedFile.Node.Index, BpfImage.Piece) = .empty;
    defer pieces.deinit(gpa);
    var missing: std.array_hash_map.Auto(Symbol.Id, void) = .empty;
    defer missing.deinit(gpa);
    var failed = false;

    const entry_ni: ?MappedFile.Node.Index = entry: {
        const gsi = (elf.entry_gsi.unwrap() orelse break :entry null).resolveAlias(elf);
        if (!gsi.defined(elf)) break :entry null;
        const ni = gsi.ptr(elf).symtab_index.ptr(elf).node.unwrap() orelse break :entry null;
        try pieces.put(gpa, ni, elf.bpfPiece(ni) orelse
            return diags.fail("entry point symbol {q} is not a function", .{gsi.name(elf)}));
        break :entry ni;
    };
    if (entry_ni == null) for (0..elf.globals.items.len) |i| {
        const gsi: Symbol.Global.Index = @fromBackingInt(@intCast(i));
        // The library's own functions are weak.
        if (gsi.ptr(elf).status.bind == .weak or !gsi.defined(elf)) continue;
        const ni = gsi.ptr(elf).symtab_index.ptr(elf).node.unwrap() orelse continue;
        if (elf.bpfPiece(ni)) |p| try pieces.put(gpa, ni, p);
    };

    // `pieces` grows on the way.
    var k: usize = 0;
    while (k < pieces.count()) : (k += 1) {
        var i = first.get(pieces.keys()[k]) orelse end;
        while (i != end) : (i = next[i]) {
            const reloc_target = elf.relocs.items[i].target();
            const ni = elf.bpfTargetNode(reloc_target) orelse {
                failed = true;
                const id = switch (reloc_target) {
                    .symbol => |x| x,
                    .section, .node => {
                        diags.addError("unsupported reference to a section, in {q}", .{elf.bpfName(pieces.keys()[k])});
                        continue;
                    },
                };
                if ((try missing.getOrPut(gpa, id)).found_existing) continue;
                diags.addError("{s} {q}, used by {q}", .{
                    if (id.resolveAlias(elf).index(elf).shndx(elf) == .UNDEF)
                        "undefined symbol"
                    else
                        "a Solana program has no writable data:",
                    elf.bpfSymbolName(id),
                    elf.bpfName(pieces.keys()[k]),
                });
                continue;
            };
            if (pieces.contains(ni)) continue;
            const piece = elf.bpfPiece(ni) orelse {
                failed = true;
                if (reloc_target == .symbol and (try missing.getOrPut(gpa, reloc_target.symbol)).found_existing) continue;
                diags.addError("a Solana program has no writable data: {q}, used by {q}", .{
                    if (reloc_target == .symbol) elf.bpfSymbolName(reloc_target.symbol) else elf.bpfName(ni),
                    elf.bpfName(pieces.keys()[k]),
                });
                continue;
            };
            try pieces.put(gpa, ni, piece);
        }
    }
    if (failed) return error.AlreadyReported;

    var text_size: u64 = 0;
    var rodata_size: u64 = BpfImage.rodata_start;
    for (pieces.keys(), pieces.values()) |ni, *p| {
        if (p.code) {
            if (p.bytes.len % 8 != 0) return error.SbpfCodeNotInstructions;
            p.at = text_size;
            text_size += p.bytes.len;
        } else {
            p.at = std.mem.alignForward(u64, rodata_size, ni.alignment(&elf.mf).toByteUnits());
            rodata_size = p.at + p.bytes.len;
        }
    }
    if (rodata_size == BpfImage.rodata_start) rodata_size = 0;

    const text = try gpa.alloc(u8, @intCast(text_size));
    errdefer gpa.free(text);
    const rodata = try gpa.alloc(u8, @intCast(rodata_size));
    errdefer gpa.free(rodata);
    @memset(rodata, 0);

    for (pieces.keys(), pieces.values()) |piece_ni, p| {
        const out = (if (p.code) text else rodata)[@intCast(p.at)..][0..p.bytes.len];
        @memcpy(out, p.bytes);
        var i = first.get(piece_ni) orelse end;
        while (i != end) : (i = next[i]) {
            const reloc = &elf.relocs.items[i];
            const reloc_target = reloc.target();
            const to = pieces.get(elf.bpfTargetNode(reloc_target).?).?;
            const val = (reloc_target.value(elf) -% to.vaddr) +% to.address() +% reloc.addend.unsigned;
            const need: u64, const kind: enum { lddw, call, address } = switch (reloc.bits.type.target) {
                .special => switch (reloc.bits.type.action.special) {
                    .sbf_lddw => .{ 16, .lddw },
                    .sbf_call => .{ 8, .call },
                    else => return error.UnsupportedSbpfRelocation,
                },
                .abs => switch (reloc.bits.type.action.simple.dest) {
                    .@"64" => .{ 8, .address },
                    else => return error.UnsupportedSbpfRelocation,
                },
                else => return error.UnsupportedSbpfRelocation,
            };
            if (reloc.offset > out.len or out.len - reloc.offset < need) return error.SbpfRelocationOutOfBounds;
            const dest = out[@intCast(reloc.offset)..];
            switch (kind) {
                .lddw => {
                    if (dest[0] != 0x18 or dest[8] != 0) return error.SbpfRodataRelocNotLddw;
                    bpfLddwSplit(val, dest, .little);
                },
                .call => {
                    if (!to.code or dest[0] != 0x85) return error.SbpfCallNotOfFunction;
                    std.mem.writeInt(i32, dest[4..8], try bpfCallImm(val, p.address() + reloc.offset), .little);
                },
                .address => std.mem.writeInt(u64, dest[0..8], val, .little),
            }
        }
    }
    return .{ .rodata = rodata, .text = text, .entry = if (entry_ni) |ni| pieces.get(ni).?.at else 0 };
}
/// The code or constant at this node, or null if it is something else.
fn bpfPiece(elf: *Elf, ni: MappedFile.Node.Index) ?BpfImage.Piece {
    const bytes = ni.slice(&elf.mf);
    const size: u64 = switch (elf.getNode(ni)) {
        .input_section => |isi| isi.ptr(elf).size,
        .merge_section => bytes.len,
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| mi.zav(elf).symbol().id().size(elf),
        else => return null,
    };
    const shndx = elf.getNodeShndx(ni);
    const flags = shndx.flags(elf);
    if (!flags.ALLOC) return null;
    if (flags.WRITE and !flags.EXECINSTR and
        !std.mem.startsWith(u8, shndx.name(elf).slice(elf), ".data.rel.ro")) return null;
    return .{
        .bytes = bytes[0..@intCast(size)],
        .vaddr = elf.getNodeVAddr(ni),
        .code = flags.EXECINSTR,
        .at = 0,
    };
}
fn bpfTargetNode(elf: *const Elf, reloc_target: Reloc.Target) ?MappedFile.Node.Index {
    return switch (reloc_target) {
        .symbol => |id| id.resolveAlias(elf).index(elf).ptr(elf).node.unwrap(),
        .section => null,
        .node => |ni| ni,
    };
}
fn bpfSymbolName(elf: *const Elf, id: Symbol.Id) []const u8 {
    const name: Section.Merge.Entry.Ref(.strtab) = @fromBackingInt(switch (elf.symPtr(id.index(elf))) {
        inline else => |sym| elf.targetLoad(&sym.name),
    });
    return name.slice(elf);
}
fn bpfName(elf: *const Elf, ni: MappedFile.Node.Index) []const u8 {
    return switch (elf.getNode(ni)) {
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| elf.bpfSymbolName(mi.zav(elf).symbol().id()),
        else => "an input file",
    };
}

/// A piece of a program for AVR: a function, a constant or a variable.
const AvrPiece = struct {
    bytes: []const u8,
    /// In the file as the linker laid it out.
    vaddr: u64,
    where: Where,
    alignment: u64,
    /// Where it goes: as `link.avr` counts, data behind `link.avr.ram`.
    at: u64 = undefined,

    /// Its number in the file; 0 for the rare ones.
    fn section(p: *const AvrPiece) u16 {
        return switch (p.where) {
            .data => 2,
            .zero, .noinit => 3,
            .eeprom, .fuse, .lock => 0,
            else => 1,
        };
    }

    const Where = enum {
        /// A table of vectors of the program's own.
        vectors,
        flash,
        flash1,
        flash2,
        flash3,
        flash4,
        flash5,
        code,
        /// RAM that the start of the program copies from behind the code, clears, or leaves alone.
        data,
        zero,
        noinit,
        eeprom,
        fuse,
        lock,

        fn isRam(w: Where) bool {
            return w == .data or w == .zero or w == .noinit;
        }
        /// Kept though nobody refers to it.
        fn isRoot(w: Where) bool {
            return switch (w) {
                .vectors, .eeprom, .fuse, .lock => true,
                else => false,
            };
        }
        /// Those of the last three.
        fn base(w: Where) u32 {
            return switch (w) {
                .eeprom => 0x81_0000,
                .fuse => 0x82_0000,
                .lock => 0x83_0000,
                else => unreachable,
            };
        }
    };
};
/// What a relocation of AVR refers to.
const AvrTarget = union(enum) {
    /// How far behind the start of what is at the node.
    node: struct { ni: MappedFile.Node.Index, off: u64 },
    /// Variables of input files that begin as zeros.
    bss: u64,
    /// A symbol that `finalizeAvr` defines.
    own: AvrOwn,
    absolute: u64,
    undefined: Symbol.Id,
    /// A section that does not belong to the program.
    other,
};
/// By their names. What starts a program needs them (lib/std/start_avr.sig, or that of avr-libc).
const AvrOwn = enum {
    __data_start,
    __data_end,
    __data_load_start,
    __data_load_end,
    __bss_start,
    __bss_end,
    __heap_start,
    /// The last address of the RAM.
    __stack,
};

fn avrTarget(elf: *const Elf, reloc_target: Reloc.Target) AvrTarget {
    const id = switch (reloc_target) {
        .node => |ni| return .{ .node = .{ .ni = ni, .off = 0 } },
        .section => return .other,
        .symbol => |x| x.resolveAlias(elf),
    };
    const si = id.index(elf);
    if (si.ptr(elf).node.unwrap()) |ni| return .{ .node = .{ .ni = ni, .off = id.value(elf) -% elf.getNodeVAddr(ni) } };
    const shndx = si.shndx(elf);
    if (shndx == .UNDEF) {
        if (std.meta.stringToEnum(AvrOwn, elf.bpfSymbolName(id))) |x| return .{ .own = x };
        switch (id.unwrap()) {
            .local => {},
            .global => |gsi| if (gsi.ptr(elf).status.bind == .weak) return .{ .absolute = 0 },
        }
        return .{ .undefined = id };
    }
    if (shndx == elf.shndx.bss) return .{ .bss = id.value(elf) -% shndx.vaddr(elf) };
    if (shndx == .ABS) return .{ .absolute = id.value(elf) };
    return .other;
}
/// What is at this node, or null if it does not belong to the program.
fn avrPiece(elf: *Elf, ni: MappedFile.Node.Index, has_relocs: bool) ?AvrPiece {
    const bytes = ni.slice(&elf.mf);
    const size: u64 = switch (elf.getNode(ni)) {
        .input_section => |isi| isi.ptr(elf).size,
        .merge_section => bytes.len,
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| mi.zav(elf).symbol().id().size(elf),
        else => return null,
    };
    const shndx = elf.getNodeShndx(ni);
    const flags = shndx.flags(elf);
    if (!flags.ALLOC) return null;
    const name = shndx.name(elf).slice(elf);
    const is = struct {
        fn f(x: []const u8, part: []const u8) bool {
            return std.mem.startsWith(u8, x, part) and (x.len == part.len or x[part.len] == '.');
        }
    }.f;
    const own = bytes[0..@intCast(size)];
    const where: AvrPiece.Where = if (is(name, ".vectors"))
        .vectors
    else if (is(name, ".progmem"))
        .flash
    else if (is(name, ".progmem1"))
        .flash1
    else if (is(name, ".progmem2"))
        .flash2
    else if (is(name, ".progmem3"))
        .flash3
    else if (is(name, ".progmem4"))
        .flash4
    else if (is(name, ".progmem5"))
        .flash5
    else if (is(name, ".eeprom"))
        .eeprom
    else if (is(name, ".fuse"))
        .fuse
    else if (is(name, ".lock"))
        .lock
    else if (is(name, ".noinit"))
        .noinit
    else if (flags.EXECINSTR)
        .code
    else data: {
        if (has_relocs) break :data .data;
        // Room in the program memory only for what is not zero.
        const undef = switch (elf.getNode(ni)) {
            .nav => |nmi| undef: {
                const ip = &elf.base.comp.zcu.?.intern_pool;
                break :undef ip.isUndef(ip.getNav(nmi.nav(elf)).resolved.?.value);
            },
            else => false,
        };
        break :data if (undef or std.mem.allEqual(u8, own, 0)) .zero else .data;
    };
    return .{
        .bytes = own,
        .vaddr = elf.getNodeVAddr(ni),
        .where = where,
        .alignment = @max(ni.alignment(&elf.mf).toByteUnits(), @as(u64, if (where == .code or where == .vectors) 2 else 1)),
    };
}
/// The number of `__vector_1` and the like, as handlers of interrupts are called.
fn avrVector(name: []const u8) ?u32 {
    const prefix = "__vector_";
    if (!std.mem.startsWith(u8, name, prefix) or name.len == prefix.len or !std.ascii.isDigit(name[prefix.len])) return null;
    const n = std.fmt.parseInt(u32, name[prefix.len..], 10) catch return null;
    return if (n == 0 or n > 255) null else n;
}

/// Writes the program for AVR. As for Solana, only what it uses is in it: what the entry point, the
/// handlers of interrupts and a table of vectors refer to. From address 0 of the program memory on:
///
///   the vectors: a jump to the entry point, and one to each `__vector_N`; missing ones start the
///   program again. Or the section ".vectors", if the program has one.
///   jumps to functions that pointers cannot reach
///   constants of the address space `.flash`
///   functions, and between them the constants of `.flash1` to `.flash5` in their 64 KB
///   the first values of the variables, which `_start` copies to the RAM
fn finalizeAvr(elf: *Elf) !void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;
    const diags = &comp.link_diags;
    const target = comp.getTarget();
    const cpu = &target.cpu;
    const avr = link.avr;

    // The relocations of a node.
    var first: std.AutoHashMapUnmanaged(MappedFile.Node.Index, usize) = .empty;
    defer first.deinit(gpa);
    const next = try gpa.alloc(usize, elf.relocs.items.len);
    defer gpa.free(next);
    const end = std.math.maxInt(usize);
    for (elf.relocs.items, next, 0..) |*reloc, *n, i| {
        n.* = end;
        if (reloc.bits.deleted) continue;
        const gop = try first.getOrPut(gpa, reloc.node);
        if (gop.found_existing) n.* = gop.value_ptr.*;
        gop.value_ptr.* = i;
    }

    var pieces: std.array_hash_map.Auto(MappedFile.Node.Index, AvrPiece) = .empty;
    defer pieces.deinit(gpa);
    const entry: ?AvrTarget = entry: {
        const gsi = (elf.entry_gsi.unwrap() orelse break :entry null).resolveAlias(elf);
        const to = elf.avrTarget(.{ .symbol = gsi.id() });
        if (to != .node) return diags.fail("entry point symbol {q} is not a function", .{gsi.name(elf)});
        const piece = elf.avrPiece(to.node.ni, first.contains(to.node.ni));
        if (piece == null or piece.?.where != .code) return diags.fail("entry point symbol {q} is not a function", .{gsi.name(elf)});
        try pieces.put(gpa, to.node.ni, piece.?);
        break :entry to;
    };
    var handlers: [256]?AvrTarget = @splat(null);
    var nvectors: u32 = 1;
    var own_vectors = false;
    for (0..elf.globals.items.len) |i| {
        const gsi: Symbol.Global.Index = @fromBackingInt(@intCast(i));
        if (!gsi.defined(elf)) continue;
        const to = elf.avrTarget(.{ .symbol = gsi.id() });
        if (to != .node or pieces.contains(to.node.ni)) continue;
        const piece = elf.avrPiece(to.node.ni, first.contains(to.node.ni)) orelse continue;
        const handler = if (piece.where == .code) avrVector(gsi.name(elf)) else null;
        // Without an entry point nobody says what is needed: everything with a name for others.
        const all = entry == null and gsi.ptr(elf).status.bind != .weak;
        if (handler == null and !piece.where.isRoot() and !all) continue;
        try pieces.put(gpa, to.node.ni, piece);
        if (handler) |n| {
            handlers[n] = to;
            nvectors = @max(nvectors, n + 1);
        }
    }
    // Those without a name for others.
    for (elf.navs.values()) |*zav| {
        const ni = zav.symbol().id().index(elf).ptr(elf).node.unwrap() orelse continue;
        if (pieces.contains(ni)) continue;
        const piece = elf.avrPiece(ni, first.contains(ni)) orelse continue;
        if (piece.where.isRoot()) try pieces.put(gpa, ni, piece);
    }
    for (elf.input_sections.items) |*input| {
        const ni = input.node;
        if (pieces.contains(ni)) continue;
        const piece = elf.avrPiece(ni, first.contains(ni)) orelse continue;
        if (piece.where.isRoot()) try pieces.put(gpa, ni, piece);
    }

    // `pieces` grows on the way.
    var missing: std.array_hash_map.Auto(Symbol.Id, void) = .empty;
    defer missing.deinit(gpa);
    var failed = false;
    var k: usize = 0;
    while (k < pieces.count()) : (k += 1) {
        const user = pieces.keys()[k];
        if (pieces.values()[k].where == .vectors) own_vectors = true;
        var i = first.get(user) orelse end;
        while (i != end) : (i = next[i]) switch (elf.avrTarget(elf.relocs.items[i].target())) {
            .bss, .own, .absolute => {},
            .node => |to| {
                if (pieces.contains(to.ni)) continue;
                try pieces.put(gpa, to.ni, elf.avrPiece(to.ni, first.contains(to.ni)) orelse {
                    failed = true;
                    diags.addError("reference to something that is not part of the program, in {q}", .{elf.bpfName(user)});
                    continue;
                });
            },
            .undefined => |id| {
                failed = true;
                if ((try missing.getOrPut(gpa, id)).found_existing) continue;
                diags.addError("undefined symbol {q}, used by {q}", .{ elf.bpfSymbolName(id), elf.bpfName(user) });
            },
            .other => {
                failed = true;
                diags.addError("unsupported reference to a section, in {q}", .{elf.bpfName(user)});
            },
        };
    }
    if (failed) return error.AlreadyReported;
    if (own_vectors or (entry == null and nvectors == 1)) nvectors = 0;

    // Addresses.
    const long_jumps = cpu.has(.avr, .jmpcall);
    const vector_size: u32 = if (long_jumps) 4 else 2;
    var order: std.ArrayList(u32) = .empty;
    defer order.deinit(gpa);
    try order.ensureTotalCapacity(gpa, pieces.count());
    for (std.enums.values(AvrPiece.Where)) |where| {
        for (pieces.values(), 0..) |*p, i| if (p.where == where) order.appendAssumeCapacity(@intCast(i));
    }
    // Which functions pointers refer to, if some of them may be out of reach: the place of a jump.
    var stubs: std.array_hash_map.Auto(u64, AvrTarget) = .empty;
    defer stubs.deinit(gpa);
    var total: u64 = @as(u64, nvectors) * vector_size;
    for (pieces.values()) |*p| if (@backingInt(p.where) <= @backingInt(AvrPiece.Where.data)) {
        total += p.bytes.len + p.alignment;
    };
    const has_far_constants = for (pieces.values()) |*p| {
        switch (p.where) {
            .flash1, .flash2, .flash3, .flash4, .flash5 => break true,
            else => {},
        }
    } else false;
    if (total > avr.near or has_far_constants) for (pieces.keys()) |ni| {
        var i = first.get(ni) orelse end;
        while (i != end) : (i = next[i]) {
            const reloc = &elf.relocs.items[i];
            const kind = avrKind(reloc) orelse continue;
            if (!avr.isPointer(kind)) continue;
            const to = elf.avrTarget(reloc.target());
            if (to != .node) continue;
            try stubs.put(gpa, stubKey(to.node.ni, to.node.off +% reloc.addend.unsigned), to);
        }
    };

    var at: u64 = @as(u64, nvectors) * vector_size;
    var cursor: usize = 0;
    const list = order.items;
    const values = pieces.values();
    while (cursor < list.len and values[list[cursor]].where == .vectors) : (cursor += 1) {
        const p = &values[list[cursor]];
        if (cursor != 0) return diags.fail("more than one table of vectors", .{});
        p.at = 0;
        at = std.mem.alignForward(u64, p.bytes.len, 2);
    }
    const stubs_at = at;
    at += 4 * stubs.count();
    while (cursor < list.len and values[list[cursor]].where == .flash) : (cursor += 1) {
        const p = &values[list[cursor]];
        at = std.mem.alignForward(u64, at, p.alignment);
        p.at = at;
        at += p.bytes.len;
    }
    if (at > 0x1_0000) return diags.fail("the constants in the address space 'flash' do not fit into the first 64 KB: {d} bytes too many", .{at - 0x1_0000});
    // Functions, as many as there is room for before each part of the memory with constants.
    const far_first = cursor;
    while (cursor < list.len and values[list[cursor]].where != .code) : (cursor += 1) {
        if (@backingInt(values[list[cursor]].where) > @backingInt(AvrPiece.Where.code)) break;
    }
    const far_constants = list[far_first..cursor];
    var code_cursor = cursor;
    var banks: [6]u64 = @splat(0);
    for (far_constants) |i| {
        const p = &values[i];
        banks[@backingInt(p.where) - @backingInt(AvrPiece.Where.flash)] += p.bytes.len + p.alignment;
    }
    var far_cursor: usize = 0;
    for (1..banks.len) |bank| {
        if (banks[bank] == 0) continue;
        const start: u64 = @as(u64, bank) << 16;
        while (code_cursor < list.len and values[list[code_cursor]].where == .code) : (code_cursor += 1) {
            const p = &values[list[code_cursor]];
            const a = std.mem.alignForward(u64, at, p.alignment);
            if (a + p.bytes.len > start) break;
            p.at = a;
            at = a + p.bytes.len;
        }
        at = @max(at, start);
        while (far_cursor < far_constants.len) : (far_cursor += 1) {
            const p = &values[far_constants[far_cursor]];
            if (@backingInt(p.where) - @backingInt(AvrPiece.Where.flash) != bank) break;
            at = std.mem.alignForward(u64, at, p.alignment);
            p.at = at;
            at += p.bytes.len;
        }
        if (at > start + 0x1_0000) return diags.fail("the constants in the address space 'flash{d}' do not fit into their 64 KB", .{bank});
    }
    while (code_cursor < list.len and values[list[code_cursor]].where == .code) : (code_cursor += 1) {
        const p = &values[list[code_cursor]];
        at = std.mem.alignForward(u64, at, p.alignment);
        p.at = at;
        at += p.bytes.len;
    }
    const text_size = std.mem.alignForward(u64, at, 2);

    const device = cpu.model.name;
    const memory = avr.memory(device);
    const ram_start: u64 = avr.ram + @as(u64, if (memory) |m| m.start else elf.avrNumber("__DATA_REGION_ORIGIN__") orelse 0);
    var ram_at = ram_start;
    cursor = code_cursor;
    var ends: [3]u64 = undefined;
    for ([_]AvrPiece.Where{ .data, .zero, .noinit }, &ends) |where, *e| {
        while (cursor < list.len and values[list[cursor]].where == where) : (cursor += 1) {
            const p = &values[list[cursor]];
            ram_at = std.mem.alignForward(u64, ram_at, p.alignment);
            p.at = ram_at;
            ram_at += p.bytes.len;
        }
        // Behind Sig's variables without a value those of the input files.
        if (where == .zero) ram_at += elf.shndx.bss.size(elf);
        e.* = ram_at;
    }
    const data_end, const bss_end, const ram_end = ends;
    const bss_at = bss_end - elf.shndx.bss.size(elf);
    var extra: [3]u32 = @splat(0);
    while (cursor < list.len) : (cursor += 1) {
        const p = &values[list[cursor]];
        const x = &extra[@backingInt(p.where) - @backingInt(AvrPiece.Where.eeprom)];
        x.* = @intCast(std.mem.alignForward(u64, x.*, p.alignment));
        p.at = p.where.base() + x.*;
        x.* += @intCast(p.bytes.len);
    }

    const ram_size: ?u64 = if (memory) |m| m.size else elf.avrNumber("__DATA_REGION_LENGTH__");
    var needs_ram = ram_end != ram_start;
    var needs_size = false;
    for (pieces.keys()) |ni| {
        var i = first.get(ni) orelse end;
        while (i != end) : (i = next[i]) switch (elf.avrTarget(elf.relocs.items[i].target())) {
            .own => |x| {
                if (x == .__stack) needs_size = true;
                if (x != .__data_load_start and x != .__data_load_end) needs_ram = true;
            },
            else => {},
        };
    }
    if (memory == null and ((needs_ram and elf.avrNumber("__DATA_REGION_ORIGIN__") == null) or (needs_size and ram_size == null)))
        return diags.fail("where the RAM of {q} is and how large it is are not known: name the device with -mcpu, or define the absolute symbols __DATA_REGION_ORIGIN__ and __DATA_REGION_LENGTH__", .{device});
    if (ram_size) |n| if (ram_end - ram_start > n) return diags.fail("the variables do not fit into the RAM of {q}: {d} bytes of {d}", .{ device, ram_end - ram_start, n });
    if (ram_end > avr.ram + 0x1_0000) return diags.fail("the variables do not fit into the RAM", .{});

    const place: AvrPlaces = .{
        .elf = elf,
        .pieces = &pieces,
        .bss = bss_at,
        .own = .init(.{
            .__data_start = ram_start,
            .__data_end = data_end,
            .__data_load_start = text_size,
            .__data_load_end = text_size + (data_end - ram_start),
            .__bss_start = data_end,
            .__bss_end = bss_end,
            .__heap_start = ram_end,
            .__stack = ram_start + (ram_size orelse 1) - 1,
        }),
    };

    // Contents.
    const text = try gpa.alloc(u8, @intCast(text_size));
    defer gpa.free(text);
    @memset(text, 0xff); // as the memory is without a program
    const data = try gpa.alloc(u8, @intCast(data_end - ram_start));
    defer gpa.free(data);
    @memset(data, 0);
    var others: [3][]u8 = @splat(&.{});
    defer for (others) |x| gpa.free(x);
    for (&others, extra) |*x, n| {
        x.* = try gpa.alloc(u8, n);
        @memset(x.*, 0xff);
    }
    // Relative jumps go around in 8 KB, which is all that a processor without `jmp` has.
    const wraps = !long_jumps;
    if (wraps and text_size + data.len > 0x2000) return diags.fail("the program does not fit into the 8 KB of {q}: {d} bytes", .{ device, text_size + data.len });
    for (0..nvectors) |n| {
        const from = n * vector_size;
        const to = if (n == 0) entry else handlers[n];
        try avrJump(text[from..][0..vector_size], from, if (to) |x| place.of(x).? else 0, wraps);
    }
    for (stubs.keys(), stubs.values(), 0..) |key, to, n| {
        const from = stubs_at + 4 * n;
        const off = @as(u32, @truncate(key));
        try avrJump(text[@intCast(from)..][0..4], from, place.of(.{ .node = .{ .ni = to.node.ni, .off = off } }).?, false);
    }
    for (pieces.keys(), pieces.values()) |ni, *p| {
        const out: []u8 = (switch (p.where) {
            .zero, .noinit => continue,
            .data => data[@intCast(p.at - ram_start)..],
            .eeprom, .fuse, .lock => others[@backingInt(p.where) - @backingInt(AvrPiece.Where.eeprom)][@intCast(p.at - p.where.base())..],
            else => text[@intCast(p.at)..],
        })[0..p.bytes.len];
        @memcpy(out, p.bytes);
        var i = first.get(ni) orelse end;
        while (i != end) : (i = next[i]) {
            const reloc = &elf.relocs.items[i];
            const kind = avrKind(reloc) orelse return error.UnsupportedAvrRelocation;
            const to = elf.avrTarget(reloc.target());
            var val: i64 = @bitCast(place.of(to).? +% reloc.addend.unsigned);
            if (avr.isPointer(kind) and val >= avr.near and to == .node) {
                const n = stubs.getIndex(stubKey(to.node.ni, to.node.off +% reloc.addend.unsigned)).?;
                val = @intCast(stubs_at + 4 * n);
            }
            if (reloc.offset > out.len or out.len - reloc.offset < avr.size(kind).?) return error.AvrRelocationOutOfBounds;
            avr.apply(kind, val, @intCast(p.at + reloc.offset), wraps, out[@intCast(reloc.offset)..]) catch |err| switch (err) {
                error.UnimplementedRelocation => return error.UnsupportedAvrRelocation,
                else => {
                    failed = true;
                    diags.addError("relocation R_AVR_{t} in {q}: {s}", .{ kind, elf.bpfName(ni), switch (err) {
                        error.RelocationOverflow => "the value does not fit",
                        else => "an odd address in the program memory",
                    } });
                },
            };
        }
    }
    if (failed) return error.AlreadyReported;

    // The file.
    var sections: std.ArrayList(avr.Section) = .empty;
    defer sections.deinit(gpa);
    try sections.append(gpa, .{ .name = ".text", .kind = .code, .addr = 0, .load = 0, .bytes = text, .size = @intCast(text.len) });
    try sections.append(gpa, .{ .name = ".data", .kind = .data, .addr = @intCast(ram_start), .load = @intCast(text_size), .bytes = data, .size = @intCast(data.len) });
    try sections.append(gpa, .{ .name = ".bss", .kind = .zero, .addr = @intCast(data_end), .load = @intCast(data_end), .bytes = &.{}, .size = @intCast(ram_end - data_end) });
    for (others, [_][]const u8{ ".eeprom", ".fuse", ".lock" }, [_]AvrPiece.Where{ .eeprom, .fuse, .lock }) |bytes, name, where| {
        if (bytes.len != 0) try sections.append(gpa, .{ .name = name, .kind = .data, .addr = where.base(), .load = where.base(), .bytes = bytes, .size = @intCast(bytes.len) });
    }
    const loaded = sections.items.len;
    defer for (sections.items[loaded..]) |x| gpa.free(x.bytes);
    for (0..elf.shdrs.items.len) |i| {
        const shndx: Section.Index = @fromBackingInt(@intCast(i + 1));
        if (shndx.flags(elf).ALLOC) continue;
        const name = shndx.name(elf).slice(elf);
        if (!std.mem.startsWith(u8, name, ".debug_")) continue;
        const bytes = shndx.node(elf).slice(&elf.mf)[0..@intCast(shndx.size(elf))];
        if (bytes.len == 0) continue;
        try sections.ensureUnusedCapacity(gpa, 1);
        sections.appendAssumeCapacity(.{ .name = name, .kind = .debug, .bytes = try gpa.dupe(u8, bytes), .size = @intCast(bytes.len) });
    }
    if (sections.items.len != loaded) for (elf.relocs.items) |*reloc| {
        // The others are final: places in sections for the debugger.
        if (reloc.bits.deleted) continue;
        if ((avrKind(reloc) orelse continue) != .@"32") continue;
        switch (elf.getNode(reloc.node)) {
            .nav, .uav, .lazy_code, .lazy_const_data => continue,
            else => {},
        }
        const shndx = elf.getNodeShndx(reloc.node);
        if (shndx.flags(elf).ALLOC) continue;
        const name = shndx.name(elf).slice(elf);
        const bytes = for (sections.items[loaded..]) |x| {
            if (std.mem.eql(u8, x.name, name)) break x.bytes;
        } else continue;
        const to = elf.avrTarget(reloc.target());
        const val: u64 = switch (to) {
            .other => continue,
            // All of the code.
            .node => |x| if (elf.getNode(x.ni) == .compile_unit_range)
                0
            else if (elf.getNode(x.ni) == .zav_range_end)
                text_size
            else if (pieces.contains(x.ni))
                place.of(to).? +% reloc.addend.unsigned
            else if (elf.avrPiece(x.ni, true) != null)
                // What the program does not use. No code is there.
                0xffff_ffff
            else
                continue,
            .undefined => 0,
            .bss, .own, .absolute => place.of(to).? +% reloc.addend.unsigned,
        };
        const in = elf.getNodeVAddr(reloc.node) +% reloc.offset -% shndx.vaddr(elf);
        if (in > bytes.len or bytes.len - in < 4) return error.AvrRelocationOutOfBounds;
        std.mem.writeInt(u32, bytes[@intCast(in)..][0..4], @truncate(val), .little);
    };

    var symbols: std.ArrayList(avr.Symbol) = .empty;
    defer symbols.deinit(gpa);
    if (!comp.root_mod.strip) {
        for (pieces.keys(), pieces.values()) |ni, *p| switch (elf.getNode(ni)) {
            .nav, .uav, .lazy_code, .lazy_const_data => try symbols.append(gpa, .{
                .name = elf.bpfName(ni),
                .value = @intCast(p.at),
                .size = @intCast(p.bytes.len),
                .code = p.where == .code,
                .section = p.section(),
            }),
            else => {},
        };
        for (0..elf.globals.items.len) |i| {
            const gsi: Symbol.Global.Index = @fromBackingInt(@intCast(i));
            if (!gsi.defined(elf)) continue;
            const to = elf.avrTarget(.{ .symbol = gsi.id() });
            if (to != .node) continue;
            const p = pieces.getPtr(to.node.ni) orelse continue;
            try symbols.append(gpa, .{
                .name = gsi.name(elf),
                .value = @intCast(place.of(to).?),
                .size = @intCast(gsi.id().size(elf)),
                .code = p.where == .code,
                .section = p.section(),
                .global = true,
            });
        }
        for (std.enums.values(AvrOwn)) |x| try symbols.append(gpa, .{
            .name = @tagName(x),
            .value = @intCast(place.own.get(x)),
            .global = true,
        });
        // In a file the others come first.
        std.mem.sort(avr.Symbol, symbols.items, {}, avr.Symbol.before);
    }
    const file = try avr.writeFile(gpa, .{
        .sections = sections.items,
        .symbols = symbols.items,
        .entry = if (entry) |x| @intCast(place.of(x).?) else 0,
        .flags = avr.flags(cpu),
    });
    defer gpa.free(file);

    // See `finalizeBpfSolanaObject`.
    elf.mf.unmap();
    const out_file = elf.base.file.?;
    try out_file.writePositionalAll(comp.io, file, 0);
    try out_file.setLength(comp.io, file.len);
}
const AvrPlaces = struct {
    elf: *const Elf,
    pieces: *const std.array_hash_map.Auto(MappedFile.Node.Index, AvrPiece),
    bss: u64,
    own: std.enums.EnumArray(AvrOwn, u64),

    /// Null: nothing of the program.
    fn of(x: *const AvrPlaces, to: AvrTarget) ?u64 {
        return switch (to) {
            .node => |n| (x.pieces.getPtr(n.ni) orelse return null).at +% n.off,
            .bss => |off| x.bss +% off,
            .own => |o| x.own.get(o),
            .absolute => |v| v,
            .undefined, .other => null,
        };
    }
};
fn stubKey(ni: MappedFile.Node.Index, off: u64) u64 {
    return (@as(u64, @backingInt(ni)) << 32) | @as(u32, @truncate(off));
}
fn avrKind(reloc: *const Reloc) ?std.elf.R_AVR {
    return if (reloc.bits.type.target == .avr) @fromBackingInt(@as(u32, reloc.bits.type.action.avr.kind)) else null;
}
/// rjmp or jmp at `from`.
fn avrJump(dest: []u8, from: u64, to: u64, wraps: bool) link.avr.Error!void {
    std.mem.writeInt(u16, dest[0..2], if (dest.len == 2) 0xc000 else 0x940c, .little);
    try link.avr.apply(if (dest.len == 2) .@"13_PCREL" else .CALL, @intCast(to), @intCast(from), wraps, dest);
}
/// The value of an absolute symbol.
fn avrNumber(elf: *const Elf, name: []const u8) ?u64 {
    const gsi = elf.globalByName(.{ .name = name, .version = null }) orelse return null;
    const to = elf.avrTarget(.{ .symbol = gsi.id() });
    return if (to == .absolute and gsi.defined(elf)) to.absolute else null;
}

pub fn idle(elf: *Elf) link.Error!bool {
    // This function is called non-deterministically, and so must not affect the layout of any nodes.
    elf.mf.nodes_lock.lock();
    defer elf.mf.nodes_lock.unlock();

    const trace = tracy.trace(@src());
    defer trace.end();

    const comp = elf.base.comp;
    const diags = &comp.link_diags;

    assert(elf.pending_uavs.items.len == 0);
    assert(elf.dwarf.const_pool.pending.items.len == 0);

    task: {
        if (elf.inputs.items.len - elf.input_pending_index > 0) {
            const ii: Input.Index = @fromBackingInt(elf.input_pending_index);
            elf.input_pending_index += 1;
            const input_ptr = ii.ptr(elf);
            const idle_prog_node =
                elf.startIdleProgress(elf.input_prog_node, elf.getNode(input_ptr.extra.node));
            defer idle_prog_node.end();
            input_ptr.flush(elf) catch |err| switch (err) {
                else => |e| return e,
                error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{
                    elf.mf.io_err.?,
                }),
            };
            break :task;
        }
        if (elf.input_sections.items.len - elf.input_section_pending_index > 0) {
            const isi: Input.Section.Index = @fromBackingInt(elf.input_section_pending_index);
            elf.input_section_pending_index += 1;
            const input_section_ptr = isi.ptr(elf);
            const idle_prog_node =
                elf.startIdleProgress(elf.input_prog_node, elf.getNode(input_section_ptr.node));
            defer idle_prog_node.end();
            input_section_ptr.flush(elf) catch |err| switch (err) {
                else => |e| return e,
                error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{
                    elf.mf.io_err.?,
                }),
            };
            break :task;
        }
        if (elf.one_shot_fixups.items.len > 0) {
            // Each of these is very simple, so an unreasonable amount of overhead would be
            // introduced if we only did one per `idle` call. Also, there is no risk of this work
            // being invalidated. So let's just flush the entire queue at once.
            for (elf.one_shot_fixups.items) |isw| {
                const dest_slice = isw.node.slice(&elf.mf)[@intCast(isw.offset)..][0..4];
                const old: u32 = std.mem.readInt(u32, dest_slice, elf.targetEndian());
                const new: u32 = switch (isw.action) {
                    // zig fmt: off
                    .@"32[12:10] = 0b000" => old & 0b11111111_11111111_11100011_11111111,
                    .@"32[12:10] = 0b111" => old | 0b00000000_00000000_00011100_00000000,
                    .@"32[12:12] = 0b0"   => old & 0b11111111_11111111_11101111_11111111,
                    // zig fmt: on
                };
                std.mem.writeInt(u32, dest_slice, new, elf.targetEndian());
            }
            elf.one_shot_fixups.clearRetainingCapacity();
            break :task;
        }
        if (elf.changed_symtab_index.pop()) |kv| {
            const gsi = kv.key;

            const idle_prog_node = elf.mf.update_prog_node.start(gsi.rawName(elf).slice(elf), 0);
            defer idle_prog_node.end();

            const sym_id = gsi.id();
            const symtab_index = gsi.ptr(elf).symtab_index;

            switch (elf.ehdrType()) {
                .REL => {
                    // Index in `.symtab` has changed. Relocatables are easy, we just need to update
                    // all of the output relocations.
                    var ri = symtab_index.ptr(elf).first_target_reloc;
                    while (ri != .none) {
                        const reloc = ri.ptr(elf);
                        assert(reloc.target_payload.symbol == sym_id);
                        // In relocatables, every symbol relocation has an output relocation.
                        const rela_index = reloc.rela_index.unwrap().?;
                        reloc.relaSection(elf).relaUpdateSym(elf, rela_index, @backingInt(symtab_index));
                        ri = reloc.next;
                    }
                },
                // For other `ET_*` values, the index in `.dynsym` has changed. There are a few
                // places we might have emitted output relocations, depending on whether or not the
                // symbol's value is statically known.
                .EXEC, .DYN => switch (sym_id.classifyValue(elf)) {
                    .static, .static_relative => {
                        // Since the symbol value is statically known, we definitely aren't emitting
                        // any relocation targeting it (we might have `R_*_RELATIVE` relocs but they
                        // don't care about the dynsym index). The only exception is a copy reloc
                        // could exist (and be the *reason* the symbol value is statically known).
                        if (elf.copied_globals.get(gsi)) |copied| {
                            const dynsym_index = gsi.dynsymIndex(elf).?;
                            elf.shndx.rela_dyn.relaUpdateSym(elf, copied.rela_index, dynsym_index);
                        }
                    },
                    .dynamic => {
                        assert(!elf.copied_globals.contains(gsi)); // value would be statically known

                        const dynsym_index = gsi.dynsymIndex(elf).?;

                        // Update symbol relocs:
                        var ri = symtab_index.ptr(elf).first_target_reloc;
                        while (ri != .none) {
                            const reloc = ri.ptr(elf);
                            assert(reloc.target_payload.symbol == sym_id);
                            // There may or may not be a runtime relocation for this symbol reloc.
                            if (reloc.rela_index.unwrap()) |rela_index| {
                                elf.shndx.rela_dyn.relaUpdateSym(elf, rela_index, dynsym_index);
                            }
                            ri = reloc.next;
                        }

                        // Update the PLT entry's reloc if there is one:
                        if (elf.plt.getIndex(gsi)) |plt_index| {
                            // PLT indices exactly match `.rela.plt` relocation indices.
                            elf.shndx.rela_plt.relaUpdateSym(elf, @fromBackingInt(@intCast(plt_index)), dynsym_index);
                        }

                        // Update relocs for any relevant GOT entries:
                        if (elf.got.getIndex(.{ .symbol = sym_id })) |got_index| {
                            elf.updateGotEntry(got_index);
                        }
                        if (elf.got.getIndex(.{ .tpoff = sym_id })) |got_index| {
                            elf.updateGotEntry(got_index);
                        }
                        if (elf.got.getIndex(.{ .tlsgd0 = sym_id })) |got_index| {
                            assert(elf.got.keys()[got_index + 1].tlsgd1 == sym_id);
                            elf.updateGotEntry(got_index);
                            elf.updateGotEntry(got_index + 1);
                        }
                        if (elf.got.getIndex(.{ .tlsdesc0 = sym_id })) |got_index| {
                            assert(elf.got.keys()[got_index + 1].tlsdesc1 == sym_id);
                            elf.updateGotEntry(got_index);
                            elf.updateGotEntry(got_index + 1);
                        }
                    },
                },
            }

            break :task;
        }
        while (elf.mf.updates.pop()) |ni| : (elf.mf.update_prog_node.completeOne()) {
            ni.cleanUpdated(&elf.mf);
            const clean_moved = ni.cleanMoved(&elf.mf);
            const clean_resized = ni.cleanResized(&elf.mf);
            const clean_next_moved = ni.cleanNextMoved(&elf.mf);
            if (!clean_moved and !clean_resized and !clean_next_moved) continue;
            const idle_prog_node = elf.startIdleProgress(elf.mf.update_prog_node, elf.getNode(ni));
            defer idle_prog_node.end();
            if (clean_moved) try elf.flushMoved(ni);
            if (clean_resized) try elf.flushResized(ni);
            if (clean_moved or clean_resized or clean_next_moved) try elf.flushPadding(ni);
            break :task;
        }
        if (elf.bss_moved) {
            elf.bss_moved = false;

            assert(elf.ehdrType() != .REL);

            const idle_prog_node = elf.mf.update_prog_node.start(".bss", 0);
            defer idle_prog_node.end();

            const data_phndx = elf.getNode(elf.ni.data).segment;
            const data_offset: u64, const data_vaddr: u64, const data_filesz: u64 = switch (elf.phdrSlice()) {
                inline else => |phdr| .{
                    elf.targetLoad(&phdr[data_phndx].offset),
                    elf.targetLoad(&phdr[data_phndx].vaddr),
                    elf.targetLoad(&phdr[data_phndx].filesz),
                },
            };

            const old_bss_addr = elf.shndx.bss.vaddr(elf);
            const new_bss_addr = data_vaddr + data_filesz;

            switch (elf.shdrPtr(elf.shndx.bss)) {
                inline else => |shdr| {
                    elf.targetStore(&shdr.offset, @intCast(data_offset + data_filesz));
                    elf.targetStore(&shdr.addr, @intCast(new_bss_addr));
                },
            }

            var symbol_it = elf.shndx.bss.ptr(elf).first_symbol;
            while (symbol_it != Symbol.Id.null) : ({
                symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
            }) {
                symbol_it.flushMoved(elf, symbol_it.value(elf) - old_bss_addr + new_bss_addr);
            }

            var target_reloc_it = elf.section_first_target_reloc.get(elf.shndx.bss) orelse .none;
            while (target_reloc_it != .none) {
                const target_reloc = target_reloc_it.ptr(elf);
                assert(target_reloc.target_payload.section == elf.shndx.bss);
                target_reloc.apply(elf);
                target_reloc_it = target_reloc.next;
            }

            for (elf.copied_globals.keys(), elf.copied_globals.values()) |copied_gsi, *copied| {
                const copied_global_addr = new_bss_addr + copied.bss_offset;
                elf.shndx.rela_dyn.relaSetOffset(elf, copied.rela_index, copied_global_addr);
                copied_gsi.id().flushMoved(elf, copied_global_addr);
            }

            break :task;
        }
    }
    if (elf.inputs.items.len - elf.input_pending_index > 0) return true;
    if (elf.input_sections.items.len - elf.input_section_pending_index > 0) return true;
    if (elf.one_shot_fixups.items.len > 0) return true;
    if (elf.changed_symtab_index.count() > 0) return true;
    if (elf.mf.updates.items.len > 0) return true;
    if (elf.bss_moved) return true;
    return false;
}

fn startIdleProgress(
    elf: *Elf,
    prog_node: std.Progress.Node,
    node: Node,
) std.Progress.Node {
    var name: [std.Progress.Node.max_name_len]u8 = undefined;
    return prog_node.start(name: switch (node) {
        else => |tag| @tagName(tag),
        .well_known_section, .custom_section => |shndx| shndx.name(elf).slice(elf),
        .nav => |nmi| {
            const ip = &elf.base.comp.zcu.?.intern_pool;
            break :name ip.getNav(nmi.nav(elf)).fqn.toSlice(ip);
        },
        .uav => |umi| std.mem.print(&name, "{f}", .{
            Value.fromInterned(umi.value(elf)).fmtValue(elf.base.comp.zcu.?),
        }) catch &name,
        .debug_abbrev => "abbreviation info",
        .debug_addr, .debug_rnglists_header => "address info",
        .debug_info_header, .debug_info_footer => "debug info",
        .debug_line_header => "line info",
        .debug_info_module,
        .debug_info_module_header,
        .debug_rnglists_module,
        => |mi, tag| std.mem.print(&name, "{s} info for {s}", .{
            switch (tag) {
                else => unreachable,
                .debug_info_module, .debug_info_module_header => "debug",
                .debug_rnglists_module => "address",
            },
            mi.zigModule(&elf.dwarf).fully_qualified_name,
        }) catch &name,
        .debug_info_const => |cpi| switch (cpi.val(&elf.dwarf.const_pool)) {
            .generic_poison_type => "debug info for anytype",
            else => |value| std.mem.print(&name, "debug info for {f}", .{
                Value.fromInterned(value).fmtValue(elf.base.comp.zcu.?),
            }) catch &name,
        },
        .debug_info_global => |gi| {
            const ip = &elf.base.comp.zcu.?.intern_pool;
            break :name std.mem.print(&name, "debug info for {f}", .{
                ip.getNav(gi.nav(&elf.dwarf)).fqn.fmt(ip),
            }) catch &name;
        },
        .eh_frame_fde, .debug_frame_fde, .debug_info_func, .debug_line_func => |fi, tag| {
            const ip = &elf.base.comp.zcu.?.intern_pool;
            break :name std.mem.print(&name, "{s} info for {f}", .{
                switch (tag) {
                    else => unreachable,
                    .eh_frame_fde, .debug_frame_fde => "unwind",
                    .debug_info_func => "debug",
                    .debug_line_func => "line",
                },
                ip.getNav(fi.nav(&elf.dwarf)).fqn.fmt(ip),
            }) catch &name;
        },
        .debug_info_decl => |di| {
            const comp = elf.base.comp;
            const zcu = comp.zcu.?;
            break :name std.mem.print(&name, "debug info for {f}", .{
                zcu.fileByIndex(di.srcInst(&elf.dwarf).resolveFile(&zcu.intern_pool)).path.fmt(comp),
            }) catch &name;
        },
        .debug_str_offsets => "string info",
    }, 0);
}

fn genPending(elf: *Elf, pt: Zcu.PerThread) link.Error!void {
    const zcu = elf.base.comp.zcu.?;
    while (elf.pending_uavs.pop()) |umi| {
        var prog_name_buf: [std.Progress.Node.max_name_len]u8 = undefined;
        const prog_name = std.mem.print(&prog_name_buf, "{f}", .{
            Value.fromInterned(umi.value(elf)).fmtValue(zcu),
        }) catch &prog_name_buf;
        const prog_node = elf.const_prog_node.start(prog_name, 0);
        defer prog_node.end();
        try elf.genUav(pt, umi);
    }
    var lazy_it = elf.lazy.iterator();
    while (lazy_it.next()) |lazy| while (lazy.value.map.count() - lazy.value.pending_index > 0) {
        try elf.genLazy(pt, .{ .kind = lazy.key, .index = lazy.value.pending_index });
        lazy.value.pending_index += 1;
    };
    const gpa = elf.base.comp.gpa;
    while (elf.dwarf.pending_decl.instance != .none) {
        const pending = elf.dwarf.pending_decl;
        elf.dwarf.pending_decl = .{ .di = undefined, .instance = .none };
        const debug_info_ni = pending.di.ptr(&elf.dwarf).debug_info_ni.unwrap().?;
        try debug_info_ni.nextMoved(gpa, &elf.mf);
        var di_nw: MappedFile.Node.Writer = undefined;
        debug_info_ni.writer(gpa, &elf.mf, &di_nw);
        defer di_nw.deinit();
        elf.resetNodeRelocs(debug_info_ni);
        try elf.dwarf.genDecl(pt, &di_nw, pending.instance);
        pending.di.ptr(&elf.dwarf).debug_info_size = di_nw.interface.end;
    }
    while (elf.dwarf.qualified_types.count() - elf.dwarf.pending_qualified_type > 0) {
        const qti: Dwarf.QualifiedType.Index = @fromBackingInt(elf.dwarf.pending_qualified_type);
        const debug_info_ni = qti.ptr(&elf.dwarf).debug_info_ni.unwrap().?;
        try debug_info_ni.nextMoved(gpa, &elf.mf);
        var di_nw: MappedFile.Node.Writer = undefined;
        debug_info_ni.writer(gpa, &elf.mf, &di_nw);
        defer di_nw.deinit();
        const first_ri = elf.relocs.items.len;
        defer assert(first_ri == elf.relocs.items.len);
        try elf.dwarf.genDebugInfoQualifiedType(pt, &di_nw, qti);
        elf.dwarf.pending_qualified_type += 1;
    }
    if (elf.dwarf.debug_addr.map.count() - elf.dwarf.debug_addr.pending_index > 0) {
        const debug_addr_ni = elf.dwarf.debug_addr.ni.unwrap().?;
        try debug_addr_ni.resized(gpa, &elf.mf);
        var da_nw: MappedFile.Node.Writer = undefined;
        debug_addr_ni.writer(gpa, &elf.mf, &da_nw);
        defer da_nw.deinit();
        const first_ri = elf.relocs.items.len;
        try elf.dwarf.genPendingDebugAddr(&da_nw);
        try elf.debug_addr_relocs.ensureUnusedCapacity(gpa, elf.relocs.items.len - first_ri);
        for (first_ri..elf.relocs.items.len) |ri|
            elf.debug_addr_relocs.appendAssumeCapacity(@fromBackingInt(@intCast(ri)));
    }
    if (elf.dwarf.debug_str_offsets.map.count() - elf.dwarf.debug_str_offsets.pending_index > 0) {
        const debug_str_offsets_ni = elf.dwarf.debug_str_offsets.ni.unwrap().?;
        try debug_str_offsets_ni.resized(gpa, &elf.mf);
        var dso_nw: MappedFile.Node.Writer = undefined;
        debug_str_offsets_ni.writer(gpa, &elf.mf, &dso_nw);
        defer dso_nw.deinit();
        const first_ri = elf.relocs.items.len;
        try elf.dwarf.genPendingDebugStrOffsets(elf.debug_str_msi.ptr(elf).node, &dso_nw);
        try elf.debug_str_offsets_relocs.ensureUnusedCapacity(gpa, elf.relocs.items.len - first_ri);
        for (first_ri..elf.relocs.items.len) |ri|
            elf.debug_str_offsets_relocs.appendAssumeCapacity(@fromBackingInt(@intCast(ri)));
    }
}

fn genUav(
    elf: *Elf,
    pt: Zcu.PerThread,
    umi: Node.UavMapIndex,
) link.Error!void {
    const comp = elf.base.comp;
    const gpa = comp.gpa;

    const uav_val = umi.value(elf);
    const zav = umi.zav(elf);
    const lsi = zav.symbol();
    const ni = zav.node(elf);

    var nw: MappedFile.Node.Writer = undefined;
    ni.writer(gpa, &elf.mf, &nw);
    defer nw.deinit();
    elf.resetNodeRelocs(ni);
    codegen.generateSymbol(
        &elf.base,
        pt,
        .fromInterned(uav_val),
        &nw.interface,
        .{ .atom_index = Node.toAtom(ni) },
    ) catch |err| switch (err) {
        else => |e| return e,
        error.WriteFailed => switch (nw.err.?) {
            else => |e| return e,
            error.MappedFileIo => return comp.link_diags.fail("failed to write output file: {t}", .{elf.mf.io_err.?}),
        },
    };
    switch (elf.symPtr(lsi.index())) {
        inline else => |sym| elf.targetStore(&sym.size, @intCast(nw.interface.end)),
    }
    // The UAV should already be considered to have moved, because it is created as moved and
    // pending calls to `genUav` always happen before pending calls to `flushMoved`.
    assert(ni.hasMoved(&elf.mf));
}

fn genLazy(elf: *Elf, pt: Zcu.PerThread, lmr: Node.LazyMapRef) link.Error!void {
    const zcu = elf.base.comp.zcu.?;
    const lazy = lmr.lazySymbol(elf);
    if (lazy.ty == .anyerror_type) return;
    const lazy_ty: Type = .fromInterned(lazy.ty);
    var prog_name_buf: [std.Progress.Node.max_name_len]u8 = undefined;
    const prog_name: []const u8 = switch (lazy_ty.zigTypeTag(zcu)) {
        .@"enum" => std.mem.print(&prog_name_buf, "@tagName({f})", .{lazy_ty.fmt(zcu)}) catch &prog_name_buf,
        .error_set => switch (lmr.kind) {
            .code => std.mem.print(&prog_name_buf, "@errorCast({f})", .{lazy_ty.fmt(zcu)}) catch &prog_name_buf,
            .const_data => "@errorName(anyerror)",
        },
        else => unreachable,
    };
    const prog_node = elf.base.comp.link_prog_node.start(prog_name, 0);
    defer prog_node.end();
    try elf.genLazyInner(pt, lmr);
}
fn genLazyInner(elf: *Elf, pt: Zcu.PerThread, lmr: Node.LazyMapRef) link.Error!void {
    const zcu = pt.zcu;
    const gpa = zcu.gpa;

    const lazy = lmr.lazySymbol(elf);
    const zav = lmr.zav(elf);
    const lsi = zav.symbol();
    const ni = zav.node(elf);

    var required_align: InternPool.Alignment = .none;
    {
        var nw: MappedFile.Node.Writer = undefined;
        ni.writer(gpa, &elf.mf, &nw);
        defer nw.deinit();
        elf.resetNodeRelocs(ni);
        codegen.generateLazySymbol(
            &elf.base,
            pt,
            lazy,
            &required_align,
            &nw.interface,
            .none,
            .{ .atom_index = Node.toAtom(ni) },
        ) catch |err| switch (err) {
            else => |e| return e,
            error.WriteFailed => return switch (nw.err.?) {
                else => |e| return e,
                error.MappedFileIo => return zcu.comp.link_diags.fail(
                    "failed to write output file: {t}",
                    .{elf.mf.io_err.?},
                ),
            },
        };
        switch (elf.symPtr(lsi.index())) {
            inline else => |sym| elf.targetStore(&sym.size, @intCast(nw.interface.end)),
        }
    }
    switch (lazy.kind) {
        .code => {},
        .const_data => {
            const resolved_align: Alignment = .fromIp(required_align);
            var parent_ni = ni;
            while (true) {
                switch (elf.getNode(parent_ni)) {
                    else => unreachable,
                    .well_known_section, .custom_section => |shndx| {
                        shndx.ensureAligned(elf, resolved_align) catch |err| switch (err) {
                            else => |e| return e,
                            error.MappedFileIo => return zcu.comp.link_diags.fail(
                                "failed to write output file: {t}",
                                .{elf.mf.io_err.?},
                            ),
                        };
                        break;
                    },
                    .compile_unit_range,
                    .lazy_code,
                    .lazy_const_data,
                    => if (resolved_align.compare(.gt, parent_ni.alignment(&elf.mf)))
                        parent_ni.realign(gpa, &elf.mf, resolved_align) catch |err| switch (err) {
                            else => |e| return e,
                            error.MappedFileIo => return zcu.comp.link_diags.fail(
                                "failed to write output file: {t}",
                                .{elf.mf.io_err.?},
                            ),
                        },
                }
                parent_ni = parent_ni.parent(&elf.mf).unwrap().?;
            }
        },
    }
}

fn flushElfOffset(elf: *Elf, ni: MappedFile.Node.Index) void {
    const elf_offset = elf.computeNodeElfOffset(ni);
    switch (elf.getNode(ni)) {
        else => unreachable,
        .ehdr => assert(elf_offset == 0),
        .shdr => switch (elf.ehdrPtr()) {
            inline else => |ehdr| elf.targetStore(&ehdr.shoff, @intCast(elf_offset)),
        },
        .segment => |phndx| {
            switch (elf.phdrSlice()) {
                inline else => |phdr, class| {
                    const ph = &phdr[phndx];
                    elf.targetStore(&ph.offset, @intCast(elf_offset));
                    switch (elf.targetLoad(&ph.type)) {
                        .PHDR => {
                            const ehdr = @field(elf.ehdrPtr(), @tagName(class));
                            elf.targetStore(&ehdr.phoff, @intCast(elf_offset));
                        },
                        .TLS => {
                            // The `.tbss` section's offset should be at the end of the TLS segment.
                            const tls_filesz = elf.targetLoad(&ph.filesz);
                            const tbss_shdr = @field(elf.shdrPtr(elf.shndx.tbss), @tagName(class));
                            elf.targetStore(&tbss_shdr.offset, @intCast(elf_offset + tls_filesz));
                        },
                        else => if (ni == elf.ni.data) {
                            // The `.bss` section's offset should be at the end of the data segment.
                            const data_filesz = elf.targetLoad(&ph.filesz);
                            const bss_shdr = @field(elf.shdrPtr(elf.shndx.bss), @tagName(class));
                            elf.targetStore(&bss_shdr.offset, @intCast(elf_offset + data_filesz));
                        },
                    }
                },
            }
            var child_oni = ni.first(&elf.mf);
            while (child_oni.unwrap()) |child_ni| : (child_oni = child_ni.next(&elf.mf)) {
                elf.flushElfOffset(child_ni);
            }
        },
        .well_known_section, .custom_section => |shndx| switch (elf.shdrPtr(shndx)) {
            inline else => |shdr| elf.targetStore(&shdr.offset, @intCast(elf_offset)),
        },
    }
}

fn flushMoved(elf: *Elf, ni: MappedFile.Node.Index) std.mem.Allocator.Error!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}", .{Node.fmtDebug(ni, elf)});

    switch (elf.getNode(ni)) {
        .deleted => unreachable,
        .archive, .archive_header => unreachable,
        .archive_input_member, .archive_elf_member_header, .elf => {
            assert(elf.archive != null);
            return;
        },
        .ehdr, .shdr => elf.flushElfOffset(ni),
        .segment => |phndx| {
            elf.flushElfOffset(ni);
            switch (elf.phdrSlice()) {
                inline else => |phdr| {
                    const ph = &phdr[phndx];
                    switch (elf.targetLoad(&ph.type)) {
                        else => unreachable,

                        .NULL, .LOAD => {
                            // Our address changes are handled by `updateSegmentLoadAddresses`, so
                            // there's nothing we need to do here. Don't bubble moved, because our
                            // child nodes only care if our virtual address changes, which is
                            // handled by that other function.
                            return;
                        },

                        .DYNAMIC,
                        .INTERP,
                        .PHDR,
                        .GNU_EH_FRAME,
                        .GNU_RELRO,
                        => {
                            const new_vaddr = elf.computeNodeVAddr(ni);
                            elf.targetStore(&ph.vaddr, @intCast(new_vaddr));
                            elf.targetStore(&ph.paddr, @intCast(new_vaddr));
                        },

                        .TLS => {
                            const new_vaddr = elf.computeNodeVAddr(ni);
                            elf.targetStore(&ph.vaddr, @intCast(new_vaddr));
                            elf.targetStore(&ph.paddr, @intCast(new_vaddr));

                            // Update the address of the `.tdata` section at the start of this segment:
                            switch (elf.shdrPtr(elf.shndx.tdata)) {
                                inline else => |shdr| elf.targetStore(&shdr.addr, @intCast(new_vaddr)),
                            }
                            const maybe_tdata_symbol = elf.shndx.tdata.ptr(elf).first_symbol;
                            switch (maybe_tdata_symbol.index(elf).type(elf)) {
                                else => {}, // no tdata section symbol
                                .SECTION => maybe_tdata_symbol.flushMoved(elf, new_vaddr),
                            }

                            // Update the address of the `.tbss` section at the end of this segment:
                            const tbss_addr = new_vaddr + elf.tbssOffset();
                            switch (elf.shdrPtr(elf.shndx.tbss)) {
                                inline else => |shdr| elf.targetStore(&shdr.addr, @intCast(tbss_addr)),
                            }
                            const maybe_tbss_symbol = elf.shndx.tbss.ptr(elf).first_symbol;
                            switch (maybe_tbss_symbol.index(elf).type(elf)) {
                                else => {}, // no tbss section symbol
                                .SECTION => maybe_tbss_symbol.flushMoved(elf, tbss_addr),
                            }

                            // Do not bubble moved---our child nodes don't care about our virtual
                            // address changing, because symbols in the TLS segment have values
                            // defined relative to the base of the segment. (This is also why we
                            // don't update tbss symbols here.)
                            return;
                        },
                    }
                },
            }
        },
        .well_known_section, .custom_section => |shndx| {
            elf.flushElfOffset(ni);
            const addr = elf.computeNodeVAddr(ni);
            const old_addr: u64, const flags: std.elf.SHF = switch (elf.shdrPtr(shndx)) {
                inline else => |shdr| .{ elf.targetLoad(&shdr.addr), elf.targetLoad(&shdr.flags).shf },
            };

            if (flags.ALLOC) {
                switch (elf.shdrPtr(shndx)) {
                    inline else => |shdr| elf.targetStore(&shdr.addr, @intCast(addr)),
                }

                var symbol_it = shndx.ptr(elf).first_symbol;
                while (symbol_it != Symbol.Id.null) : ({
                    symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
                }) symbol_it.flushMoved(elf, symbol_it.value(elf) - old_addr + addr);
            }

            var target_reloc_it = elf.section_first_target_reloc.get(shndx) orelse .none;
            while (target_reloc_it != .none) {
                const target_reloc = target_reloc_it.ptr(elf);
                assert(target_reloc.target_payload.section == shndx);
                target_reloc.apply(elf);
                target_reloc_it = target_reloc.next;
            }

            if (elf.got.getIndex(.{ .section = shndx })) |got_index| elf.updateGotEntry(got_index);

            if (shndx == elf.shndx.got) {
                const rela_dyn_shndx = elf.shndx.rela_dyn;
                for (elf.got.values()) |opt_rela_index| {
                    const rela_index = opt_rela_index.unwrap() orelse continue;
                    rela_dyn_shndx.relaAdjustOffset(elf, rela_index, old_addr, addr);
                }
                for (elf.got_relocs.keys()) |ri| ri.ptr(elf).apply(elf);
                if (elf.ehdrMachine() == .@"386") {
                    // Position-independent entries of the PLT are relative to the GOT.
                    for (0..elf.plt.count()) |plt_index| elf.writeI386PltEntry(@intCast(plt_index));
                } else if (elf.ehdrMachine() == .PPC64) {
                    // So are these, and the first word is an address in it.
                    elf.updateGotEntry(elf.got.getIndex(.{ .reserved = 0 }).?);
                    for (0..elf.plt.count()) |plt_index| elf.writePpcPltEntry(@intCast(plt_index));
                }
            } else if (shndx == elf.shndx.got_plt) {
                elf.flushMovedPltSection(.got_plt, old_addr, addr);
            } else if (shndx == elf.shndx.plt) {
                elf.applyNodeRelocs(ni, .{ .first_reloc = elf.plt_first_reloc });
                elf.flushMovedPltSection(.plt, old_addr, addr);
            } else if (shndx == elf.shndx.plt_sec) {
                elf.flushMovedPltSection(.plt_sec, old_addr, addr);
            } else if (shndx == elf.shndx.eh_frame_hdr) {
                elf.applyNodeRelocs(ni, .{ .first_reloc = elf.eh_frame_hdr_first_reloc });
            }

            if (!flags.ALLOC) {
                // Do not bubble moved---our virtual address hasn't changed (because it's always 0
                // for non-ALLOC sections), so there's nothing for our children to worry about.
                return;
            }
        },
        .input_section => |isi| {
            const input_section = isi.ptr(elf);
            const old_section_addr = input_section.vaddr;
            const new_section_addr = elf.computeNodeVAddr(ni);
            input_section.vaddr = new_section_addr;

            var symbol_it = input_section.first_symbol;
            while (symbol_it != Symbol.Id.null) : ({
                symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
            }) symbol_it.flushMoved(elf, symbol_it.value(elf) - old_section_addr + new_section_addr);

            elf.applyNodeTargetRelocs(ni, input_section.first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = input_section.first_reloc });
        },
        .merge_section => |msi| {
            const merge_section = msi.ptr(elf);
            const old_section_addr = merge_section.vaddr;
            const new_section_addr = elf.computeNodeVAddr(ni);
            merge_section.vaddr = new_section_addr;

            var symbol_it = merge_section.first_symbol;
            while (symbol_it != Symbol.Id.null) : ({
                symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
            }) symbol_it.flushMoved(elf, symbol_it.value(elf) - old_section_addr + new_section_addr);

            elf.applyNodeTargetRelocs(ni, merge_section.first_target_reloc);
        },
        inline .compile_unit_range,
        => |zri| elf.applyNodeTargetRelocs(ni, zri.ptr(elf).first_target_reloc),
        .zav_range_end => switch (elf.getNode(ni.parent(&elf.mf).unwrap().?)) {
            else => unreachable,
            inline .compile_unit_range,
            => |zri| elf.applyNodeTargetRelocs(ni, zri.ptr(elf).end_first_target_reloc),
        },
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi, tag| {
            const new_addr = elf.computeNodeVAddr(ni);
            const zav = mi.zav(elf);

            var symbol_it = zav.first_symbol;
            while (symbol_it != Symbol.Id.null) : ({
                symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
            }) symbol_it.flushMoved(elf, new_addr | elf.thumbBit(symbol_it));

            elf.applyNodeRelocs(ni, .{
                .first_reloc = zav.first_reloc,
                .skip_nodes = switch (tag) {
                    else => comptime unreachable,
                    .nav => if (elf.dwarf.getFuncIfExists(mi.nav(elf))) |fi| .{
                        fi.ptr(&elf.dwarf).debug_info_ni,
                        fi.ptr(&elf.dwarf).debug_line_ni,
                    } else @splat(.none),
                    .uav, .lazy_code, .lazy_const_data => @splat(.none),
                },
            });
        },
        .debug_abbrev => elf.applyNodeTargetRelocs(ni, elf.debug_abbrev_first_target_reloc),
        .debug_addr => {
            elf.applyNodeTargetRelocs(ni, elf.debug_addr_first_target_reloc);
            for (elf.debug_addr_relocs.items) |ri| {
                const reloc = ri.ptr(elf);
                assert(reloc.node == ni);
                reloc.apply(elf);
            }
        },
        .eh_frame_cie, .eh_frame_footer => {},
        .eh_frame_fde => |fi| {
            const debug_fde = &DebugFunc.ptr(fi, elf).fde.eh_frame;
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, fi.ptr(&elf.dwarf).fde.eh_frame
                .first_target_reloc);
            elf.applyNodeTargetRelocs(ni, debug_fde.first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = debug_fde.first_reloc });
        },
        .debug_frame_cie => elf.applyNodeTargetRelocs(ni, elf.debug_frame_cie_first_target_reloc),
        .debug_frame_fde => |fi| elf.applyNodeRelocs(ni, .{
            .first_reloc = DebugFunc.ptr(fi, elf).fde.debug_frame.first_reloc,
        }),
        .debug_info_header => elf.applyNodeRelocs(ni, .{
            .first_reloc = elf.debug_info_header_first_reloc,
        }),
        .debug_info_module => |mi| elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, mi.ptr(&elf.dwarf)
            .debug_info_first_target_reloc),
        .debug_info_module_header => {},
        .debug_info_qualified_type => |qti| elf.dwarf.applyNodeTargetRelocs(
            &elf.mf,
            ni,
            qti.ptr(&elf.dwarf).debug_info_first_target_reloc,
        ),
        .debug_info_const => |cpi| {
            const debug_const: *const DebugConst = .ptr(cpi, elf);
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, Dwarf.Const.ptr(cpi, &elf.dwarf)
                .debug_info_first_target_reloc);
            elf.applyNodeTargetRelocs(ni, debug_const.debug_info_first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = debug_const.debug_info_first_reloc });
        },
        .debug_info_global => |gi| {
            const debug_global: *const DebugGlobal = .ptr(gi, elf);
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, gi.ptr(&elf.dwarf)
                .debug_info_first_target_reloc);
            elf.applyNodeTargetRelocs(ni, debug_global.debug_info_first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = debug_global.debug_info_first_reloc });
        },
        .debug_info_func => |fi| {
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, fi.ptr(&elf.dwarf)
                .debug_info_first_target_reloc);
            elf.applyNodeRelocs(ni, .{
                .first_reloc = DebugFunc.ptr(fi, elf).debug_info_first_reloc,
                .skip_nodes = .{
                    if (elf.navs.getPtr(fi.nav(&elf.dwarf))) |zav| .wrap(zav.node(elf)) else .none,
                    fi.ptr(&elf.dwarf).debug_line_ni,
                },
            });
        },
        .debug_info_decl => |di| {
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, di.ptr(&elf.dwarf)
                .debug_info_first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = DebugDecl.ptr(di, elf).debug_info_first_reloc });
        },
        .debug_info_footer => {},
        .debug_line_header => {
            elf.applyNodeTargetRelocs(ni, elf.debug_line_header_first_target_reloc);
            elf.applyNodeRelocs(ni, .{ .first_reloc = elf.debug_line_header_first_reloc });
        },
        .debug_line_func => |fi| elf.applyNodeRelocs(ni, .{
            .first_reloc = DebugFunc.ptr(fi, elf).debug_line_first_reloc,
            .skip_nodes = .{
                if (elf.navs.getPtr(fi.nav(&elf.dwarf))) |zav| .wrap(zav.node(elf)) else .none,
                fi.ptr(&elf.dwarf).debug_info_ni,
            },
        }),
        .debug_rnglists_header => elf.applyNodeTargetRelocs(ni, elf
            .debug_rnglists_header_first_target_reloc),
        .debug_rnglists_compile_unit => {
            for (elf.debug_rnglists_compile_unit_relocs.items) |ri| {
                const reloc = ri.ptr(elf);
                assert(reloc.node == ni);
                reloc.apply(elf);
            }
            elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, elf.dwarf
                .debug_rnglists.compile_unit_first_target_reloc);
        },
        .debug_rnglists_module => |mi| elf.dwarf.applyNodeTargetRelocs(&elf.mf, ni, mi.ptr(&elf.dwarf)
            .debug_rnglists_first_target_reloc),
        .debug_str_offsets => {
            elf.applyNodeTargetRelocs(ni, elf.debug_str_offsets_first_target_reloc);
            for (elf.debug_str_offsets_relocs.items) |ri| {
                const reloc = ri.ptr(elf);
                assert(reloc.node == ni);
                reloc.apply(elf);
            }
        },
    }
    try ni.childrenMoved(elf.base.comp.gpa, &elf.mf);
}

/// Takes the unused space out of a file that is not going to be updated. All sizes have to be known.
fn compact(elf: *Elf) Error!void {
    const gpa = elf.base.comp.gpa;
    const padding = elf.codePadding();

    for (0..elf.nodes.len) |node_index| {
        const ni: MappedFile.Node.Index = @fromBackingInt(@intCast(node_index));
        const node = elf.getNode(ni);
        // Only leaf nodes have a size that is not that of what is in them.
        if (node == .deleted or ni.first(&elf.mf) != .none) continue;
        const used_size: u64 = switch (node) {
            .shdr => switch (elf.ehdrPtr()) {
                inline else => |ehdr| (elf.shdrs.items.len + 1) * @as(u64, elf.targetLoad(&ehdr.shentsize)),
            },
            .custom_section => |shndx| shndx.size(elf),
            .merge_section => |msi| msi.ptr(elf).free_offset,
            inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| mi.zav(elf).symbol().id().size(elf),
            .debug_abbrev => elf.dwarf.debug_abbrev.size(),
            .debug_addr => elf.dwarf.debug_addr.size(&elf.dwarf),
            .debug_str_offsets => elf.dwarf.debug_str_offsets.size(&elf.dwarf),
            .eh_frame_cie => elf.dwarf.frame.eh_cie_size,
            .debug_frame_cie => elf.dwarf.frame.debug_cie_size,
            .eh_frame_fde, .debug_frame_fde => |fi| fi.ptr(&elf.dwarf).fde_size,
            .debug_info_header => elf.dwarf.debug_info.header_size,
            .debug_info_module_header => |mi| mi.ptr(&elf.dwarf).debug_info_header_size,
            .debug_info_qualified_type => |qti| qti.ptr(&elf.dwarf).debug_info_size,
            .debug_info_const => |cpi| Dwarf.Const.ptr(cpi, &elf.dwarf).debug_info_size,
            inline .debug_info_global,
            .debug_info_func,
            .debug_info_decl,
            => |i| i.ptr(&elf.dwarf).debug_info_size,
            .debug_line_header => elf.dwarf.debug_line.header_size,
            .debug_line_func => |fi| fi.ptr(&elf.dwarf).debug_line_size,
            .debug_rnglists_header => elf.dwarf.debug_rnglists.header_size,
            .debug_rnglists_compile_unit => elf.dwarf.debug_rnglists.compileUnitSize(),
            .debug_rnglists_module => |mi| Dwarf.Rnglists.moduleSize(&elf.dwarf, mi),
            else => continue,
        };
        // Nothing is known about nodes that never got any content.
        if (used_size > 0) try elf.mf.trim(gpa, ni, used_size);
        switch (node) {
            .nav, .lazy_code => if (used_size > 0 and padding.len > 0 and elf.getNodeShndx(ni).flags(elf).EXECINSTR)
                elf.mf.fillLeafPadding(ni, used_size, padding),
            // The size of the section depends on where in it these are, see `flushResized`.
            .merge_section, .debug_abbrev, .debug_addr, .debug_str_offsets => try ni.resized(gpa, &elf.mf),
            else => {},
        }
    }

    try elf.mf.compact(gpa, true);
    try elf.assignSegmentLoadAddresses(true);
    while (try elf.idle()) {}
    elf.setInputSectionSizes();

    if (padding.len > 0) elf.mf.fillPadding(Section.Index.text.node(elf), padding);
}

/// Sections that only have parts of inputs are as long as these, which have moved together.
fn setInputSectionSizes(elf: *Elf) void {
    for (1..1 + elf.shdrs.items.len) |i| {
        const shndx: Section.Index = @fromBackingInt(@intCast(i));
        const section_ni = shndx.ptr(elf).node.unwrap() orelse continue;
        if (elf.getNode(section_ni) != .custom_section) continue;
        switch (elf.shdrPtr(shndx)) {
            inline else => |shdr| switch (elf.targetLoad(&shdr.type)) {
                .NULL, .PROGBITS, .X86_64_UNWIND, .NOTE => {},
                else => continue,
            },
        }
        var last_ni = section_ni.last(&elf.mf).unwrap() orelse continue;
        var end_mark: u64 = 0;
        if (elf.getNode(last_ni) == .eh_frame_footer) {
            // What is behind the last entry is zero.
            end_mark = 4;
            last_ni = last_ni.prev(&elf.mf).unwrap() orelse continue;
        }
        if (elf.getNode(last_ni) != .input_section) continue;
        const offset, const size = last_ni.location(&elf.mf).resolve(&elf.mf);
        shndx.setSize(elf, offset + size + end_mark);
    }
}

/// The bytes between functions, or nothing to keep zeroes there. They are never executed, unless
/// something is wrong.
fn codePadding(elf: *const Elf) []const u8 {
    return switch (elf.ehdrMachine()) {
        .X86_64, .@"386" => &.{0xcc}, // int3
        .AARCH64 => &.{ 0x00, 0x00, 0x3e, 0xd4 }, // brk #0xf000
        .LOONGARCH => &.{ 0x00, 0x00, 0x2a, 0x00 }, // break 0
        .RISCV => &.{ 0x73, 0x00, 0x10, 0x00 }, // ebreak
        .@"68K" => &.{ 0x4a, 0xfc }, // illegal
        else => &.{},
    };
}

/// If any loadable segments have invalid virtual addresses, assigns them new valid addresses and
/// queues the necessary idle tasks (e.g. re-applying relocations targeting those segments).
///
/// This function must be called at the end of every link task in case the task invalidated segment
/// addresses (which can happen in response to any node movement/resize, or any section resize). It
/// cannot be called from `idle` as this function does not have the required idempotency guarantee
/// so calling it non-deterministically it would lead to unreproducible output files.
fn updateSegmentLoadAddresses(elf: *Elf) std.mem.Allocator.Error!void {
    return elf.assignSegmentLoadAddresses(false);
}

/// If `final`, all segments get new addresses, without room to grow between them.
fn assignSegmentLoadAddresses(elf: *Elf, final: bool) std.mem.Allocator.Error!void {
    if (elf.ehdrType() == .REL) return;

    const page_align = elf.targetPageAlign();

    switch (elf.phdrSlice()) {
        inline else => |phdr| {
            // Somewhere in the phdrs is a contiguous sequence of all "loadable" segments (segments
            // with a `type` of `PT_NULL` or `PT_LOAD`); find the start of that sequence. In theory
            // we could memoize this, but there's no real need since the number of phdrs is tiny.
            const load_phdrs_start = for (phdr, 0..) |*ph, phndx| {
                switch (elf.targetLoad(&ph.type)) {
                    .NULL, .LOAD => break phndx,
                    else => continue,
                }
            } else unreachable; // we always create loadable (`PT_NULL`/`PT_LOAD`) segments

            // Update these fields for each loadable segment:
            //
            // * `memsz`
            // * `type` (`PT_NULL` vs `PT_LOAD`)
            // * `align`
            // * `offset` (in theory this should happen in `updateElfOffset`, but this logic needs
            //             to track that value, so it's easier to just populate it here instead)
            //
            // ...and check if the current `vaddr` values for the loadable segments are valid (i.e.
            // compatible with the segments' file offsets and address ranges do not overlap).
            var vaddrs_valid: bool = true;
            var first_free_vaddr: u64 = elf.baseLoadableSegmentVAddr();
            const load_phdrs_end: usize = for (
                phdr[load_phdrs_start..],
                elf.phdrs[load_phdrs_start..],
                load_phdrs_start..,
            ) |*ph, segment_oni, phndx| {
                switch (elf.targetLoad(&ph.type)) {
                    .NULL, .LOAD => {},
                    else => break phndx, // reached end of loadable segments
                }
                const segment_ni = segment_oni.unwrap().?; // all loadable segments have nodes

                // We need to know the segment's file offset here anyway, so we may as well just
                // populate the phdr `offset` field now instead of in `flushElfOffset`.
                const ph_offset = elf.computeNodeElfOffset(segment_ni);
                elf.targetStore(&ph.offset, @intCast(ph_offset));

                // The alignment of the segment affects which virtual addresses are valid.
                const ph_align = segment_ni.alignment(&elf.mf).max(page_align);
                elf.targetStore(&ph.@"align", @intCast(ph_align.toByteUnits()));

                // The size of the segment in memory is equal to the size of the segment in the file
                // plus the size of any `SHT.NOBITS` section(s) at the end of the segment.
                const ph_memsz: u64 = memsz: {
                    _, const file_size: u64 = segment_ni.location(&elf.mf).resolve(&elf.mf);
                    if (segment_ni == elf.ni.data) {
                        break :memsz file_size + elf.shndx.bss.size(elf);
                    } else {
                        break :memsz file_size;
                    }
                };
                elf.targetStore(&ph.memsz, @intCast(ph_memsz));
                elf.targetStore(&ph.type, if (ph_memsz == 0) .NULL else .LOAD);

                // Check if the existing virtual address of the segment is valid.
                const ph_vaddr = elf.targetLoad(&ph.vaddr);
                assert(elf.targetLoad(&ph.paddr) == ph_vaddr);
                if (ph_vaddr < first_free_vaddr or
                    ph_offset % ph_align.toByteUnits() != ph_vaddr % ph_align.toByteUnits())
                {
                    @branchHint(.unlikely);
                    vaddrs_valid = false;
                }

                // The next segment's pages must not overlap our own.
                first_free_vaddr = page_align.forward(ph_vaddr + ph_memsz);
            } else phdr.len;

            // There should be no more loadable segments after the contiguous range. (Headers without
            // a node are `PT_NULL` until the end of the link if they are not needed.)
            for (phdr[load_phdrs_end..], elf.phdrs[load_phdrs_end..]) |*ph, segment_oni| switch (elf.targetLoad(&ph.type)) {
                .NULL, .LOAD => assert(segment_oni == .none), // non-contiguous loadable segment
                else => {},
            };

            if (vaddrs_valid and !final) {
                @branchHint(.likely);
                return;
            }

            // It's time to actually allocate virtual addresses for all segments. Our current
            // strategy for this preserves the order of segments in memory, but this isn't a hard
            // requirement in general.
            //
            // However, a warning! If this logic *is* ever changed to re-order segments, it may need
            // to abide by target-specific restrictions. For instance, on SPARC, because the GOT is
            // usually accessed with the unsigned relocations `R_SPARC_PC{10,22}`, it is effectively
            // a requirement for all code to have a lower virtual address than the GOT, which means
            // that the "text" segment must be ordered before the "data" segment on that target.

            const gpa = elf.base.comp.gpa;

            // If we determine that a segment's virtual address needs to move, then it's a good idea
            // to space it out a bit from the surrounding segments, making it less likely that more
            // segment moves are necessary in the future (because every segment movement invalidates
            // a lot of idle work). We do that by multiplying each segment's size by this multiplier
            // and treating that amount of space as "reserved" for the segment to grow into.
            //
            // TODO: we might want to decrease this multiplier, or even omit it entirely, in cases
            // where the virtual address space is constrained; for instance, 32-bit targets, or
            // targets where short PC-relative relocations between segments are common.
            const reserve_size_multiplier: u64 = if (final) 1 else 4;

            first_free_vaddr = elf.baseLoadableSegmentVAddr();
            var preferred_vaddr = first_free_vaddr;

            for (load_phdrs_start..load_phdrs_end) |phndx| {
                const ph_align: Alignment = .fromByteUnits(elf.targetLoad(&phdr[phndx].@"align"));
                assert(ph_align.compare(.gte, page_align));
                const ph_offset = elf.targetLoad(&phdr[phndx].offset);
                const ph_memsz = elf.targetLoad(&phdr[phndx].memsz);

                // If the existing address is valid, then don't do anything.
                const ph_vaddr: u64 = elf.targetLoad(&phdr[phndx].vaddr);
                if (!final and ph_vaddr >= first_free_vaddr and
                    ph_vaddr % ph_align.toByteUnits() == ph_offset % ph_align.toByteUnits())
                {
                    // The current virtual address is already valid, so just stay put. Perhaps the
                    // next segment will have to move, but the only alternative was *us* moving!
                    first_free_vaddr = page_align.forward(ph_vaddr + ph_memsz);
                    preferred_vaddr = page_align.forward(ph_vaddr + ph_memsz * reserve_size_multiplier);
                    continue;
                }

                // Otherwise, put ourselves at a new address just after the previous segment.
                const new_vaddr = ph_align.forward(preferred_vaddr) + ph_offset % ph_align.toByteUnits();
                if (new_vaddr != ph_vaddr) {
                    elf.targetStore(&phdr[phndx].vaddr, @intCast(new_vaddr));
                    elf.targetStore(&phdr[phndx].paddr, @intCast(new_vaddr));
                    const segment_ni = elf.phdrs[phndx].unwrap().?;
                    try segment_ni.childrenMoved(gpa, &elf.mf);
                    if (segment_ni == elf.ni.data) elf.bss_moved = true;
                } else assert(final); // otherwise `ph_vaddr` was not valid

                first_free_vaddr = page_align.forward(new_vaddr + ph_memsz);
                preferred_vaddr = page_align.forward(new_vaddr + ph_memsz * reserve_size_multiplier);
            }
        },
    }
}

fn flushResized(elf: *Elf, ni: MappedFile.Node.Index) std.mem.Allocator.Error!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}", .{Node.fmtDebug(ni, elf)});

    const offset, const size = ni.location(&elf.mf).resolve(&elf.mf);
    switch (elf.getNode(ni)) {
        .deleted => unreachable,
        .archive, .archive_header => {},
        .archive_input_member => unreachable,
        .archive_elf_member_header => unreachable,
        .elf => if (elf.archive) |*archive| {
            const member_ar_hdr: *std.elf.ar_hdr = @ptrCast(
                archive.elf_member_header_ni.slice(&elf.mf),
            );
            if (std.mem.print(&member_ar_hdr.ar_size, "{d}", .{size})) |size_str| {
                @memset(member_ar_hdr.ar_size[size_str.len..], ' ');
                archive.elf_member_too_big = false;
            } else |err| switch (err) {
                error.NoSpaceLeft => archive.elf_member_too_big = true,
            }
        },
        .ehdr => unreachable,
        .shdr => {},
        .segment => |phndx| switch (elf.phdrSlice()) {
            inline else => |phdr, class| {
                assert(elf.phdrs[phndx].unwrap() == ni);
                const ph = &phdr[phndx];
                switch (elf.targetLoad(&ph.type)) {
                    else => unreachable,
                    .NULL, .LOAD => {
                        elf.targetStore(&ph.filesz, @intCast(size));
                        if (ni == elf.ni.data) elf.bss_moved = true;
                    },
                    .DYNAMIC, .INTERP, .PHDR, .GNU_EH_FRAME, .GNU_RELRO => {
                        elf.targetStore(&ph.filesz, @intCast(size));
                        elf.targetStore(&ph.memsz, @intCast(size));
                    },
                    .TLS => {
                        // We must fetch this value before modifying our `filesz`.
                        const old_tbss_offset = elf.tbssOffset();
                        elf.targetStore(&ph.filesz, @intCast(size));
                        const new_tbss_offset = elf.tbssOffset();

                        // Our memsz must include the `.tbss` section. After adding that in, we will
                        // realign to the TLS segment alignment. This is not strictly required, but
                        // the TLS runtime will pad the module's TLS block to the segment alignment
                        // anyway, so it's simpler for us to just make the memsz aligned so that our
                        // memsz matches the size of the module's TLS block.
                        const tls_align: Alignment = .fromByteUnits(elf.targetLoad(&ph.@"align"));
                        elf.targetStore(&ph.memsz, @intCast(
                            tls_align.forward(size + elf.shndx.tbss.size(elf)),
                        ));

                        // `.tbss` section goes at the end of this segment. Update its offset:
                        const tls_offset = elf.targetLoad(&ph.offset);
                        const tbss_shdr = @field(elf.shdrPtr(elf.shndx.tbss), @tagName(class));
                        elf.targetStore(&tbss_shdr.offset, @intCast(tls_offset + size));
                        // and its address:
                        const tls_vaddr = elf.targetLoad(&ph.vaddr);
                        elf.targetStore(&tbss_shdr.addr, @intCast(tls_vaddr + size));

                        // and update the values of symbols in that section:
                        var symbol_it = elf.shndx.tbss.ptr(elf).first_symbol;
                        while (symbol_it != Symbol.Id.null) : ({
                            symbol_it = symbol_it.index(elf).ptr(elf).next_sibling;
                        }) symbol_it.flushMoved(
                            elf,
                            symbol_it.value(elf) - old_tbss_offset + new_tbss_offset,
                        );

                        // and apply relocations targeting that section:
                        var target_reloc_it =
                            elf.section_first_target_reloc.get(elf.shndx.tbss) orelse .none;
                        while (target_reloc_it != .none) {
                            const target_reloc = target_reloc_it.ptr(elf);
                            assert(target_reloc.target_payload.section == elf.shndx.tbss);
                            target_reloc.apply(elf);
                            target_reloc_it = target_reloc.next;
                        }

                        // TPOFF relocations care about the size of the TLS segment. Re-apply
                        // those, and also update any GOT entries from GOTTPOFF relocations.
                        for (elf.tls_size_relocs.keys()) |reloc| {
                            reloc.ptr(elf).apply(elf);
                        }
                        for (elf.got.keys(), 0..) |got_key, got_index| switch (got_key) {
                            .reserved, .symbol, .section, .sum, .tlsgd0, .tlsgd1, .tlsdesc0, .tlsdesc1 => {
                                @branchHint(.likely);
                                continue;
                            },
                            .tpoff => elf.updateGotEntry(got_index),
                        };
                    },
                }
            },
        },
        .well_known_section => |shndx| switch (elf.shdrPtr(shndx)) {
            inline else => |shdr| {
                switch (elf.targetLoad(&shdr.type)) {
                    else => unreachable,
                    .NULL => if (size > 0) elf.targetStore(&shdr.type, .PROGBITS),
                    .PROGBITS => if (size == 0) elf.targetStore(&shdr.type, .NULL),
                    .X86_64_UNWIND => {},
                }
                elf.targetStore(&shdr.size, @intCast(size));
            },
        },
        .custom_section, .input_section => {},
        .merge_section => |msi| switch (elf.getNode(ni.parent(&elf.mf).unwrap().?)) {
            else => unreachable,
            .well_known_section => {},
            .custom_section => |shndx| switch (ni.next(&elf.mf)) {
                _ => {},
                .none => shndx.setSize(elf, offset + msi.ptr(elf).free_offset),
            },
        },
        .compile_unit_range, .zav_range_end => {},
        .nav, .uav, .lazy_code, .lazy_const_data => {},
        .debug_abbrev => elf.shndx.debug_abbrev.setSize(elf, offset + elf.dwarf.debug_abbrev.size()),
        .debug_addr => {
            const unit_length = elf.dwarf.debug_addr.size(&elf.dwarf);
            elf.dwarf.updateUnitLength(elf.dwarf.debug_addr.ni.unwrap().?.slice(&elf.mf), unit_length);
            elf.shndx.debug_addr.setSize(elf, offset + unit_length);
        },
        .eh_frame_cie,
        .eh_frame_fde,
        .eh_frame_footer,
        .debug_frame_cie,
        .debug_frame_fde,
        .debug_info_header,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_qualified_type,
        .debug_info_const,
        .debug_info_global,
        .debug_info_func,
        .debug_info_decl,
        .debug_info_footer,
        .debug_line_header,
        .debug_line_func,
        .debug_rnglists_header,
        .debug_rnglists_compile_unit,
        .debug_rnglists_module,
        => {},
        .debug_str_offsets => {
            const unit_length = elf.dwarf.debug_str_offsets.size(&elf.dwarf);
            elf.dwarf.updateUnitLength(
                elf.dwarf.debug_str_offsets.ni.unwrap().?.slice(&elf.mf),
                unit_length,
            );
            elf.shndx.debug_str_offsets.setSize(elf, offset + unit_length);
        },
    }
}

fn flushPadding(elf: *Elf, ni: MappedFile.Node.Index) link.Error!void {
    const trace = tracy.trace(@src());
    defer trace.end();
    trace.addTextFmt("{f}", .{Node.fmtDebug(ni, elf)});

    const node = elf.getNode(ni);
    switch (node) {
        .deleted => unreachable,
        .archive => {},
        .archive_header => {
            const archive = &elf.archive.?;

            // Because we can't just throw padding bytes in the middle of an archive file, we need
            // the member name string table (the "//" member) to absorb all the padding bytes
            // between it (in the `.archive_header` node) and the first actual member.
            const next_member_ni = ni.next(&elf.mf).unwrap() orelse {
                // I guess there are no link inputs yet? But there will be eventually!
                return;
            };
            const next_member_offset: u64, _ = next_member_ni.location(&elf.mf).resolve(&elf.mf);
            const strtab_member_offset = std.elf.ARMAG.len + @sizeOf(std.elf.ar_hdr);
            assert(Alignment.@"2".check(next_member_offset));
            assert(Alignment.@"2".check(strtab_member_offset));
            const strtab_size = next_member_offset - strtab_member_offset;

            const member_ar_hdr: *std.elf.ar_hdr = @ptrCast(
                archive.header_ni.slice(&elf.mf)[std.elf.ARMAG.len..][0..@sizeOf(std.elf.ar_hdr)],
            );
            if (std.mem.print(&member_ar_hdr.ar_size, "{d}", .{strtab_size})) |size_str| {
                @memset(member_ar_hdr.ar_size[size_str.len..], ' ');
                archive.strtab_member_too_big = false;
            } else |err| switch (err) {
                error.NoSpaceLeft => archive.strtab_member_too_big = true,
            }
        },
        .archive_input_member,
        .archive_elf_member_header,
        .elf,
        .ehdr,
        .shdr,
        .segment,
        .well_known_section,
        .custom_section,
        .merge_section,
        .input_section,
        .compile_unit_range,
        .zav_range_end,
        .nav,
        .uav,
        .lazy_code,
        .lazy_const_data,
        .debug_abbrev,
        .debug_addr,
        => {},
        .eh_frame_cie,
        .eh_frame_fde,
        .debug_frame_cie,
        .debug_frame_fde,
        => elf.dwarf.updateUnitLength(ni.slice(&elf.mf), unit_length: {
            const shndx, const frame_format: Dwarf.Frame.Format = switch (node) {
                else => unreachable,
                .eh_frame_cie, .eh_frame_fde => .{ elf.shndx.eh_frame, .eh_frame },
                .debug_frame_cie, .debug_frame_fde => .{ elf.shndx.debug_frame, .debug_frame },
            };
            const offset, _ = ni.location(&elf.mf).resolve(&elf.mf);
            const size = switch (node) {
                else => unreachable,
                .eh_frame_cie => elf.dwarf.frame.eh_cie_size,
                .debug_frame_cie => elf.dwarf.frame.debug_cie_size,
                .eh_frame_fde, .debug_frame_fde => |fi| fi.ptr(&elf.dwarf).fde_size,
            };
            const end_offset = offset + size;
            if (ni.next(&elf.mf).unwrap()) |next_sibling_ni| {
                const section_file_loc = shndx.node(elf).fileLocation(&elf.mf, false);
                const section_padding = elf.mf.memory_map
                    .memory[@intCast(section_file_loc.offset)..][0..@intCast(section_file_loc.size)];
                switch (next_sibling_ni.position(&elf.mf)) {
                    .header => unreachable,
                    .footer => {
                        assert(elf.getNode(next_sibling_ni) == .eh_frame_footer);
                        const footer = section_padding[@intCast(end_offset)..][0..4];
                        std.mem.writeInt(u32, footer, 0, elf.targetEndian());
                        shndx.setSize(elf, end_offset + footer.len);
                    },
                    .floating => {
                        const next_offset, _ = next_sibling_ni.location(&elf.mf).resolve(&elf.mf);
                        var padding_fw: Io.Writer =
                            .fixed(section_padding[@intCast(end_offset)..@intCast(next_offset)]);
                        const first_ri = elf.relocs.items.len;
                        defer assert(first_ri == elf.relocs.items.len);
                        elf.dwarf.genCie(&padding_fw, null, frame_format) catch |err| switch (err) {
                            error.WriteFailed => {
                                Dwarf.genFramePadding(padding_fw.buffer);
                                break :unit_length next_offset - offset;
                            },
                        };
                        elf.dwarf.updateUnitLength(padding_fw.buffer, padding_fw.buffer.len);
                    },
                }
            } else shndx.setSize(elf, end_offset);
            break :unit_length size;
        }),
        .eh_frame_footer => {},
        .debug_info_header,
        .debug_info_module,
        .debug_info_module_header,
        .debug_info_qualified_type,
        .debug_info_const,
        .debug_info_global,
        .debug_info_func,
        .debug_info_decl,
        => {
            const shndx = elf.shndx.debug_info;
            const section_ni = shndx.node(elf);
            var cur_ni = ni;
            var end_offset: u64 = node: switch (node) {
                else => unreachable,
                .debug_info_header => elf.dwarf.debug_info.header_size,
                .debug_info_module => {
                    cur_ni = cur_ni.last(&elf.mf).unwrap().?;
                    assert(elf.getNode(cur_ni) == .debug_info_footer);
                    cur_ni = cur_ni.prev(&elf.mf).unwrap().?;
                    assert(cur_ni.position(&elf.mf) != .footer);
                    continue :node elf.getNode(cur_ni);
                },
                .debug_info_module_header => |mi| mi.ptr(&elf.dwarf).debug_info_header_size,
                .debug_info_qualified_type => |qti| qti.ptr(&elf.dwarf).debug_info_size,
                .debug_info_const => |cpi| Dwarf.Const.ptr(cpi, &elf.dwarf).debug_info_size,
                inline .debug_info_global,
                .debug_info_func,
                .debug_info_decl,
                => |i| i.ptr(&elf.dwarf).debug_info_size,
            };
            var parent_file_offset = cur_ni.fileLocation(&elf.mf, false).offset;
            while (cur_ni != section_ni) {
                const parent_ni = cur_ni.parent(&elf.mf).unwrap().?;
                const offset, _ = cur_ni.location(&elf.mf).resolve(&elf.mf);
                parent_file_offset -= offset;
                end_offset += offset;

                const next_sibling_ni = cur_ni.next(&elf.mf).unwrap().?;
                switch (next_sibling_ni.position(&elf.mf)) {
                    .header => unreachable,
                    .footer => {
                        std.leb.writeExtended(
                            elf.mf.memory_map.memory[@intCast(parent_file_offset + end_offset)..][0..1],
                            .unsigned,
                            @backingInt(Dwarf.AbbrevCode.null),
                        );
                        end_offset += 1;
                        cur_ni = parent_ni;
                    },
                    .floating => {
                        const next_offset, _ = next_sibling_ni.location(&elf.mf).resolve(&elf.mf);
                        try elf.dwarf.genDebugInfoPadding(
                            &elf.mf,
                            parent_file_offset + end_offset,
                            next_offset - end_offset,
                        );
                        break;
                    },
                }
            } else {
                const header_ni = elf.dwarf.debug_info.header_ni.unwrap().?;
                const header_offset, const header_size = header_ni.location(&elf.mf).resolve(&elf.mf);
                if (header_size > 0)
                    elf.dwarf.updateUnitLength(header_ni.slice(&elf.mf), end_offset - header_offset);
                shndx.setSize(elf, end_offset);
            }
        },
        .debug_info_footer => {},
        .debug_line_header, .debug_line_func => {
            const shndx = elf.shndx.debug_line;
            const offset, _ = ni.location(&elf.mf).resolve(&elf.mf);
            const end_offset = offset + switch (node) {
                else => unreachable,
                .debug_line_header => elf.dwarf.debug_line.header_size,
                .debug_line_func => |fi| fi.ptr(&elf.dwarf).debug_line_size,
            };
            if (ni.next(&elf.mf).unwrap()) |next_sibling_ni| {
                const next_offset, _ = next_sibling_ni.location(&elf.mf).resolve(&elf.mf);
                try elf.dwarf.genDebugLinePadding(
                    &elf.mf,
                    shndx.node(elf).fileLocation(&elf.mf, false).offset + end_offset,
                    next_offset - end_offset,
                );
            } else {
                const header_ni = elf.dwarf.debug_line.header_ni.unwrap().?;
                const header_offset, const header_size = header_ni.location(&elf.mf).resolve(&elf.mf);
                if (header_size > 0)
                    elf.dwarf.updateUnitLength(header_ni.slice(&elf.mf), end_offset - header_offset);
                shndx.setSize(elf, end_offset);
            }
        },
        .debug_rnglists_header, .debug_rnglists_compile_unit, .debug_rnglists_module => {
            const shndx = elf.shndx.debug_rnglists;
            const offset, _ = ni.location(&elf.mf).resolve(&elf.mf);
            const end_offset = offset + switch (node) {
                else => unreachable,
                .debug_rnglists_header => elf.dwarf.debug_rnglists.header_size,
                .debug_rnglists_compile_unit => elf.dwarf.debug_rnglists.compileUnitSize(),
                .debug_rnglists_module => |mi| Dwarf.Rnglists.moduleSize(&elf.dwarf, mi),
            };
            if (ni.next(&elf.mf).unwrap()) |next_sibling_ni| {
                const next_offset, _ = next_sibling_ni.location(&elf.mf).resolve(&elf.mf);
                try elf.dwarf.genDebugRnglistsPadding(
                    &elf.mf,
                    shndx.node(elf).fileLocation(&elf.mf, false).offset + end_offset,
                    next_offset - end_offset,
                );
            } else {
                const header_ni = elf.dwarf.debug_rnglists.header_ni.unwrap().?;
                const header_offset, const header_size = header_ni.location(&elf.mf).resolve(&elf.mf);
                if (header_size > 0)
                    elf.dwarf.updateUnitLength(header_ni.slice(&elf.mf), end_offset - header_offset);
                shndx.setSize(elf, end_offset);
            }
        },
        .debug_str_offsets => {},
    }
}

/// If `gsi` does not have a PLT entry, adds one and returns `true`. If `gsi` already has a PLT
/// entry, does nothing and returns `false`.
///
/// Asserts that `gsi` owns a `.dynsym` entry.
fn ensurePltEntry(elf: *Elf, gsi: Symbol.Global.Index) Error!bool {
    const target_endian = elf.targetEndian();

    const maybe_dead_plt_entry: ?PltEntry = dead_plt_entry: {
        const old_plt_entry: PltEntry =
            @fromBackingInt(@intCast(elf.plt.getIndex(gsi) orelse break :dead_plt_entry null));
        if (!old_plt_entry.isDead(elf)) return false;
        break :dead_plt_entry old_plt_entry;
    };

    const plt = elf.targetPltInfo();

    const gpa = elf.base.comp.gpa;
    try elf.shndx.rela_plt.relaEnsureAdditionalCapacity(elf, 1);
    try elf.plt.ensureUnusedCapacity(gpa, 1);
    try elf.shndx.plt.node(elf).ensureMinimumSize(
        gpa,
        &elf.mf,
        plt.entry_size * (plt.header_entries + elf.plt.count() + 1),
    );
    if (plt.got_plt) |got_plt| try elf.shndx.got_plt.node(elf).ensureMinimumSize(
        gpa,
        &elf.mf,
        elf.targetPtrSize() * (got_plt.header_entries + elf.plt.count() + 1),
    );
    if (plt.plt_sec) |plt_sec| try elf.shndx.plt_sec.node(elf).ensureMinimumSize(
        gpa,
        &elf.mf,
        plt_sec.entry_size * (elf.plt.count() + 1),
    );

    // We use the existing free-list tracking of the `.rela.plt` section to also behave as a
    // free-list for the PLT itself---see `pltEntryIsDead` for details.
    const plt_entry: PltEntry = .fromRela(elf.shndx.rela_plt.relaAddOneAssumeCapacity(elf, .{
        .type = .jumpSlot(elf),
        .offset = 0, // populated later
        .raw_sym_index = gsi.ownedDynsymIndex(elf).?,
        .addend = 0,
    }));

    // On architectures without `.got.plt` (e.g. SPARC) these values actually refer to `.plt`.
    const got_plt_section: Section.Index, const got_plt_offset: u64 = if (plt.got_plt) |got_plt| .{
        elf.shndx.got_plt,
        elf.targetPtrSize() * (got_plt.header_entries + @backingInt(plt_entry)),
    } else .{
        elf.shndx.plt,
        plt.entry_size * (plt.header_entries + @backingInt(plt_entry)),
    };

    // Now that we know the index, we can set the relocation's offset.
    elf.shndx.rela_plt.relaSetOffset(elf, plt_entry.rela(), got_plt_section.vaddr(elf) + got_plt_offset);

    if (@backingInt(plt_entry) < elf.plt.count()) {
        // We reused a free entry, so we're already done! However, if this global has a dead PLT
        // entry, then `gsi` is already a key in `elf.plt`, so we'll need to swap it out for some
        // other dead key.
        if (maybe_dead_plt_entry) |dead_plt_entry| {
            elf.plt.setKey(@backingInt(dead_plt_entry), plt_entry.symbol(elf));
        }
        elf.plt.setKey(@backingInt(plt_entry), gsi);
        return true;
    }

    assert(maybe_dead_plt_entry == null); // if there were a dead entry we would have reused it

    // We added a new entry, so we now need to extend the PLT sections.
    assert(@backingInt(plt_entry) == elf.plt.count());
    elf.plt.putAssumeCapacityNoClobber(gsi, {});

    switch (elf.ehdrMachine()) {
        // sBPF has no PLT (static, relocation-free artifact), so this is never reached.
        .AARCH64, .RISCV, .BPF, .AVR => |machine| @panic(@tagName(machine)),
        .ARM => {
            const plt_shdr = elf.shdrPtr(elf.shndx.plt).@"32";
            const old_size = 20 * (1 + @backingInt(plt_entry));
            assert(elf.targetLoad(&plt_shdr.size) == old_size);
            elf.targetStore(&plt_shdr.size, old_size + 20);
            const got_plt_shdr = elf.shdrPtr(elf.shndx.got_plt).@"32";
            assert(elf.targetLoad(&got_plt_shdr.size) == got_plt_offset);
            elf.targetStore(&got_plt_shdr.size, @intCast(got_plt_offset + 4));
            elf.writeArmPltEntry(@backingInt(plt_entry));
        },
        .PPC64, .PPC, .@"68K" => |machine| {
            switch (elf.shdrPtr(elf.shndx.plt)) {
                inline else => |shdr| {
                    const old_size = plt.entry_size * (plt.header_entries + @as(u32, @backingInt(plt_entry)));
                    assert(elf.targetLoad(&shdr.size) == old_size);
                    elf.targetStore(&shdr.size, old_size + plt.entry_size);
                },
            }
            switch (elf.shdrPtr(elf.shndx.got_plt)) {
                inline else => |shdr| {
                    assert(elf.targetLoad(&shdr.size) == got_plt_offset);
                    elf.targetStore(&shdr.size, @intCast(got_plt_offset + elf.targetPtrSize()));
                },
            }
            if (machine == .@"68K")
                elf.writeM68kPltEntry(@backingInt(plt_entry))
            else
                elf.writePpcPltEntry(@backingInt(plt_entry));
        },
        .@"386" => {
            const plt_shdr = elf.shdrPtr(elf.shndx.plt).@"32";
            const old_size = 16 * (1 + @backingInt(plt_entry));
            assert(elf.targetLoad(&plt_shdr.size) == old_size);
            elf.targetStore(&plt_shdr.size, old_size + 16);
            const got_plt_shdr = elf.shdrPtr(elf.shndx.got_plt).@"32";
            assert(elf.targetLoad(&got_plt_shdr.size) == got_plt_offset);
            elf.targetStore(&got_plt_shdr.size, @intCast(got_plt_offset + 4));
            elf.writeI386PltEntry(@backingInt(plt_entry));
        },
        .S390 => {
            const plt_shdr = elf.shdrPtr(elf.shndx.plt).@"64";
            const old_size = 32 * (1 + @as(u64, @backingInt(plt_entry)));
            assert(elf.targetLoad(&plt_shdr.size) == old_size);
            elf.targetStore(&plt_shdr.size, old_size + 32);
            const got_plt_shdr = elf.shdrPtr(elf.shndx.got_plt).@"64";
            assert(elf.targetLoad(&got_plt_shdr.size) == got_plt_offset);
            elf.targetStore(&got_plt_shdr.size, got_plt_offset + 8);
            elf.writeS390PltEntry(@backingInt(plt_entry));
        },
        .MIPS => {
            switch (elf.shdrPtr(elf.shndx.plt)) {
                inline else => |plt_shdr| {
                    const old_size = 16 * (1 + @as(u32, @backingInt(plt_entry)));
                    assert(elf.targetLoad(&plt_shdr.size) == old_size);
                    elf.targetStore(&plt_shdr.size, old_size + 16);
                },
            }
            switch (elf.shdrPtr(elf.shndx.got_plt)) {
                inline else => |got_plt_shdr| {
                    assert(elf.targetLoad(&got_plt_shdr.size) == got_plt_offset);
                    elf.targetStore(&got_plt_shdr.size, @intCast(got_plt_offset + elf.targetPtrSize()));
                },
            }
            elf.writeMipsPltEntry(@backingInt(plt_entry));
        },
        .X86_64 => {
            const plt_ni = elf.shndx.plt.node(elf);
            const plt_addr = plt_addr: switch (elf.shdrPtr(elf.shndx.plt)) {
                inline else => |shdr| {
                    const old_size = 16 * (1 + @backingInt(plt_entry));
                    assert(elf.targetLoad(&shdr.size) == old_size);
                    elf.targetStore(&shdr.size, old_size + 16);
                    const plt_slice = plt_ni.slice(&elf.mf)[old_size..][0..16];
                    @memcpy(plt_slice, &[16]u8{
                        0xf3, 0x0f, 0x1e, 0xfa, // endbr64
                        0x68, 0x00, 0x00, 0x00, 0x00, // push $0x0
                        0xe9, 0x00, 0x00, 0x00, 0x00, // jmp 0
                        0x66, 0x90, // xchg %ax,%ax
                    });
                    std.mem.writeInt(u32, plt_slice[5..][0..4], @backingInt(plt_entry), target_endian);
                    std.mem.writeInt(
                        i32,
                        plt_slice[10..][0..4],
                        -@as(i32, @intCast(old_size + 14)),
                        target_endian,
                    );
                    break :plt_addr elf.targetLoad(&shdr.addr) + old_size;
                },
            };

            const got_plt_ni = elf.shndx.got_plt.node(elf);
            switch (elf.shdrPtr(elf.shndx.got_plt)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.size) == got_plt_offset);
                    elf.targetStore(&shdr.size, @intCast(got_plt_offset + @sizeOf(class.ElfN().Addr)));
                    std.mem.writeInt(
                        class.ElfN().Addr,
                        got_plt_ni.slice(&elf.mf)[@intCast(got_plt_offset)..][0..@sizeOf(class.ElfN().Addr)],
                        @intCast(plt_addr),
                        target_endian,
                    );
                },
            }

            const plt_sec_ni = elf.shndx.plt_sec.node(elf);
            switch (elf.shdrPtr(elf.shndx.plt_sec)) {
                inline else => |shdr| {
                    const old_size = 16 * @backingInt(plt_entry);
                    elf.targetStore(&shdr.size, old_size + 16);
                    const plt_sec_slice = plt_sec_ni.slice(&elf.mf)[old_size..][0..16];
                    @memcpy(plt_sec_slice, &[16]u8{
                        0xf3, 0x0f, 0x1e, 0xfa, // endbr64
                        0xff, 0x25, 0x00, 0x00, 0x00, 0x00, // jmp *0x0(%rip)
                        0x66, 0x0f, 0x1f, 0x44, 0x00, 0x00, // nopw 0x0(%rax,%rax,1)
                    });
                    std.mem.writeInt(
                        i32,
                        plt_sec_slice[6..][0..4],
                        @intCast(@as(i64, @bitCast(
                            (got_plt_section.vaddr(elf) + got_plt_offset) -% (elf.targetLoad(&shdr.addr) + old_size + 10),
                        ))),
                        target_endian,
                    );
                },
            }
        },
        .LOONGARCH => {
            // add a .PLT entry, writing the template
            const plt_ni = elf.shndx.plt.node(elf);
            const plt_addr, const plt_slice = plt_entry: switch (elf.shdrPtr(elf.shndx.plt)) {
                inline else => |shdr| {
                    const old_size = 16 * (1 + @backingInt(plt_entry));
                    assert(elf.targetLoad(&shdr.size) == old_size);
                    elf.targetStore(&shdr.size, old_size + 16);
                    const plt_slice = plt_ni.slice(&elf.mf)[old_size..][0..16];
                    @memcpy(plt_slice, source: switch (elf.identClass()) {
                        .NONE, _ => unreachable,
                        inline .@"32", .@"64" => |elf_class| {
                            const ld_byte = if (elf_class == .@"64") 0xc0 else 0x80;
                            break :source &[16]u8{
                                0x1a, 0x00, 0x00, 0x0f, //    pcalau12i $t3, %pc_hi20(func@.got.plt)
                                0x28, ld_byte, 0x01, 0xef, // ld.w/d    $t3, $t3, %lo12(func@.got.plt)
                                0x4c, 0x00, 0x01, 0xed, //    jirl      $t1, $t3, 0
                                0x00, 0x2a, 0x00, 0x00, //    break
                            };
                        },
                    });
                    break :plt_entry .{ elf.targetLoad(&shdr.addr) + old_size, plt_slice };
                },
            };

            // add a .GOT.PLT entry, writing the address of the corresponding .PLT entry
            const got_plt_ni = elf.shndx.got_plt.node(elf);
            switch (elf.shdrPtr(elf.shndx.got_plt)) {
                inline else => |shdr, class| {
                    assert(elf.targetLoad(&shdr.size) == got_plt_offset);
                    elf.targetStore(&shdr.size, @intCast(got_plt_offset + @sizeOf(class.ElfN().Addr)));
                    std.mem.writeInt(
                        class.ElfN().Addr,
                        got_plt_ni.slice(&elf.mf)[@intCast(got_plt_offset)..][0..@sizeOf(class.ElfN().Addr)],
                        @intCast(plt_addr),
                        target_endian,
                    );
                },
            }

            // relocate the PLT entry to point to the .GOT.PLT entry
            const got_plt_abs = got_plt_section.vaddr(elf) + got_plt_offset;
            const inst0: *align(1) link.loongarch.J20 = @ptrCast(plt_slice[0..4]);
            const inst1: *align(1) link.loongarch.K12 = @ptrCast(plt_slice[4..8]);
            elf.targetStore(inst0, .{
                .b0_4 = elf.targetLoad(inst0).b0_4,
                .j20 = link.loongarch.pcalaHi20(got_plt_abs, plt_addr),
                .b25_31 = elf.targetLoad(inst0).b25_31,
            });
            elf.targetStore(inst1, .{
                .b0_9 = elf.targetLoad(inst1).b0_9,
                .k12 = @truncate(got_plt_abs),
                .b22_31 = elf.targetLoad(inst1).b22_31,
            });
        },
        .SPARC => {
            const shdr = elf.shdrPtr(elf.shndx.plt).@"32";
            assert(elf.targetLoad(&shdr.size) == got_plt_offset);
            elf.targetStore(&shdr.size, @intCast(got_plt_offset + 16));
            const entry = elf.shndx.plt.node(elf).slice(&elf.mf)[@intCast(got_plt_offset)..][0..16];
            // The loader leaves the first as it is and makes the next two a jump.
            for ([4]u32{
                0x0300_0000 | (@as(u32, @truncate(got_plt_offset)) & 0x3f_ffff), // sethi (. - .plt), %g1
                0x91d0_2001, // ta 1
                0x0100_0000, // nop
                0x0100_0000, // nop
            }, 0..) |inst, k| std.mem.writeInt(u32, entry[4 * k ..][0..4], inst, elf.targetEndian());
        },
        .SPARCV9 => {
            // add a .PLT entry, writing the template
            const plt_ni = elf.shndx.plt.node(elf);
            switch (elf.shdrPtr(elf.shndx.plt)) {
                inline else => |shdr| {
                    assert(elf.targetLoad(&shdr.size) == got_plt_offset);
                    elf.targetStore(&shdr.size, @intCast(got_plt_offset + 32));
                    const Inst = bitpack union(u32) {
                        raw: u32,
                        imm22: bitpack struct { imm: u22, op: u10 },
                        disp19: bitpack struct { disp: u19, op: u13 },
                    };
                    const plt_slice: []Inst = @ptrCast(@alignCast(plt_ni.slice(&elf.mf)[@intCast(got_plt_offset)..][0..32]));
                    @memcpy(plt_slice, &[8]Inst{
                        // sethi (. - .plt[0]), %g1
                        .{ .imm22 = .{ .imm = @truncate(got_plt_offset), .op = 0b0000001100 } },
                        // ba,a %xcc, .plt[1]
                        .{ .disp19 = .{ .disp = @truncate((32 -% (got_plt_offset + 4)) >> 2), .op = 0b0011000001101 } },
                        // nop
                        .{ .raw = 0x0100_0000 },
                        // nop
                        .{ .raw = 0x0100_0000 },
                        // nop
                        .{ .raw = 0x0100_0000 },
                        // nop
                        .{ .raw = 0x0100_0000 },
                        // nop
                        .{ .raw = 0x0100_0000 },
                        // nop
                        .{ .raw = 0x0100_0000 },
                    });
                    if (elf.targetEndian() != std.lang.Endian.native) {
                        std.mem.byteSwapAllElements(Inst, plt_slice);
                    }
                },
            }
        },
    }

    return true;
}
/// Writes one entry of `.plt` and its word in `.got.plt`, from the current addresses of `.plt`,
/// `.got.plt` and `.got`: to be called for each entry again whenever one of them moves.
fn writeI386PltEntry(elf: *Elf, index: u32) void {
    const entry_offset = 16 * (1 + index);
    const slot_offset = 4 * (3 + index);
    const slot_addr = elf.shndx.got_plt.vaddr(elf) + slot_offset;
    const pic = elf.ehdrType() == .DYN;
    const entry = elf.shndx.plt.node(elf).slice(&elf.mf)[entry_offset..][0..16];
    // jmp *slot, or jmp *slot(%ebx) where ebx holds the address of the GOT
    entry[0..2].* = .{ 0xff, if (pic) 0xa3 else 0x25 };
    std.mem.writeInt(
        u32,
        entry[2..6],
        @truncate(if (pic) slot_addr -% elf.shndx.got.vaddr(elf) else slot_addr),
        .little,
    );
    // push the offset of the relocation, in the final table (see `finishRel`)
    entry[6] = 0x68;
    std.mem.writeInt(u32, entry[7..11], index * @sizeOf(std.elf.Elf32.Rel), .little);
    // jmp to the first entry
    entry[11] = 0xe9;
    std.mem.writeInt(i32, entry[12..16], -@as(i32, @intCast(entry_offset + 16)), .little);
    // Until the function is resolved, its slot leads to the push.
    std.mem.writeInt(
        u32,
        elf.shndx.got_plt.node(elf).slice(&elf.mf)[slot_offset..][0..4],
        @truncate(elf.shndx.plt.vaddr(elf) + entry_offset + 6),
        .little,
    );
}
/// Writes one entry of `.plt` and its word in `.got.plt`, from the current addresses of both: to be
/// called for each entry again whenever one of them moves.
fn writeS390PltEntry(elf: *Elf, index: u32) void {
    const entry_offset = 32 * (1 + @as(u64, index));
    const slot_offset = 8 * (3 + @as(u64, index));
    const entry_addr = elf.shndx.plt.vaddr(elf) +% entry_offset;
    const slot_addr = elf.shndx.got_plt.vaddr(elf) +% slot_offset;
    const entry = elf.shndx.plt.node(elf).slice(&elf.mf)[@intCast(entry_offset)..][0..32];
    entry.* = .{
        0xc0, 0x10, 0x00, 0x00, 0x00, 0x00, // larl %r1,slot
        0xe3, 0x10, 0x10, 0x00, 0x00, 0x04, // lg   %r1,0(%r1)
        0x07, 0xf1, //                         br   %r1
        0x0d, 0x10, //                         basr %r1,%r0
        0xe3, 0x10, 0x10, 0x0c, 0x00, 0x14, // lgf  %r1,12(%r1)
        0xc0, 0xf4, 0x00, 0x00, 0x00, 0x00, // jg   the first entry
        0x00, 0x00, 0x00, 0x00, //             offset of the relocation
    };
    // Both sections are aligned. An image larger than 4 GiB fails where the calls are relocated.
    std.mem.writeInt(u32, entry[2..6], @truncate((slot_addr -% entry_addr) >> 1), .big);
    std.mem.writeInt(u32, entry[24..28], @truncate((0 -% (entry_offset + 22)) >> 1), .big);
    std.mem.writeInt(u32, entry[28..32], index * @sizeOf(std.elf.Elf64.Rela), .big);
    // Until the function is resolved, its slot leads to the `basr`.
    std.mem.writeInt(
        u64,
        elf.shndx.got_plt.node(elf).slice(&elf.mf)[@intCast(slot_offset)..][0..8],
        entry_addr +% 14,
        .big,
    );
}
/// Writes one entry of `.plt`, from the current addresses of it and of its word in `.got.plt`,
/// which the dynamic loader fills before the program starts.
fn writeMipsPltEntry(elf: *Elf, index: u32) void {
    const entry_offset = 16 * (1 + @as(u64, index));
    const slot = elf.shndx.got_plt.vaddr(elf) + elf.targetPtrSize() * (2 + @as(u64, index));
    const bytes = elf.shndx.plt.node(elf).slice(&elf.mf)[@intCast(entry_offset)..][0..16];
    const code = link.mips.pltEntry(
        slot,
        elf.shndx.plt.vaddr(elf) + entry_offset,
        elf.identClass() == .@"64",
        link.mips.release6(elf.base.comp.getTarget()),
        elf.ehdrType() == .EXEC,
    );
    for (code, 0..) |word, i| std.mem.writeInt(u32, bytes[4 * i ..][0..4], word, elf.targetEndian());
}
/// The bytes of an entry of the PLT of ARM that come before its ARM code.
const arm_plt_way_in = 4;
/// Writes one entry of `.plt` and its word in `.got.plt`, from the current addresses of both: to be
/// called for each entry again whenever one of them moves.
fn writeArmPltEntry(elf: *Elf, index: u32) void {
    const entry_offset = 20 * (1 + index);
    const slot_offset = 4 * (3 + index);
    const plt_addr = elf.shndx.plt.vaddr(elf);
    const slot_addr = elf.shndx.got_plt.vaddr(elf) + slot_offset;
    const entry = elf.shndx.plt.node(elf).slice(&elf.mf)[entry_offset..][0..20];
    std.mem.writeInt(u16, entry[0..2], 0x4778, .little); // bx pc: to the next word, as ARM code
    std.mem.writeInt(u16, entry[2..4], 0x46c0, .little); // nop
    std.mem.writeInt(u32, entry[4..8], 0xe59f_c004, .little); // ldr ip, [pc, #4]
    std.mem.writeInt(u32, entry[8..12], 0xe08f_c00c, .little); // add ip, pc, ip
    std.mem.writeInt(u32, entry[12..16], 0xe59c_f000, .little); // ldr pc, [ip]
    std.mem.writeInt(u32, entry[16..20], @truncate(slot_addr -% (plt_addr + entry_offset + 16)), .little);
    // Until the function is resolved, its slot leads to the first entry.
    std.mem.writeInt(
        u32,
        elf.shndx.got_plt.node(elf).slice(&elf.mf)[slot_offset..][0..4],
        @truncate(plt_addr),
        .little,
    );
}
/// Whether the relocations in the output end up in the form `Rel`, see `finishRel`. For MIPS that
/// depends on the class too: `outputsRel`.
fn hasRel(machine: EhdrMachine, @"type": EhdrType) bool {
    return switch (machine) {
        .@"386" => true,
        // Object files may have either form, and the addends of `movw` do not all fit in it.
        .ARM => @"type" != .REL,
        else => false,
    };
}
/// Writes one entry of `.plt`, from the current addresses of it and of its word in `.got.plt`,
/// which the dynamic loader fills before the program starts.
fn writeM68kPltEntry(elf: *Elf, index: u32) void {
    const plt = elf.targetPltInfo();
    const entry_offset = plt.entry_size * (plt.header_entries + @as(u64, index));
    const slot = elf.shndx.got_plt.vaddr(elf) + 4 * (plt.got_plt.?.header_entries + @as(u64, index));
    const entry = elf.shndx.plt.node(elf).slice(&elf.mf)[@intCast(entry_offset)..][0..8];
    // jmp ([slot,%pc]): the address counts from the second word
    entry[0..4].* = .{ 0x4e, 0xfb, 0x01, 0x71 };
    std.mem.writeInt(u32, entry[4..8], @truncate(slot -% (elf.shndx.plt.vaddr(elf) + entry_offset + 2)), .big);
}
/// How far the table of contents of 64-bit PowerPC, which r2 has, is behind the start of the GOT.
const ppc_toc_bias = 0x8000;
/// Like `writeS390PltEntry`, for PowerPC. All addresses in `.got.plt` are there before the
/// program runs, so the entries only fetch them.
fn writePpcPltEntry(elf: *Elf, index: u32) void {
    const plt = elf.targetPltInfo();
    const entry_offset = plt.entry_size * (plt.header_entries + @as(u64, index));
    const slot_offset = elf.targetPtrSize() * (plt.got_plt.?.header_entries + @as(u64, index));
    const entry_addr = elf.shndx.plt.vaddr(elf) +% entry_offset;
    const slot_addr = elf.shndx.got_plt.vaddr(elf) +% slot_offset;
    // An image larger than 2 GiB fails where its code finds data.
    const S = struct {
        fn ha(x: u64) u32 {
            return @as(u16, @truncate((x +% 0x8000) >> 16));
        }
        fn lo(x: u64) u32 {
            return @as(u16, @truncate(x));
        }
    };
    const words: [12]u32 = if (elf.ehdrMachine() == .PPC64) words: {
        const from_toc = slot_addr -% elf.shndx.got.vaddr(elf) -% ppc_toc_bias;
        const from_here = slot_addr -% (entry_addr +% ppc_plt_canonical);
        break :words .{
            0xf841_0018, // std r2,24(r1)
            0x3d82_0000 | S.ha(from_toc), // addis r12,r2,slot@ha
            0xe98c_0000 | S.lo(from_toc), // ld r12,slot@l(r12)
            0x7d89_03a6, // mtctr r12
            0x4e80_0420, // bctr
            0x6000_0000, // nop
            0x6000_0000,
            0x6000_0000,
            // The function's address for who takes it, called with that address in r12.
            0x3d8c_0000 | S.ha(from_here), // addis r12,r12,slot@ha
            0xe98c_0000 | S.lo(from_here), // ld r12,slot@l(r12)
            0x7d89_03a6, // mtctr r12
            0x4e80_0420, // bctr
        };
    } else words: {
        const from_here = slot_addr -% (entry_addr +% 8);
        break :words .{
            0x7c08_02a6, // mflr r0
            0x429f_0005, // bcl 20,31,.+4
            0x7d68_02a6, // mflr r11
            0x7c08_03a6, // mtlr r0
            0x3d6b_0000 | S.ha(from_here), // addis r11,r11,slot@ha
            0x816b_0000 | S.lo(from_here), // lwz r11,slot@l(r11)
            0x7d69_03a6, // mtctr r11
            0x4e80_0420, // bctr
            0,
            0,
            0,
            0,
        };
    };
    const entry = elf.shndx.plt.node(elf).slice(&elf.mf)[@intCast(entry_offset)..][0..plt.entry_size];
    for (words[0 .. plt.entry_size / 4], 0..) |word, i| std.mem.writeInt(u32, entry[4 * i ..][0..4], word, elf.targetEndian());
}
/// Where in an entry of the PLT of 64-bit PowerPC the function is called by its address.
const ppc_plt_canonical = 32;

/// The instructions at the start of a function of 64-bit PowerPC that find its table of contents,
/// for a call from this module, whose table it is.
fn ppcLocalEntry(elf: *const Elf, target: Reloc.Target) u64 {
    if (elf.ehdrMachine() != .PPC64) return 0;
    const sym_id = switch (target) {
        .symbol => |sym_id| sym_id.resolveAlias(elf),
        .section, .node => return 0,
    };
    const bits: u3 = switch (elf.symPtr(sym_id.index(elf))) {
        inline else => |sym| @truncate(elf.targetLoad(&sym.other).unused >> 2),
    };
    return switch (bits) {
        // 1: it does not need r2, and may change it.
        0, 1, 7 => 0,
        else => @as(u64, 1) << bits,
    };
}
/// Says of the code in `atom` whether it begins with these two instructions.
pub fn setPpcLocalEntry(elf: *Elf, atom: link.File.AtomId, has: bool) void {
    // 8 bytes.
    const other: u5 = if (has) 3 << 2 else 0;
    const zav = switch (elf.getNode(Node.fromAtom(atom))) {
        else => unreachable,
        inline .nav, .uav, .lazy_code, .lazy_const_data => |mi| mi.zav(elf),
    };
    // The symbol and the names it is exported by.
    var it: Symbol.Id = zav.symbol().id();
    while (it != Symbol.Id.null) : (it = it.index(elf).ptr(elf).next_sibling) {
        const changed = switch (elf.symPtr(it.index(elf))) {
            inline else => |sym| changed: {
                const old = elf.targetLoad(&sym.other);
                if (old.unused == other) break :changed false;
                elf.targetStore(&sym.other, .{ .visibility = old.visibility, .unused = other });
                break :changed true;
            },
        };
        if (!changed) continue;
        switch (it.unwrap()) {
            .local => {},
            .global => |gsi| if (gsi.ownedDynsymIndex(elf)) |dynsym_index| switch (elf.dynsymPtr(dynsym_index)) {
                inline else => |sym| elf.targetStore(&sym.other, .{ .visibility = elf.targetLoad(&sym.other).visibility, .unused = other }),
            },
        }
        it.applyTargetRelocs(elf);
        switch (it.unwrap()) {
            .local => {},
            .global => |gsi| if (gsi.findAliaser(elf)) |alias_gsi| alias_gsi.id().applyTargetRelocs(elf),
        }
    }
}
/// A function of another module leaves its own table of contents in r2. Behind a call over the
/// PLT, which keeps the caller's, there has to be a `nop` in place of the instruction that gets it
/// back.
fn ppcRestoreToc(elf: *const Elf, code: []u8, over_plt: bool) error{RelocationOverflow}!void {
    const endian = elf.targetEndian();
    const nop = 0x6000_0000;
    const restore = 0xe841_0018; // ld r2,24(r1)
    // A jump that does not come back: the caller's caller gets its table back.
    if (std.mem.readInt(u32, code[0..4], endian) & 1 == 0) return;
    const next = if (code.len >= 8) std.mem.readInt(u32, code[4..8], endian) else 0;
    if (over_plt) {
        if (next == restore) return;
        if (next != nop) return error.RelocationOverflow;
        std.mem.writeInt(u32, code[4..8], restore, endian);
    } else if (next == restore) std.mem.writeInt(u32, code[4..8], nop, endian);
}
/// What `__tls_get_addr` adds to an offset in a module's TLS block.
fn dtpBias(elf: *const Elf) u64 {
    return switch (elf.ehdrMachine()) {
        .PPC64, .PPC, .@"68K" => 0x8000,
        else => 0,
    };
}
/// The relocations of 32-bit x86, ARM and 32-bit MIPS are of the form `Rel`, with the addend in the place that is
/// relocated: the dynamic loader of glibc requires it for the PLT, and the tools that read object
/// files of x86 expect it. The linker keeps addends in tables of the form `Rela`, as for all
/// machines, and this function turns those into the final form. It is called once, when all
/// addresses are final.
fn finishRel(elf: *Elf) void {
    const Rela = std.elf.Elf32.Rela;
    const Rel = std.elf.Elf32.Rel;
    comptime assert(@sizeOf(Rel) == 8);
    const R = std.elf.R_386;
    const mips = elf.ehdrMachine() == .MIPS;
    const arm = elf.ehdrMachine() == .ARM;

    for (1..1 + elf.shdrs.items.len) |shndx_usize| {
        const rela_shndx: Section.Index = @fromBackingInt(@intCast(shndx_usize));
        const shdr = elf.shdrPtr(rela_shndx).@"32";
        if (elf.targetLoad(&shdr.type) != .RELA) continue;
        const old_size: usize = @intCast(elf.targetLoad(&shdr.size));
        const bytes = rela_shndx.node(elf).slice(&elf.mf)[0..old_size];
        const count = @divExact(old_size, @sizeOf(Rela));

        // The section that the offsets are in. The addresses of an image say it, one by one.
        const is_object = elf.ehdrType() == .REL;
        var target_shndx: Section.Index = if (is_object)
            @fromBackingInt(@intCast(elf.targetLoad(&shdr.info)))
        else
            .UNDEF;

        var out: usize = 0;
        for (0..count) |i| {
            const rela = std.mem.bytesToValue(Rela, bytes[i * @sizeOf(Rela) ..][0..@sizeOf(Rela)]);
            const info = elf.targetLoad(&rela.info);
            var rel: Rel = .{ .offset = rela.offset, .info = rela.info };
            if (mips) {
                const kind: std.elf.R_MIPS = @fromBackingInt(@as(u32, info.type));
                switch (kind) {
                    .NONE => continue, // a free entry, which no code uses
                    .JUMP_SLOT, .COPY => {},
                    else => {
                        const place = elf.relPlace(is_object, &target_shndx, elf.targetLoad(&rela.offset));
                        if (!link.mips.putImplicitAddend(kind, place, elf.targetLoad(&rela.addend), elf.targetEndian()))
                            elf.base.comp.link_diags.addError("the addend {d} does not fit into its place (R_MIPS_{d})", .{
                                elf.targetLoad(&rela.addend), info.type,
                            });
                    },
                }
                bytes[out..][0..@sizeOf(Rel)].* = std.mem.asBytes(&rel).*;
                out += @sizeOf(Rel);
                continue;
            }
            // What ARM puts into a loaded file has names of the same meaning.
            const @"type": R = if (arm) switch (@as(std.elf.R_ARM, @fromBackingInt(@as(u8, info.type)))) {
                .NONE => .NONE,
                .JUMP_SLOT => .JMP_SLOT,
                .GLOB_DAT => .GLOB_DAT,
                .COPY => .COPY,
                // RELATIVE, ABS32 and those of thread-local variables: a word with the addend
                else => .@"32",
            } else @fromBackingInt(@as(u8, info.type));
            switch (@"type") {
                .NONE => {
                    if (rela_shndx != elf.shndx.rela_plt) continue; // a free entry
                    // The offsets of the relocations of the PLT are in its code, so they stay. The
                    // dynamic loader accepts this one, which has no symbol: it only relocates the
                    // unused slot.
                    elf.targetStore(&rel.offset, @intCast(elf.shndx.got_plt.vaddr(elf) + 4 * (3 + i)));
                    elf.targetStore(&rel.info, .{
                        .type = @intCast(if (arm) @backingInt(std.elf.R_ARM.JUMP_SLOT) else @backingInt(R.JMP_SLOT)),
                        .sym = 0,
                    });
                },
                // These have no addend, and the slots of the PLT have contents of their own.
                .JMP_SLOT, .GLOB_DAT, .COPY, .TLS_DESC_CALL => {},
                else => {
                    const place = elf.relPlace(is_object, &target_shndx, elf.targetLoad(&rela.offset));
                    const addend: u32 = @bitCast(elf.targetLoad(&rela.addend));
                    switch (@"type") {
                        .@"8", .PC8 => place[0] = @truncate(addend),
                        .@"16", .PC16 => std.mem.writeInt(u16, place[0..2], @truncate(addend), .little),
                        else => std.mem.writeInt(u32, place[0..4], addend, .little),
                    }
                },
            }
            // The new entries are shorter, so this never reaches an entry that is still to be read.
            bytes[out..][0..@sizeOf(Rel)].* = std.mem.asBytes(&rel).*;
            out += @sizeOf(Rel);
        }
        @memset(bytes[out..], 0);
        elf.targetStore(&shdr.type, .REL);
        elf.targetStore(&shdr.entsize, @sizeOf(Rel));
        elf.targetStore(&shdr.size, @intCast(out));
    }
}
/// The bytes that a relocation changes. `shndx`: the section of the one before it.
fn relPlace(elf: *Elf, is_object: bool, shndx: *Section.Index, offset: u32) []u8 {
    if (!is_object and !elf.i386SectionHolds(shndx.*, offset)) {
        shndx.* = for (1..1 + elf.shdrs.items.len) |other| {
            const other_shndx: Section.Index = @fromBackingInt(@intCast(other));
            if (elf.i386SectionHolds(other_shndx, offset)) break other_shndx;
        } else unreachable; // every dynamic relocation is in the contents of a section
    }
    const section_addr: u32 = if (is_object) 0 else @intCast(shndx.vaddr(elf));
    return shndx.node(elf).slice(&elf.mf)[offset - section_addr ..];
}
/// Little-endian 64-bit MIPS has a field `r_info` of its own form, see `link.mips.swapInfo`. The
/// linker has it as all machines do until all addresses are final. It is called once.
fn finishMipsInfo(elf: *Elf) void {
    for (1..1 + elf.shdrs.items.len) |shndx_usize| {
        const shndx: Section.Index = @fromBackingInt(@intCast(shndx_usize));
        const shdr = elf.shdrPtr(shndx).@"64";
        if (elf.targetLoad(&shdr.type) != .RELA) continue;
        const bytes = shndx.node(elf).slice(&elf.mf)[0..@intCast(elf.targetLoad(&shdr.size))];
        var at: usize = 0;
        while (at < bytes.len) : (at += @sizeOf(std.elf.Elf64.Rela)) {
            const info = bytes[at + @offsetOf(std.elf.Elf64.Rela, "info") ..][0..8];
            std.mem.writeInt(u64, info, link.mips.swapInfo(std.mem.readInt(u64, info, .little)), .little);
        }
    }
}
/// ARM: whether the program can unwind its stack, and so gets the tables for it. An incremental
/// link moves functions after the tables are sorted, so there are none then.
fn armUnwinds(comp: *const Compilation) bool {
    const arch = comp.getTarget().cpu.arch;
    if (!arch.isArm() or arch.endian() == .big or comp.config.incremental) return false;
    return comp.config.any_unwind_tables or comp.config.link_libunwind or comp.config.link_libcpp;
}
/// ARM: the unwinder searches `.ARM.exidx` by halves, and finds it through a segment. It is called
/// once, when all addresses are final. What is empty between two input sections becomes entries for
/// addresses before all code.
fn finishArmUnwind(elf: *Elf) Error!void {
    const shndx = elf.sectionByName(".ARM.exidx") orelse return;
    const shdr = elf.shdrPtr(shndx).@"32";
    const size = elf.targetLoad(&shdr.size) / 8 * 8;
    if (size == 0) return;
    const addr = elf.targetLoad(&shdr.addr);
    try @import("Elf/arm.sig").sortUnwindTable(elf.base.comp.gpa, shndx.node(elf).slice(&elf.mf)[0..size], addr);
    elf.targetStore(&shdr.size, size);
    elf.targetStore(&shdr.type, std.elf.SHT.ARM_EXIDX);
    elf.targetStore(&shdr.link, @backingInt(Section.Index.text));
    const phdr = &elf.phdrSlice().@"32"[elf.arm_exidx_phndx];
    elf.targetStore(&phdr.type, @import("Elf/segments.sig").PT_ARM_EXIDX);
    elf.targetStore(&phdr.offset, elf.targetLoad(&shdr.offset));
    elf.targetStore(&phdr.vaddr, addr);
    elf.targetStore(&phdr.paddr, addr);
    elf.targetStore(&phdr.filesz, size);
    elf.targetStore(&phdr.memsz, size);
}
/// Notes tell a kernel what a program is. They are in few output sections; these are enough.
const note_phnum = 4;
const openbsd_phdrs = [_]struct { []const u8, std.elf.PT, std.elf.PF }{
    .{ ".openbsd.mutable", segments.openbsd.PT_MUTABLE, .{ .R = true, .W = true } },
    .{ ".openbsd.randomdata", segments.openbsd.PT_RANDOMIZE, .{ .R = true, .W = true } },
    .{ ".openbsd.syscalls", segments.openbsd.PT_SYSCALLS, .{ .R = true } },
};
/// Program headers for sections that only inputs have. All addresses are final.
fn finishPhdrs(elf: *Elf) void {
    if (elf.extra_phdrs.len == 0) return;
    const os_tag = elf.base.comp.getTarget().os.tag;
    switch (elf.phdrSlice()) {
        inline else => |phdrs, class| {
            if (!elf.options.z_relro and !elf.base.comp.config.incremental) for (phdrs) |*ph| {
                if (elf.targetLoad(&ph.type) == .GNU_RELRO) elf.targetStore(&ph.type, .NULL);
            };
            const extra = phdrs[elf.extra_phdrs.start..][0..elf.extra_phdrs.len];
            for (extra) |*ph| elf.targetStore(&ph.type, .NULL);
            var note_count: usize = 0;
            // The notes of a system come before those that only describe the program.
            for ([_]bool{ false, true }) |gnu| {
                for (1..1 + elf.shdrs.items.len) |i| {
                    const shndx: Section.Index = @fromBackingInt(@intCast(i));
                    const name = shndx.name(elf).slice(elf);
                    if (!std.mem.startsWith(u8, name, ".note.") or std.mem.startsWith(u8, name, ".note.gnu.") != gnu) continue;
                    const shdr = @field(elf.shdrPtr(shndx), @tagName(class));
                    if (!elf.targetLoad(&shdr.flags).shf.ALLOC or elf.targetLoad(&shdr.size) == 0) continue;
                    elf.targetStore(&shdr.type, .NOTE);
                    if (note_count == note_phnum) continue;
                    elf.describeSection(&extra[note_count], shdr, .NOTE, .{ .R = true });
                    note_count += 1;
                }
            }
            if (os_tag != .openbsd) return;
            for (openbsd_phdrs, extra[note_phnum..][0..openbsd_phdrs.len]) |entry, *ph| {
                const name, const pt, const flags = entry;
                const shndx = elf.sectionByName(name) orelse continue;
                elf.describeSection(ph, @field(elf.shdrPtr(shndx), @tagName(class)), pt, flags);
            }
            if (segments.openbsd.needsNoBtcfi(elf.base.comp.getTarget())) {
                const ph = &extra[note_phnum + openbsd_phdrs.len];
                elf.targetStore(&ph.type, segments.openbsd.PT_NOBTCFI);
                elf.targetStore(&ph.flags, .{ .X = true });
            }
        },
    }
}
fn describeSection(elf: *const Elf, ph: anytype, shdr: anytype, pt: std.elf.PT, flags: std.elf.PF) void {
    elf.targetStore(&ph.type, pt);
    elf.targetStore(&ph.flags, flags);
    elf.targetStore(&ph.offset, elf.targetLoad(&shdr.offset));
    elf.targetStore(&ph.vaddr, elf.targetLoad(&shdr.addr));
    elf.targetStore(&ph.paddr, elf.targetLoad(&shdr.addr));
    elf.targetStore(&ph.filesz, elf.targetLoad(&shdr.size));
    elf.targetStore(&ph.memsz, elf.targetLoad(&shdr.size));
    elf.targetStore(&ph.@"align", elf.targetLoad(&shdr.addralign));
}
/// Whether the address is in the contents of the section (of an image, not of an object file).
fn i386SectionHolds(elf: *const Elf, shndx: Section.Index, addr: u32) bool {
    if (shndx == .UNDEF) return false;
    const shdr = elf.shdrPtr(shndx).@"32";
    if (!elf.targetLoad(&shdr.flags).shf.ALLOC or elf.targetLoad(&shdr.type) == .NOBITS) return false;
    const start = elf.targetLoad(&shdr.addr);
    return addr >= start and addr - start < elf.targetLoad(&shdr.size);
}
fn flushMovedPltSection(elf: *Elf, which: enum { plt, plt_sec, got_plt }, old_addr: u64, addr: u64) void {
    const target_endian = elf.targetEndian();

    const update_plt_relocs: bool = switch (which) {
        .plt => elf.targetPltInfo().plt_sec == null,
        .plt_sec => true,
        .got_plt => false,
    };
    if (update_plt_relocs) {
        for (elf.plt.keys()) |gsi| {
            const sym_id = gsi.id();
            if (gsi.dynsymIndex(elf) != null and
                !gsi.defined(elf) and
                sym_id.value(elf) != 0)
            {
                // Non-zero value on an undefined symbol in the PLT means we are treating the PLT
                // entry as canonical, so we need to update the symbol's address (this call will
                // re-apply relocations for us).
                sym_id.flushMoved(elf, sym_id.value(elf) - old_addr + addr);
            } else {
                // Just re-apply the PLT relocations. If a symbol is in the PLT then probably most
                // of its relocations are PLT relocations, so we don't bother specifically tracking
                // PLT relocations---instead just re-apply all relocations targeting this symbol.
                sym_id.applyTargetRelocs(elf);
            }
        }
    }

    switch (elf.ehdrMachine()) {
        // sBPF has no PLT (static, relocation-free artifact), so this is never reached.
        .AARCH64, .RISCV, .BPF, .AVR => |machine| @panic(@tagName(machine)),
        .ARM => {
            if (which == .got_plt) for (0..elf.plt.count()) |plt_index| {
                const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                if (plt_entry.isDead(elf)) continue;
                elf.shndx.rela_plt.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
            };
            for (0..elf.plt.count()) |plt_index| elf.writeArmPltEntry(@intCast(plt_index));
        },
        .PPC64, .PPC, .@"68K" => |machine| {
            if (which == .got_plt) for (0..elf.plt.count()) |plt_index| {
                const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                if (plt_entry.isDead(elf)) continue;
                elf.shndx.rela_plt.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
            };
            for (0..elf.plt.count()) |plt_index| {
                if (machine == .@"68K")
                    elf.writeM68kPltEntry(@intCast(plt_index))
                else
                    elf.writePpcPltEntry(@intCast(plt_index));
            }
        },
        .@"386" => {
            if (which == .got_plt) for (0..elf.plt.count()) |plt_index| {
                const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                if (plt_entry.isDead(elf)) continue;
                elf.shndx.rela_plt.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
            };
            for (0..elf.plt.count()) |plt_index| elf.writeI386PltEntry(@intCast(plt_index));
        },
        .S390 => {
            if (which == .got_plt) for (0..elf.plt.count()) |plt_index| {
                const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                if (plt_entry.isDead(elf)) continue;
                elf.shndx.rela_plt.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
            };
            for (0..elf.plt.count()) |plt_index| elf.writeS390PltEntry(@intCast(plt_index));
        },
        .MIPS => {
            if (which == .got_plt) for (0..elf.plt.count()) |plt_index| {
                const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                if (plt_entry.isDead(elf)) continue;
                elf.shndx.rela_plt.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
            };
            for (0..elf.plt.count()) |plt_index| elf.writeMipsPltEntry(@intCast(plt_index));
        },
        .X86_64 => {
            switch (which) {
                .plt => return,
                .plt_sec => {
                    // We need to update all of the references from `.plt.sec` to `.got.plt`.
                    // However, if there's also a flush pending for `.got.plt`, don't bother doing
                    // this now, because we'll do it when `.got.plt` is flushed anyway.
                    if (elf.shndx.got_plt.node(elf).hasMoved(&elf.mf)) {
                        return;
                    }
                    // Exit this `switch` to update those references.
                },
                .got_plt => {
                    // Update the offsets of the relocation entries in `.rela.plt`.
                    const rela_plt_shndx = elf.shndx.rela_plt;
                    for (0..elf.plt.count()) |plt_index| {
                        const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                        if (plt_entry.isDead(elf)) continue;
                        rela_plt_shndx.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
                    }
                    // We also need to update all of the references from `.plt.sec` to `.got.plt`.
                    // However, if there's also a flush pending for `.plt.sec`, don't bother doing
                    // this now, because we'll do it when `.plt.sec` is flushed anyway.
                    if (elf.shndx.plt_sec.node(elf).hasMoved(&elf.mf)) {
                        return;
                    }
                    // Exit this `switch` to update those references.
                },
            }
            // We are updating the references from `.plt.sec` to `.got.plt`.
            const got_plt_addr = elf.shndx.got_plt.vaddr(elf);
            const plt_sec_addr = elf.shndx.plt_sec.vaddr(elf);
            const plt_sec_slice = elf.shndx.plt_sec.node(elf).slice(&elf.mf);
            switch (elf.identClass()) {
                .NONE, _ => unreachable,
                inline else => |class| {
                    const Addr = class.ElfN().Addr;
                    for (0..elf.plt.count()) |plt_index| {
                        const plt_sec_offset = 16 * plt_index;
                        const got_plt_offset = @sizeOf(Addr) * (3 + plt_index);
                        std.mem.writeInt(
                            i32,
                            plt_sec_slice[plt_sec_offset + 6 ..][0..4],
                            @intCast(@as(i64, @bitCast(
                                (got_plt_addr + got_plt_offset) -% (plt_sec_addr + plt_sec_offset + 10),
                            ))),
                            target_endian,
                        );
                    }
                },
            }
        },
        .LOONGARCH => {
            switch (which) {
                .plt => {
                    // We need to update all of the references from `.plt` to `.got.plt`. However,
                    // if there's also a flush pending for `.got.plt`, don't bother doing this now,
                    // because we'll do it when `.got.plt` is flushed anyway.
                    if (elf.shndx.got_plt.node(elf).hasMoved(&elf.mf)) {
                        return;
                    }
                    // Exit this `switch` to update those references.
                },
                .plt_sec => unreachable,
                .got_plt => {
                    // Update the offsets of the relocation entries in `.rela.plt`.
                    const rela_plt_shndx = elf.shndx.rela_plt;
                    for (0..elf.plt.count()) |plt_index| {
                        const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                        if (plt_entry.isDead(elf)) continue;
                        rela_plt_shndx.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
                    }
                    // We also need to update all of the references from `.plt` to `.got.plt`.
                    // However, if there's also a flush pending for `.plt`, don't bother doing
                    // this now, because we'll do it when `.plt` is flushed anyway.
                    if (elf.shndx.plt.node(elf).hasMoved(&elf.mf)) {
                        return;
                    }
                    // Exit this `switch` to update those references.
                },
            }
            // We are updating the references from `.plt` to `.got.plt`.
            const got_plt_addr = elf.shndx.got_plt.vaddr(elf);
            const plt_addr = elf.shndx.plt.vaddr(elf);
            const plt_slice = elf.shndx.plt.node(elf).slice(&elf.mf);
            switch (elf.identClass()) {
                .NONE, _ => unreachable,
                inline else => |class| {
                    const Addr = class.ElfN().Addr;
                    for (0..elf.plt.count()) |plt_index| {
                        const plt_offset = 16 * plt_index;
                        const got_plt_offset = @sizeOf(Addr) * (2 + plt_index);
                        const target_slice = plt_slice[plt_offset..];

                        const got_plt_abs: u64 = got_plt_addr + got_plt_offset;
                        const inst0: *align(1) link.loongarch.J20 = @ptrCast(target_slice[0..4]);
                        const inst1: *align(1) link.loongarch.K12 = @ptrCast(target_slice[4..8]);

                        elf.targetStore(inst0, .{
                            .b0_4 = elf.targetLoad(inst0).b0_4,
                            .j20 = link.loongarch.pcalaHi20(got_plt_abs, plt_addr + plt_offset),
                            .b25_31 = elf.targetLoad(inst0).b25_31,
                        });

                        elf.targetStore(inst1, .{
                            .b0_9 = elf.targetLoad(inst1).b0_9,
                            .k12 = @truncate(got_plt_abs),
                            .b22_31 = elf.targetLoad(inst1).b22_31,
                        });
                    }
                },
            }
        },
        .SPARCV9, .SPARC => switch (which) {
            .plt => {
                // Update the offsets of the relocation entries in `.rela.plt`.
                const rela_plt_shndx = elf.shndx.rela_plt;
                for (0..elf.plt.count()) |plt_index| {
                    const plt_entry: PltEntry = @fromBackingInt(@intCast(plt_index));
                    if (plt_entry.isDead(elf)) continue;
                    rela_plt_shndx.relaAdjustOffset(elf, plt_entry.rela(), old_addr, addr);
                }
            },
            .plt_sec, .got_plt => unreachable,
        },
    }
}

pub fn updateExports(
    elf: *Elf,
    pt: Zcu.PerThread,
    export_indices: []const Zcu.Export.Index,
) link.Error!void {
    for (export_indices) |export_index| {
        elf.updateExportInner(export_index) catch |err| switch (err) {
            else => |e| return e,
            error.MappedFileIo => return elf.base.comp.link_diags.fail(
                "failed to write output file: {t}",
                .{elf.mf.io_err.?},
            ),
        };
    }
    try elf.genPending(pt);
    try elf.updateSegmentLoadAddresses();
}
fn updateExportInner(elf: *Elf, export_index: Zcu.Export.Index) Error!void {
    const zcu = elf.base.comp.zcu.?;
    const ip = &zcu.intern_pool;

    const @"export" = export_index.ptr(zcu);

    switch (@"export".exported) {
        .nav => |nav| log.debug("updateExports({f})", .{ip.getNav(nav).fqn.fmt(ip)}),
        .uav => |uav| log.debug("updateExports(@as({f}, {f}))", .{
            Type.fromInterned(ip.typeOf(uav)).fmt(zcu),
            Value.fromInterned(uav).fmtValue(zcu),
        }),
    }
    const exported_zav = switch (@"export".exported) {
        .nav => |nav| (try elf.navMapIndex(zcu, nav)).zav(elf),
        .uav => |uav| (try elf.uavMapIndex(uav, .none)).zav(elf),
    };

    // Initialize the global symbol with the same values that the local one currently has. If the
    // NAV/UAV is updated, then `updateNavInner` or `genUav` will update the global symbol sizes,
    // and `flushMoved` will update their values.
    const cur_value: u64, const cur_size: u64, const @"type": std.elf.STT, const shndx: Section.Index, const other: u5 = switch (elf.symPtr(exported_zav.symbol().index())) {
        inline else => |exported_sym| .{
            elf.targetLoad(&exported_sym.value),
            elf.targetLoad(&exported_sym.size),
            elf.targetLoad(&exported_sym.info).type,
            .fromSection(elf.targetLoad(&exported_sym.shndx)),
            elf.targetLoad(&exported_sym.other).unused,
        },
    };

    const name = @"export".opts.name.toSlice(ip);
    _ = elf.addGlobalSymbol(.{
        .node = .wrap(exported_zav.node(elf)),
        .name = name,
        .value = cur_value,
        .size = cur_size,
        .type = @"type",
        .bind = switch (@"export".opts.linkage) {
            .strong => .strong,
            .weak => .weak,
        },
        .visibility = switch (@"export".opts.visibility) {
            .default => .DEFAULT,
            .hidden => .HIDDEN,
            .protected => .PROTECTED,
        },
        .shndx = shndx,
        .other = other,
    }) catch |err| switch (err) {
        error.MultipleDefinitions => {
            // HACK: because we currently don't/can't delete these exports, we would typically
            // get these errors on every non-initial incremental update. Hack around that by
            // only emitting this error if the symbol we're conflicting with comes from an input
            // section (as opposed to the ZCU).
            const parsed = parseVersionedSymbolName((try elf.opts.resolveName(elf.base.comp.gpa, name, true, .DEFAULT)).name);
            const conflicting_global = elf.globalByName(.{
                .name = parsed.name,
                .version = parsed.version,
            }).?;
            if (conflicting_global.ptr(elf).symtab_index.ptr(elf).node.unwrap()) |conflicting_node| {
                if (elf.getNode(conflicting_node) == .input_section) {
                    return elf.base.comp.link_diags.fail(
                        "multiple definitions of {q}",
                        .{name},
                    );
                }
            }
        },
        error.MultipleDefaultVersions => return elf.base.comp.link_diags.fail(
            "multiple default versions of {q}",
            .{parseVersionedSymbolName(name).name},
        ),
        error.UndefinedDefaultVersion => unreachable, // this is an export, so the symbol is defined
        else => |e| return e,
    };
}

fn dumpStderr(elf: *const Elf) Io.File.Writer.Error!void {
    const comp = elf.base.comp;
    const io = comp.io;
    var buffer: [512]u8 = undefined;
    const stderr = try io.lockStderr(&buffer, null);
    defer io.unlockStderr();
    const w = &stderr.file_writer.interface;
    _ = elf.dump(w) catch |err| switch (err) {
        error.WriteFailed => return stderr.file_writer.err.?,
    };
    try stderr.file_writer.flush();
}

fn dumpNodeStderr(elf: *const Elf, ni: MappedFile.Node.Index) Io.File.Writer.Error!void {
    const comp = elf.base.comp;
    const io = comp.io;
    var buffer: [512]u8 = undefined;
    const stderr = try io.lockStderr(&buffer, null);
    defer io.unlockStderr();
    const w = &stderr.file_writer.interface;
    _ = elf.printNode(w, ni, 0) catch |err| switch (err) {
        error.WriteFailed => return stderr.file_writer.err.?,
    };
    try stderr.file_writer.flush();
}

pub fn dump(elf: *const Elf, w: *Io.Writer) Io.Writer.Error!link.File.DumpResult {
    if (elf.options.enable_link_snapshots) {
        try elf.printNode(w, .root, 0);
        return .enabled;
    }
    return .disabled;
}

fn printNode(
    elf: *const Elf,
    w: *Io.Writer,
    ni: MappedFile.Node.Index,
    indent: usize,
) Io.Writer.Error!void {
    try w.splatByteAll(' ', indent);
    try w.print("{f}", .{Node.fmtDebug(ni, elf)});
    {
        const mf_node = &elf.mf.nodes.items[@backingInt(ni)];
        const off, const size = mf_node.location().resolve(&elf.mf);
        try w.print(" index={d} offset=0x{x} size=0x{x} align=0x{x} {t}{s}{s}{s}{s}{s}{s}\n", .{
            @backingInt(ni),
            off,
            size,
            mf_node.flags.alignment.toByteUnits(),
            mf_node.flags.position,
            if (mf_node.flags.bubbles_moved) " bubbles_moved" else "",
            if (mf_node.flags.moved) " moved" else "",
            if (mf_node.flags.resized) " resized" else "",
            if (mf_node.flags.enable_next_moved) " enable_next_moved" else "",
            if (mf_node.flags.next_moved) " next_moved" else "",
            if (mf_node.flags.has_content) " has_content" else "",
        });
    }
    if (ni.first(&elf.mf).unwrap()) |first_ni| {
        // non-leaf, just print children
        var child_ni = first_ni;
        while (true) {
            try elf.printNode(w, child_ni, indent + 1);
            child_ni = child_ni.next(&elf.mf).unwrap() orelse break;
        }
        return;
    }
    const start_address: usize, const end_address: usize = file_loc: {
        const file_loc = ni.fileLocation(&elf.mf, false);
        break :file_loc .{ @intCast(file_loc.offset), @intCast(file_loc.offset + file_loc.size) };
    };
    var address = start_address;
    const line_len = 0x10;
    while (true) : (address = @min(std.mem.alignForward(usize, address + 1, line_len), end_address)) {
        try w.splatByteAll(' ', indent + 1);
        try w.print("{x:0>8}", .{address});
        if (address == end_address) break try w.writeByte('\n');
        try w.splatByteAll(' ', 2);
        const start_byte_address = std.mem.alignBackward(usize, address, line_len);
        const end_byte_address = start_byte_address + line_len;
        for (start_byte_address..end_byte_address) |byte_address|
            if (byte_address < start_address or byte_address >= end_address)
                try w.splatByteAll(' ', 3)
            else
                try w.print("{x:0>2} ", .{elf.mf.memory_map.memory[byte_address]});
        try w.writeByte(' ');
        for (start_byte_address..@min(end_address, end_byte_address)) |byte_address|
            try w.writeByte(if (byte_address < start_address or byte_address >= end_address) ' ' else char: {
                const byte = elf.mf.memory_map.memory[byte_address];
                break :char if (std.ascii.isPrint(byte)) byte else '.';
            });
        try w.writeByte('\n');
    }
}

fn ensureSegmentAligned(elf: *Elf, start_phndx: u32, min_align: Alignment) Error!void {
    const gpa = elf.base.comp.gpa;
    // We need to loop through parent nodes because segments may be nested (e.g. a PT_TLS segment
    // inside a PT_LOAD segment).
    var phndx = start_phndx;
    while (true) {
        // Align the actual node
        const seg_ni = elf.phdrs[phndx].unwrap().?;
        if (min_align.compare(.gt, seg_ni.alignment(&elf.mf))) {
            try seg_ni.realign(gpa, &elf.mf, min_align);
        }
        // Update the phdr `@"align"` field if necessary
        switch (elf.phdrSlice()) {
            inline else => |phdr| switch (elf.targetLoad(&phdr[phndx].type)) {
                .NULL, .LOAD => {
                    // The `@"align"` field is managed by `updateSegmentLoadAddresses`, which will
                    // be called at the end of the current link task.
                },
                else => elf.targetStore(&phdr[phndx].@"align", @intCast(@max(
                    elf.targetLoad(&phdr[phndx].@"align"),
                    min_align.toByteUnits(),
                ))),
            },
        }
        // Continue on to the parent segment, if any
        switch (elf.getNode(seg_ni.parent(&elf.mf).unwrap().?)) {
            else => unreachable,
            .elf => return,
            .segment => |parent_phndx| phndx = parent_phndx,
        }
    }
}

pub fn addNodeAssumeCapacity(elf: *Elf, ni: MappedFile.Node.Index, node: Node) MappedFile.Node.Index {
    assert(node != .deleted);
    if (elf.nodes.len - @backingInt(ni) > 0) {
        assert(elf.getNode(ni) == .deleted);
        elf.nodes.set(@backingInt(ni), node);
    } else elf.nodes.appendAssumeCapacity(node);
    return ni;
}

pub fn deleteNode(elf: *Elf, node: MappedFile.Node.Index) std.mem.Allocator.Error!void {
    try node.delete(elf.base.comp.gpa, &elf.mf);
    elf.nodes.set(@backingInt(node), .deleted);
}

/// Writes the 64-bit `val` across the two 8-byte instruction slots of an sBPF `lddw`
/// pair in `dest_slice`: the LOW 32 bits go into slot 1's imm field (`dest_slice[4..8]`)
/// and the HIGH 32 bits into slot 2's imm field (`dest_slice[12..16]`). The opcode and
/// register bytes ([0..4) and [8..12)) are left untouched. This is the byte-level
/// contract measured from a real sBPFv3 object (FEAT-001 PC2). Kept at file scope so the
/// split can be unit-tested without constructing linker state.
fn bpfLddwSplit(val: u64, dest_slice: []u8, target_endian: std.lang.Endian) void {
    const lo: u32 = @truncate(val);
    const hi: u32 = @truncate(val >> 32);
    std.mem.writeInt(u32, dest_slice[4..8], lo, target_endian);
    std.mem.writeInt(u32, dest_slice[12..16], hi, target_endian);
}

/// SIMD-0189 rodata-pointer rebase for a SINGLE recorded `.sbf_lddw` relocation
/// site. `text` is the full bytecode buffer and `i` is the byte offset of the
/// `lddw` first slot (derived from the relocation's destination vaddr, never from
/// a scan). The generic linker already resolved the slot to the absolute rodata
/// address `imm`; if that address is inside `[rodata_vaddr, rodata_vaddr+size)`,
/// it is rewritten to be rodata-relative (loader maps rodata at VA 0). If the
/// resolved immediate is NOT in the rodata window the site is left untouched (the
/// reloc targeted another section). A reloc offset that does not land on a real
/// `lddw` pair (first opcode 0x18, second-slot opcode 0x00 pseudo marker) is a
/// linker-internal invariant break and is reported rather than silently rewritten.
/// Kept at file scope so the rebase decision can be unit-tested without linker
/// state (the review's "non-address 0x18-leading slot / constant-in-window" cases).
fn bpfRebaseRodataLddwAt(text: []u8, i: usize, rodata_vaddr: u64, rodata_size: u64) !void {
    const lo: u64 = std.mem.readInt(u32, text[i + 4 ..][0..4], .little);
    const hi: u64 = std.mem.readInt(u32, text[i + 12 ..][0..4], .little);
    const imm = (hi << 32) | lo;
    // Only addresses that fall in the rodata window are rebased; a lddw loading a
    // numeric constant that happens to equal a rodata VA is NOT reachable here
    // because the caller only visits recorded R_SBF_64_64 rodata-reloc sites, but
    // the window check keeps the helper correct in isolation too.
    if (imm < rodata_vaddr or imm >= rodata_vaddr + rodata_size) return;

    // Structural guard: the site must be a real lddw pair.
    if (text[i] != 0x18 or text[i + 8] != 0x00)
        return error.SbpfRodataRelocNotLddw;

    const rebased = imm - rodata_vaddr; // rodata base is 0 for the loader
    std.mem.writeInt(u32, text[i + 4 ..][0..4], @truncate(rebased), .little);
    std.mem.writeInt(u32, text[i + 12 ..][0..4], @truncate(rebased >> 32), .little);
}

/// How the compiler's own code asks for a call of a function of this program: the imm field
/// counts instructions from the one after the call. The numbers of `R_BPF` are for files; this one
/// is in none.
pub const sbf_call: std.elf.R_BPF = @fromBackingInt(0xffff_ff01);
/// 32 bits of data, which only tables for debuggers have.
const bpf_abs32: std.elf.R_BPF = @fromBackingInt(3);

fn bpfCallImm(function: u64, at: u64) error{ RelocationMisaligned, RelocationOverflow }!i32 {
    const bytes: i64 = @bitCast(function -% (at +% 8));
    if (@mod(bytes, 8) != 0) return error.RelocationMisaligned;
    return std.math.cast(i32, @divExact(bytes, 8)) orelse error.RelocationOverflow;
}

test "fields of s390x instructions" {
    const Simple = Reloc.Type.Simple;
    // brasl %r14: half the distance, which is even
    var call = [6]u8{ 0xc0, 0xe5, 0, 0, 0, 0 };
    const half: Simple = .{ .dest = .@"32", .cast = .signed, .shift = .@"1_exact" };
    try half.write(@bitCast(@as(i64, -4)), call[2..], .big);
    try std.testing.expectEqualSlices(u8, &.{ 0xc0, 0xe5, 0xff, 0xff, 0xff, 0xfe }, &call);
    try std.testing.expectError(error.RelocationMisaligned, half.write(3, call[2..], .big));
    try std.testing.expectError(error.RelocationOverflow, half.write(1 << 32, call[2..], .big));
    // A displacement of 12 bits leaves the base register.
    var place = [2]u8{ 0xc0, 0x00 };
    const disp: Simple = .{ .dest = .@"16[11:0]", .cast = .unsigned, .shift = .@"0" };
    try disp.write(0x123, &place, .big);
    try std.testing.expectEqualSlices(u8, &.{ 0xc1, 0x23 }, &place);
    try std.testing.expectError(error.RelocationOverflow, disp.write(0x1000, &place, .big));
}

test "fields of PowerPC instructions" {
    const Ppc = Reloc.Type.Ppc;
    const ha: Ppc = .{ .of = .toc, .part = .ha };
    const lo: Ppc = .{ .of = .toc, .part = .lo, .field = .ds };
    const call: Ppc = .{ .of = .branch, .field = .b24 };
    // The lower half has a sign, which the upper one makes up for.
    var half = [2]u8{ 0, 0 };
    try ha.write(0x1_9000, true, &half, .big);
    try std.testing.expectEqualSlices(u8, &.{ 0x00, 0x02 }, &half);
    // The lower two bits are the instruction's.
    half = .{ 0x02, 0x00 };
    try lo.write(0x1_9004, true, &half, .little);
    try std.testing.expectEqualSlices(u8, &.{ 0x06, 0x90 }, &half);
    try std.testing.expectError(error.RelocationMisaligned, lo.write(0x1_9002, true, &half, .little));
    try std.testing.expectError(error.RelocationOverflow, ha.write(0x8000_0000, true, &half, .little));
    // 32 bits: addresses wrap.
    try ha.write(0x8000_0000, false, &half, .big);
    try std.testing.expectEqualSlices(u8, &.{ 0x80, 0x00 }, &half);
    // bl .-4
    var insn = [4]u8{ 0x48, 0x00, 0x00, 0x01 };
    try call.write(@bitCast(@as(i64, -4)), true, &insn, .big);
    try std.testing.expectEqualSlices(u8, &.{ 0x4b, 0xff, 0xff, 0xfd }, &insn);
    try std.testing.expectError(error.RelocationOverflow, call.write(1 << 25, true, &insn, .big));
}

test "sBPF calls count instructions from the next one" {
    const testing = std.testing;
    const base: u64 = 1 << 32;
    try testing.expectEqual(@as(i32, 0), try bpfCallImm(base + 8, base));
    try testing.expectEqual(@as(i32, -1), try bpfCallImm(base + 64, base + 64));
    try testing.expectEqual(@as(i32, -9), try bpfCallImm(base, base + 64));
    try testing.expectEqual(@as(i32, 99), try bpfCallImm(base + 800, base));
    try testing.expectError(error.RelocationMisaligned, bpfCallImm(base + 4, base));
    try testing.expectError(error.RelocationOverflow, bpfCallImm(base + (1 << 36), base));
}

test "sBPF rodata lddw rebase only touches real lddw pairs in the rodata window" {
    const testing = std.testing;
    const rodata_vaddr: u64 = 0x1_0000; // generic layout rodata base
    const rodata_size: u64 = 0x40;

    // Slot 0: a genuine lddw loading a rodata address (0x1_0010). Must rebase to
    //         0x10 (rodata-relative, loader maps rodata at VA 0).
    // Slot 1: a lddw whose immediate (0x5000) is OUTSIDE the rodata window — a
    //         numeric constant. Must be left exactly as-is.
    var text = [_]u8{0} ** 32;
    // lddw r1, 0x1_0010  -> 18 01 00 00 10 00 01 00 | 00 00 00 00 00 00 00 00
    text[0] = 0x18;
    text[1] = 0x01;
    bpfLddwSplit(0x1_0010, text[0..16], .little);
    // lddw r2, 0x5000 (constant, out of window) -> 18 02 ...
    text[16] = 0x18;
    text[17] = 0x02;
    bpfLddwSplit(0x5000, text[16..32], .little);

    // Rebase each recorded site; both offsets come from reloc metadata, not a scan.
    try bpfRebaseRodataLddwAt(&text, 0, rodata_vaddr, rodata_size);
    try bpfRebaseRodataLddwAt(&text, 16, rodata_vaddr, rodata_size); // no-op (out of window)

    // Slot 0 rebased to 0x10.
    try testing.expectEqual(@as(u32, 0x10), std.mem.readInt(u32, text[4..8], .little));
    try testing.expectEqual(@as(u32, 0), std.mem.readInt(u32, text[12..16], .little));
    // Slot 1 untouched (still 0x5000, opcode/reg bytes intact).
    try testing.expectEqual(@as(u8, 0x18), text[16]);
    try testing.expectEqual(@as(u32, 0x5000), std.mem.readInt(u32, text[20..24], .little));
}

test "sBPF rodata lddw rebase rejects a reloc site that is not an lddw pair" {
    const testing = std.testing;
    const rodata_vaddr: u64 = 0x1_0000;
    const rodata_size: u64 = 0x40;

    // A non-lddw 8-byte slot whose first byte is coincidentally 0x18, immediately
    // followed by a slot whose immediate lands in the rodata window. Reading the
    // "immediate" out of bytes [4..8)/[12..16) yields a value in-window, so the
    // old opcode-scan heuristic would have corrupted it. Driving from reloc
    // metadata means this offset is only ever visited if a reloc claims it is an
    // lddw; if it is not actually one (second-slot opcode != 0x00), the hardened
    // guard reports it instead of silently rewriting.
    var text = [_]u8{0} ** 16;
    text[0] = 0x18; // 0x18-leading but NOT an lddw...
    text[8] = 0x95; // ...second slot opcode is `exit`, not the 0x00 pseudo marker.
    std.mem.writeInt(u32, text[4..8], 0x0010, .little); // "imm low" inside window
    std.mem.writeInt(u32, text[12..16], 0x0001, .little); // "imm high" -> 0x1_0010

    try testing.expectError(error.SbpfRodataRelocNotLddw, bpfRebaseRodataLddwAt(&text, 0, rodata_vaddr, rodata_size));
}

test "R_BPF relocation enum carries the PC2-measured sBPF values" {
    const testing = std.testing;
    // Measured against a cargo build-sbf sBPFv3 reference object (FEAT-001 PC2).
    try testing.expectEqual(@as(u32, 0), @intFromEnum(std.elf.R_BPF.NONE));
    try testing.expectEqual(@as(u32, 1), @intFromEnum(std.elf.R_BPF.@"64_64"));
    try testing.expectEqual(@as(u32, 2), @intFromEnum(std.elf.R_BPF.@"64_ABS64"));
    try testing.expectEqual(@as(u32, 10), @intFromEnum(std.elf.R_BPF.@"64_32"));
}

test "EhdrMachine.fromElf(.BPF) resolves to .BPF (no panic seam for EM_BPF)" {
    const testing = std.testing;
    // The closed EhdrMachine enum must now accept EM_BPF (247) so the
    // `fromElf(...) orelse panic` seam no longer panics for a solana/.bpfel target.
    const m = EhdrMachine.fromElf(std.elf.EM.BPF) orelse
        return testing.expect(false);
    try testing.expectEqual(EhdrMachine.BPF, m);
    try testing.expectEqual(std.elf.EM.BPF, m.toElf());
    // A machine we deliberately do not support still returns null.
    try testing.expect(EhdrMachine.fromElf(std.elf.EM.MSP430) == null);
    try testing.expectEqual(EhdrMachine.@"68K", EhdrMachine.fromElf(std.elf.EM.@"68K").?);
}

test "R_BPF_64_64 lddw split matches the PC2-measured byte layout" {
    const testing = std.testing;
    // From the reference .so: lddw r3, 0x300000000 is encoded as
    //   18 03 00 00 00 00 00 00   00 00 00 00 03 00 00 00
    // i.e. low 32 bits (0x00000000) in slot 1's imm [4..8), high 32 bits
    // (0x00000003) in slot 2's imm [12..16); opcode/reg bytes untouched.
    var buf = [_]u8{
        0x18, 0x03, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
        0x00, 0x00, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
    };
    bpfLddwSplit(0x0000000300000000, &buf, .little);
    try testing.expectEqualSlices(u8, &[_]u8{
        0x18, 0x03, 0xAA, 0xBB, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0xAA, 0xBB, 0x03, 0x00, 0x00, 0x00,
    }, &buf);

    // A full 64-bit address splits low/high across the two slots.
    var buf2 = [_]u8{0} ** 16;
    bpfLddwSplit(0x1122334455667788, &buf2, .little);
    try testing.expectEqualSlices(u8, &[_]u8{
        0x00, 0x00, 0x00, 0x00, 0x88, 0x77, 0x66, 0x55,
        0x00, 0x00, 0x00, 0x00, 0x44, 0x33, 0x22, 0x11,
    }, &buf2);
}

fn parseVersionedSymbolName(raw_name: []const u8) struct {
    name: []const u8,
    version: ?[]const u8,
    is_default_version: bool,
} {
    const split_index = std.mem.findScalar(u8, raw_name, '@') orelse {
        return .{ .name = raw_name, .version = null, .is_default_version = false };
    };
    if (std.mem.startsWith(u8, raw_name[split_index..], "@@")) {
        return .{
            .name = raw_name[0..split_index],
            .version = raw_name[split_index + 2 ..],
            .is_default_version = true,
        };
    } else {
        return .{
            .name = raw_name[0..split_index],
            .version = raw_name[split_index + 1 ..],
            .is_default_version = false,
        };
    }
}

const VerdefAdapter = struct {
    elf: *Elf,
    pub fn eql(
        ctx: VerdefAdapter,
        lhs_name: Section.Merge.Entry.Ref(.dynstr),
        _: void,
        rhs_index: usize,
    ) bool {
        const elf = ctx.elf;
        const rhs_entry = &elf.verdefSlice()[rhs_index + 1];
        const rhs_name: Section.Merge.Entry.Ref(.dynstr) =
            @fromBackingInt(elf.targetLoad(&rhs_entry.aux.name));
        return lhs_name == rhs_name;
    }
    pub fn hash(ctx: VerdefAdapter, name: Section.Merge.Entry.Ref(.dynstr)) u32 {
        _ = ctx;
        return @truncate(std.hash.int(@backingInt(name)));
    }
};

fn verdefId(elf: *Elf, version: Section.Merge.Entry.Ref(.dynstr)) Error!u15 {
    const gpa = elf.base.comp.gpa;
    const adapter: VerdefAdapter = .{ .elf = elf };
    try elf.shndx.gnu_version_d.node(elf).ensureMinimumSize(gpa, &elf.mf, (elf.verdef.count() + 2) * @sizeOf(VerdefEntry));
    const gop = try elf.verdef.getOrPutAdapted(gpa, version, adapter);

    if (gop.found_existing) {
        const verdef_ptr = &elf.verdefSlice()[gop.index + 1].def;
        return @intCast(@backingInt(elf.targetLoad(&verdef_ptr.ndx)));
    }

    const version_id = std.math.cast(u15, elf.next_version_id) orelse {
        return elf.base.comp.link_diags.fail(
            "symbol version identifier '{d}' out of range",
            .{elf.next_version_id},
        );
    };
    elf.next_version_id += 1;

    errdefer comptime unreachable;

    switch (elf.shdrPtr(elf.shndx.gnu_version_d)) {
        inline else => |shdr| {
            const old_size = elf.targetLoad(&shdr.size);
            const old_info = elf.targetLoad(&shdr.info);
            assert(old_info == gop.index + 1);
            assert(old_size == old_info * @sizeOf(VerdefEntry));
            elf.targetStore(&shdr.info, old_info + 1);
            elf.targetStore(&shdr.size, old_size + @sizeOf(VerdefEntry));
        },
    }
    const verdef_slice = elf.verdefSlice();
    elf.targetStore(&verdef_slice[gop.index].def.next, @sizeOf(VerdefEntry));
    const entry_ptr = &verdef_slice[gop.index + 1];
    entry_ptr.* = .{
        .def = .{
            .version = 1,
            .flags = 0,
            .ndx = @fromBackingInt(version_id),
            .cnt = 1,
            .hash = std.elf.hash.calculate(version.slice(elf)),
            .aux = @offsetOf(VerdefEntry, "aux"),
            .next = 0,
        },
        .aux = .{
            .name = @backingInt(version),
            .next = 0,
        },
    };
    if (elf.targetEndian() != std.lang.Endian.native) {
        std.mem.byteSwap(VerdefEntry, entry_ptr);
    }

    return version_id;
}

const VerneedAdapter = struct {
    elf: *const Elf,
    const Key = extern struct {
        file: Section.Merge.Entry.Ref(.dynstr),
        /// If this is `.null`, key refers to a `std.elf.Verneed` entry; otherwise it refers to a
        /// `std.elf.Vernaux` entry.
        version: Section.Merge.Entry.Ref(.dynstr),
    };
    const StoredKey = struct {
        kind: enum(u8) { verneed, vernaux },
        /// If `kind == .verneed`, this is the index in `.gnu.version_r` of the last
        /// `std.elf.Vernaux` in this `std.elf.Verneed`.
        ///
        /// If `kind == .vernaux`, this is the index in `.gnu.version_r` of the `std.elf.Verneed`
        /// associated with this `std.elf.Vernaux`.
        last_or_verneed_index: u32,
    };
    pub fn eql(ctx: VerneedAdapter, lhs: Key, rhs_stored: StoredKey, rhs_index: usize) bool {
        const elf = ctx.elf;

        if (lhs.version.entry == .null) {
            if (rhs_stored.kind != .verneed) return false;
            const rhs_file: Section.Merge.Entry.Ref(.dynstr) = @fromBackingInt(elf.targetLoad(
                &elf.verneedSlice()[rhs_index].verneed.file,
            ));
            return lhs.file == rhs_file;
        }

        if (rhs_stored.kind != .vernaux) return false;
        const rhs_file: Section.Merge.Entry.Ref(.dynstr) = @fromBackingInt(elf.targetLoad(
            &elf.verneedSlice()[rhs_stored.last_or_verneed_index].verneed.file,
        ));
        const rhs_version: Section.Merge.Entry.Ref(.dynstr) = @fromBackingInt(elf.targetLoad(
            &elf.verneedSlice()[rhs_index].vernaux.name,
        ));

        return lhs.file == rhs_file and lhs.version == rhs_version;
    }
    pub fn hash(ctx: VerneedAdapter, key: Key) u32 {
        _ = ctx;
        return @truncate(std.hash.Wyhash.hash(0, @ptrCast(&key)));
    }
};

fn verneedId(
    elf: *Elf,
    file: Section.Merge.Entry.Ref(.dynstr),
    version: Section.Merge.Entry.Ref(.dynstr),
) Error!u15 {
    const gpa = elf.base.comp.gpa;
    const adapter: VerneedAdapter = .{ .elf = elf };
    try elf.shndx.gnu_version_r.node(elf).ensureMinimumSize(gpa, &elf.mf, (elf.verneed.count() + 2) * @sizeOf(VerneedEntry));

    if (elf.verneed.getIndexAdapted(@as(VerneedAdapter.Key, .{
        .file = file,
        .version = version,
    }), adapter)) |index| {
        const vernaux_ptr = &elf.verneedSlice()[index].vernaux;
        return @intCast(elf.targetLoad(&vernaux_ptr.other));
    }

    const file_gop = try elf.verneed.getOrPutAdapted(gpa, @as(VerneedAdapter.Key, .{
        .file = file,
        .version = .null,
    }), adapter);

    const predicted_vernaux_index: u32 = @intCast(elf.verneed.count());

    if (!file_gop.found_existing) {
        switch (elf.shdrPtr(elf.shndx.gnu_version_r)) {
            inline else => |shdr| {
                const old_size = elf.targetLoad(&shdr.size);
                const old_info = elf.targetLoad(&shdr.info);
                elf.targetStore(&shdr.info, old_info + 1);
                elf.targetStore(&shdr.size, old_size + @sizeOf(VerneedEntry));
            },
        }
        const new_verneed = &elf.verneedSlice()[file_gop.index].verneed;
        new_verneed.* = .{
            .version = 1,
            .cnt = 1,
            .file = @backingInt(file),
            .aux = @sizeOf(VerneedEntry),
            .next = 0,
        };
        if (elf.targetEndian() != std.lang.Endian.native) {
            std.mem.byteSwap(std.elf.Verneed, new_verneed);
        }
        file_gop.key_ptr.* = .{
            .kind = .verneed,
            .last_or_verneed_index = predicted_vernaux_index,
        };

        if (file_gop.index != 0) {
            const prev_verneed = &elf.verneedSlice()[elf.last_verneed_file_index].verneed;
            const off = (file_gop.index - elf.last_verneed_file_index) * @sizeOf(VerneedEntry);
            assert(off > 0);
            elf.targetStore(&prev_verneed.next, @intCast(off));
        }
        elf.last_verneed_file_index = file_gop.index;
    } else {
        const verneed_ptr = &elf.verneedSlice()[file_gop.index].verneed;
        const old_cnt = elf.targetLoad(&verneed_ptr.cnt);
        assert(old_cnt > 0);
        elf.targetStore(&verneed_ptr.cnt, old_cnt + 1);

        const last_vernaux_index = file_gop.key_ptr.last_or_verneed_index;
        const last_vernaux = &elf.verneedSlice()[last_vernaux_index].vernaux;
        assert(elf.targetLoad(&last_vernaux.next) == 0);
        const off = (predicted_vernaux_index - last_vernaux_index) * @sizeOf(VerneedEntry);
        assert(off > 0);
        elf.targetStore(&last_vernaux.next, @intCast(off));
        file_gop.key_ptr.last_or_verneed_index = predicted_vernaux_index;
    }

    const version_gop = try elf.verneed.getOrPutAdapted(gpa, @as(VerneedAdapter.Key, .{
        .file = file,
        .version = version,
    }), adapter);
    assert(!version_gop.found_existing); // already checked `contains` earlier
    assert(version_gop.index == predicted_vernaux_index);
    switch (elf.shdrPtr(elf.shndx.gnu_version_r)) {
        inline else => |shdr| {
            const old_size = elf.targetLoad(&shdr.size);
            elf.targetStore(&shdr.size, old_size + @sizeOf(VerneedEntry));
        },
    }
    version_gop.key_ptr.* = .{
        .kind = .vernaux,
        .last_or_verneed_index = @intCast(file_gop.index),
    };

    const version_id = std.math.cast(u15, elf.next_version_id) orelse {
        return elf.base.comp.link_diags.fail(
            "symbol version identifier '{d}' out of range",
            .{elf.next_version_id},
        );
    };
    elf.next_version_id += 1;

    const new_vernaux = &elf.verneedSlice()[version_gop.index].vernaux;
    new_vernaux.* = .{
        .hash = std.elf.hash.calculate(version.slice(elf)),
        .flags = 0,
        .other = version_id,
        .name = @backingInt(version),
        .next = 0,
    };
    if (elf.targetEndian() != std.lang.Endian.native) {
        std.mem.byteSwap(std.elf.Vernaux, new_vernaux);
    }

    return version_id;
}

/// Returns the offset into `shndx` of the allocated region.
fn allocNobitsSpace(
    elf: *Elf,
    shndx: Section.Index,
    @"align": Alignment,
    size: u64,
) Error!u64 {
    assert(shndx.ptr(elf).node == .none); // must be a SHT.NOBITS section
    try shndx.ensureAligned(elf, @"align");
    switch (elf.shdrPtr(shndx)) {
        inline else => |shdr| {
            const old_size: u64 = elf.targetLoad(&shdr.size);
            const offset = @"align".forward(old_size);
            elf.targetStore(&shdr.size, @intCast(offset + size));
            return offset;
        },
    }
}
