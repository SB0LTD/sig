/// Build Host — compiled with build.sig wired as @import("build").
///
/// This is the entry point for executing a user's build.sig. The build runner
/// (main.sig) compiles this file with:
///   --dep build --dep sig_build --dep sig --dep std --dep compile -Mroot=<this file>
///   --dep sig --dep std --dep compile -Msig_build=<path/to/main.sig>
///   --dep sig_build -Mbuild=<path/to/build.sig>
///   -Msig=<path/to/sig.sig>
///   -Mstd=<path/to/std.sig>
///   --dep std -Mcompile=<path/to/compile.sig>
///
/// The host creates a Build_Context, calls build.sig's build function,
/// validates requested steps, and runs the scheduler.
const std = @import("std");
const sig = @import("sig");
const sig_build = @import("sig_build");
const build_mod = @import("build");
const builtin = @import("builtin");
const compile = @import("compile");

const containers = sig.containers;
const sig_fs = sig.fs;
const sig_io = sig.io;
const sig_mem = sig.mem;
const sig_fmt = sig.fmt;
const sig_process = sig.process;

pub fn main(init: std.process.Init) !void {
    // All build graph I/O goes through Sig's allocator-free OS layer. Keep the
    // std process initializer only for its allocation-free argv view.
    const io: sig_io.Io = .{};

    // ── 1. Parse argv: fixed positional args [0..7) + user args [7..] ───
    var runner_args: sig_build.Runner_Args = .{};
    var config: sig_build.Cli_Config = .{};

    // Access raw argv via sig.process.Argv_Iterator — zero-allocator on all platforms.
    var argv_buf: [4096]u8 = undefined;
    var args_it = sig_process.Argv_Iterator.init(init.minimal.args.vector, &argv_buf);

    var arg_count: usize = 0;

    // argv[0]: host binary path
    if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > sig_build.PATH_BUF_SIZE) sig_build.fatal(io, "argv[0] path too long", .{});
        @memcpy(runner_args.runner_binary[0..arg.len], arg);
        runner_args.runner_binary_len = arg.len;
        arg_count += 1;
    }

    // argv[1]: sig compiler path
    if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > sig_build.PATH_BUF_SIZE) sig_build.fatal(io, "argv[1] path too long", .{});
        @memcpy(runner_args.compiler_path[0..arg.len], arg);
        runner_args.compiler_path_len = arg.len;
        arg_count += 1;
    }

    // argv[2]: Sig lib directory
    if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > sig_build.PATH_BUF_SIZE) sig_build.fatal(io, "argv[2] path too long", .{});
        @memcpy(runner_args.sig_lib_dir[0..arg.len], arg);
        runner_args.sig_lib_dir_len = arg.len;
        arg_count += 1;
    }

    // argv[3]: build root directory
    if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > sig_build.PATH_BUF_SIZE) sig_build.fatal(io, "argv[3] path too long", .{});
        @memcpy(runner_args.build_root[0..arg.len], arg);
        runner_args.build_root_len = arg.len;
        arg_count += 1;
    }

    // argv[4]: local cache directory
    if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > sig_build.PATH_BUF_SIZE) sig_build.fatal(io, "argv[4] path too long", .{});
        @memcpy(runner_args.local_cache_dir[0..arg.len], arg);
        runner_args.local_cache_dir_len = arg.len;
        arg_count += 1;
    }

    // argv[5]: global cache directory
    if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > sig_build.PATH_BUF_SIZE) sig_build.fatal(io, "argv[5] path too long", .{});
        @memcpy(runner_args.global_cache_dir[0..arg.len], arg);
        runner_args.global_cache_dir_len = arg.len;
        arg_count += 1;
    }

    // argv[6]: fully resolved build file path (retained for diagnostics and
    // protocol symmetry; the module was already wired at compilation time).
    if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len > sig_build.PATH_BUF_SIZE) sig_build.fatal(io, "argv[6] path too long", .{});
        @memcpy(runner_args.build_file[0..arg.len], arg);
        runner_args.build_file_len = arg.len;
        arg_count += 1;
    }

    if (arg_count < 7) {
        sig_build.fatal(io, "build host requires at least 7 arguments (got {d})", .{arg_count});
    }

    // argv[7..]: user arguments (step names, -D flags, -j, --verbose, etc.)
    while (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |arg| {
        if (arg.len >= 2 and arg[0] == '-' and arg[1] == 'D') {
            sig_build.parseOption(&config.options, arg) catch {
                sig_build.fatal(io, "too many -D options", .{});
            };
        } else if (arg.len >= 2 and arg[0] == '-' and arg[1] == 'j') {
            if (sig_build.parseThreadCount(arg)) |count| {
                config.thread_count = count;
            } else if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |next_arg| {
                config.thread_count = sig_fmt.parseInt(usize, next_arg, 10) catch {
                    sig_build.fatal(io, "invalid thread count: '{s}'", .{next_arg});
                };
            } else {
                sig_build.fatal(io, "-j requires a thread count argument", .{});
            }
        } else if (sig_mem.eql(u8, arg, "--verbose")) {
            config.verbose = true;
        } else if (sig_mem.eql(u8, arg, "--help")) {
            config.help = true;
        } else if (sig_mem.eql(u8, arg, "--benchmark")) {
            config.benchmark = true;
        } else if (sig_mem.eql(u8, arg, "--keep-going")) {
            config.keep_going = true;
        } else if (sig_mem.eql(u8, arg, "--self-test") or sig_mem.startsWith(u8, arg, "--self-test=")) {
            config.self_test = true;
            if (sig_build.parseLongOptionValue(arg)) |value| {
                if (value.len > sig_build.PATH_BUF_SIZE) sig_build.fatal(io, "--self-test compiler path too long", .{});
                @memcpy(config.self_test_compiler[0..value.len], value);
                config.self_test_compiler_len = value.len;
            }
        } else if (sig_mem.startsWith(u8, arg, "--self-test-runner=")) {
            const value = sig_build.parseLongOptionValue(arg) orelse
                sig_build.fatal(io, "--self-test-runner requires a path", .{});
            if (value.len > sig_build.PATH_BUF_SIZE) sig_build.fatal(io, "--self-test-runner path too long", .{});
            @memcpy(config.self_test_runner[0..value.len], value);
            config.self_test_runner_len = value.len;
        } else if (sig_mem.eql(u8, arg, "--prefix")) {
            if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |value| {
                if (value.len > sig_build.PATH_BUF_SIZE) sig_build.fatal(io, "--prefix path too long", .{});
                @memcpy(config.install_prefix[0..value.len], value);
                config.install_prefix_len = value.len;
            } else {
                sig_build.fatal(io, "--prefix requires a path argument", .{});
            }
        } else if (sig_mem.eql(u8, arg, "--maxrss") or sig_mem.startsWith(u8, arg, "--maxrss=")) {
            const value: []const u8 = sig_build.parseLongOptionValue(arg) orelse
                ((args_it.next() catch null) orelse sig_build.fatal(io, "--maxrss requires a size, for example --maxrss 12G", .{}));
            config.max_rss = sig_build.memory_budget.parseByteSize(value) orelse
                sig_build.fatal(io, "invalid --maxrss '{s}': expected bytes with an optional K, M, G or T suffix (0 = no limit)", .{value});
        } else if (sig_mem.eql(u8, arg, "--search-prefix")) {
            if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |value| {
                sig_build.parseOption(&config.options, "-Dsearch-prefix=") catch {};
                // Store the actual value directly
                config.options.put("search-prefix", value) catch {};
            } else {
                sig_build.fatal(io, "--search-prefix requires a path argument", .{});
            }
        } else if (sig_mem.eql(u8, arg, "--Sig-lib-dir")) {
            if (args_it.next() catch sig_build.fatal(io, "argv decode error", .{})) |value| {
                config.options.put("Sig-lib-dir", value) catch {};
            } else {
                sig_build.fatal(io, "--Sig-lib-dir requires a path argument", .{});
            }
        } else if (arg.len >= 2 and arg[0] == '-' and arg[1] == '-') {
            sig_build.fatal(io, "unknown option: '{s}'", .{arg});
        } else {
            config.requested_steps.push(arg) catch {
                sig_build.fatal(io, "too many step names (max 32)", .{});
            };
        }
    }

    // ── 2. Set up Build_Context ─────────────────────────────────────────
    const build_root = runner_args.build_root[0..runner_args.build_root_len];
    const cache_dir = runner_args.local_cache_dir[0..runner_args.local_cache_dir_len];

    var ctx: sig_build.Build_Context = .{};
    @memcpy(ctx.build_root[0..build_root.len], build_root);
    ctx.build_root_len = build_root.len;
    @memcpy(ctx.cache_dir[0..cache_dir.len], cache_dir);
    ctx.cache_dir_len = cache_dir.len;
    const global_cache_dir = runner_args.global_cache_dir[0..runner_args.global_cache_dir_len];
    @memcpy(ctx.global_cache_dir[0..global_cache_dir.len], global_cache_dir);
    ctx.global_cache_dir_len = global_cache_dir.len;

    // Install prefix: --prefix override or build_root/sig-out
    if (config.install_prefix_len > 0) {
        @memcpy(ctx.install_prefix[0..config.install_prefix_len], config.install_prefix[0..config.install_prefix_len]);
        ctx.install_prefix_len = config.install_prefix_len;
    } else {
        var prefix_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
        const prefix_segs = [_][]const u8{ build_root, "sig-out" };
        const prefix = sig_fs.joinPath(&prefix_buf, &prefix_segs) catch {
            sig_build.fatal(io, "failed to construct install prefix path", .{});
        };
        @memcpy(ctx.install_prefix[0..prefix.len], prefix);
        ctx.install_prefix_len = prefix.len;
    }

    ctx.options = config.options;
    ctx.io_ctx = io;

    // Set compiler path from runner args so step functions can invoke the compiler.
    {
        const cp = runner_args.compiler_path[0..runner_args.compiler_path_len];
        @memcpy(ctx.compiler_path[0..cp.len], cp);
        ctx.compiler_path_len = cp.len;
    }

    // Set Sig lib dir from runner args so step functions can pass --Sig-lib-dir.
    {
        const ld = runner_args.sig_lib_dir[0..runner_args.sig_lib_dir_len];
        @memcpy(ctx.sig_lib_dir[0..ld.len], ld);
        ctx.sig_lib_dir_len = ld.len;
    }

    if (sig_build.getOption(sig_build.Optimize_Mode, &ctx.options, "optimize")) |mode| {
        ctx.optimize = mode;
    }
    if (sig_build.getOption([]const u8, &ctx.options, "target")) |triple_str| {
        ctx.target = sig_build.Target_Triple.parse(triple_str) catch {
            sig_build.fatal(io, "invalid target triple: '{s}'", .{triple_str});
        };
    }
    // -Dcpu=<model> applies to every compile, test and object step: refuse a
    // model the target architecture does not have before any step runs.
    {
        const cpu = ctx.wholeBuildCpu();
        const cpu_check = sig_build.checkCpu(ctx.targetArch(), cpu);
        if (cpu_check != .ok) {
            sig_build.reportCpuError(io, "-Dcpu", ctx.targetArch(), cpu, cpu_check);
            sig_process.exit(1);
        }
    }

    if (config.verbose) {
        sig_build.printMsg(io, "compiler:   {s}", .{runner_args.compiler_path[0..runner_args.compiler_path_len]});
        sig_build.printMsg(io, "Sig lib:    {s}", .{runner_args.sig_lib_dir[0..runner_args.sig_lib_dir_len]});
        sig_build.printMsg(io, "build root: {s}", .{build_root});
        sig_build.printMsg(io, "cache dir:  {s}", .{cache_dir});
        sig_build.printMsg(io, "prefix:     {s}", .{ctx.install_prefix[0..ctx.install_prefix_len]});
    }

    // ── 3. Smart Capacity: predict build graph size ────────────────────
    // Run the heuristic predictor on build.sig source to estimate required
    // capacity. If a local model is available, uses AI inference for higher
    // accuracy. Results are cached between builds.
    const smart_cap = @import("smart_capacity.sig");
    const model_pred = @import("model_predictor.sig");
    {
        const cwd: sig_io.Dir = .cwd();
        const build_file_path = runner_args.build_file[0..runner_args.build_file_len];
        var build_source_buf: [32768]u8 = undefined;
        var build_source_len: usize = 0;
        if (cwd.openFile(io, build_file_path, .{})) |*file| {
            const n = file.reader(io, &.{}).interface.readSliceShort(&build_source_buf) catch 0;
            build_source_len = n;
            file.close(io);
        } else |_| {}

        if (build_source_len > 0) {
            // Try model-based prediction first (if model available), else heuristic
            const source_hash = computeSourceHash(build_source_buf[0..build_source_len]);
            const cache_dir_slice = runner_args.local_cache_dir[0..runner_args.local_cache_dir_len];

            const prediction = smart_cap.predict(
                build_source_buf[0..build_source_len],
                source_hash,
                cache_dir_slice,
                io,
                if (model_pred.isModelAvailable(io)) &model_pred.generate else null,
            );

            if (config.verbose) {
                sig_build.printMsg(io, "capacity prediction: modules={d}, imports/mod={d}, steps={d}, deps/step={d} (source: {s}, confidence: {d}%)", .{
                    prediction.module_count,
                    prediction.max_imports_per_module,
                    prediction.step_count,
                    prediction.max_deps_per_step,
                    @tagName(prediction.source),
                    @as(u32, @intFromFloat(prediction.confidence * 100)),
                });
                model_pred.printStatus(io);
            }
            // Warn if prediction exceeds compiled limits
            if (prediction.module_count > sig_build.MAX_MODULES) {
                sig_build.printMsg(io, "warning: predicted module count ({d}) exceeds compiled limit ({d})", .{
                    prediction.module_count, sig_build.MAX_MODULES,
                });
            }
            if (prediction.step_count > sig_build.MAX_STEPS) {
                sig_build.printMsg(io, "warning: predicted step count ({d}) exceeds compiled limit ({d})", .{
                    prediction.step_count, sig_build.MAX_STEPS,
                });
            }
        }
    }

    // ── 3b. Resolve build.sig.zon dependencies ──────────────────────────
    // Fetch + verify + extract any declared dependencies into the global cache
    // and record their resolved source roots on the context, so build.sig can
    // reference them via ctx.dependency(name). Best-effort: failures are logged
    // but never abort the build (a project that doesn't use ctx.dependency()
    // must still build).
    sig_build.resolveManifest(&ctx);

    // ── 4. Call build.sig's build function ──────────────────────────────
    build_mod.build(&ctx) catch |err| {
        sig_build.fatal(io, "build.sig build() failed: {t}", .{err});
    };

    if (config.verbose) {
        sig_build.printMsg(io, "build.sig registered {d} steps", .{ctx.steps.count});
    }

    if (config.help) {
        sig_build.printMsg(io, "Usage: sig build [step ...] [-Dname=value] [-jN] [options]", .{});
        sig_build.printMsg(io, "", .{});
        sig_build.printMsg(io, "Native build file: {s}", .{runner_args.build_file[0..runner_args.build_file_len]});
        sig_build.printMsg(io, "Steps:", .{});
        for (ctx.steps.entries[0..ctx.steps.count]) |entry| {
            sig_build.printMsg(io, "  {s:<24} {s}", .{
                entry.name[0..entry.name_len],
                entry.desc[0..entry.desc_len],
            });
        }
        sig_build.printMsg(io, "", .{});
        sig_build.printMsg(io, "Build options: -Dtarget=<triple>, -Doptimize=<mode>, -Dcpu=<model> (CPU model of every compile,", .{});
        sig_build.printMsg(io, "         test and object step that sets none; default: this machine's, or the baseline with -Dtarget)", .{});
        sig_build.printMsg(io, "Options: --build-file <file.sig>, --cache-dir <dir>, --global-cache-dir <dir>,", .{});
        sig_build.printMsg(io, "         --prefix <dir>, --verbose, --benchmark, --keep-going, --self-test", .{});
        sig_build.printMsg(io, "         -j<N> (steps at once), --maxrss <bytes>[K|M|G] (memory budget of the steps running at once;", .{});
        sig_build.printMsg(io, "         0 = none; default SIG_BUILD_MAXRSS, else 3/4 of the memory available at start)", .{});
        return;
    }

    // ── 4. Validate requested step names ────────────────────────────────
    for (0..config.requested_steps.count) |requested_index| {
        const step_name = config.requested_steps.get(requested_index);
        if (ctx.steps.findByName(step_name) == null) {
            var avail_buf: [4096]u8 = undefined;
            var avail_offset: usize = 0;
            for (ctx.steps.entries[0..ctx.steps.count], 0..) |entry, i| {
                if (i > 0 and avail_offset + 2 <= avail_buf.len) {
                    avail_buf[avail_offset] = ',';
                    avail_buf[avail_offset + 1] = ' ';
                    avail_offset += 2;
                }
                const name = entry.name[0..entry.name_len];
                if (avail_offset + name.len <= avail_buf.len) {
                    @memcpy(avail_buf[avail_offset..][0..name.len], name);
                    avail_offset += name.len;
                }
            }
            if (ctx.steps.count == 0) {
                sig_build.fatal(io, "unknown step '{s}' (no steps registered)", .{step_name});
            } else {
                sig_build.fatal(io, "unknown step '{s}'. Available: {s}", .{ step_name, avail_buf[0..avail_offset] });
            }
        }
    }

    // ── 5. Build dependency graph ───────────────────────────────────────
    var graph: sig_build.Dependency_Graph = .{};
    graph.node_count = ctx.steps.count;
    for (ctx.steps.entries[0..ctx.steps.count], 0..) |entry, i| {
        for (entry.deps[0..entry.dep_count]) |dep| {
            graph.addEdge(@intCast(i), dep) catch {
                sig_build.fatal(io, "dependency graph capacity exceeded", .{});
            };
        }
    }

    // ── 5b. Filter graph to requested steps (+ transitive deps) ─────────
    // If specific steps were requested, mark all unreachable steps as skipped
    // so the scheduler never runs them. If no steps were requested, default
    // to running only the "install" step (and its transitive deps).
    {
        // Determine the root set: requested steps, or "install" by default.
        var roots: [32]sig_build.Step_Handle = undefined;
        var roots_len: usize = 0;

        if (config.requested_steps.count > 0) {
            for (0..config.requested_steps.count) |requested_index| {
                const step_name = config.requested_steps.get(requested_index);
                if (ctx.steps.findByName(step_name)) |h| {
                    roots[roots_len] = h;
                    roots_len += 1;
                }
            }
        } else {
            // Default: run "install" if it exists, otherwise run all steps.
            if (ctx.steps.findByName("install")) |h| {
                roots[roots_len] = h;
                roots_len += 1;
            }
        }

        // If we have a root set, compute reachable steps via BFS and pre-skip the rest.
        if (roots_len > 0) {
            var reachable: containers.BoundedBitSet(sig_build.MAX_STEPS) = .{};
            var queue: containers.BoundedDeque(sig_build.Step_Handle, sig_build.MAX_STEPS) = .{};

            for (roots[0..roots_len]) |root| {
                reachable.set(root) catch {};
                queue.pushBack(root) catch {};
            }

            while (queue.popFront()) |node| {
                const node_idx: usize = node;
                // Walk transitive dependencies (edges in the graph).
                for (graph.adj[node_idx][0..graph.adj_counts[node_idx]]) |dep| {
                    if (!reachable.isSet(dep)) {
                        reachable.set(dep) catch {};
                        queue.pushBack(dep) catch {};
                    }
                }
            }

            // Pre-mark unreachable steps as skipped so the scheduler ignores them.
            for (0..ctx.steps.count) |i| {
                if (!reachable.isSet(i)) {
                    ctx.steps.entries[i].state = .skipped;
                }
            }
        }
    }

    // ── 6. Topological sort ─────────────────────────────────────────────
    var topo_buf: [sig_build.MAX_STEPS]sig_build.Step_Handle = undefined;
    _ = graph.topologicalSort(&topo_buf) catch {
        var cycle_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
        const cycle_path = graph.findCyclePath(&ctx.steps, &cycle_buf);
        sig_build.fatal(io, "dependency cycle detected: {s}", .{cycle_path});
    };

    // ── 7. Load cache ───────────────────────────────────────────────────
    var cache_file_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const cache_file_segs = [_][]const u8{ cache_dir, "cache.bin" };
    const cache_file_path = sig_fs.joinPath(&cache_file_buf, &cache_file_segs) catch {
        sig_build.fatal(io, "failed to construct cache file path", .{});
    };

    var cache: sig_build.Cache_Map = .{};
    cache.load(io, cache_file_path);

    // Wire cache pointer into Build_Context so step functions can perform
    // content-hash-based cache lookups and updates.
    ctx.cache = &cache;

    // Allocate the compile module's Content_Hash_Cache on the stack and wire it
    // into Build_Context for use by engineStepFn / engineCppStepFn.
    var compile_cache: compile.Content_Hash_Cache = .{};
    ctx.compile_cache = &compile_cache;

    if (config.verbose) {
        sig_build.printMsg(io, "cache loaded: {d} entries", .{cache.count});
    }

    // ── 8. Thread pool ──────────────────────────────────────────────────
    const thread_count: usize = if (config.thread_count > 0)
        @min(config.thread_count, sig_build.MAX_THREADS)
    else
        4;

    // Store thread count on Build_Context so engine step functions can access it.
    ctx.thread_count = thread_count;

    var pool: sig_build.Thread_Pool = .{};
    pool.build_ctx = &ctx;
    pool.compiler_path = runner_args.compiler_path[0..runner_args.compiler_path_len];
    pool.init(thread_count, io);
    defer pool.deinit();

    if (config.verbose) {
        sig_build.printMsg(io, "scheduling {d} steps with {d} threads...", .{ ctx.steps.count, thread_count });
    }

    // ── 8b. Memory budget of the steps that run at once ─────────────────
    // --maxrss, else SIG_BUILD_MAXRSS, else 3/4 of the memory available now.
    // Each step counts for its estimate: declared in build.sig, else the peak
    // measured the last time it ran (step_rss.bin in the cache directory),
    // else a default.
    var environment_buf: [64]u8 = undefined;
    var environment_budget: ?u64 = null;
    if (sig_process.getenv("SIG_BUILD_MAXRSS", &environment_buf) catch
        sig_build.fatal(io, "SIG_BUILD_MAXRSS is too long", .{})) |value|
    {
        if (value.len > 0) {
            environment_budget = sig_build.memory_budget.parseByteSize(value) orelse
                sig_build.fatal(io, "invalid SIG_BUILD_MAXRSS '{s}': expected bytes with an optional K, M, G or T suffix (0 = no limit)", .{value});
        }
    }
    const budget = sig_build.memory_budget.resolveBudget(config.max_rss, environment_budget, sig.os.availableMemoryBytes());

    var peaks_file_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const peaks_file_path = sig_fs.joinPath(&peaks_file_buf, &.{ cache_dir, sig_build.memory_budget.Peak_Store.FILE_NAME }) catch {
        sig_build.fatal(io, "failed to construct the step peak file path", .{});
    };
    var peaks: sig_build.memory_budget.Peak_Store = .{};
    peaks.load(io, peaks_file_path);
    if (config.verbose) {
        sig_build.printMsg(io, "step peaks loaded: {d} entries from {s}", .{ peaks.count, peaks_file_path });
    }

    var target_buf: [sig_build.PATH_BUF_SIZE]u8 = undefined;
    const target_name: []const u8 = if (ctx.target.arch_len > 0) (ctx.target.format(&target_buf) catch "") else "";

    // ── 9. Run scheduler ────────────────────────────────────────────────
    const sig_start_ns = sig_io.Clock.awake.now(io).nanoseconds;
    const summary = sig_build.runSchedulerBudgeted(&ctx.steps, &graph, &cache, &pool, io, .{
        .verbose = config.verbose,
        .keep_going = config.keep_going,
        .benchmark = config.benchmark,
        .budget = budget,
        .peaks = &peaks,
        .project_default = ctx.default_step_max_rss,
        .optimize = @tagName(ctx.optimize),
        .target = target_name,
        .cpu = sig_build.getOption([]const u8, &ctx.options, "cpu") orelse "",
    });
    const sig_end_ns = sig_io.Clock.awake.now(io).nanoseconds;
    const sig_elapsed_ns: u64 = @intCast(sig_end_ns - sig_start_ns);

    // ── 10. Save cache ──────────────────────────────────────────────────
    cache.save(io, cache_file_path) catch {
        const stderr = sig_io.File.stderr();
        stderr.writeStreamingAll(io, "warning: failed to save cache\n") catch {};
    };
    // The measured peaks are the next run's estimates, also when this run failed.
    if (summary.measured_steps > 0 and !peaks.save(io, peaks_file_path)) {
        const stderr = sig_io.File.stderr();
        stderr.writeStreamingAll(io, "warning: failed to save step peaks\n") catch {};
    }

    // ── 11. Print summary and exit ──────────────────────────────────────
    sig_build.printSummary(io, &summary, sig_elapsed_ns);

    if (config.benchmark) {
        sig_build.runBenchmark(io, sig_elapsed_ns, &summary);
    }

    if (config.self_test) {
        const self_path = if (config.self_test_runner_len > 0)
            config.self_test_runner[0..config.self_test_runner_len]
        else
            runner_args.runner_binary[0..runner_args.runner_binary_len];
        const compiler = if (config.self_test_compiler_len > 0)
            config.self_test_compiler[0..config.self_test_compiler_len]
        else
            runner_args.compiler_path[0..runner_args.compiler_path_len];

        const self_build_file = runner_args.build_file[0..runner_args.build_file_len];
        if (!sig_build.verifySelfHosting(io, self_path, compiler, &runner_args, self_build_file)) {
            sig_process.exit(1);
        }
    }

    if (summary.failed > 0) {
        sig_process.exit(1);
    }
}

// ── Helpers ─────────────────────────────────────────────────────────────────

/// Compute a 128-bit hash of build.sig source for cache keying.
/// Uses two XxHash64 instances with different seeds.
fn computeSourceHash(source: []const u8) [16]u8 {
    var h0 = sig.hash.XxHash64.init(0);
    var h1 = sig.hash.XxHash64.init(0x9e3779b97f4a7c15);
    h0.update(source);
    h1.update(source);
    const d0 = h0.final();
    const d1 = h1.final();
    var result: [16]u8 = undefined;
    @memcpy(result[0..8], sig_mem.asBytes(&d0));
    @memcpy(result[8..16], sig_mem.asBytes(&d1));
    return result;
}
