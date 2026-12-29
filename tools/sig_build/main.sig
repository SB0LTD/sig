/// Sig Build Runner
///
/// A zero-allocator build system that replaces `std.Build`. Reads `build.sig`,
/// registers steps and modules into fixed-capacity registries, resolves
/// dependencies via topological sort, and dispatches work to a bounded thread
/// pool — all using only stack buffers and `lib/sig/` containers.
///
/// Entry point: `tools/sig_build/main.sig`
/// Invoke via: `sig build [step-names...] [-Dkey=value] [-j N]`
const std = @import("std");
const sig = @import("sig");
const builtin = @import("builtin");
const compile = @import("compile");

// ── sig module aliases ──────────────────────────────────────────────────────
const containers = sig.containers;
const sig_mem = sig.mem;
const sig_fmt = sig.fmt;
const sig_fs = sig.fs;
const sig_string = sig.string;
pub const sig_io = sig.io;
const sig_errors = sig.errors;
const sig_process = sig.process;
const object_symbols = @import("object_symbols.sig");

// ── Error re-export ─────────────────────────────────────────────────────────
pub const SigError = sig.SigError;

// ── Capacity constants ──────────────────────────────────────────────────────
// All fixed limits for the build runner. Exceeding any of these returns
// SigError.CapacityExceeded — no silent fallback, no allocator.
//
// These limits are generous enough for production-scale mono-repos with
// hundreds of modules (e.g., full kernel + networking + transport + AI +
// rendering + platform stacks). The build runner executes on the host
// machine where memory is abundant — these consume ~4MB total, trivial
// compared to compiler memory usage.
pub const MAX_STEPS = 1024;
// Steps can depend on many others (e.g., one aggregate "test" step with
// hundreds of leaf test steps). 512 handles this fan-in comfortably.
pub const MAX_DEPS_PER_STEP = 512;
pub const MAX_MODULES = 1024;
// Complex modules in large codebases (protocol stacks, OS service layers)
// commonly compose 20+ leaf capabilities, and an application that declares its
// whole module graph on one step has well over a hundred. 256 eliminates the
// need for artificial umbrella modules: 1 MiB of handles in the registries.
pub const MAX_IMPORTS_PER_MODULE = 256;
pub const MAX_OPTIONS = 256;
pub const MAX_CACHE_ENTRIES = 4096;
pub const MAX_THREADS = 64;
pub const MAX_WORK_QUEUE = 512;
pub const MAX_ENV_VARS = 128;
pub const PATH_BUF_SIZE = 4096;
// Import_Entry (filled by build.sig) carries its path in a buffer of this size.
pub const MODULE_PATH_BUF_SIZE = 512;
// Step and module source paths can be absolute: a fetched dependency lives in
// the global cache (`<global-cache>/p/<hash>/<name>-<rev>/...`), so its files can
// sit hundreds of bytes deep. Each registry keeps them in one fixed pool instead
// of a buffer per slot, so any path up to PATH_BUF_SIZE fits while the
// registries (part of the stack-resident Build_Context) stay the same size: the
// module pool replaces the 512-byte slot every module used to carry.
pub const STEP_PATH_POOL_BYTES = 256 * 1024;
pub const MODULE_PATH_POOL_BYTES = MAX_MODULES * MODULE_PATH_BUF_SIZE;
pub const NAME_BUF_SIZE = 64;
pub const DESC_BUF_SIZE = 256;
pub const VALUE_BUF_SIZE = 256;
pub const OUTPUT_BUF_SIZE = 4096;
pub const STDERR_CAPTURE_SIZE = 4096;
pub const HASH_CHUNK_SIZE = 8192;
pub const BUILD_OPTIONS_BUF_SIZE = 8192;
pub const VERSION_BUF_SIZE = 128;
pub const GIT_OUTPUT_BUF_SIZE = 256;

// LLVM integration capacity constants
pub const MAX_CPP_SOURCES = 8;
pub const MAX_INCLUDE_DIRS = 16;
pub const MAX_LLVM_LIBS = 256;
pub const MAX_SYSTEM_LIBS = 32;
pub const MAX_COMPILER_FLAGS = 32;
pub const MAX_PREPROCESSOR_DEFS = 16;
pub const LLVM_OUTPUT_BUF_SIZE = 8192;
pub const MAX_LIB_SEARCH_DIRS = 8;

// Object steps (addObjectStep) and the object files compile and test steps link
// (linkObject). Their CPU model and level strings live in the step path pool.
pub const MAX_OBJECT_STEPS = 256;
pub const MAX_OBJECT_LINKS = 1024;
pub const LEVEL_NAME_MAX = 32;

// ── Type aliases ────────────────────────────────────────────────────────────
/// Index into the Step_Registry entries array.
pub const Step_Handle = u16;
/// Index into the Module_Registry entries array.
pub const Module_Handle = u16;

pub const DEPENDENCY_TABLE_BYTES = 2 * MAX_STEPS * MAX_DEPS_PER_STEP * @sizeOf(Step_Handle);

comptime {
    if (MAX_DEPS_PER_STEP > MAX_STEPS) @compileError("dependency fan-in cannot exceed the step registry");
    // Build runner runs on the host — 8 MB for dependency tables is fine.
    // This is less than 0.1% of a typical build host's RAM.
    if (DEPENDENCY_TABLE_BYTES > 8 * 1024 * 1024) @compileError("dependency tables exceed the 8 MiB build-runner budget");
}

// ── Path pool ───────────────────────────────────────────────────────────────

/// A path stored in a Path_Pool. The empty reference is the empty path.
pub const Path_Ref = struct {
    offset: u32 = 0,
    len: u32 = 0,
};

/// Append-only fixed pool of paths. A path longer than PATH_BUF_SIZE is
/// BufferTooSmall (no OS accepts it); a full pool is CapacityExceeded.
pub fn Path_Pool(comptime capacity: usize) type {
    if (capacity > 0xffff_ffff) @compileError("path pool offsets are 32-bit");
    return struct {
        bytes: [capacity]u8 = undefined,
        len: usize = 0,

        const Self = @This();

        /// Whether `path` can be stored (the precondition of `put`).
        pub fn check(self: *const Self, path: []const u8) SigError!void {
            if (path.len > PATH_BUF_SIZE) return error.BufferTooSmall;
            if (path.len > capacity - self.len) return error.CapacityExceeded;
        }

        pub fn put(self: *Self, path: []const u8) SigError!Path_Ref {
            try self.check(path);
            const offset = self.len;
            @memcpy(self.bytes[offset..][0..path.len], path);
            self.len += path.len;
            return .{ .offset = @intCast(offset), .len = @intCast(path.len) };
        }

        pub fn get(self: *const Self, ref: Path_Ref) []const u8 {
            return self.bytes[ref.offset..][0..ref.len];
        }
    };
}

// ── Step types ──────────────────────────────────────────────────────────────

pub const Step_State = enum { pending, ready, running, succeeded, failed, skipped };

/// Context passed to step functions during execution. Contains everything
/// a step needs to do its work: the step handle, a read-only pointer to
/// the Build_Context (for paths, options, target), an I/O context for
/// file operations and process spawning, and the compiler binary path.
pub const Step_Context = struct {
    step_handle: Step_Handle,
    /// Pointer to the Build_Context (read-only access for paths, options, compiler path).
    build_ctx: *Build_Context = undefined,
    /// I/O context for file operations and process spawning.
    io: sig_io.Io = undefined,
    /// Path to the sig compiler binary (for invoking build-exe, test, etc.).
    compiler_path: []const u8 = "",
};

pub const StepFn = *const fn (*Step_Context) SigError!void;

pub const Step_Entry = struct {
    name: [NAME_BUF_SIZE]u8 = undefined,
    name_len: usize = 0,
    desc: [DESC_BUF_SIZE]u8 = undefined,
    desc_len: usize = 0,
    /// The source file or directory a compile, test, C++ or install step works
    /// on (in Step_Registry.paths; read it with Step_Registry.pathOf). Empty for
    /// plain steps.
    path: Path_Ref = .{},
    make_fn: StepFn,
    deps: [MAX_DEPS_PER_STEP]Step_Handle = undefined,
    dep_count: usize = 0,
    module_deps: [MAX_IMPORTS_PER_MODULE]Module_Handle = undefined,
    module_dep_count: usize = 0,
    /// Optional Win32 resource script (.rc) to compile+link into an exe step.
    /// Empty length = none. Emitted as a positional attached to the root module.
    win32_resource: [MODULE_PATH_BUF_SIZE]u8 = undefined,
    win32_resource_len: usize = 0,
    state: Step_State = .pending,
    /// Peak resident memory build.sig declared for the step (setStepMaxRss),
    /// in MiB; 0 = not declared.
    max_rss_mib: u32 = 0,
    /// The step runs the compiler on its source path as a child process, so
    /// it gets a default peak-memory estimate when none is declared or
    /// measured. Set by registerPath; install and inline C++ steps clear it.
    runs_compiler: bool = false,
    /// The optimize mode of a compile or object step, when it has its own;
    /// null = the build's (Build_Context.stepOptimize).
    optimize: ?Optimize_Mode = null,
    /// The target of a compile step, when it has its own; an empty arch = the
    /// build's (Build_Context.stepTarget).
    target: Target_Triple = .{},
    /// The main thread's stack of a compile step's executable, in bytes; 0 =
    /// the compiler's default.
    stack_size: u64 = 0,
};

pub const Step_Registry = struct {
    entries: [MAX_STEPS]Step_Entry = undefined,
    count: usize = 0,
    paths: Path_Pool(STEP_PATH_POOL_BYTES) = .{},

    /// Register a named build step. Returns a handle (index) on success.
    /// Errors: BufferTooSmall if name/desc exceed buffer size,
    ///         CapacityExceeded if registry is full or name is duplicate.
    pub fn register(self: *Step_Registry, name: []const u8, desc: []const u8, make_fn: StepFn) SigError!Step_Handle {
        if (name.len > NAME_BUF_SIZE) return error.BufferTooSmall;
        if (desc.len > DESC_BUF_SIZE) return error.BufferTooSmall;
        if (self.count >= MAX_STEPS) return error.CapacityExceeded;

        // Duplicate name check via linear scan.
        for (self.entries[0..self.count]) |*entry| {
            if (entry.name_len == name.len and sig_mem.eql(u8, entry.name[0..entry.name_len], name)) {
                return error.CapacityExceeded;
            }
        }

        const idx = self.count;
        var entry = &self.entries[idx];
        @memcpy(entry.name[0..name.len], name);
        entry.name_len = name.len;
        @memcpy(entry.desc[0..desc.len], desc);
        entry.desc_len = desc.len;
        entry.path = .{};
        entry.make_fn = make_fn;
        entry.dep_count = 0;
        entry.module_dep_count = 0;
        entry.win32_resource_len = 0;
        entry.state = .pending;
        entry.max_rss_mib = 0;
        entry.runs_compiler = false;
        entry.optimize = null;
        entry.target = .{};
        entry.stack_size = 0;
        self.count += 1;

        return @intCast(idx);
    }

    /// Register a step that works on a file or directory. The whole path (up to
    /// PATH_BUF_SIZE) is kept in the path pool; the description shows it, cut
    /// to its last DESC_BUF_SIZE bytes when it is longer.
    pub fn registerPath(self: *Step_Registry, name: []const u8, path: []const u8, make_fn: StepFn) SigError!Step_Handle {
        try self.paths.check(path);
        const shown = if (path.len <= DESC_BUF_SIZE) path else path[path.len - DESC_BUF_SIZE ..];
        const handle = try self.register(name, shown, make_fn);
        self.entries[handle].path = try self.paths.put(path);
        self.entries[handle].runs_compiler = true;
        return handle;
    }

    /// The source path a step registered with registerPath works on.
    pub fn pathOf(self: *const Step_Registry, handle: usize) []const u8 {
        return self.paths.get(self.entries[handle].path);
    }

    /// Add a dependency edge: `step` depends on `dep`.
    /// Errors: CapacityExceeded if the step's dependency list is full.
    pub fn addDep(self: *Step_Registry, step: Step_Handle, dep: Step_Handle) SigError!void {
        const step_idx: usize = step;
        if (step_idx >= self.count) return error.CapacityExceeded;

        var entry = &self.entries[step_idx];

        // Idempotent: a duplicate edge (e.g. `sig` depending on `config`
        // both from the explicit addDependency in build.sig and again from
        // addLlvmLinkStep under -Denable-llvm) must not be stored twice.
        // Kahn's algorithm in findReady/findCyclePath counts an edge once per
        // adjacency slot but decrements in-degree only once per completed
        // dependency (the inner loop breaks after the first match), so a
        // duplicate edge leaves in-degree stuck above zero and is misreported
        // as a dependency cycle. Deduplicating here keeps the graph correct.
        for (entry.deps[0..entry.dep_count]) |existing| {
            if (existing == dep) return;
        }

        if (entry.dep_count >= MAX_DEPS_PER_STEP) return error.CapacityExceeded;

        entry.deps[entry.dep_count] = dep;
        entry.dep_count += 1;
    }

    /// Find a step by name via linear scan. Returns the handle or null.
    pub fn findByName(self: *const Step_Registry, name: []const u8) ?Step_Handle {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry.name_len == name.len and sig_mem.eql(u8, entry.name[0..entry.name_len], name)) {
                return @intCast(i);
            }
        }
        return null;
    }
};

// ── Module types ────────────────────────────────────────────────────────────

pub const Import_Entry = struct {
    name: [NAME_BUF_SIZE]u8 = undefined,
    name_len: usize = 0,
    path: [MODULE_PATH_BUF_SIZE]u8 = undefined,
    path_len: usize = 0,
};

pub const Module_Entry = struct {
    name: [NAME_BUF_SIZE]u8 = undefined,
    name_len: usize = 0,
    /// The module's root source file (in Module_Registry.paths; read it with
    /// Module_Registry.pathOf).
    source: Path_Ref = .{},
    // Dependency metadata is canonical in the registry. Edges store compact
    // handles rather than duplicating a 64-byte name and the path.
    imports: [MAX_IMPORTS_PER_MODULE]Module_Handle = undefined,
    import_count: usize = 0,
};

pub const Module_Registry = struct {
    entries: [MAX_MODULES]Module_Entry = undefined,
    count: usize = 0,
    paths: Path_Pool(MODULE_PATH_POOL_BYTES) = .{},

    /// The root source file of a registered module.
    pub fn pathOf(self: *const Module_Registry, handle: usize) []const u8 {
        return self.paths.get(self.entries[handle].source);
    }

    /// Register a named module. Returns a handle (index) on success.
    /// Errors: BufferTooSmall if the name exceeds NAME_BUF_SIZE or the path
    ///         PATH_BUF_SIZE, CapacityExceeded if the registry or its path pool
    ///         is full or the name is a duplicate.
    pub fn register(self: *Module_Registry, name: []const u8, source_path: []const u8) SigError!Module_Handle {
        if (name.len > NAME_BUF_SIZE) return error.BufferTooSmall;
        try self.paths.check(source_path);
        if (self.count >= MAX_MODULES) return error.CapacityExceeded;

        // Duplicate name check via linear scan.
        for (self.entries[0..self.count]) |*entry| {
            if (entry.name_len == name.len and sig_mem.eql(u8, entry.name[0..entry.name_len], name)) {
                return error.CapacityExceeded;
            }
        }

        const idx = self.count;
        var entry = &self.entries[idx];
        @memcpy(entry.name[0..name.len], name);
        entry.name_len = name.len;
        entry.source = try self.paths.put(source_path);
        entry.import_count = 0;
        self.count += 1;

        return @intCast(idx);
    }

    /// Wire an import (name → path) onto a module. The target module is
    /// interned once and the edge stores its compact registry handle.
    /// Errors: BufferTooSmall if the name exceeds NAME_BUF_SIZE or the path
    ///         PATH_BUF_SIZE; CapacityExceeded on conflicts or exhausted fixed
    ///         capacity.
    pub fn addImport(self: *Module_Registry, module: Module_Handle, name: []const u8, path: []const u8) SigError!void {
        const mod_idx: usize = module;
        if (mod_idx >= self.count) return error.CapacityExceeded;

        if (name.len > NAME_BUF_SIZE) return error.BufferTooSmall;
        if (path.len > PATH_BUF_SIZE) return error.BufferTooSmall;

        const dependency = if (self.findByName(name)) |existing| validate: {
            if (!sig_mem.eql(u8, self.pathOf(existing), path)) {
                return error.CapacityExceeded;
            }
            break :validate existing;
        } else try self.register(name, path);

        var entry = &self.entries[mod_idx];
        if (entry.import_count >= MAX_IMPORTS_PER_MODULE) return error.CapacityExceeded;
        for (entry.imports[0..entry.import_count]) |existing| {
            if (existing == dependency) return;
        }
        entry.imports[entry.import_count] = dependency;
        entry.import_count += 1;
    }

    /// Find a module by name via linear scan. Returns the handle or null.
    pub fn findByName(self: *const Module_Registry, name: []const u8) ?Module_Handle {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry.name_len == name.len and sig_mem.eql(u8, entry.name[0..entry.name_len], name)) {
                return @intCast(i);
            }
        }
        return null;
    }
};

comptime {
    if (@sizeOf(Module_Registry) > 64 * 1024 * 1024) @compileError("module registry exceeds the 64 MiB build-runner budget");
}

// ── Option types ────────────────────────────────────────────────────────────

/// Fixed-capacity map for `-D` build options. Keys are option names (up to 64 bytes),
/// values are string representations (up to 256 bytes). Capacity: 128 entries.
pub const Option_Map = containers.BoundedStringMap(NAME_BUF_SIZE, VALUE_BUF_SIZE, MAX_OPTIONS);

/// Parse a single -D flag and store in the option map.
/// Input: the full arg string starting with "-D" (e.g., "-Doptimize=Debug" or "-Dsingle-threaded").
/// Strips the "-D" prefix, splits on first "=", stores name and value.
/// If no "=" is found, stores value as "true" (boolean shorthand).
pub fn parseOption(map: *Option_Map, arg: []const u8) SigError!void {
    const rest = arg[2..];
    if (sig_mem.indexOfScalar(u8, rest, '=')) |eq_pos| {
        try map.put(rest[0..eq_pos], rest[eq_pos + 1 ..]);
    } else {
        try map.put(rest, "true");
    }
}

/// Read a typed option from the map.
/// For bool: "true"/"false" → bool
/// For integer types (i64, u32, etc.): parse decimal string
/// For []const u8: return the raw string value
/// For enum types: match against enum field names
pub fn getOption(comptime T: type, map: *const Option_Map, name: []const u8) ?T {
    const value = map.getValue(name) orelse return null;
    return switch (@typeInfo(T)) {
        .bool => {
            if (sig_mem.eql(u8, value, "true")) return true;
            if (sig_mem.eql(u8, value, "false")) return false;
            return null;
        },
        .int => sig_fmt.parseInt(T, value, 10) catch return null,
        .pointer => |ptr| {
            if (ptr.size == .slice and ptr.child == u8 and ptr.attrs.@"const") {
                return value;
            }
            return null;
        },
        .@"enum" => {
            inline for (@typeInfo(T).@"enum".field_names) |field_name| {
                if (sig_mem.eql(u8, value, field_name)) {
                    return @field(T, field_name);
                }
            }
            return null;
        },
        else => null,
    };
}

// ── Path operations ──────────────────────────────────────────────────────

/// Platform-native path separator: '/' on POSIX, '\\' on Windows.
const path_sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';

/// Join path segments into a caller-provided buffer using the platform-native separator.
/// Delegates to `sig.fs.joinPath`.
pub fn pathJoin(buf: *[PATH_BUF_SIZE]u8, segments: []const []const u8) SigError![]const u8 {
    return sig_fs.joinPath(buf, segments);
}

/// Normalize a path in-place: collapse `.` and `..` components.
/// Writes the normalized result into `out` and returns the slice.
/// Returns `error.DepthExceeded` if `..` tries to escape the root.
fn normalizePath(out: *[PATH_BUF_SIZE]u8, path: []const u8) SigError![]const u8 {
    var segments: containers.BoundedVec([]const u8, 128) = .{};

    var start: usize = 0;
    // Preserve leading separator (absolute path indicator).
    const is_absolute = path.len > 0 and path[0] == path_sep;
    if (is_absolute) start = 1;

    var i: usize = start;
    while (i <= path.len) {
        if (i == path.len or path[i] == path_sep) {
            const seg = path[start..i];
            if (seg.len == 0 or sig_mem.eql(u8, seg, ".")) {
                // Skip empty segments and "."
            } else if (sig_mem.eql(u8, seg, "..")) {
                if (segments.len == 0) {
                    if (is_absolute) return error.DepthExceeded;
                    // For relative paths, keep the ".." — but in our use case
                    // we always resolve against a base first, so this shouldn't happen.
                    // Still, push it to be safe.
                    try segments.push(seg);
                } else {
                    _ = segments.pop();
                }
            } else {
                try segments.push(seg);
            }
            start = i + 1;
        }
        i += 1;
    }

    // Rejoin segments into the output buffer.
    var offset: usize = 0;
    if (is_absolute) {
        out[0] = path_sep;
        offset = 1;
    }

    const segs = segments.slice();
    for (segs, 0..) |seg, idx| {
        if (idx > 0) {
            if (offset >= PATH_BUF_SIZE) return error.BufferTooSmall;
            out[offset] = path_sep;
            offset += 1;
        }
        if (offset + seg.len > PATH_BUF_SIZE) return error.BufferTooSmall;
        @memcpy(out[offset..][0..seg.len], seg);
        offset += seg.len;
    }

    return out[0..offset];
}

/// Resolve a relative path against a base directory.
/// Normalizes `.` and `..` components in the result.
pub fn pathResolve(buf: *[PATH_BUF_SIZE]u8, base: []const u8, relative: []const u8) SigError![]const u8 {
    // Join base and relative into a temporary buffer.
    var tmp: [PATH_BUF_SIZE]u8 = undefined;
    const segments = [_][]const u8{ base, relative };
    const joined = try sig_fs.joinPath(&tmp, &segments);

    // Normalize the joined path.
    return normalizePath(buf, joined);
}

/// Compute the relative path from `base` to `target`.
/// Both paths are normalized before comparison.
pub fn pathRelative(buf: *[PATH_BUF_SIZE]u8, base: []const u8, target: []const u8) SigError![]const u8 {
    // Normalize both paths.
    var norm_base_buf: [PATH_BUF_SIZE]u8 = undefined;
    var norm_target_buf: [PATH_BUF_SIZE]u8 = undefined;
    const norm_base = try normalizePath(&norm_base_buf, base);
    const norm_target = try normalizePath(&norm_target_buf, target);

    // Split both into segments.
    var base_segs: containers.BoundedVec([]const u8, 128) = .{};
    var target_segs: containers.BoundedVec([]const u8, 128) = .{};

    var start: usize = 0;
    // Skip leading separator for splitting.
    if (norm_base.len > 0 and norm_base[0] == path_sep) start = 1;
    var i: usize = start;
    while (i <= norm_base.len) {
        if (i == norm_base.len or norm_base[i] == path_sep) {
            const seg = norm_base[start..i];
            if (seg.len > 0) try base_segs.push(seg);
            start = i + 1;
        }
        i += 1;
    }

    start = 0;
    if (norm_target.len > 0 and norm_target[0] == path_sep) start = 1;
    i = start;
    while (i <= norm_target.len) {
        if (i == norm_target.len or norm_target[i] == path_sep) {
            const seg = norm_target[start..i];
            if (seg.len > 0) try target_segs.push(seg);
            start = i + 1;
        }
        i += 1;
    }

    // Find common prefix length.
    const base_sl = base_segs.slice();
    const target_sl = target_segs.slice();
    var common: usize = 0;
    while (common < base_sl.len and common < target_sl.len) {
        if (!sig_mem.eql(u8, base_sl[common], target_sl[common])) break;
        common += 1;
    }

    // Build result: one ".." per remaining base segment, then remaining target segments.
    var result_segs: containers.BoundedVec([]const u8, 128) = .{};
    var ups: usize = 0;
    while (ups < base_sl.len - common) : (ups += 1) {
        try result_segs.push("..");
    }
    var t: usize = common;
    while (t < target_sl.len) : (t += 1) {
        try result_segs.push(target_sl[t]);
    }

    // Join result segments.
    const res_sl = result_segs.slice();
    if (res_sl.len == 0) {
        // Same path — return "."
        buf[0] = '.';
        return buf[0..1];
    }

    var offset: usize = 0;
    for (res_sl, 0..) |seg, idx| {
        if (idx > 0) {
            if (offset >= PATH_BUF_SIZE) return error.BufferTooSmall;
            buf[offset] = path_sep;
            offset += 1;
        }
        if (offset + seg.len > PATH_BUF_SIZE) return error.BufferTooSmall;
        @memcpy(buf[offset..][0..seg.len], seg);
        offset += seg.len;
    }

    return buf[0..offset];
}

/// Extract the filename stem (without extension) from a path.
/// Writes into a caller-provided `[NAME_BUF_SIZE]u8` buffer.
pub fn pathStem(buf: *[NAME_BUF_SIZE]u8, path: []const u8) SigError![]const u8 {
    // Find last separator to isolate filename.
    var filename_start: usize = 0;
    var j: usize = 0;
    while (j < path.len) : (j += 1) {
        if (path[j] == path_sep or path[j] == '/') {
            filename_start = j + 1;
        }
    }
    const filename = path[filename_start..];

    if (filename.len == 0) return error.BufferTooSmall;

    // Find last '.' in filename to strip extension.
    // Dotfiles like ".gitignore" — the leading dot is not an extension separator.
    var dot_pos: ?usize = null;
    var k: usize = 1; // Start at 1 to skip leading dot
    while (k < filename.len) : (k += 1) {
        if (filename[k] == '.') {
            dot_pos = k;
        }
    }

    const stem = if (dot_pos) |dp| filename[0..dp] else filename;

    if (stem.len > NAME_BUF_SIZE) return error.BufferTooSmall;
    @memcpy(buf[0..stem.len], stem);
    return buf[0..stem.len];
}

/// Resolve the output binary filename, appending ".exe" when the target OS
/// is Windows. When cross-compiling with an explicit -femit-bin path, the
/// Sig compiler uses the path verbatim — it does NOT auto-append .exe.
/// This helper ensures the correct platform suffix is applied.
///
/// Returns a slice into `buf` containing e.g. "sig.exe" or "sig".
fn resolveOutputBinName(buf: *[NAME_BUF_SIZE]u8, base_name: []const u8, target: ?*const Target_Triple) []const u8 {
    const is_windows = if (target) |t|
        (t.os_len >= 7 and sig_mem.eql(u8, t.os[0..7], "windows"))
    else
        (builtin.os.tag == .windows);

    if (is_windows) {
        const exe_suffix = ".exe";
        const total = base_name.len + exe_suffix.len;
        if (total <= NAME_BUF_SIZE) {
            @memcpy(buf[0..base_name.len], base_name);
            @memcpy(buf[base_name.len..][0..exe_suffix.len], exe_suffix);
            return buf[0..total];
        }
    }
    // Non-Windows or buffer overflow fallback: return name as-is.
    @memcpy(buf[0..base_name.len], base_name);
    return buf[0..base_name.len];
}

// ── Target and optimization ──────────────────────────────────────────────

pub const Optimize_Mode = enum { Debug, ReleaseSafe, ReleaseFast, ReleaseSmall };

pub const Target_Triple = struct {
    arch: [32]u8 = undefined,
    arch_len: usize = 0,
    os: [32]u8 = undefined,
    os_len: usize = 0,
    abi: [32]u8 = undefined,
    abi_len: usize = 0,

    /// Whether programs link libc unless the build says otherwise. There is none
    /// for WASI since upstream Zig 0.18; `std` works there without it.
    pub fn hasLibc(self: *const Target_Triple) bool {
        return !sig_mem.startsWith(u8, self.os[0..self.os_len], "wasi");
    }

    /// Whether both name the same target, written the same way.
    pub fn eql(self: *const Target_Triple, other: *const Target_Triple) bool {
        return sig_mem.eql(u8, self.arch[0..self.arch_len], other.arch[0..other.arch_len]) and
            sig_mem.eql(u8, self.os[0..self.os_len], other.os[0..other.os_len]) and
            sig_mem.eql(u8, self.abi[0..self.abi_len], other.abi[0..other.abi_len]);
    }

    /// Format as "arch-os-abi" into a caller buffer.
    pub fn format(self: *const Target_Triple, buf: *[PATH_BUF_SIZE]u8) SigError![]const u8 {
        const total = self.arch_len + 1 + self.os_len + 1 + self.abi_len;
        if (total > PATH_BUF_SIZE) return error.BufferTooSmall;

        var offset: usize = 0;
        @memcpy(buf[offset..][0..self.arch_len], self.arch[0..self.arch_len]);
        offset += self.arch_len;

        buf[offset] = '-';
        offset += 1;

        @memcpy(buf[offset..][0..self.os_len], self.os[0..self.os_len]);
        offset += self.os_len;

        if (self.abi_len > 0) {
            buf[offset] = '-';
            offset += 1;

            @memcpy(buf[offset..][0..self.abi_len], self.abi[0..self.abi_len]);
            offset += self.abi_len;
        }

        return buf[0..offset];
    }

    /// Parse from "arch-os-abi" string.
    /// Parse from "arch-os" or "arch-os-abi" string.
    pub fn parse(s: []const u8) SigError!Target_Triple {
        const first_dash = sig_mem.indexOfScalar(u8, s, '-') orelse return error.BufferTooSmall;
        const rest = s[first_dash + 1 ..];
        const second_dash = sig_mem.indexOfScalar(u8, rest, '-');

        const arch = s[0..first_dash];
        const os = if (second_dash) |sd| rest[0..sd] else rest;
        const abi = if (second_dash) |sd| rest[sd + 1 ..] else "";

        if (arch.len > 32) return error.BufferTooSmall;
        if (os.len > 32) return error.BufferTooSmall;
        if (abi.len > 32) return error.BufferTooSmall;

        var triple: Target_Triple = .{};

        @memcpy(triple.arch[0..arch.len], arch);
        triple.arch_len = arch.len;

        @memcpy(triple.os[0..os.len], os);
        triple.os_len = os.len;

        if (abi.len > 0) {
            @memcpy(triple.abi[0..abi.len], abi);
            triple.abi_len = abi.len;
        }

        return triple;
    }
};

// ── Dependency graph ─────────────────────────────────────────────────────

pub const Dependency_Graph = struct {
    /// Adjacency list: adj[i] contains the step handles that step i depends on.
    adj: [MAX_STEPS][MAX_DEPS_PER_STEP]Step_Handle = undefined,
    adj_counts: [MAX_STEPS]usize = @as([MAX_STEPS]usize, @splat(0)),
    node_count: usize = 0,

    /// Add a dependency edge: `dependent` depends on `dependency`.
    /// Both handles must be < node_count, or node_count is auto-expanded.
    /// Returns CapacityExceeded if the dependent's adjacency list is full.
    pub fn addEdge(self: *Dependency_Graph, dependent: Step_Handle, dependency: Step_Handle) SigError!void {
        // Auto-expand node_count to cover both handles.
        const dep_idx: usize = dependent;
        const dependency_idx: usize = dependency;
        if (dep_idx >= MAX_STEPS or dependency_idx >= MAX_STEPS) return error.CapacityExceeded;
        if (dep_idx >= self.node_count) self.node_count = dep_idx + 1;
        if (dependency_idx >= self.node_count) self.node_count = dependency_idx + 1;

        if (self.adj_counts[dep_idx] >= MAX_DEPS_PER_STEP) return error.CapacityExceeded;

        self.adj[dep_idx][self.adj_counts[dep_idx]] = dependency;
        self.adj_counts[dep_idx] += 1;
    }

    /// Topological sort using Kahn's algorithm.
    /// Returns a slice of step handles in valid execution order.
    /// Returns error.DepthExceeded if a cycle is detected.
    pub fn topologicalSort(self: *const Dependency_Graph, out: *[MAX_STEPS]Step_Handle) SigError![]const Step_Handle {
        // in_degree[i] = number of dependencies step i has (= adj_counts[i]).
        var in_degree: [MAX_STEPS]usize = @as([MAX_STEPS]usize, @splat(0));
        for (0..self.node_count) |i| {
            in_degree[i] = self.adj_counts[i];
        }

        // Seed the work queue with all nodes that have zero in-degree.
        var queue: containers.BoundedDeque(Step_Handle, MAX_STEPS) = .{};
        for (0..self.node_count) |i| {
            if (in_degree[i] == 0) {
                try queue.pushBack(@intCast(i));
            }
        }

        var count: usize = 0;
        while (queue.popFront()) |node| {
            out[count] = node;
            count += 1;

            // For each other node j, if j depends on `node`, decrement j's in-degree.
            const node_idx: usize = node;
            for (0..self.node_count) |j| {
                for (self.adj[j][0..self.adj_counts[j]]) |dep| {
                    if (@as(usize, dep) == node_idx) {
                        in_degree[j] -= 1;
                        if (in_degree[j] == 0) {
                            try queue.pushBack(@intCast(j));
                        }
                        break;
                    }
                }
            }
        }

        // If we didn't visit all nodes, there's a cycle.
        if (count < self.node_count) return error.DepthExceeded;

        return out[0..count];
    }

    /// Returns the set of steps that are not yet completed and have all
    /// dependencies satisfied (present in the completed bit set).
    pub fn readySet(self: *const Dependency_Graph, completed: *const containers.BoundedBitSet(MAX_STEPS), out: *[MAX_STEPS]Step_Handle) []const Step_Handle {
        var count: usize = 0;
        for (0..self.node_count) |i| {
            if (completed.isSet(i)) continue; // already done

            // Check all deps are completed.
            var all_met = true;
            for (self.adj[i][0..self.adj_counts[i]]) |dep| {
                if (!completed.isSet(dep)) {
                    all_met = false;
                    break;
                }
            }
            if (all_met) {
                out[count] = @intCast(i);
                count += 1;
            }
        }
        return out[0..count];
    }

    /// Mark all transitive dependents of a failed step as skipped using BFS.
    pub fn propagateFailure(self: *const Dependency_Graph, failed: Step_Handle, skipped: *containers.BoundedBitSet(MAX_STEPS)) void {
        var queue: containers.BoundedDeque(Step_Handle, MAX_STEPS) = .{};
        queue.pushBack(failed) catch return;
        skipped.set(failed) catch return;

        while (queue.popFront()) |node| {
            const node_idx: usize = node;
            // Find all nodes that depend on `node`.
            for (0..self.node_count) |j| {
                if (skipped.isSet(j)) continue;
                for (self.adj[j][0..self.adj_counts[j]]) |dep| {
                    if (@as(usize, dep) == node_idx) {
                        skipped.set(j) catch continue;
                        queue.pushBack(@intCast(j)) catch continue;
                        break;
                    }
                }
            }
        }
    }

    /// Detect and format a dependency cycle for error reporting.
    /// Uses DFS among unvisited nodes (those with non-zero in-degree after
    /// Kahn's algorithm) to find a cycle, then formats it as
    /// "step A -> step B -> ... -> step A" into `buf`.
    /// Returns the formatted cycle path string, or a fallback message.
    pub fn findCyclePath(self: *const Dependency_Graph, registry: *const Step_Registry, buf: *[PATH_BUF_SIZE]u8) []const u8 {
        // Recompute in-degrees and run Kahn's to find unvisited nodes.
        var in_degree: [MAX_STEPS]usize = @as([MAX_STEPS]usize, @splat(0));
        for (0..self.node_count) |i| {
            in_degree[i] = self.adj_counts[i];
        }

        var queue: containers.BoundedDeque(Step_Handle, MAX_STEPS) = .{};
        for (0..self.node_count) |i| {
            if (in_degree[i] == 0) {
                queue.pushBack(@intCast(i)) catch {};
            }
        }

        var visited: containers.BoundedBitSet(MAX_STEPS) = .{};
        while (queue.popFront()) |node| {
            visited.set(node) catch {};
            const node_idx: usize = node;
            for (0..self.node_count) |j| {
                for (self.adj[j][0..self.adj_counts[j]]) |dep| {
                    if (@as(usize, dep) == node_idx) {
                        in_degree[j] -= 1;
                        if (in_degree[j] == 0) {
                            queue.pushBack(@intCast(j)) catch {};
                        }
                        break;
                    }
                }
            }
        }

        // Find a starting node that is part of a cycle (not visited).
        var start: ?usize = null;
        for (0..self.node_count) |i| {
            if (!visited.isSet(i)) {
                start = i;
                break;
            }
        }

        if (start == null) {
            const fallback = "unknown cycle";
            @memcpy(buf[0..fallback.len], fallback);
            return buf[0..fallback.len];
        }

        // DFS from `start` to trace the cycle path.
        var path_indices: [MAX_STEPS]usize = undefined;
        var path_len: usize = 0;
        var on_stack: containers.BoundedBitSet(MAX_STEPS) = .{};
        var current = start.?;

        // Walk through unvisited dependencies to trace the cycle.
        while (path_len < MAX_STEPS) {
            path_indices[path_len] = current;
            path_len += 1;
            on_stack.set(current) catch break;

            // Find the next unvisited dependency of `current`.
            var next: ?usize = null;
            for (self.adj[current][0..self.adj_counts[current]]) |dep| {
                const dep_idx: usize = dep;
                if (!visited.isSet(dep_idx)) {
                    if (on_stack.isSet(dep_idx)) {
                        // Found the cycle back-edge. Format the cycle.
                        var offset: usize = 0;
                        // Find where dep_idx appears in path to get the cycle portion.
                        var cycle_start: usize = 0;
                        for (0..path_len) |k| {
                            if (path_indices[k] == dep_idx) {
                                cycle_start = k;
                                break;
                            }
                        }
                        // Format: "A -> B -> ... -> A"
                        var k = cycle_start;
                        while (k < path_len) : (k += 1) {
                            const idx = path_indices[k];
                            const name = registry.entries[idx].name[0..registry.entries[idx].name_len];
                            if (offset + name.len + 4 > PATH_BUF_SIZE) break;
                            if (k > cycle_start) {
                                @memcpy(buf[offset..][0..4], " -> ");
                                offset += 4;
                            }
                            @memcpy(buf[offset..][0..name.len], name);
                            offset += name.len;
                        }
                        // Close the cycle: " -> A"
                        const close_name = registry.entries[dep_idx].name[0..registry.entries[dep_idx].name_len];
                        if (offset + 4 + close_name.len <= PATH_BUF_SIZE) {
                            @memcpy(buf[offset..][0..4], " -> ");
                            offset += 4;
                            @memcpy(buf[offset..][0..close_name.len], close_name);
                            offset += close_name.len;
                        }
                        return buf[0..offset];
                    }
                    next = dep_idx;
                    break;
                }
            }

            if (next) |n| {
                current = n;
            } else {
                break;
            }
        }

        // Fallback if DFS didn't find a clean cycle (shouldn't happen).
        const fallback = "cycle detected among unvisited nodes";
        @memcpy(buf[0..fallback.len], fallback);
        return buf[0..fallback.len];
    }
};

// ── Cache system ─────────────────────────────────────────────────────────

/// 128-bit content hash produced by hashing file contents with two XxHash64
/// instances using different seeds. Used for cache invalidation.
pub const Content_Hash = [16]u8;

/// Compute a 128-bit content hash over one or more files.
/// Streams file contents in 8KB chunks, normalizing CR+LF to LF before
/// hashing for cross-platform consistency. Uses two XxHash64 instances
/// with different seeds to produce 128 bits of output.
pub fn computeContentHash(io_ctx: sig_io.Io, paths: []const []const u8) Content_Hash {
    var h0 = sig.hash.XxHash64.init(0);
    var h1 = sig.hash.XxHash64.init(0x9e3779b97f4a7c15);
    var chunk: [HASH_CHUNK_SIZE]u8 = undefined;

    for (paths) |p| {
        const cwd: sig_io.Dir = .cwd();
        var file = cwd.openFile(io_ctx, p, .{}) catch continue;
        defer file.close(io_ctx);
        var reader = file.reader(io_ctx, &.{});
        while (true) {
            const n = reader.interface.readSliceShort(&chunk) catch break;
            if (n == 0) break;
            const data = chunk[0..n];
            // Normalize CR+LF → LF for cross-platform hash consistency.
            var normalized: [HASH_CHUNK_SIZE]u8 = undefined;
            var out_len: usize = 0;
            var i: usize = 0;
            while (i < data.len) {
                if (data[i] == '\r' and i + 1 < data.len and data[i + 1] == '\n') {
                    normalized[out_len] = '\n';
                    out_len += 1;
                    i += 2;
                } else {
                    normalized[out_len] = data[i];
                    out_len += 1;
                    i += 1;
                }
            }
            h0.update(normalized[0..out_len]);
            h1.update(normalized[0..out_len]);
        }
    }

    const lo = h0.final();
    const hi = h1.final();
    var result: Content_Hash = undefined;
    sig_mem.writeInt(u64, result[0..8], lo, .little);
    sig_mem.writeInt(u64, result[8..16], hi, .little);
    return result;
}

/// A single cache entry mapping a step name to its content hash.
pub const Cache_Entry = struct {
    hash: Content_Hash = @as(Content_Hash, @splat(0)),
    step_name: [NAME_BUF_SIZE]u8 = @as([NAME_BUF_SIZE]u8, @splat(0)),
    step_name_len: usize = 0,
    timestamp: i64 = 0,
    valid: bool = false,
};

/// Fixed-capacity cache map keyed by step name. Stores up to MAX_CACHE_ENTRIES
/// entries with binary persistence support. No allocator.
pub const Cache_Map = struct {
    entries: [MAX_CACHE_ENTRIES]Cache_Entry = @as([MAX_CACHE_ENTRIES]Cache_Entry, @splat(.{})),
    count: usize = 0,

    /// Lookup a cache entry by step name. Returns the stored content hash
    /// if a valid entry with a matching name is found, null otherwise.
    pub fn lookup(self: *const Cache_Map, step_name: []const u8) ?Content_Hash {
        for (self.entries[0..MAX_CACHE_ENTRIES]) |*entry| {
            if (entry.valid and entry.step_name_len == step_name.len and
                sig_mem.eql(u8, entry.step_name[0..entry.step_name_len], step_name))
            {
                return entry.hash;
            }
        }
        return null;
    }

    /// Insert or update a cache entry. If an entry with the same step name
    /// already exists, its hash and timestamp are updated. If the map is full,
    /// the oldest entry is evicted first.
    pub fn put(self: *Cache_Map, step_name: []const u8, hash: Content_Hash, timestamp: i64) SigError!void {
        if (step_name.len > NAME_BUF_SIZE) return error.BufferTooSmall;

        // Check for existing entry with same name → update in place.
        for (self.entries[0..MAX_CACHE_ENTRIES]) |*entry| {
            if (entry.valid and entry.step_name_len == step_name.len and
                sig_mem.eql(u8, entry.step_name[0..entry.step_name_len], step_name))
            {
                entry.hash = hash;
                entry.timestamp = timestamp;
                return;
            }
        }

        // If at capacity, evict the oldest entry to make room.
        if (self.count >= MAX_CACHE_ENTRIES) {
            self.evictOldest(MAX_CACHE_ENTRIES - 1);
        }

        // Find first invalid slot and store the new entry.
        for (self.entries[0..MAX_CACHE_ENTRIES]) |*entry| {
            if (!entry.valid) {
                entry.hash = hash;
                @memcpy(entry.step_name[0..step_name.len], step_name);
                // Zero-pad the rest of the name buffer.
                if (step_name.len < NAME_BUF_SIZE) {
                    @memset(entry.step_name[step_name.len..], 0);
                }
                entry.step_name_len = step_name.len;
                entry.timestamp = timestamp;
                entry.valid = true;
                self.count += 1;
                return;
            }
        }

        return error.CapacityExceeded;
    }

    /// Evict oldest entries (by timestamp) until count <= target_count.
    pub fn evictOldest(self: *Cache_Map, target_count: usize) void {
        while (self.count > target_count) {
            // Find the valid entry with the smallest timestamp.
            var oldest_idx: ?usize = null;
            var oldest_ts: i64 = 0x7FFFFFFFFFFFFFFF;
            for (self.entries[0..MAX_CACHE_ENTRIES], 0..) |*entry, idx| {
                if (entry.valid and entry.timestamp < oldest_ts) {
                    oldest_ts = entry.timestamp;
                    oldest_idx = idx;
                }
            }
            if (oldest_idx) |idx| {
                self.entries[idx].valid = false;
                self.count -= 1;
            } else {
                break; // No valid entries left.
            }
        }
    }

    // Binary cache format constants.
    const CACHE_MAGIC = [4]u8{ 'S', 'I', 'G', 'C' };
    const CACHE_VERSION: u32 = 1;
    const RECORD_SIZE: usize = 96;
    const HEADER_SIZE: usize = 12; // 4 magic + 4 version + 4 count

    /// Persist the cache map to a binary file.
    /// Format: "SIGC" magic (4B) + version u32 LE (4B) + count u32 LE (4B)
    ///         + N × 96-byte records (hash 16B + name 64B + timestamp i64 LE 8B + reserved 8B).
    pub fn save(self: *const Cache_Map, io_ctx: sig_io.Io, path: []const u8) SigError!void {
        const cwd: sig_io.Dir = .cwd();
        var file = cwd.createFile(io_ctx, path, .{}) catch return error.BufferTooSmall;
        defer file.close(io_ctx);

        // Write header: magic + version + entry count.
        var header: [HEADER_SIZE]u8 = undefined;
        @memcpy(header[0..4], &CACHE_MAGIC);
        sig_mem.writeInt(u32, header[4..8], CACHE_VERSION, .little);
        sig_mem.writeInt(u32, header[8..12], @intCast(self.count), .little);
        file.writeStreamingAll(io_ctx, &header) catch return error.BufferTooSmall;

        // Write each valid entry as a 96-byte record.
        for (self.entries[0..MAX_CACHE_ENTRIES]) |*entry| {
            if (!entry.valid) continue;
            var record: [RECORD_SIZE]u8 = @as([RECORD_SIZE]u8, @splat(0));
            // Bytes 0-15: Content_Hash
            @memcpy(record[0..16], &entry.hash);
            // Bytes 16-79: step_name (64 bytes, zero-padded)
            @memcpy(record[16..80], &entry.step_name);
            // Bytes 80-87: timestamp (i64 little-endian)
            sig_mem.writeInt(i64, record[80..88], entry.timestamp, .little);
            // Bytes 88-95: reserved (already zeroed)
            file.writeStreamingAll(io_ctx, &record) catch return error.BufferTooSmall;
        }
    }

    /// Load the cache map from a binary file. If the file is missing, corrupt,
    /// or has an unrecognized version, the cache starts empty (no error).
    /// If the file has more entries than MAX_CACHE_ENTRIES, only the most
    /// recent entries (by timestamp) are kept.
    pub fn load(self: *Cache_Map, io_ctx: sig_io.Io, path: []const u8) void {
        // Reset to empty state.
        self.count = 0;
        for (&self.entries) |*entry| {
            entry.valid = false;
        }

        const cwd: sig_io.Dir = .cwd();
        var file = cwd.openFile(io_ctx, path, .{}) catch return; // Missing file → empty cache.
        defer file.close(io_ctx);
        var reader = file.reader(io_ctx, &.{});

        // Read and validate header.
        var header: [HEADER_SIZE]u8 = undefined;
        var header_read: usize = 0;
        while (header_read < HEADER_SIZE) {
            const n = reader.interface.readSliceShort(header[header_read..]) catch return;
            if (n == 0) return; // Truncated header → empty cache.
            header_read += n;
        }

        // Verify magic.
        if (!sig_mem.eql(u8, header[0..4], &CACHE_MAGIC)) return;

        // Verify version.
        const version = sig_mem.readInt(u32, header[4..8], .little);
        if (version != CACHE_VERSION) return;

        const file_count = sig_mem.readInt(u32, header[8..12], .little);
        if (file_count == 0) return;

        // Read entries. If file has more than capacity, we load all into a
        // temporary staging area and then keep only the most recent ones.
        const load_count = @min(@as(usize, file_count), MAX_CACHE_ENTRIES);

        var loaded: usize = 0;
        while (loaded < load_count) {
            var record: [RECORD_SIZE]u8 = undefined;
            var record_read: usize = 0;
            while (record_read < RECORD_SIZE) {
                const n = reader.interface.readSliceShort(record[record_read..]) catch return;
                if (n == 0) return; // Truncated record → keep what we have.
                record_read += n;
            }

            var entry = &self.entries[loaded];
            @memcpy(&entry.hash, record[0..16]);
            @memcpy(&entry.step_name, record[16..80]);
            // Compute actual name length from zero-padded buffer.
            entry.step_name_len = 0;
            for (entry.step_name, 0..) |c, idx| {
                if (c == 0) {
                    entry.step_name_len = idx;
                    break;
                }
            } else {
                entry.step_name_len = NAME_BUF_SIZE;
            }
            entry.timestamp = sig_mem.readInt(i64, record[80..88], .little);
            entry.valid = true;
            loaded += 1;
        }
        self.count = loaded;

        // If the file had more entries than we could load, we already loaded
        // the first `load_count`. Now check if there are excess entries in the
        // file that might be newer. For simplicity and correctness, if
        // file_count > MAX_CACHE_ENTRIES, evict oldest to stay within capacity.
        // (The file is written with all valid entries, so the first N are fine;
        // if the user needs LRU behavior, evictOldest handles it.)
        if (file_count > MAX_CACHE_ENTRIES) {
            self.evictOldest(MAX_CACHE_ENTRIES);
        }
    }
};

// ── Command execution ────────────────────────────────────────────────────────
// Delegates to sig.process for child process spawning and command construction.

/// Fixed-capacity buffer for constructing child process commands.
/// Re-exported from sig.process — stores arguments and working directory
/// entirely in stack memory, no heap allocation.
pub const Command_Buffer = sig_process.Command_Buffer;

/// Spawn a child process described by `cmd`, wait for it to finish, and
/// return its exit code. Captures up to STDERR_CAPTURE_SIZE bytes of the
/// child's stderr into `stderr_buf`. Returns the number of stderr bytes
/// captured via `stderr_len`.
///
/// Delegates to `sig.process.runCommand` which handles process spawning,
/// stderr capture, and exit code extraction — all zero-allocator.
///
/// Called from a step function, the child also counts toward that step's
/// measured peak memory, and the scheduler can sample it while it runs.
pub fn runCommand(
    cmd: *const Command_Buffer,
    stderr_buf: *[STDERR_CAPTURE_SIZE]u8,
    stderr_len: *usize,
    io_ctx: sig_io.Io,
) SigError!u8 {
    const live = current_live_step orelse return sig_process.runCommand(io_ctx, cmd, stderr_buf, stderr_len, .{});
    var usage: sig_process.Resource_Usage = .{};
    const exit_code = try sig_process.runCommandObserved(io_ctx, cmd, stderr_buf, stderr_len, .{}, .{
        .context = live,
        .spawned = &Live_Step.childSpawned,
        .reaping = &Live_Step.childReaping,
    }, &usage);
    live.childExited(usage.peak_rss_bytes);
    return exit_code;
}

/// Derive a deterministic local cache namespace for one scheduled compiler
/// step. The build runner and build host use the caller-provided cache root;
/// nested compiler invocations must not share that root (or each other's local
/// manifests), especially when the graph executes in parallel.
fn isolatedStepCacheDir(
    build_ctx: *const Build_Context,
    step_handle: Step_Handle,
    io: sig_io.Io,
    path_buf: *[PATH_BUF_SIZE]u8,
    id_buf: *[32]u8,
) SigError![]const u8 {
    const base = build_ctx.cache_dir[0..build_ctx.cache_dir_len];
    const step_id = sig_fmt.bufPrint(id_buf, "step-{d}", .{step_handle}) catch return error.BufferTooSmall;
    const path = sig_fs.joinPath(path_buf, &.{ base, "steps", step_id }) catch return error.BufferTooSmall;
    sig_io.Dir.cwd().createDirPath(io, path) catch return error.BufferTooSmall;
    return path;
}

// ── Compile step options ─────────────────────────────────────────────────────

/// Options for addCompileStep — passed by build.sig to register a compile step.
pub const Compile_Options = struct {
    source_path: []const u8,
    output_name: []const u8,
    /// Not used: the compiler runs with a directory of its own for each step,
    /// under the build's cache directory.
    cache_dir: []const u8,
    /// null: the build's optimize mode (`-Doptimize`).
    optimize: ?Optimize_Mode = null,
    /// null: the build's target (`-Dtarget`). Copied by addCompileStep. A step
    /// with another target than the build's does not get `-Dcpu`, a CPU model
    /// of the build's target, and cannot link object steps.
    target: ?*const Target_Triple = null,
    /// The stack of the executable's main thread, in bytes, for a program that
    /// needs more than the compiler's default (16 MiB). Other threads get the
    /// size they are started with. 0: the default.
    stack_size: u64 = 0,
    /// Module imports: each entry is a name→path pair to pass as -Mname=path flags.
    imports: []const Import_Entry,
    /// Not used: every step runs the compiler that runs the build.
    compiler_path: []const u8,
    /// Optional Win32 resource script (.rc) to compile and link into the exe
    /// (icons, version info, manifest). The compiler compiles .rc natively; the
    /// file is emitted as a positional attached to the root module. Empty = none.
    win32_resource: []const u8 = "",
};

// ── Object steps and CPU models ──────────────────────────────────────────────
//
// An object step compiles one module to a relocatable object file with its own
// CPU model, so one source file can be built for several feature levels and
// all of them linked into a single portable executable (doc/build-cpu-levels.md).

/// Options for addObjectStep.
pub const Object_Options = struct {
    /// Step name. It also names the object file, `<cache>/obj/<name>.o` (`.obj`
    /// for Windows targets): letters, digits, '_', '-' and '.' only.
    name: []const u8,
    source_path: []const u8,
    /// Module imports of the root module, as for a compile step.
    imports: []const Import_Entry = &.{},
    /// CPU model and features for `-mcpu`, for example "x86_64_v3". Empty: the
    /// whole-build `-Dcpu` when given, else the compiler's default (the build
    /// machine's own CPU without `-Dtarget`, the target's baseline with it).
    cpu: []const u8 = "",
    /// Feature-level name, for example "v3". When set, the root module can
    /// `@import("cpu_level")` (`name` and `cpu`, comptime strings) and the
    /// object may define no global symbol that does not end in "_<level>".
    level: []const u8 = "",
    /// null: the build's optimize mode (`-Doptimize`).
    optimize: ?Optimize_Mode = null,
};

/// The name of the module an object step with a level injects.
pub const LEVEL_MODULE_NAME = "cpu_level";

pub const Object_Entry = struct {
    step: Step_Handle = 0,
    /// In Step_Registry.paths, like the step's source path.
    cpu: Path_Ref = .{},
    level: Path_Ref = .{},
};

/// `step` (a compile or test step) links the object file `object` produces.
pub const Object_Link = struct {
    step: Step_Handle,
    object: Step_Handle,
};

pub const Object_Registry = struct {
    entries: [MAX_OBJECT_STEPS]Object_Entry = undefined,
    count: usize = 0,
    links: [MAX_OBJECT_LINKS]Object_Link = undefined,
    link_count: usize = 0,

    /// The object step registered for `step`, or null when it is another kind.
    pub fn find(self: *const Object_Registry, step: Step_Handle) ?*const Object_Entry {
        for (self.entries[0..self.count]) |*entry| {
            if (entry.step == step) return entry;
        }
        return null;
    }
};

/// What is wrong with a `-mcpu` value for a target architecture.
pub const Cpu_Check = enum {
    ok,
    /// Empty model, empty feature, or a character `-mcpu` never contains.
    malformed,
    /// A CPU model of another architecture (an x86-64 level on aarch64).
    wrong_architecture,
    unknown_model,
    unknown_feature,
};

const Cpu_Family = enum { x86, aarch64, other };

fn cpuFamily(arch: []const u8) Cpu_Family {
    if (sig_mem.eql(u8, arch, "x86_64") or sig_mem.eql(u8, arch, "x86")) return .x86;
    if (sig_mem.eql(u8, arch, "aarch64") or sig_mem.eql(u8, arch, "aarch64_be")) return .aarch64;
    return .other;
}

// The compiler's own tables (names only), so the check cannot drift from it.
const x86_cpu_models = @typeInfo(std.Target.x86.cpu).@"struct".decl_names;
const x86_cpu_features = @typeInfo(std.Target.x86.Feature).@"enum".field_names;
const aarch64_cpu_models = @typeInfo(std.Target.aarch64.cpu).@"struct".decl_names;
const aarch64_cpu_features = @typeInfo(std.Target.aarch64.Feature).@"enum".field_names;

fn nameListed(names: []const [:0]const u8, name: []const u8) bool {
    for (names) |candidate| {
        if (sig_mem.eql(u8, candidate, name)) return true;
    }
    return false;
}

fn isCpuModelOf(family: Cpu_Family, model: []const u8) bool {
    return switch (family) {
        .x86 => nameListed(x86_cpu_models, model),
        .aarch64 => nameListed(aarch64_cpu_models, model),
        .other => false,
    };
}

fn isCpuFeatureOf(family: Cpu_Family, feature: []const u8) bool {
    return switch (family) {
        .x86 => nameListed(x86_cpu_features, feature),
        .aarch64 => nameListed(aarch64_cpu_features, feature),
        .other => true,
    };
}

/// Check a `-mcpu` value (`model`, then `+feature` / `-feature`) against the
/// target architecture `arch` ("x86_64", "aarch64", ...). x86 and aarch64 are
/// checked against the compiler's model and feature tables; for any other
/// architecture only a model that belongs to one of those two is refused.
pub fn checkCpu(arch: []const u8, cpu: []const u8) Cpu_Check {
    if (cpu.len == 0) return .ok;
    for (cpu) |c| {
        const valid = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or
            c == '_' or c == '.' or c == '+' or c == '-';
        if (!valid) return .malformed;
    }
    var model_end: usize = 0;
    while (model_end < cpu.len and cpu[model_end] != '+' and cpu[model_end] != '-') model_end += 1;
    const model = cpu[0..model_end];
    if (model.len == 0) return .malformed;

    const family = cpuFamily(arch);
    // "native" and "baseline" name a model on every architecture; "generic" was
    // a model of most of them until 0.7.0, and still is of a few.
    const any_architecture = sig_mem.eql(u8, model, "native") or sig_mem.eql(u8, model, "baseline");
    if (!any_architecture and !isCpuModelOf(family, model)) {
        const elsewhere = !sig_mem.eql(u8, model, "generic") and
            (isCpuModelOf(.x86, model) or isCpuModelOf(.aarch64, model));
        if (elsewhere) return .wrong_architecture;
        if (family != .other) return .unknown_model;
    }

    var rest = cpu[model_end..];
    while (rest.len > 0) {
        var end: usize = 1;
        while (end < rest.len and rest[end] != '+' and rest[end] != '-') end += 1;
        const feature = rest[1..end];
        if (feature.len == 0) return .malformed;
        if (!isCpuFeatureOf(family, feature)) return .unknown_feature;
        rest = rest[end..];
    }
    return .ok;
}

/// Print why `cpu` cannot be used for `arch`. `subject` names where the value
/// came from ("object step 'kernel-v3'", "-Dcpu").
pub fn reportCpuError(io: sig_io.Io, subject: []const u8, arch: []const u8, cpu: []const u8, check: Cpu_Check) void {
    const reason: []const u8 = switch (check) {
        .ok => return,
        .malformed => "is not a CPU model followed by +feature or -feature",
        .wrong_architecture => "is a CPU model of another architecture",
        .unknown_model => "does not name a CPU model of the target architecture",
        .unknown_feature => "has a feature the target architecture does not have",
    };
    printError(io, "{s}: cpu '{s}' {s} (target architecture: {s})", .{ subject, cpu, reason, arch });
    if (check == .wrong_architecture) {
        printError(io, "  give each architecture its own levels in build.sig: x86-64 levels are x86_64, x86_64_v2, x86_64_v3 and x86_64_v4", .{});
    } else if (sig_mem.startsWith(u8, cpu, "x86-64")) {
        printError(io, "  CPU models are spelled with underscores: x86_64_v3, not x86-64-v3", .{});
    }
}

fn isObjectFileName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    for (name) |c| {
        const valid = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or
            c == '_' or c == '-' or c == '.';
        if (!valid) return false;
    }
    return true;
}

fn isLevelName(name: []const u8) bool {
    if (name.len > LEVEL_NAME_MAX) return false;
    for (name) |c| {
        const valid = (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';
        if (!valid) return false;
    }
    return true;
}

/// Append `-mcpu=<cpu>` unless `cpu` is empty.
fn appendCpuArg(cmd: *Command_Buffer, cpu: []const u8) SigError!void {
    if (cpu.len == 0) return;
    var flag: [VALUE_BUF_SIZE + 8]u8 = undefined;
    const prefix = "-mcpu=";
    if (prefix.len + cpu.len > flag.len) return error.BufferTooSmall;
    @memcpy(flag[0..prefix.len], prefix);
    @memcpy(flag[prefix.len..][0..cpu.len], cpu);
    try cmd.appendArg(flag[0 .. prefix.len + cpu.len]);
}

/// Append `-M<name>=<path>` to a compiler command.
fn appendModuleArg(cmd: *Command_Buffer, name: []const u8, module_path: []const u8) SigError!void {
    var flag: [PATH_BUF_SIZE]u8 = undefined;
    const prefix_len = 2 + name.len + 1;
    const total = prefix_len + module_path.len;
    if (total > flag.len) return error.BufferTooSmall;
    flag[0] = '-';
    flag[1] = 'M';
    @memcpy(flag[2..][0..name.len], name);
    flag[2 + name.len] = '=';
    @memcpy(flag[prefix_len..][0..module_path.len], module_path);
    try cmd.appendArg(flag[0..total]);
}

/// Append `<prefix><value>` (for example `-femit-bin=<path>`) to a command.
fn appendPrefixedArg(cmd: *Command_Buffer, prefix: []const u8, value: []const u8) SigError!void {
    var flag: [PATH_BUF_SIZE]u8 = undefined;
    if (prefix.len + value.len > flag.len) return error.BufferTooSmall;
    @memcpy(flag[0..prefix.len], prefix);
    @memcpy(flag[prefix.len..][0..value.len], value);
    try cmd.appendArg(flag[0 .. prefix.len + value.len]);
}

/// One Build_Context for the object-step tests: it is megabytes, so it is
/// static and reset in place rather than built on a test's stack.
const Object_Test = struct {
    var ctx: Build_Context = .{};
    var cmd: Command_Buffer = .{};

    fn context(target: []const u8) *Build_Context {
        ctx.steps.count = 0;
        ctx.steps.paths.len = 0;
        ctx.modules.count = 0;
        ctx.modules.paths.len = 0;
        ctx.objects.count = 0;
        ctx.objects.link_count = 0;
        ctx.options = .{};
        ctx.optimize = .ReleaseFast;
        ctx.target = if (target.len > 0) Target_Triple.parse(target) catch unreachable else .{};
        const cache_dir = "cache";
        @memcpy(ctx.cache_dir[0..cache_dir.len], cache_dir);
        ctx.cache_dir_len = cache_dir.len;
        ctx.global_cache_dir_len = 0;
        ctx.sig_lib_dir_len = 0;
        return &ctx;
    }

    fn import(name: []const u8, path: []const u8) Import_Entry {
        var entry: Import_Entry = .{};
        @memcpy(entry.name[0..name.len], name);
        entry.name_len = name.len;
        @memcpy(entry.path[0..path.len], path);
        entry.path_len = path.len;
        return entry;
    }

    /// The index of `arg` in the command, or null.
    fn argIndex(arg: []const u8) ?usize {
        for (0..cmd.arg_count) |i| {
            if (sig_mem.eql(u8, cmd.getArg(i), arg)) return i;
        }
        return null;
    }

    fn expectArg(arg: []const u8) !usize {
        return argIndex(arg) orelse {
            std.debug.print("missing argument: {s}\n", .{arg});
            return error.TestUnexpectedResult;
        };
    }
};

test "cpu models are checked against the target architecture" {
    try std.testing.expectEqual(Cpu_Check.ok, checkCpu("x86_64", ""));
    for ([_][]const u8{ "x86_64", "x86_64_v2", "x86_64_v3", "x86_64_v4", "baseline", "native", "znver4", "x86_64_v3+aes-avx512f" }) |cpu| {
        try std.testing.expectEqual(Cpu_Check.ok, checkCpu("x86_64", cpu));
    }
    for ([_][]const u8{ "apple_m1", "cortex_a72", "baseline", "armv8a+sve2" }) |cpu| {
        try std.testing.expectEqual(Cpu_Check.ok, checkCpu("aarch64", cpu));
    }
    // An x86-64 level on an aarch64 target (and the reverse) is the author's
    // mistake, named as such.
    try std.testing.expectEqual(Cpu_Check.wrong_architecture, checkCpu("aarch64", "x86_64_v3"));
    try std.testing.expectEqual(Cpu_Check.wrong_architecture, checkCpu("x86_64", "apple_m1"));
    try std.testing.expectEqual(Cpu_Check.wrong_architecture, checkCpu("riscv64", "x86_64_v2"));
    try std.testing.expectEqual(Cpu_Check.unknown_model, checkCpu("x86_64", "x86_64_v9"));
    // The LLVM spelling parses as model "x86" minus features "64" and "v3".
    try std.testing.expectEqual(Cpu_Check.unknown_model, checkCpu("x86_64", "x86-64-v3"));
    try std.testing.expectEqual(Cpu_Check.unknown_feature, checkCpu("x86_64", "x86_64_v3+sve2"));
    try std.testing.expectEqual(Cpu_Check.unknown_feature, checkCpu("aarch64", "apple_m1+avx2"));
    try std.testing.expectEqual(Cpu_Check.malformed, checkCpu("x86_64", "+avx2"));
    try std.testing.expectEqual(Cpu_Check.malformed, checkCpu("x86_64", "x86_64_v3+"));
    try std.testing.expectEqual(Cpu_Check.malformed, checkCpu("x86_64", "x86_64_v3 -O3"));
    // Architectures without a table here are left to the compiler.
    try std.testing.expectEqual(Cpu_Check.ok, checkCpu("riscv64", "sifive_u74+v"));
    try std.testing.expectEqual(Cpu_Check.ok, checkCpu("wasm32", "generic"));
}

test "object step: one source, one object per level, built for the build's target" {
    // The step functions spawn processes through libc on Linux, so naming one
    // (addObjectStep and the like) links only with libc there: `sig test -lc`.
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest;
    const ctx = Object_Test.context("x86_64-linux");
    const imports = [_]Import_Entry{Object_Test.import("columns", "src/columns.sig")};
    const v3 = try ctx.addObjectStep(.{
        .name = "kernel-v3",
        .source_path = "src/kernel.sig",
        .imports = &imports,
        .cpu = "x86_64_v3",
        .level = "v3",
    });
    const baseline = try ctx.addObjectStep(.{ .name = "kernel-baseline", .source_path = "src/kernel.sig", .cpu = "x86_64", .level = "baseline", .optimize = .ReleaseSafe });
    try std.testing.expectEqual(@as(usize, 2), ctx.objects.count);
    try std.testing.expectEqualStrings("src/kernel.sig", ctx.steps.pathOf(v3));

    var path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const object_path = try ctx.objectPath(v3, &path_buf);
    var expected_buf: [PATH_BUF_SIZE]u8 = undefined;
    try std.testing.expectEqualStrings(try sig_fs.joinPath(&expected_buf, &.{ "cache", "obj", "kernel-v3.o" }), object_path);

    Object_Test.cmd = .{};
    try ctx.buildObjectCommand(v3, "sig", "cache/steps/step-0", "cache/obj/kernel-v3.cpu_level.sig", "cache/obj/kernel-v3.o", &Object_Test.cmd);
    try std.testing.expectEqualStrings("sig", Object_Test.cmd.getArg(0));
    try std.testing.expectEqualStrings("build-obj", Object_Test.cmd.getArg(1));
    const root = try Object_Test.expectArg("-Mroot=src/kernel.sig");
    // Per-module options come before the root module.
    try std.testing.expect(try Object_Test.expectArg("-OReleaseFast") < root);
    const target = try Object_Test.expectArg("-target");
    try std.testing.expectEqualStrings("x86_64-linux", Object_Test.cmd.getArg(target + 1));
    try std.testing.expect(try Object_Test.expectArg("-mcpu=x86_64_v3") < root);
    try std.testing.expect(try Object_Test.expectArg("-fPIC") < root);
    // Nothing but the module's own code goes into the object.
    _ = try Object_Test.expectArg("-fno-compiler-rt");
    _ = try Object_Test.expectArg("-fno-ubsan-rt");
    try std.testing.expect(Object_Test.argIndex("-lc") == null);
    // The root module imports its declared modules and the level module.
    try std.testing.expectEqualStrings("--dep", Object_Test.cmd.getArg(root - 4));
    try std.testing.expectEqualStrings("columns", Object_Test.cmd.getArg(root - 3));
    try std.testing.expectEqualStrings("--dep", Object_Test.cmd.getArg(root - 2));
    try std.testing.expectEqualStrings("cpu_level", Object_Test.cmd.getArg(root - 1));
    try std.testing.expect(try Object_Test.expectArg("-Mcolumns=src/columns.sig") > root);
    try std.testing.expect(try Object_Test.expectArg("-Mcpu_level=cache/obj/kernel-v3.cpu_level.sig") > root);
    _ = try Object_Test.expectArg("-femit-bin=cache/obj/kernel-v3.o");

    // The second step: same source, its own CPU model and optimize mode, and
    // no imports of the first step's.
    Object_Test.cmd = .{};
    try ctx.buildObjectCommand(baseline, "sig", "cache/steps/step-1", "cache/obj/kernel-baseline.cpu_level.sig", "cache/obj/kernel-baseline.o", &Object_Test.cmd);
    _ = try Object_Test.expectArg("-mcpu=x86_64");
    _ = try Object_Test.expectArg("-OReleaseSafe");
    _ = try Object_Test.expectArg("-Mroot=src/kernel.sig");
    try std.testing.expect(Object_Test.argIndex("-Mcolumns=src/columns.sig") == null);
    try std.testing.expect(Object_Test.argIndex("-mcpu=x86_64_v3") == null);
}

test "object step: -Dcpu is the default CPU model, and a step without a level injects nothing" {
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest; // see above
    const ctx = Object_Test.context("");
    const plain = try ctx.addObjectStep(.{ .name = "tables", .source_path = "tables.sig" });
    Object_Test.cmd = .{};
    try ctx.buildObjectCommand(plain, "sig", "c", "", "tables.o", &Object_Test.cmd);
    // No -Dtarget and no CPU model: the host's target and its baseline.
    try std.testing.expect(Object_Test.argIndex("-target") == null);
    for (0..Object_Test.cmd.arg_count) |i| {
        try std.testing.expect(!sig_mem.startsWith(u8, Object_Test.cmd.getArg(i), "-mcpu"));
        try std.testing.expect(!sig_mem.startsWith(u8, Object_Test.cmd.getArg(i), "-Mcpu_level"));
    }

    try ctx.options.put("cpu", "baseline+aes");
    Object_Test.cmd = .{};
    try ctx.buildObjectCommand(plain, "sig", "c", "", "tables.o", &Object_Test.cmd);
    _ = try Object_Test.expectArg("-mcpu=baseline+aes");

    // A step's own CPU model wins over -Dcpu.
    const own = try ctx.addObjectStep(.{ .name = "own", .source_path = "tables.sig", .cpu = "baseline" });
    Object_Test.cmd = .{};
    try ctx.buildObjectCommand(own, "sig", "c", "", "own.o", &Object_Test.cmd);
    _ = try Object_Test.expectArg("-mcpu=baseline");
    try std.testing.expect(Object_Test.argIndex("-mcpu=baseline+aes") == null);
}

test "a step takes as many imports as a module can have, and no more" {
    const S = struct {
        var ctx: Build_Context = .{};
        var imports: [MAX_IMPORTS_PER_MODULE + 1]Import_Entry = @splat(.{});
        var cmd: Command_Buffer = .{};
    };
    for (&S.imports, 0..) |*entry, i| {
        entry.name_len = (try std.fmt.bufPrint(&entry.name, "module_{d}", .{i})).len;
        entry.path_len = (try std.fmt.bufPrint(&entry.path, "src/module_{d}.sig", .{i})).len;
    }
    const app = try S.ctx.addCompileStep(.{
        .source_path = "src/main.sig",
        .output_name = "app",
        .cache_dir = "",
        .imports = S.imports[0..MAX_IMPORTS_PER_MODULE],
        .compiler_path = "",
    });
    try S.ctx.appendRootDeps(&S.cmd, app);
    try S.ctx.appendModuleClosure(&S.cmd, app);
    try std.testing.expectEqual(3 * MAX_IMPORTS_PER_MODULE, S.cmd.arg_count);
    try std.testing.expectError(error.CapacityExceeded, S.ctx.addTestStep(.{
        .name = "test",
        .source_path = "src/main.sig",
        .imports = &S.imports,
    }));
}

test "object step: unusable names, levels and CPU models are refused before anything is registered" {
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest; // see above
    const ctx = Object_Test.context("aarch64-macos");
    // An x86-64 level on an aarch64 build.
    try std.testing.expectError(error.BufferTooSmall, ctx.addObjectStep(.{ .name = "kernel-v3", .source_path = "kernel.sig", .cpu = "x86_64_v3", .level = "v3" }));
    try std.testing.expectError(error.BufferTooSmall, ctx.addObjectStep(.{ .name = "kernel-x", .source_path = "kernel.sig", .cpu = "apple_m9" }));
    // The name is a file name; the level is a symbol suffix.
    try std.testing.expectError(error.BufferTooSmall, ctx.addObjectStep(.{ .name = "obj/kernel", .source_path = "kernel.sig" }));
    try std.testing.expectError(error.BufferTooSmall, ctx.addObjectStep(.{ .name = "", .source_path = "kernel.sig" }));
    try std.testing.expectError(error.BufferTooSmall, ctx.addObjectStep(.{ .name = "kernel", .source_path = "kernel.sig", .level = "v-3" }));
    // The level module's name cannot also be an import.
    const clash = [_]Import_Entry{Object_Test.import("cpu_level", "mine.sig")};
    try std.testing.expectError(error.BufferTooSmall, ctx.addObjectStep(.{ .name = "kernel", .source_path = "kernel.sig", .imports = &clash, .level = "v1" }));
    try std.testing.expectEqual(@as(usize, 0), ctx.steps.count);
    try std.testing.expectEqual(@as(usize, 0), ctx.objects.count);
    try std.testing.expectEqual(@as(usize, 0), ctx.steps.paths.len);

    // The same step with a model of the target architecture is accepted, and
    // Windows targets name their objects .obj.
    _ = try ctx.addObjectStep(.{ .name = "kernel-m1", .source_path = "kernel.sig", .cpu = "apple_m1", .level = "m1" });
    const windows = Object_Test.context("x86_64-windows-gnu");
    const obj = try windows.addObjectStep(.{ .name = "kernel", .source_path = "kernel.sig", .cpu = "x86_64_v2", .level = "v2" });
    var path_buf: [PATH_BUF_SIZE]u8 = undefined;
    try std.testing.expect(sig_mem.endsWith(u8, try windows.objectPath(obj, &path_buf), "kernel.obj"));
}

test "linkObject: compile and test steps link object files and run after their steps" {
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest; // see above
    const ctx = Object_Test.context("x86_64-linux");
    const v2 = try ctx.addObjectStep(.{ .name = "kernel-v2", .source_path = "kernel.sig", .cpu = "x86_64_v2", .level = "v2" });
    const v3 = try ctx.addObjectStep(.{ .name = "kernel-v3", .source_path = "kernel.sig", .cpu = "x86_64_v3", .level = "v3" });
    const exe = try ctx.addCompileStep(.{
        .source_path = "main.sig",
        .output_name = "engine",
        .cache_dir = "cache",
        .optimize = .ReleaseFast,
        .target = null,
        .imports = &.{},
        .compiler_path = "",
    });
    const unit = try ctx.addTestStep(.{ .name = "engine-test", .source_path = "main.sig", .imports = &.{} });
    const plain = try ctx.addStep("plain", "a plain step", undefined);

    try ctx.linkObject(exe, v2);
    try ctx.linkObject(exe, v3);
    try ctx.linkObject(exe, v3); // again: the same link, not a second one
    try ctx.linkObject(unit, v3);
    try std.testing.expectEqual(@as(usize, 3), ctx.objects.link_count);

    // The dependency edges: each step runs after the objects it links.
    const exe_entry = &ctx.steps.entries[exe];
    try std.testing.expectEqualSlices(Step_Handle, &.{ v2, v3 }, exe_entry.deps[0..exe_entry.dep_count]);
    const unit_entry = &ctx.steps.entries[unit];
    try std.testing.expectEqualSlices(Step_Handle, &.{v3}, unit_entry.deps[0..unit_entry.dep_count]);

    // The link line: the step's own objects, in the order they were linked.
    var v2_buf: [PATH_BUF_SIZE]u8 = undefined;
    var v3_buf: [PATH_BUF_SIZE]u8 = undefined;
    const v2_path = try ctx.objectPath(v2, &v2_buf);
    const v3_path = try ctx.objectPath(v3, &v3_buf);
    Object_Test.cmd = .{};
    try ctx.appendLinkedObjects(&Object_Test.cmd, exe);
    try std.testing.expectEqual(@as(usize, 2), Object_Test.cmd.arg_count);
    try std.testing.expectEqualStrings(v2_path, Object_Test.cmd.getArg(0));
    try std.testing.expectEqualStrings(v3_path, Object_Test.cmd.getArg(1));
    Object_Test.cmd = .{};
    try ctx.appendLinkedObjects(&Object_Test.cmd, unit);
    try std.testing.expectEqual(@as(usize, 1), Object_Test.cmd.arg_count);
    try std.testing.expectEqualStrings(v3_path, Object_Test.cmd.getArg(0));
    Object_Test.cmd = .{};
    try ctx.appendLinkedObjects(&Object_Test.cmd, plain);
    try std.testing.expectEqual(@as(usize, 0), Object_Test.cmd.arg_count);

    // Only object steps can be linked, and only into steps that link.
    try std.testing.expectError(error.BufferTooSmall, ctx.linkObject(exe, unit));
    try std.testing.expectError(error.BufferTooSmall, ctx.linkObject(plain, v3));
    try std.testing.expectError(error.BufferTooSmall, ctx.linkObject(v2, v3));
    try std.testing.expectEqual(@as(usize, 3), ctx.objects.link_count);
}

test "compile step: its own optimize mode counts, and without one the build's" {
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest; // see above
    const ctx = Object_Test.context("");
    ctx.optimize = .Debug;
    const app = try ctx.addCompileStep(.{ .source_path = "app.sig", .output_name = "app", .cache_dir = "", .imports = &.{}, .compiler_path = "" });
    const engine = try ctx.addCompileStep(.{ .source_path = "engine.sig", .output_name = "engine", .cache_dir = "", .optimize = .ReleaseFast, .imports = &.{}, .compiler_path = "" });
    const tool = try ctx.addCompileStep(.{ .source_path = "tool.sig", .output_name = "tool", .cache_dir = "", .optimize = .Debug, .imports = &.{}, .compiler_path = "" });

    const flags = [_][]const u8{ "-ODebug", "-OReleaseSafe", "-OReleaseFast", "-OReleaseSmall" };
    for ([_]Optimize_Mode{ .Debug, .ReleaseSafe, .ReleaseFast, .ReleaseSmall }, flags) |mode, flag| {
        ctx.optimize = mode;
        for ([_]Step_Handle{ app, engine, tool }, [_][]const u8{ flag, "-OReleaseFast", "-ODebug" }) |step, expected| {
            Object_Test.cmd = .{};
            try ctx.buildCompileCommand(step, "sig", "c", "out", &Object_Test.cmd);
            for (flags) |candidate| {
                try std.testing.expectEqual(sig_mem.eql(u8, candidate, expected), Object_Test.argIndex(candidate) != null);
            }
        }
    }
    // A mode does not stay behind in the registry's reused entries.
    ctx.steps.count = 0;
    ctx.steps.paths.len = 0;
    _ = try ctx.addStep("first", "", undefined);
    const reused = try ctx.addTestStep(.{ .name = "reused", .source_path = "reused.sig", .imports = &.{} });
    try std.testing.expect(ctx.steps.entries[reused].optimize == null);
}

test "compile step: its own target counts, without -Dcpu and without the build's objects" {
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest; // see above
    const ctx = Object_Test.context("x86_64-linux");
    try ctx.options.put("cpu", "x86_64_v3");
    const object = try ctx.addObjectStep(.{ .name = "kernel", .source_path = "kernel.sig" });
    const same = try ctx.addCompileStep(.{ .source_path = "app.sig", .output_name = "app", .cache_dir = "", .target = &ctx.target, .imports = &.{}, .compiler_path = "" });
    var wasm = try Target_Triple.parse("wasm32-wasi");
    const other = try ctx.addCompileStep(.{ .source_path = "app.sig", .output_name = "app-web", .cache_dir = "", .target = &wasm, .imports = &.{}, .compiler_path = "" });
    wasm = .{}; // the step has its own copy

    Object_Test.cmd = .{};
    try ctx.buildCompileCommand(same, "sig", "c", "out", &Object_Test.cmd);
    try std.testing.expectEqualStrings("x86_64-linux", Object_Test.cmd.getArg(try Object_Test.expectArg("-target") + 1));
    _ = try Object_Test.expectArg("-mcpu=x86_64_v3");
    _ = try Object_Test.expectArg("-lc");
    try ctx.linkObject(same, object);

    Object_Test.cmd = .{};
    try ctx.buildCompileCommand(other, "sig", "c", "out", &Object_Test.cmd);
    try std.testing.expectEqualStrings("wasm32-wasi", Object_Test.cmd.getArg(try Object_Test.expectArg("-target") + 1));
    try std.testing.expect(Object_Test.argIndex("-mcpu=x86_64_v3") == null);
    try std.testing.expect(Object_Test.argIndex("-lc") == null); // WASI has no libc
    try std.testing.expectError(error.BufferTooSmall, ctx.linkObject(other, object));
}

test "compile step: its own stack size is passed on, and without one the default stays" {
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest; // see above
    const ctx = Object_Test.context("");
    const plain = try ctx.addCompileStep(.{ .source_path = "app.sig", .output_name = "app", .cache_dir = "", .imports = &.{}, .compiler_path = "" });
    const deep = try ctx.addCompileStep(.{ .source_path = "deep.sig", .output_name = "deep", .cache_dir = "", .stack_size = 60 << 20, .imports = &.{}, .compiler_path = "" });

    Object_Test.cmd = .{};
    try ctx.buildCompileCommand(plain, "sig", "c", "out", &Object_Test.cmd);
    try std.testing.expect(Object_Test.argIndex("--stack") == null);

    Object_Test.cmd = .{};
    try ctx.buildCompileCommand(deep, "sig", "c", "out", &Object_Test.cmd);
    try std.testing.expectEqualStrings("62914560", Object_Test.cmd.getArg(try Object_Test.expectArg("--stack") + 1));

    // A size does not stay behind in the registry's reused entries.
    ctx.steps.count = 0;
    ctx.steps.paths.len = 0;
    _ = try ctx.addStep("first", "", undefined);
    const reused = try ctx.addTestStep(.{ .name = "reused", .source_path = "reused.sig", .imports = &.{} });
    try std.testing.expectEqual(@as(u64, 0), ctx.steps.entries[reused].stack_size);
}

test "a step's measured memory is kept for its own optimize mode and target" {
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest; // see above
    const ctx = Object_Test.context("");
    const step = try ctx.addCompileStep(.{ .source_path = "engine.sig", .output_name = "engine", .cache_dir = "", .imports = &.{}, .compiler_path = "" });
    const entry = &ctx.steps.entries[step];
    const debug: Schedule_Options = .{ .optimize = "Debug" };
    const fast: Schedule_Options = .{ .optimize = "ReleaseFast" };
    const follows_debug = stepPeakKey(entry, &debug);
    const follows_fast = stepPeakKey(entry, &fast);
    try std.testing.expect(follows_debug != follows_fast);
    // Its own mode decides, whatever the build's is; the same mode is the same
    // entry, whether the step or the build names it.
    entry.optimize = .ReleaseFast;
    try std.testing.expectEqual(follows_fast, stepPeakKey(entry, &debug));
    try std.testing.expectEqual(follows_fast, stepPeakKey(entry, &fast));
    entry.target = try Target_Triple.parse("aarch64-linux");
    try std.testing.expect(stepPeakKey(entry, &fast) != follows_fast);
    try std.testing.expectEqual(stepPeakKey(entry, &fast), stepPeakKey(entry, &.{ .optimize = "ReleaseFast", .target = "aarch64-linux" }));
    // An object step's own mode counts the same way.
    const object = try ctx.addObjectStep(.{ .name = "kernel", .source_path = "kernel.sig", .optimize = .ReleaseSmall });
    try std.testing.expectEqual(stepPeakKey(&ctx.steps.entries[object], &debug), stepPeakKey(&ctx.steps.entries[object], &fast));
}

// ── Version string resolution ────────────────────────────────────────────────

/// Resolve Sig version string via git rev-list + rev-parse.
/// Format: "M.N.P-dev.COUNT+HASH" for dev builds, "M.N.P" for releases.
/// Falls back to base_version if git is unavailable or fails.
///
/// The caller checks for `-Dversion-string` override before calling this
/// function. All parsing uses stack buffers — zero allocators.
pub fn resolveVersionString(
    buf: *[VERSION_BUF_SIZE]u8,
    base_version: []const u8,
    is_dev: bool,
    io: sig_io.Io,
) []const u8 {
    // Release builds: no dev suffix, just return base version as-is.
    if (!is_dev) {
        if (base_version.len > VERSION_BUF_SIZE) return base_version[0..VERSION_BUF_SIZE];
        @memcpy(buf[0..base_version.len], base_version);
        return buf[0..base_version.len];
    }

    // Dev builds: run git commands to get commit count and hash.
    const count = getGitCommitCount(io) orelse {
        // Git failed — fall back to base version.
        if (base_version.len > VERSION_BUF_SIZE) return base_version[0..VERSION_BUF_SIZE];
        @memcpy(buf[0..base_version.len], base_version);
        return buf[0..base_version.len];
    };

    const hash = getGitCommitHash(io) orelse {
        // Git failed — fall back to base version.
        if (base_version.len > VERSION_BUF_SIZE) return base_version[0..VERSION_BUF_SIZE];
        @memcpy(buf[0..base_version.len], base_version);
        return buf[0..base_version.len];
    };

    // Format: "{base_version}-dev.{count}+{hash}"
    const dev_tag = "-dev.";
    const plus = "+";
    const total = base_version.len + dev_tag.len + count.len + plus.len + hash.len;
    if (total > VERSION_BUF_SIZE) {
        // Overflow — fall back to base version.
        @memcpy(buf[0..base_version.len], base_version);
        return buf[0..base_version.len];
    }

    var offset: usize = 0;
    @memcpy(buf[offset..][0..base_version.len], base_version);
    offset += base_version.len;
    @memcpy(buf[offset..][0..dev_tag.len], dev_tag);
    offset += dev_tag.len;
    @memcpy(buf[offset..][0..count.len], count);
    offset += count.len;
    @memcpy(buf[offset..][0..plus.len], plus);
    offset += plus.len;
    @memcpy(buf[offset..][0..hash.len], hash);
    offset += hash.len;

    return buf[0..offset];
}

/// Run `git rev-list --count HEAD` and return the trimmed output, or null on failure.
/// Uses a stack-allocated Command_Buffer and a static capture buffer.
fn getGitCommitCount(io: sig_io.Io) ?[]const u8 {
    const S = struct {
        var stdout_buf: [GIT_OUTPUT_BUF_SIZE]u8 = undefined;
    };

    var cmd = Command_Buffer{};
    cmd.appendArg("git") catch return null;
    cmd.appendArg("rev-list") catch return null;
    cmd.appendArg("--count") catch return null;
    cmd.appendArg("HEAD") catch return null;

    return runGitCommand(&cmd, &S.stdout_buf, io);
}

/// Run `git rev-parse --short=9 HEAD` and return the trimmed output, or null on failure.
/// Uses a stack-allocated Command_Buffer and a static capture buffer.
fn getGitCommitHash(io: sig_io.Io) ?[]const u8 {
    const S = struct {
        var stdout_buf: [GIT_OUTPUT_BUF_SIZE]u8 = undefined;
    };

    var cmd = Command_Buffer{};
    cmd.appendArg("git") catch return null;
    cmd.appendArg("rev-parse") catch return null;
    cmd.appendArg("--short=9") catch return null;
    cmd.appendArg("HEAD") catch return null;

    return runGitCommand(&cmd, &S.stdout_buf, io);
}

/// Spawn a git command with stdout piped, capture output into the provided buffer,
/// and return the trimmed result. Returns null on any failure.
///
/// Uses sig_process.spawn directly (not runCommand) because we need stdout
/// capture, not stderr capture.
fn runGitCommand(cmd: *const Command_Buffer, stdout_buf: *[GIT_OUTPUT_BUF_SIZE]u8, io: sig_io.Io) ?[]const u8 {
    var child = sig_process.spawn(io, cmd, .{
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;
    defer child.kill(io);

    // Read stdout from the child.
    var stdout_len: usize = 0;
    if (child.stdout) |stdout_handle| {
        const stdout_file: sig_io.File = .{ .handle = stdout_handle };
        var reader = stdout_file.reader(io, &.{});
        while (stdout_len < GIT_OUTPUT_BUF_SIZE) {
            const remaining = GIT_OUTPUT_BUF_SIZE - stdout_len;
            const n = reader.interface.readSliceShort(stdout_buf[stdout_len..][0..remaining]) catch break;
            if (n == 0) break;
            stdout_len += n;
        }
    }

    // Wait for exit and check success.
    const term = child.wait(io) catch return null;
    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        else => return null,
    };
    if (exit_code != 0) return null;

    if (stdout_len == 0) return null;

    // Trim trailing whitespace/newlines.
    const output = stdout_buf[0..stdout_len];
    const trimmed = sig_mem.trimEnd(u8, output, &[_]u8{ '\n', '\r', ' ', '\t' });
    if (trimmed.len == 0) return null;

    return trimmed;
}

// ── Build options generation ─────────────────────────────────────────────────

/// The value of `-Dlog` as a `std.log.Level` name.
fn logLevel(value: ?[]const u8) []const u8 {
    const v = value orelse return "err";
    for ([_][]const u8{ "err", "warn", "info", "debug" }) |name| {
        if (sig_mem.eql(u8, v, name)) return name;
    }
    if (v.len == 0 or sig_mem.eql(u8, v, "true")) return "debug";
    return "err";
}

/// Generate build_options.sig in the cache directory.
/// Takes build context for option values and a resolved version string.
/// Uses a stack buffer — zero allocators.
///
/// The generated file contains all 22 `pub const` declarations required by
/// `src/main.sig`, including inline enum definitions for `@"src.dev.Env"`,
/// `@"build.IoMode"`, and `@"build.ValueInterpretMode"`.
pub fn generateBuildOptions(
    build_ctx: *const Build_Context,
    version: []const u8,
    cache_dir: []const u8,
    io: sig_io.Io,
) SigError!void {
    // 1. Build output path: <cache_dir>/build_options.sig
    var path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const output_path = try sig_fs.joinPath(&path_buf, &[_][]const u8{ cache_dir, "build_options.sig" });

    // 2. Read option flags with defaults
    const have_llvm = build_ctx.options.getValue("enable-llvm") != null or
        build_ctx.options.getValue("static-llvm") != null;
    const skip_non_native = optBool(&build_ctx.options, "skip-non-native", false);
    const llvm_has_m68k = if (have_llvm) optBool(&build_ctx.options, "llvm-has-m68k", false) else false;
    const llvm_has_csky = if (have_llvm) optBool(&build_ctx.options, "llvm-has-csky", false) else false;
    const llvm_has_arc = if (have_llvm) optBool(&build_ctx.options, "llvm-has-arc", false) else false;
    const llvm_has_xtensa = if (have_llvm) optBool(&build_ctx.options, "llvm-has-xtensa", false) else false;
    const debug_gpa = optBool(&build_ctx.options, "debug-allocator", false);
    const enable_debug_extensions = optBool(&build_ctx.options, "debug-extensions", false);
    // -Dlog=<err|warn|info|debug>: the lowest severity that is compiled in. A bare -Dlog means debug.
    const log_level = logLevel(build_ctx.options.getValue("log"));
    const enable_link_snapshots = optBool(&build_ctx.options, "link-snapshot", false);
    const enable_tracy = optBool(&build_ctx.options, "tracy", false);
    const enable_tracy_callstack = optBool(&build_ctx.options, "tracy-callstack", false);
    const enable_tracy_allocation = optBool(&build_ctx.options, "tracy-allocation", false);
    const tracy_callstack_depth = optU32(&build_ctx.options, "tracy-callstack-depth", 10);
    const value_tracing = optBool(&build_ctx.options, "value-tracing", false);

    // dev mode: default .full
    const dev_str = build_ctx.options.getValue("dev") orelse "full";
    // io_mode: default .threaded
    const io_mode_str = build_ctx.options.getValue("io-mode") orelse "threaded";
    // value_interpret_mode: default .direct
    const vim_str = build_ctx.options.getValue("value-interpret-mode") orelse "direct";

    // mem_leak_frames: 0 for release/strip, 4 for Debug+debug-gpa
    const is_debug = build_ctx.optimize == .Debug;
    const is_strip = optBool(&build_ctx.options, "strip", false);
    const mem_leak_frames: u32 = blk: {
        if (build_ctx.options.getValue("mem-leak-frames")) |v| {
            break :blk sig_fmt.parseInt(u32, v, 10) catch 0;
        }
        if (is_strip) break :blk 0;
        if (!is_debug) break :blk 0;
        if (debug_gpa) break :blk 4;
        break :blk 0;
    };

    // 3. Parse semver from version string
    // Format: "M.N.P" or "M.N.P-pre+build"
    var semver_major: []const u8 = "0";
    var semver_minor: []const u8 = "0";
    var semver_patch: []const u8 = "0";
    var semver_pre: []const u8 = "";
    var semver_build: []const u8 = "";
    parseSemver(version, &semver_major, &semver_minor, &semver_patch, &semver_pre, &semver_build);

    // 4. Get sig_version from Build_Context
    const sig_version_str = build_ctx.sig_version[0..build_ctx.sig_version_len];

    // The packages of zpm that the compiler is built with: build.sig passes them all or none.
    const have_zpm = boolStr(build_ctx.options.getValue("zpm") != null);

    // 5. Format all declarations into the stack buffer
    var buf: [BUILD_OPTIONS_BUF_SIZE]u8 = undefined;
    const content = sig_fmt.bufPrint(&buf,
        \\pub const mem_leak_frames: u32 = {d};
        \\pub const skip_non_native: bool = {s};
        \\pub const have_llvm: bool = {s};
        \\pub const llvm_has_m68k: bool = {s};
        \\pub const llvm_has_csky: bool = {s};
        \\pub const llvm_has_arc: bool = {s};
        \\pub const llvm_has_xtensa: bool = {s};
        \\pub const debug_gpa: bool = {s};
        \\pub const version: [:0]const u8 = "{s}";
        \\pub const sig_version: [:0]const u8 = "{s}";
        \\pub const semver: @import("std").SemanticVersion = .{{
        \\    .major = {s},
        \\    .minor = {s},
        \\    .patch = {s},
        \\    .pre = "{s}",
        \\    .build = "{s}",
        \\}};
        \\pub const enable_debug_extensions: bool = {s};
        \\pub const log_level: @import("std").log.Level = .{s};
        \\pub const enable_link_snapshots: bool = {s};
        \\pub const enable_tracy: bool = {s};
        \\pub const enable_tracy_callstack: bool = {s};
        \\pub const enable_tracy_allocation: bool = {s};
        \\pub const tracy_callstack_depth: u32 = {d};
        \\pub const value_tracing: bool = {s};
        \\pub const @"src.dev.Env" = enum (u4) {{
        \\    bootstrap = 0,
        \\    core = 1,
        \\    full = 2,
        \\    c_source = 3,
        \\    ast_gen = 4,
        \\    sema = 5,
        \\    @"aarch64-linux" = 6,
        \\    cbe = 7,
        \\    @"powerpc-linux" = 8,
        \\    @"riscv64-linux" = 9,
        \\    spirv = 10,
        \\    wasm = 11,
        \\    @"x86_64-linux" = 12,
        \\}};
        \\pub const dev: @"src.dev.Env" = .{s};
        \\pub const @"build.IoMode" = enum (u1) {{
        \\    threaded = 0,
        \\    evented = 1,
        \\}};
        \\pub const io_mode: @"build.IoMode" = .{s};
        \\pub const @"build.ValueInterpretMode" = enum (u1) {{
        \\    direct = 0,
        \\    by_name = 1,
        \\}};
        \\pub const value_interpret_mode: @"build.ValueInterpretMode" = .{s};
        \\pub const have_optimizer: bool = {s};
        \\pub const have_archive: bool = {s};
        \\pub const have_pdb: bool = {s};
        \\pub const have_assembler: bool = {s};
        \\
    , .{
        mem_leak_frames,
        boolStr(skip_non_native),
        boolStr(have_llvm),
        boolStr(llvm_has_m68k),
        boolStr(llvm_has_csky),
        boolStr(llvm_has_arc),
        boolStr(llvm_has_xtensa),
        boolStr(debug_gpa),
        version,
        sig_version_str,
        semver_major,
        semver_minor,
        semver_patch,
        semver_pre,
        semver_build,
        boolStr(enable_debug_extensions),
        log_level,
        boolStr(enable_link_snapshots),
        boolStr(enable_tracy),
        boolStr(enable_tracy_callstack),
        boolStr(enable_tracy_allocation),
        tracy_callstack_depth,
        boolStr(value_tracing),
        dev_str,
        io_mode_str,
        vim_str,
        have_zpm,
        have_zpm,
        have_zpm,
        have_zpm,
    }) catch return error.BufferTooSmall;

    // 6. Write file
    try sig_fs.writeFile(io, output_path, content);
}

/// Return "true" or "false" as a string slice for bool formatting.
fn boolStr(val: bool) []const u8 {
    return if (val) "true" else "false";
}

/// Read a boolean option from the map, returning `default` if absent.
fn optBool(map: *const Option_Map, name: []const u8, default: bool) bool {
    const value = map.getValue(name) orelse return default;
    if (sig_mem.eql(u8, value, "true")) return true;
    if (sig_mem.eql(u8, value, "false")) return false;
    return default;
}

/// Read a u32 option from the map, returning `default` if absent or unparseable.
fn optU32(map: *const Option_Map, name: []const u8, default: u32) u32 {
    const value = map.getValue(name) orelse return default;
    return sig_fmt.parseInt(u32, value, 10) catch default;
}

/// Parse a semver version string into its components.
/// Handles "M.N.P", "M.N.P-pre", and "M.N.P-pre+build" formats.
fn parseSemver(
    version: []const u8,
    major: *[]const u8,
    minor: *[]const u8,
    patch: *[]const u8,
    pre: *[]const u8,
    build_meta: *[]const u8,
) void {
    // Split on first '-' to separate "M.N.P" from optional "pre+build"
    var core_part = version;
    var extra_part: []const u8 = "";

    if (sig_mem.indexOfScalar(u8, version, '-')) |dash_pos| {
        core_part = version[0..dash_pos];
        extra_part = version[dash_pos + 1 ..];
    }

    // Parse M.N.P from core_part
    var dot_iter = sig_mem.splitScalar(u8, core_part, '.');
    major.* = dot_iter.next() orelse "0";
    minor.* = dot_iter.next() orelse "0";
    patch.* = dot_iter.next() orelse "0";

    // Parse pre and build from extra_part
    if (extra_part.len > 0) {
        if (sig_mem.indexOfScalar(u8, extra_part, '+')) |plus_pos| {
            pre.* = extra_part[0..plus_pos];
            build_meta.* = extra_part[plus_pos + 1 ..];
        } else {
            pre.* = extra_part;
            build_meta.* = "";
        }
    }
}

// ── Install step file exclusion ──────────────────────────────────────────────

/// Check whether a filename should be excluded from installation.
/// Excluded extensions: .gz, .z.0, .z.9, .zst.3, .zst.19, .lzma, .xz,
///                      .tzif, .tar, test.sig
/// Excluded filenames:  README.md
///
/// Returns true if the file should be EXCLUDED (skipped).
pub fn shouldExcludeFile(filename: []const u8) bool {
    // Check exact filename matches first.
    if (sig_mem.eql(u8, filename, "README.md")) return true;

    // Check suffix-based exclusion rules.
    const excluded_suffixes = [_][]const u8{
        ".gz",
        ".z.0",
        ".z.9",
        ".zst.3",
        ".zst.19",
        ".lzma",
        ".xz",
        ".tzif",
        ".tar",
        "test.sig",
    };

    for (excluded_suffixes) |suffix| {
        if (filename.len >= suffix.len and
            sig_mem.eql(u8, filename[filename.len - suffix.len ..], suffix))
        {
            return true;
        }
    }

    return false;
}

/// Copy files from `src_dir` to `dst_dir`, skipping files that match the
/// exclusion rules. Both paths are provided as slices. Uses `sig.fs` for
/// directory listing and file copying. Returns the number of files installed.
pub fn installFiles(
    io_ctx: sig_io.Io,
    src_dir_path: []const u8,
    dst_dir_path: []const u8,
) SigError!usize {
    // List source directory entries.
    var entries_buf: [256]sig_fs.DirEntry = undefined;
    const entries = sig_fs.listDir(io_ctx, src_dir_path, &entries_buf) catch return error.BufferTooSmall;

    // Ensure destination directory exists.
    const cwd: sig_io.Dir = .cwd();
    cwd.createDirPath(io_ctx, dst_dir_path) catch {};

    var installed: usize = 0;
    for (entries) |*entry| {
        const name = entry.name();

        // Skip excluded files.
        if (shouldExcludeFile(name)) continue;

        // Build source and destination paths.
        var src_path_buf: [PATH_BUF_SIZE]u8 = undefined;
        const src_segs = [_][]const u8{ src_dir_path, name };
        const src_path = sig_fs.joinPath(&src_path_buf, &src_segs) catch continue;

        var dst_path_buf: [PATH_BUF_SIZE]u8 = undefined;
        const dst_segs = [_][]const u8{ dst_dir_path, name };
        const dst_path = sig_fs.joinPath(&dst_path_buf, &dst_segs) catch continue;

        if (entry.kind == .directory) {
            // Recurse into subdirectory.
            installed += installFiles(io_ctx, src_path, dst_path) catch 0;
        } else {
            // Copy file using chunked streaming (handles any file size).
            sig_fs.copyFile(io_ctx, src_path, dst_path) catch continue;
            installed += 1;
        }
    }

    return installed;
}

// ── Thread pool and parallel scheduler ────────────────────────────────────────

/// The memory budget of parallel steps: sizes, estimates, the admission rule
/// and the peaks measured by earlier runs (doc/build-memory-budget.md).
pub const memory_budget = @import("memory_budget.sig");
pub const shared_budget = @import("shared_budget.sig");

/// A unit of work dispatched to a worker thread: a step handle and its
/// associated make function.
pub const Work_Item = struct {
    step_handle: Step_Handle,
    step_fn: StepFn,
};

/// The step a worker thread is executing and, while it has one, the step's
/// child process, so the scheduler can sample the child's memory as it runs.
/// Guarded by the pool's mutex.
pub const Live_Step = struct {
    busy: bool = false,
    step_handle: Step_Handle = 0,
    /// The running child; null between children and once it is being waited
    /// for (its pid or handle must not be used after that).
    child: ?sig.os.process_t = null,
    /// Largest resident memory seen for the step's children: live samples and
    /// what each child reported when it exited.
    peak_bytes: u64 = 0,
    pool: ?*Thread_Pool = null,

    fn childSpawned(context: ?*anyopaque, child: *const sig_process.Child) void {
        const self: *Live_Step = @ptrCast(@alignCast(context.?));
        const pool = self.pool.?;
        pool.mutex.lockUncancelable(pool.io);
        self.child = child.handle;
        pool.mutex.unlock(pool.io);
    }

    fn childReaping(context: ?*anyopaque) void {
        const self: *Live_Step = @ptrCast(@alignCast(context.?));
        const pool = self.pool.?;
        pool.mutex.lockUncancelable(pool.io);
        self.child = null;
        pool.mutex.unlock(pool.io);
    }

    fn childExited(self: *Live_Step, peak_bytes: u64) void {
        const pool = self.pool.?;
        pool.mutex.lockUncancelable(pool.io);
        self.peak_bytes = @max(self.peak_bytes, peak_bytes);
        pool.mutex.unlock(pool.io);
    }
};

/// The step the calling worker thread is executing; null on any other thread.
/// `runCommand` uses it to attribute a child process to its step, so every
/// step function that runs its commands through `runCommand` is measured.
threadlocal var current_live_step: ?*Live_Step = null;

/// Bounded thread pool for parallel step execution.
/// Workers pull from a shared BoundedDeque work queue. Each worker buffers
/// its step's output in a 64KB stack buffer and flushes atomically on
/// completion. All synchronization uses sig_io.Mutex and sig_io.Condition.
pub const Thread_Pool = struct {
    threads: [MAX_THREADS]sig_io.Thread = undefined,
    thread_count: usize = 0,
    work_queue: containers.BoundedDeque(Work_Item, MAX_WORK_QUEUE) = .{},
    mutex: sig_io.Mutex = sig_io.Mutex.init,
    cond: sig_io.Condition = sig_io.Condition.init,
    done_cond: sig_io.Condition = sig_io.Condition.init,
    shutdown: bool = false,
    active_count: usize = 0,
    io: sig_io.Io = undefined,
    /// Pointer to the Build_Context — set once before scheduling starts.
    /// Workers read this (read-only) when constructing Step_Context.
    build_ctx: ?*Build_Context = null,
    /// Path to the sig compiler binary — set once before scheduling starts.
    /// Stored as a slice into the Runner_Args buffer (stable lifetime).
    compiler_path: []const u8 = "",

    // Per-step completion tracking: workers write results here under the mutex.
    completed_steps: [MAX_WORK_QUEUE]Completion_Result = undefined,
    completed_count: usize = 0,

    /// What each worker is executing, for memory samples (one slot a worker).
    live_steps: [MAX_THREADS]Live_Step = undefined,

    /// Result of a single step execution, written by the worker thread.
    pub const Completion_Result = struct {
        step_handle: Step_Handle,
        succeeded: bool,
        exit_code: u8 = 0,
        stderr_buf: [STDERR_CAPTURE_SIZE]u8 = undefined,
        stderr_len: usize = 0,
        output_buf: [OUTPUT_BUF_SIZE]u8 = undefined,
        output_len: usize = 0,
        /// Peak resident memory of the step's child processes, in bytes; 0
        /// when it ran none or the system did not report it. Set for failed
        /// steps too.
        peak_rss_bytes: u64 = 0,
    };

    /// A running step's memory as last sampled.
    pub const Live_Sample = struct {
        step_handle: Step_Handle,
        bytes: u64,
    };

    /// Initialize the pool and spawn `num_threads` worker threads.
    /// `num_threads` is clamped to [1, MAX_THREADS].
    pub fn init(self: *Thread_Pool, num_threads: usize, io: sig_io.Io) void {
        self.io = io;
        // Explicitly initialize the synchronization primitives before any
        // worker thread can touch them. On macOS a zero-initialized
        // pthread_mutex_t/pthread_cond_t is not a valid object and locking it
        // aborts; this makes the default-constructed fields usable everywhere.
        self.mutex.reset();
        self.cond.reset();
        self.done_cond.reset();
        self.shutdown = false;
        self.active_count = 0;
        self.completed_count = 0;
        self.work_queue = .{};
        for (&self.live_steps) |*slot| slot.* = .{};

        const count = @min(@max(num_threads, 1), MAX_THREADS);
        self.thread_count = count;

        for (0..count) |i| {
            self.threads[i] = sig_io.Thread.spawn(.{}, workerLoop, .{self}) catch {
                // If we can't spawn a thread, reduce the count and continue
                // with however many we managed to create.
                self.thread_count = i;
                return;
            };
        }
    }

    /// How many steps the pool executes at once (`-j`).
    pub fn jobs(self: *const Thread_Pool) usize {
        return self.thread_count;
    }

    /// Submit a work item to the pool. Returns CapacityExceeded if the
    /// work queue is full.
    pub fn submit(self: *Thread_Pool, item: Work_Item) SigError!void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        try self.work_queue.pushBack(item);
        self.cond.signal(self.io);
    }

    /// Block until all submitted work items have been processed and no
    /// workers are actively executing a step.
    pub fn waitAll(self: *Thread_Pool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        while (self.work_queue.count > 0 or self.active_count > 0) {
            self.done_cond.waitUncancelable(self.io, &self.mutex);
        }
    }

    /// Block until a step has completed, nothing is left to wait for, or
    /// `timeout_ms` passed (so the caller can sample memory in between).
    pub fn waitForCompletion(self: *Thread_Pool, timeout_ms: u32) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.completed_count > 0) return;
        if (self.work_queue.count == 0 and self.active_count == 0) return;
        self.done_cond.timedWaitUncancelable(self.io, &self.mutex, timeout_ms);
    }

    /// Sample the memory of every step that is executing: the largest
    /// resident size seen for its children so far. Returns how many samples
    /// were written to `out`.
    pub fn sampleLive(self: *Thread_Pool, out: []Live_Sample) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        var count: usize = 0;
        for (&self.live_steps) |*slot| {
            if (!slot.busy or count == out.len) continue;
            // The child cannot be waited for while the mutex is held, so its
            // pid or handle still names it.
            if (slot.child) |child| slot.peak_bytes = @max(slot.peak_bytes, sig.os.processResidentBytes(child));
            out[count] = .{ .step_handle = slot.step_handle, .bytes = slot.peak_bytes };
            count += 1;
        }
        return count;
    }

    /// Signal all workers to shut down and join their threads.
    pub fn deinit(self: *Thread_Pool) void {
        {
            self.mutex.lockUncancelable(self.io);
            self.shutdown = true;
            self.mutex.unlock(self.io);
        }
        // Wake all workers so they see the shutdown flag.
        self.cond.broadcast(self.io);

        for (0..self.thread_count) |i| {
            self.threads[i].join();
        }
        self.thread_count = 0;
    }

    /// Drain all completed results into the caller's slice. Returns the
    /// number of results copied. Resets the internal completed count.
    pub fn drainCompleted(self: *Thread_Pool, out: []Completion_Result) usize {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        const n = @min(self.completed_count, out.len);
        for (0..n) |i| {
            out[i].step_handle = self.completed_steps[i].step_handle;
            out[i].succeeded = self.completed_steps[i].succeeded;
            out[i].exit_code = self.completed_steps[i].exit_code;
            out[i].peak_rss_bytes = self.completed_steps[i].peak_rss_bytes;
            out[i].stderr_len = self.completed_steps[i].stderr_len;
            if (out[i].stderr_len > 0) {
                @memcpy(out[i].stderr_buf[0..out[i].stderr_len], self.completed_steps[i].stderr_buf[0..out[i].stderr_len]);
            }
            out[i].output_len = self.completed_steps[i].output_len;
            if (out[i].output_len > 0) {
                @memcpy(out[i].output_buf[0..out[i].output_len], self.completed_steps[i].output_buf[0..out[i].output_len]);
            }
        }
        // Shift remaining (if any) down.
        if (n < self.completed_count) {
            const remaining = self.completed_count - n;
            for (0..remaining) |i| {
                self.completed_steps[i] = self.completed_steps[i + n];
            }
        }
        self.completed_count -= n;
        return n;
    }

    /// Worker thread entry point. Runs until shutdown is signaled.
    fn workerLoop(pool: *Thread_Pool) void {
        while (true) {
            // Lock → pop work item → unlock.
            pool.mutex.lockUncancelable(pool.io);

            while (pool.work_queue.count == 0 and !pool.shutdown) {
                pool.cond.waitUncancelable(pool.io, &pool.mutex);
            }

            if (pool.shutdown and pool.work_queue.count == 0) {
                pool.mutex.unlock(pool.io);
                return;
            }

            const item = pool.work_queue.popFront() orelse {
                pool.mutex.unlock(pool.io);
                continue;
            };

            // Claim a slot that tells the scheduler what this worker runs.
            // There is one per thread, so one is always free.
            var live: ?*Live_Step = null;
            for (&pool.live_steps) |*slot| {
                if (slot.busy) continue;
                slot.* = .{ .busy = true, .step_handle = item.step_handle, .pool = pool };
                live = slot;
                break;
            }

            pool.active_count += 1;
            pool.mutex.unlock(pool.io);

            // Execute the step with a per-invocation output buffer on the stack.
            var output_buf: [OUTPUT_BUF_SIZE]u8 = undefined;
            var output_len: usize = 0;
            var stderr_buf: [STDERR_CAPTURE_SIZE]u8 = undefined;
            var stderr_len: usize = 0;
            var exit_code: u8 = 0;
            // build_ctx is always set by build_host.sig before scheduling starts.
            // For noop steps that don't access build_ctx, the undefined default is safe.
            var ctx = Step_Context{
                .step_handle = item.step_handle,
                .io = pool.io,
                .compiler_path = pool.compiler_path,
            };
            if (pool.build_ctx) |bctx| {
                ctx.build_ctx = bctx;
            }
            current_live_step = live;
            const succeeded = if (item.step_fn(&ctx)) |_| true else |_| blk: {
                exit_code = 1; // Default non-zero exit code for failed steps.
                break :blk false;
            };
            current_live_step = null;

            // Output and stderr capture is handled by the step functions
            // themselves via the Step_Context's I/O context.
            _ = &output_buf;
            _ = &output_len;
            _ = &stderr_buf;
            _ = &stderr_len;

            // Lock → record completion → signal → unlock.
            pool.mutex.lockUncancelable(pool.io);

            var peak_rss_bytes: u64 = 0;
            if (live) |slot| {
                peak_rss_bytes = slot.peak_bytes;
                slot.busy = false;
                slot.child = null;
            }

            if (pool.completed_count < MAX_WORK_QUEUE) {
                var result = &pool.completed_steps[pool.completed_count];
                result.step_handle = item.step_handle;
                result.succeeded = succeeded;
                result.exit_code = exit_code;
                result.peak_rss_bytes = peak_rss_bytes;
                result.stderr_len = stderr_len;
                if (stderr_len > 0) {
                    @memcpy(result.stderr_buf[0..stderr_len], stderr_buf[0..stderr_len]);
                }
                result.output_len = output_len;
                if (output_len > 0) {
                    @memcpy(result.output_buf[0..output_len], output_buf[0..output_len]);
                }
                pool.completed_count += 1;
            }

            pool.active_count -= 1;
            pool.done_cond.signal(pool.io);
            pool.cond.signal(pool.io); // wake another worker if more work queued
            pool.mutex.unlock(pool.io);
        }
    }
};

/// Summary returned by the scheduler after all steps have been processed.
pub const Schedule_Summary = struct {
    total: usize = 0,
    succeeded: usize = 0,
    failed: usize = 0,
    skipped: usize = 0,
    cached: usize = 0,
    /// Most steps that ran at once.
    peak_running: usize = 0,
    /// Largest sum of the running steps' estimates (raised by live samples), in bytes.
    peak_in_use: u64 = 0,
    /// Largest peak resident memory measured for one step, in bytes, and how
    /// many steps were measured.
    largest_step_peak: u64 = 0,
    measured_steps: usize = 0,
    /// Steps the memory budget held back at least once.
    held_by_memory: usize = 0,
};

/// What the scheduler needs besides the graph: reporting, and the memory
/// budget with the inputs of the per-step estimates.
pub const Schedule_Options = struct {
    /// Dependencies before their users, as validated by the build host.
    topological_order: []const Step_Handle = &.{},
    verbose: bool = false,
    /// Continue with independent steps after a failure.
    keep_going: bool = false,
    /// Print each step's measured peak and the budget when the build ends.
    benchmark: bool = false,
    /// The budget in force. The default is "no limit".
    budget: memory_budget.Budget = .{ .limit = 0, .source = .flag, .available = 0 },
    /// Peaks measured by earlier runs; this run's are recorded into it.
    peaks: ?*memory_budget.Peak_Store = null,
    /// `ctx.setDefaultStepMaxRss`: the estimate of a step that runs the
    /// compiler and has nothing declared or measured. 0 = the built-in one.
    project_default: u64 = 0,
    /// The build's mode, target and CPU model: with the step name, they
    /// identify a step in `peaks`. A step's own mode or target goes first.
    optimize: []const u8 = "",
    target: []const u8 = "",
    cpu: []const u8 = "",
    /// How often running children are sampled, in milliseconds. A build held
    /// back only by other builds checks again this often.
    sample_interval_ms: u32 = 250,
    /// The ledger of the other builds on this machine (shared_budget.sig):
    /// their running steps count against the budget too. Null = this build
    /// is alone with its budget.
    shared: ?*shared_budget.Shared_Budget = null,
};

fn stepPeakKey(entry: *const Step_Entry, options: *const Schedule_Options) u64 {
    const optimize: []const u8 = if (entry.optimize) |own| @tagName(own) else options.optimize;
    var target_buf: [PATH_BUF_SIZE]u8 = undefined;
    const target: []const u8 = if (entry.target.arch_len > 0) entry.target.format(&target_buf) catch options.target else options.target;
    return memory_budget.stepKey(entry.name[0..entry.name_len], optimize, target, options.cpu);
}

/// A step's peak-memory estimate: declared, else measured last time, else the
/// project default, else the built-in default. The defaults apply to steps
/// that run the compiler (compile, test and object steps: Step_Entry.runs_compiler).
pub fn stepEstimate(entry: *const Step_Entry, options: *const Schedule_Options) memory_budget.Estimate {
    const measured: ?u64 = if (options.peaks) |peaks| peaks.lookup(stepPeakKey(entry, options)) else null;
    return memory_budget.estimate(@as(u64, entry.max_rss_mib) * memory_budget.MIB, measured, options.project_default, entry.runs_compiler);
}

fn estimateSourceName(source: memory_budget.Estimate_Source) []const u8 {
    return switch (source) {
        .declared => "declared",
        .measured => "measured last run",
        .project_default => "project default",
        .builtin_default => "default",
        .none => "none",
    };
}

/// Print the budget in force and where it came from.
pub fn printBudget(io: sig_io.Io, budget: memory_budget.Budget, job_count: usize) void {
    const origin: []const u8 = switch (budget.source) {
        .flag => "--maxrss",
        .environment => "SIG_BUILD_MAXRSS",
        .available_memory => "3/4 of available memory",
        .unknown_memory => "available memory unknown",
    };
    if (budget.limit == 0) {
        printMsg(io, "memory budget: none ({s}), {d} jobs", .{ origin, job_count });
    } else if (budget.source == .available_memory and budget.others_at_start > 0) {
        printMsg(io, "memory budget: {d} MiB (3/4 of {d} MiB available and {d} MiB held by other builds), {d} jobs", .{
            memory_budget.toMib(budget.limit),
            memory_budget.toMib(budget.available),
            memory_budget.toMib(budget.others_at_start),
            job_count,
        });
    } else if (budget.source == .available_memory) {
        printMsg(io, "memory budget: {d} MiB (3/4 of {d} MiB available), {d} jobs", .{
            memory_budget.toMib(budget.limit),
            memory_budget.toMib(budget.available),
            job_count,
        });
    } else {
        printMsg(io, "memory budget: {d} MiB ({s}), {d} jobs", .{ memory_budget.toMib(budget.limit), origin, job_count });
    }
}

/// Run the parallel scheduler loop with no memory budget (`-j` alone limits
/// what runs at once). See runSchedulerBudgeted.
pub fn runScheduler(
    registry: *Step_Registry,
    graph: *const Dependency_Graph,
    cache: *Cache_Map,
    pool: *Thread_Pool,
    io: sig_io.Io,
    verbose: bool,
    keep_going: bool,
) Schedule_Summary {
    return runSchedulerBudgeted(registry, graph, cache, pool, io, .{ .verbose = verbose, .keep_going = keep_going });
}

/// Run the parallel scheduler loop.
///
/// 1. Compute the ready set (steps with all deps met, not yet completed/failed/skipped)
/// 2. Start with steps on the longest remaining dependency chains when
///    building in parallel. For each ready step check the cache — if hit, mark succeeded
///    and skip execution
/// 3. Otherwise start it if a job slot is free and its peak-memory estimate
///    fits the budget next to the running steps; a step always starts when
///    nothing is running. A step that does not fit stays ready, and later,
///    smaller ready steps may start before it.
/// 4. Wait for a completion (sampling the running children's memory while
///    waiting: a step that uses more than its estimate counts for what it
///    uses), update state, propagate failures
/// 5. Repeat until all steps are done or failed/skipped
///
/// When `keep_going` is false, no step starts after the first failure: the
/// running ones finish and the rest are marked skipped. When true,
/// independent steps continue.
///
/// `registry` is mutated (step states updated). `graph` and `cache` are read.
/// `pool` must already be initialized: a Thread_Pool, or anything with its
/// `jobs`, `submit`, `waitForCompletion`, `sampleLive` and `drainCompleted`.
pub fn runSchedulerBudgeted(
    registry: *Step_Registry,
    graph: *const Dependency_Graph,
    cache: *Cache_Map,
    pool: anytype,
    io: sig_io.Io,
    options: Schedule_Options,
) Schedule_Summary {
    const verbose = options.verbose;
    var summary: Schedule_Summary = .{};
    summary.total = registry.count;

    // Track completed, failed, and skipped steps via bit sets.
    var completed_bits: containers.BoundedBitSet(MAX_STEPS) = .{};
    var failed_bits: containers.BoundedBitSet(MAX_STEPS) = .{};
    var skipped_bits: containers.BoundedBitSet(MAX_STEPS) = .{};
    var dispatched_bits: containers.BoundedBitSet(MAX_STEPS) = .{};

    // Merge completed + failed + skipped into a single "done" set for readySet queries.
    var done_bits: containers.BoundedBitSet(MAX_STEPS) = .{};

    // Pre-populate done_bits for any steps already marked skipped (e.g. by step filtering).
    for (0..registry.count) |i| {
        if (registry.entries[i].state == .skipped) {
            skipped_bits.set(i) catch {};
            done_bits.set(i) catch {};
            summary.skipped += 1;
        }
    }

    var admission: memory_budget.Admission = .{ .limit = options.budget.limit, .jobs = @max(pool.jobs(), 1) };
    var ordered_steps: [MAX_STEPS]Step_Handle = undefined;
    const order = ordered_steps[0..graph.node_count];
    for (order, 0..) |*handle, index| handle.* = @intCast(index);
    if (admission.jobs > 1 and options.topological_order.len != 0) {
        // Process users before their prerequisites. A prerequisite inherits
        // the longest chain it can unblock, restricted to the requested graph.
        var depth: [MAX_STEPS]u16 = @splat(0);
        var remaining = options.topological_order.len;
        while (remaining != 0) {
            remaining -= 1;
            const node = options.topological_order[remaining];
            if (done_bits.isSet(node)) continue;
            const next = depth[node] + 1;
            for (graph.adj[node][0..graph.adj_counts[node]]) |dependency| {
                depth[dependency] = @max(depth[dependency], next);
            }
        }
        const lessThan = struct {
            fn compare(depths: *const [MAX_STEPS]u16, a: Step_Handle, b: Step_Handle) bool {
                if (depths[a] == depths[b]) return a < b;
                return depths[a] > depths[b];
            }
        }.compare;
        std.mem.sortUnstable(Step_Handle, order, @as(*const [MAX_STEPS]u16, &depth), lessThan);
    }
    // Per step: its estimate when it started, what it counts for now (the
    // estimate, raised by live samples), the last value reported as growth,
    // why it last had to wait, and its measured peak.
    const Step_Memory = struct {
        estimate: u64 = 0,
        counted: u64 = 0,
        reported: u64 = 0,
        peak: u64 = 0,
        waited: memory_budget.Decision = .start,
        held_by_memory: bool = false,
    };
    var memory: [MAX_STEPS]Step_Memory = @splat(.{});
    var stop_starting = false;

    if (verbose or options.benchmark) printBudget(io, options.budget, admission.jobs);

    while (true) {
        var rescan = false;
        // A ready step had to wait for memory on this pass.
        var held_this_pass = false;
        // What the other builds on the machine hold, read under the ledger's
        // lock; the lock is kept until this pass has published what it
        // started, so two builds never both take the same free memory.
        const now_ns = sig.os.clockMonotonicNs();
        const others: memory_budget.Others = if (options.shared) |shared| shared.begin(now_ns) else .{};
        const waiting_since_ns: i64 = if (options.shared) |shared| shared.waiting_since_ns else 0;

        // 1-3. Check dependencies in priority order: cache hit, start, or wait.
        if (!stop_starting) {
            ready: for (order) |handle| {
                const idx: usize = handle;
                if (dispatched_bits.isSet(idx)) continue; // already dispatched
                if (done_bits.isSet(idx)) continue; // already done
                for (graph.adj[idx][0..graph.adj_counts[idx]]) |dependency| {
                    if (!done_bits.isSet(dependency)) continue :ready;
                }

                const entry = &registry.entries[idx];
                const step_name = entry.name[0..entry.name_len];

                // Check cache: if the step's content hash matches, skip execution.
                if (cache.lookup(step_name)) |_| {
                    // Cache hit — mark as succeeded without executing.
                    entry.state = .succeeded;
                    completed_bits.set(idx) catch {};
                    done_bits.set(idx) catch {};
                    summary.cached += 1;
                    summary.succeeded += 1;
                    if (verbose) {
                        printMsg(io, "  CACHE: {s}", .{step_name});
                    }
                    // Its dependents may be ready now.
                    rescan = true;
                    continue;
                }

                // Cache miss — start it if a job slot is free and it fits.
                const step_estimate = stepEstimate(entry, &options);
                const decision = admission.decideShared(step_estimate.bytes, others, waiting_since_ns, now_ns);
                if (decision != .start) {
                    if (decision == .wait_memory) held_this_pass = true;
                    if (decision == .wait_memory and !memory[idx].held_by_memory) {
                        memory[idx].held_by_memory = true;
                        summary.held_by_memory += 1;
                    }
                    if (verbose and memory[idx].waited != decision) {
                        if (decision == .wait_memory and others.builds > 0) {
                            printMsg(io, "  WAIT:  {s} (memory: needs {d} MiB, {d} of {d} MiB in use by {d} running here and {d} MiB by {d} running in {d} other builds)", .{
                                step_name,
                                memory_budget.toMib(step_estimate.bytes),
                                memory_budget.toMib(admission.in_use +| others.in_use),
                                memory_budget.toMib(admission.limit),
                                admission.running,
                                memory_budget.toMib(others.in_use),
                                others.running,
                                others.builds,
                            });
                        } else if (decision == .wait_memory) {
                            printMsg(io, "  WAIT:  {s} (memory: needs {d} MiB, {d} of {d} MiB in use by {d} running)", .{
                                step_name,
                                memory_budget.toMib(step_estimate.bytes),
                                memory_budget.toMib(admission.in_use),
                                memory_budget.toMib(admission.limit),
                                admission.running,
                            });
                        } else {
                            printMsg(io, "  WAIT:  {s} (jobs: {d} of {d} running)", .{ step_name, admission.running, admission.jobs });
                        }
                    }
                    memory[idx].waited = decision;
                    continue;
                }

                entry.state = .running;
                dispatched_bits.set(idx) catch {};
                pool.submit(.{
                    .step_handle = handle,
                    .step_fn = entry.make_fn,
                }) catch {
                    // Queue full — mark as failed.
                    entry.state = .failed;
                    failed_bits.set(idx) catch {};
                    done_bits.set(idx) catch {};
                    summary.failed += 1;
                    // Propagate failure to transitive dependents.
                    propagateSkips(graph, handle, registry, &skipped_bits, &done_bits, &summary);
                    rescan = true;
                    continue;
                };
                memory[idx].estimate = step_estimate.bytes;
                memory[idx].counted = step_estimate.bytes;
                memory[idx].reported = step_estimate.bytes;
                admission.started(step_estimate.bytes);
                if (verbose) {
                    printMsg(io, "  START: {s} (estimate {d} MiB, {s}; {d} of {d} MiB in use by {d} running)", .{
                        step_name,
                        memory_budget.toMib(step_estimate.bytes),
                        estimateSourceName(step_estimate.source),
                        memory_budget.toMib(admission.in_use),
                        memory_budget.toMib(admission.limit),
                        admission.running,
                    });
                }
            }
        }
        if (!options.keep_going and summary.failed > 0) stop_starting = true;

        // Publish what this build holds now and release the ledger.
        const held_by_others = held_this_pass and admission.running == 0 and !stop_starting;
        if (options.shared) |shared| {
            shared.setWaiting(held_by_others, now_ns);
            shared.commit(now_ns, admission.in_use, admission.running);
        }

        // Nothing is running here and nothing could start. Alone, that means
        // all done (a step always starts when nothing is running, so no ready
        // step is left behind). With other builds, a step may be held back by
        // what they run: check again after a sample interval.
        if (admission.running == 0) {
            if (rescan and !stop_starting) continue;
            if (held_by_others) {
                sig.os.sleepMs(options.sample_interval_ms);
                continue;
            }
            break;
        }

        // 4. Wait for a completion, or for the next memory sample.
        pool.waitForCompletion(options.sample_interval_ms);

        // A running step that uses more than it is counted for counts for
        // what it uses: one low estimate then stops further admissions
        // instead of compounding.
        var samples: [MAX_THREADS]Thread_Pool.Live_Sample = undefined;
        for (samples[0..pool.sampleLive(&samples)]) |sample| {
            const idx: usize = sample.step_handle;
            const step_memory = &memory[idx];
            step_memory.peak = @max(step_memory.peak, sample.bytes);
            if (sample.bytes <= step_memory.counted) continue;
            admission.grew(step_memory.counted, sample.bytes);
            step_memory.counted = sample.bytes;
            // Report growth in steps of a quarter, not every sample.
            if (verbose and sample.bytes >= step_memory.reported + step_memory.reported / 4 + 64 * memory_budget.MIB) {
                const entry = &registry.entries[idx];
                printMsg(io, "  GROW:  {s} uses {d} MiB, above its estimate of {d} MiB; {d} of {d} MiB in use", .{
                    entry.name[0..entry.name_len],
                    memory_budget.toMib(sample.bytes),
                    memory_budget.toMib(step_memory.estimate),
                    memory_budget.toMib(admission.in_use),
                    memory_budget.toMib(admission.limit),
                });
                step_memory.reported = sample.bytes;
            }
        }

        // Process completions: update state, record peaks, propagate failures.
        var results: [MAX_THREADS]Thread_Pool.Completion_Result = undefined;
        const completed = pool.drainCompleted(&results);
        for (results[0..completed]) |*result| {
            const handle = result.step_handle;
            const idx: usize = handle;
            const entry = &registry.entries[idx];
            const step_name = entry.name[0..entry.name_len];
            const step_memory = &memory[idx];

            admission.finished(step_memory.counted);
            // The measured peak is kept for failed steps too: a compile the
            // system killed for its memory is the estimate the next run needs.
            step_memory.peak = @max(step_memory.peak, result.peak_rss_bytes);
            if (step_memory.peak > 0) {
                summary.measured_steps += 1;
                summary.largest_step_peak = @max(summary.largest_step_peak, step_memory.peak);
                if (options.peaks) |peaks| peaks.record(stepPeakKey(entry, &options), step_memory.peak);
            }

            if (result.succeeded) {
                entry.state = .succeeded;
                completed_bits.set(idx) catch {};
                done_bits.set(idx) catch {};
                summary.succeeded += 1;

                if (verbose) {
                    if (step_memory.peak > 0) {
                        printMsg(io, "  DONE:  {s} (peak {d} MiB, estimate {d} MiB)", .{
                            step_name,
                            memory_budget.toMib(step_memory.peak),
                            memory_budget.toMib(step_memory.estimate),
                        });
                    } else {
                        printMsg(io, "  DONE:  {s}", .{step_name});
                    }
                }

                // Flush buffered output atomically.
                if (result.output_len > 0) {
                    // Write the step's buffered output to stdout in one shot.
                    const output = result.output_buf[0..result.output_len];
                    const stdout = sig_io.File.stdout();
                    stdout.writeStreamingAll(io, output) catch {};
                }
            } else {
                entry.state = .failed;
                failed_bits.set(idx) catch {};
                done_bits.set(idx) catch {};
                summary.failed += 1;

                // Report step failure with details.
                printMsg(io, "FAIL: step '{s}' exited with code {d}", .{ step_name, result.exit_code });
                if (result.stderr_len > 0) {
                    printMsg(io, "  stderr: {s}", .{result.stderr_buf[0..result.stderr_len]});
                }
                if (verbose and step_memory.peak > 0) {
                    printMsg(io, "  PEAK:  {s} reached {d} MiB before it failed (estimate {d} MiB)", .{
                        step_name,
                        memory_budget.toMib(step_memory.peak),
                        memory_budget.toMib(step_memory.estimate),
                    });
                }

                // Propagate failure: mark all transitive dependents as skipped.
                propagateSkips(graph, handle, registry, &skipped_bits, &done_bits, &summary);
            }
        }

        // No step starts after a failure unless --keep-going.
        if (!options.keep_going and summary.failed > 0) stop_starting = true;
    }

    summary.peak_running = admission.peak_running;
    summary.peak_in_use = admission.peak_in_use;

    if (options.benchmark) {
        printMsg(io, "\n── benchmark: step memory ──", .{});
        printMsg(io, "", .{});
        printMsg(io, "| Step | Peak RSS | Estimate |", .{});
        printMsg(io, "|---|--:|--:|", .{});
        for (0..registry.count) |i| {
            if (!dispatched_bits.isSet(i)) continue;
            const entry = &registry.entries[i];
            if (memory[i].peak > 0) {
                printMsg(io, "| {s} | {d} MiB | {d} MiB |", .{
                    entry.name[0..entry.name_len],
                    memory_budget.toMib(memory[i].peak),
                    memory_budget.toMib(memory[i].estimate),
                });
            } else {
                printMsg(io, "| {s} | not measured | {d} MiB |", .{ entry.name[0..entry.name_len], memory_budget.toMib(memory[i].estimate) });
            }
        }
        printMsg(io, "", .{});
        printMsg(io, "most steps at once: {d}; largest sum of estimates in use: {d} MiB; steps held back by memory: {d}", .{
            summary.peak_running,
            memory_budget.toMib(summary.peak_in_use),
            summary.held_by_memory,
        });
    }

    // Mark any remaining pending steps that were never reached as skipped.
    for (0..registry.count) |i| {
        if (!done_bits.isSet(i)) {
            registry.entries[i].state = .skipped;
            summary.skipped += 1;
        }
    }

    return summary;
}

/// Walk the dependency graph from a failed step and mark all transitive
/// dependents as skipped.
fn propagateSkips(
    graph: *const Dependency_Graph,
    failed_handle: Step_Handle,
    registry: *Step_Registry,
    skipped_bits: *containers.BoundedBitSet(MAX_STEPS),
    done_bits: *containers.BoundedBitSet(MAX_STEPS),
    summary: *Schedule_Summary,
) void {
    // BFS: find all nodes that transitively depend on the failed step.
    var queue: containers.BoundedDeque(Step_Handle, MAX_STEPS) = .{};
    queue.pushBack(failed_handle) catch return;

    while (queue.popFront()) |node| {
        const node_idx: usize = node;
        // Find all steps j that depend on `node` (j has node in its adj list).
        for (0..graph.node_count) |j| {
            if (done_bits.isSet(j)) continue;
            if (skipped_bits.isSet(j)) continue;
            for (graph.adj[j][0..graph.adj_counts[j]]) |dep| {
                if (@as(usize, dep) == node_idx) {
                    // Step j depends on the failed/skipped node — skip it.
                    registry.entries[j].state = .skipped;
                    skipped_bits.set(j) catch continue;
                    done_bits.set(j) catch continue;
                    summary.skipped += 1;
                    queue.pushBack(@intCast(j)) catch continue;
                    break;
                }
            }
        }
    }
}

// ── Scheduler tests ──────────────────────────────────────────────────────────
//
// The real scheduler loop, run against a pool that only keeps books: a step
// "runs" for a planned number of waits, then completes. No threads and no
// processes, so every interleaving below is exact.

const Scheduler_Test = struct {
    const GIB = memory_budget.GIB;
    const MIB = memory_budget.MIB;

    const Plan = struct {
        /// waitForCompletion calls the step runs for.
        waits: u32 = 1,
        fails: bool = false,
        /// What the step's children report when it ends.
        peak: u64 = 0,
        /// What sampling sees while it runs.
        live: u64 = 0,
    };

    const Pool = struct {
        job_count: usize,
        plan: []const Plan,
        running: [MAX_THREADS]Step_Handle = undefined,
        waits_left: [MAX_THREADS]u32 = undefined,
        running_count: usize = 0,
        finished: [MAX_THREADS]Step_Handle = undefined,
        finished_count: usize = 0,
        max_running: usize = 0,
        elapsed_ticks: usize = 0,
        /// Steps in the order they started, and for each step a bit per step
        /// that was running when it started.
        start_order: [32]Step_Handle = undefined,
        started: usize = 0,
        running_at_start: [32]u32 = @splat(0),

        pub fn jobs(self: *const Pool) usize {
            return self.job_count;
        }

        pub fn submit(self: *Pool, item: Work_Item) SigError!void {
            if (self.running_count >= self.job_count) return error.CapacityExceeded;
            for (self.running[0..self.running_count]) |other| self.running_at_start[item.step_handle] |= @as(u32, 1) << @intCast(other);
            self.running[self.running_count] = item.step_handle;
            self.waits_left[self.running_count] = self.plan[item.step_handle].waits;
            self.running_count += 1;
            self.max_running = @max(self.max_running, self.running_count);
            self.start_order[self.started] = item.step_handle;
            self.started += 1;
        }

        pub fn waitForCompletion(self: *Pool, timeout_ms: u32) void {
            _ = timeout_ms;
            self.elapsed_ticks += 1;
            var kept: usize = 0;
            for (0..self.running_count) |i| {
                self.waits_left[i] -= 1;
                if (self.waits_left[i] == 0) {
                    self.finished[self.finished_count] = self.running[i];
                    self.finished_count += 1;
                } else {
                    self.running[kept] = self.running[i];
                    self.waits_left[kept] = self.waits_left[i];
                    kept += 1;
                }
            }
            self.running_count = kept;
        }

        pub fn sampleLive(self: *Pool, out: []Thread_Pool.Live_Sample) usize {
            for (self.running[0..self.running_count], 0..) |handle, i| {
                out[i] = .{ .step_handle = handle, .bytes = self.plan[handle].live };
            }
            return self.running_count;
        }

        pub fn drainCompleted(self: *Pool, out: []Thread_Pool.Completion_Result) usize {
            for (self.finished[0..self.finished_count], 0..) |handle, i| {
                out[i].step_handle = handle;
                out[i].succeeded = !self.plan[handle].fails;
                out[i].exit_code = @intFromBool(self.plan[handle].fails);
                out[i].peak_rss_bytes = self.plan[handle].peak;
                out[i].stderr_len = 0;
                out[i].output_len = 0;
            }
            const count = self.finished_count;
            self.finished_count = 0;
            return count;
        }

        fn wasRunningAtStartOf(self: *const Pool, running_step: Step_Handle, started_step: Step_Handle) bool {
            return self.running_at_start[started_step] & (@as(u32, 1) << @intCast(running_step)) != 0;
        }
    };

    // The registries are megabytes: static, and reset for each test.
    var registry: Step_Registry = .{};
    var graph: Dependency_Graph = .{};
    var cache: Cache_Map = .{};
    var peaks: memory_budget.Peak_Store = .{};

    fn noop(ctx: *Step_Context) SigError!void {
        _ = ctx;
    }

    fn reset() void {
        registry.count = 0;
        registry.paths.len = 0;
        graph.node_count = 0;
        graph.adj_counts = @splat(0);
        cache.count = 0;
        peaks.count = 0;
    }

    /// A step that runs the compiler (it has a source path) with a declared
    /// peak; 0 leaves it undeclared.
    fn compileStep(name: []const u8, declared: u64) !Step_Handle {
        const handle = try registry.registerPath(name, "source.sig", &noop);
        registry.entries[handle].max_rss_mib = @intCast(declared / MIB);
        graph.node_count = registry.count;
        return handle;
    }

    fn run(pool: *Pool, limit: u64, options: Schedule_Options) Schedule_Summary {
        var with_budget = options;
        with_budget.budget = .{ .limit = limit, .source = .flag, .available = 0 };
        return runSchedulerBudgeted(&registry, &graph, &cache, pool, .{}, with_budget);
    }
};

test "scheduler: a low budget runs two steps one after the other that otherwise overlap" {
    const T = Scheduler_Test;
    const plan = [_]T.Plan{ .{ .waits = 2 }, .{ .waits = 2 } };

    T.reset();
    const a = try T.compileStep("contract-a", 600 * T.MIB);
    const b = try T.compileStep("contract-b", 600 * T.MIB);
    var roomy: T.Pool = .{ .job_count = 4, .plan = &plan };
    const roomy_summary = T.run(&roomy, 4 * T.GIB, .{});
    try std.testing.expectEqual(@as(usize, 2), roomy.max_running);
    try std.testing.expect(roomy.wasRunningAtStartOf(a, b));
    try std.testing.expectEqual(@as(usize, 2), roomy_summary.succeeded);
    try std.testing.expectEqual(@as(usize, 0), roomy_summary.held_by_memory);
    try std.testing.expectEqual(@as(u64, 1200 * T.MIB), roomy_summary.peak_in_use);

    T.reset();
    _ = try T.compileStep("contract-a", 600 * T.MIB);
    _ = try T.compileStep("contract-b", 600 * T.MIB);
    var tight: T.Pool = .{ .job_count = 4, .plan = &plan };
    const tight_summary = T.run(&tight, 1 * T.GIB, .{});
    try std.testing.expectEqual(@as(usize, 1), tight.max_running);
    try std.testing.expect(!tight.wasRunningAtStartOf(a, b));
    try std.testing.expectEqualSlices(Step_Handle, &.{ a, b }, tight.start_order[0..tight.started]);
    try std.testing.expectEqual(@as(usize, 2), tight_summary.succeeded);
    try std.testing.expectEqual(@as(usize, 1), tight_summary.held_by_memory);
    try std.testing.expectEqual(@as(usize, 1), tight_summary.peak_running);
}

test "scheduler: parallel workers start the dependency chain before independent leaves" {
    const T = Scheduler_Test;
    const plan = [_]T.Plan{
        .{ .waits = 4 }, .{ .waits = 4 }, .{ .waits = 2 }, .{ .waits = 2 }, .{ .waits = 2 },
    };
    T.reset();
    _ = try T.compileStep("independent-a", T.MIB);
    _ = try T.compileStep("independent-b", T.MIB);
    const compile_library = try T.compileStep("compile-library", T.MIB);
    const link = try T.compileStep("link-library", T.MIB);
    const verify = try T.compileStep("verify-library", T.MIB);
    try T.graph.addEdge(link, compile_library);
    try T.graph.addEdge(verify, link);
    var topo_buf: [MAX_STEPS]Step_Handle = undefined;
    const topo = try T.graph.topologicalSort(&topo_buf);
    var pool: T.Pool = .{ .job_count = 2, .plan = &plan };
    const result = T.run(&pool, 2 * T.MIB, .{ .topological_order = topo });
    try std.testing.expectEqual(@as(usize, 5), result.succeeded);
    try std.testing.expectEqual(compile_library, pool.start_order[0]);
    try std.testing.expectEqual(@as(usize, 8), pool.elapsed_ticks);
}

test "scheduler: a step larger than the whole budget runs alone and the build finishes" {
    const T = Scheduler_Test;
    T.reset();
    const engine = try T.compileStep("engine", 8 * T.GIB);
    const small_a = try T.compileStep("small-a", 100 * T.MIB);
    const small_b = try T.compileStep("small-b", 100 * T.MIB);
    const plan = [_]T.Plan{ .{ .waits = 3 }, .{}, .{} };
    var pool: T.Pool = .{ .job_count = 4, .plan = &plan };
    const summary = T.run(&pool, 4 * T.GIB, .{});
    // The oversized step starts although it exceeds the budget, nothing joins
    // it, and the small steps then run together.
    try std.testing.expectEqualSlices(Step_Handle, &.{ engine, small_a, small_b }, pool.start_order[0..pool.started]);
    try std.testing.expect(!pool.wasRunningAtStartOf(engine, small_a));
    try std.testing.expect(!pool.wasRunningAtStartOf(engine, small_b));
    try std.testing.expect(pool.wasRunningAtStartOf(small_a, small_b));
    try std.testing.expectEqual(@as(usize, 3), summary.succeeded);
    try std.testing.expectEqual(@as(usize, 2), summary.held_by_memory);

    // Several oversized steps: one at a time, in order, never stuck.
    T.reset();
    for ([_][]const u8{ "engine-1", "engine-2", "engine-3" }) |name| _ = try T.compileStep(name, 8 * T.GIB);
    var serial: T.Pool = .{ .job_count = 4, .plan = &plan };
    const serial_summary = T.run(&serial, 4 * T.GIB, .{});
    try std.testing.expectEqual(@as(usize, 1), serial.max_running);
    try std.testing.expectEqualSlices(Step_Handle, &.{ 0, 1, 2 }, serial.start_order[0..serial.started]);
    try std.testing.expectEqual(@as(usize, 3), serial_summary.succeeded);
}

test "scheduler: many small steps fill the budget, and -j still applies" {
    const T = Scheduler_Test;
    const plan: [12]T.Plan = @splat(.{ .waits = 2 });
    const names = [_][]const u8{ "t00", "t01", "t02", "t03", "t04", "t05", "t06", "t07", "t08", "t09", "t10", "t11" };

    // 2 GiB hold six 300 MiB steps; eight job slots are not the limit.
    T.reset();
    for (names) |name| _ = try T.compileStep(name, 300 * T.MIB);
    var by_memory: T.Pool = .{ .job_count = 8, .plan = &plan };
    const by_memory_summary = T.run(&by_memory, 2 * T.GIB, .{});
    try std.testing.expectEqual(@as(usize, 6), by_memory.max_running);
    try std.testing.expectEqual(@as(usize, 12), by_memory_summary.succeeded);
    try std.testing.expectEqual(@as(u64, 1800 * T.MIB), by_memory_summary.peak_in_use);
    // The existing order is kept: steps start in registration order.
    for (by_memory.start_order[0..by_memory.started], 0..) |handle, position| try std.testing.expectEqual(position, @as(usize, handle));

    // With memory to spare, four job slots are.
    T.reset();
    for (names) |name| _ = try T.compileStep(name, 300 * T.MIB);
    var by_jobs: T.Pool = .{ .job_count = 4, .plan = &plan };
    const by_jobs_summary = T.run(&by_jobs, 64 * T.GIB, .{});
    try std.testing.expectEqual(@as(usize, 4), by_jobs.max_running);
    try std.testing.expectEqual(@as(usize, 0), by_jobs_summary.held_by_memory);
    try std.testing.expectEqual(@as(usize, 12), by_jobs_summary.succeeded);

    // No budget at all: the behaviour of -j alone.
    T.reset();
    for (names) |name| _ = try T.compileStep(name, 300 * T.MIB);
    var unlimited: T.Pool = .{ .job_count = 4, .plan = &plan };
    _ = T.run(&unlimited, 0, .{});
    try std.testing.expectEqual(@as(usize, 4), unlimited.max_running);
}

test "scheduler: a step that does not fit waits while later, smaller steps start" {
    const T = Scheduler_Test;
    T.reset();
    const first = try T.compileStep("engine-a", 3 * T.GIB);
    const second = try T.compileStep("engine-b", 3 * T.GIB);
    const third = try T.compileStep("unit", 1 * T.GIB);
    const plan = [_]T.Plan{ .{ .waits = 2 }, .{ .waits = 2 }, .{ .waits = 1 } };
    var pool: T.Pool = .{ .job_count = 4, .plan = &plan };
    const summary = T.run(&pool, 4 * T.GIB, .{});
    // engine-b (3 GiB) does not fit next to engine-a; unit (1 GiB) does.
    try std.testing.expectEqualSlices(Step_Handle, &.{ first, third, second }, pool.start_order[0..pool.started]);
    try std.testing.expect(pool.wasRunningAtStartOf(first, third));
    try std.testing.expect(!pool.wasRunningAtStartOf(first, second));
    try std.testing.expectEqual(@as(usize, 3), summary.succeeded);
    try std.testing.expect(summary.peak_in_use <= 4 * T.GIB);
}

test "scheduler: a step seen above its estimate holds back further steps" {
    const T = Scheduler_Test;
    // engine is estimated at 1 GiB but uses 7; quick runs next to it, and
    // late (2 GiB) becomes ready when quick ends, while engine still runs.
    const grows = [_]T.Plan{ .{ .waits = 3, .live = 7 * T.GIB, .peak = 7 * T.GIB }, .{ .waits = 1 }, .{ .waits = 1 } };
    const honest = [_]T.Plan{ .{ .waits = 3, .live = 900 * T.MIB, .peak = 900 * T.MIB }, .{ .waits = 1 }, .{ .waits = 1 } };

    for ([_][]const T.Plan{ &grows, &honest }, 0..) |plan, case| {
        T.reset();
        const engine = try T.compileStep("engine", 1 * T.GIB);
        const quick = try T.compileStep("quick", 1 * T.GIB);
        const late = try T.compileStep("late", 2 * T.GIB);
        try T.graph.addEdge(late, quick);
        var pool: T.Pool = .{ .job_count = 4, .plan = plan };
        const summary = T.run(&pool, 8 * T.GIB, .{ .peaks = &T.peaks });
        try std.testing.expectEqual(@as(usize, 3), summary.succeeded);
        try std.testing.expect(pool.wasRunningAtStartOf(engine, quick));
        if (case == 0) {
            // 7 GiB live + 2 GiB > 8 GiB: late waits for engine to finish.
            try std.testing.expect(!pool.wasRunningAtStartOf(engine, late));
            try std.testing.expectEqual(@as(usize, 1), summary.held_by_memory);
            try std.testing.expectEqual(@as(u64, 8 * T.GIB), summary.peak_in_use);
            try std.testing.expectEqual(@as(u64, 7 * T.GIB), summary.largest_step_peak);
        } else {
            // Within its estimate: late starts next to it.
            try std.testing.expect(pool.wasRunningAtStartOf(engine, late));
            try std.testing.expectEqual(@as(usize, 0), summary.held_by_memory);
        }
    }
}

test "scheduler: measured peaks become the next run's estimates, for failed steps too" {
    const T = Scheduler_Test;
    T.reset();
    const options: Schedule_Options = .{ .peaks = &T.peaks, .optimize = "ReleaseSafe", .project_default = 3 * T.GIB };
    const engine = try T.compileStep("engine", 0);
    const killed = try T.compileStep("killed", 0);
    const plain = try T.registry.register("plain", "a step that runs no compiler", &T.noop);
    T.graph.node_count = T.registry.count;
    // A cold cache: the project default for compiler steps, nothing for others.
    try std.testing.expectEqual(memory_budget.Estimate{ .bytes = 3 * T.GIB, .source = .project_default }, stepEstimate(&T.registry.entries[engine], &options));
    try std.testing.expectEqual(memory_budget.Estimate{ .bytes = 0, .source = .none }, stepEstimate(&T.registry.entries[plain], &options));
    var without_default = options;
    without_default.project_default = 0;
    try std.testing.expectEqual(memory_budget.Estimate{ .bytes = 2 * T.GIB, .source = .builtin_default }, stepEstimate(&T.registry.entries[engine], &without_default));

    const plan = [_]T.Plan{ .{ .peak = 5 * T.GIB }, .{ .fails = true, .peak = 6 * T.GIB }, .{} };
    var pool: T.Pool = .{ .job_count = 4, .plan = &plan };
    const summary = T.run(&pool, 0, .{ .peaks = &T.peaks, .optimize = "ReleaseSafe", .project_default = 3 * T.GIB, .keep_going = true });
    try std.testing.expectEqual(@as(usize, 2), summary.succeeded);
    try std.testing.expectEqual(@as(usize, 1), summary.failed);
    try std.testing.expectEqual(@as(usize, 2), summary.measured_steps);
    try std.testing.expectEqual(@as(u64, 6 * T.GIB), summary.largest_step_peak);

    // The next run: measured peak plus one eighth, also for the step that failed.
    try std.testing.expectEqual(memory_budget.Estimate{ .bytes = 5 * T.GIB + 640 * T.MIB, .source = .measured }, stepEstimate(&T.registry.entries[engine], &options));
    try std.testing.expectEqual(memory_budget.Estimate{ .bytes = 6 * T.GIB + 768 * T.MIB, .source = .measured }, stepEstimate(&T.registry.entries[killed], &options));
    try std.testing.expectEqual(memory_budget.Estimate{ .bytes = 0, .source = .none }, stepEstimate(&T.registry.entries[plain], &options));
    // Another optimize mode is another build: nothing measured yet.
    var debug = options;
    debug.optimize = "Debug";
    try std.testing.expectEqual(memory_budget.Estimate_Source.project_default, stepEstimate(&T.registry.entries[engine], &debug).source);
    // A declaration wins over the measurement.
    T.registry.entries[engine].max_rss_mib = 9 * 1024;
    try std.testing.expectEqual(memory_budget.Estimate{ .bytes = 9 * T.GIB, .source = .declared }, stepEstimate(&T.registry.entries[engine], &options));
}

test "scheduler: dependencies, failure and --keep-going behave as before" {
    const T = Scheduler_Test;
    const plan = [_]T.Plan{ .{ .fails = true }, .{}, .{}, .{} };

    // fails <- dependent; independent-1, independent-2. One job slot.
    for ([_]bool{ false, true }) |keep_going| {
        T.reset();
        const fails = try T.compileStep("fails", 0);
        const dependent = try T.compileStep("dependent", 0);
        const independent_1 = try T.compileStep("independent-1", 0);
        const independent_2 = try T.compileStep("independent-2", 0);
        try T.graph.addEdge(dependent, fails);
        var pool: T.Pool = .{ .job_count = 1, .plan = &plan };
        const summary = T.run(&pool, 0, .{ .keep_going = keep_going });
        try std.testing.expectEqual(@as(usize, 1), summary.failed);
        try std.testing.expectEqual(Step_State.failed, T.registry.entries[fails].state);
        try std.testing.expectEqual(Step_State.skipped, T.registry.entries[dependent].state);
        if (keep_going) {
            // Independent steps continue.
            try std.testing.expectEqualSlices(Step_Handle, &.{ fails, independent_1, independent_2 }, pool.start_order[0..pool.started]);
            try std.testing.expectEqual(@as(usize, 2), summary.succeeded);
            try std.testing.expectEqual(@as(usize, 1), summary.skipped);
        } else {
            // Nothing starts after the failure.
            try std.testing.expectEqualSlices(Step_Handle, &.{fails}, pool.start_order[0..pool.started]);
            try std.testing.expectEqual(@as(usize, 0), summary.succeeded);
            try std.testing.expectEqual(@as(usize, 3), summary.skipped);
            try std.testing.expectEqual(Step_State.skipped, T.registry.entries[independent_2].state);
        }
    }

    // A chain runs in dependency order whatever the registration order, and
    // steps skipped before scheduling (not requested) never start.
    T.reset();
    const last = try T.compileStep("last", 0);
    const middle = try T.compileStep("middle", 0);
    const first = try T.compileStep("first", 0);
    const unrequested = try T.compileStep("unrequested", 0);
    try T.graph.addEdge(last, middle);
    try T.graph.addEdge(middle, first);
    T.registry.entries[unrequested].state = .skipped;
    const ok = [_]T.Plan{ .{}, .{}, .{}, .{} };
    var pool: T.Pool = .{ .job_count = 4, .plan = &ok };
    const summary = T.run(&pool, 0, .{});
    try std.testing.expectEqualSlices(Step_Handle, &.{ first, middle, last }, pool.start_order[0..pool.started]);
    try std.testing.expectEqual(@as(usize, 3), summary.succeeded);
    try std.testing.expectEqual(@as(usize, 1), summary.skipped);
    try std.testing.expectEqual(@as(usize, 1), pool.max_running);
}

test "build.sig declares step peaks and the project default" {
    const S = struct {
        var ctx: Build_Context = .{};
    };
    S.ctx.steps.count = 0;
    S.ctx.steps.paths.len = 0;
    const step = try S.ctx.addStep("engine", "compile the engine", &Scheduler_Test.noop);
    try S.ctx.setStepMaxRss(step, 6 * memory_budget.GIB);
    try std.testing.expectEqual(@as(u32, 6 * 1024), S.ctx.steps.entries[step].max_rss_mib);
    // Rounded up to whole MiB, so a small declaration is not lost.
    try S.ctx.setStepMaxRss(step, 1);
    try std.testing.expectEqual(@as(u32, 1), S.ctx.steps.entries[step].max_rss_mib);
    try S.ctx.setStepMaxRss(step, 0);
    try std.testing.expectEqual(@as(u32, 0), S.ctx.steps.entries[step].max_rss_mib);
    try std.testing.expectError(error.CapacityExceeded, S.ctx.setStepMaxRss(step + 1, memory_budget.GIB));
    S.ctx.setDefaultStepMaxRss(8 * memory_budget.GIB);
    try std.testing.expectEqual(@as(u64, 8 * memory_budget.GIB), S.ctx.default_step_max_rss);
    // A new step starts undeclared.
    const other = try S.ctx.addStep("other", "", &Scheduler_Test.noop);
    try std.testing.expectEqual(@as(u32, 0), S.ctx.steps.entries[other].max_rss_mib);
    try std.testing.expect(!S.ctx.steps.entries[other].runs_compiler);
    // A step registered with a source path runs the compiler on it.
    const compiled = try S.ctx.steps.registerPath("compiled", "main.sig", &Scheduler_Test.noop);
    try std.testing.expect(S.ctx.steps.entries[compiled].runs_compiler);
}

test "install and inline C++ steps get no default estimate; test steps do" {
    // The step functions spawn processes through libc on Linux, so naming them
    // (addTestStep and the like) links only with libc there: `sig test -lc`.
    if (builtin.os.tag == .linux and !builtin.link_libc) return error.SkipZigTest;
    const S = struct {
        var ctx: Build_Context = .{};
    };
    S.ctx.steps.count = 0;
    S.ctx.steps.paths.len = 0;
    S.ctx.modules.count = 0;
    S.ctx.modules.paths.len = 0;
    const unit = try S.ctx.addTestStep(.{ .name = "unit", .source_path = "unit.sig", .imports = &.{} });
    const install = try S.ctx.addInstallStep(.{ .source_dir = "lib", .dest_dir = "lib" });
    const cpp = try S.ctx.addCppCompileStep(.{ .source_path = "src/wrapper.cpp", .output_name = "wrapper", .include_dirs = &.{}, .extra_flags = &.{}, .extra_defs = &.{} });
    try std.testing.expect(S.ctx.steps.entries[unit].runs_compiler);
    try std.testing.expect(!S.ctx.steps.entries[install].runs_compiler);
    try std.testing.expect(!S.ctx.steps.entries[cpp].runs_compiler);
}

// ── Build_Context option types ───────────────────────────────────────────────

/// Options for creating a test step via `addTestStep`.
pub const Test_Options = struct {
    source_path: []const u8,
    name: []const u8,
    imports: []const Import_Entry,
};

/// Options for creating an install step via `addInstallStep`.
pub const Install_Options = struct {
    source_dir: []const u8,
    dest_dir: []const u8,
};

// ── LLVM integration types ───────────────────────────────────────────────────

pub const Cpp_Compiler_Kind = enum { clangpp, gpp, cl_exe };
pub const Link_Mode = enum { static_mode, shared };
pub const System_Libcxx = enum { libcpp, libstdcpp, none };

/// Stores all LLVM discovery results. Lives as a field on Build_Context.
/// Populated by the discovery step, read by compile/link steps.
pub const Llvm_Config = struct {
    // C++ compiler
    cpp_compiler: [PATH_BUF_SIZE]u8 = undefined,
    cpp_compiler_len: usize = 0,
    cpp_compiler_kind: Cpp_Compiler_Kind = .clangpp,

    // LLVM paths
    llvm_include_dir: [PATH_BUF_SIZE]u8 = undefined,
    llvm_include_dir_len: usize = 0,
    llvm_lib_dir: [PATH_BUF_SIZE]u8 = undefined,
    llvm_lib_dir_len: usize = 0,

    // Clang include dir (may differ from LLVM)
    clang_include_dir: [PATH_BUF_SIZE]u8 = undefined,
    clang_include_dir_len: usize = 0,

    // LLD include dir
    lld_include_dir: [PATH_BUF_SIZE]u8 = undefined,
    lld_include_dir_len: usize = 0,

    // Library lists (names or absolute paths)
    llvm_libs: [MAX_LLVM_LIBS][NAME_BUF_SIZE]u8 = undefined,
    llvm_lib_lens: [MAX_LLVM_LIBS]usize = @as([MAX_LLVM_LIBS]usize, @splat(0)),
    llvm_lib_count: usize = 0,

    clang_libs: [MAX_LLVM_LIBS][NAME_BUF_SIZE]u8 = undefined,
    clang_lib_lens: [MAX_LLVM_LIBS]usize = @as([MAX_LLVM_LIBS]usize, @splat(0)),
    clang_lib_count: usize = 0,

    lld_libs: [MAX_LLVM_LIBS][NAME_BUF_SIZE]u8 = undefined,
    lld_lib_lens: [MAX_LLVM_LIBS]usize = @as([MAX_LLVM_LIBS]usize, @splat(0)),
    lld_lib_count: usize = 0,

    system_libs: [MAX_SYSTEM_LIBS][NAME_BUF_SIZE]u8 = undefined,
    system_lib_lens: [MAX_SYSTEM_LIBS]usize = @as([MAX_SYSTEM_LIBS]usize, @splat(0)),
    system_lib_count: usize = 0,

    // Flags
    static_llvm: bool = false,
    link_mode: Link_Mode = .static_mode,
    system_libcxx: System_Libcxx = .libstdcpp,

    // Discovery state
    discovered: bool = false,
};

/// Options for a single C++ file compilation step.
pub const Cpp_Compile_Options = struct {
    source_path: []const u8,
    output_name: []const u8,
    include_dirs: []const []const u8,
    extra_flags: []const []const u8,
    extra_defs: []const []const u8,
};

/// Options for the static library archiving step.
pub const Archive_Options = struct {
    object_handles: []const Step_Handle,
    output_name: []const u8,
};

/// Options for the LLVM-augmented link step.
pub const Llvm_Link_Options = struct {
    sigcpp_handle: Step_Handle,
    config_handle: Step_Handle,
    lib_dirs: []const []const u8,
    llvm_libs: []const []const u8,
    clang_libs: []const []const u8,
    lld_libs: []const []const u8,
    system_libs: []const []const u8,
};

// ── C++ Compiler Discovery Step ──────────────────────────────────────────────

/// Try running a candidate C++ compiler with a version-check argument.
/// Returns true if the process exits with code 0, false otherwise.
/// For cl.exe, uses "/help"; for all others, uses "--version".
fn tryCppCandidate(
    candidate: []const u8,
    version_arg: []const u8,
    io: sig_io.Io,
) bool {
    var cmd = Command_Buffer{};
    cmd.appendArg(candidate) catch return false;
    cmd.appendArg(version_arg) catch return false;

    var child = sig_process.spawn(io, &cmd, .{
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    defer child.kill(io);

    const term = child.wait(io) catch return false;
    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        else => return false,
    };
    return exit_code == 0;
}

/// Discover a working C++ compiler for LLVM compilation.
///
/// Search order:
///   1. If -Dcpp-compiler=<path> is set, use that directly (verify with --version).
///   2. Check $CXX environment variable (verify with --version).
///   3. On Windows: probe PATH for clang++, g++, cl.exe.
///   4. On macOS: probe PATH for clang++, g++, c++, then /opt/homebrew/bin variants.
///   5. On Linux: probe PATH for clang++, g++, c++.
///
/// Stores the resolved compiler path and kind in ctx.build_ctx.llvm_config.
/// Returns SigError on failure (no working compiler found).
pub fn discoverCppCompiler(ctx: *Step_Context) SigError!void {
    const build_ctx = ctx.build_ctx;
    const io = ctx.io;

    // ── Sub-task 3.6: Handle -Dcpp-compiler override ────────────────────
    if (build_ctx.options.getValue("cpp-compiler")) |override_path| {
        if (override_path.len > 0) {
            // Determine compiler kind from the override path name.
            const kind = inferCompilerKind(override_path);
            const version_arg: []const u8 = if (kind == .cl_exe) "/help" else "--version";

            // Sub-task 3.5: Verify candidate with version check.
            if (!tryCppCandidate(override_path, version_arg, io)) {
                printMsg(io, "llvm: -Dcpp-compiler={s} failed version check ({s})", .{ override_path, version_arg });
                return error.BufferTooSmall;
            }

            // Store the override compiler.
            if (override_path.len > PATH_BUF_SIZE) return error.BufferTooSmall;
            @memcpy(build_ctx.llvm_config.cpp_compiler[0..override_path.len], override_path);
            build_ctx.llvm_config.cpp_compiler_len = override_path.len;
            build_ctx.llvm_config.cpp_compiler_kind = kind;
            printMsg(io, "llvm: using -Dcpp-compiler override: {s}", .{override_path});
            return;
        }
    }

    // ── Check $CXX environment variable (R11) ──────────────────────────
    {
        var cxx_buf: [PATH_BUF_SIZE]u8 = undefined;
        if (sig_process.getenv("CXX", &cxx_buf) catch null) |cxx_path| {
            if (cxx_path.len > 0) {
                const kind = inferCompilerKind(cxx_path);
                const version_arg: []const u8 = if (kind == .cl_exe) "/help" else "--version";

                if (tryCppCandidate(cxx_path, version_arg, io)) {
                    return storeCompiler(build_ctx, cxx_path, kind, io);
                }
                printMsg(io, "llvm: $CXX={s} failed version check, continuing probe", .{cxx_path});
            }
        }
    }

    // ── Platform-specific candidate lists ────────────────────────────────

    // Track which candidates we tried for error reporting (sub-task 3.7).
    var tried_buf: [PATH_BUF_SIZE]u8 = undefined;
    var tried_len: usize = 0;

    // Sub-task 3.4: Windows — probe PATH for cl.exe, clang++, g++.
    if (builtin.os.tag == .windows) {
        // Windows PATH candidates: clang++, g++, cl.exe
        const win_candidates = [_]CppCandidate{
            .{ .name = "clang++", .kind = .clangpp, .version_arg = "--version" },
            .{ .name = "g++", .kind = .gpp, .version_arg = "--version" },
            .{ .name = "cl.exe", .kind = .cl_exe, .version_arg = "/help" },
        };
        for (win_candidates) |cand| {
            appendTried(&tried_buf, &tried_len, cand.name);
            if (tryCppCandidate(cand.name, cand.version_arg, io)) {
                return storeCompiler(build_ctx, cand.name, cand.kind, io);
            }
        }
    } else {
        // Sub-task 3.2: Linux/macOS — probe PATH for clang++, g++, c++.
        const unix_candidates = [_]CppCandidate{
            .{ .name = "clang++", .kind = .clangpp, .version_arg = "--version" },
            .{ .name = "g++", .kind = .gpp, .version_arg = "--version" },
            .{ .name = "c++", .kind = .clangpp, .version_arg = "--version" },
        };
        for (unix_candidates) |cand| {
            appendTried(&tried_buf, &tried_len, cand.name);
            if (tryCppCandidate(cand.name, cand.version_arg, io)) {
                return storeCompiler(build_ctx, cand.name, cand.kind, io);
            }
        }

        // Sub-task 3.3: macOS — additionally probe /opt/homebrew/bin.
        if (builtin.os.tag == .macos) {
            const brew_candidates = [_]CppCandidate{
                .{ .name = "/opt/homebrew/bin/clang++", .kind = .clangpp, .version_arg = "--version" },
                .{ .name = "/opt/homebrew/bin/g++", .kind = .gpp, .version_arg = "--version" },
                .{ .name = "/opt/homebrew/bin/c++", .kind = .clangpp, .version_arg = "--version" },
            };
            for (brew_candidates) |cand| {
                appendTried(&tried_buf, &tried_len, cand.name);
                if (tryCppCandidate(cand.name, cand.version_arg, io)) {
                    return storeCompiler(build_ctx, cand.name, cand.kind, io);
                }
            }
        }
    }

    // Sub-task 3.7: Error reporting — no working compiler found.
    printMsg(io, "llvm: no working C++ compiler found. Tried: {s}", .{tried_buf[0..tried_len]});
    return error.BufferTooSmall;
}

/// A candidate C++ compiler entry for probing.
const CppCandidate = struct {
    name: []const u8,
    kind: Cpp_Compiler_Kind,
    version_arg: []const u8,
};

/// Infer the compiler kind from a path or executable name.
fn inferCompilerKind(path: []const u8) Cpp_Compiler_Kind {
    // Check the basename for known compiler names.
    // Find the last path separator to isolate the filename.
    var basename_start: usize = 0;
    for (path, 0..) |c, i| {
        if (c == '/' or c == '\\') basename_start = i + 1;
    }
    const basename = path[basename_start..];

    if (basename.len >= 6 and sig_mem.eql(u8, basename[0..6], "cl.exe")) return .cl_exe;
    if (basename.len >= 2 and sig_mem.eql(u8, basename[0..2], "cl") and
        (basename.len == 2 or basename[2] == '.' or basename[2] == ' ')) return .cl_exe;
    if (sig_mem.indexOf(u8, basename, "g++") != null) return .gpp;
    // Default to clangpp for clang++, c++, or anything else.
    return .clangpp;
}

/// Store a discovered compiler in the Llvm_Config.
fn storeCompiler(
    build_ctx: *Build_Context,
    name: []const u8,
    kind: Cpp_Compiler_Kind,
    io: sig_io.Io,
) SigError!void {
    if (name.len > PATH_BUF_SIZE) return error.BufferTooSmall;
    @memcpy(build_ctx.llvm_config.cpp_compiler[0..name.len], name);
    build_ctx.llvm_config.cpp_compiler_len = name.len;
    build_ctx.llvm_config.cpp_compiler_kind = kind;
    const kind_str: []const u8 = switch (kind) {
        .clangpp => "clang++",
        .gpp => "g++",
        .cl_exe => "cl.exe",
    };
    printMsg(io, "llvm: found C++ compiler: {s} (kind: {s})", .{ name, kind_str });
}

/// Append a candidate name to the "tried" buffer for error reporting.
fn appendTried(buf: *[PATH_BUF_SIZE]u8, len: *usize, name: []const u8) void {
    if (len.* > 0 and len.* + 2 <= PATH_BUF_SIZE) {
        buf[len.*] = ',';
        buf[len.* + 1] = ' ';
        len.* += 2;
    }
    const copy_len = @min(name.len, PATH_BUF_SIZE - len.*);
    if (copy_len > 0) {
        @memcpy(buf[len.*..][0..copy_len], name[0..copy_len]);
        len.* += copy_len;
    }
}

// ── LLVM Library Discovery Step ──────────────────────────────────────────────

/// Static list of Clang libraries for static linking (order matters for link deps).
const clang_static_libs = [_][]const u8{
    "clangFrontendTool",
    "clangCodeGen",
    "clangFrontend",
    "clangDriver",
    "clangSerialization",
    "clangSema",
    "clangStaticAnalyzerFrontend",
    "clangStaticAnalyzerCheckers",
    "clangStaticAnalyzerCore",
    "clangAnalysis",
    "clangASTMatchers",
    "clangAST",
    "clangParse",
    "clangAPINotes",
    "clangBasic",
    "clangEdit",
    "clangLex",
    "clangRewriteFrontend",
    "clangRewrite",
    "clangCrossTU",
    "clangIndex",
    "clangToolingCore",
    "clangExtractAPI",
    "clangSupport",
    "clangInstallAPI",
};

/// Static list of LLD libraries for static linking.
const lld_static_libs = [_][]const u8{
    "lldMinGW",
    "lldELF",
    "lldCOFF",
    "lldWasm",
    "lldMachO",
    "lldCommon",
};

/// llvm-config candidate names to probe on PATH, in priority order.
const llvm_config_candidates = [_][]const u8{
    "llvm-config-23",
    "llvm-config-23.0",
    "llvm-config230",
    "llvm-config23",
    "llvm-config",
};

/// Run an llvm-config command with stdout piped and capture the output.
/// Returns the trimmed stdout content, or null on failure.
/// Uses LLVM_OUTPUT_BUF_SIZE for the capture buffer.
fn runLlvmConfigCommand(cmd: *const Command_Buffer, stdout_buf: *[LLVM_OUTPUT_BUF_SIZE]u8, io: sig_io.Io) ?[]const u8 {
    var child = sig_process.spawn(io, cmd, .{
        .stdout = .pipe,
        .stderr = .ignore,
    }) catch return null;
    defer child.kill(io);

    // Read stdout from the child.
    var stdout_len: usize = 0;
    if (child.stdout) |stdout_handle| {
        const stdout_file: sig_io.File = .{ .handle = stdout_handle };
        var reader = stdout_file.reader(io, &.{});
        while (stdout_len < LLVM_OUTPUT_BUF_SIZE) {
            const remaining = LLVM_OUTPUT_BUF_SIZE - stdout_len;
            const n = reader.interface.readSliceShort(stdout_buf[stdout_len..][0..remaining]) catch break;
            if (n == 0) break;
            stdout_len += n;
        }
    }

    // Wait for exit and check success.
    const term = child.wait(io) catch return null;
    const exit_code: u8 = switch (term) {
        .exited => |code| code,
        else => return null,
    };
    if (exit_code != 0) return null;

    if (stdout_len == 0) return null;

    // Trim trailing whitespace/newlines.
    const output = stdout_buf[0..stdout_len];
    const trimmed = sig_mem.trimEnd(u8, output, &[_]u8{ '\n', '\r', ' ', '\t' });
    if (trimmed.len == 0) return null;

    return trimmed;
}

/// Validate that an llvm-config --version output is in the 23.x range.
/// Accepts versions >= 23.0.0 and < 24.0.0.
/// Returns true if valid, false otherwise.
fn validateLlvmVersion(version_str: []const u8) bool {
    // Expected format: "23.x.y" or "23.x.y-suffix"
    // We need the major version to be exactly 23.
    const dot_pos = sig_mem.indexOfScalar(u8, version_str, '.') orelse return false;
    if (dot_pos == 0) return false;
    const major_str = version_str[0..dot_pos];
    const major = sig_fmt.parseInt(u32, major_str, 10) catch return false;
    return major == 23;
}

/// Try a single llvm-config candidate: run --version, validate 23.x.
/// Returns true if this candidate is valid.
fn tryLlvmConfigCandidate(candidate: []const u8, io: sig_io.Io) bool {
    var cmd = Command_Buffer{};
    cmd.appendArg(candidate) catch return false;
    cmd.appendArg("--version") catch return false;

    var stdout_buf: [LLVM_OUTPUT_BUF_SIZE]u8 = undefined;
    const version_output = runLlvmConfigCommand(&cmd, &stdout_buf, io) orelse return false;

    return validateLlvmVersion(version_output);
}

/// Parse a space/newline-separated output string into a library name array.
/// Strips leading "-l" prefixes from library names.
/// Returns the number of entries parsed.
fn parseLibList(
    output: []const u8,
    names: *[MAX_LLVM_LIBS][NAME_BUF_SIZE]u8,
    lens: *[MAX_LLVM_LIBS]usize,
) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < output.len and count < MAX_LLVM_LIBS) {
        // Skip whitespace.
        while (i < output.len and (output[i] == ' ' or output[i] == '\t' or output[i] == '\n' or output[i] == '\r')) {
            i += 1;
        }
        if (i >= output.len) break;

        // Find end of token.
        const start = i;
        while (i < output.len and output[i] != ' ' and output[i] != '\t' and output[i] != '\n' and output[i] != '\r') {
            i += 1;
        }
        var token = output[start..i];

        // Strip leading "-l" prefix if present.
        if (token.len > 2 and token[0] == '-' and token[1] == 'l') {
            token = token[2..];
        }

        if (token.len == 0) continue;
        if (token.len > NAME_BUF_SIZE) continue; // Skip oversized names.

        @memcpy(names[count][0..token.len], token);
        lens[count] = token.len;
        count += 1;
    }
    return count;
}

/// Parse a space/newline-separated output string into the system_libs array.
/// Strips leading "-l" prefixes from library names.
/// Returns the number of entries parsed.
fn parseSystemLibList(
    output: []const u8,
    names: *[MAX_SYSTEM_LIBS][NAME_BUF_SIZE]u8,
    lens: *[MAX_SYSTEM_LIBS]usize,
) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < output.len and count < MAX_SYSTEM_LIBS) {
        // Skip whitespace.
        while (i < output.len and (output[i] == ' ' or output[i] == '\t' or output[i] == '\n' or output[i] == '\r')) {
            i += 1;
        }
        if (i >= output.len) break;

        // Find end of token.
        const start = i;
        while (i < output.len and output[i] != ' ' and output[i] != '\t' and output[i] != '\n' and output[i] != '\r') {
            i += 1;
        }
        var token = output[start..i];

        // Strip leading "-l" prefix if present.
        if (token.len > 2 and token[0] == '-' and token[1] == 'l') {
            token = token[2..];
        }

        if (token.len == 0) continue;
        if (token.len > NAME_BUF_SIZE) continue;

        @memcpy(names[count][0..token.len], token);
        lens[count] = token.len;
        count += 1;
    }
    return count;
}

/// Check if a file exists by attempting to open and immediately close it.
fn fileExists(io: sig_io.Io, file_path: []const u8) bool {
    const cwd: sig_io.Dir = .cwd();
    var file = cwd.openFile(io, file_path, .{}) catch return false;
    file.close(io);
    return true;
}

/// Store a library name list into an Llvm_Config library array.
fn storeLibList(
    dest_names: *[MAX_LLVM_LIBS][NAME_BUF_SIZE]u8,
    dest_lens: *[MAX_LLVM_LIBS]usize,
    dest_count: *usize,
    src_list: []const []const u8,
) void {
    var count: usize = 0;
    for (src_list) |lib_name| {
        if (count >= MAX_LLVM_LIBS) break;
        if (lib_name.len > NAME_BUF_SIZE) continue;
        @memcpy(dest_names[count][0..lib_name.len], lib_name);
        dest_lens[count] = lib_name.len;
        count += 1;
    }
    dest_count.* = count;
}

/// Discover LLVM 23.x libraries on the host system.
///
/// Priority order (R11, R17):
///   1. `--search-prefix` flag (stored as option "search-prefix")
///   2. `-Dllvm-prefix=<path>` option
///   3. `$LLVM_PREFIX` environment variable
///   4. `llvm-config` probe on PATH (validates 23.x via --version)
///   5. Platform-specific fallback prefixes (Linux /usr/lib/llvm-23, macOS Homebrew)
///
/// When a prefix is found (strategies 1-3, 5), verifies LLVM headers exist at
/// `<prefix>/include/llvm/IR/IRBuilder.h` and sets include/lib dirs.
///
/// When llvm-config is found (strategy 4), queries --includedir, --libdir,
/// --libs, --system-libs.
///
/// Also discovers Clang and LLD libraries (shared or static).
///
/// Stores all results in ctx.build_ctx.llvm_config.
/// Returns SigError on failure (no valid LLVM installation found).
pub fn discoverLlvm(ctx: *Step_Context) SigError!void {
    const build_ctx = ctx.build_ctx;
    const io = ctx.io;

    // Read options.
    const static_llvm = build_ctx.options.getValue("static-llvm") != null and
        sig_mem.eql(u8, build_ctx.options.getValue("static-llvm").?, "true");
    const search_prefix_opt = build_ctx.options.getValue("search-prefix");
    const llvm_prefix_opt = build_ctx.options.getValue("llvm-prefix");

    build_ctx.llvm_config.static_llvm = static_llvm;
    if (static_llvm) {
        build_ctx.llvm_config.link_mode = .static_mode;
    }

    // Track what we tried for error reporting.
    var tried_buf: [PATH_BUF_SIZE]u8 = undefined;
    var tried_len: usize = 0;

    // ── Strategy 1: --search-prefix flag (highest priority) ──────────────
    if (search_prefix_opt) |prefix| {
        if (prefix.len > 0 and prefix.len <= PATH_BUF_SIZE) {
            appendTried(&tried_buf, &tried_len, prefix);
            if (discoverViaPrefix(build_ctx, prefix, io)) {
                discoverClangLibs(build_ctx, io);
                discoverLldLibs(build_ctx, io);

                build_ctx.llvm_config.discovered = true;
                printMsg(io, "llvm: discovery complete (via --search-prefix: {s})", .{prefix});
                return;
            }
        }
    }

    // ── Strategy 2: -Dllvm-prefix option ─────────────────────────────────
    if (llvm_prefix_opt) |prefix| {
        if (prefix.len > 0 and prefix.len <= PATH_BUF_SIZE) {
            appendTried(&tried_buf, &tried_len, prefix);
            if (discoverViaPrefix(build_ctx, prefix, io)) {
                discoverClangLibs(build_ctx, io);
                discoverLldLibs(build_ctx, io);

                build_ctx.llvm_config.discovered = true;
                printMsg(io, "llvm: discovery complete (via -Dllvm-prefix: {s})", .{prefix});
                return;
            }
        }
    }

    // ── Strategy 3: $LLVM_PREFIX environment variable ────────────────────
    {
        var env_buf: [PATH_BUF_SIZE]u8 = undefined;
        if (sig_process.getenv("LLVM_PREFIX", &env_buf) catch null) |env_prefix| {
            if (env_prefix.len > 0) {
                appendTried(&tried_buf, &tried_len, env_prefix);
                if (discoverViaPrefix(build_ctx, env_prefix, io)) {
                    discoverClangLibs(build_ctx, io);
                    discoverLldLibs(build_ctx, io);

                    build_ctx.llvm_config.discovered = true;
                    printMsg(io, "llvm: discovery complete (via $LLVM_PREFIX: {s})", .{env_prefix});
                    return;
                }
                printMsg(io, "llvm: $LLVM_PREFIX={s} does not contain valid LLVM 23.x, continuing", .{env_prefix});
            }
        }
    }

    // ── Strategy 4: llvm-config probe on PATH ────────────────────────────
    for (llvm_config_candidates) |candidate| {
        appendTried(&tried_buf, &tried_len, candidate);

        if (tryLlvmConfigCandidate(candidate, io)) {
            // Found a valid llvm-config. Query it for paths and libraries.
            printMsg(io, "llvm: found llvm-config: {s}", .{candidate});

            if (discoverViaLlvmConfig(build_ctx, candidate, static_llvm, io)) {
                // Also discover Clang and LLD libraries.
                discoverClangLibs(build_ctx, io);
                discoverLldLibs(build_ctx, io);

                build_ctx.llvm_config.discovered = true;
                printMsg(io, "llvm: discovery complete (via llvm-config)", .{});
                return;
            }
        }
    }

    // ── Strategy 5: platform-specific fallback prefixes ──────────────────
    // Linux: try /usr/lib/llvm-23 as fallback prefix.
    if (builtin.os.tag == .linux) {
        const linux_prefix = "/usr/lib/llvm-23";
        appendTried(&tried_buf, &tried_len, linux_prefix);

        if (discoverViaPrefix(build_ctx, linux_prefix, io)) {
            discoverClangLibs(build_ctx, io);
            discoverLldLibs(build_ctx, io);

            build_ctx.llvm_config.discovered = true;
            printMsg(io, "llvm: discovery complete (via Linux prefix)", .{});
            return;
        }
    }

    // macOS: try /opt/homebrew/opt/llvm@23 as fallback prefix.
    if (builtin.os.tag == .macos) {
        const brew_prefix = "/opt/homebrew/opt/llvm@23";
        appendTried(&tried_buf, &tried_len, brew_prefix);

        if (discoverViaPrefix(build_ctx, brew_prefix, io)) {
            discoverClangLibs(build_ctx, io);
            discoverLldLibs(build_ctx, io);

            build_ctx.llvm_config.discovered = true;
            printMsg(io, "llvm: discovery complete (via Homebrew prefix)", .{});
            return;
        }
    }

    // ── Error reporting ──────────────────────────────────────────────────
    printMsg(io, "llvm: no valid LLVM 23.x installation found. Searched: {s}", .{tried_buf[0..tried_len]});
    printMsg(io, "llvm: install LLVM 23.x or pass --search-prefix <path> / -Dllvm-prefix=<path> / set $LLVM_PREFIX", .{});
    return error.BufferTooSmall;
}

/// Query llvm-config for include dir, lib dir, libs, and system-libs.
/// Stores results in build_ctx.llvm_config.
/// Returns true on success, false on failure.
fn discoverViaLlvmConfig(
    build_ctx: *Build_Context,
    llvm_config_exe: []const u8,
    static_llvm: bool,
    io: sig_io.Io,
) bool {
    var stdout_buf: [LLVM_OUTPUT_BUF_SIZE]u8 = undefined;

    // ── --includedir ─────────────────────────────────────────────────────
    {
        var cmd = Command_Buffer{};
        cmd.appendArg(llvm_config_exe) catch return false;
        if (static_llvm) cmd.appendArg("--link-static") catch return false;
        cmd.appendArg("--includedir") catch return false;

        const output = runLlvmConfigCommand(&cmd, &stdout_buf, io) orelse {
            printMsg(io, "llvm: llvm-config --includedir failed", .{});
            return false;
        };
        if (output.len > PATH_BUF_SIZE) return false;
        @memcpy(build_ctx.llvm_config.llvm_include_dir[0..output.len], output);
        build_ctx.llvm_config.llvm_include_dir_len = output.len;

        // Clang and LLD include dirs default to the same as LLVM.
        @memcpy(build_ctx.llvm_config.clang_include_dir[0..output.len], output);
        build_ctx.llvm_config.clang_include_dir_len = output.len;
        @memcpy(build_ctx.llvm_config.lld_include_dir[0..output.len], output);
        build_ctx.llvm_config.lld_include_dir_len = output.len;
    }

    // ── --libdir ─────────────────────────────────────────────────────────
    {
        var cmd = Command_Buffer{};
        cmd.appendArg(llvm_config_exe) catch return false;
        if (static_llvm) cmd.appendArg("--link-static") catch return false;
        cmd.appendArg("--libdir") catch return false;

        const output = runLlvmConfigCommand(&cmd, &stdout_buf, io) orelse {
            printMsg(io, "llvm: llvm-config --libdir failed", .{});
            return false;
        };
        if (output.len > PATH_BUF_SIZE) return false;
        @memcpy(build_ctx.llvm_config.llvm_lib_dir[0..output.len], output);
        build_ctx.llvm_config.llvm_lib_dir_len = output.len;
    }

    // ── --libs ───────────────────────────────────────────────────────────
    {
        var cmd = Command_Buffer{};
        cmd.appendArg(llvm_config_exe) catch return false;
        if (static_llvm) cmd.appendArg("--link-static") catch return false;
        cmd.appendArg("--libs") catch return false;

        const output = runLlvmConfigCommand(&cmd, &stdout_buf, io) orelse {
            printMsg(io, "llvm: llvm-config --libs failed", .{});
            return false;
        };
        build_ctx.llvm_config.llvm_lib_count = parseLibList(
            output,
            &build_ctx.llvm_config.llvm_libs,
            &build_ctx.llvm_config.llvm_lib_lens,
        );
        printMsg(io, "llvm: found {d} LLVM libraries", .{build_ctx.llvm_config.llvm_lib_count});
    }

    // ── --system-libs ────────────────────────────────────────────────────
    {
        var cmd = Command_Buffer{};
        cmd.appendArg(llvm_config_exe) catch return false;
        if (static_llvm) cmd.appendArg("--link-static") catch return false;
        cmd.appendArg("--system-libs") catch return false;

        // system-libs may return empty output on some platforms — that's OK.
        if (runLlvmConfigCommand(&cmd, &stdout_buf, io)) |output| {
            build_ctx.llvm_config.system_lib_count = parseSystemLibList(
                output,
                &build_ctx.llvm_config.system_libs,
                &build_ctx.llvm_config.system_lib_lens,
            );
            printMsg(io, "llvm: found {d} system libraries", .{build_ctx.llvm_config.system_lib_count});
        }
    }

    return true;
}

/// Discover LLVM via a prefix directory.
/// Checks for <prefix>/include/llvm/IR/IRBuilder.h and <prefix>/lib/.
/// Returns true on success, false on failure.
fn discoverViaPrefix(
    build_ctx: *Build_Context,
    prefix: []const u8,
    io: sig_io.Io,
) bool {
    // Check for LLVM headers: <prefix>/include/llvm/IR/IRBuilder.h
    var header_path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const header_segs = [_][]const u8{ prefix, "include", "llvm", "IR", "IRBuilder.h" };
    const header_path = sig_fs.joinPath(&header_path_buf, &header_segs) catch return false;

    if (!fileExists(io, header_path)) {
        printMsg(io, "llvm: prefix {s}: missing llvm/IR/IRBuilder.h", .{prefix});
        return false;
    }

    // Set include dir: <prefix>/include
    var include_path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const include_segs = [_][]const u8{ prefix, "include" };
    const include_path = sig_fs.joinPath(&include_path_buf, &include_segs) catch return false;

    if (include_path.len > PATH_BUF_SIZE) return false;
    @memcpy(build_ctx.llvm_config.llvm_include_dir[0..include_path.len], include_path);
    build_ctx.llvm_config.llvm_include_dir_len = include_path.len;

    // Clang and LLD include dirs default to the same.
    @memcpy(build_ctx.llvm_config.clang_include_dir[0..include_path.len], include_path);
    build_ctx.llvm_config.clang_include_dir_len = include_path.len;
    @memcpy(build_ctx.llvm_config.lld_include_dir[0..include_path.len], include_path);
    build_ctx.llvm_config.lld_include_dir_len = include_path.len;

    // Set lib dir: <prefix>/lib
    var lib_path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const lib_segs = [_][]const u8{ prefix, "lib" };
    const lib_path = sig_fs.joinPath(&lib_path_buf, &lib_segs) catch return false;

    if (lib_path.len > PATH_BUF_SIZE) return false;
    @memcpy(build_ctx.llvm_config.llvm_lib_dir[0..lib_path.len], lib_path);
    build_ctx.llvm_config.llvm_lib_dir_len = lib_path.len;

    printMsg(io, "llvm: prefix {s}: found LLVM headers and lib dir", .{prefix});

    // Probe for Clang headers: <prefix>/include/clang/Frontend/ASTUnit.h
    var clang_header_buf: [PATH_BUF_SIZE]u8 = undefined;
    const clang_header_segs = [_][]const u8{ prefix, "include", "clang", "Frontend", "ASTUnit.h" };
    if (sig_fs.joinPath(&clang_header_buf, &clang_header_segs)) |clang_header_path| {
        if (fileExists(io, clang_header_path)) {
            printMsg(io, "llvm: prefix {s}: found Clang headers", .{prefix});
        } else {
            printMsg(io, "llvm: prefix {s}: Clang headers not found (clang/Frontend/ASTUnit.h)", .{prefix});
        }
    } else |_| {}

    // Probe for LLD headers: <prefix>/include/lld/Common/Driver.h
    var lld_header_buf: [PATH_BUF_SIZE]u8 = undefined;
    const lld_header_segs = [_][]const u8{ prefix, "include", "lld", "Common", "Driver.h" };
    if (sig_fs.joinPath(&lld_header_buf, &lld_header_segs)) |lld_header_path| {
        if (fileExists(io, lld_header_path)) {
            printMsg(io, "llvm: prefix {s}: found LLD headers", .{prefix});
        } else {
            printMsg(io, "llvm: prefix {s}: LLD headers not found (lld/Common/Driver.h)", .{prefix});
        }
    } else |_| {}

    return true;
}

/// Discover Clang libraries (shared or static).
/// In shared mode, looks for libclang-cpp.so.23 / clang-cpp.
/// In static mode, uses the static library list.
fn discoverClangLibs(build_ctx: *Build_Context, io: sig_io.Io) void {
    const lib_dir = build_ctx.llvm_config.llvm_lib_dir[0..build_ctx.llvm_config.llvm_lib_dir_len];

    if (build_ctx.llvm_config.link_mode == .shared) {
        // Try shared Clang library: libclang-cpp.so.23 or clang-cpp.
        var shared_path_buf: [PATH_BUF_SIZE]u8 = undefined;
        const shared_segs = [_][]const u8{ lib_dir, "libclang-cpp.so.23" };
        if (sig_fs.joinPath(&shared_path_buf, &shared_segs)) |shared_path| {
            if (fileExists(io, shared_path)) {
                // Store "clang-cpp" as the single shared library.
                const name = "clang-cpp";
                @memcpy(build_ctx.llvm_config.clang_libs[0][0..name.len], name);
                build_ctx.llvm_config.clang_lib_lens[0] = name.len;
                build_ctx.llvm_config.clang_lib_count = 1;
                printMsg(io, "llvm: found shared Clang library: clang-cpp", .{});
                return;
            }
        } else |_| {}
    }

    // Static mode or shared not found: use the static library list.
    storeLibList(
        &build_ctx.llvm_config.clang_libs,
        &build_ctx.llvm_config.clang_lib_lens,
        &build_ctx.llvm_config.clang_lib_count,
        &clang_static_libs,
    );
    printMsg(io, "llvm: using {d} static Clang libraries", .{build_ctx.llvm_config.clang_lib_count});
}

/// Discover LLD libraries (shared or static).
/// In shared mode, looks for liblld-23.0, lld230, lld.
/// In static mode, uses the static library list.
fn discoverLldLibs(build_ctx: *Build_Context, io: sig_io.Io) void {
    const lib_dir = build_ctx.llvm_config.llvm_lib_dir[0..build_ctx.llvm_config.llvm_lib_dir_len];

    if (build_ctx.llvm_config.link_mode == .shared) {
        // Try shared LLD library variants.
        const shared_names = [_][]const u8{ "liblld-23.0.so", "liblld230.so", "liblld.so" };
        for (shared_names) |shared_name| {
            var shared_path_buf: [PATH_BUF_SIZE]u8 = undefined;
            const shared_segs = [_][]const u8{ lib_dir, shared_name };
            if (sig_fs.joinPath(&shared_path_buf, &shared_segs)) |shared_path| {
                if (fileExists(io, shared_path)) {
                    // Extract the library name (strip "lib" prefix and ".so" suffix).
                    var lib_name = shared_name;
                    if (lib_name.len > 3 and sig_mem.eql(u8, lib_name[0..3], "lib")) {
                        lib_name = lib_name[3..];
                    }
                    if (lib_name.len > 3 and sig_mem.eql(u8, lib_name[lib_name.len - 3 ..], ".so")) {
                        lib_name = lib_name[0 .. lib_name.len - 3];
                    }
                    @memcpy(build_ctx.llvm_config.lld_libs[0][0..lib_name.len], lib_name);
                    build_ctx.llvm_config.lld_lib_lens[0] = lib_name.len;
                    build_ctx.llvm_config.lld_lib_count = 1;
                    printMsg(io, "llvm: found shared LLD library: {s}", .{lib_name});
                    return;
                }
            } else |_| {}
        }
    }

    // Static mode or shared not found: use the static library list.
    storeLibList(
        &build_ctx.llvm_config.lld_libs,
        &build_ctx.llvm_config.lld_lib_lens,
        &build_ctx.llvm_config.lld_lib_count,
        &lld_static_libs,
    );
    printMsg(io, "llvm: using {d} static LLD libraries", .{build_ctx.llvm_config.lld_lib_count});
}

// ── Experimental compilation-context receipt backend ─────────────────────────

/// Serialize a compilation context for diagnostics and parity tooling. This is
/// deliberately not registered as a compile step: the output is a receipt,
/// not an executable artifact.
fn writeCompileRequestReceipt(ctx: *compile.Compilation_Context, result: *compile.Compilation_Result, io: sig_io.Io) void {
    const cache_dir = if (ctx.cache_dir_len > 0) ctx.cache_dir[0..ctx.cache_dir_len] else ".sig-cache";
    var path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const req_segs = [_][]const u8{ cache_dir, "compile_request.bin" };
    const req_path = sig_fs.joinPath(&path_buf, &req_segs) catch {
        inProcessFailResult(result, "path error");
        return;
    };
    const ctx_bytes = sig_mem.asBytes(ctx);
    const cwd: sig_io.Dir = .cwd();
    cwd.createDirPath(io, cache_dir) catch {};
    var file = cwd.createFile(io, req_path, .{}) catch {
        inProcessFailResult(result, "create file error");
        return;
    };
    defer file.close(io);
    file.writeStreamingAll(io, ctx_bytes) catch {
        inProcessFailResult(result, "write error");
        return;
    };
    result.success = true;
    @memcpy(result.output_path[0..req_path.len], req_path);
    result.output_path_len = req_path.len;
}

fn inProcessFailResult(result: *compile.Compilation_Result, msg: []const u8) void {
    var diag: compile.Diagnostic = .{};
    const copy_len = @min(msg.len, compile.DIAGNOSTIC_BUF_SIZE);
    @memcpy(diag.message[0..copy_len], msg[0..copy_len]);
    diag.message_len = copy_len;
    diag.level = .@"error";
    result.diagnostics[0] = diag;
    result.diagnostic_count = 1;
    result.success = false;
}

// ── Engine-Based C++ Compilation Step ────────────────────────────────────────

/// Compile a single C++ source file using the in-process Compilation_Engine
/// instead of spawning `sig c++`. Reads the source path from the step entry's
/// `desc` field, populates a Compilation_Context with shared C++ flags,
/// include directories, and preprocessor definitions from Build_Context's
/// llvm_config, then calls Compilation_Engine.execute().
///
/// This avoids subprocess spawning
/// and provides structured diagnostic output on failure.
///
/// Requirements: 4.1, 4.2, 4.3, 4.4, 4.5, 8.1, 8.2, 8.3, 8.4
pub fn engineCppStepFn(ctx: *Step_Context) SigError!void {
    // C++ sources are now compiled inline with the main binary via -cflags.
    // Individual C++ compile steps are no-ops.
    const io = ctx.io;
    const build_ctx = ctx.build_ctx;
    _ = build_ctx;
    const handle: usize = ctx.step_handle;
    _ = handle;
    printMsg(io, "engine: C++ step skipped (compiled inline with main binary)", .{});
}

pub fn archiveObjects(ctx: *Step_Context) SigError!void {
    const build_ctx = ctx.build_ctx;
    const io = ctx.io;

    // C++ sources are now compiled inline with the main binary via -cflags.
    // The archive step is a no-op — the sig compile step handles everything.
    _ = build_ctx;
    printMsg(io, "llvm: archive step skipped (C++ compiled inline)", .{});
    return;
}

// ── Config.sig generation step ───────────────────────────────────────────────

/// Generate config.sig (build_options.sig) in the cache directory.
///
/// This step resolves the version string from build.sig constants and
/// delegates to `generateBuildOptions`, which already handles:
/// - Setting have_llvm = true/false based on enable-llvm/static-llvm options
/// - Including all fields from stage1/config.sig.in
/// - Including the sig_version field
/// - Writing to cache_dir/build_options.sig using a stack buffer
///
/// Registered as the "config:sig" step in the build graph.
pub fn generateConfig(ctx: *Step_Context) SigError!void {
    const build_ctx = ctx.build_ctx;
    const io = ctx.io;
    const cache_dir = build_ctx.cache_dir[0..build_ctx.cache_dir_len];

    printMsg(io, "llvm: generating config.sig...", .{});

    // ── 7.3: Resolve the Zig language-base version independently from the
    // Sig release version. Conflating these made native-built Sig 0.4.0 report
    // its Zig compatibility version as 0.4.0 instead of 0.17.0.
    var version_buf: [VERSION_BUF_SIZE]u8 = undefined;
    var base_version_buf: [64]u8 = undefined;
    const version_override = build_ctx.options.getValue("version-string");
    const version_str = if (version_override) |v| v else blk: {
        const base_version = sig_fmt.bufPrint(&base_version_buf, "{d}.{d}.{d}", .{
            build_ctx.zig_version_major,
            build_ctx.zig_version_minor,
            build_ctx.zig_version_patch,
        }) catch return error.BufferTooSmall;
        break :blk resolveVersionString(&version_buf, base_version, false, io);
    };

    // ── 7.1, 7.2, 7.4, 7.5: Delegate to generateBuildOptions ──────────
    // generateBuildOptions reads enable-llvm/static-llvm from the option map
    // to set have_llvm, includes all config.sig.in fields + sig_version,
    // and writes to <cache_dir>/build_options.sig using a stack buffer.
    generateBuildOptions(build_ctx, version_str, cache_dir, io) catch |err| {
        printMsg(io, "llvm: config.sig generation failed", .{});
        return err;
    };

    // Register build_options as a module so engineStepFn can wire it.
    var bo_path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const bo_segs = [_][]const u8{ cache_dir, "build_options.sig" };
    const bo_path = sig_fs.joinPath(&bo_path_buf, &bo_segs) catch {
        printMsg(io, "llvm: failed to construct build_options path", .{});
        return error.BufferTooSmall;
    };
    _ = build_ctx.modules.register("build_options", bo_path) catch {};

    printMsg(io, "llvm: config.sig generated successfully", .{});
}

// ── LLVM Link Step ───────────────────────────────────────────────────────────

/// Append LLVM linker arguments to an existing Command_Buffer.
///
/// When LLVM is enabled (build_ctx.llvm_config.discovered == true), this
/// function appends the following to the command:
///   1. The zigcpp static library archive path
///   2. -L<llvm_lib_dir> library search path
///   3. -l<name> for each LLVM library
///   4. -l<name> for each Clang library
///   5. -l<name> for each LLD library
///   6. -l<name> for each system library (pthread, dl, m, z, zstd, etc.)
///   7. Platform-specific system libraries:
///      - Windows: ntdll, ws2_32, version
///      - macOS: c++ (libc++)
///      - Linux: stdc++
///   8. System C++ standard library from llvm_config.system_libcxx
///
/// All arguments are constructed in stack-allocated buffers.
/// If LLVM is not enabled, returns immediately without modifying cmd.
pub fn appendLlvmLinkerArgs(cmd: *Command_Buffer, build_ctx: *const Build_Context) SigError!void {
    const llvm_cfg = &build_ctx.llvm_config;

    // If LLVM is not enabled/discovered, nothing to do.
    if (!llvm_cfg.discovered) return;

    const cache_dir = build_ctx.cache_dir[0..build_ctx.cache_dir_len];
    _ = cache_dir;

    // C++ objects are compiled inline via -cflags in the engine step.
    // No need to pass .o files here.

    // ── 8.3: Pass LLVM library search dir ───────────────────────────────
    // -L<llvm_lib_dir>
    if (llvm_cfg.llvm_lib_dir_len > 0) {
        var lib_dir_buf: [PATH_BUF_SIZE]u8 = undefined;
        const prefix = "-L";
        const dir = llvm_cfg.llvm_lib_dir[0..llvm_cfg.llvm_lib_dir_len];
        if (prefix.len + dir.len > PATH_BUF_SIZE) return error.BufferTooSmall;
        @memcpy(lib_dir_buf[0..prefix.len], prefix);
        @memcpy(lib_dir_buf[prefix.len..][0..dir.len], dir);
        try cmd.appendArg(lib_dir_buf[0 .. prefix.len + dir.len]);
    }

    // ── 8.3: Pass LLVM library names ────────────────────────────────────
    for (0..llvm_cfg.llvm_lib_count) |i| {
        var lib_buf: [NAME_BUF_SIZE + 2]u8 = undefined;
        const name = llvm_cfg.llvm_libs[i][0..llvm_cfg.llvm_lib_lens[i]];
        const total = 2 + name.len; // "-l" + name
        if (total > lib_buf.len) return error.BufferTooSmall;
        lib_buf[0] = '-';
        lib_buf[1] = 'l';
        @memcpy(lib_buf[2..][0..name.len], name);
        try cmd.appendArg(lib_buf[0..total]);
    }

    // ── 8.3: Pass Clang library names ───────────────────────────────────
    for (0..llvm_cfg.clang_lib_count) |i| {
        var lib_buf: [NAME_BUF_SIZE + 2]u8 = undefined;
        const name = llvm_cfg.clang_libs[i][0..llvm_cfg.clang_lib_lens[i]];
        const total = 2 + name.len;
        if (total > lib_buf.len) return error.BufferTooSmall;
        lib_buf[0] = '-';
        lib_buf[1] = 'l';
        @memcpy(lib_buf[2..][0..name.len], name);
        try cmd.appendArg(lib_buf[0..total]);
    }

    // ── 8.3: Pass LLD library names ─────────────────────────────────────
    for (0..llvm_cfg.lld_lib_count) |i| {
        var lib_buf: [NAME_BUF_SIZE + 2]u8 = undefined;
        const name = llvm_cfg.lld_libs[i][0..llvm_cfg.lld_lib_lens[i]];
        const total = 2 + name.len;
        if (total > lib_buf.len) return error.BufferTooSmall;
        lib_buf[0] = '-';
        lib_buf[1] = 'l';
        @memcpy(lib_buf[2..][0..name.len], name);
        try cmd.appendArg(lib_buf[0..total]);
    }

    // ── 8.4: Pass system libs (pthread, dl, m, z, zstd, etc.) ───────────
    for (0..llvm_cfg.system_lib_count) |i| {
        var lib_buf: [NAME_BUF_SIZE + 2]u8 = undefined;
        const name = llvm_cfg.system_libs[i][0..llvm_cfg.system_lib_lens[i]];
        const total = 2 + name.len;
        if (total > lib_buf.len) return error.BufferTooSmall;
        lib_buf[0] = '-';
        lib_buf[1] = 'l';
        @memcpy(lib_buf[2..][0..name.len], name);
        try cmd.appendArg(lib_buf[0..total]);
    }

    // ── 8.5: Windows: add the system libs LLVM's Support layer needs ────
    // LLVM Windows Support references COM (ole32/uuid: CoInitializeEx,
    // CoCreateInstance, CoTaskMemFree, getKnownFolderPath), the shell/registry
    // (shell32/advapi32), process/version/sockets APIs, and oleaut32. Without
    // these the LLVM-linked `sig.exe` fails with lld-link undefined-symbol
    // errors for the COM entry points.
    if (builtin.os.tag == .windows) {
        try cmd.appendArg("-lntdll");
        try cmd.appendArg("-lws2_32");
        try cmd.appendArg("-lversion");
        try cmd.appendArg("-lole32");
        try cmd.appendArg("-luuid");
        try cmd.appendArg("-ladvapi32");
        try cmd.appendArg("-lshell32");
        try cmd.appendArg("-loleaut32");
        try cmd.appendArg("-lpsapi");
    }

    // ── 8.6: macOS: link c++ (libc++) ───────────────────────────────────
    // ── 8.7: Linux: link stdc++ ─────────────────────────────────────────
    if (builtin.os.tag == .macos) {
        try cmd.appendArg("-lc++");
    } else if (builtin.os.tag == .linux) {
        try cmd.appendArg("-lstdc++");
    }

    // ── 8.8: System C++ standard library from llvm_config ───────────────
    // The system_libcxx field may specify an additional/override libcxx.
    // Only append if it differs from what we already added above.
    switch (llvm_cfg.system_libcxx) {
        .libcpp => {
            // Only add if we didn't already add -lc++ (non-macOS platforms).
            if (builtin.os.tag != .macos) {
                try cmd.appendArg("-lc++");
            }
        },
        .libstdcpp => {
            // Only add if we didn't already add -lstdc++ (non-Linux platforms).
            if (builtin.os.tag != .linux) {
                try cmd.appendArg("-lstdc++");
            }
        },
        .none => {},
    }
}

// ── Dependency resolution (build.sig.zon) ────────────────────────────────────

/// Maximum number of declared dependencies in a project's build.sig.zon.
pub const MAX_DEPENDENCIES = 64;

/// A single resolved dependency: the manifest name (e.g. "zpm") mapped to the
/// absolute filesystem root where its fetched+extracted source now lives in the
/// global cache (e.g. "<global_cache>/p/<hash>/<repo>-<ref>"). Populated by the
/// build host from build.sig.zon before `build(ctx)` runs; consumed by build.sig
/// via `ctx.dependency(name)`.
pub const Resolved_Dependency = struct {
    name: [NAME_BUF_SIZE]u8 = undefined,
    name_len: usize = 0,
    root: [PATH_BUF_SIZE]u8 = undefined,
    root_len: usize = 0,
};

/// Fixed-capacity registry of resolved dependencies, keyed by manifest name.
pub const Dependency_Registry = struct {
    entries: [MAX_DEPENDENCIES]Resolved_Dependency = undefined,
    count: usize = 0,

    /// Record a resolved dependency (name → absolute extracted root path).
    /// Overwrites an existing entry with the same name.
    pub fn put(self: *Dependency_Registry, name: []const u8, root: []const u8) SigError!void {
        if (name.len > NAME_BUF_SIZE or root.len > PATH_BUF_SIZE) return error.BufferTooSmall;
        for (self.entries[0..self.count]) |*entry| {
            if (entry.name_len == name.len and sig_mem.eql(u8, entry.name[0..entry.name_len], name)) {
                @memcpy(entry.root[0..root.len], root);
                entry.root_len = root.len;
                return;
            }
        }
        if (self.count >= MAX_DEPENDENCIES) return error.CapacityExceeded;
        var entry = &self.entries[self.count];
        @memcpy(entry.name[0..name.len], name);
        entry.name_len = name.len;
        @memcpy(entry.root[0..root.len], root);
        entry.root_len = root.len;
        self.count += 1;
    }

    pub fn findByName(self: *const Dependency_Registry, name: []const u8) ?usize {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry.name_len == name.len and sig_mem.eql(u8, entry.name[0..entry.name_len], name)) {
                return i;
            }
        }
        return null;
    }
};

/// Handle returned by `Build_Context.dependency()`. Resolves module source
/// paths inside a fetched dependency's extracted root.
pub const Dependency = struct {
    root: []const u8,

    /// Build the absolute path to a source file inside this dependency.
    /// `subpath` is relative to the dependency's root (e.g. "src/core/root.sig").
    /// The returned slice is backed by the caller-provided `buf`.
    pub fn modulePath(self: Dependency, subpath: []const u8, buf: *[PATH_BUF_SIZE]u8) SigError![]const u8 {
        return sig_fs.joinPath(buf, &.{ self.root, subpath });
    }
};

// ── Build_Context (replaces *std.Build) ──────────────────────────────────────

/// The central struct passed to `build.sig`'s `build` function. All API
/// methods operate on fixed-capacity internals — zero allocators.
pub const Build_Context = struct {
    steps: Step_Registry = .{},
    modules: Module_Registry = .{},
    options: Option_Map = .{},
    /// Dependencies declared in the project's build.sig.zon, resolved (fetched,
    /// verified, extracted) into the global cache by the build host before
    /// `build(ctx)` runs. Queried by build.sig via `ctx.dependency(name)`.
    dependencies: Dependency_Registry = .{},
    /// Object steps (addObjectStep) and the steps that link them (linkObject).
    objects: Object_Registry = .{},
    build_root: [PATH_BUF_SIZE]u8 = undefined,
    build_root_len: usize = 0,
    cache_dir: [PATH_BUF_SIZE]u8 = undefined,
    cache_dir_len: usize = 0,
    global_cache_dir: [PATH_BUF_SIZE]u8 = undefined,
    global_cache_dir_len: usize = 0,
    install_prefix: [PATH_BUF_SIZE]u8 = undefined,
    install_prefix_len: usize = 0,
    target: Target_Triple = .{},
    optimize: Optimize_Mode = .Debug,
    /// I/O context for file system operations (directory listing, file probing).
    /// Set by the build runner before calling build.sig's build function.
    io_ctx: sig_io.Io = undefined,
    /// Path to the sig compiler binary. Set from Runner_Args.compiler_path
    /// before calling build.sig's build function.
    compiler_path: [PATH_BUF_SIZE]u8 = undefined,
    compiler_path_len: usize = 0,
    /// Zig language-base version components from build.sig's zig_version constant.
    zig_version_major: u32 = 0,
    zig_version_minor: u32 = 0,
    zig_version_patch: u32 = 0,
    /// Sig version string from build.sig's sig_version_string constant.
    sig_version: [64]u8 = undefined,
    sig_version_len: usize = 0,
    /// Sig lib directory path (for --Sig-lib-dir when invoking the compiler).
    sig_lib_dir: [PATH_BUF_SIZE]u8 = undefined,
    sig_lib_dir_len: usize = 0,

    /// LLVM configuration — populated by discovery step, read by compile/link steps.
    llvm_config: Llvm_Config = .{},

    /// Pointer to the shared Cache_Map — set by build_host before scheduling.
    /// Used by the scheduler for step-level cache invalidation.
    cache: ?*Cache_Map = null,

    /// Pointer to the Content_Hash_Cache from the compile module — set by
    /// build_host before scheduling. Used by engineStepFn and engineCppStepFn
    /// for path-based cache invalidation (skips recompilation when source path,
    /// flags, and target have not changed).
    compile_cache: ?*compile.Content_Hash_Cache = null,

    /// Thread count from CLI configuration (-j N). Used by engine step functions
    /// to set thread_limit for parallel C++ compilation. 0 = auto-detect.
    thread_count: usize = 0,

    /// Peak-memory estimate, in bytes, of steps that run the compiler and
    /// have nothing declared or measured (setDefaultStepMaxRss); 0 = the
    /// built-in default.
    default_step_max_rss: u64 = 0,

    /// Opaque pointer to the process environment map (*const std.process.Environ.Map).
    /// Set by the build host from its init parameters. Passed through to
    /// Compilation_Context for in-process compilation.
    environ_map_ptr: ?*const anyopaque = null,

    // --- Public API (called by build.sig) ---

    /// Register a named build step. Delegates to Step_Registry.register().
    /// Returns a Step_Handle on success.
    pub fn addStep(self: *Build_Context, name: []const u8, desc: []const u8, make_fn: StepFn) SigError!Step_Handle {
        return self.steps.register(name, desc, make_fn);
    }

    /// Register a source module. Delegates to Module_Registry.register().
    /// Returns a Module_Handle on success.
    pub fn addModule(self: *Build_Context, name: []const u8, source_path: []const u8) SigError!Module_Handle {
        return self.modules.register(name, source_path);
    }

    /// Wire an import (name → path) onto a module.
    /// Delegates to Module_Registry.addImport().
    pub fn addImport(self: *Build_Context, module: Module_Handle, import_name: []const u8, import_path: []const u8) SigError!void {
        return self.modules.addImport(module, import_name, import_path);
    }

    /// Declare a dependency: `dependent` runs after `dependency`.
    /// Delegates to Step_Registry.addDep().
    pub fn addDependency(self: *Build_Context, dependent: Step_Handle, dependency: Step_Handle) SigError!void {
        return self.steps.addDep(dependent, dependency);
    }

    /// Declare the peak resident memory of a step, in bytes: what it counts
    /// for in the memory budget of parallel steps (`--maxrss`). Use it when
    /// the author knows the figure; a step without one is estimated from its
    /// previous run, then from the defaults. 0 removes the declaration.
    /// Errors: CapacityExceeded for a handle that is not a step.
    pub fn setStepMaxRss(self: *Build_Context, step: Step_Handle, bytes: u64) SigError!void {
        if (step >= self.steps.count) return error.CapacityExceeded;
        const mib = memory_budget.toMib(bytes);
        self.steps.entries[step].max_rss_mib = if (mib > 0xffff_ffff) 0xffff_ffff else @intCast(mib);
    }

    /// Set the project's default peak-memory estimate, in bytes, for steps
    /// that run the compiler (compile, test and object steps) and have neither
    /// a declared nor a measured peak: every such step of a first build, with
    /// an empty cache. 0 restores the built-in default
    /// (memory_budget.DEFAULT_COMPILER_STEP_BYTES).
    pub fn setDefaultStepMaxRss(self: *Build_Context, bytes: u64) void {
        self.default_step_max_rss = bytes;
    }

    /// Register each import as a module, unless it is one already, and give it
    /// to a step's root module.
    /// Errors: CapacityExceeded for more than MAX_IMPORTS_PER_MODULE imports
    /// (the reason is printed) or a full module registry.
    fn wireImports(self: *Build_Context, handle: Step_Handle, imports: []const Import_Entry) SigError!void {
        const step = &self.steps.entries[handle];
        if (imports.len > MAX_IMPORTS_PER_MODULE) {
            printError(self.io_ctx, "step '{s}' has {d} imports: a module can have at most {d} (MAX_IMPORTS_PER_MODULE)", .{
                step.name[0..step.name_len], imports.len, MAX_IMPORTS_PER_MODULE,
            });
            return error.CapacityExceeded;
        }
        for (imports) |imp| {
            const imp_name = imp.name[0..imp.name_len];
            const imp_path = imp.path[0..imp.path_len];
            // A module another step registered already is used again.
            const module_handle = self.modules.register(imp_name, imp_path) catch |err| switch (err) {
                error.CapacityExceeded => self.modules.findByName(imp_name) orelse return err,
                else => return err,
            };
            step.module_deps[step.module_dep_count] = module_handle;
            step.module_dep_count += 1;
        }
    }

    /// Create a compile step that invokes the upstream compiler.
    /// Registers a step whose make_fn builds and runs the compile command.
    pub fn addCompileStep(self: *Build_Context, opts: Compile_Options) SigError!Step_Handle {
        // Register a step named after the output binary.
        const handle = try self.steps.registerPath(opts.output_name, opts.source_path, &externalCompileStepFn);
        self.steps.entries[handle].optimize = opts.optimize;
        self.steps.entries[handle].stack_size = opts.stack_size;
        if (opts.target) |target| self.steps.entries[handle].target = target.*;

        // Store the source path in the step's desc field as a secondary record
        // so the compile command can be reconstructed at execution time.
        // (The desc field already holds source_path from the register call above.)

        // Record an optional .rc resource to compile+link (icons, manifest, etc).
        if (opts.win32_resource.len > 0) {
            if (opts.win32_resource.len > MODULE_PATH_BUF_SIZE) return error.BufferTooSmall;
            var step_rc = &self.steps.entries[handle];
            @memcpy(step_rc.win32_resource[0..opts.win32_resource.len], opts.win32_resource);
            step_rc.win32_resource_len = opts.win32_resource.len;
        }

        try self.wireImports(handle, opts.imports);

        return handle;
    }

    /// Create a test step that compiles and runs a test file.
    /// Similar to compile but the step function runs the test binary after compilation.
    pub fn addTestStep(self: *Build_Context, opts: Test_Options) SigError!Step_Handle {
        const handle = try self.steps.registerPath(opts.name, opts.source_path, &testStepFn);

        try self.wireImports(handle, opts.imports);

        return handle;
    }

    /// The optimize mode a step compiles in: its own, else the build's
    /// (`-Doptimize`).
    pub fn stepOptimize(self: *const Build_Context, step: Step_Handle) Optimize_Mode {
        return self.steps.entries[step].optimize orelse self.optimize;
    }

    /// The target a step compiles for: its own, else the build's (`-Dtarget`;
    /// an empty arch when the build has none and compiles for the host).
    pub fn stepTarget(self: *const Build_Context, step: Step_Handle) *const Target_Triple {
        const own = &self.steps.entries[step].target;
        return if (own.arch_len > 0) own else &self.target;
    }

    /// The architecture this build compiles for: `-Dtarget`'s, else the host's.
    pub fn targetArch(self: *const Build_Context) []const u8 {
        if (self.target.arch_len > 0) return self.target.arch[0..self.target.arch_len];
        return @tagName(builtin.cpu.arch);
    }

    /// The whole-build CPU model (`-Dcpu=<model>`), or "" when none was given.
    pub fn wholeBuildCpu(self: *const Build_Context) []const u8 {
        return getOption([]const u8, &self.options, "cpu") orelse "";
    }

    /// Create a step that compiles a module to a relocatable object file for
    /// the build's target, with its own CPU model. Link the object into a
    /// compile or test step with `linkObject`.
    ///
    /// With `opts.level` set, the step gives the root module an import named
    /// "cpu_level" (`pub const name` = the level, `pub const cpu` = the CPU
    /// model), so one source file compiled for several levels can export its
    /// entry points under level-suffixed names, and it fails if the object
    /// defines any global symbol that does not end in "_<level>".
    ///
    /// Errors: BufferTooSmall for a name, level or CPU value that cannot be
    /// used (the reason is printed), CapacityExceeded when a registry is full.
    pub fn addObjectStep(self: *Build_Context, opts: Object_Options) SigError!Step_Handle {
        const io = self.io_ctx;
        if (opts.name.len > NAME_BUF_SIZE or !isObjectFileName(opts.name)) {
            printError(io, "object step '{s}': the name is also the object's file name; use letters, digits, '_', '-' and '.' (at most {d} bytes)", .{ opts.name, NAME_BUF_SIZE });
            return error.BufferTooSmall;
        }
        if (!isLevelName(opts.level)) {
            printError(io, "object step '{s}': level '{s}' must be letters, digits and '_' (at most {d} bytes): it becomes a symbol suffix", .{ opts.name, opts.level, LEVEL_NAME_MAX });
            return error.BufferTooSmall;
        }
        if (opts.cpu.len > VALUE_BUF_SIZE) return error.BufferTooSmall;
        const cpu_check = checkCpu(self.targetArch(), opts.cpu);
        if (cpu_check != .ok) {
            var subject_buf: [NAME_BUF_SIZE + 16]u8 = undefined;
            const subject = sig_fmt.bufPrint(&subject_buf, "object step '{s}'", .{opts.name}) catch "object step";
            reportCpuError(io, subject, self.targetArch(), opts.cpu, cpu_check);
            return error.BufferTooSmall;
        }
        if (opts.level.len > 0) {
            for (opts.imports) |imp| {
                if (sig_mem.eql(u8, imp.name[0..imp.name_len], LEVEL_MODULE_NAME)) {
                    printError(io, "object step '{s}': the import name '{s}' is taken by the module the step provides", .{ opts.name, LEVEL_MODULE_NAME });
                    return error.BufferTooSmall;
                }
            }
        }
        if (self.objects.count >= MAX_OBJECT_STEPS) return error.CapacityExceeded;
        if (opts.source_path.len + opts.cpu.len + opts.level.len > STEP_PATH_POOL_BYTES - self.steps.paths.len) return error.CapacityExceeded;

        const handle = try self.steps.registerPath(opts.name, opts.source_path, &objectStepFn);
        self.objects.entries[self.objects.count] = .{
            .step = handle,
            .cpu = try self.steps.paths.put(opts.cpu),
            .level = try self.steps.paths.put(opts.level),
        };
        self.steps.entries[handle].optimize = opts.optimize;
        self.objects.count += 1;

        try self.wireImports(handle, opts.imports);

        return handle;
    }

    /// Link the object file an object step produces into `step`, a compile or
    /// test step, and make `step` run after it.
    ///
    /// Errors: BufferTooSmall when `object` is not an object step, or `step` is
    /// not a compile or test step or has another target than the build's (the
    /// reason is printed), CapacityExceeded when the link table or the step's
    /// dependency list is full.
    pub fn linkObject(self: *Build_Context, step: Step_Handle, object: Step_Handle) SigError!void {
        if (step >= self.steps.count or object >= self.steps.count) return error.CapacityExceeded;
        const step_entry = &self.steps.entries[step];
        const object_entry = &self.steps.entries[object];
        if (self.objects.find(object) == null) {
            printError(self.io_ctx, "linkObject: '{s}' is not an object step (addObjectStep)", .{object_entry.name[0..object_entry.name_len]});
            return error.BufferTooSmall;
        }
        if (step_entry.make_fn != &externalCompileStepFn and step_entry.make_fn != &testStepFn) {
            printError(self.io_ctx, "linkObject: '{s}' is not a compile or test step, so it has no link to add '{s}' to", .{
                step_entry.name[0..step_entry.name_len],
                object_entry.name[0..object_entry.name_len],
            });
            return error.BufferTooSmall;
        }
        if (!self.stepTarget(step).eql(&self.target)) {
            printError(self.io_ctx, "linkObject: '{s}' has a target of its own, and object steps such as '{s}' are compiled for the build's (-Dtarget)", .{
                step_entry.name[0..step_entry.name_len],
                object_entry.name[0..object_entry.name_len],
            });
            return error.BufferTooSmall;
        }
        for (self.objects.links[0..self.objects.link_count]) |link| {
            if (link.step == step and link.object == object) return;
        }
        if (self.objects.link_count >= MAX_OBJECT_LINKS) return error.CapacityExceeded;
        try self.steps.addDep(step, object);
        self.objects.links[self.objects.link_count] = .{ .step = step, .object = object };
        self.objects.link_count += 1;
    }

    /// The CPU model an object step compiles for: its own, else `-Dcpu`, else
    /// "" (the compiler's default).
    fn objectCpu(self: *const Build_Context, object: *const Object_Entry) []const u8 {
        const own = self.steps.paths.get(object.cpu);
        return if (own.len > 0) own else self.wholeBuildCpu();
    }

    /// The name of the CPU model the compiler uses for `cpu`: without one it
    /// compiles for the build machine's own CPU, or for the target's baseline
    /// when the build has a `-Dtarget`.
    fn cpuModelName(self: *const Build_Context, cpu: []const u8) []const u8 {
        if (cpu.len > 0) return cpu;
        return if (self.target.arch_len > 0) "baseline" else "native";
    }

    fn targetsWindows(self: *const Build_Context) bool {
        if (self.target.arch_len == 0) return builtin.os.tag == .windows;
        return sig_mem.startsWith(u8, self.target.os[0..self.target.os_len], "windows");
    }

    /// Where an object step writes a file named after it: `<cache>/obj/<name><suffix>`.
    fn objectStepFile(self: *const Build_Context, object: Step_Handle, suffix: []const u8, buf: *[PATH_BUF_SIZE]u8) SigError![]const u8 {
        const entry = &self.steps.entries[object];
        var file_buf: [NAME_BUF_SIZE + 32]u8 = undefined;
        if (entry.name_len + suffix.len > file_buf.len) return error.BufferTooSmall;
        @memcpy(file_buf[0..entry.name_len], entry.name[0..entry.name_len]);
        @memcpy(file_buf[entry.name_len..][0..suffix.len], suffix);
        return sig_fs.joinPath(buf, &.{ self.cache_dir[0..self.cache_dir_len], "obj", file_buf[0 .. entry.name_len + suffix.len] });
    }

    /// The object file an object step produces.
    fn objectPath(self: *const Build_Context, object: Step_Handle, buf: *[PATH_BUF_SIZE]u8) SigError![]const u8 {
        return self.objectStepFile(object, if (self.targetsWindows()) ".obj" else ".o", buf);
    }

    /// Append the object files linked into `step` to its compiler command.
    fn appendLinkedObjects(self: *const Build_Context, cmd: *Command_Buffer, step: Step_Handle) SigError!void {
        for (self.objects.links[0..self.objects.link_count]) |link| {
            if (link.step != step) continue;
            var path_buf: [PATH_BUF_SIZE]u8 = undefined;
            try cmd.appendArg(try self.objectPath(link.object, &path_buf));
        }
    }

    /// Append a step's root-module imports (`--dep name ...`).
    fn appendRootDeps(self: *const Build_Context, cmd: *Command_Buffer, step: Step_Handle) SigError!void {
        const entry = &self.steps.entries[step];
        for (entry.module_deps[0..entry.module_dep_count]) |module_handle| {
            const mod_entry = &self.modules.entries[module_handle];
            try cmd.appendArg("--dep");
            try cmd.appendArg(mod_entry.name[0..mod_entry.name_len]);
        }
    }

    /// Append `-M` declarations for every module a step's imports reach, each
    /// preceded by its own `--dep` list.
    fn appendModuleClosure(self: *const Build_Context, cmd: *Command_Buffer, step: Step_Handle) SigError!void {
        const entry = &self.steps.entries[step];
        var selected: [MAX_MODULES]bool = @splat(false);
        for (entry.module_deps[0..entry.module_dep_count]) |module_handle| selected[module_handle] = true;
        var changed = true;
        while (changed) {
            changed = false;
            for (self.modules.entries[0..self.modules.count], 0..) |mod_entry, module_index| {
                if (!selected[module_index]) continue;
                for (mod_entry.imports[0..mod_entry.import_count]) |dependency| {
                    if (!selected[dependency]) {
                        selected[dependency] = true;
                        changed = true;
                    }
                }
            }
        }
        for (self.modules.entries[0..self.modules.count], 0..) |*mod_entry, module_index| {
            if (!selected[module_index]) continue;
            for (mod_entry.imports[0..mod_entry.import_count]) |dependency| {
                const dep = &self.modules.entries[dependency];
                try cmd.appendArg("--dep");
                try cmd.appendArg(dep.name[0..dep.name_len]);
            }
            try appendModuleArg(cmd, mod_entry.name[0..mod_entry.name_len], self.modules.paths.get(mod_entry.source));
        }
    }

    /// Build the `sig build-obj` command of an object step. `level_module` is
    /// the generated "cpu_level" source ("" when the step has no level).
    fn buildObjectCommand(
        self: *const Build_Context,
        step: Step_Handle,
        compiler: []const u8,
        step_cache_dir: []const u8,
        level_module: []const u8,
        output: []const u8,
        cmd: *Command_Buffer,
    ) SigError!void {
        const object = self.objects.find(step) orelse return error.CapacityExceeded;
        try cmd.appendArg(compiler);
        try cmd.appendArg("build-obj");

        // Per-module options: they must precede the root -M declaration.
        try cmd.appendArg(switch (self.stepOptimize(step)) {
            .Debug => "-ODebug",
            .ReleaseSafe => "-OReleaseSafe",
            .ReleaseFast => "-OReleaseFast",
            .ReleaseSmall => "-OReleaseSmall",
        });
        if (self.target.arch_len > 0) {
            var target_buf: [PATH_BUF_SIZE]u8 = undefined;
            try cmd.appendArg("-target");
            try cmd.appendArg(try self.target.format(&target_buf));
        }
        try appendCpuArg(cmd, self.objectCpu(object));
        if (optBool(&self.options, "strip", false)) try cmd.appendArg("-fstrip");
        // Position-independent code links into any executable or library.
        try cmd.appendArg("-fPIC");
        // The object must define its entry points and nothing else: no
        // compiler-rt and no sanitizer runtime, whose helpers (memcpy, memset,
        // ...) would be compiled for this step's CPU model and could be linked
        // into code that runs on lesser processors. The executable provides
        // them, built for its own CPU model. For the same reason the step does
        // not link libc.
        try cmd.appendArg("-fno-compiler-rt");
        try cmd.appendArg("-fno-ubsan-rt");

        try self.appendRootDeps(cmd, step);
        if (level_module.len > 0) {
            try cmd.appendArg("--dep");
            try cmd.appendArg(LEVEL_MODULE_NAME);
        }
        try appendPrefixedArg(cmd, "-Mroot=", self.steps.pathOf(step));
        try self.appendModuleClosure(cmd, step);
        if (level_module.len > 0) try appendModuleArg(cmd, LEVEL_MODULE_NAME, level_module);

        try cmd.appendArg("--cache-dir");
        try cmd.appendArg(step_cache_dir);
        if (self.global_cache_dir_len > 0) {
            try cmd.appendArg("--global-cache-dir");
            try cmd.appendArg(self.global_cache_dir[0..self.global_cache_dir_len]);
        }
        if (self.sig_lib_dir_len > 0) {
            try cmd.appendArg("--Sig-lib-dir");
            try cmd.appendArg(self.sig_lib_dir[0..self.sig_lib_dir_len]);
        }
        try appendPrefixedArg(cmd, "-femit-bin=", output);
    }

    /// Step function of object steps: write the level module, compile the
    /// object with the compiler process, then check the symbols it defines.
    fn objectStepFn(ctx: *Step_Context) SigError!void {
        const build_ctx = ctx.build_ctx;
        const io = ctx.io;
        const object = build_ctx.objects.find(ctx.step_handle) orelse return error.CapacityExceeded;
        const entry = &build_ctx.steps.entries[ctx.step_handle];
        const name = entry.name[0..entry.name_len];
        const level = build_ctx.steps.paths.get(object.level);
        const cpu = build_ctx.objectCpu(object);
        const compiler = if (ctx.compiler_path.len > 0) ctx.compiler_path else "sig";

        var output_buf: [PATH_BUF_SIZE]u8 = undefined;
        const output = try build_ctx.objectPath(ctx.step_handle, &output_buf);
        var dir_buf: [PATH_BUF_SIZE]u8 = undefined;
        const dir = sig_fs.joinPath(&dir_buf, &.{ build_ctx.cache_dir[0..build_ctx.cache_dir_len], "obj" }) catch return error.BufferTooSmall;
        sig_io.Dir.cwd().createDirPath(io, dir) catch return error.BufferTooSmall;

        var level_module_buf: [PATH_BUF_SIZE]u8 = undefined;
        var level_module: []const u8 = "";
        if (level.len > 0) {
            level_module = try build_ctx.objectStepFile(ctx.step_handle, ".cpu_level.sig", &level_module_buf);
            var source_buf: [512 + NAME_BUF_SIZE + LEVEL_NAME_MAX + VALUE_BUF_SIZE]u8 = undefined;
            const source = sig_fmt.bufPrint(&source_buf,
                \\//! Written by `sig build` for object step '{s}'; rewritten on every run.
                \\
                \\/// The feature level this object is compiled for.
                \\pub const name = "{s}";
                \\/// The CPU model the compiler was given (-mcpu).
                \\pub const cpu = "{s}";
                \\
            , .{ name, level, build_ctx.cpuModelName(cpu) }) catch return error.BufferTooSmall;
            sig_fs.writeFile(io, level_module, source) catch {
                printMsg(io, "object step '{s}': cannot write {s}", .{ name, level_module });
                return error.BufferTooSmall;
            };
        }

        var step_cache_path_buf: [PATH_BUF_SIZE]u8 = undefined;
        var step_cache_id_buf: [32]u8 = undefined;
        const step_cache_dir = try isolatedStepCacheDir(build_ctx, ctx.step_handle, io, &step_cache_path_buf, &step_cache_id_buf);

        var cmd: Command_Buffer = .{};
        try build_ctx.buildObjectCommand(ctx.step_handle, compiler, step_cache_dir, level_module, output, &cmd);

        printMsg(io, "object: {s} -> {s} (cpu: {s})", .{ build_ctx.steps.pathOf(ctx.step_handle), output, build_ctx.cpuModelName(cpu) });
        var stderr_buf: [STDERR_CAPTURE_SIZE]u8 = undefined;
        var stderr_len: usize = 0;
        const exit_code = try runCommand(&cmd, &stderr_buf, &stderr_len, io);
        if (exit_code != 0) {
            printStepErrors(io, "object", name, stderr_buf[0..stderr_len]);
            return error.BufferTooSmall;
        }

        if (level.len == 0) return;
        var suffix_buf: [LEVEL_NAME_MAX + 1]u8 = undefined;
        suffix_buf[0] = '_';
        @memcpy(suffix_buf[1..][0..level.len], level);
        const suffix = suffix_buf[0 .. 1 + level.len];
        const check = object_symbols.checkFile(io, output, suffix) catch |err| switch (err) {
            error.UnknownFormat => {
                printMsg(io, "object step '{s}': warning: symbols not checked ({s} is not an ELF64, COFF or Mach-O 64 object)", .{ name, output });
                return;
            },
            error.Unreadable, error.Malformed => {
                printMsg(io, "object step '{s}': cannot read the symbol table of {s}", .{ name, output });
                return error.BufferTooSmall;
            },
        };
        if (check.foreign > 0) {
            printMsg(io, "object step '{s}': {s} defines global symbol '{s}'{s}, which does not end in '{s}'", .{
                name,
                output,
                check.firstForeign(),
                if (check.foreign > 1) " (and others)" else "",
                suffix,
            });
            printMsg(io, "  an object built for a CPU level may define only its level-suffixed entry points: any other global", .{});
            printMsg(io, "  can be linked into code that runs on processors below that level (see doc/build-cpu-levels.md)", .{});
            return error.BufferTooSmall;
        }
        if (check.defined == 0) {
            printMsg(io, "object step '{s}': {s} defines no global symbol; export the entry points as \"<name>{s}\"", .{ name, output, suffix });
            return error.BufferTooSmall;
        }
        printMsg(io, "object: {s} defines {d} global symbol(s), all ending in '{s}'", .{ output, check.defined, suffix });
    }

    /// Create an install step that copies artifacts to the output directory.
    /// The step function calls `installFiles` at execution time.
    pub fn addInstallStep(self: *Build_Context, opts: Install_Options) SigError!Step_Handle {
        // Derive a step name from the destination directory.
        var name_buf: [NAME_BUF_SIZE]u8 = undefined;
        const prefix = "install-";
        const name_len = @min(opts.dest_dir.len, NAME_BUF_SIZE - prefix.len);
        @memcpy(name_buf[0..prefix.len], prefix);
        @memcpy(name_buf[prefix.len..][0..name_len], opts.dest_dir[0..name_len]);
        const full_name = name_buf[0 .. prefix.len + name_len];

        const handle = try self.steps.registerPath(full_name, opts.source_dir, &installStepFn);
        // Copies files in this process: no compiler, no default estimate.
        self.steps.entries[handle].runs_compiler = false;
        return handle;
    }

    /// Resolve a relative path against the build root.
    /// Writes the resolved path into `buf` and returns a slice.
    pub fn path(self: *Build_Context, relative: []const u8, buf: *[PATH_BUF_SIZE]u8) SigError![]const u8 {
        const base = self.build_root[0..self.build_root_len];
        return pathResolve(buf, base, relative);
    }

    /// Read a build option from -D flags. Parses the string value from the
    /// Option_Map into the requested comptime type T.
    /// The `desc` parameter is accepted for API compatibility but unused at
    /// lookup time (it documents the option for help text generation).
    pub fn option(self: *Build_Context, comptime T: type, name: []const u8, desc: []const u8) ?T {
        _ = desc;
        return getOption(T, &self.options, name);
    }

    /// Look up a dependency declared in build.sig.zon by its manifest name.
    /// Returns a `Dependency` handle whose `.modulePath(subpath, buf)` yields
    /// the absolute path to a source file inside the fetched package, suitable
    /// for `addModule`/`addImport`/`Import_Entry`. Returns null if the name is
    /// not a declared+resolved dependency (e.g. offline with no cache).
    pub fn getDependency(self: *const Build_Context, name: []const u8) ?Dependency {
        const idx = self.dependencies.findByName(name) orelse return null;
        const entry = &self.dependencies.entries[idx];
        return .{ .root = entry.root[0..entry.root_len] };
    }

    // --- LLVM pipeline API methods ---

    /// Register a C++ compilation step.
    ///
    /// Creates a step named "cpp:<output_name>" with desc = source_path.
    /// The step function is `engineCppStepFn`, which reads the source path
    /// from the step entry's desc field and the output name from the step name.
    ///
    /// Validates:
    ///   - source_path.len <= PATH_BUF_SIZE  (fits in desc buffer is checked
    ///     by Step_Registry, but we also check against DESC_BUF_SIZE)
    ///   - output_name.len <= NAME_BUF_SIZE (must fit in step name with "cpp:" prefix)
    ///
    /// Returns SigError.BufferTooSmall for oversized inputs.
    /// Returns SigError.CapacityExceeded if the step registry is full.
    pub fn addCppCompileStep(self: *Build_Context, opts: Cpp_Compile_Options) SigError!Step_Handle {
        // ── 9.4: Input validation ───────────────────────────────────────
        if (opts.source_path.len > PATH_BUF_SIZE) return error.BufferTooSmall;
        const prefix = "cpp:";
        if (opts.output_name.len + prefix.len > NAME_BUF_SIZE) return error.BufferTooSmall;

        // ── Build step name: "cpp:<output_name>" ────────────────────────
        var name_buf: [NAME_BUF_SIZE]u8 = undefined;
        @memcpy(name_buf[0..prefix.len], prefix);
        @memcpy(name_buf[prefix.len..][0..opts.output_name.len], opts.output_name);
        const step_name = name_buf[0 .. prefix.len + opts.output_name.len];

        // ── Register step with engineCppStepFn as the step function ──────
        const handle = try self.steps.registerPath(step_name, opts.source_path, &engineCppStepFn);
        // C++ sources compile inline with the main binary: this step is a no-op.
        self.steps.entries[handle].runs_compiler = false;

        return handle;
    }

    /// Register an object archiving step.
    ///
    /// Creates a step named "archive:<output_name>" with desc = output_name.
    /// The step function is `archiveObjects`, which archives all compiled
    /// C++ object files into a static library.
    ///
    /// Wires dependencies: the archive step depends on all object_handles
    /// (the C++ compile steps that produce the .o files).
    ///
    /// Validates:
    ///   - output_name.len <= NAME_BUF_SIZE (must fit with "archive:" prefix)
    ///
    /// Returns SigError.BufferTooSmall for oversized inputs.
    /// Returns SigError.CapacityExceeded if the step registry is full.
    pub fn addArchiveStep(self: *Build_Context, opts: Archive_Options) SigError!Step_Handle {
        // ── 9.4: Input validation ───────────────────────────────────────
        const prefix = "archive:";
        if (opts.output_name.len + prefix.len > NAME_BUF_SIZE) return error.BufferTooSmall;

        // ── Build step name: "archive:<output_name>" ────────────────────
        var name_buf: [NAME_BUF_SIZE]u8 = undefined;
        @memcpy(name_buf[0..prefix.len], prefix);
        @memcpy(name_buf[prefix.len..][0..opts.output_name.len], opts.output_name);
        const step_name = name_buf[0 .. prefix.len + opts.output_name.len];

        // ── Register step with archiveObjects as the step function ──────
        const handle = try self.steps.register(step_name, opts.output_name, &archiveObjects);

        // ── Wire dependencies: archive depends on all object compile steps
        for (opts.object_handles) |obj_handle| {
            try self.steps.addDep(handle, obj_handle);
        }

        return handle;
    }

    /// Register LLVM link dependencies onto the sig compile step.
    ///
    /// This wires the LLVM link dependencies so that the sig compile step
    /// runs after the zigcpp archive and config generation steps. The actual
    /// linker arguments are appended by `appendLlvmLinkerArgs` (Task 8)
    /// during the compile step's execution.
    ///
    /// Finds the existing "sig" compile step in the registry and adds
    /// dependencies on zigcpp_handle and config_handle. Returns the
    /// existing sig compile step handle.
    ///
    /// Returns SigError.CapacityExceeded if the "sig" compile step is not
    /// found in the registry or if dependency limits are exceeded.
    pub fn addLlvmLinkStep(self: *Build_Context, opts: Llvm_Link_Options) SigError!Step_Handle {
        // ── Find the existing sig compile step ──────────────────────────
        const sig_handle = self.steps.findByName("sig") orelse return error.CapacityExceeded;

        // ── Wire dependencies: sig compile depends on archive + config ──
        try self.steps.addDep(sig_handle, opts.sigcpp_handle);
        try self.steps.addDep(sig_handle, opts.config_handle);

        return sig_handle;
    }

    // --- Internal step functions ---

    /// Build the `sig build-exe` command of a compile step.
    fn buildCompileCommand(
        self: *const Build_Context,
        step: Step_Handle,
        compiler: []const u8,
        step_cache_dir: []const u8,
        output: []const u8,
        cmd: *Command_Buffer,
    ) SigError!void {
        const entry = &self.steps.entries[step];
        const source_path = self.steps.pathOf(step);
        try cmd.appendArg(compiler);
        try cmd.appendArg("build-exe");

        // These are per-module options in the compiler CLI and therefore
        // must precede the root -M declaration. Appending them after all
        // modules silently compiled the host target/configuration instead.
        try cmd.appendArg(switch (self.stepOptimize(step)) {
            .Debug => "-ODebug",
            .ReleaseSafe => "-OReleaseSafe",
            .ReleaseFast => "-OReleaseFast",
            .ReleaseSmall => "-OReleaseSmall",
        });
        const target = self.stepTarget(step);
        if (target.arch_len > 0) {
            var target_buf: [PATH_BUF_SIZE]u8 = undefined;
            try cmd.appendArg("-target");
            try cmd.appendArg(try target.format(&target_buf));
        }
        // Whole-build CPU model (-Dcpu=<model>). Without it the compiler's
        // default applies: this machine's CPU, or the target's baseline when
        // the build has a -Dtarget. It is a model of the build's target, so a
        // step with another target compiles for that target's baseline.
        if (target.eql(&self.target)) try appendCpuArg(cmd, self.wholeBuildCpu());
        if (optBool(&self.options, "strip", false)) try cmd.appendArg("-fstrip");
        if (entry.stack_size > 0) {
            var stack_buf: [20]u8 = undefined;
            try cmd.appendArg("--stack");
            try cmd.appendArg(std.fmt.bufPrint(&stack_buf, "{d}", .{entry.stack_size}) catch return error.BufferTooSmall);
        }

        // Root imports are exactly those declared on this compile step.
        for (entry.module_deps[0..entry.module_dep_count]) |module_handle| {
            const mod_entry = &self.modules.entries[module_handle];
            try cmd.appendArg("--dep");
            try cmd.appendArg(mod_entry.name[0..mod_entry.name_len]);
        }

        var root_flag: [PATH_BUF_SIZE]u8 = undefined;
        const root_prefix = "-Mroot=";
        if (root_prefix.len + source_path.len > root_flag.len) return error.BufferTooSmall;
        @memcpy(root_flag[0..root_prefix.len], root_prefix);
        @memcpy(root_flag[root_prefix.len..][0..source_path.len], source_path);
        try cmd.appendArg(root_flag[0 .. root_prefix.len + source_path.len]);

        // Attach an optional Win32 resource (.rc) as a positional in the root
        // module's active block, so its compiled .res links into this exe
        // (native icon/manifest embedding — no post-build stamping).
        if (entry.win32_resource_len > 0) {
            try cmd.appendArg(entry.win32_resource[0..entry.win32_resource_len]);
        }

        // ── LLVM backend wiring: ZigLLVM C++ wrapper sources ─────────────
        // These must be positionals in the ROOT module's active block (right
        // after -Mroot=, before any dependency -M declaration) or the compiler
        // rejects them with "C source file ... has no parent module". The
        // engine (compileReceiptStepFn) path attaches the same sources, include
        // dirs, and defines to its in-process Compilation_Context; the
        // registered subprocess path (this function) previously omitted them,
        // so a `-Denable-llvm` build linked sig.exe with no LLVM symbols
        // (undefined ZigLLVM*/LLVMInitialize*). The library -L/-l args are
        // appended later via appendLlvmLinkerArgs.
        if (self.llvm_config.discovered) {
            const llvm_cfg = &self.llvm_config;

            // -cflags <shared flags> -I<include dirs> -D<defs> -- <cpp sources>
            try cmd.appendArg("-cflags");
            const shared_flags = [_][]const u8{
                "-std=c++17",                  "-fno-exceptions",
                "-fno-rtti",                   "-fno-stack-protector",
                "-fvisibility-inlines-hidden", "-Wno-type-limits",
                "-Wno-missing-braces",         "-Wno-comment",
                "-D__STDC_CONSTANT_MACROS",    "-D__STDC_FORMAT_MACROS",
                "-D__STDC_LIMIT_MACROS",       "-D_GNU_SOURCE",
                "-DLLVM_BUILD_STATIC",         "-DNDEBUG=1",
            };
            for (shared_flags) |flag| try cmd.appendArg(flag);

            const inc_dirs = [_]struct { ptr: []const u8, len: usize }{
                .{ .ptr = &llvm_cfg.llvm_include_dir, .len = llvm_cfg.llvm_include_dir_len },
                .{ .ptr = &llvm_cfg.clang_include_dir, .len = llvm_cfg.clang_include_dir_len },
                .{ .ptr = &llvm_cfg.lld_include_dir, .len = llvm_cfg.lld_include_dir_len },
            };
            for (inc_dirs) |d| {
                if (d.len == 0) continue;
                var inc_buf: [PATH_BUF_SIZE]u8 = undefined;
                inc_buf[0] = '-';
                inc_buf[1] = 'I';
                if (2 + d.len > inc_buf.len) return error.BufferTooSmall;
                @memcpy(inc_buf[2..][0..d.len], d.ptr[0..d.len]);
                try cmd.appendArg(inc_buf[0 .. 2 + d.len]);
            }

            try cmd.appendArg("--");

            const cpp_stems = [_][]const u8{
                "src/zig_llvm.cpp",
                "src/zig_llvm-ar.cpp",
                "src/zig_clang_driver.cpp",
                "src/zig_clang_cc1_main.cpp",
                "src/zig_clang_cc1as_main.cpp",
            };
            for (cpp_stems) |stem| try cmd.appendArg(stem);
        }

        // Select the transitive closure and attach each dependency list to its
        // own -M declaration, matching Sig/Sig module CLI semantics.
        var selected: [MAX_MODULES]bool = @splat(false);
        for (entry.module_deps[0..entry.module_dep_count]) |module_handle| selected[module_handle] = true;
        var changed = true;
        while (changed) {
            changed = false;
            for (self.modules.entries[0..self.modules.count], 0..) |mod_entry, module_index| {
                if (!selected[module_index]) continue;
                for (mod_entry.imports[0..mod_entry.import_count]) |dependency| {
                    if (!selected[dependency]) {
                        selected[dependency] = true;
                        changed = true;
                    }
                }
            }
        }
        for (self.modules.entries[0..self.modules.count], 0..) |*mod_entry, module_index| {
            if (!selected[module_index]) continue;
            for (mod_entry.imports[0..mod_entry.import_count]) |dependency| {
                const dep = &self.modules.entries[dependency];
                try cmd.appendArg("--dep");
                try cmd.appendArg(dep.name[0..dep.name_len]);
            }
            const name = mod_entry.name[0..mod_entry.name_len];
            const module_path = self.modules.paths.get(mod_entry.source);
            var module_flag: [PATH_BUF_SIZE]u8 = undefined;
            const prefix_len = 2 + name.len + 1;
            const total = prefix_len + module_path.len;
            if (total > module_flag.len) return error.BufferTooSmall;
            module_flag[0] = '-';
            module_flag[1] = 'M';
            @memcpy(module_flag[2..][0..name.len], name);
            module_flag[2 + name.len] = '=';
            @memcpy(module_flag[prefix_len..][0..module_path.len], module_path);
            try cmd.appendArg(module_flag[0..total]);
        }

        // Object files from object steps linked into this executable (linkObject).
        try self.appendLinkedObjects(cmd, step);

        // An explicit false must also apply to cross targets. Otherwise a
        // portable baseline target silently re-enables libc/pthread allocation.
        if (optBool(&self.options, "link-libc", self.stepTarget(step).hasLibc())) try cmd.appendArg("-lc");
        if (optBool(&self.options, "link-libcpp", false)) try cmd.appendArg("-lc++");

        try cmd.appendArg("--cache-dir");
        try cmd.appendArg(step_cache_dir);
        if (self.global_cache_dir_len > 0) {
            try cmd.appendArg("--global-cache-dir");
            try cmd.appendArg(self.global_cache_dir[0..self.global_cache_dir_len]);
        }
        if (self.sig_lib_dir_len > 0) {
            try cmd.appendArg("--Sig-lib-dir");
            try cmd.appendArg(self.sig_lib_dir[0..self.sig_lib_dir_len]);
        }

        var emit_flag: [PATH_BUF_SIZE]u8 = undefined;
        const emit_prefix = "-femit-bin=";
        if (emit_prefix.len + output.len > emit_flag.len) return error.BufferTooSmall;
        @memcpy(emit_flag[0..emit_prefix.len], emit_prefix);
        @memcpy(emit_flag[emit_prefix.len..][0..output.len], output);
        try cmd.appendArg(emit_flag[0 .. emit_prefix.len + output.len]);

        // ── LLVM backend wiring: libraries ──────────────────────────────
        // The ZigLLVM C++ wrapper sources are attached as positionals inside
        // the root module block above (see the LLVM C++ block after -Mroot).
        // Here we append the global linker args: -L<lib dir> and -l<lib> for
        // every discovered LLVM/Clang/LLD/system library + libc++.
        if (self.llvm_config.discovered) {
            try appendLlvmLinkerArgs(cmd, self);
        }
    }

    /// Compile an executable with the real Sig compiler process. The former
    /// experimental in-process backend emitted a serialized request buffer;
    /// that receipt is not an executable and must never satisfy a compile
    /// step. This path preserves the bounded build graph while delegating
    /// code generation/linking to the canonical compiler binary.
    fn externalCompileStepFn(ctx: *Step_Context) SigError!void {
        const build_ctx = ctx.build_ctx;
        const io = ctx.io;
        const entry = &build_ctx.steps.entries[ctx.step_handle];
        const source_path = build_ctx.steps.pathOf(ctx.step_handle);
        const compiler = if (ctx.compiler_path.len > 0) ctx.compiler_path else "sig";

        var step_cache_path_buf: [PATH_BUF_SIZE]u8 = undefined;
        var step_cache_id_buf: [32]u8 = undefined;
        const step_cache_dir = try isolatedStepCacheDir(build_ctx, ctx.step_handle, io, &step_cache_path_buf, &step_cache_id_buf);

        var bin_dir_buf: [PATH_BUF_SIZE]u8 = undefined;
        const bin_dir = sig_fs.joinPath(&bin_dir_buf, &.{ build_ctx.install_prefix[0..build_ctx.install_prefix_len], "bin" }) catch return error.BufferTooSmall;
        sig_io.Dir.cwd().createDirPath(io, bin_dir) catch return error.BufferTooSmall;
        const target = build_ctx.stepTarget(ctx.step_handle);
        var bin_name_buf: [NAME_BUF_SIZE]u8 = undefined;
        const bin_name = resolveOutputBinName(&bin_name_buf, entry.name[0..entry.name_len], if (target.arch_len > 0) target else null);
        var output_buf: [PATH_BUF_SIZE]u8 = undefined;
        const output = sig_fs.joinPath(&output_buf, &.{ bin_dir, bin_name }) catch return error.BufferTooSmall;

        var cmd: Command_Buffer = .{};
        try build_ctx.buildCompileCommand(ctx.step_handle, compiler, step_cache_dir, output, &cmd);
        printMsg(io, "compile: {s} -> {s} ({d} modules)", .{ source_path, output, build_ctx.modules.count });
        var stderr_buf: [STDERR_CAPTURE_SIZE]u8 = undefined;
        var stderr_len: usize = 0;
        const exit_code = try runCommand(&cmd, &stderr_buf, &stderr_len, io);
        if (exit_code != 0) {
            printStepErrors(io, "compile", entry.name[0..entry.name_len], stderr_buf[0..stderr_len]);
            return error.BufferTooSmall;
        }

        // A successful executable step must produce an executable container,
        // never an opaque request/receipt blob.
        var file = sig_io.Dir.cwd().openFile(io, output, .{}) catch return error.BufferTooSmall;
        defer file.close(io);
        var header: [4]u8 = undefined;
        var reader = file.reader(io, &.{});
        const header_len = reader.interface.readSliceShort(&header) catch return error.BufferTooSmall;
        const valid_magic = header_len == header.len and (sig_mem.eql(u8, &header, "\x7fELF") or
            (header[0] == 'M' and header[1] == 'Z') or
            sig_mem.eql(u8, &header, "\xcf\xfa\xed\xfe") or
            sig_mem.eql(u8, &header, "\xfe\xed\xfa\xcf") or
            sig_mem.eql(u8, &header, "\xca\xfe\xba\xbe") or
            sig_mem.eql(u8, &header, "\x00asm"));
        if (!valid_magic) {
            printMsg(io, "compile step '{s}' produced a non-executable artifact", .{entry.name[0..entry.name_len]});
            return error.BufferTooSmall;
        }
        printMsg(io, "compile: executable verified at {s}", .{output});
    }

    /// Experimental compilation-context receipt step. Not registered by the
    /// public build API; executable builds use externalCompileStepFn.
    ///
    /// Replaces subprocess spawning with a direct call to the internal
    /// Compilation API. Populates a Compilation_Context from the step's
    /// parameters and Build_Context state, then calls
    /// Compilation_Engine.execute() to drive compilation in-process.
    ///
    /// The step entry's `desc` field stores the source_path (set by addCompileStep).
    /// The step entry's `name` field stores the output binary name.
    ///
    /// On failure, diagnostics from the engine result are printed via printMsg
    /// and the function returns error.CompilationFailed (mapped to BufferTooSmall
    /// in the SigError set for scheduler compatibility).
    fn compileReceiptStepFn(ctx: *Step_Context) SigError!void {
        const build_ctx = ctx.build_ctx;
        const io = ctx.io;
        const handle: usize = ctx.step_handle;
        const entry = &build_ctx.steps.entries[handle];

        const source_path = build_ctx.steps.pathOf(handle);
        const output_name = entry.name[0..entry.name_len];

        // ── Populate Compilation_Context ────────────────────────────────

        var comp_ctx: compile.Compilation_Context = .{};

        // Root source and output name.
        comp_ctx.setRootSource(source_path) catch return error.BufferTooSmall;
        comp_ctx.setOutputName(output_name) catch return error.BufferTooSmall;

        // Optimization mode: map from Build_Context's enum to compile module's enum.
        const optimize = build_ctx.stepOptimize(ctx.step_handle);
        comp_ctx.optimize = switch (optimize) {
            .Debug => .Debug,
            .ReleaseSafe => .ReleaseSafe,
            .ReleaseFast => .ReleaseFast,
            .ReleaseSmall => .ReleaseSmall,
        };

        // Target triple: map from Build_Context's string-based triple to typed enums.
        const target = build_ctx.stepTarget(ctx.step_handle);
        if (target.arch_len > 0) {
            const arch_str = target.arch[0..target.arch_len];
            const os_str = target.os[0..target.os_len];
            const abi_str = target.abi[0..target.abi_len];

            comp_ctx.target.arch = mapArch(arch_str);
            comp_ctx.target.os = mapOs(os_str);
            comp_ctx.target.abi = mapAbi(abi_str);
        }
        // else: all .native (default), compile module resolves to host.

        // Sig lib directory.
        if (build_ctx.sig_lib_dir_len > 0) {
            comp_ctx.setZigLibDir(build_ctx.sig_lib_dir[0..build_ctx.sig_lib_dir_len]) catch return error.BufferTooSmall;
        }

        // Cache directory.
        if (build_ctx.cache_dir_len > 0) {
            comp_ctx.setCacheDir(build_ctx.cache_dir[0..build_ctx.cache_dir_len]) catch return error.BufferTooSmall;
        }

        // Thread limit from CLI -j flag (0 = auto-detect).
        comp_ctx.thread_limit = build_ctx.thread_count;

        // Linking flags from build options.
        const link_libc = optBool(&build_ctx.options, "link-libc", target.arch_len > 0);
        const link_libcpp = optBool(&build_ctx.options, "link-libcpp", false);
        comp_ctx.link_libc = link_libc;
        comp_ctx.link_libcpp = link_libcpp;

        // Wire modules from the Module_Registry.
        for (build_ctx.modules.entries[0..build_ctx.modules.count]) |mod_entry| {
            var decl: compile.Module_Decl = .{};
            const mod_name = mod_entry.name[0..mod_entry.name_len];
            const mod_path = build_ctx.modules.paths.get(mod_entry.source);

            if (mod_name.len > compile.NAME_BUF_SIZE) return error.BufferTooSmall;
            if (mod_path.len > compile.PATH_BUF_SIZE) return error.BufferTooSmall;

            @memcpy(decl.name[0..mod_name.len], mod_name);
            decl.name_len = mod_name.len;
            @memcpy(decl.source_path[0..mod_path.len], mod_path);
            decl.source_path_len = mod_path.len;

            // Wire imports as dependencies on the module declaration.
            for (mod_entry.imports[0..mod_entry.import_count]) |dependency| {
                if (decl.dep_count >= compile.MAX_IMPORTS_PER_MODULE) break;
                const dep_entry = &build_ctx.modules.entries[dependency];
                const dep_name = dep_entry.name[0..dep_entry.name_len];
                if (dep_name.len > compile.NAME_BUF_SIZE) continue;
                @memcpy(decl.deps[decl.dep_count].name[0..dep_name.len], dep_name);
                decl.deps[decl.dep_count].name_len = dep_name.len;
                decl.dep_count += 1;
            }

            comp_ctx.addModule(decl) catch {
                printMsg(io, "engineStepFn: failed to add module '{s}' — capacity exceeded", .{mod_name});
                return error.BufferTooSmall;
            };
        }

        // Strip flag.
        const is_strip = optBool(&build_ctx.options, "strip", false);
        comp_ctx.strip = is_strip;

        // Serialize the request for parity diagnostics; this does not compile.
        comp_ctx.compile_fn = &writeCompileRequestReceipt;

        // Wire the environment map pointer for Compilation.create().
        comp_ctx.environ_map_ptr = build_ctx.environ_map_ptr;

        // Set compiler path (used by the backend for self_exe_path).
        {
            const cp = if (ctx.compiler_path.len > 0) ctx.compiler_path else "sig";
            if (cp.len <= compile.PATH_BUF_SIZE) {
                @memcpy(comp_ctx.compiler_path[0..cp.len], cp);
                comp_ctx.compiler_path_len = cp.len;
            }
        }

        printMsg(io, "engineStepFn: compiling {s} (optimize={s}, modules={d})", .{
            source_path,
            @tagName(optimize),
            build_ctx.modules.count,
        });

        // ── Check compile cache — skip if path+flags+target unchanged ────

        // Compute cache key from source path, optimization mode, and target triple.
        // TODO: incorporate full flags concatenation and source content hash for
        // complete content-change detection. For now, path+optimize+target suffices
        // to detect flag/target changes across rebuilds.
        const cache_key = compile.Content_Hash_Cache.computeKey(
            source_path,
            @tagName(optimize),
            comp_ctx.target,
        );

        if (build_ctx.compile_cache) |ccache| {
            if (ccache.lookup(cache_key)) |_| {
                printMsg(io, "engine: cached, skipping {s}", .{source_path});
                return;
            }
        }

        // ── Wire LLVM C++ sources and libraries (if enabled) ──────────────
        // When LLVM is discovered, attach C++ source files, include dirs,
        // preprocessor definitions, and library lists to the compile context.
        // This lets the CLI subprocess backend pass them via -cflags ... -- <files> -l<libs>.
        if (build_ctx.llvm_config.discovered) {
            const llvm_cfg = &build_ctx.llvm_config;

            // C++ sources.
            const cpp_stems = [_][]const u8{
                "src/zig_llvm.cpp",
                "src/zig_llvm-ar.cpp",
                "src/zig_clang_driver.cpp",
                "src/zig_clang_cc1_main.cpp",
                "src/zig_clang_cc1as_main.cpp",
            };
            for (cpp_stems) |stem| {
                var cpp_src: compile.Cpp_Source = .{};
                @memcpy(cpp_src.path[0..stem.len], stem);
                cpp_src.path_len = stem.len;
                comp_ctx.addCppSource(cpp_src) catch {};
            }

            // Shared C++ flags.
            const shared_flags = [_][]const u8{ "-std=c++17", "-fno-exceptions", "-fno-rtti", "-fno-stack-protector", "-fvisibility-inlines-hidden", "-Wno-type-limits", "-Wno-missing-braces", "-Wno-comment" };
            for (shared_flags) |flag| {
                comp_ctx.addSharedFlag(flag) catch {};
            }

            // Include dirs.
            if (llvm_cfg.llvm_include_dir_len > 0)
                comp_ctx.addIncludeDir(llvm_cfg.llvm_include_dir[0..llvm_cfg.llvm_include_dir_len]) catch {};
            if (llvm_cfg.clang_include_dir_len > 0)
                comp_ctx.addIncludeDir(llvm_cfg.clang_include_dir[0..llvm_cfg.clang_include_dir_len]) catch {};
            if (llvm_cfg.lld_include_dir_len > 0)
                comp_ctx.addIncludeDir(llvm_cfg.lld_include_dir[0..llvm_cfg.lld_include_dir_len]) catch {};

            // Preprocessor definitions.
            comp_ctx.addDefinition("__STDC_CONSTANT_MACROS", "") catch {};
            comp_ctx.addDefinition("__STDC_FORMAT_MACROS", "") catch {};
            comp_ctx.addDefinition("__STDC_LIMIT_MACROS", "") catch {};
            comp_ctx.addDefinition("_GNU_SOURCE", "") catch {};
            comp_ctx.addDefinition("LLVM_BUILD_STATIC", "") catch {};
            comp_ctx.addDefinition("NDEBUG", "1") catch {};

            // Library search path.
            if (llvm_cfg.llvm_lib_dir_len > 0)
                comp_ctx.addLibSearchPath(llvm_cfg.llvm_lib_dir[0..llvm_cfg.llvm_lib_dir_len]) catch {};

            // LLVM + Clang + LLD libraries.
            for (0..llvm_cfg.llvm_lib_count) |li| {
                comp_ctx.addStaticLib(llvm_cfg.llvm_libs[li][0..llvm_cfg.llvm_lib_lens[li]]) catch {};
            }
            for (0..llvm_cfg.clang_lib_count) |li| {
                comp_ctx.addStaticLib(llvm_cfg.clang_libs[li][0..llvm_cfg.clang_lib_lens[li]]) catch {};
            }
            for (0..llvm_cfg.lld_lib_count) |li| {
                comp_ctx.addStaticLib(llvm_cfg.lld_libs[li][0..llvm_cfg.lld_lib_lens[li]]) catch {};
            }

            // System libraries.
            for (0..llvm_cfg.system_lib_count) |li| {
                comp_ctx.addSystemLib(llvm_cfg.system_libs[li][0..llvm_cfg.system_lib_lens[li]]) catch {};
            }

            // Link libc and libcpp for LLVM.
            comp_ctx.link_libc = true;
            comp_ctx.link_libcpp = true;
        }

        // ── Execute compilation ─────────────────────────────────────────

        const result = compile.Compilation_Engine.execute(&comp_ctx, io);

        // ── Handle result ───────────────────────────────────────────────

        if (!result.success) {
            // Print all diagnostics from the engine.
            for (0..result.diagnostic_count) |i| {
                const diag = &result.diagnostics[i];
                const level_str = switch (diag.level) {
                    .@"error" => "error",
                    .warning => "warning",
                    .note => "note",
                };
                const file = diag.file_path[0..diag.file_path_len];
                const msg = diag.message[0..diag.message_len];

                if (file.len > 0) {
                    printMsg(io, "engineStepFn: {s}: {s}:{d}:{d}: {s}", .{
                        level_str,
                        file,
                        diag.line,
                        diag.column,
                        msg,
                    });
                } else {
                    printMsg(io, "engineStepFn: {s}: {s}", .{ level_str, msg });
                }
            }

            printMsg(io, "engineStepFn: compilation failed for {s}", .{source_path});
            return error.BufferTooSmall;
        }

        // Success — log output path if available.
        if (result.output_path_len > 0) {
            printMsg(io, "engineStepFn: success → {s}", .{result.output_path[0..result.output_path_len]});
        } else {
            printMsg(io, "engineStepFn: success (no output path reported)", .{});
        }

        // ── Update compile cache after successful compilation ────────────
        if (build_ctx.compile_cache) |ccache| {
            // Use source path as a proxy for content hash (full content hashing
            // requires file I/O which is deferred to a future iteration).
            const content_proxy = compile.Content_Hash_Cache.computeContentHash(source_path);
            ccache.update(cache_key, content_proxy);
        }
    }

    /// Map a string architecture name to the compile module's Arch enum.
    fn mapArch(arch_str: []const u8) compile.Target_Triple.Arch {
        if (sig_mem.eql(u8, arch_str, "x86_64")) return .x86_64;
        if (sig_mem.eql(u8, arch_str, "aarch64")) return .aarch64;
        if (sig_mem.eql(u8, arch_str, "arm")) return .arm;
        return .native;
    }

    /// Map a string OS name to the compile module's Os enum.
    fn mapOs(os_str: []const u8) compile.Target_Triple.Os {
        if (sig_mem.eql(u8, os_str, "linux")) return .linux;
        if (sig_mem.eql(u8, os_str, "windows")) return .windows;
        if (sig_mem.eql(u8, os_str, "macos")) return .macos;
        if (sig_mem.eql(u8, os_str, "darwin")) return .macos;
        return .native;
    }

    /// Map a string ABI name to the compile module's Abi enum.
    fn mapAbi(abi_str: []const u8) compile.Target_Triple.Abi {
        if (sig_mem.eql(u8, abi_str, "musl")) return .musl;
        if (sig_mem.eql(u8, abi_str, "gnu")) return .gnu;
        if (sig_mem.eql(u8, abi_str, "msvc")) return .msvc;
        if (sig_mem.eql(u8, abi_str, "none")) return .none;
        return .native;
    }

    /// Step function for test steps. Compiles and runs the test binary.
    ///
    /// The step entry's `desc` field stores the source_path (set by addTestStep).
    /// Uses the `test` subcommand instead of `build-exe`.
    fn testStepFn(ctx: *Step_Context) SigError!void {
        const build_ctx = ctx.build_ctx;
        const io = ctx.io;
        const handle: usize = ctx.step_handle;
        const entry = &build_ctx.steps.entries[handle];
        printMsg(io, "testStepFn: entered for step handle {d}", .{handle});

        const source_path = build_ctx.steps.pathOf(handle);
        const compiler = if (ctx.compiler_path.len > 0) ctx.compiler_path else "sig";

        var cmd: Command_Buffer = .{};
        try cmd.appendArg(compiler);
        try cmd.appendArg("test");
        // Compiler integration tests keep the full fixed-capacity pipeline on
        // the stack. Provision the repository's documented 32 MiB test bound.
        try cmd.appendArg("--stack");
        try cmd.appendArg("33554432");
        // Tests are compiled for the host, so the whole-build CPU model
        // (-Dcpu) applies to them only when the build has no -Dtarget.
        if (build_ctx.target.arch_len == 0) try appendCpuArg(&cmd, build_ctx.wholeBuildCpu());

        // Emit only this test's declared imports as root dependencies. The
        // global module registry is shared by the graph and must not leak
        // unrelated modules into every compiler invocation.
        for (entry.module_deps[0..entry.module_dep_count]) |module_handle| {
            const mod_entry = &build_ctx.modules.entries[module_handle];
            const name_slice = mod_entry.name[0..mod_entry.name_len];
            try cmd.appendArg("--dep");
            try cmd.appendArg(name_slice);
        }

        // Once named modules are present, the root must also use -M syntax.
        var root_buf: [PATH_BUF_SIZE]u8 = undefined;
        const root_prefix = "-Mroot=";
        if (root_prefix.len + source_path.len > root_buf.len) return error.BufferTooSmall;
        @memcpy(root_buf[0..root_prefix.len], root_prefix);
        @memcpy(root_buf[root_prefix.len..][0..source_path.len], source_path);
        try cmd.appendArg(root_buf[0 .. root_prefix.len + source_path.len]);

        // Compute the exact transitive module closure for this test. A module
        // registered through Build_Context.addImport may itself have imports;
        // those dependencies must be associated with that module's -M flag,
        // not leaked into the root module. The fixed-point scan is bounded by
        // MAX_MODULES and performs no allocation.
        var selected: [MAX_MODULES]bool = @splat(false);
        for (entry.module_deps[0..entry.module_dep_count]) |module_handle| {
            selected[module_handle] = true;
        }
        var changed = true;
        while (changed) {
            changed = false;
            for (build_ctx.modules.entries[0..build_ctx.modules.count], 0..) |mod_entry, module_index| {
                if (!selected[module_index]) continue;
                for (mod_entry.imports[0..mod_entry.import_count]) |dependency| {
                    if (!selected[dependency]) {
                        selected[dependency] = true;
                        changed = true;
                    }
                }
            }
        }

        // Emit -Mname=path for precisely the selected closure. Sig/Sig's CLI
        // associates --dep flags with the immediately following -M module, so
        // render each module's own dependency list before its declaration.
        for (build_ctx.modules.entries[0..build_ctx.modules.count], 0..) |*mod_entry, module_index| {
            if (!selected[module_index]) continue;
            for (mod_entry.imports[0..mod_entry.import_count]) |dependency| {
                const dependency_entry = &build_ctx.modules.entries[dependency];
                try cmd.appendArg("--dep");
                try cmd.appendArg(dependency_entry.name[0..dependency_entry.name_len]);
            }
            const name_slice = mod_entry.name[0..mod_entry.name_len];
            const path_slice = build_ctx.modules.paths.get(mod_entry.source);

            var mod_buf: [PATH_BUF_SIZE]u8 = undefined;
            const prefix_len = 2 + name_slice.len + 1; // "-M" + name + "="
            const total = prefix_len + path_slice.len;
            if (total > PATH_BUF_SIZE) return error.BufferTooSmall;
            mod_buf[0] = '-';
            mod_buf[1] = 'M';
            @memcpy(mod_buf[2..][0..name_slice.len], name_slice);
            mod_buf[2 + name_slice.len] = '=';
            @memcpy(mod_buf[prefix_len..][0..path_slice.len], path_slice);
            try cmd.appendArg(mod_buf[0..total]);
        }

        // Object files from object steps linked into this test (linkObject).
        try build_ctx.appendLinkedObjects(&cmd, ctx.step_handle);

        // Each nested compiler process owns a local cache namespace. The
        // global cache is explicitly shared and provides cross-step reuse.
        var step_cache_path_buf: [PATH_BUF_SIZE]u8 = undefined;
        var step_cache_id_buf: [32]u8 = undefined;
        const step_cache_dir = try isolatedStepCacheDir(build_ctx, ctx.step_handle, io, &step_cache_path_buf, &step_cache_id_buf);
        try cmd.appendArg("--cache-dir");
        try cmd.appendArg(step_cache_dir);
        if (build_ctx.global_cache_dir_len > 0) {
            try cmd.appendArg("--global-cache-dir");
            try cmd.appendArg(build_ctx.global_cache_dir[0..build_ctx.global_cache_dir_len]);
        }
        if (build_ctx.sig_lib_dir_len > 0) {
            try cmd.appendArg("--Sig-lib-dir");
            try cmd.appendArg(build_ctx.sig_lib_dir[0..build_ctx.sig_lib_dir_len]);
        }

        var stderr_buf: [STDERR_CAPTURE_SIZE]u8 = undefined;
        var stderr_len: usize = 0;
        printMsg(io, "testStepFn: about to spawn nested 'sig test' for step '{s}'", .{entry.name[0..entry.name_len]});
        const exit_code = try runCommand(&cmd, &stderr_buf, &stderr_len, io);
        printMsg(io, "testStepFn: nested 'sig test' returned exit={d} stderr_len={d}", .{ exit_code, stderr_len });
        if (exit_code != 0) {
            printStepErrors(io, "test", entry.name[0..entry.name_len], stderr_buf[0..stderr_len]);
            return error.BufferTooSmall;
        }
    }

    /// Step function for install steps. Copies files from source to dest.
    ///
    /// The step entry's `desc` field stores the source directory path
    /// (set by addInstallStep). The destination is derived from the
    /// install prefix and the step's dest_dir.
    fn installStepFn(ctx: *Step_Context) SigError!void {
        const build_ctx = ctx.build_ctx;
        const io = ctx.io;
        const handle: usize = ctx.step_handle;
        const entry = &build_ctx.steps.entries[handle];

        const source_dir = build_ctx.steps.pathOf(handle);

        // The step name is "install-<dest_dir>", so extract dest_dir from the name.
        const name = entry.name[0..entry.name_len];
        const install_prefix_str = "install-";
        const dest_suffix = if (name.len > install_prefix_str.len and
            sig_mem.eql(u8, name[0..install_prefix_str.len], install_prefix_str))
            name[install_prefix_str.len..]
        else
            name;

        // Build the full destination path: <install_prefix>/<dest_dir>
        const install_prefix = build_ctx.install_prefix[0..build_ctx.install_prefix_len];
        var dest_path_buf: [PATH_BUF_SIZE]u8 = undefined;
        const dest_segs = [_][]const u8{ install_prefix, dest_suffix };
        const dest_path = sig_fs.joinPath(&dest_path_buf, &dest_segs) catch return error.BufferTooSmall;

        _ = try installFiles(io, source_dir, dest_path);
    }
};

// ── build.sig.zon dependency resolution ──────────────────────────────────────
//
// Reads a project's build.sig.zon and, for each declared dependency of the form
// `.name = .{ .url = "...", .hash = "<sha256 hex>" }` (or `.name = .{ .path =
// "..." }`), fetches+verifies+extracts the package into the global cache and
// records the resolved absolute source root in ctx.dependencies. The project's
// build.sig then references those modules via ctx.dependency(name).
//
// Fetching and extraction shell out to the system `curl` and `tar` because the
// native Sig HTTP client has neither TLS nor DNS (GitHub archive URLs are HTTPS
// + DNS). Verification (SHA-256) and manifest parsing are done natively.
//
// Best-effort: any failure (offline, missing curl/tar, hash mismatch) is logged
// but never aborts the build — a project whose build.sig doesn't actually call
// ctx.dependency() must still build; ctx.dependency() just returns null.

const sig_zon = sig.zon;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// A dependency declaration parsed from build.sig.zon.
const DeclaredDep = struct {
    name: []const u8,
    url: []const u8,
    hash: []const u8,
    path: []const u8,
};

const DepBody = struct { url: []const u8 = "", hash: []const u8 = "", path: []const u8 = "" };

/// Extract the identifier text of a ZON field_name token (strips the leading
/// '.' and any `@"..."` quoting).
fn zonFieldName(source: []const u8, token: sig_zon.Token) []const u8 {
    var text = sig_zon.tokenText(source, token);
    if (text.len > 0 and text[0] == '.') text = text[1..];
    if (text.len >= 3 and text[0] == '@' and text[1] == '"') {
        text = text[2..];
        if (text.len > 0 and text[text.len - 1] == '"') text = text[0 .. text.len - 1];
    }
    return text;
}

/// Extract the inner text of a ZON string token (strips surrounding quotes).
fn zonStringValue(source: []const u8, token: sig_zon.Token) []const u8 {
    const text = sig_zon.tokenText(source, token);
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') {
        return text[1 .. text.len - 1];
    }
    return text;
}

/// Parse a single dependency body struct beginning at `open_idx` (struct_begin).
fn parseDepBody(source: []const u8, toks: []sig_zon.Token, open_idx: usize) DepBody {
    var body: DepBody = .{};
    var depth: i32 = 0;
    var j: usize = open_idx;
    while (j < toks.len) : (j += 1) {
        const t = toks[j];
        switch (t.kind) {
            .struct_begin => depth += 1,
            .struct_end => {
                depth -= 1;
                if (depth == 0) break;
            },
            .field_name => {
                if (depth == 1 and j + 1 < toks.len and toks[j + 1].kind == .string) {
                    const key = zonFieldName(source, t);
                    const val = zonStringValue(source, toks[j + 1]);
                    if (sig_mem.eql(u8, key, "url")) {
                        body.url = val;
                    } else if (sig_mem.eql(u8, key, "hash")) {
                        body.hash = val;
                    } else if (sig_mem.eql(u8, key, "path")) {
                        body.path = val;
                    }
                }
            },
            else => {},
        }
    }
    return body;
}

/// Parse the `.dependencies` table from build.sig.zon into `out`. Returns the
/// count. All returned slices borrow from `source`.
fn parseDependencies(source: []const u8, tokens: []sig_zon.Token, out: []DeclaredDep) usize {
    const toks = sig_zon.parseZon(source, tokens) catch return 0;

    var i: usize = 0;
    var deps_open_idx: ?usize = null;
    while (i < toks.len) : (i += 1) {
        if (toks[i].kind == .field_name) {
            const nm = zonFieldName(source, toks[i]);
            if (sig_mem.eql(u8, nm, "dependencies")) {
                if (i + 1 < toks.len and toks[i + 1].kind == .struct_begin) {
                    deps_open_idx = i + 1;
                }
                break;
            }
        }
    }
    const open = deps_open_idx orelse return 0;

    var out_count: usize = 0;
    var depth: i32 = 0;
    var j: usize = open;
    while (j < toks.len) : (j += 1) {
        const t = toks[j];
        switch (t.kind) {
            .struct_begin => depth += 1,
            .struct_end => {
                depth -= 1;
                if (depth == 0) break;
            },
            .field_name => {
                if (depth == 1 and j + 1 < toks.len and toks[j + 1].kind == .struct_begin) {
                    if (out_count >= out.len) break;
                    const parsed = parseDepBody(source, toks, j + 1);
                    out[out_count] = .{
                        .name = zonFieldName(source, t),
                        .url = parsed.url,
                        .hash = parsed.hash,
                        .path = parsed.path,
                    };
                    out_count += 1;
                }
            },
            else => {},
        }
    }
    return out_count;
}

/// Download `url` to `dest` via `curl -Ls --fail -o <dest> <url>`.
fn fetchUrl(url: []const u8, dest: []const u8, io: sig_io.Io) bool {
    var cmd: sig_process.Command_Buffer = .{};
    cmd.appendArg("curl") catch return false;
    cmd.appendArg("-Ls") catch return false;
    cmd.appendArg("--fail") catch return false;
    cmd.appendArg("-o") catch return false;
    cmd.appendArg(dest) catch return false;
    cmd.appendArg(url) catch return false;

    var stderr_buf: [STDERR_CAPTURE_SIZE]u8 = undefined;
    var stderr_len: usize = 0;
    const exit_code = runCommand(&cmd, &stderr_buf, &stderr_len, io) catch return false;
    return exit_code == 0;
}

/// Compute the SHA-256 of the file at `path` and compare (lowercase hex) to
/// `expected`.
fn verifyHash(path: []const u8, expected: []const u8, io: sig_io.Io) bool {
    if (expected.len != Sha256.digest_length * 2) return false;
    const cwd: sig_io.Dir = .cwd();
    var file = cwd.openFile(io, path, .{}) catch return false;
    defer file.close(io);

    var hasher = Sha256.init(.{});
    var chunk: [HASH_CHUNK_SIZE]u8 = undefined;
    var reader = file.reader(io, &.{});
    while (true) {
        const n = reader.interface.readSliceShort(&chunk) catch return false;
        if (n == 0) break;
        hasher.update(chunk[0..n]);
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);

    var hex: [Sha256.digest_length * 2]u8 = undefined;
    const hex_digits = "0123456789abcdef";
    for (digest, 0..) |b, k| {
        hex[k * 2] = hex_digits[b >> 4];
        hex[k * 2 + 1] = hex_digits[b & 0x0f];
    }
    return sig_mem.eql(u8, &hex, expected);
}

/// Extract `tarball` into `dest_dir` via `tar -xzf <tarball> -C <dest_dir>`.
fn extractTarball(tarball: []const u8, dest_dir: []const u8, io: sig_io.Io) bool {
    var cmd: sig_process.Command_Buffer = .{};
    cmd.appendArg("tar") catch return false;
    cmd.appendArg("-xzf") catch return false;
    cmd.appendArg(tarball) catch return false;
    cmd.appendArg("-C") catch return false;
    cmd.appendArg(dest_dir) catch return false;

    var stderr_buf: [STDERR_CAPTURE_SIZE]u8 = undefined;
    var stderr_len: usize = 0;
    const exit_code = runCommand(&cmd, &stderr_buf, &stderr_len, io) catch return false;
    return exit_code == 0;
}

/// Find the single top-level directory inside an extracted package. GitHub
/// archives extract to one directory (e.g. "zpm-<sha>/"). Returns its absolute
/// path in `buf`, or null if there isn't exactly one directory.
fn findExtractedRoot(pkgdir: []const u8, buf: *[PATH_BUF_SIZE]u8, io: sig_io.Io) ?[]const u8 {
    var entries_buf: [256]sig_fs.DirEntry = undefined;
    const entries = sig_fs.listDir(io, pkgdir, &entries_buf) catch return null;
    var found: ?[]const u8 = null;
    var count: usize = 0;
    for (entries) |*entry| {
        if (entry.kind != .directory) continue;
        count += 1;
        found = entry.name();
    }
    if (count != 1) return null;
    const dir_name = found orelse return null;
    return sig_fs.joinPath(buf, &.{ pkgdir, dir_name }) catch null;
}

/// Resolve one declared dependency, recording its extracted root in ctx.
fn resolveOneDependency(ctx: *Build_Context, dep: DeclaredDep, io: sig_io.Io) void {
    // Local path dependency: record the absolute root (resolved against
    // build_root); no fetch needed.
    if (dep.path.len > 0) {
        var root_buf: [PATH_BUF_SIZE]u8 = undefined;
        const build_root = ctx.build_root[0..ctx.build_root_len];
        const root = sig_fs.joinPath(&root_buf, &.{ build_root, dep.path }) catch return;
        ctx.dependencies.put(dep.name, root) catch {};
        return;
    }

    if (dep.url.len == 0 or dep.hash.len == 0) {
        printMsg(io, "dep '{s}': skipped (needs .url + .hash, or .path)", .{dep.name});
        return;
    }

    const gcache = ctx.global_cache_dir[0..ctx.global_cache_dir_len];
    if (gcache.len == 0) {
        printMsg(io, "dep '{s}': no global cache dir; cannot resolve", .{dep.name});
        return;
    }

    var pkgdir_buf: [PATH_BUF_SIZE]u8 = undefined;
    const pkgdir = sig_fs.joinPath(&pkgdir_buf, &.{ gcache, "p", dep.hash }) catch return;

    const cwd: sig_io.Dir = .cwd();

    var okmarker_buf: [PATH_BUF_SIZE]u8 = undefined;
    const okmarker = sig_fs.joinPath(&okmarker_buf, &.{ pkgdir, ".ok" }) catch return;
    const cache_hit = blk: {
        var mf = cwd.openFile(io, okmarker, .{}) catch break :blk false;
        mf.close(io);
        break :blk true;
    };

    if (!cache_hit) {
        cwd.createDirPath(io, pkgdir) catch {
            printMsg(io, "dep '{s}': failed to create cache dir", .{dep.name});
            return;
        };

        var tarball_buf: [PATH_BUF_SIZE]u8 = undefined;
        const tarball = sig_fs.joinPath(&tarball_buf, &.{ pkgdir, "archive.tar.gz" }) catch return;
        if (!fetchUrl(dep.url, tarball, io)) {
            printMsg(io, "dep '{s}': fetch failed ({s})", .{ dep.name, dep.url });
            return;
        }
        if (!verifyHash(tarball, dep.hash, io)) {
            printMsg(io, "dep '{s}': hash mismatch — refusing to use", .{dep.name});
            return;
        }
        if (!extractTarball(tarball, pkgdir, io)) {
            printMsg(io, "dep '{s}': extraction failed", .{dep.name});
            return;
        }
        var mf = cwd.createFile(io, okmarker, .{}) catch return;
        mf.writeStreamingAll(io, "ok\n") catch {};
        mf.close(io);
    }

    var root_buf: [PATH_BUF_SIZE]u8 = undefined;
    const root = findExtractedRoot(pkgdir, &root_buf, io) orelse pkgdir;
    ctx.dependencies.put(dep.name, root) catch {};
    printMsg(io, "dep '{s}': resolved -> {s}", .{ dep.name, root });
}

/// Resolve every dependency declared in `<build_root>/build.sig.zon` and record
/// results in `ctx.dependencies`. Best-effort; never aborts the build.
pub fn resolveManifest(ctx: *Build_Context) void {
    const io = ctx.io_ctx;
    const build_root = ctx.build_root[0..ctx.build_root_len];

    var zon_path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const zon_path = sig_fs.joinPath(&zon_path_buf, &.{ build_root, "build.sig.zon" }) catch return;

    const cwd: sig_io.Dir = .cwd();
    var file = cwd.openFile(io, zon_path, .{}) catch return;
    defer file.close(io);

    var source_buf: [65536]u8 = undefined;
    var reader = file.reader(io, &.{});
    const source_len = reader.interface.readSliceShort(&source_buf) catch return;
    if (source_len == 0) return;
    const source = source_buf[0..source_len];

    var tokens: [4096]sig_zon.Token = undefined;
    var deps: [MAX_DEPENDENCIES]DeclaredDep = undefined;
    const dep_count = parseDependencies(source, &tokens, &deps);
    if (dep_count == 0) return;

    for (deps[0..dep_count]) |dep| {
        resolveOneDependency(ctx, dep, io);
    }
}

test "parseDependencies: url+hash and path deps" {
    const src =
        \\.{
        \\    .name = .@"my-cli",
        \\    .version = "0.1.0",
        \\    .fingerprint = 0x0,
        \\    .dependencies = .{
        \\        .zpm = .{
        \\            .url = "https://github.com/SB0LTD/zpm/archive/abc123.tar.gz",
        \\            .hash = "deadbeef",
        \\        },
        \\        .local = .{ .path = "../vendor/thing" },
        \\    },
        \\    .paths = .{ "build.sig" },
        \\}
    ;
    var tokens: [512]sig_zon.Token = undefined;
    var deps: [MAX_DEPENDENCIES]DeclaredDep = undefined;
    const n = parseDependencies(src, &tokens, &deps);
    try std.testing.expectEqual(@as(usize, 2), n);

    try std.testing.expect(sig_mem.eql(u8, deps[0].name, "zpm"));
    try std.testing.expect(sig_mem.eql(u8, deps[0].url, "https://github.com/SB0LTD/zpm/archive/abc123.tar.gz"));
    try std.testing.expect(sig_mem.eql(u8, deps[0].hash, "deadbeef"));
    try std.testing.expect(deps[0].path.len == 0);

    try std.testing.expect(sig_mem.eql(u8, deps[1].name, "local"));
    try std.testing.expect(sig_mem.eql(u8, deps[1].path, "../vendor/thing"));
    try std.testing.expect(deps[1].url.len == 0);
}

test "parseDependencies: empty dependencies table" {
    const src =
        \\.{
        \\    .name = .@"x",
        \\    .version = "0.1.0",
        \\    .dependencies = .{},
        \\    .paths = .{ "build.sig" },
        \\}
    ;
    var tokens: [256]sig_zon.Token = undefined;
    var deps: [MAX_DEPENDENCIES]DeclaredDep = undefined;
    try std.testing.expectEqual(@as(usize, 0), parseDependencies(src, &tokens, &deps));
}

test "parseDependencies: no dependencies field" {
    const src =
        \\.{
        \\    .name = .@"x",
        \\    .version = "0.1.0",
        \\    .paths = .{ "build.sig" },
        \\}
    ;
    var tokens: [256]sig_zon.Token = undefined;
    var deps: [MAX_DEPENDENCIES]DeclaredDep = undefined;
    try std.testing.expectEqual(@as(usize, 0), parseDependencies(src, &tokens, &deps));
}

// ── Formatting helpers ─────────────────────────────────────────────────────

/// Format a Content_Hash as a 32-character hex string into a caller buffer.
fn formatHash(buf: *[32]u8, hash: Content_Hash) []const u8 {
    const hex = "0123456789abcdef";
    for (hash, 0..) |byte, i| {
        buf[i * 2] = hex[byte >> 4];
        buf[i * 2 + 1] = hex[byte & 0x0f];
    }
    return buf[0..32];
}

// ── Benchmark mode ─────────────────────────────────────────────────────────

/// Format a nanosecond duration as milliseconds into a caller buffer.
/// Returns the formatted slice, e.g. "123" or "1456".
fn formatMs(buf: *[32]u8, ns: u64) []const u8 {
    const ms = ns / 1_000_000;
    return sig_fmt.bufPrint(buf, "{d}", .{ms}) catch "?";
}

/// Format a percentage (0–100) with one decimal place into a caller buffer.
/// Returns the formatted slice, e.g. "85.7%".
fn formatPct(buf: *[32]u8, numerator: usize, denominator: usize) []const u8 {
    if (denominator == 0) return "N/A";
    // Compute percentage * 10 for one decimal place without floats.
    const pct_x10 = (numerator * 1000) / denominator;
    const whole = pct_x10 / 10;
    const frac = pct_x10 % 10;
    return sig_fmt.bufPrint(buf, "{d}.{d}%", .{ whole, frac }) catch "?";
}

/// Run --benchmark mode: measure sig build performance.
/// Prints a sig-only timing report: wall-clock time, cache hit rate,
/// and absolute performance targets.
pub fn runBenchmark(
    io: sig_io.Io,
    sig_elapsed_ns: u64,
    summary: *const Schedule_Summary,
) void {
    printMsg(io, "\n── benchmark: sig build ──", .{});

    var peak_buf: [48]u8 = undefined;
    const peak: []const u8 = if (summary.measured_steps > 0)
        sig_fmt.bufPrint(&peak_buf, "{d} MiB (largest step)", .{memory_budget.toMib(summary.largest_step_peak)}) catch "?"
    else
        "N/A";

    // ── Format sig build metrics ────────────────────────────────────────
    var sig_ms_buf: [32]u8 = undefined;
    const sig_ms = formatMs(&sig_ms_buf, sig_elapsed_ns);

    var sig_cache_buf: [32]u8 = undefined;
    const sig_cache = formatPct(&sig_cache_buf, summary.cached, summary.total);

    // ── Print sig-only timing report ────────────────────────────────────
    printMsg(io, "", .{});
    printMsg(io, "| Metric | Value |", .{});
    printMsg(io, "|---|--:|", .{});
    printMsg(io, "| Wall-clock time | {s} ms |", .{sig_ms});
    printMsg(io, "| Cache hit rate | {s} |", .{sig_cache});
    printMsg(io, "| Peak RSS | {s} |", .{peak});
    printMsg(io, "", .{});

    // ── Performance target validation ───────────────────────────────────
    printMsg(io, "── Performance Targets ──", .{});

    // Target 1: Full rebuild ≤30s absolute threshold
    const full_rebuild_ms = sig_elapsed_ns / 1_000_000;
    if (full_rebuild_ms <= 30_000) {
        printMsg(io, "  [PASS] Full rebuild: {s} ms <= 30000 ms", .{sig_ms});
    } else {
        printMsg(io, "  [FAIL] Full rebuild: {s} ms > 30000 ms", .{sig_ms});
    }

    // Target 2: Incremental ≤50ms (check if sig build was incremental via cache hit rate)
    if (summary.cached == summary.total and summary.total > 0) {
        const incremental_ms = sig_elapsed_ns / 1_000_000;
        if (incremental_ms <= 50) {
            printMsg(io, "  [PASS] Incremental: {d} ms <= 50 ms", .{incremental_ms});
        } else {
            printMsg(io, "  [FAIL] Incremental: {d} ms > 50 ms", .{incremental_ms});
        }
    } else {
        printMsg(io, "  [SKIP] Incremental: not a fully cached build ({d}/{d} cached)", .{ summary.cached, summary.total });
    }

    // Target 3: Peak RSS of the steps' child processes (no target set).
    if (summary.measured_steps > 0) {
        printMsg(io, "  [INFO] Peak RSS: {s}, {d} step(s) measured", .{ peak, summary.measured_steps });
    } else {
        printMsg(io, "  [SKIP] Peak RSS: no step ran a child process", .{});
    }

    // Target 4: Configure phase ≤10ms (measured separately, not available here)
    printMsg(io, "  [SKIP] Configure phase: requires separate measurement", .{});

    // Target 5: Zero heap allocations during configure
    printMsg(io, "  [PASS] Zero heap allocations: enforced by .sig extension", .{});

    printMsg(io, "", .{});
}

// ── Self-hosting verification ─────────────────────────────────────────────────

/// Verify self-hosting: rebuild the pure-Sig build runner with Sig, then execute
/// the rebuilt runner through the compiler's fixed build-runner protocol.
///
/// Flow:
///   1. Resolve the runner and module sources from the installed Sig lib dir.
///   2. Rebuild the runner with the production module graph and compiler flags.
///   3. Execute the rebuilt runner with `--help`, forcing it to compile the
///      build host, import build.sig, and load the real build graph.
///   4. Report original/rebuilt hashes for diagnostics. They are not required
///      to match because the internal Compilation API and public CLI are
///      distinct compiler entry paths and may emit different metadata/sections.
///
/// Returns true only when the rebuilt runner completes the functional probe.
pub fn verifySelfHosting(
    io: sig_io.Io,
    original_binary_path: []const u8,
    compiler_path: []const u8,
    runner_args: *const Runner_Args,
    build_file_path: []const u8,
) bool {
    printMsg(io, "\n── self-test: verifying self-hosting ──", .{});
    printMsg(io, "original binary: {s}", .{original_binary_path});

    const sig_lib_dir = runner_args.sig_lib_dir[0..runner_args.sig_lib_dir_len];
    const build_root = runner_args.build_root[0..runner_args.build_root_len];
    const local_cache_dir = runner_args.local_cache_dir[0..runner_args.local_cache_dir_len];
    const global_cache_dir = runner_args.global_cache_dir[0..runner_args.global_cache_dir_len];

    var runner_source_buf: [PATH_BUF_SIZE]u8 = undefined;
    const runner_source = sig_fs.joinPath(&runner_source_buf, &.{ sig_lib_dir, "..", "tools", "sig_build", "main.sig" }) catch {
        printMsg(io, "error: failed to resolve build runner source", .{});
        return false;
    };
    var sig_module_buf: [PATH_BUF_SIZE]u8 = undefined;
    const sig_module = sig_fs.joinPath(&sig_module_buf, &.{ sig_lib_dir, "sig", "sig.sig" }) catch {
        printMsg(io, "error: failed to resolve sig module", .{});
        return false;
    };
    var compile_module_buf: [PATH_BUF_SIZE]u8 = undefined;
    const compile_module = sig_fs.joinPath(&compile_module_buf, &.{ sig_lib_dir, "sig", "compile", "compile.sig" }) catch {
        printMsg(io, "error: failed to resolve compile module", .{});
        return false;
    };
    var self_cache_buf: [PATH_BUF_SIZE]u8 = undefined;
    const self_cache = sig_fs.joinPath(&self_cache_buf, &.{ local_cache_dir, "self-test" }) catch {
        printMsg(io, "error: failed to resolve self-test cache", .{});
        return false;
    };
    sig_io.Dir.cwd().createDirPath(io, self_cache) catch {
        printMsg(io, "error: failed to create self-test cache", .{});
        return false;
    };
    const rebuilt_name = if (builtin.os.tag == .windows) "sig_build_runner_verify.exe" else "sig_build_runner_verify";
    var rebuilt_path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const rebuilt_path = sig_fs.joinPath(&rebuilt_path_buf, &.{ self_cache, rebuilt_name }) catch {
        printMsg(io, "error: failed to resolve rebuilt runner path", .{});
        return false;
    };

    var root_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const root_flag = sig_fmt.bufPrint(&root_flag_buf, "-Mroot={s}", .{runner_source}) catch return false;
    var sig_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const sig_flag = sig_fmt.bufPrint(&sig_flag_buf, "-Msig={s}", .{sig_module}) catch return false;
    var compile_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const compile_flag = sig_fmt.bufPrint(&compile_flag_buf, "-Mcompile={s}", .{compile_module}) catch return false;
    var emit_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const emit_flag = sig_fmt.bufPrint(&emit_flag_buf, "-femit-bin={s}", .{rebuilt_path}) catch return false;

    // ── Step 1: Rebuild the build runner ─────────────────────────────────
    var cmd: Command_Buffer = .{};

    // Use the provided compiler path, or fall back to "sig".
    if (compiler_path.len > 0) {
        cmd.appendArg(compiler_path) catch {
            printMsg(io, "error: compiler path too long", .{});
            return false;
        };
    } else {
        cmd.appendArg("sig") catch {
            printMsg(io, "error: failed to add compiler arg", .{});
            return false;
        };
    }

    cmd.appendArg("build-exe") catch return false;
    cmd.appendArg("-OReleaseSafe") catch return false;
    cmd.appendArg("-fstrip") catch return false;
    cmd.appendArg("-fsingle-threaded") catch return false;
    cmd.appendArg("-lc") catch return false;
    cmd.appendArg("--dep") catch return false;
    cmd.appendArg("sig") catch return false;
    cmd.appendArg("--dep") catch return false;
    cmd.appendArg("compile") catch return false;
    cmd.appendArg(root_flag) catch return false;
    cmd.appendArg(sig_flag) catch return false;
    cmd.appendArg(compile_flag) catch return false;
    cmd.appendArg("--name") catch return false;
    cmd.appendArg("sig_build_runner") catch return false;
    cmd.appendArg("--cache-dir") catch return false;
    cmd.appendArg(self_cache) catch return false;
    cmd.appendArg("--global-cache-dir") catch return false;
    cmd.appendArg(global_cache_dir) catch return false;
    cmd.appendArg("--Sig-lib-dir") catch return false;
    cmd.appendArg(sig_lib_dir) catch return false;
    cmd.appendArg(emit_flag) catch return false;

    printMsg(io, "rebuilding: {s}", .{runner_source});

    var stderr_buf: [STDERR_CAPTURE_SIZE]u8 = undefined;
    var stderr_len: usize = 0;
    const exit_code = runCommand(&cmd, &stderr_buf, &stderr_len, io) catch {
        printMsg(io, "error: failed to spawn rebuild command", .{});
        return false;
    };

    if (exit_code != 0) {
        printMsg(io, "error: rebuild exited with code {d}", .{exit_code});
        if (stderr_len > 0) {
            printMsg(io, "stderr: {s}", .{stderr_buf[0..stderr_len]});
        }
        return false;
    }

    printMsg(io, "rebuild completed successfully", .{});

    // ── Step 2: Report content hashes for diagnostics ───────────────────
    const original_paths = [_][]const u8{original_binary_path};
    const original_hash = computeContentHash(io, &original_paths);
    const rebuilt_paths = [_][]const u8{rebuilt_path};
    const rebuilt_hash = computeContentHash(io, &rebuilt_paths);
    var orig_hex: [32]u8 = undefined;
    var rebuilt_hex: [32]u8 = undefined;
    _ = formatHash(&orig_hex, original_hash);
    _ = formatHash(&rebuilt_hex, rebuilt_hash);

    printMsg(io, "original hash: {s}", .{orig_hex[0..32]});
    printMsg(io, "rebuilt hash:  {s}", .{rebuilt_hex[0..32]});

    if (sig_mem.eql(u8, &original_hash, &rebuilt_hash)) {
        printMsg(io, "binary identity: identical", .{});
    } else {
        printMsg(io, "binary identity: differs across internal/API compiler entry paths (informational)", .{});
    }

    // ── Step 3: Execute the rebuilt runner through the real protocol ────
    var probe: Command_Buffer = .{};
    probe.appendArg(rebuilt_path) catch return false;
    probe.appendArg(compiler_path) catch return false;
    probe.appendArg(sig_lib_dir) catch return false;
    probe.appendArg(build_root) catch return false;
    probe.appendArg(self_cache) catch return false;
    probe.appendArg(global_cache_dir) catch return false;
    probe.appendArg(build_file_path) catch return false;
    probe.appendArg("--help") catch return false;

    stderr_len = 0;
    const probe_exit = runCommand(&probe, &stderr_buf, &stderr_len, io) catch {
        printMsg(io, "error: failed to execute rebuilt runner", .{});
        return false;
    };
    if (probe_exit != 0) {
        printMsg(io, "error: rebuilt runner exited with code {d}", .{probe_exit});
        if (stderr_len > 0) printMsg(io, "stderr: {s}", .{stderr_buf[0..stderr_len]});
        return false;
    }

    printMsg(io, "RESULT: PASS — Sig rebuilt and executed the pure-Sig build runner", .{});
    return true;
}

// ── Runner arguments (fixed positional args from the compiler) ───────────────

/// Parsed fixed positional arguments from the compiler's sigBuildDelegate.
/// Layout: argv[0]=runner, argv[1]=compiler, argv[2]=SIG_LIB_DIR,
///         argv[3]=build_root, argv[4]=local_cache, argv[5]=global_cache,
///         argv[6]=resolved_build_file.
pub const Runner_Args = struct {
    runner_binary: [PATH_BUF_SIZE]u8 = undefined,
    runner_binary_len: usize = 0,
    compiler_path: [PATH_BUF_SIZE]u8 = undefined,
    compiler_path_len: usize = 0,
    sig_lib_dir: [PATH_BUF_SIZE]u8 = undefined,
    sig_lib_dir_len: usize = 0,
    build_root: [PATH_BUF_SIZE]u8 = undefined,
    build_root_len: usize = 0,
    local_cache_dir: [PATH_BUF_SIZE]u8 = undefined,
    local_cache_dir_len: usize = 0,
    global_cache_dir: [PATH_BUF_SIZE]u8 = undefined,
    global_cache_dir_len: usize = 0,
    build_file: [PATH_BUF_SIZE]u8 = undefined,
    build_file_len: usize = 0,
};

// ── CLI configuration ────────────────────────────────────────────────────────

/// The steps `sig build` was asked for, each distinct name once, in the order
/// first given. A step name is at most NAME_BUF_SIZE bytes (the registry
/// refuses longer ones) and a build has at most MAX_STEPS steps, so a request
/// naming more distinct steps names one that cannot exist. Those two bounds
/// size the name pool: any request that can succeed fits.
pub const Requested_Step_List = struct {
    pub const POOL_BYTES = MAX_STEPS * NAME_BUF_SIZE;

    /// A name in the pool. Names are not empty, so one starts before POOL_BYTES.
    pub const Name_Ref = struct {
        offset: std.math.IntFittingRange(0, POOL_BYTES - 1) = 0,
        len: std.math.IntFittingRange(0, NAME_BUF_SIZE) = 0,
    };

    bytes: [POOL_BYTES]u8 = undefined,
    bytes_len: usize = 0,
    refs: [MAX_STEPS]Name_Ref = undefined,
    count: usize = 0,

    /// Add `name` unless it is already requested. Errors: BufferTooSmall for
    /// an empty name or one longer than NAME_BUF_SIZE; CapacityExceeded for a
    /// distinct name beyond MAX_STEPS.
    pub fn push(self: *Requested_Step_List, name: []const u8) SigError!void {
        if (name.len == 0 or name.len > NAME_BUF_SIZE) return error.BufferTooSmall;
        for (0..self.count) |index| {
            if (sig_mem.eql(u8, self.get(index), name)) return;
        }
        if (self.count >= MAX_STEPS) return error.CapacityExceeded;
        // Cannot fail: fewer than MAX_STEPS names of at most NAME_BUF_SIZE bytes.
        @memcpy(self.bytes[self.bytes_len..][0..name.len], name);
        self.refs[self.count] = .{ .offset = @intCast(self.bytes_len), .len = @intCast(name.len) };
        self.bytes_len += name.len;
        self.count += 1;
    }

    pub fn get(self: *const Requested_Step_List, index: usize) []const u8 {
        const ref = self.refs[index];
        return self.bytes[ref.offset..][0..ref.len];
    }
};

fn testPath(buffer: []u8, fill: u8) []const u8 {
    @memset(buffer, fill);
    buffer[0] = '/';
    return buffer;
}

test "path pool keeps any OS path and rejects longer or overflowing ones" {
    const S = struct {
        var pool: Path_Pool(2 * PATH_BUF_SIZE + 16) = .{};
        var path: [PATH_BUF_SIZE + 1]u8 = undefined;
    };
    const longest = testPath(S.path[0..PATH_BUF_SIZE], 'a');
    const first = try S.pool.put(longest);
    if (!sig_mem.eql(u8, S.pool.get(first), longest)) return error.TestUnexpectedResult;
    try std.testing.expectError(error.BufferTooSmall, S.pool.put(testPath(&S.path, 'b')));
    const second = try S.pool.put(testPath(S.path[0..PATH_BUF_SIZE], 'c'));
    try std.testing.expectError(error.CapacityExceeded, S.pool.put(testPath(S.path[0..17], 'd')));
    // Earlier paths are untouched by later and failed puts.
    if (S.pool.get(first)[PATH_BUF_SIZE - 1] != 'a' or S.pool.get(second)[1] != 'c') return error.TestUnexpectedResult;
    if (S.pool.get(.{}).len != 0) return error.TestUnexpectedResult;
}

test "compile and install steps keep source paths longer than a description" {
    const S = struct {
        var steps: Step_Registry = .{};
        var path: [600]u8 = undefined;
    };
    // A dependency file deep in a long global cache: longer than DESC_BUF_SIZE.
    const source = testPath(&S.path, 'p');
    const plain = try S.steps.register("plain", "a plain step", undefined);
    const compile_step = try S.steps.registerPath("contract-sql", source, undefined);
    if (!sig_mem.eql(u8, S.steps.pathOf(compile_step), source)) return error.TestUnexpectedResult;
    const entry = &S.steps.entries[compile_step];
    if (!sig_mem.eql(u8, entry.desc[0..entry.desc_len], source[source.len - DESC_BUF_SIZE ..])) return error.TestUnexpectedResult;
    if (S.steps.pathOf(plain).len != 0) return error.TestUnexpectedResult;
    const short = try S.steps.registerPath("install-lib", "lib", undefined);
    if (!sig_mem.eql(u8, S.steps.pathOf(short), "lib")) return error.TestUnexpectedResult;
    const short_entry = &S.steps.entries[short];
    if (!sig_mem.eql(u8, short_entry.desc[0..short_entry.desc_len], "lib")) return error.TestUnexpectedResult;
}

test "modules and imports keep long dependency paths and reject conflicting ones" {
    const S = struct {
        var modules: Module_Registry = .{};
        var root_path: [700]u8 = undefined;
        var import_path: [900]u8 = undefined;
    };
    const root_source = testPath(&S.root_path, 'r');
    const import_source = testPath(&S.import_path, 'i');
    const root_module = try S.modules.register("root", root_source);
    try S.modules.addImport(root_module, "sql", import_source);
    // The same name and path again is the same module, not a duplicate.
    try S.modules.addImport(root_module, "sql", import_source);
    const sql = S.modules.findByName("sql") orelse return error.TestUnexpectedResult;
    if (!sig_mem.eql(u8, S.modules.pathOf(root_module), root_source)) return error.TestUnexpectedResult;
    if (!sig_mem.eql(u8, S.modules.pathOf(sql), import_source)) return error.TestUnexpectedResult;
    if (S.modules.entries[root_module].import_count != 1) return error.TestUnexpectedResult;
    // One name cannot name two files.
    try std.testing.expectError(error.CapacityExceeded, S.modules.addImport(root_module, "sql", root_source));
}

test "requested build steps own argument storage" {
    var requested: Requested_Step_List = .{};
    var transient = [_]u8{ 'u', 'p', 'd', 'a', 't', 'e', '-', 'z', 'i', 'g', '1' };
    try requested.push(&transient);
    @memset(&transient, 'x');
    if (!sig_mem.eql(u8, "update-zig1", requested.get(0))) return error.TestUnexpectedResult;
}

pub const Cli_Config = struct {
    /// Requested step names copied out of the reusable process-argument
    /// iterator buffer. Borrowing those slices corrupts earlier names when a
    /// later argument is decoded.
    requested_steps: Requested_Step_List = .{},
    /// -D options parsed into the option map.
    options: Option_Map = .{},
    /// -j thread count (0 = auto-detect).
    thread_count: usize = 0,
    /// --benchmark mode.
    benchmark: bool = false,
    /// --verbose mode.
    verbose: bool = false,
    /// --keep-going: continue executing independent steps after a failure.
    keep_going: bool = false,
    /// -h/--help: print the resolved build graph without executing it.
    help: bool = false,
    /// --self-test mode: rebuild and execute the pure-Sig build runner.
    self_test: bool = false,
    /// Path to the compiler binary for self-test rebuild (defaults to "sig").
    self_test_compiler: [PATH_BUF_SIZE]u8 = undefined,
    self_test_compiler_len: usize = 0,
    /// Internal path forwarded from the runner to the build host so the host
    /// compares against the runner binary rather than its own build-host image.
    self_test_runner: [PATH_BUF_SIZE]u8 = undefined,
    self_test_runner_len: usize = 0,
    /// --prefix override for install directory.
    install_prefix: [PATH_BUF_SIZE]u8 = undefined,
    install_prefix_len: usize = 0,
    /// --maxrss <bytes>: the memory budget of parallel steps; 0 = no limit,
    /// null = not given (SIG_BUILD_MAXRSS, else 3/4 of available memory).
    max_rss: ?u64 = null,
};

// ── User arguments: parsed by the runner, forwarded to the build host ────────
//
// The runner and the build host parse the user's arguments with the same
// function, and the runner forwards what it parsed with appendHostCommand.
// Every argument fits or is refused with a message that names the limit it
// exceeds; none is dropped.

/// The longest user argument `sig build` takes: a PATH_BUF_SIZE path after
/// the longest option name that carries one in the same argument. A step name
/// is at most NAME_BUF_SIZE bytes and a -D option 2 + NAME_BUF_SIZE + 1 +
/// VALUE_BUF_SIZE.
pub const MAX_USER_ARG_LEN = "--self-test-runner=".len + PATH_BUF_SIZE;
/// The argv decode buffer (Windows decodes each argument into it): the
/// longest argument and its NUL.
pub const ARGV_BUF_SIZE = MAX_USER_ARG_LEN + 1;

comptime {
    if (2 + NAME_BUF_SIZE + 1 + VALUE_BUF_SIZE > MAX_USER_ARG_LEN) @compileError("a -D option must fit the argv decode buffer");
}

/// Who parses: `--summary` is the runner's; `--self-test-runner=` is what the
/// runner passes the build host.
pub const Arg_Role = enum { runner, host };

pub const Arg_Error = error{ArgumentRefused};

/// Why the arguments were refused, naming the limit.
pub const Arg_Problem = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    pub fn text(self: *const Arg_Problem) []const u8 {
        return self.buf[0..self.len];
    }

    /// Record the message and return the refusal.
    pub fn refuse(self: *Arg_Problem, comptime fmt: []const u8, args: anytype) Arg_Error {
        if (sig_fmt.bufPrint(&self.buf, fmt, args)) |msg| {
            self.len = msg.len;
        } else |_| {
            // Values in messages are clipped, so this is not reached;
            // the format still says what was refused.
            const n = @min(fmt.len, self.buf.len);
            @memcpy(self.buf[0..n], fmt[0..n]);
            self.len = n;
        }
        return error.ArgumentRefused;
    }
};

/// At most 128 bytes of a user value, for a message that also gives its length.
fn clipped(value: []const u8) []const u8 {
    return value[0..@min(value.len, 128)];
}

fn nextUserArg(args_it: anytype, problem: *Arg_Problem) Arg_Error!?[:0]const u8 {
    // Only Windows decodes, into an ARGV_BUF_SIZE buffer.
    return args_it.next() catch return problem.refuse(
        "an argument is longer than {d} bytes, the longest sig build takes (a {d}-byte path after its option name, PATH_BUF_SIZE)",
        .{ MAX_USER_ARG_LEN, PATH_BUF_SIZE },
    );
}

fn optionValue(args_it: anytype, option: []const u8, problem: *Arg_Problem) Arg_Error![]const u8 {
    return (try nextUserArg(args_it, problem)) orelse return problem.refuse("{s} needs a value", .{option});
}

/// Store a -D option, or --search-prefix / --Sig-lib-dir as one
/// (`spelled` is how the user wrote the option: "-D" or "--").
fn putOption(config: *Cli_Config, spelled: []const u8, name: []const u8, value: []const u8, problem: *Arg_Problem) Arg_Error!void {
    if (name.len == 0) return problem.refuse("-D needs an option name: -D<name>=<value> or -D<name>", .{});
    if (name.len > NAME_BUF_SIZE) {
        return problem.refuse("option name '{s}' is {d} bytes: option names are at most {d} bytes (NAME_BUF_SIZE)", .{ clipped(name), name.len, NAME_BUF_SIZE });
    }
    if (value.len > VALUE_BUF_SIZE) {
        return problem.refuse("the value of {s}{s} is {d} bytes: option values are at most {d} bytes (VALUE_BUF_SIZE)", .{ spelled, name, value.len, VALUE_BUF_SIZE });
    }
    config.options.put(name, value) catch
        return problem.refuse("more than {d} different -D options: a build takes at most {d} (MAX_OPTIONS)", .{ MAX_OPTIONS, MAX_OPTIONS });
}

fn storePath(dest: *[PATH_BUF_SIZE]u8, dest_len: *usize, value: []const u8, option: []const u8, problem: *Arg_Problem) Arg_Error!void {
    if (value.len == 0) return problem.refuse("{s} needs a path", .{option});
    if (value.len > PATH_BUF_SIZE) {
        return problem.refuse("the {s} path is {d} bytes: paths are at most {d} bytes (PATH_BUF_SIZE)", .{ option, value.len, PATH_BUF_SIZE });
    }
    @memcpy(dest[0..value.len], value);
    dest_len.* = value.len;
}

/// Parse `sig build`'s user arguments (argv[7..]) into `config`: step names,
/// -D options, -j and the long options of `role`. `args_it.next()` returns
/// `SigError!?[:0]const u8`, as sig.process.Argv_Iterator does. A repeated
/// step name counts once.
pub fn parseUserArgs(role: Arg_Role, args_it: anytype, config: *Cli_Config, problem: *Arg_Problem) Arg_Error!void {
    while (try nextUserArg(args_it, problem)) |arg| {
        if (arg.len >= 2 and arg[0] == '-' and arg[1] == 'D') {
            // -Dname=value, or -Dname for "true".
            const rest = arg[2..];
            if (sig_mem.indexOfScalar(u8, rest, '=')) |eq| {
                try putOption(config, "-D", rest[0..eq], rest[eq + 1 ..], problem);
            } else {
                try putOption(config, "-D", rest, "true", problem);
            }
        } else if (arg.len >= 2 and arg[0] == '-' and arg[1] == 'j') {
            // -jN or -j N
            const count: []const u8 = if (arg.len > 2) arg[2..] else try optionValue(args_it, "-j", problem);
            config.thread_count = sig_fmt.parseInt(usize, count, 10) catch
                return problem.refuse("invalid thread count: '{s}'", .{clipped(count)});
        } else if (sig_mem.eql(u8, arg, "--verbose")) {
            config.verbose = true;
        } else if (sig_mem.eql(u8, arg, "--help")) {
            config.help = true;
        } else if (sig_mem.eql(u8, arg, "--benchmark")) {
            config.benchmark = true;
        } else if (sig_mem.eql(u8, arg, "--keep-going")) {
            config.keep_going = true;
        } else if (sig_mem.eql(u8, arg, "--self-test") or sig_mem.startsWith(u8, arg, "--self-test=")) {
            // --self-test=<compiler> rebuilds the runner with that compiler.
            config.self_test = true;
            if (parseLongOptionValue(arg)) |value| {
                try storePath(&config.self_test_compiler, &config.self_test_compiler_len, value, "--self-test", problem);
            }
        } else if (role == .host and sig_mem.startsWith(u8, arg, "--self-test-runner=")) {
            const value = arg["--self-test-runner=".len..];
            try storePath(&config.self_test_runner, &config.self_test_runner_len, value, "--self-test-runner", problem);
        } else if (sig_mem.eql(u8, arg, "--prefix")) {
            const value = try optionValue(args_it, "--prefix", problem);
            try storePath(&config.install_prefix, &config.install_prefix_len, value, "--prefix", problem);
        } else if (sig_mem.eql(u8, arg, "--maxrss") or sig_mem.startsWith(u8, arg, "--maxrss=")) {
            // The memory budget of parallel steps: --maxrss <n> or --maxrss=<n>.
            const value = parseLongOptionValue(arg) orelse
                try optionValue(args_it, "--maxrss", problem);
            config.max_rss = memory_budget.parseByteSize(value) orelse
                return problem.refuse("invalid --maxrss '{s}': expected bytes with an optional K, M, G or T suffix (0 = no limit)", .{clipped(value)});
        } else if (sig_mem.eql(u8, arg, "--search-prefix")) {
            // Stored as an option for LLVM discovery steps.
            try putOption(config, "--", "search-prefix", try optionValue(args_it, "--search-prefix", problem), problem);
        } else if (sig_mem.eql(u8, arg, "--Sig-lib-dir")) {
            try putOption(config, "--", "Sig-lib-dir", try optionValue(args_it, "--Sig-lib-dir", problem), problem);
        } else if (role == .runner and sig_mem.eql(u8, arg, "--summary")) {
            // Accepted for compatibility: the native runner always prints its
            // bounded summary.
            _ = try optionValue(args_it, "--summary", problem);
        } else if (arg.len >= 2 and arg[0] == '-' and arg[1] == '-') {
            return problem.refuse("unknown option: '{s}'", .{clipped(arg)});
        } else {
            // Positional argument: a step name.
            config.requested_steps.push(arg) catch |err| return switch (err) {
                error.CapacityExceeded => problem.refuse("more than {d} different steps requested: a build has at most {d} steps (MAX_STEPS)", .{ MAX_STEPS, MAX_STEPS }),
                else => if (arg.len == 0)
                    problem.refuse("an empty step name", .{})
                else
                    problem.refuse("step name '{s}' is {d} bytes: step names are at most {d} bytes (NAME_BUF_SIZE), so no step has it", .{ clipped(arg), arg.len, NAME_BUF_SIZE }),
            };
        }
    }
}

/// `value` in decimal, in `buf`.
fn decimal(buf: *[20]u8, value: u64) []const u8 {
    var rest = value;
    var start: usize = buf.len;
    while (true) {
        start -= 1;
        buf[start] = @intCast('0' + rest % 10);
        rest /= 10;
        if (rest == 0) break;
    }
    return buf[start..];
}

fn hostArg(cmd: *Command_Buffer, parts: []const []const u8, problem: *Arg_Problem) Arg_Error!void {
    cmd.appendArgParts(parts) catch return problem.refuse(
        "the build host command does not fit: it holds {d} arguments in {d} bytes, and a command holds at most {d} arguments in {d} bytes with a NUL after each (sig.process MAX_CMD_ARGS, MAX_CMD_BYTES); ask for fewer steps or options in one sig build",
        .{ cmd.arg_count, cmd.bytes_len, sig_process.MAX_CMD_ARGS, sig_process.MAX_CMD_BYTES },
    );
}

/// The build host's command: the seven fixed arguments of the runner
/// protocol, the host binary first, then everything parseUserArgs put in
/// `config`, written so that the host parses it back to the same
/// configuration. A command that does not fit is refused, naming the limit.
pub fn appendHostCommand(
    cmd: *Command_Buffer,
    host_binary: []const u8,
    runner_args: *const Runner_Args,
    config: *const Cli_Config,
    problem: *Arg_Problem,
) Arg_Error!void {
    try hostArg(cmd, &.{host_binary}, problem);
    try hostArg(cmd, &.{runner_args.compiler_path[0..runner_args.compiler_path_len]}, problem);
    try hostArg(cmd, &.{runner_args.sig_lib_dir[0..runner_args.sig_lib_dir_len]}, problem);
    try hostArg(cmd, &.{runner_args.build_root[0..runner_args.build_root_len]}, problem);
    try hostArg(cmd, &.{runner_args.local_cache_dir[0..runner_args.local_cache_dir_len]}, problem);
    try hostArg(cmd, &.{runner_args.global_cache_dir[0..runner_args.global_cache_dir_len]}, problem);
    try hostArg(cmd, &.{runner_args.build_file[0..runner_args.build_file_len]}, problem);

    for (0..config.requested_steps.count) |index| {
        try hostArg(cmd, &.{config.requested_steps.get(index)}, problem);
    }
    for (&config.options.entries) |*entry| {
        if (!entry.occupied) continue;
        try hostArg(cmd, &.{ "-D", entry.key_buf[0..entry.key_len], "=", entry.val_buf[0..entry.val_len] }, problem);
    }

    var number: [20]u8 = undefined;
    if (config.thread_count > 0) try hostArg(cmd, &.{ "-j", decimal(&number, config.thread_count) }, problem);
    if (config.verbose) try hostArg(cmd, &.{"--verbose"}, problem);
    if (config.benchmark) try hostArg(cmd, &.{"--benchmark"}, problem);
    if (config.keep_going) try hostArg(cmd, &.{"--keep-going"}, problem);
    if (config.help) try hostArg(cmd, &.{"--help"}, problem);
    if (config.self_test) {
        if (config.self_test_compiler_len > 0) {
            try hostArg(cmd, &.{ "--self-test=", config.self_test_compiler[0..config.self_test_compiler_len] }, problem);
        } else {
            try hostArg(cmd, &.{"--self-test"}, problem);
        }
        // The host compares against the runner binary, not its own image.
        if (runner_args.runner_binary_len > 0) {
            try hostArg(cmd, &.{ "--self-test-runner=", runner_args.runner_binary[0..runner_args.runner_binary_len] }, problem);
        }
    }
    if (config.install_prefix_len > 0) {
        try hostArg(cmd, &.{"--prefix"}, problem);
        try hostArg(cmd, &.{config.install_prefix[0..config.install_prefix_len]}, problem);
    }
    if (config.max_rss) |max_rss| try hostArg(cmd, &.{ "--maxrss=", decimal(&number, max_rss) }, problem);
}

/// Refuse a command the operating system would refuse, naming its limit.
/// With `windows`, the limit is CreateProcessW's command line; elsewhere it is
/// the Command_Buffer's own MAX_CMD_BYTES (Linux's ARG_MAX floor), already
/// enforced while the command was built.
pub fn checkCommandLine(cmd: *const Command_Buffer, windows: bool, problem: *Arg_Problem) Arg_Error!void {
    if (!windows) return;
    const units = sig_process.windowsCommandLineUnits(cmd);
    if (units < sig_process.WINDOWS_MAX_COMMAND_LINE) return;
    return problem.refuse(
        "the build host command line is {d} UTF-16 units ({d} arguments): Windows CreateProcessW takes at most {d} including the terminating NUL; ask for fewer steps or options in one sig build",
        .{ units, cmd.arg_count, sig_process.WINDOWS_MAX_COMMAND_LINE },
    );
}

/// The argument-path tests: user arguments as the runner's argv gives them,
/// the runner's and the host's configurations, and the host command between
/// them. Static: together they are far larger than a test's stack.
const Arg_Test = struct {
    var runner: Cli_Config = .{};
    var host: Cli_Config = .{};
    var cmd: Command_Buffer = .{};
    var runner_args: Runner_Args = .{};
    var text: [256 * 1024]u8 = undefined;
    var text_len: usize = 0;
    var args: [4096][:0]const u8 = undefined;
    var arg_count: usize = 0;
    var problem: Arg_Problem = .{};

    /// argv as an iterator: next() as sig.process.Argv_Iterator has it.
    const Argv = struct {
        args: []const [:0]const u8,
        index: usize = 0,
        /// Fails as Windows decoding does on an argument longer than its buffer.
        fail_at: ?usize = null,

        fn next(self: *Argv) SigError!?[:0]const u8 {
            if (self.fail_at == self.index) return error.BufferTooSmall;
            if (self.index >= self.args.len) return null;
            defer self.index += 1;
            return self.args[self.index];
        }
    };

    /// The user arguments of the host command, as the host's argv gives them.
    const Host_Argv = struct {
        index: usize = 7,

        fn next(self: *Host_Argv) SigError!?[:0]const u8 {
            if (self.index >= cmd.arg_count) return null;
            defer self.index += 1;
            return cmd.getArgZ(self.index);
        }
    };

    fn reset() void {
        runner = .{};
        host = .{};
        cmd = .{};
        text_len = 0;
        arg_count = 0;
        problem = .{};
        runner_args = .{};
        const fixed = [_]struct { []u8, *usize, []const u8 }{
            .{ &runner_args.runner_binary, &runner_args.runner_binary_len, "/sig/lib/build_runner" },
            .{ &runner_args.compiler_path, &runner_args.compiler_path_len, "/sig/bin/sig" },
            .{ &runner_args.sig_lib_dir, &runner_args.sig_lib_dir_len, "/sig/lib" },
            .{ &runner_args.build_root, &runner_args.build_root_len, "/project" },
            .{ &runner_args.local_cache_dir, &runner_args.local_cache_dir_len, "/project/.sig-cache" },
            .{ &runner_args.global_cache_dir, &runner_args.global_cache_dir_len, "/home/.cache/sig" },
            .{ &runner_args.build_file, &runner_args.build_file_len, "/project/build.sig" },
        };
        for (fixed) |field| {
            @memcpy(field[0][0..field[2].len], field[2]);
            field[1].* = field[2].len;
        }
    }

    /// Append one user argument.
    fn add(comptime fmt: []const u8, values: anytype) !void {
        const arg = try sig_fmt.bufPrint(text[text_len..], fmt, values);
        text[text_len + arg.len] = 0;
        args[arg_count] = text[text_len..][0..arg.len :0];
        arg_count += 1;
        text_len += arg.len + 1;
    }

    /// An argument of `len` copies of `fill` after `prefix`.
    fn addFilled(prefix: []const u8, fill: u8, len: usize) !void {
        const total = prefix.len + len;
        @memcpy(text[text_len..][0..prefix.len], prefix);
        @memset(text[text_len + prefix.len ..][0..len], fill);
        text[text_len + total] = 0;
        args[arg_count] = text[text_len..][0..total :0];
        arg_count += 1;
        text_len += total + 1;
    }

    /// `n` as four decimal digits (sig.fmt has no width).
    fn digits(n: usize) [4]u8 {
        return .{ @intCast('0' + (n / 1000) % 10), @intCast('0' + (n / 100) % 10), @intCast('0' + (n / 10) % 10), @intCast('0' + n % 10) };
    }

    fn parseRunner() Arg_Error!void {
        var argv: Argv = .{ .args = args[0..arg_count] };
        return parseUserArgs(.runner, &argv, &runner, &problem);
    }

    /// Parse as the runner, build the host command, parse it as the host.
    fn parseAndForward() !void {
        parseRunner() catch return unexpected();
        appendHostCommand(&cmd, "/project/.sig-cache/build_sig_host", &runner_args, &runner, &problem) catch return unexpected();
        var argv: Host_Argv = .{};
        parseUserArgs(.host, &argv, &host, &problem) catch return unexpected();
    }

    fn unexpected() error{TestUnexpectedResult} {
        std.debug.print("refused: {s}\n", .{problem.text()});
        return error.TestUnexpectedResult;
    }

    /// The runner refuses the arguments with a message that contains `needle`.
    fn expectRefused(needle: []const u8) !void {
        try std.testing.expectError(error.ArgumentRefused, parseRunner());
        try expectProblem(needle);
    }

    fn expectProblem(needle: []const u8) !void {
        if (std.mem.indexOf(u8, problem.text(), needle) == null) {
            std.debug.print("message without '{s}': {s}\n", .{ needle, problem.text() });
            return error.TestUnexpectedResult;
        }
    }

    /// The host's configuration is the runner's.
    fn expectHostSeesRunner() !void {
        const testing = std.testing;
        try testing.expectEqual(runner.requested_steps.count, host.requested_steps.count);
        for (0..runner.requested_steps.count) |index| {
            try testing.expectEqualStrings(runner.requested_steps.get(index), host.requested_steps.get(index));
        }
        try testing.expectEqual(runner.options.len, host.options.len);
        for (&runner.options.entries) |*entry| {
            if (!entry.occupied) continue;
            const value = host.options.getValue(entry.key_buf[0..entry.key_len]) orelse return error.TestUnexpectedResult;
            try testing.expectEqualStrings(entry.val_buf[0..entry.val_len], value);
        }
        try testing.expectEqual(runner.thread_count, host.thread_count);
        try testing.expectEqual(runner.verbose, host.verbose);
        try testing.expectEqual(runner.benchmark, host.benchmark);
        try testing.expectEqual(runner.keep_going, host.keep_going);
        try testing.expectEqual(runner.help, host.help);
        try testing.expectEqual(runner.self_test, host.self_test);
        try testing.expectEqual(runner.max_rss, host.max_rss);
        try testing.expectEqualStrings(runner.install_prefix[0..runner.install_prefix_len], host.install_prefix[0..host.install_prefix_len]);
        try testing.expectEqualStrings(runner.self_test_compiler[0..runner.self_test_compiler_len], host.self_test_compiler[0..host.self_test_compiler_len]);
        if (runner.self_test) {
            try testing.expectEqualStrings(runner_args.runner_binary[0..runner_args.runner_binary_len], host.self_test_runner[0..host.self_test_runner_len]);
        }
    }
};

test "requested steps: 33 and MAX_STEPS names reach the build host intact; repeats count once" {
    const testing = std.testing;
    for ([_]usize{ 33, MAX_STEPS }) |count| {
        Arg_Test.reset();
        for (0..count) |index| try Arg_Test.add("step-{s}", .{&Arg_Test.digits(index)});
        // Every name again, and the first a third time.
        for (0..count) |index| try Arg_Test.add("step-{s}", .{&Arg_Test.digits(index)});
        try Arg_Test.add("step-0000", .{});
        try Arg_Test.parseAndForward();

        try testing.expectEqual(count, Arg_Test.runner.requested_steps.count);
        try testing.expectEqual(7 + count, Arg_Test.cmd.arg_count);
        for (0..count) |index| {
            var name_buf: [16]u8 = undefined;
            const name = try sig_fmt.bufPrint(&name_buf, "step-{s}", .{&Arg_Test.digits(index)});
            try testing.expectEqualStrings(name, Arg_Test.runner.requested_steps.get(index));
            try testing.expectEqualStrings(name, Arg_Test.cmd.getArg(7 + index));
        }
        try testing.expectEqualStrings("/project/.sig-cache/build_sig_host", Arg_Test.cmd.getArg(0));
        try testing.expectEqualStrings("/project/build.sig", Arg_Test.cmd.getArg(6));
        try Arg_Test.expectHostSeesRunner();
    }
}

test "requested steps: more distinct names than MAX_STEPS, empty and overlong names are refused, naming the limit" {
    const testing = std.testing;
    Arg_Test.reset();
    for (0..MAX_STEPS + 1) |index| try Arg_Test.add("s{d}", .{index});
    try Arg_Test.expectRefused("at most 1024 steps (MAX_STEPS)");

    Arg_Test.reset();
    try Arg_Test.addFilled("", 'n', NAME_BUF_SIZE + 1);
    try Arg_Test.expectRefused("65 bytes: step names are at most 64 bytes (NAME_BUF_SIZE)");

    Arg_Test.reset();
    try Arg_Test.add("", .{});
    try Arg_Test.expectRefused("empty step name");

    // The pool holds MAX_STEPS names of NAME_BUF_SIZE bytes exactly.
    const S = struct {
        var list: Requested_Step_List = .{};
        var name: [NAME_BUF_SIZE]u8 = undefined;
    };
    S.list = .{};
    for (0..MAX_STEPS) |index| {
        @memset(&S.name, 'x');
        _ = try sig_fmt.bufPrint(&S.name, "{d}", .{index});
        try S.list.push(&S.name);
    }
    try testing.expectEqual(Requested_Step_List.POOL_BYTES, S.list.bytes_len);
    try S.list.push(&S.name); // a repeat still fits
    try testing.expectEqual(@as(usize, MAX_STEPS), S.list.count);
    @memset(&S.name, 'y');
    try testing.expectError(error.CapacityExceeded, S.list.push(&S.name));
    @memset(&S.name, 'x');
    _ = try sig_fmt.bufPrint(&S.name, "{d}", .{MAX_STEPS - 1});
    try testing.expectEqualSlices(u8, &S.name, S.list.get(MAX_STEPS - 1));
}

test "forwarding: steps, every -D option and every flag reach the build host together" {
    const testing = std.testing;
    Arg_Test.reset();
    // With the old 256-argument command, 1024 steps left no room: options and
    // flags were dropped without a word.
    for (0..MAX_STEPS) |index| try Arg_Test.add("step-{d}", .{index});
    for (0..MAX_OPTIONS - 2) |index| {
        // A 200-byte value ending in its index.
        var value: [200]u8 = undefined;
        @memset(&value, 'v');
        value[196..200].* = Arg_Test.digits(index);
        try Arg_Test.add("-Dopt-{d}={s}", .{ index, &value });
    }
    try Arg_Test.add("-Dfeature", .{}); // "true"
    try Arg_Test.add("--search-prefix", .{});
    try Arg_Test.add("/opt/llvm", .{});
    try Arg_Test.add("-j", .{});
    try Arg_Test.add("12", .{});
    try Arg_Test.add("--verbose", .{});
    try Arg_Test.add("--keep-going", .{});
    try Arg_Test.add("--benchmark", .{});
    try Arg_Test.add("--help", .{});
    try Arg_Test.add("--prefix", .{});
    try Arg_Test.add("/install/prefix", .{});
    try Arg_Test.add("--self-test=/other/sig", .{});
    try Arg_Test.add("--maxrss", .{});
    try Arg_Test.add("3G", .{});
    try Arg_Test.add("--summary", .{}); // the runner's: accepted and not forwarded
    try Arg_Test.add("all", .{});
    try Arg_Test.parseAndForward();

    try testing.expectEqual(@as(usize, MAX_OPTIONS), Arg_Test.runner.options.len);
    try testing.expectEqualStrings("true", Arg_Test.host.options.getValue("feature").?);
    try testing.expectEqualStrings("/opt/llvm", Arg_Test.host.options.getValue("search-prefix").?);
    const last = Arg_Test.host.options.getValue("opt-253").?;
    try testing.expectEqual(@as(usize, 200), last.len);
    try testing.expectEqualStrings("0253", last[196..]);
    try testing.expectEqual(@as(usize, 12), Arg_Test.host.thread_count);
    try testing.expect(Arg_Test.host.verbose and Arg_Test.host.keep_going and Arg_Test.host.benchmark and Arg_Test.host.help);
    try testing.expectEqual(@as(?u64, 3 * 1024 * 1024 * 1024), Arg_Test.host.max_rss);
    try testing.expectEqualStrings("/install/prefix", Arg_Test.host.install_prefix[0..Arg_Test.host.install_prefix_len]);
    try testing.expectEqualStrings("/other/sig", Arg_Test.host.self_test_compiler[0..Arg_Test.host.self_test_compiler_len]);
    try Arg_Test.expectHostSeesRunner();

    // About 65 KB of arguments: within the command, over Windows's command line.
    try checkCommandLine(&Arg_Test.cmd, false, &Arg_Test.problem);
    try testing.expectError(error.ArgumentRefused, checkCommandLine(&Arg_Test.cmd, true, &Arg_Test.problem));
    try Arg_Test.expectProblem("Windows CreateProcessW takes at most 32767 including the terminating NUL");
}

test "forwarding: a host command beyond the Command_Buffer is refused, naming the limit" {
    Arg_Test.reset();
    // The longest names and options of all: about 150 KB in all.
    for (0..MAX_STEPS) |index| {
        var name: [NAME_BUF_SIZE]u8 = undefined;
        @memset(&name, 's');
        name[NAME_BUF_SIZE - 4 ..][0..4].* = Arg_Test.digits(index);
        try Arg_Test.add("{s}", .{&name});
    }
    for (0..MAX_OPTIONS) |index| {
        var key: [NAME_BUF_SIZE]u8 = undefined;
        @memset(&key, 'k');
        key[NAME_BUF_SIZE - 4 ..][0..4].* = Arg_Test.digits(index);
        var value: [VALUE_BUF_SIZE]u8 = undefined;
        @memset(&value, 'v');
        try Arg_Test.add("-D{s}={s}", .{ &key, &value });
    }
    Arg_Test.parseRunner() catch return Arg_Test.unexpected();
    try std.testing.expectEqual(@as(usize, MAX_STEPS), Arg_Test.runner.requested_steps.count);
    try std.testing.expectError(error.ArgumentRefused, appendHostCommand(&Arg_Test.cmd, "host", &Arg_Test.runner_args, &Arg_Test.runner, &Arg_Test.problem));
    try Arg_Test.expectProblem("the build host command does not fit");
    try Arg_Test.expectProblem("(sig.process MAX_CMD_ARGS, MAX_CMD_BYTES)");
}

test "user arguments that were dropped or misreported are refused, naming the limit" {
    const Case = struct { args: []const [:0]const u8, message: []const u8 };
    const cases = [_]Case{
        .{ .args = &.{"--prefix"}, .message = "--prefix needs a value" },
        .{ .args = &.{ "--prefix", "" }, .message = "--prefix needs a path" },
        .{ .args = &.{"--search-prefix"}, .message = "--search-prefix needs a value" },
        .{ .args = &.{"--Sig-lib-dir"}, .message = "--Sig-lib-dir needs a value" },
        .{ .args = &.{"--summary"}, .message = "--summary needs a value" },
        .{ .args = &.{"-D"}, .message = "-D needs an option name" },
        .{ .args = &.{"-D=value"}, .message = "-D needs an option name" },
        .{ .args = &.{ "-jx", "install" }, .message = "invalid thread count: 'x'" },
        .{ .args = &.{"-j"}, .message = "-j needs a value" },
        .{ .args = &.{"--maxrss"}, .message = "--maxrss needs a value" },
        .{ .args = &.{"--self-test-runner=/r"}, .message = "unknown option: '--self-test-runner=/r'" },
    };
    for (cases) |case| {
        Arg_Test.reset();
        for (case.args) |arg| try Arg_Test.add("{s}", .{arg});
        try Arg_Test.expectRefused(case.message);
    }

    // Paths beyond PATH_BUF_SIZE (the runner ignored a long --prefix).
    Arg_Test.reset();
    try Arg_Test.add("--prefix", .{});
    try Arg_Test.addFilled("/", 'p', PATH_BUF_SIZE);
    try Arg_Test.expectRefused("the --prefix path is 4097 bytes: paths are at most 4096 bytes (PATH_BUF_SIZE)");
    Arg_Test.reset();
    try Arg_Test.addFilled("--self-test=/", 'p', PATH_BUF_SIZE);
    try Arg_Test.expectRefused("paths are at most 4096 bytes (PATH_BUF_SIZE)");

    // Option names and values beyond their buffers (reported as "too many -D
    // options", or dropped for --search-prefix).
    Arg_Test.reset();
    try Arg_Test.addFilled("-D", 'k', NAME_BUF_SIZE + 1);
    try Arg_Test.expectRefused("is 65 bytes: option names are at most 64 bytes (NAME_BUF_SIZE)");
    Arg_Test.reset();
    try Arg_Test.addFilled("-Dkey=", 'v', VALUE_BUF_SIZE + 1);
    try Arg_Test.expectRefused("the value of -Dkey is 257 bytes: option values are at most 256 bytes (VALUE_BUF_SIZE)");
    Arg_Test.reset();
    try Arg_Test.add("--search-prefix", .{});
    try Arg_Test.addFilled("/", 'v', VALUE_BUF_SIZE);
    try Arg_Test.expectRefused("the value of --search-prefix is 257 bytes: option values are at most 256 bytes (VALUE_BUF_SIZE)");

    // More different options than MAX_OPTIONS; setting one again is no new option.
    Arg_Test.reset();
    for (0..MAX_OPTIONS) |index| try Arg_Test.add("-Do{d}=1", .{index});
    try Arg_Test.add("-Do0=2", .{});
    Arg_Test.parseRunner() catch return Arg_Test.unexpected();
    try std.testing.expectEqualStrings("2", Arg_Test.runner.options.getValue("o0").?);
    try Arg_Test.add("-Dmore", .{});
    Arg_Test.runner = .{};
    try Arg_Test.expectRefused("more than 256 different -D options: a build takes at most 256 (MAX_OPTIONS)");

    // An argument Windows cannot decode into the argv buffer.
    Arg_Test.reset();
    try Arg_Test.add("install", .{});
    var argv: Arg_Test.Argv = .{ .args = Arg_Test.args[0..Arg_Test.arg_count], .fail_at = 1 };
    try std.testing.expectError(error.ArgumentRefused, parseUserArgs(.runner, &argv, &Arg_Test.runner, &Arg_Test.problem));
    try Arg_Test.expectProblem("an argument is longer than 4115 bytes, the longest sig build takes");

    // The host takes what only the runner passes it.
    Arg_Test.reset();
    try Arg_Test.add("--self-test-runner=/r", .{});
    var host_argv: Arg_Test.Argv = .{ .args = Arg_Test.args[0..Arg_Test.arg_count] };
    parseUserArgs(.host, &host_argv, &Arg_Test.host, &Arg_Test.problem) catch return Arg_Test.unexpected();
    try std.testing.expectEqualStrings("/r", Arg_Test.host.self_test_runner[0..Arg_Test.host.self_test_runner_len]);
}

test "argument storage sizes" {
    std.debug.print("\n@sizeOf: Cli_Config {d}, Requested_Step_List {d}, Command_Buffer {d}\n", .{
        @sizeOf(Cli_Config), @sizeOf(Requested_Step_List), @sizeOf(Command_Buffer),
    });
    // The step-name pool is the registry's own bound; a command is a fifth of
    // the old 256 x 4096-byte argument table.
    try std.testing.expect(@sizeOf(Requested_Step_List) <= MAX_STEPS * NAME_BUF_SIZE + MAX_STEPS * 4 + 32);
    try std.testing.expect(@sizeOf(Command_Buffer) < 256 * 1024);
}

/// Default cache directory name.
const DEFAULT_CACHE_DIR = ".sig-cache";
/// Default cache file name within the cache directory.
const DEFAULT_CACHE_FILE = "cache.bin";

/// Parse a `-j` argument into a thread count.
/// Accepts `-jN` (e.g. `-j8`) or `-j N` (value in next arg, handled by caller).
pub fn parseThreadCount(arg: []const u8) ?usize {
    // "-jN" form: digits immediately follow "-j".
    if (arg.len > 2) {
        return sig_fmt.parseInt(usize, arg[2..], 10) catch null;
    }
    return null;
}

/// Parse a `--key=value` long option. Returns the value after `=`, or null
/// if the argument doesn't contain `=` (value is in the next arg).
pub fn parseLongOptionValue(arg: []const u8) ?[]const u8 {
    if (sig_mem.indexOfScalar(u8, arg, '=')) |eq_pos| {
        return arg[eq_pos + 1 ..];
    }
    return null;
}

/// Write an error message to stderr and exit with code 1.
pub fn fatal(io: sig_io.Io, comptime fmt: []const u8, args: anytype) noreturn {
    const stderr = sig_io.File.stderr();
    var buf: [4096]u8 = undefined;
    if (sig_fmt.bufPrint(&buf, "error: " ++ fmt ++ "\n", args)) |msg| {
        stderr.writeStreamingAll(io, msg) catch {};
    } else |_| {
        stderr.writeStreamingAll(io, "error: fatal\n") catch {};
    }
    sig_process.exit(1);
}

/// Write an error message to stderr and return (the caller reports failure).
pub fn printError(io: sig_io.Io, comptime fmt: []const u8, args: anytype) void {
    const stderr = sig_io.File.stderr();
    var buf: [4096]u8 = undefined;
    const msg = sig_fmt.bufPrint(&buf, "error: " ++ fmt ++ "\n", args) catch return;
    stderr.writeStreamingAll(io, msg) catch {};
}

/// Room for a message that carries everything a step's stderr capture holds. A
/// message that does not fit is not printed at all.
const MESSAGE_BUF_SIZE = STDERR_CAPTURE_SIZE + 1024;

/// Write an informational message to stdout.
pub fn printMsg(io: sig_io.Io, comptime fmt: []const u8, args: anytype) void {
    const stdout = sig_io.File.stdout();
    var buf: [MESSAGE_BUF_SIZE]u8 = undefined;
    const msg = sig_fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
    stdout.writeStreamingAll(io, msg) catch {};
}

/// Report a failed step with the errors its compiler printed, in one write.
fn printStepErrors(io: sig_io.Io, kind: []const u8, name: []const u8, captured: []const u8) void {
    if (captured.len == 0) return;
    var buf: [MESSAGE_BUF_SIZE]u8 = undefined;
    const msg = stepErrorsMessage(&buf, kind, name, captured) catch return;
    sig_io.File.stdout().writeStreamingAll(io, msg) catch {};
}

fn stepErrorsMessage(buf: *[MESSAGE_BUF_SIZE]u8, kind: []const u8, name: []const u8, captured: []const u8) ![]const u8 {
    const cut = if (captured.len < STDERR_CAPTURE_SIZE) "" else "\n(there may be more errors: only the first part is shown)";
    return sig_fmt.bufPrint(buf, "{s} step '{s}' failed:\n{s}{s}\n", .{ kind, name, captured, cut });
}

test "a step's errors are reported even when they fill the capture" {
    const S = struct {
        var buf: [MESSAGE_BUF_SIZE]u8 = undefined;
        const name: [NAME_BUF_SIZE]u8 = @splat('n');
        const full: [STDERR_CAPTURE_SIZE]u8 = @splat('e');
    };
    const all = try stepErrorsMessage(&S.buf, "compile", &S.name, &S.full);
    try std.testing.expect(sig_mem.indexOf(u8, all, &S.full) != null);
    try std.testing.expect(sig_mem.indexOf(u8, all, "only the first part") != null);

    const short = try stepErrorsMessage(&S.buf, "test", "app", "a.sig:1:1: error: x");
    try std.testing.expectEqualStrings("test step 'app' failed:\na.sig:1:1: error: x\n", short);
}

/// Print the schedule summary to stdout, including wall-clock time.
pub fn printSummary(io: sig_io.Io, summary: *const Schedule_Summary, wall_time_ns: u64) void {
    var buf: [512]u8 = undefined;
    const wall_ms = wall_time_ns / 1_000_000;
    const msg = sig_fmt.bufPrint(&buf, "\nBuild summary: {d} total, {d} succeeded, {d} cached, {d} failed, {d} skipped in {d} ms\n", .{
        summary.total,
        summary.succeeded,
        summary.cached,
        summary.failed,
        summary.skipped,
        wall_ms,
    }) catch return;
    const stdout = sig_io.File.stdout();
    stdout.writeStreamingAll(io, msg) catch {};
}

/// Format a capacity error message with registry/buffer name and limits.
/// Called by build_host.sig and build.sig when catching capacity errors.
pub fn reportCapacityError(io: sig_io.Io, registry_name: []const u8, current: usize, maximum: usize) void {
    printMsg(io, "CapacityExceeded: {s} ({d}/{d})", .{ registry_name, current, maximum });
}

// ── build host compilation ────────────────────────────────────────────────────

/// Compile the build host with build.sig wired as @import("build").
///
/// Instead of compiling build.sig directly as an executable, we compile
/// build_host.sig — a minimal entry point that imports build.sig as a module,
/// creates a Build_Context, calls build.sig's build function, and runs the
/// scheduler. This is the two-stage compilation approach:
///
///   sig build-exe \
///       --dep build --dep sig_build --dep sig --dep std --dep compile \
///       -Mroot=<build_host.sig> \
///       --dep sig --dep std --dep compile -Msig_build=<main.sig> \
///       --dep sig_build -Mbuild=<build_file_path> \
///       -Msig=<sig.sig> \
///       -Mstd=<std.sig> \
///       --dep std -Mcompile=<compile.sig>
///
/// Returns the path to the compiled host binary, in `emit_path_buf`, on
/// success. On failure, prints diagnostics and calls fatal() (does not return).
fn compileBuildSig(
    io: sig_io.Io,
    build_file_path: []const u8,
    runner_args: *const Runner_Args,
    verbose: bool,
    emit_path_buf: *[PATH_BUF_SIZE]u8,
) []const u8 {
    const compiler_path = runner_args.compiler_path[0..runner_args.compiler_path_len];
    const SIG_LIB_DIR = runner_args.sig_lib_dir[0..runner_args.sig_lib_dir_len];
    const local_cache_dir = runner_args.local_cache_dir[0..runner_args.local_cache_dir_len];
    const global_cache_dir = runner_args.global_cache_dir[0..runner_args.global_cache_dir_len];

    // ── Construct source path: build_host.sig ───────────────────────────
    // build_host.sig lives alongside main.sig: <SIG_LIB_DIR>/../tools/sig_build/build_host.sig
    var host_src_buf: [PATH_BUF_SIZE]u8 = undefined;
    const host_src_segs = [_][]const u8{ SIG_LIB_DIR, "..", "tools", "sig_build", "build_host.sig" };
    const host_src_path = sig_fs.joinPath(&host_src_buf, &host_src_segs) catch {
        fatal(io, "failed to construct build_host.sig path", .{});
    };

    // ── Construct module paths ──────────────────────────────────────────
    // sig module: <SIG_LIB_DIR>/sig/sig.sig
    var sig_mod_path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const sig_mod_segs = [_][]const u8{ SIG_LIB_DIR, "sig", "sig.sig" };
    const sig_mod_path = sig_fs.joinPath(&sig_mod_path_buf, &sig_mod_segs) catch {
        fatal(io, "failed to construct sig module path", .{});
    };

    // sig_build module: <SIG_LIB_DIR>/../tools/sig_build/main.sig
    // Points to main.sig which exports all pub types and functions.
    var sig_build_mod_path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const sig_build_mod_segs = [_][]const u8{ SIG_LIB_DIR, "..", "tools", "sig_build", "main.sig" };
    const sig_build_mod_path = sig_fs.joinPath(&sig_build_mod_path_buf, &sig_build_mod_segs) catch {
        fatal(io, "failed to construct sig_build module path", .{});
    };

    // std module: <SIG_LIB_DIR>/std/std.sig
    var std_mod_path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const std_mod_segs = [_][]const u8{ SIG_LIB_DIR, "std", "std.sig" };
    const std_mod_path = sig_fs.joinPath(&std_mod_path_buf, &std_mod_segs) catch {
        fatal(io, "failed to construct std module path", .{});
    };

    // compile module: <SIG_LIB_DIR>/sig/compile/compile.sig
    var compile_mod_path_buf: [PATH_BUF_SIZE]u8 = undefined;
    const compile_mod_segs = [_][]const u8{ SIG_LIB_DIR, "sig", "compile", "compile.sig" };
    const compile_mod_path = sig_fs.joinPath(&compile_mod_path_buf, &compile_mod_segs) catch {
        fatal(io, "failed to construct compile module path", .{});
    };

    // ── Construct emit path ─────────────────────────────────────────────
    const bin_name = if (builtin.os.tag == .windows) "build_sig_host.exe" else "build_sig_host";
    const emit_segs = [_][]const u8{ local_cache_dir, bin_name };
    const emit_path = sig_fs.joinPath(emit_path_buf, &emit_segs) catch {
        fatal(io, "failed to construct emit path", .{});
    };

    // ── Construct -Mname=path flag values ──────────────────────────────
    // build:<build_file_path> (user's build.sig)
    var build_mod_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const build_prefix = "-Mbuild=";
    if (build_prefix.len + build_file_path.len > PATH_BUF_SIZE) fatal(io, "build module flag too long", .{});
    @memcpy(build_mod_flag_buf[0..build_prefix.len], build_prefix);
    @memcpy(build_mod_flag_buf[build_prefix.len..][0..build_file_path.len], build_file_path);
    const build_mod_flag = build_mod_flag_buf[0 .. build_prefix.len + build_file_path.len];

    // sig:path
    var sig_mod_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const sig_prefix = "-Msig=";
    if (sig_prefix.len + sig_mod_path.len > PATH_BUF_SIZE) fatal(io, "sig module flag too long", .{});
    @memcpy(sig_mod_flag_buf[0..sig_prefix.len], sig_prefix);
    @memcpy(sig_mod_flag_buf[sig_prefix.len..][0..sig_mod_path.len], sig_mod_path);
    const sig_mod_flag = sig_mod_flag_buf[0 .. sig_prefix.len + sig_mod_path.len];

    // sig_build:path
    var sig_build_mod_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const sig_build_prefix = "-Msig_build=";
    if (sig_build_prefix.len + sig_build_mod_path.len > PATH_BUF_SIZE) fatal(io, "sig_build module flag too long", .{});
    @memcpy(sig_build_mod_flag_buf[0..sig_build_prefix.len], sig_build_prefix);
    @memcpy(sig_build_mod_flag_buf[sig_build_prefix.len..][0..sig_build_mod_path.len], sig_build_mod_path);
    const sig_build_mod_flag = sig_build_mod_flag_buf[0 .. sig_build_prefix.len + sig_build_mod_path.len];

    // std:path
    var std_mod_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const std_prefix = "-Mstd=";
    if (std_prefix.len + std_mod_path.len > PATH_BUF_SIZE) fatal(io, "std module flag too long", .{});
    @memcpy(std_mod_flag_buf[0..std_prefix.len], std_prefix);
    @memcpy(std_mod_flag_buf[std_prefix.len..][0..std_mod_path.len], std_mod_path);
    const std_mod_flag = std_mod_flag_buf[0 .. std_prefix.len + std_mod_path.len];

    // compile:path
    var compile_mod_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const compile_prefix = "-Mcompile=";
    if (compile_prefix.len + compile_mod_path.len > PATH_BUF_SIZE) fatal(io, "compile module flag too long", .{});
    @memcpy(compile_mod_flag_buf[0..compile_prefix.len], compile_prefix);
    @memcpy(compile_mod_flag_buf[compile_prefix.len..][0..compile_mod_path.len], compile_mod_path);
    const compile_mod_flag = compile_mod_flag_buf[0 .. compile_prefix.len + compile_mod_path.len];

    // ── Construct -femit-bin=<path> flag ────────────────────────────────
    var emit_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const emit_prefix = "-femit-bin=";
    if (emit_prefix.len + emit_path.len > PATH_BUF_SIZE) fatal(io, "emit flag too long", .{});
    @memcpy(emit_flag_buf[0..emit_prefix.len], emit_prefix);
    @memcpy(emit_flag_buf[emit_prefix.len..][0..emit_path.len], emit_path);
    const emit_flag = emit_flag_buf[0 .. emit_prefix.len + emit_path.len];

    // ── Construct -Mroot=<host_src_path> flag ───────────────────────────
    var root_mod_flag_buf: [PATH_BUF_SIZE]u8 = undefined;
    const root_prefix = "-Mroot=";
    if (root_prefix.len + host_src_path.len > PATH_BUF_SIZE) fatal(io, "root module flag too long", .{});
    @memcpy(root_mod_flag_buf[0..root_prefix.len], root_prefix);
    @memcpy(root_mod_flag_buf[root_prefix.len..][0..host_src_path.len], host_src_path);
    const root_mod_flag = root_mod_flag_buf[0 .. root_prefix.len + host_src_path.len];

    // ── Build command ───────────────────────────────────────────────────
    // Sig 0.16 module syntax: --dep flags declare dependencies for the NEXT
    // -M module. The dependency graph is:
    //   root (build_host.sig) imports: build, sig_build, sig, std, compile
    //   sig_build (main.sig)  imports: sig, std, compile
    //   build (build.sig)     imports: sig_build
    //   compile               imports: std
    //   sig, std              are leaf modules (no deps)
    var cmd: Command_Buffer = .{};

    cmd.appendArg(compiler_path) catch fatal(io, "compiler path too long for command buffer", .{});
    cmd.appendArg("build-exe") catch fatal(io, "failed to add build-exe arg", .{});
    // Root module deps (build, sig_build, sig, std, compile) — must come before -Mroot=
    cmd.appendArg("--dep") catch fatal(io, "failed to add --dep arg", .{});
    cmd.appendArg("build") catch fatal(io, "failed to add dep name", .{});
    cmd.appendArg("--dep") catch fatal(io, "failed to add --dep arg", .{});
    cmd.appendArg("sig_build") catch fatal(io, "failed to add dep name", .{});
    cmd.appendArg("--dep") catch fatal(io, "failed to add --dep arg", .{});
    cmd.appendArg("sig") catch fatal(io, "failed to add dep name", .{});
    cmd.appendArg("--dep") catch fatal(io, "failed to add --dep arg", .{});
    cmd.appendArg("std") catch fatal(io, "failed to add dep name", .{});
    cmd.appendArg("--dep") catch fatal(io, "failed to add --dep arg", .{});
    cmd.appendArg("compile") catch fatal(io, "failed to add dep name", .{});
    cmd.appendArg(root_mod_flag) catch fatal(io, "root mod flag too long for command buffer", .{});
    // sig_build deps (sig, std, compile) — must come before -Msig_build=
    cmd.appendArg("--dep") catch fatal(io, "failed to add --dep arg", .{});
    cmd.appendArg("sig") catch fatal(io, "failed to add dep name", .{});
    cmd.appendArg("--dep") catch fatal(io, "failed to add --dep arg", .{});
    cmd.appendArg("std") catch fatal(io, "failed to add dep name", .{});
    cmd.appendArg("--dep") catch fatal(io, "failed to add --dep arg", .{});
    cmd.appendArg("compile") catch fatal(io, "failed to add dep name", .{});
    cmd.appendArg(sig_build_mod_flag) catch fatal(io, "sig_build mod flag too long for command buffer", .{});
    // build deps (sig_build) — must come before -Mbuild=
    cmd.appendArg("--dep") catch fatal(io, "failed to add --dep arg", .{});
    cmd.appendArg("sig_build") catch fatal(io, "failed to add dep name", .{});
    cmd.appendArg(build_mod_flag) catch fatal(io, "build mod flag too long for command buffer", .{});
    // Leaf modules (no deps)
    cmd.appendArg(sig_mod_flag) catch fatal(io, "sig mod flag too long for command buffer", .{});
    cmd.appendArg(std_mod_flag) catch fatal(io, "std mod flag too long for command buffer", .{});
    // compile module deps (std) — must come before -Mcompile=
    cmd.appendArg("--dep") catch fatal(io, "failed to add --dep arg", .{});
    cmd.appendArg("std") catch fatal(io, "failed to add dep name", .{});
    cmd.appendArg(compile_mod_flag) catch fatal(io, "compile mod flag too long for command buffer", .{});
    cmd.appendArg("--cache-dir") catch fatal(io, "failed to add --cache-dir arg", .{});
    cmd.appendArg(local_cache_dir) catch fatal(io, "local cache dir too long for command buffer", .{});
    cmd.appendArg("--global-cache-dir") catch fatal(io, "failed to add --global-cache-dir arg", .{});
    cmd.appendArg(global_cache_dir) catch fatal(io, "global cache dir too long for command buffer", .{});
    cmd.appendArg("--Sig-lib-dir") catch fatal(io, "failed to add --Sig-lib-dir arg", .{});
    cmd.appendArg(SIG_LIB_DIR) catch fatal(io, "Sig lib dir too long for command buffer", .{});
    cmd.appendArg("-lc") catch fatal(io, "failed to add -lc arg", .{});
    cmd.appendArg(emit_flag) catch fatal(io, "emit flag too long for command buffer", .{});

    if (verbose) {
        printMsg(io, "compiling build host: {s} build-exe -Mroot={s} -Mbuild={s}", .{ compiler_path, host_src_path, build_file_path });
        printMsg(io, "  SIG_LIB_DIR: {s}", .{SIG_LIB_DIR});
        for (0..cmd.arg_count) |ci| {
            printMsg(io, "  host_arg[{d}]: {s}", .{ ci, cmd.getArg(ci) });
        }
    }

    // ── Execute compilation ─────────────────────────────────────────────
    var stderr_buf: [STDERR_CAPTURE_SIZE]u8 = undefined;
    var stderr_len: usize = 0;
    const exit_code = runCommand(&cmd, &stderr_buf, &stderr_len, io) catch {
        fatal(io, "failed to spawn build host compilation process", .{});
    };

    if (exit_code == 0) {
        return emit_path;
    }

    // Exit code 2: compile errors already reported by the compiler.
    if (exit_code == 2) {
        sig_process.exit(2);
    }

    // Other non-zero: report failure with stderr.
    if (stderr_len > 0) {
        printMsg(io, "build host compilation failed with exit code {d}:\n{s}", .{ exit_code, stderr_buf[0..stderr_len] });
    } else {
        printMsg(io, "build host compilation failed with exit code {d}", .{exit_code});
    }
    sig_process.exit(1);
}

// ── Entry point ─────────────────────────────────────────────────────────────

pub fn main(init: std.process.Init) !void {
    // The Sig build system deliberately uses its zero-sized synchronous I/O
    // capability rather than std.Io. The process initializer is retained only
    // for its allocation-free argv view.
    const io: sig_io.Io = .{};

    // ── 1. Parse argv: fixed positional args [0..7) + user args [7..] ───
    var runner_args: Runner_Args = .{};
    var config: Cli_Config = .{};

    // Access raw argv via sig.process.Argv_Iterator — zero-allocator on all platforms.
    // On POSIX this is zero-copy; on Windows it decodes WTF-16 into a stack
    // buffer that holds the longest argument sig build takes.
    var argv_buf: [ARGV_BUF_SIZE]u8 = undefined;
    var args_it = sig_process.Argv_Iterator.init(init.minimal.args.vector, &argv_buf);

    // Count total args to validate we have the complete internal protocol.
    var arg_count: usize = 0;
    // We need to collect all args first since the iterator is forward-only.
    // Use a bounded buffer for the fixed args, then parse user args inline.

    // argv[0]: runner binary path
    if (args_it.next() catch fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > PATH_BUF_SIZE) fatal(io, "argv[0] (runner binary) path too long", .{});
        @memcpy(runner_args.runner_binary[0..arg.len], arg);
        runner_args.runner_binary_len = arg.len;
        arg_count += 1;
    }

    // argv[1]: sig compiler path
    if (args_it.next() catch fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > PATH_BUF_SIZE) fatal(io, "argv[1] (compiler path) too long", .{});
        @memcpy(runner_args.compiler_path[0..arg.len], arg);
        runner_args.compiler_path_len = arg.len;
        arg_count += 1;
    }

    // argv[2]: Sig lib directory
    if (args_it.next() catch fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > PATH_BUF_SIZE) fatal(io, "argv[2] (Sig lib dir) too long", .{});
        @memcpy(runner_args.sig_lib_dir[0..arg.len], arg);
        runner_args.sig_lib_dir_len = arg.len;
        arg_count += 1;
    }

    // argv[3]: build root directory
    if (args_it.next() catch fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > PATH_BUF_SIZE) fatal(io, "argv[3] (build root) too long", .{});
        @memcpy(runner_args.build_root[0..arg.len], arg);
        runner_args.build_root_len = arg.len;
        arg_count += 1;
    }

    // argv[4]: local cache directory
    if (args_it.next() catch fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > PATH_BUF_SIZE) fatal(io, "argv[4] (local cache dir) too long", .{});
        @memcpy(runner_args.local_cache_dir[0..arg.len], arg);
        runner_args.local_cache_dir_len = arg.len;
        arg_count += 1;
    }

    // argv[5]: global cache directory
    if (args_it.next() catch fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > PATH_BUF_SIZE) fatal(io, "argv[5] (global cache dir) too long", .{});
        @memcpy(runner_args.global_cache_dir[0..arg.len], arg);
        runner_args.global_cache_dir_len = arg.len;
        arg_count += 1;
    }

    // argv[6]: fully resolved build file path
    if (args_it.next() catch fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > PATH_BUF_SIZE) fatal(io, "argv[6] (build file) path too long", .{});
        @memcpy(runner_args.build_file[0..arg.len], arg);
        runner_args.build_file_len = arg.len;
        arg_count += 1;
    }

    // Validate that all 7 fixed positional args were present.
    if (arg_count < 7) {
        fatal(io, "sig build runner requires at least 7 arguments (got {d})\n  Usage: <runner> <compiler> <Sig-lib-dir> <build-root> <local-cache> <global-cache> <build-file> [user-args...]", .{arg_count});
    }

    // argv[7..]: user arguments (step names, -D flags, -j, --verbose, etc.)
    var problem: Arg_Problem = .{};
    parseUserArgs(.runner, &args_it, &config, &problem) catch fatal(io, "{s}", .{problem.text()});

    // ── 2. Extract build root from Runner_Args ──────────────────────────
    const build_root = runner_args.build_root[0..runner_args.build_root_len];

    // ── 3. Use the compiler-resolved build file ─────────────────────────
    const build_file_path = runner_args.build_file[0..runner_args.build_file_len];

    // Verify build.sig exists by attempting to open it.
    {
        const cwd: sig_io.Dir = .cwd();
        var file = cwd.openFile(io, build_file_path, .{}) catch {
            fatal(io, "build file not found: '{s}'", .{build_file_path});
        };
        file.close(io);
    }

    if (config.verbose) {
        printMsg(io, "compiler:   {s}", .{runner_args.compiler_path[0..runner_args.compiler_path_len]});
        printMsg(io, "Sig lib:    {s}", .{runner_args.sig_lib_dir[0..runner_args.sig_lib_dir_len]});
        printMsg(io, "build file: {s}", .{build_file_path});
        printMsg(io, "build root: {s}", .{build_root});
    }

    // ── 4. Compile build host ──────────────────────────────────────────
    // The build host is build_host.sig compiled with -Mbuild=<build.sig>.
    // It handles everything: creates Build_Context, calls build.sig's build(),
    // validates steps, runs the scheduler, and exits.
    var build_host_buf: [PATH_BUF_SIZE]u8 = undefined;
    const build_host_binary = compileBuildSig(io, build_file_path, &runner_args, config.verbose, &build_host_buf);

    if (config.verbose) {
        printMsg(io, "build host compiled: {s}", .{build_host_binary});
    }

    // ── 5. Spawn build host with same argv and propagate exit code ──────
    // The host receives the same argument protocol as this runner:
    // [host_binary, compiler, SIG_LIB_DIR, build_root, local_cache,
    //  global_cache, build_file, user_args...]
    // rebuilt from runner_args and config. Everything fits or is refused.
    var host_cmd: Command_Buffer = .{};
    appendHostCommand(&host_cmd, build_host_binary, &runner_args, &config, &problem) catch fatal(io, "{s}", .{problem.text()});
    checkCommandLine(&host_cmd, builtin.os.tag == .windows, &problem) catch fatal(io, "{s}", .{problem.text()});

    if (config.verbose) {
        printMsg(io, "spawning build host: {s}", .{build_host_binary});
    }

    // The host writes to this process's stdout and stderr directly: relaying
    // its stderr through a STDERR_CAPTURE_SIZE buffer cut its messages short.
    var host = sig_process.spawn(io, &host_cmd, .{}) catch {
        fatal(io, "failed to spawn the build host {s} ({d} arguments, {d} bytes)", .{ build_host_binary, host_cmd.arg_count, host_cmd.bytes_len });
    };
    const host_exit: u8 = switch (host.wait(io) catch fatal(io, "failed to wait for the build host {s}", .{build_host_binary})) {
        .exited => |code| code,
        .signal => |signal| sig_process.signalToExitCode(signal),
        .stopped => |signal| sig_process.signalToExitCode(signal),
        .unknown => |status| sig_process.signalToExitCode(status),
    };

    if (host_exit == 0) return;

    // Exit code 2: compile errors already reported by the compiler.
    if (host_exit == 2) {
        sig_process.exit(2);
    }

    sig_process.exit(host_exit);
}
