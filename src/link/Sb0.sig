//! Self-hosted SB0 native linker backend.
//!
//! Emits a flat SB0X userspace image directly from ZCU machine code, with no
//! ELF/PE intermediate and no dependence on LLD. This is the self-hosted
//! counterpart to the LLD-based raw path: when compiling Sig code for
//! `aarch64-sb0` with `-ofmt=raw` on a self-hosted backend, `link.File` routes
//! here instead of hitting the old "TODO implement raw object format" panic.
//!
//! Model: this backend mirrors the incremental structure of `Elf2.sig` but
//! specialised to SB0's bounded, static, flat-load-image contract:
//!   * A single read+execute text region holds all code and read-only data.
//!   * Symbols are placed monotonically; there is no PLT/GOT/dynamic section.
//!   * AArch64 relocations are applied in-place against intra-image vaddrs.
//!   * The final container is a 64-byte SB0X header + one 40-byte RX segment
//!     descriptor + the packed payload (see `Sb0Format`).
//!
//! The on-disk byte layout is produced exclusively through `Sb0Format`, the
//! bootstrap-safe mirror of the canonical zpm module
//! `zpm/src/platform/sb0x/format.sig`, so the compiler and the zero-alloc
//! compiler cannot drift.
//!
//! Incremental parity with `Elf2` (hot-swap re-link, multi-object `loadInput`,
//! UAV/lazy dedup graphs, GOT-style indirection for very large images) is built
//! up in layers on top of this foundation.

const Sb0 = @This();

const builtin = @import("builtin");
const std = @import("std");
const Io = std.Io;
const assert = std.debug.assert;
const log = std.log.scoped(.link);
const Allocator = std.mem.Allocator;

const codegen = @import("../codegen.sig");
const Compilation = @import("../Compilation.sig");
const InternPool = @import("../InternPool.sig");
const link = @import("../link.sig");
const MappedFile = @import("MappedFile.sig");
const aarch64 = @import("aarch64.sig");
const Assemble = @import("../codegen/aarch64/Assemble.sig");
const target_util = @import("../target.sig");
const Type = @import("../Type.sig");
const Value = @import("../Value.sig");
const Zcu = @import("../Zcu.sig");
const Sb0Format = @import("Sb0Format.sig");
const Alignment = MappedFile.Alignment;

const Error = link.Error || error{MappedFileIo};

// ── Backend state ──

base: link.File,
options: link.File.OpenOptions,
mf: MappedFile,
/// The root text region node; every symbol node is a floating child of this.
text_ni: MappedFile.Node.Index,
/// Symbol table. Index 0 is the null symbol.
syms: std.ArrayList(Symbol),
/// Maps a ZCU NAV to its symbol index.
navs: std.array_hash_map.Auto(InternPool.Nav.Index, SymIndex),
/// Maps an interned UAV value to its symbol index.
uavs: std.array_hash_map.Auto(InternPool.Index, SymIndex),
/// Maps a global/extern symbol name (owned) to its symbol index. Used for
/// references to named runtime symbols (`memcpy`, compiler-rt, panic handlers).
globals: std.array_hash_map.String(SymIndex),
/// Maps every exported name (owned) to the *defining* symbol that carries the
/// body. Unlike a symbol's single `extern_name`, this records ALL aliases of a
/// definition — several `@export`s can target one function (e.g. compiler-rt's
/// `__cmptf2`/`__eqtf2`/`__lttf2`/`__letf2` all alias one comparison routine).
/// `flush` uses it to resolve name references that a single `extern_name`
/// (which only remembers the last alias) would miss.
export_defs: std.array_hash_map.String(SymIndex),
/// Maps a lazy symbol (compiler-generated code/data for a type) to its symbol
/// index. Lazy bodies are generated during `flush` via `genPending`.
lazy: std.array_hash_map.Auto(LazyKey, SymIndex),
/// Lazy symbols awaiting body generation in `flush`.
pending_lazy: std.ArrayList(SymIndex),
/// Pending relocations to apply during `flush`.
relocs: std.ArrayList(Reloc),
/// Symbol index of the program entry point (`_start`/root), or `.none`.
entry_sym: SymIndex.Optional,
/// Labels defined inside module-level global-assembly chunks. Each label's
/// symbol shares the chunk's owner node; its final vaddr is `owner.value +
/// offset`, fixed up after layout assigns the owner node's address.
global_asm_labels: std.ArrayList(GlobalAsmLabel),
/// Base virtual address of the text region. SB0X images are position-relative,
/// but codegen requires a concrete base for absolute references.
base_vaddr: u64,
/// Address of the TLS template (the first thread-local variable) after layout.
/// A thread-local variable's thread-pointer offset is its address minus this.
tls_vaddr: u64 = 0,
/// When true, emit a privileged SB0K kernel image (fixed 64-byte header
/// immediately followed by the reset/entry code at offset 64) instead of an
/// SB0X userspace image (header + segment descriptor + payload). The SB0
/// artifact kind is selected by the presence of a linker script, which is how
/// a bootable/kernel image (`test/sb0_runner.ld`, defining the `.sb0k` layout)
/// is distinguished from a plain userspace image.
kernel: bool,
/// Preferred physical load base recorded in the SB0K header (0 = loader
/// chooses). Taken from the requested image base, defaulting to the SB0 boot
/// address when a kernel image is emitted without an explicit base.
preferred_physical_base: u64,

/// Stable identifier for a symbol; bitcast to/from `link.File.SymbolId`.
pub const SymIndex = enum(u32) {
    null = 0,
    _,

    pub const Optional = enum(u32) {
        none = std.math.maxInt(u32),
        _,
        pub fn unwrap(o: Optional) ?SymIndex {
            return if (o == .none) null else @enumFromInt(@intFromEnum(o));
        }
        pub fn wrap(si: SymIndex) Optional {
            return @enumFromInt(@intFromEnum(si));
        }
    };

    fn toTypeErased(si: SymIndex) link.File.SymbolId {
        return @enumFromInt(@intFromEnum(si));
    }
    fn fromTypeErased(s: link.File.SymbolId) SymIndex {
        return @enumFromInt(@intFromEnum(s));
    }
    fn ptr(si: SymIndex, sb0: *Sb0) *Symbol {
        return &sb0.syms.items[@intFromEnum(si)];
    }
    fn ptrConst(si: SymIndex, sb0: *const Sb0) *const Symbol {
        return &sb0.syms.items[@intFromEnum(si)];
    }
};

/// Identifies a compiler-generated lazy symbol by kind + type.
const LazyKey = struct {
    kind: link.File.LazySymbol.Kind,
    ty: InternPool.Index,
};

/// Placement class for a symbol's bytes. Drives the SB0X two-segment split:
/// `code`+`rodata` land in the read-execute segment; `data`+`bss` land in the
/// read-write segment, with `bss` (zero-initialized) contributing to the RW
/// segment's mem_size but NOT its file_size (so a large zero buffer costs no
/// image bytes). The SB0K kernel path ignores this and emits one flat blob.
const SymKind = enum {
    code,
    rodata,
    data,
    bss,

    /// True for the read-execute segment (code + read-only data).
    fn isRx(k: SymKind) bool {
        return k == .code or k == .rodata;
    }
};

const Symbol = struct {
    /// The MappedFile node holding this symbol's bytes, or `.none` if undefined
    /// / not yet emitted.
    node: MappedFile.Node.Index.Optional = .none,
    /// Resolved virtual address (valid after layout in `flush`).
    value: u64 = 0,
    /// Size in bytes of the symbol's content.
    size: u64 = 0,
    /// Whether the symbol has a defined body (node emitted).
    defined: bool = false,
    /// Alignment requirement.
    alignment: Alignment = .@"4",
    /// Placement class (RX code/rodata vs RW data/bss). Defaults to `code`;
    /// each update path sets it when the body is emitted.
    kind: SymKind = .code,
    /// For an extern/global symbol, its name (borrowed from `globals` key);
    /// `null` for local/nav/uav/lazy symbols.
    extern_name: ?[]const u8 = null,
    /// A zero-initialized (`.bss`) symbol that has no node: its `size` bytes are
    /// never materialised, in the mapped file or the link buffer. SB0X only.
    zero_fill: bool = false,
    /// A `threadlocal` variable (in a multi-threaded build): it lives in each
    /// thread's TLS block. `.data` TLS symbols form the TLS template; `.bss` TLS
    /// symbols follow it in the block and have no image bytes at all. Its
    /// `value` is `tls_vaddr` plus its offset in the block.
    tls: bool = false,
};

/// AArch64 relocation kinds this backend resolves in-place. These map 1:1 to
/// the relocation forms aarch64 codegen requests via `addReloc`.
pub const RelocKind = enum {
    /// 26-bit PC-relative branch (BL/B), 4-byte aligned.
    branch26,
    /// ADRP page-relative high 21 bits.
    adr_prel_pg_hi21,
    /// ADR immediate: the distance itself.
    adr_prel_lo21,
    /// ADD immediate low 12 bits (unscaled).
    add_abs_lo12,
    /// LDST unsigned immediate low 12 bits (scaled by access size).
    ldst_abs_lo12,
    /// 64-bit absolute address.
    abs64,
    /// `add xR, xR, #imm, lsl #12`: bits 12..23 of a thread-local variable's
    /// offset from the thread pointer (local-exec TLS).
    tprel_hi12,
    /// `add xR, xR, #imm`: bits 0..11 of that offset.
    tprel_lo12,
    /// `ldr xT, [xN, #:got_lo12:sym]`, the second half of a GOT load (how code reaches an `extern`
    /// symbol). SB0 images have no GOT: the load is relaxed to `add xT, xN, #:lo12:sym`, so xT gets
    /// the symbol's address instead of the 8 bytes stored at it.
    got_ldr_lo12,
};

const Reloc = struct {
    /// The node whose bytes contain the relocation site.
    node: MappedFile.Node.Index,
    /// Offset of the relocation within `node`.
    offset: u64,
    /// Target symbol.
    target: SymIndex,
    /// Addend applied to the target address.
    addend: i64,
    kind: RelocKind,
    /// Access-size log2 for `ldst_abs_lo12` scaling (0=byte..3=dword).
    ldst_size_log2: u3 = 0,
};

/// A `.global` label defined inside a module-level global-assembly chunk. The
/// label's own symbol has no node; it aliases the chunk `owner`'s node at byte
/// `offset`. After layout assigns `owner.value`, the label symbol's `value` is
/// set to `owner.value + offset` so references (`bl name`, `adrp name`) resolve.
const GlobalAsmLabel = struct {
    si: SymIndex,
    owner: SymIndex,
    offset: u64,
};

// ── Lifecycle ──

pub fn open(
    arena: Allocator,
    comp: *Compilation,
    path: std.Build.Cache.Path,
    options: link.File.OpenOptions,
) !*Sb0 {
    return create(arena, comp, path, options);
}

pub fn createEmpty(
    arena: Allocator,
    comp: *Compilation,
    path: std.Build.Cache.Path,
    options: link.File.OpenOptions,
) !*Sb0 {
    return create(arena, comp, path, options);
}

fn create(
    arena: Allocator,
    comp: *Compilation,
    path: std.Build.Cache.Path,
    options: link.File.OpenOptions,
) !*Sb0 {
    const io = comp.io;
    const gpa = comp.gpa;
    const target = &comp.root_mod.resolved_target.result;
    assert(target.ofmt == .raw);
    assert(target.os.tag == .sb0);
    assert(target.cpu.arch == .aarch64);

    const sb0 = try arena.create(Sb0);
    const file = try path.root_dir.handle.createFile(io, path.sub_path, .{
        .read = true,
        .permissions = link.File.determinePermissions(comp.config.output_mode, comp.config.link_mode),
    });
    errdefer file.close(io);

    var mf: MappedFile = .init;
    errdefer mf.deinit(gpa);
    try mf.map(gpa, io, file);

    // A single RX text region under the root. All symbol nodes are floating
    // children so the allocator packs them and reports moves for relocation.
    const text_ni = try MappedFile.Node.Index.root.addFloatingChild(gpa, &mf, .{
        .size = 0,
        .alignment = .@"16",
        .bubbles_moved = true,
    });

    sb0.* = .{
        .base = .{
            .tag = .sb0,
            .comp = comp,
            .emit = path,
            .file = file,
            .gc_sections = false,
            .print_gc_sections = false,
            .build_id = options.build_id,
            .allow_shlib_undefined = false,
            .stack_size = options.stack_size orelse Sb0Format.SB0X_DEFAULT_STACK_SIZE,
            .post_prelink = false,
            .child_pid = null,
        },
        .options = options,
        .mf = mf,
        .text_ni = text_ni,
        .syms = .empty,
        .navs = .empty,
        .uavs = .empty,
        .globals = .empty,
        .export_defs = .empty,
        .lazy = .empty,
        .pending_lazy = .empty,
        .relocs = .empty,
        .entry_sym = .none,
        .global_asm_labels = .empty,
        .base_vaddr = 0,
        // A linker script signals a bootable/kernel artifact (see field docs);
        // its presence selects the SB0K container.
        .kernel = options.linker_script != null,
        .preferred_physical_base = options.image_base orelse
            if (options.linker_script != null) Sb0Format.SB0K_DEFAULT_PHYSICAL_BASE else 0,
    };

    // Reserve the null symbol at index 0.
    try sb0.syms.append(gpa, .{});

    return sb0;
}

pub fn deinit(sb0: *Sb0) void {
    const gpa = sb0.base.comp.gpa;
    sb0.mf.deinit(gpa);
    sb0.syms.deinit(gpa);
    sb0.navs.deinit(gpa);
    sb0.uavs.deinit(gpa);
    for (sb0.globals.keys()) |name| gpa.free(name);
    sb0.globals.deinit(gpa);
    for (sb0.export_defs.keys()) |name| gpa.free(name);
    sb0.export_defs.deinit(gpa);
    sb0.lazy.deinit(gpa);
    sb0.pending_lazy.deinit(gpa);
    sb0.relocs.deinit(gpa);
    sb0.* = undefined;
}

// ── Symbol / node management ──

fn newSymbol(sb0: *Sb0) Allocator.Error!SymIndex {
    const gpa = sb0.base.comp.gpa;
    const idx: SymIndex = @enumFromInt(@as(u32, @intCast(sb0.syms.items.len)));
    try sb0.syms.append(gpa, .{});
    return idx;
}

fn navSymbolIndex(sb0: *Sb0, nav_index: InternPool.Nav.Index) Allocator.Error!SymIndex {
    const gpa = sb0.base.comp.gpa;
    const gop = try sb0.navs.getOrPut(gpa, nav_index);
    if (!gop.found_existing) gop.value_ptr.* = try sb0.newSymbol();
    return gop.value_ptr.*;
}

/// Codegen-facing NAV reference resolver (parity with `Elf2.navSymbol`).
/// Returns a stable, type-erased symbol id for the given NAV, allocating one on
/// first reference.
pub fn navSymbol(sb0: *Sb0, nav_index: InternPool.Nav.Index) link.Error!link.File.SymbolId {
    const si = try sb0.navSymbolIndex(nav_index);
    return si.toTypeErased();
}

fn uavSymbolIndex(sb0: *Sb0, uav_val: InternPool.Index) Allocator.Error!SymIndex {
    const gpa = sb0.base.comp.gpa;
    const gop = try sb0.uavs.getOrPut(gpa, uav_val);
    if (!gop.found_existing) gop.value_ptr.* = try sb0.newSymbol();
    return gop.value_ptr.*;
}

/// Codegen-facing named global/extern symbol resolver (parity with
/// `Elf2.getGlobalSymbol`). Allocates an extern symbol on first reference; it is
/// resolved to an in-image definition during `flush` if one exists, otherwise
/// reported as an undefined symbol.
pub fn getGlobalSymbol(sb0: *Sb0, name: []const u8, lib_name: ?[]const u8) link.Error!link.File.SymbolId {
    _ = lib_name;
    const gpa = sb0.base.comp.gpa;
    const gop = try sb0.globals.getOrPut(gpa, name);
    if (!gop.found_existing) {
        const owned = try gpa.dupe(u8, name);
        gop.key_ptr.* = owned;
        const si = try sb0.newSymbol();
        si.ptr(sb0).extern_name = owned;
        gop.value_ptr.* = si;
    }
    return gop.value_ptr.*.toTypeErased();
}

/// Codegen-facing lazy-symbol resolver (parity with
/// `Elf2.getOrCreateMetadataForLazySymbol`). Allocates a symbol for the
/// compiler-generated code/data on first reference and queues body generation
/// for `flush`.
pub fn getOrCreateLazySymbol(
    sb0: *Sb0,
    lazy_sym: link.File.LazySymbol,
) link.Error!link.File.SymbolId {
    const gpa = sb0.base.comp.gpa;
    const gop = try sb0.lazy.getOrPut(gpa, .{ .kind = lazy_sym.kind, .ty = lazy_sym.ty });
    if (!gop.found_existing) {
        const si = try sb0.newSymbol();
        gop.value_ptr.* = si;
        try sb0.pending_lazy.append(gpa, si);
    }
    return gop.value_ptr.*.toTypeErased();
}

/// Ensure the given symbol has a MappedFile node to write its bytes into.
fn ensureSymbolNode(sb0: *Sb0, si: SymIndex, alignment: Alignment) Error!MappedFile.Node.Index {
    const gpa = sb0.base.comp.gpa;
    const sym = si.ptr(sb0);
    if (sym.node.unwrap()) |ni| return ni;
    const ni = try sb0.text_ni.addFloatingChild(gpa, &sb0.mf, .{
        .size = 0,
        .alignment = alignment,
        .bubbles_moved = true,
    });
    sym.node = ni.toOptional();
    sym.alignment = alignment;
    return ni;
}

fn atomForSymbol(si: SymIndex, sb0: *Sb0) link.File.AtomId {
    const ni = si.ptrConst(sb0).node.unwrap().?;
    return @enumFromInt(@intFromEnum(ni));
}

fn symbolForAtom(atom: link.File.AtomId) MappedFile.Node.Index {
    return @enumFromInt(@intFromEnum(atom));
}

/// True for the symbol that starts the program: the `-fentry=` name when
/// given, else `_start` or `sb0_entry`.
fn isEntryName(sb0: *const Sb0, name: []const u8) bool {
    return switch (sb0.options.entry) {
        .named => |entry| std.mem.eql(u8, name, entry),
        else => std.mem.eql(u8, name, "_start") or std.mem.eql(u8, name, "sb0_entry"),
    };
}

// ── ZCU update entry points ──

pub fn updateFunc(
    sb0: *Sb0,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    mir: *const codegen.AnyMir,
) link.Error!void {
    const diags = &sb0.base.comp.link_diags;
    sb0.updateFuncInner(pt, func_index, mir) catch |err| switch (err) {
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{sb0.mf.io_err.?}),
        else => |e| return e,
    };
}

fn updateFuncInner(
    sb0: *Sb0,
    pt: Zcu.PerThread,
    func_index: InternPool.Index,
    mir: *const codegen.AnyMir,
) Error!void {
    const zcu = pt.zcu;
    const func = zcu.funcInfo(func_index);

    const si = try sb0.navSymbolIndex(func.owner_nav);
    const ni = try sb0.ensureSymbolNode(si, .fromIp(zcu.navAlignment(func.owner_nav).maxStrict(.@"16")));
    sb0.resetNodeRelocs(ni);
    try ni.moved(sb0.base.comp.gpa, &sb0.mf);

    {
        var nw: MappedFile.Node.Writer = undefined;
        ni.writer(sb0.base.comp.gpa, &sb0.mf, &nw);
        defer nw.deinit();
        codegen.emitFunction(
            &sb0.base,
            pt,
            func_index,
            @enumFromInt(@intFromEnum(ni)),
            mir,
            &nw.interface,
            .none,
        ) catch |err| switch (err) {
            error.WriteFailed => return nw.err.?,
            else => |e| return e,
        };
        si.ptr(sb0).size = nw.interface.end;
        si.ptr(sb0).defined = true;
        si.ptr(sb0).kind = .code;
    }

    // Track the entry point: the first defined function becomes the entry
    // unless a more specific root is chosen later.
    if (sb0.entry_sym == .none) sb0.entry_sym = SymIndex.Optional.wrap(si);
}

pub fn updateNav(
    sb0: *Sb0,
    pt: Zcu.PerThread,
    nav_index: InternPool.Nav.Index,
) link.Error!void {
    const diags = &sb0.base.comp.link_diags;
    sb0.updateNavInner(pt, nav_index) catch |err| switch (err) {
        error.MappedFileIo => return diags.fail("failed to write output file: {t}", .{sb0.mf.io_err.?}),
        else => |e| return e,
    };
}

fn updateNavInner(
    sb0: *Sb0,
    pt: Zcu.PerThread,
    nav_index: InternPool.Nav.Index,
) Error!void {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(nav_index);
    if (ip.indexToKey(nav.resolved.?.value) == .@"extern") return;
    if (!Type.fromInterned(nav.resolved.?.type).hasRuntimeBits(zcu)) return;

    const si = try sb0.navSymbolIndex(nav_index);
    const alignment: Alignment = .fromIp(zcu.navAlignment(nav_index).maxStrict(.@"8"));
    si.ptr(sb0).tls = nav.resolved.?.@"threadlocal" and sb0.base.comp.config.any_non_single_threaded;
    // A userspace global whose initial value is all zero bytes (or undefined)
    // is zero-fill: record its size and leave the bytes unmaterialised, so a
    // large zeroed buffer costs neither link memory nor link time.
    if (!sb0.kernel and si.ptr(sb0).node == .none and isZeroFill(zcu, nav.resolved.?.value)) {
        const sym = si.ptr(sb0);
        sym.alignment = alignment;
        sym.size = Type.fromInterned(nav.resolved.?.type).abiSize(zcu);
        sym.defined = true;
        sym.kind = .bss;
        sym.zero_fill = true;
        return;
    }
    const ni = try sb0.ensureSymbolNode(si, alignment);
    sb0.resetNodeRelocs(ni);
    try ni.moved(sb0.base.comp.gpa, &sb0.mf);

    var nw: MappedFile.Node.Writer = undefined;
    ni.writer(sb0.base.comp.gpa, &sb0.mf, &nw);
    defer nw.deinit();
    codegen.generateSymbol(
        &sb0.base,
        pt,
        .fromInterned(nav.resolved.?.value),
        &nw.interface,
        .{ .atom_index = @enumFromInt(@intFromEnum(ni)) },
    ) catch |err| switch (err) {
        error.WriteFailed => return nw.err.?,
        else => |e| return e,
    };
    const size = nw.interface.end;
    si.ptr(sb0).size = size;
    si.ptr(sb0).defined = true;
    // Navs are data (never executed), so they belong in the read-write
    // segment. A body that is entirely zero is zero-initialized data (`.bss`):
    // it contributes to the segment's mem_size but not its file bytes, so a
    // large zero buffer (e.g. an app's capture arena) costs nothing on disk.
    // Anything with a non-zero byte is initialized `.data`. Classifying data as
    // RW (rather than the previous blanket RX) is what lets a userspace process
    // legally write its own globals under the SB0 per-segment page permissions.
    {
        const ni2 = si.ptr(sb0).node.unwrap().?;
        const bytes = ni2.sliceConst(&sb0.mf);
        const n: usize = @intCast(size);
        var all_zero = true;
        var bi: usize = 0;
        while (bi < n) : (bi += 1) {
            if (bytes[bi] != 0) {
                all_zero = false;
                break;
            }
        }
        si.ptr(sb0).kind = if (n != 0 and all_zero) .bss else .data;
    }
}

/// Whether every byte of the interned value `val` is zero, decided without
/// lowering it: undefined, zero integers and floats, null optionals of
/// pointer-like payloads, and aggregates of such values. Conservative: any
/// other value (pointers in particular, which need relocations) is not.
fn isZeroFill(zcu: *Zcu, val: InternPool.Index) bool {
    const ip = &zcu.intern_pool;
    if (ip.isUndef(val)) return true;
    return switch (ip.indexToKey(val)) {
        .int => |int| switch (int.storage) {
            .u64 => |x| x == 0,
            .i64 => |x| x == 0,
            .big_int => |x| x.eqlZero(),
        },
        .float => |float| switch (float.storage) {
            inline else => |x| x == 0 and !std.math.signbit(x),
        },
        .aggregate => |aggregate| switch (aggregate.storage) {
            .bytes => |bytes| std.mem.allEqual(u8, bytes.toSlice(Type.fromInterned(aggregate.ty).arrayLenIncludingSentinel(zcu), ip), 0),
            .repeated_elem => |elem| isZeroFill(zcu, elem),
            .elems => |elems| for (elems) |elem| {
                if (!isZeroFill(zcu, elem)) break false;
            } else true,
        },
        else => false,
    };
}

pub fn updateExports(
    sb0: *Sb0,
    pt: Zcu.PerThread,
    export_indices: []const Zcu.Export.Index,
) link.Error!void {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const gpa = sb0.base.comp.gpa;

    // Register each export's name so intra-image references to that name (e.g.
    // `memcpy`, `memset`, or a program-provided runtime symbol) bind to this
    // definition. A single unified symbol index is shared between the export
    // and any global reference of the same name.
    for (export_indices) |export_index| {
        const exp = export_index.ptr(zcu);
        const target_si: SymIndex = switch (exp.exported) {
            .nav => |nav| try sb0.navSymbolIndex(nav),
            // Its bytes too: nothing but the export may name it.
            .uav => |uav| .fromTypeErased(try sb0.uavSymbol(pt, uav, .none)),
        };
        const name = exp.opts.name.toSlice(ip);

        // Record this alias so `flush` can resolve every exported name to its
        // defining symbol. A symbol's own `extern_name` only remembers the last
        // alias, so a definition exported under several names (e.g. compiler-rt
        // comparison routines) would otherwise be unresolvable by all but one.
        {
            const strong = exp.opts.linkage != .weak;
            const edg = try sb0.export_defs.getOrPut(gpa, name);
            if (!edg.found_existing) {
                edg.key_ptr.* = try gpa.dupe(u8, name);
            } else if (!strong and edg.value_ptr.* != target_si) {
                // Another definition has the name already, and a weak one gives way.
                continue;
            }
            edg.value_ptr.* = target_si;
        }

        const gop = try sb0.globals.getOrPut(gpa, name);
        if (gop.found_existing) {
            // A reference to this name already allocated a distinct extern
            // symbol; unify by pointing the global entry at the definition and
            // copying its name onto the defining symbol so `findDefinedByName`
            // resolves it.
            const ref_si = gop.value_ptr.*;
            if (ref_si != target_si) {
                target_si.ptr(sb0).extern_name = gop.key_ptr.*;
            }
        } else {
            const owned = try gpa.dupe(u8, name);
            gop.key_ptr.* = owned;
            gop.value_ptr.* = target_si;
            target_si.ptr(sb0).extern_name = owned;
        }

        // If the program exports a conventional entry symbol, use it as the
        // image entry point.
        if (sb0.isEntryName(name)) {
            sb0.entry_sym = SymIndex.Optional.wrap(target_si);
        }
    }
}

// ── Relocations (called back from codegen via link.File) ──

/// Records that the pointer at `reloc_info.offset` is patched with the address of
/// `reloc_info.target` during `flush`.
pub fn relocSymAddr(sb0: *Sb0, reloc_info: link.File.RelocInfo) link.Error!void {
    return sb0.recordReloc(reloc_info, SymIndex.fromTypeErased(reloc_info.target));
}

pub fn uavSymbol(
    sb0: *Sb0,
    pt: Zcu.PerThread,
    uav_val: InternPool.Index,
    uav_align: InternPool.Alignment,
) link.Error!link.File.SymbolId {
    const si = try sb0.uavSymbolIndex(uav_val);
    const natural = Value.fromInterned(uav_val).typeOf(pt.zcu).abiAlignment(pt.zcu);
    const wanted: Alignment = .fromIp(if (uav_align == .none) natural else uav_align.maxStrict(natural));
    if (wanted.compare(.gt, si.ptr(sb0).alignment)) si.ptr(sb0).alignment = wanted;

    // Emit the UAV's constant bytes into the image (parity with `updateNav`).
    // Without a body the referenced rodata (string/array literals, other
    // anonymous constants) would read as zero at run time. Only generate once.
    if (si.ptr(sb0).node == .none) {
        sb0.lowerUavBody(pt, uav_val, si) catch |err| switch (err) {
            error.MappedFileIo => return sb0.base.comp.link_diags.fail(
                "failed to write output file: {t}",
                .{sb0.mf.io_err.?},
            ),
            else => |e| return e,
        };
    }
    return si.toTypeErased();
}

fn lowerUavBody(sb0: *Sb0, pt: Zcu.PerThread, uav_val: InternPool.Index, si: SymIndex) Error!void {
    const ni = try sb0.ensureSymbolNode(si, si.ptr(sb0).alignment);
    sb0.resetNodeRelocs(ni);
    try ni.moved(sb0.base.comp.gpa, &sb0.mf);

    var nw: MappedFile.Node.Writer = undefined;
    ni.writer(sb0.base.comp.gpa, &sb0.mf, &nw);
    defer nw.deinit();
    codegen.generateSymbol(
        &sb0.base,
        pt,
        .fromInterned(uav_val),
        &nw.interface,
        .{ .atom_index = @enumFromInt(@intFromEnum(ni)) },
    ) catch |err| switch (err) {
        error.WriteFailed => return nw.err.?,
        else => |e| return e,
    };
    si.ptr(sb0).size = nw.interface.end;
    si.ptr(sb0).defined = true;
    // Anonymous constants (UAVs) are immutable data → read-only, RX segment.
    si.ptr(sb0).kind = .rodata;
}

/// Codegen-facing relocation hook (parity with `Elf2.addReloc`). The concrete
/// relocation kind is derived from the machine reloc type by the caller.
pub fn addReloc(
    sb0: *Sb0,
    atom: link.File.AtomId,
    offset: u64,
    target: link.File.SymbolId,
    addend: i64,
    kind: RelocKind,
) link.Error!void {
    const gpa = sb0.base.comp.gpa;
    try sb0.relocs.append(gpa, .{
        .node = symbolForAtom(atom),
        .offset = offset,
        .target = SymIndex.fromTypeErased(target),
        .addend = addend,
        .kind = kind,
    });
}

/// Record an LDST low-12 relocation, carrying the access-size log2 needed to
/// unscale the resolved immediate.
pub fn addLdstReloc(
    sb0: *Sb0,
    atom: link.File.AtomId,
    offset: u64,
    target: link.File.SymbolId,
    addend: i64,
    size_log2: u3,
) link.Error!void {
    const gpa = sb0.base.comp.gpa;
    try sb0.relocs.append(gpa, .{
        .node = symbolForAtom(atom),
        .offset = offset,
        .target = SymIndex.fromTypeErased(target),
        .addend = addend,
        .kind = .ldst_abs_lo12,
        .ldst_size_log2 = size_log2,
    });
}

fn recordReloc(sb0: *Sb0, reloc_info: link.File.RelocInfo, target: SymIndex) link.Error!void {
    const gpa = sb0.base.comp.gpa;
    const node = switch (reloc_info.parent) {
        .atom_index => |atom| symbolForAtom(atom),
        .none, .debug_output => return, // no in-image site to patch
    };
    try sb0.relocs.append(gpa, .{
        .node = node,
        .offset = reloc_info.offset,
        .target = target,
        .addend = @intCast(reloc_info.addend),
        .kind = .abs64,
    });
}

/// Drop all relocations whose site is `ni` (called before re-emitting a node).
fn resetNodeRelocs(sb0: *Sb0, ni: MappedFile.Node.Index) void {
    var i: usize = 0;
    while (i < sb0.relocs.items.len) {
        if (sb0.relocs.items[i].node == ni) {
            _ = sb0.relocs.swapRemove(i);
        } else {
            i += 1;
        }
    }
}

// ── Layout + flush ──

pub fn flush(
    sb0: *Sb0,
    arena: Allocator,
    tid: Zcu.PerThread.Id,
    prog_node: std.Progress.Node,
) link.Error!void {
    const sub = prog_node.start("SB0 Flush", 0);
    defer sub.end();
    sb0.flushInner(arena, tid) catch |err| {
        sb0.discardImage();
        switch (err) {
            error.MappedFileIo => return sb0.base.comp.link_diags.fail(
                "failed to write output file: {t}",
                .{sb0.mf.io_err.?},
            ),
            else => |e| return e,
        }
    };
    if (sb0.base.comp.link_diags.hasErrors()) sb0.discardImage();
}

/// A failed link leaves no image behind: the output holds the incremental node bytes, which are not a
/// loadable SB0 image, so it is emptied rather than left looking like an executable.
fn discardImage(sb0: *Sb0) void {
    sb0.mf.unmap();
    const file = sb0.base.file orelse return;
    file.setLength(sb0.base.comp.io, 0) catch {};
}

/// Generate the bodies of any lazy symbols queued during codegen. Lazy symbols
/// are compiler-generated code/data (e.g. per-type helpers) whose bytes are
/// produced here via `codegen.generateLazySymbol`, mirroring `Elf2.genLazy`.
fn genPendingLazy(sb0: *Sb0, tid: Zcu.PerThread.Id) Error!void {
    if (sb0.pending_lazy.items.len == 0) return;
    const comp = sb0.base.comp;
    const gpa = comp.gpa;
    const zcu = comp.zcu.?;
    const active = zcu.activate(tid);
    defer active.deactivate();
    const pt = active.pt;

    // Draining loop: generating one lazy body may enqueue more.
    while (sb0.pending_lazy.pop()) |si| {
        const lazy_sym = lazyForSymbol(sb0, si) orelse continue;
        const ni = try sb0.ensureSymbolNode(si, .@"16");
        sb0.resetNodeRelocs(ni);
        try ni.moved(gpa, &sb0.mf);
        var alignment: InternPool.Alignment = .none;
        var nw: MappedFile.Node.Writer = undefined;
        ni.writer(gpa, &sb0.mf, &nw);
        defer nw.deinit();
        codegen.generateLazySymbol(
            &sb0.base,
            pt,
            lazy_sym,
            &alignment,
            &nw.interface,
            .none,
            .{ .atom_index = @enumFromInt(@intFromEnum(ni)) },
        ) catch |err| switch (err) {
            error.WriteFailed => return nw.err.?,
            else => |e| return e,
        };
        si.ptr(sb0).size = nw.interface.end;
        si.ptr(sb0).defined = true;
        // Lazy bodies are compiler-generated code or read-only helper tables;
        // both are safe in the read-execute segment.
        si.ptr(sb0).kind = .code;
    }
}

/// Assemble the ZCU's module-level global-assembly chunks (file-scope `asm(...)`
/// blocks, e.g. a `.global`-exported trap stub) into the image and register the
/// symbols they define. LLVM/C hand this text to a real assembler; the SB0
/// flat-image path must assemble it in-tree so its `.global` labels get a body
/// and a vaddr, otherwise references (`bl name`) relocate against 0.
///
/// Each chunk becomes one owner node holding the assembled bytes. Every named
/// label inside is recorded as an alias symbol at its byte offset (resolved to
/// a concrete vaddr after layout) and, if `.global`, bound under its name via
/// `globals`/`export_defs` so the existing reference-binding machinery resolves.
fn assembleGlobalAsm(sb0: *Sb0, tid: Zcu.PerThread.Id) Error!void {
    const comp = sb0.base.comp;
    const gpa = comp.gpa;
    const zcu = comp.zcu.?;
    if (zcu.global_assembly.count() == 0) return;

    const active = zcu.activate(tid);
    defer active.deactivate();

    for (zcu.global_assembly.values()) |source_raw| {
        // The assembler needs a NUL-sentinel source buffer.
        const source = try gpa.dupeSentinel(u8, source_raw, 0);
        defer gpa.free(source);

        // Assemble into a byte buffer, tracking named labels and `.global` names.
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(gpa);
        const Label = struct { name: []const u8, offset: u64, global: bool };
        var labels: std.ArrayList(Label) = .empty;
        defer labels.deinit(gpa);
        var globals_set: std.array_hash_map.String(void) = .empty;
        defer globals_set.deinit(gpa);

        var as: Assemble = .{ .source = source.ptr, .operands = .empty };
        defer as.operands.deinit(gpa);
        while (true) {
            const line = as.nextLine() catch {
                return sb0.base.comp.link_diags.fail("unable to assemble module-level asm", .{});
            };
            switch (line) {
                .end => break,
                .instruction => |inst| {
                    var word: [4]u8 = undefined;
                    inst.write(&word);
                    try bytes.appendSlice(gpa, &word);
                },
                .named_label_def => |name| {
                    try labels.append(gpa, .{ .name = name, .offset = bytes.items.len, .global = false });
                },
                .directive => |dir| switch (dir.kind) {
                    .global => try globals_set.put(gpa, dir.name, {}),
                    .p2align => {
                        const al: u64 = @as(u64, 1) << @intCast(dir.arg);
                        while (bytes.items.len % al != 0) try bytes.append(gpa, 0);
                    },
                    .balign => {
                        const al = if (dir.arg == 0) 1 else dir.arg;
                        while (bytes.items.len % al != 0) try bytes.append(gpa, 0);
                    },
                    // `.ascii "..."` / `.asciz`/`.string`: append the decoded
                    // string bytes directly (module-level asm is written in
                    // source order, so no reversal concerns apply here).
                    .ascii => {
                        var i: usize = 0;
                        const s = dir.data;
                        while (i < s.len) : (i += 1) {
                            var c: u8 = s[i];
                            if (c == '\\' and i + 1 < s.len) {
                                i += 1;
                                c = switch (s[i]) {
                                    'n' => '\n',
                                    't' => '\t',
                                    'r' => '\r',
                                    '0' => 0,
                                    '\\' => '\\',
                                    '"' => '"',
                                    '\'' => '\'',
                                    else => s[i],
                                };
                            }
                            try bytes.append(gpa, c);
                        }
                        if (dir.arg != 0) try bytes.append(gpa, 0);
                    },
                    .other => {},
                },
                // Local labels / branches inside a global chunk are uncommon
                // (the SB0 trap stubs are straight-line). Reject anything that
                // would need cross-symbol relocation rather than miscompile.
                else => return sb0.base.comp.link_diags.fail(
                    "unsupported construct in module-level asm (only directives, named labels, and straight-line instructions are supported)",
                    .{},
                ),
            }
        }
        if (bytes.items.len == 0) continue;

        // Mark which labels are `.global`.
        for (labels.items) |*lbl| {
            if (globals_set.contains(lbl.name)) lbl.global = true;
        }

        // Create the owner symbol/node and write the assembled bytes.
        const owner = try sb0.newSymbol();
        const ni = try sb0.ensureSymbolNode(owner, .@"4");
        try ni.moved(gpa, &sb0.mf);
        {
            var nw: MappedFile.Node.Writer = undefined;
            ni.writer(gpa, &sb0.mf, &nw);
            defer nw.deinit();
            nw.interface.writeAll(bytes.items) catch |err| switch (err) {
                error.WriteFailed => return nw.err.?,
            };
            owner.ptr(sb0).size = nw.interface.end;
        }
        owner.ptr(sb0).defined = true;

        // Register each `.global` label as a name-bound symbol at its offset.
        for (labels.items) |lbl| {
            if (!lbl.global) continue;
            // Reuse the extern symbol a prior codegen reference already
            // allocated under this name (that symbol is the relocation target),
            // so binding its value resolves the reference. Otherwise allocate a
            // fresh symbol and register the name.
            const gop = try sb0.globals.getOrPut(gpa, lbl.name);
            const label_si = if (gop.found_existing) gop.value_ptr.* else new: {
                const owned = try gpa.dupe(u8, lbl.name);
                const si = try sb0.newSymbol();
                si.ptr(sb0).extern_name = owned;
                gop.key_ptr.* = owned;
                gop.value_ptr.* = si;
                break :new si;
            };
            label_si.ptr(sb0).size = 0;
            if (label_si.ptr(sb0).extern_name == null) label_si.ptr(sb0).extern_name = gop.key_ptr.*;
            // The label's vaddr = owner.value + offset, fixed up after layout.
            try sb0.global_asm_labels.append(gpa, .{ .si = label_si, .owner = owner, .offset = lbl.offset });
            // Record the alias mapping for export-based nav resolution (0d).
            // `export_defs` owns its names, so it gets a copy of its own.
            const edg = try sb0.export_defs.getOrPut(gpa, lbl.name);
            if (!edg.found_existing) edg.key_ptr.* = try gpa.dupe(u8, lbl.name);
            edg.value_ptr.* = label_si;
        }
    }
}

/// Find a defined symbol whose extern name matches `name`, returning its vaddr.
/// Used to bind a referenced global to an in-image definition of the same name.
fn findDefinedByName(sb0: *Sb0, name: []const u8) ?u64 {
    for (sb0.syms.items, 0..) |*sym, i| {
        if (i == 0) continue;
        if (sym.node == .none) continue; // must be a real, body-bearing definition
        const en = sym.extern_name orelse continue;
        if (std.mem.eql(u8, en, name)) return sym.value;
    }
    return null;
}

/// Reverse-lookup the LazySymbol for a symbol index (small maps; flat images).
fn lazyForSymbol(sb0: *Sb0, si: SymIndex) ?link.File.LazySymbol {
    var it = sb0.lazy.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.* == si) return .{ .kind = entry.key_ptr.kind, .ty = entry.key_ptr.ty };
    }
    return null;
}

/// Evaluate the GNU-ld-style linker script's location counter and define any
/// symbols it assigns (e.g. `__sb0_image_start`, `__bss_start`, `__bss_end`,
/// `__stack_top`). Only the subset of ld syntax freestanding SB0 images use is
/// supported:
///
///   * top-level and in-section symbol assignments: `SYM = <expr>;`
///   * location-counter assignments: `. = <expr>;`, `. += <expr>;`
///   * output sections: `.name [(NOLOAD)] : [ALIGN(n)] { ... }`
///   * in-section data commands (`LONG`/`SHORT`/`QUAD`/`BYTE`) advance dot by
///     4/2/8/1 bytes each
///   * input-section directives (`*(...)`, `KEEP(*(...))`) in a loadable
///     section consume the emitted content; `/DISCARD/` is ignored
///
/// The location counter is seeded by the script's own `. = <base>;`; the
/// emitted code/data (which this linker pools contiguously from `base_vaddr`)
/// is placed where the first loadable input-section directive appears, and
/// `content_end` is `base_vaddr + total_code`.
///
/// Expressions support integer literals (hex `0x..` / decimal), `.` (dot),
/// `ALIGN(<expr>)`, already-defined symbols, and `+`/`-`. This is a best-effort
/// pass: a missing or unparsable script simply defines fewer symbols.
fn defineLinkerScriptSymbols(
    sb0: *Sb0,
    arena: Allocator,
    script_path: std.Build.Cache.Path,
    content_end: u64,
    tid: Zcu.PerThread.Id,
) !void {
    const comp = sb0.base.comp;
    const io = comp.io;
    const gpa = comp.gpa;

    const text = script_path.root_dir.handle.readFileAlloc(
        io,
        script_path.sub_path,
        arena,
        .limited(1 * 1024 * 1024),
    ) catch return; // best-effort: a missing/unreadable script defines nothing

    var defined: std.hash_map.String(u64) = .empty;
    defer defined.deinit(gpa);

    var ev: ScriptEval = .{
        .text = text,
        .pos = 0,
        .dot = 0,
        .base_vaddr = sb0.base_vaddr,
        .content_end = content_end,
        .content_consumed = false,
        .gpa = gpa,
        .defined = &defined,
    };
    try ev.run();

    // Apply resolved values to any referenced global of the same name.
    for (sb0.globals.keys(), sb0.globals.values()) |name, gsi| {
        if (defined.get(name)) |value| {
            const gsym = gsi.ptr(sb0);
            gsym.value = value;
            gsym.defined = true;
        }
    }
    // And to any `extern var` (a Nav) of the same name, such as a freestanding
    // entry's `extern var __bss_start: u8`.
    if (defined.count() != 0 and sb0.navs.count() != 0) {
        const zcu = comp.zcu.?;
        const active = zcu.activate(tid);
        defer active.deactivate();
        const ip = &active.pt.zcu.intern_pool;
        var it = sb0.navs.iterator();
        while (it.next()) |entry| {
            const nsym = entry.value_ptr.ptr(sb0);
            if (nsym.node != .none or nsym.defined) continue;
            if (defined.get(ip.getNav(entry.key_ptr.*).name.toSlice(ip))) |value| {
                nsym.value = value;
                nsym.defined = true;
            }
        }
    }
}

/// Minimal recursive-descent evaluator for the linker-script subset above.
const ScriptEval = struct {
    text: []const u8,
    pos: usize,
    dot: u64,
    base_vaddr: u64,
    content_end: u64,
    /// Whether the pooled emitted content has been placed by a loadable
    /// input-section directive yet.
    content_consumed: bool,
    gpa: std.mem.Allocator,
    defined: *std.hash_map.String(u64),

    fn run(ev: *ScriptEval) !void {
        while (ev.peekToken()) |tok| {
            if (std.mem.eql(u8, tok, "SECTIONS")) {
                _ = ev.nextToken();
                ev.expect("{");
                try ev.parseSectionsBody();
            } else if (std.mem.eql(u8, tok, "ENTRY") or std.mem.eql(u8, tok, "OUTPUT_ARCH") or std.mem.eql(u8, tok, "OUTPUT_FORMAT")) {
                _ = ev.nextToken();
                ev.skipParens();
                _ = ev.consume(";");
            } else if (std.mem.eql(u8, tok, ".")) {
                _ = ev.nextToken();
                try ev.parseDotAssign();
            } else {
                const save = ev.pos;
                const name = ev.nextToken() orelse break;
                if (ev.consume("=") or ev.consume("+=")) {
                    const value = try ev.parseExpr();
                    _ = ev.consume(";");
                    try ev.define(name, value);
                } else {
                    ev.pos = save;
                    _ = ev.nextToken(); // skip one token to make progress
                }
            }
        }
    }

    fn parseSectionsBody(ev: *ScriptEval) !void {
        while (ev.peekToken()) |tok| {
            if (std.mem.eql(u8, tok, "}")) {
                _ = ev.nextToken();
                return;
            }
            if (std.mem.eql(u8, tok, ".")) {
                _ = ev.nextToken();
                try ev.parseDotAssign();
                continue;
            }
            const save = ev.pos;
            const name = ev.nextToken() orelse return;
            if (ev.consume("=")) {
                const value = try ev.parseExpr();
                _ = ev.consume(";");
                try ev.define(name, value);
                continue;
            }
            const noload = std.mem.eql(u8, name, "/DISCARD/") or ev.headerIsNoload();
            if (!ev.skipToColon()) {
                ev.pos = save;
                _ = ev.nextToken();
                continue;
            }
            // Optional pre-brace ALIGN applies to dot before the body.
            while (ev.peekToken()) |a| {
                if (std.mem.eql(u8, a, "ALIGN")) {
                    _ = ev.nextToken();
                    const n = try ev.parseParenExpr();
                    ev.dot = alignForward(ev.dot, n);
                } else if (std.mem.eql(u8, a, "{")) {
                    break;
                } else {
                    _ = ev.nextToken(); // skip AT(...), (NOLOAD) remnants, etc.
                }
            }
            ev.expect("{");
            try ev.parseSectionBody(noload);
        }
    }

    fn parseSectionBody(ev: *ScriptEval, noload: bool) !void {
        while (ev.peekToken()) |tok| {
            if (std.mem.eql(u8, tok, "}")) {
                _ = ev.nextToken();
                return;
            }
            if (std.mem.eql(u8, tok, ".")) {
                _ = ev.nextToken();
                try ev.parseDotAssign();
                continue;
            }
            if (std.mem.eql(u8, tok, "LONG")) {
                _ = ev.nextToken();
                ev.skipParens();
                ev.dot += 4;
                continue;
            }
            if (std.mem.eql(u8, tok, "SHORT")) {
                _ = ev.nextToken();
                ev.skipParens();
                ev.dot += 2;
                continue;
            }
            if (std.mem.eql(u8, tok, "QUAD")) {
                _ = ev.nextToken();
                ev.skipParens();
                ev.dot += 8;
                continue;
            }
            if (std.mem.eql(u8, tok, "BYTE")) {
                _ = ev.nextToken();
                ev.skipParens();
                ev.dot += 1;
                continue;
            }
            if (std.mem.eql(u8, tok, "KEEP") or std.mem.eql(u8, tok, "*")) {
                // An input-section directive. In a loadable section it places
                // the pooled emitted content (once); in NOLOAD it contributes
                // no file bytes (its storage is already counted in the pool).
                _ = ev.nextToken();
                ev.skipParens();
                if (!noload and !ev.content_consumed) {
                    ev.dot = ev.content_end;
                    ev.content_consumed = true;
                }
                continue;
            }
            const save = ev.pos;
            const name = ev.nextToken() orelse return;
            if (ev.consume("=")) {
                const value = try ev.parseExpr();
                _ = ev.consume(";");
                try ev.define(name, value);
            } else {
                ev.pos = save;
                _ = ev.nextToken();
            }
        }
    }

    fn parseDotAssign(ev: *ScriptEval) !void {
        if (ev.consume("=")) {
            ev.dot = try ev.parseExpr();
        } else if (ev.consume("+=")) {
            ev.dot += try ev.parseExpr();
        }
        _ = ev.consume(";");
    }

    fn define(ev: *ScriptEval, name: []const u8, value: u64) !void {
        try ev.defined.put(ev.gpa, name, value);
    }

    // ── Expression parsing: EXPR := TERM (('+'|'-') TERM)* ──
    fn parseExpr(ev: *ScriptEval) (error{OutOfMemory})!u64 {
        var acc = try ev.parseTerm();
        while (ev.peekToken()) |op| {
            if (std.mem.eql(u8, op, "+")) {
                _ = ev.nextToken();
                acc +%= try ev.parseTerm();
            } else if (std.mem.eql(u8, op, "-")) {
                _ = ev.nextToken();
                acc -%= try ev.parseTerm();
            } else break;
        }
        return acc;
    }

    fn parseTerm(ev: *ScriptEval) (error{OutOfMemory})!u64 {
        const tok = ev.nextToken() orelse return 0;
        if (std.mem.eql(u8, tok, ".")) return ev.dot;
        if (std.mem.eql(u8, tok, "ALIGN")) {
            const n = try ev.parseParenExpr();
            return alignForward(ev.dot, n);
        }
        if (std.mem.eql(u8, tok, "(")) {
            const v = try ev.parseExpr();
            _ = ev.consume(")");
            return v;
        }
        if (parseIntLiteral(tok)) |v| return v;
        if (ev.defined.get(tok)) |v| return v;
        return 0;
    }

    fn parseParenExpr(ev: *ScriptEval) (error{OutOfMemory})!u64 {
        ev.expect("(");
        const v = try ev.parseExpr();
        _ = ev.consume(")");
        return v;
    }

    // ── Token helpers ──
    fn headerIsNoload(ev: *ScriptEval) bool {
        const save = ev.pos;
        defer ev.pos = save;
        if (ev.consume("(")) {
            const t = ev.nextToken() orelse return false;
            return std.mem.eql(u8, t, "NOLOAD");
        }
        return false;
    }

    fn skipToColon(ev: *ScriptEval) bool {
        while (ev.peekToken()) |t| {
            if (std.mem.eql(u8, t, ":")) {
                _ = ev.nextToken();
                return true;
            }
            if (std.mem.eql(u8, t, "{") or std.mem.eql(u8, t, "}")) return false;
            _ = ev.nextToken();
        }
        return false;
    }

    fn skipParens(ev: *ScriptEval) void {
        if (!ev.consume("(")) return;
        var depth: usize = 1;
        while (depth > 0) {
            const t = ev.nextToken() orelse return;
            if (std.mem.eql(u8, t, "(")) depth += 1 else if (std.mem.eql(u8, t, ")")) depth -= 1;
        }
    }

    fn expect(ev: *ScriptEval, s: []const u8) void {
        _ = ev.consume(s);
    }

    fn consume(ev: *ScriptEval, s: []const u8) bool {
        const save = ev.pos;
        const t = ev.nextToken() orelse return false;
        if (std.mem.eql(u8, t, s)) return true;
        ev.pos = save;
        return false;
    }

    fn peekToken(ev: *ScriptEval) ?[]const u8 {
        const save = ev.pos;
        defer ev.pos = save;
        return ev.nextToken();
    }

    /// Tokenize: skip whitespace and `/* */` comments; return the next token,
    /// which is either a run of identifier bytes (incl. `.`, `_`, `/`) or a
    /// single punctuation/operator character (with `+=` recognized specially).
    fn nextToken(ev: *ScriptEval) ?[]const u8 {
        const t = ev.text;
        var i = ev.pos;
        while (i < t.len) {
            const c = t[i];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                i += 1;
                continue;
            }
            if (c == '/' and i + 1 < t.len and t[i + 1] == '*') {
                i += 2;
                while (i + 1 < t.len and !(t[i] == '*' and t[i + 1] == '/')) i += 1;
                i = @min(i + 2, t.len);
                continue;
            }
            break;
        }
        if (i >= t.len) {
            ev.pos = i;
            return null;
        }
        const start = i;
        const c = t[i];
        if (c == '+' and i + 1 < t.len and t[i + 1] == '=') {
            ev.pos = i + 2;
            return t[start .. i + 2];
        }
        if (isWordByte(c)) {
            i += 1;
            while (i < t.len and isWordByte(t[i])) i += 1;
            ev.pos = i;
            return t[start..i];
        }
        ev.pos = i + 1;
        return t[start .. i + 1];
    }

    fn isWordByte(c: u8) bool {
        return switch (c) {
            '0'...'9', 'A'...'Z', 'a'...'z', '_', '.', '/' => true,
            else => false,
        };
    }

    fn parseIntLiteral(tok: []const u8) ?u64 {
        if (tok.len == 0) return null;
        if (tok.len > 2 and tok[0] == '0' and (tok[1] == 'x' or tok[1] == 'X')) {
            return std.fmt.parseInt(u64, tok[2..], 16) catch null;
        }
        if (tok[0] >= '0' and tok[0] <= '9') {
            return std.fmt.parseInt(u64, tok, 10) catch null;
        }
        return null;
    }

    fn alignForward(value: u64, alignment: u64) u64 {
        if (alignment == 0) return value;
        return std.mem.alignForward(u64, value, alignment);
    }
};

fn flushInner(sb0: *Sb0, arena: Allocator, tid: Zcu.PerThread.Id) Error!void {
    const comp = sb0.base.comp;
    const diags = &comp.link_diags;

    // 0. Generate any pending lazy-symbol bodies before layout. Extern/global
    //    symbol resolution happens after layout (step 0c) so that referenced
    //    definitions already have their final in-image addresses.
    try sb0.genPendingLazy(tid);

    // 0a. Assemble module-level global-assembly chunks (file-scope `asm(...)`
    //     blocks) into image nodes and register the `.global` symbols they
    //     define, so references like `bl zpmSb0Trap` resolve. Must run before
    //     layout (step 1) so these nodes get vaddrs, and before binding (0c).
    try sb0.assembleGlobalAsm(tid);

    // A fixed-layout SB0K kernel image is loaded at a known physical base with
    // the reset code immediately after the 64-byte header, so its symbols have
    // concrete run-time addresses: `preferred_physical_base + header + offset`.
    // Anchoring `base_vaddr` there makes in-place absolute relocations (adrp /
    // add_abs_lo12 / abs64) resolve to the correct load-time addresses.
    //
    // An SB0X userspace image is ALSO loaded at a fixed virtual base
    // (`SB0X_IMAGE_BASE`): the SB0/Nexus loader maps every process there and
    // applies no load-time relocations. So userspace must be anchored too —
    // otherwise `abs64` relocations (a pointer embedded in initialized data,
    // e.g. the `.ptr` of a `[]const u8` slice that references a string literal)
    // would be written as base-0 offsets and dereference bogus low addresses at
    // run time. PC-relative code relocations (adrp/add/branch) are unaffected by
    // the base, so anchoring is safe for them; only absolute pointers need it.
    // Segment `vaddr_offset`s and `entry_offset` remain image-relative because
    // they are computed as `value - base_vaddr`.
    sb0.base_vaddr = if (sb0.kernel)
        sb0.preferred_physical_base + Sb0Format.SB0K_HEADER_SIZE
    else
        Sb0Format.SB0X_IMAGE_BASE;

    // 1. Assign monotonic vaddrs to every body-bearing symbol (one with an
    //    emitted node). SB0X userspace images use TWO regions so the process
    //    gets correct page permissions and zero-cost BSS:
    //      • RX region (read+execute): entry first, then all code/rodata.
    //      • RW region (read+write): data, then bss (zero-initialized).
    //    The RW region begins on the next page boundary after the RX region so
    //    the loader can map each with distinct permissions. The entry symbol is
    //    placed FIRST so it sits at RX offset 0 (the SB0 ABI/loader expect the
    //    reset/entry vector at the start of the RX segment). Kernel (SB0K)
    //    images stay a single flat blob, so everything goes in one region.
    const split = !sb0.kernel;
    var cursor: u64 = sb0.base_vaddr;

    // A body that is all zero before relocation but holds a relocation site
    // (a pointer, for example) is not zero after it: keep it file-backed.
    {
        const gpa = comp.gpa;
        var reloc_nodes: std.hash_map.Auto(MappedFile.Node.Index, void) = .empty;
        defer reloc_nodes.deinit(gpa);
        for (sb0.relocs.items) |reloc| try reloc_nodes.put(gpa, reloc.node, {});
        for (sb0.syms.items) |*sym| {
            if (sym.kind != .bss) continue;
            const ni = sym.node.unwrap() orelse continue;
            if (reloc_nodes.contains(ni)) sym.kind = .data;
        }
    }
    const entry_si = sb0.entry_sym.unwrap();

    // Pass A — RX region: entry first, then code/rodata (all syms when !split).
    if (entry_si) |esi| {
        const sym = esi.ptr(sb0);
        if (sym.node != .none) {
            cursor = sym.alignment.forward(cursor);
            sym.value = cursor;
            sym.defined = true;
            cursor += sym.size;
        }
    }
    for (sb0.syms.items, 0..) |*sym, i| {
        if (i == 0) continue; // null symbol
        if (sym.node == .none) continue; // extern/unresolved: no body to place
        if (entry_si) |esi| if (@intFromEnum(esi) == i) continue; // placed first
        if (split and !sym.kind.isRx()) continue; // RW syms placed in pass B
        if (sym.tls) continue; // the TLS block is laid out below
        cursor = sym.alignment.forward(cursor);
        sym.value = cursor;
        sym.defined = true;
        cursor += sym.size;
    }
    const rx_size: u64 = cursor - sb0.base_vaddr;

    // Pass B — RW region (SB0X only): initialized data first, then zero-init
    // bss. Anchored at the next page after RX so the two segments never share a
    // page. `rw_data_end` marks the end of file-backed (initialized) RW bytes;
    // everything after it up to `cursor` is bss (mem_size only, no file bytes).
    var rw_vaddr: u64 = 0;
    var rw_data_end: u64 = 0;
    if (split) {
        cursor = Sb0Format.alignForward(sb0.base_vaddr + rx_size, Sb0Format.SB0X_PAGE_SIZE);
        rw_vaddr = cursor;
    }
    // The TLS template: initialized thread-local variables, contiguous, at the
    // start of the RW region (SB0X) or after the code (SB0K). The system copies
    // it to the start of every thread's TLS block, and zero-fills the
    // thread-local `.bss` after it, which takes no image bytes at all. The
    // thread pointer (TPIDR_EL0) holds the block's start; the block's alignment
    // is 16, the most a thread-local variable may ask for.
    var tls_template_size: u64 = 0;
    var tls_bss_size: u64 = 0;
    {
        cursor = Alignment.@"16".forward(cursor);
        sb0.tls_vaddr = cursor;
        for (sb0.syms.items, 0..) |*sym, i| {
            if (i == 0 or !sym.tls or sym.node == .none or sym.kind != .data) continue;
            if (sym.alignment.compare(.gt, .@"16"))
                return diags.fail("threadlocal variable aligned above 16 bytes is not supported on SB0", .{});
            cursor = sym.alignment.forward(cursor);
            sym.value = cursor;
            sym.defined = true;
            cursor += sym.size;
        }
        tls_template_size = cursor - sb0.tls_vaddr;
        var tls_end = cursor;
        for (sb0.syms.items, 0..) |*sym, i| {
            if (i == 0 or !sym.tls or sym.kind != .bss or (sym.node == .none and !sym.zero_fill)) continue;
            if (sym.alignment.compare(.gt, .@"16"))
                return diags.fail("threadlocal variable aligned above 16 bytes is not supported on SB0", .{});
            tls_end = sym.alignment.forward(tls_end);
            sym.value = tls_end;
            sym.defined = true;
            tls_end += sym.size;
        }
        tls_bss_size = tls_end - cursor;
        if (tls_template_size + tls_bss_size >= 1 << 24)
            return diags.fail("SB0 TLS block of {d} bytes exceeds the 16 MiB local-exec range", .{tls_template_size + tls_bss_size});
    }
    if (split) {
        for (sb0.syms.items, 0..) |*sym, i| {
            if (i == 0 or sym.node == .none or sym.kind != .data or sym.tls) continue;
            cursor = sym.alignment.forward(cursor);
            sym.value = cursor;
            sym.defined = true;
            cursor += sym.size;
        }
        rw_data_end = cursor;
        for (sb0.syms.items, 0..) |*sym, i| {
            if (i == 0 or (sym.node == .none and !sym.zero_fill) or sym.kind != .bss or sym.tls) continue;
            cursor = sym.alignment.forward(cursor);
            sym.value = cursor;
            sym.defined = true;
            cursor += sym.size;
        }
    }
    // Total span of the linearised image buffer (RX + gap + RW data + bss),
    // relative to base_vaddr. `applyReloc` and linearization index by
    // `value - base_vaddr`, so the buffer must cover the whole vaddr span.
    const total_code: usize = @intCast(cursor - sb0.base_vaddr);
    const rw_data_size: u64 = if (split and rw_data_end > rw_vaddr) rw_data_end - rw_vaddr else 0;
    const rw_mem_size: u64 = if (split and cursor > rw_vaddr) cursor - rw_vaddr else 0;

    // 1b. Resolve global-assembly label aliases now that their owner nodes have
    //     addresses: each label sits at `owner.value + offset`.
    for (sb0.global_asm_labels.items) |lbl| {
        const owner = lbl.owner.ptr(sb0);
        const alias = lbl.si.ptr(sb0);
        alias.value = owner.value + lbl.offset;
        alias.defined = true;
    }

    // 0b2. Define any linker-script symbols (e.g. `__bss_start`, `__bss_end`,
    //      `__stack_top`) by evaluating the script's location counter against
    //      the just-computed image layout. Boundary symbols a freestanding
    //      entry references (for the boot stack and BSS bounds) become concrete
    //      addresses here, so their adrp/add_abs_lo12/abs64 relocations resolve.
    if (sb0.options.linker_script) |script_path| {
        try sb0.defineLinkerScriptSymbols(arena, script_path, cursor, tid);
    }

    // 0b3. TLS layout symbols, for a freestanding image that sets up its own
    //      thread pointer (an SB0K kernel; SB0X images get the header fields):
    //      `__sb0_tls_start` is the template's address, and the addresses of
    //      `__sb0_tls_template_size` and `__sb0_tls_bss_size` are those sizes.
    try sb0.defineSyntheticSymbols(tid, &.{
        .{ "__sb0_tls_start", sb0.tls_vaddr },
        .{ "__sb0_tls_template_size", tls_template_size },
        .{ "__sb0_tls_bss_size", tls_bss_size },
    });

    // 0c. Now that definitions have final addresses, bind each referenced
    //     global/extern symbol (which has no body node of its own) to an
    //     in-image definition of the same name. A global left unresolved is a
    //     hard error: a self-contained SB0 image cannot reference it.
    for (sb0.globals.keys(), sb0.globals.values()) |name, gsi| {
        const gsym = gsi.ptr(sb0);
        if (gsym.node != .none) continue; // this global is itself a definition
        if (gsym.defined) continue; // already defined by the linker script
        // Prefer the exact exported-alias mapping (handles a definition exported
        // under several names), then fall back to an extern-name scan.
        if (sb0.export_defs.get(name)) |def_si| {
            const def = def_si.ptr(sb0);
            // A definition carries a body node, or (for a global-assembly label
            // alias) is defined-by-value at an owner node's offset.
            if (def.node != .none or def.defined) {
                gsym.value = def.value;
                gsym.defined = true;
                continue;
            }
        }
        if (sb0.findDefinedByName(name)) |def_val| {
            gsym.value = def_val;
            gsym.defined = true;
        } else {
            diags.addError("undefined SB0 symbol: {s}", .{name});
        }
    }

    // 0d. Bind undefined *nav* references to an exported definition of the same
    //     name. A backend-synthesized runtime libcall (e.g. `memcpy`/`memset`/
    //     `memmove` emitted for aggregate ops) references the runtime function
    //     by its Nav, which is distinct from the Nav that actually carries the
    //     body (e.g. `compiler_rt.memcpy.memcpySmall`, exported under the name
    //     "memcpy"). Resolve such a reference through `export_defs`, keyed by
    //     the referenced Nav's name.
    if (sb0.export_defs.count() != 0) {
        const zcu = comp.zcu.?;
        const active = zcu.activate(tid);
        defer active.deactivate();
        const ip = &active.pt.zcu.intern_pool;
        var it = sb0.navs.iterator();
        while (it.next()) |entry| {
            const nsi = entry.value_ptr.*;
            const nsym = nsi.ptr(sb0);
            if (nsym.node != .none or nsym.defined) continue;
            const nav_name = ip.getNav(entry.key_ptr.*).name.toSlice(ip);
            if (sb0.export_defs.get(nav_name)) |def_si| {
                const def = def_si.ptr(sb0);
                // Body-bearing definition, or a global-assembly label alias
                // defined-by-value at its owner node's offset.
                if (def.node != .none or def.defined) {
                    nsym.value = def.value;
                    nsym.defined = true;
                    continue;
                }
            }

        }
    }

    if (total_code == 0) {
        // Nothing to emit: produce an empty output rather than an invalid image.
        return sb0.writeImage(arena, &.{}, 0, .{});
    }

    // 0e. Every referenced symbol must be defined: a reference left unbound
    //     would otherwise be relocated against address 0 (`bl 0`).
    {
        var undefined_count: usize = 0;
        var reported: std.hash_map.Auto(SymIndex, void) = .empty;
        defer reported.deinit(comp.gpa);
        for (sb0.relocs.items) |reloc| {
            const target = reloc.target.ptrConst(sb0);
            if (target.defined or target.node != .none) continue;
            if ((try reported.getOrPut(comp.gpa, reloc.target)).found_existing) continue;
            undefined_count += 1;
            if (target.extern_name) |_| {
                // A named global: step 0c reported it.
            } else if (sb0.navOfSymbol(reloc.target)) |nav_index| {
                const zcu = comp.zcu.?;
                const active = zcu.activate(tid);
                defer active.deactivate();
                const ip = &active.pt.zcu.intern_pool;
                diags.addError("undefined SB0 symbol: {s}", .{ip.getNav(nav_index).name.toSlice(ip)});
            } else {
                diags.addError("undefined SB0 symbol #{d}", .{@intFromEnum(reloc.target)});
            }
        }
        if (undefined_count != 0) return error.AlreadyReported;
    }

    // 0f. An SB0X executable starts at the symbol `-fentry=` names, else an
    //     exported `_start` (or `sb0_entry`); any may be a global-assembly
    //     label. Without one the header's entry offset would point at
    //     whichever function happened to be first.
    const entry_name: ?[]const u8 = switch (sb0.options.entry) {
        .named => |name| name,
        else => null,
    };
    const explicit_entry: ?SymIndex = if (entry_name) |name|
        sb0.export_defs.get(name)
    else
        sb0.export_defs.get("_start") orelse sb0.export_defs.get("sb0_entry");
    if (!sb0.kernel and comp.config.output_mode == .Exe and sb0.options.entry != .disabled) {
        const esi = explicit_entry orelse if (entry_name) |name|
            return diags.fail("SB0X entry point `{s}` (-fentry) is not exported", .{name})
        else
            return diags.fail("SB0X executable has no entry point: export `_start` (or `sb0_entry`)", .{});
        if (!esi.ptrConst(sb0).defined)
            return diags.fail("SB0X entry point `{s}` is not defined", .{entry_name orelse "_start"});
    }

    // 2. Gather the linearised code image from the body-bearing nodes. Only the
    //    file-backed span is materialised: an SB0X image's zero-fill (`.bss`)
    //    tail is memory size only, so it needs no bytes here.
    const file_span: usize = if (split)
        @intCast(@max(rw_data_end, rw_vaddr, sb0.base_vaddr + rx_size) - sb0.base_vaddr)
    else
        total_code;
    const image = try arena.alloc(u8, @min(file_span, total_code));
    @memset(image, 0);
    for (sb0.syms.items, 0..) |*sym, i| {
        if (i == 0 or sym.node == .none) continue;
        if (split and sym.kind == .bss) continue; // zero, and beyond the file-backed span
        if (sym.tls and sym.kind == .bss) continue; // in each thread's TLS block only
        const ni = sym.node.unwrap().?;
        const bytes = ni.sliceConst(&sb0.mf);
        const off: usize = @intCast(sym.value - sb0.base_vaddr);
        const n: usize = @intCast(sym.size);
        @memcpy(image[off..][0..n], bytes[0..n]);
    }

    // 3. Apply relocations in-place against the linearised image.
    var node_vaddrs: std.hash_map.Auto(MappedFile.Node.Index, u64) = .empty;
    defer node_vaddrs.deinit(comp.gpa);
    for (sb0.syms.items, 0..) |*sym, i| {
        if (i == 0 or !sym.defined) continue;
        const ni = sym.node.unwrap() orelse continue;
        const gop = try node_vaddrs.getOrPut(comp.gpa, ni);
        if (!gop.found_existing) gop.value_ptr.* = sym.value;
    }
    for (sb0.relocs.items) |reloc| {
        const site_vaddr = node_vaddrs.get(reloc.node) orelse sb0.nodeVAddr(reloc.node);
        try sb0.applyReloc(image, reloc, site_vaddr + reloc.offset, diags);
    }

    // 4. Resolve the entry offset within the segment.
    const entry_offset: u64 = if (explicit_entry) |esi|
        esi.ptr(sb0).value - sb0.base_vaddr
    else if (sb0.entry_sym.unwrap()) |esi|
        esi.ptr(sb0).value - sb0.base_vaddr
    else
        0;

    try sb0.writeImage(arena, image, entry_offset, .{
        .split = split,
        .rx_size = rx_size,
        .rw_vaddr = if (split) rw_vaddr - sb0.base_vaddr else 0,
        .rw_file_size = rw_data_size,
        .rw_mem_size = rw_mem_size,
        .tls_offset = sb0.tls_vaddr - sb0.base_vaddr,
        .tls_template_size = tls_template_size,
        .tls_bss_size = tls_bss_size,
    });

    // Optional: emit a textual assembly listing (`-femit-asm`). The listing is
    // rendered from the fully-relocated linearised image so it reflects the exact
    // bytes that will execute, with one label per defined symbol.
    if (comp.emit_asm) |raw| {
        sb0.emitAsmListing(arena, tid, raw, image) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return diags.fail("failed to write asm listing: {t}", .{err}),
        };
    }
}

/// Render `-femit-asm` output: for each defined symbol, a label line followed by
/// its instructions disassembled from the relocated image (4 bytes each).
fn emitAsmListing(
    sb0: *Sb0,
    arena: Allocator,
    tid: Zcu.PerThread.Id,
    raw_path: []const u8,
    image: []const u8,
) !void {
    const comp = sb0.base.comp;
    const io = comp.io;
    const gpa = comp.gpa;

    // Resolve NAV symbol names for readable labels.
    const zcu = comp.zcu.?;
    const active = zcu.activate(tid);
    defer active.deactivate();
    const ip = &active.pt.zcu.intern_pool;

    // Reverse map: symbol index -> NAV.
    var sym_nav: std.hash_map.Auto(u32, InternPool.Nav.Index) = .empty;
    defer sym_nav.deinit(gpa);
    {
        var it = sb0.navs.iterator();
        while (it.next()) |entry| {
            try sym_nav.put(gpa, @intFromEnum(entry.value_ptr.*), entry.key_ptr.*);
        }
    }

    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;

    try w.print("// aarch64-sb0 assembly listing (base_vaddr=0x{x})\n", .{sb0.base_vaddr});

    // Emit symbols in address order for a readable listing.
    const Entry = struct { si: usize, value: u64 };
    var order = std.ArrayList(Entry).empty;
    defer order.deinit(gpa);
    for (sb0.syms.items, 0..) |*sym, i| {
        if (i == 0 or sym.node == .none or !sym.defined) continue;
        try order.append(gpa, .{ .si = i, .value = sym.value });
    }
    std.mem.sort(Entry, order.items, {}, struct {
        fn lt(_: void, a: Entry, b: Entry) bool {
            return a.value < b.value;
        }
    }.lt);

    for (order.items) |e| {
        const sym = &sb0.syms.items[e.si];
        const off: usize = @intCast(sym.value - sb0.base_vaddr);
        const n: usize = @intCast(sym.size);
        if (off + n > image.len) continue;

        // Label: extern name, else NAV fqn, else a synthesized local name.
        if (sym.extern_name) |name| {
            try w.print("\n{s}: // 0x{x}, {d} bytes\n", .{ name, sym.value, n });
        } else if (sym_nav.get(@intCast(e.si))) |nav_index| {
            try w.print("\n{f}: // 0x{x}, {d} bytes\n", .{ ip.getNav(nav_index).fqn.fmt(ip), sym.value, n });
        } else {
            try w.print("\nsym{d}: // 0x{x}, {d} bytes\n", .{ e.si, sym.value, n });
        }

        var p: usize = 0;
        while (p + 4 <= n) : (p += 4) {
            const chunk = image[off + p ..][0..4];
            if (sym.kind != .code) {
                try w.print("    0x{x:0>8}:  .word 0x{x:0>8}\n", .{ sym.value + p, std.mem.readInt(u32, chunk, .little) });
                continue;
            }
            const inst = aarch64.encoding.Instruction.read(chunk);
            const word = std.mem.readInt(u32, chunk, .little);
            try w.print("    0x{x:0>8}:  {x:0>8}  {f}\n", .{ sym.value + p, word, inst });
        }
    }

    const path = try comp.resolveEmitPathFlush(arena, .artifact, raw_path);
    const text = aw.written();
    const file = try path.root_dir.handle.createFile(io, path.sub_path, .{ .truncate = true });
    defer file.close(io);
    try file.writePositionalAll(io, text, 0);
}

fn applyReloc(sb0: *Sb0, image: []u8, reloc: Reloc, site_vaddr: u64, diags: anytype) Error!void {
    const target_sym = reloc.target.ptrConst(sb0);
    const site_off: usize = @intCast(site_vaddr - sb0.base_vaddr);
    if (site_off + 4 > image.len and reloc.kind != .abs64) return;
    const target_vaddr: i64 = @as(i64, @intCast(target_sym.value)) + reloc.addend;

    switch (reloc.kind) {
        .branch26 => {
            const disp = target_vaddr - @as(i64, @intCast(site_vaddr));
            const disp28 = std.math.cast(i28, disp) orelse {
                sb0.overflow(diags, reloc, site_vaddr, target_vaddr);
                return;
            };
            aarch64.writeBranchImm(disp28, image[site_off..][0..4]);
        },
        .adr_prel_pg_hi21 => {
            const pages = aarch64.calcNumberOfPages(@intCast(site_vaddr), target_vaddr) catch {
                sb0.overflow(diags, reloc, site_vaddr, target_vaddr);
                return;
            };
            aarch64.writeAdrInst(pages, image[site_off..][0..4]);
        },
        .adr_prel_lo21 => {
            const distance = std.math.cast(i21, target_vaddr - @as(i64, @intCast(site_vaddr))) orelse {
                sb0.overflow(diags, reloc, site_vaddr, target_vaddr);
                return;
            };
            aarch64.writeAdrInst(distance, image[site_off..][0..4]);
        },
        .add_abs_lo12 => {
            aarch64.writeAddImmInst(@truncate(@as(u64, @bitCast(target_vaddr))), image[site_off..][0..4]);
        },
        .got_ldr_lo12 => {
            const lo12: u32 = @as(u12, @truncate(@as(u64, @bitCast(target_vaddr))));
            const ldr = std.mem.readInt(u32, image[site_off..][0..4], .little);
            // LDR (unsigned offset, 64-bit) is 0xf9400000 | imm12 << 10 | Rn << 5 | Rt.
            if (ldr & 0xffc00000 != 0xf9400000) {
                sb0.overflow(diags, reloc, site_vaddr, target_vaddr);
                return;
            }
            // ADD (immediate, 64-bit) is 0x91000000 | imm12 << 10 | Rn << 5 | Rd.
            const add: u32 = 0x91000000 | (lo12 << 10) | (ldr & 0x3ff);
            std.mem.writeInt(u32, image[site_off..][0..4], add, .little);
        },
        .ldst_abs_lo12 => {
            const lo12: u12 = @truncate(@as(u64, @bitCast(target_vaddr)));
            const scaled: u12 = @intCast(lo12 >> reloc.ldst_size_log2);
            aarch64.writeLoadStoreRegInst(scaled, image[site_off..][0..4]);
        },
        .abs64 => {
            if (site_off + 8 > image.len) return;
            Sb0Format.writeU64LE(image[site_off..][0..8], @bitCast(target_vaddr));
        },
        .tprel_hi12, .tprel_lo12 => {
            if (!target_sym.tls) {
                sb0.overflow(diags, reloc, site_vaddr, target_vaddr);
                return;
            }
            const offset: u64 = @bitCast(target_vaddr - @as(i64, @intCast(sb0.tls_vaddr)));
            if (offset >= 1 << 24) {
                sb0.overflow(diags, reloc, site_vaddr, target_vaddr);
                return;
            }
            aarch64.writeAddImmInst(@truncate(if (reloc.kind == .tprel_hi12) offset >> 12 else offset), image[site_off..][0..4]);
        },
    }
}

/// Define link-time constants by name, for referenced globals and `extern var`s
/// that nothing else defines (as linker-script symbols are).
fn defineSyntheticSymbols(sb0: *Sb0, tid: Zcu.PerThread.Id, symbols: []const struct { []const u8, u64 }) !void {
    for (sb0.globals.keys(), sb0.globals.values()) |name, gsi| {
        const gsym = gsi.ptr(sb0);
        if (gsym.node != .none or gsym.defined) continue;
        for (symbols) |symbol| if (std.mem.eql(u8, name, symbol[0])) {
            gsym.value = symbol[1];
            gsym.defined = true;
        };
    }
    if (sb0.navs.count() == 0) return;
    const zcu = sb0.base.comp.zcu orelse return;
    const active = zcu.activate(tid);
    defer active.deactivate();
    const ip = &active.pt.zcu.intern_pool;
    var it = sb0.navs.iterator();
    while (it.next()) |entry| {
        const nsym = entry.value_ptr.ptr(sb0);
        if (nsym.node != .none or nsym.defined) continue;
        const name = ip.getNav(entry.key_ptr.*).name.toSlice(ip);
        for (symbols) |symbol| if (std.mem.eql(u8, name, symbol[0])) {
            nsym.value = symbol[1];
            nsym.defined = true;
        };
    }
}

fn overflow(sb0: *Sb0, diags: anytype, reloc: Reloc, site_vaddr: u64, target_vaddr: i64) void {
    const target = reloc.target.ptrConst(sb0);
    const name = target.extern_name orelse "<local>";
    diags.addError("SB0 relocation overflow: {t} to '{s}' (target=0x{x} defined={} site=0x{x})", .{
        reloc.kind, name, @as(u64, @bitCast(target_vaddr)), target.defined, site_vaddr,
    });
}

/// Virtual address of a node = base_vaddr + node file offset within the text
/// region. During flush every defined symbol node has an assigned value, so we
/// prefer that; nodes without a symbol fall back to their mapped offset.
fn navOfSymbol(sb0: *Sb0, si: SymIndex) ?InternPool.Nav.Index {
    var it = sb0.navs.iterator();
    while (it.next()) |entry| if (entry.value_ptr.* == si) return entry.key_ptr.*;
    return null;
}

fn nodeVAddr(sb0: *Sb0, ni: MappedFile.Node.Index) u64 {
    for (sb0.syms.items, 0..) |*sym, i| {
        if (i == 0 or !sym.defined) continue;
        if (sym.node == ni.toOptional()) return sym.value;
    }
    const off = ni.fileLocation(&sb0.mf, false).offset;
    return sb0.base_vaddr + off;
}

/// Write the final SB0 container to the output file, replacing the incremental
/// mapped-file content.
///
/// Two container kinds share this bounded, self-hosted emitter (never a foreign
/// intermediate), selected by `sb0.kernel`:
///
///   * SB0X (userspace): a 64-byte SB0X header, one 40-byte RX segment
///     descriptor, then the payload. `entry_offset` is relative to the segment.
///   * SB0K (kernel/bootable): a fixed 64-byte SB0K header immediately followed
///     by the reset/entry code (which the linker placed first, so the entry is
///     at image offset `SB0K_HEADER_SIZE`). There is no segment table; the whole
///     file is the load image. `entry_offset`/`total_image_bytes` are absolute.
/// Describes the two-region layout of an SB0X image so `writeImage` can emit a
/// read-execute segment and a read-write segment. All offsets are relative to
/// the start of the linearised `code` buffer (i.e. relative to base_vaddr).
const SplitLayout = struct {
    /// When false (or for kernel images) `writeImage` emits the legacy single
    /// RX segment covering the whole buffer.
    split: bool = false,
    /// Byte length of the RX region (code + rodata), unpadded.
    rx_size: u64 = 0,
    /// Offset of the RW region within `code` (page-aligned after RX).
    rw_vaddr: u64 = 0,
    /// File-backed (initialized) RW bytes = `.data`. The bss tail beyond this
    /// is mem-only and never written to the file.
    rw_file_size: u64 = 0,
    /// Total RW memory size (data + bss), unpadded.
    rw_mem_size: u64 = 0,
    /// Offset of the TLS template within `code`, and the TLS block's parts.
    tls_offset: u64 = 0,
    tls_template_size: u64 = 0,
    tls_bss_size: u64 = 0,
};

fn writeImage(sb0: *Sb0, arena: Allocator, code: []const u8, entry_offset: u64, layout: SplitLayout) Error!void {
    const comp = sb0.base.comp;
    const io = comp.io;
    const diags = &comp.link_diags;

    const out = if (sb0.kernel) out: {
        const header = Sb0Format.SB0K_HEADER_SIZE;
        const total = header + code.len;
        const out = try arena.alloc(u8, total);
        // The reset/entry code sits immediately after the header. The entry
        // symbol is placed first during flush, so its in-code offset is 0 and
        // the absolute entry offset is exactly the header size.
        _ = Sb0Format.encodeKernelHeader(out, .{
            .entry_offset = header + entry_offset,
            .total_image_bytes = @intCast(total),
            .preferred_physical_base = sb0.preferred_physical_base,
        });
        if (code.len != 0) @memcpy(out[header..][0..code.len], code);
        break :out out;
    } else if (layout.split and layout.rw_mem_size != 0) out: {
        // Two-segment SB0X: RX (code+rodata) then RW (data+bss). The RW segment
        // stores only its initialized (.data) bytes on disk; its bss tail is
        // mem_size-only, so a large zero buffer costs no file bytes.
        const page = Sb0Format.SB0X_PAGE_SIZE;
        const meta = Sb0Format.payloadOffset(2);
        const rx_file: usize = @intCast(layout.rx_size);
        const rw_file: usize = @intCast(layout.rw_file_size);
        const rx_mem = Sb0Format.alignForward(layout.rx_size, page);
        const rw_mem = Sb0Format.alignForward(layout.rw_mem_size, page);
        // On-disk: [meta][rx bytes][rw data bytes]. Segment file_offsets are
        // page-independent (the loader copies file_size bytes to vaddr_offset).
        const rx_file_off = meta;
        const rw_file_off = meta + rx_file;
        const total = rw_file_off + rw_file;
        const out = try arena.alloc(u8, total);
        _ = Sb0Format.encodeHeader(out, .{
            .entry_offset = entry_offset,
            .segment_count = 2,
            .image_size = layout.rw_vaddr + rw_mem,
            .stack_size = sb0.base.stack_size,
            // A file offset: the template lies in the RW segment's file bytes.
            .tls_template_offset = if (layout.tls_template_size == 0)
                0
            else
                @intCast(rw_file_off + (layout.tls_offset - layout.rw_vaddr)),
            .tls_template_size = @intCast(layout.tls_template_size),
            .tls_bss_size = @intCast(layout.tls_bss_size),
        });
        _ = Sb0Format.encodeSegment(out[Sb0Format.SB0X_HEADER_SIZE..], .{
            .file_offset = @intCast(rx_file_off),
            .vaddr_offset = 0,
            .file_size = layout.rx_size,
            .mem_size = rx_mem,
            .flags = Sb0Format.SEG_RX,
        });
        _ = Sb0Format.encodeSegment(out[Sb0Format.SB0X_HEADER_SIZE + Sb0Format.SB0X_SEGMENT_SIZE ..], .{
            .file_offset = @intCast(rw_file_off),
            .vaddr_offset = layout.rw_vaddr,
            .file_size = layout.rw_file_size,
            .mem_size = rw_mem,
            .flags = Sb0Format.SEG_RW,
        });
        // RX bytes are the first rx_file bytes of the linearised buffer; the RW
        // data bytes are at rw_vaddr..rw_vaddr+rw_file (the page gap and bss
        // tail in `code` are not written to the file).
        if (rx_file != 0) @memcpy(out[rx_file_off..][0..rx_file], code[0..rx_file]);
        if (rw_file != 0) {
            const rw_src: usize = @intCast(layout.rw_vaddr);
            @memcpy(out[rw_file_off..][0..rw_file], code[rw_src..][0..rw_file]);
        }
        break :out out;
    } else out: {
        // Single RX segment: code-only image (no writable data), or a non-split
        // build. The whole buffer is the RX segment.
        const total = Sb0Format.payloadOffset(1) + code.len;
        const out = try arena.alloc(u8, total);
        _ = Sb0Format.encodeHeader(out, .{
            .entry_offset = entry_offset,
            .segment_count = 1,
            .image_size = Sb0Format.alignForward(@intCast(total), Sb0Format.SB0X_PAGE_SIZE),
            .stack_size = sb0.base.stack_size,
            // Only thread-local `.bss` can be here: initialized data makes an RW segment.
            .tls_bss_size = @intCast(layout.tls_bss_size),
        });
        const meta = Sb0Format.payloadOffset(1);
        _ = Sb0Format.encodeSegment(out[Sb0Format.SB0X_HEADER_SIZE..], .{
            .file_offset = @intCast(meta),
            .vaddr_offset = 0,
            .file_size = @intCast(code.len),
            .mem_size = Sb0Format.alignForward(@intCast(code.len), Sb0Format.SB0X_PAGE_SIZE),
            .flags = Sb0Format.SEG_RX,
        });
        if (code.len != 0) @memcpy(out[meta..][0..code.len], code);
        break :out out;
    };

    // The MappedFile keeps the output memory-mapped for incremental writes.
    // Release the mapping before rewriting the file as the final flat SB0
    // container, otherwise resizing the still-mapped file fails (e.g. Windows
    // returns AccessDenied when truncating a mapped file).
    sb0.mf.unmap();

    const file = sb0.base.file.?;
    file.setLength(io, out.len) catch |err|
        return diags.fail("failed to set SB0 image length: {t}", .{err});
    file.writePositionalAll(io, out, 0) catch |err|
        return diags.fail("failed to write SB0 image: {t}", .{err});
}

// ── No-op / trivial hooks required by link.File ──

pub fn prelink(sb0: *Sb0, prog_node: std.Progress.Node) link.Error!void {
    _ = sb0;
    _ = prog_node;
}

pub fn updateLineNumber(sb0: *Sb0, pt: Zcu.PerThread, ti_id: InternPool.TrackedInst.Index, line: u32) link.Error!void {
    _ = sb0;
    _ = pt;
    _ = ti_id;
    _ = line;
}

pub fn loadInput(sb0: *Sb0, input: link.Input) anyerror!void {
    _ = sb0;
    _ = input;
}
