const std = @import("std");
const clibs = @import("build/clibs.zig");

fn hasPath(b: *std.Build, sub_path: []const u8) bool {
    b.root.access(b.graph.io, sub_path, .{}) catch return false;
    return true;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const enable_vi = b.option(bool, "vi", "Export the experimental Vi editor surface (default false)") orelse false;
    const enable_syntect = b.option(bool, "syntect", "Export the experimental syntax-highlighting surface (default false)") orelse false;
    const system_libs = b.option(
        bool,
        "system-libs",
        "Load the host's HarfBuzz/FreeType shared libraries at runtime instead of bundling them (default false)",
    ) orelse false;
    const color_bitmaps = b.option(
        bool,
        "color-bitmaps",
        "Bundle zlib + libpng so CBDT/sbix color emoji render (default true; ignored with -Dsystem-libs)",
    ) orelse true;

    const bench_optimize = b.option(
        std.lang.Optimize,
        "bench-optimize",
        "Optimize mode for benchmark artifacts (default: ReleaseFast)",
    ) orelse .fast;

    const feature_opts = b.addOptions();
    feature_opts.addOption(bool, "vi", enable_vi);
    feature_opts.addOption(bool, "syntect", enable_syntect);
    const build_options = feature_opts.createModule();

    const link_opts = b.addOptions();
    link_opts.addOption(bool, "bundled", !system_libs);
    const link_options = link_opts.createModule();

    // The C libraries are compiled once (always optimized, see build/clibs.zig)
    // and shared by the library, examples, tests, and benches. `null` while lazy
    // source packages are still being fetched; Zig then re-runs `build`.
    const libs: ?clibs.Libs = if (system_libs) null else clibs.build(b, .{
        .target = target,
        .optimize = optimize,
        .color_bitmaps = color_bitmaps,
    });
    const graph: Graph = .{
        .target = target,
        .build_options = build_options,
        .link_options = link_options,
        .libs = libs,
    };
    const mod = graph.create(b, optimize, true);
    if (!system_libs and libs == null) return;

    // -----------------------------------------------------------------------
    // Examples (`examples/` lives on both `main` and `dev`)
    // -----------------------------------------------------------------------
    const examples = [_]struct {
        name: []const u8,
        run_step: []const u8,
        src: []const u8,
        desc: []const u8,
    }{
        .{
            .name = "cozmic",
            .run_step = "run",
            .src = "examples/basic_layout.zig",
            .desc = "Run the basic layout & measurement example",
        },
        .{
            .name = "example-rich-text",
            .run_step = "run-rich-text",
            .src = "examples/rich_text_decorations.zig",
            .desc = "Run the rich-text styling & decorations example",
        },
        .{
            .name = "example-editor",
            .run_step = "run-editor",
            .src = "examples/editor_workflow.zig",
            .desc = "Run the interactive Editor + History workflow example",
        },
        .{
            .name = "example-raster",
            .run_step = "run-raster",
            .src = "examples/raster_ppm.zig",
            .desc = "Run the FreeType + SwashCache glyph rasterization example",
        },
    };

    const examples_step = b.step("examples", "Build all cozmic example executables");
    var example_modules: [examples.len]*std.Build.Module = undefined;
    for (examples, 0..) |ex, i| {
        const ex_mod = b.createModule(.{
            .root_source_file = b.path(ex.src),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "cozmic", .module = mod }},
        });
        example_modules[i] = ex_mod;
        const exe = b.addExecutable(.{
            .name = ex.name,
            .root_module = ex_mod,
        });
        const install_ex = b.addInstallArtifact(exe, .{});
        examples_step.dependOn(&install_ex.step);
        if (i == 0) b.getInstallStep().dependOn(&install_ex.step);

        const run_cmd = b.addRunArtifact(exe);
        run_cmd.step.dependOn(&install_ex.step);
        run_cmd.addPassthruArgs();
        b.step(ex.run_step, ex.desc).dependOn(&run_cmd.step);
    }

    // -----------------------------------------------------------------------
    // Tests (`tests/all.zig` exists on `dev`; `src/` unit tests always run)
    // -----------------------------------------------------------------------
    const has_tests = hasPath(b, "tests/all.zig");
    const has_tools = hasPath(b, "tools/gen_dyn_bindings.py");
    const has_benches = hasPath(b, "benches/matched.zig");

    const test_step = b.step("test", "Run tests");
    {
        const run_core = b.addRunArtifact(b.addTest(.{ .root_module = mod }));
        run_core.setCwd(b.path("."));
        test_step.dependOn(&run_core.step);
    }
    if (has_tests) {
        const suite_mod = b.createModule(.{
            .root_source_file = b.path("tests/all.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "cozmic", .module = mod }},
        });
        const run_suite = b.addRunArtifact(b.addTest(.{ .root_module = suite_mod }));
        run_suite.setCwd(b.path("."));
        test_step.dependOn(&run_suite.step);
    }

    // Drift gate for generated runtime bindings used by `-Dsystem-libs`.
    if (has_tools) {
        const check_bindings = b.step("check-bindings", "Verify generated dynamic bindings are up to date");
        for ([_]struct {
            bindings: []const u8,
            generated: []const u8,
            exclude_prefix: ?[]const u8 = null,
        }{
            .{
                .bindings = "src/harfbuzz/c_bindings.zig",
                .generated = "src/harfbuzz/c_bindings_dyn.zig",
                .exclude_prefix = "hb_ft_",
            },
            .{
                .bindings = "src/freetype/c_bindings.zig",
                .generated = "src/freetype/c_bindings_dyn.zig",
            },
        }) |entry| {
            const check = b.addSystemCommand(&.{ "python3", "tools/gen_dyn_bindings.py", "--check", "--bindings" });
            check.has_side_effects = true;
            check.addFileArg2(b.path(entry.bindings), .{});
            check.addArg("--scan");
            check.addDirectoryArg2(b.path("src"), .{});
            if (has_benches) check.addDirectoryArg2(b.path("benches"), .{});
            if (has_tests) check.addDirectoryArg2(b.path("tests"), .{});
            check.addArg("--out");
            check.addFileArg2(b.path(entry.generated), .{});
            if (entry.exclude_prefix) |prefix| check.addArgs(&.{ "--exclude-prefix", prefix });
            check_bindings.dependOn(&check.step);
        }
        test_step.dependOn(check_bindings);
    }

    // -----------------------------------------------------------------------
    // Benchmarks (present on `dev`; omitted on `main` and for package consumers)
    // -----------------------------------------------------------------------
    if (has_benches) {
        const bench_core = graph.create(b, bench_optimize, false);

        const matched_exe = b.addExecutable(.{
            .name = "bench-matched",
            .root_module = b.createModule(.{
                .root_source_file = b.path("benches/matched.zig"),
                .target = target,
                .optimize = bench_optimize,
                .imports = &.{.{ .name = "cozmic", .module = bench_core }},
            }),
        });
        const matched_run = b.addRunArtifact(matched_exe);
        matched_run.setCwd(b.path("."));
        b.step("bench-matched", "Run the workloads matched by benches/upstream/matched_probe.rs")
            .dependOn(&matched_run.step);

        const memory_exe = b.addExecutable(.{
            .name = "bench-memory",
            .root_module = b.createModule(.{
                .root_source_file = b.path("benches/memory.zig"),
                .target = target,
                .optimize = bench_optimize,
                .imports = &.{.{ .name = "cozmic", .module = bench_core }},
            }),
        });
        const memory_run = b.addRunArtifact(memory_exe);
        memory_run.setCwd(b.path("."));
        b.step("bench-memory", "Report cozmic heap usage per phase of the matched workload")
            .dependOn(&memory_run.step);

        const extras_exe = b.addExecutable(.{
            .name = "bench-extras",
            .root_module = b.createModule(.{
                .root_source_file = b.path("benches/extras.zig"),
                .target = target,
                .optimize = bench_optimize,
                .imports = &.{.{ .name = "cozmic", .module = bench_core }},
            }),
        });
        const extras_run = b.addRunArtifact(extras_exe);
        extras_run.setCwd(b.path("."));
        b.step("bench-extras", "Time features upstream cosmic-text has no counterpart for")
            .dependOn(&extras_run.step);

        // `zig build bench -- [--format json] [--quick] [--iter N] [--warmup N]`
        const bench_step = b.step("bench", "Run benchmarks (-- --quick for a fast harness smoke run)");
        var prev_bench: ?*std.Build.Step = null;
        for ([_]struct { name: []const u8, src: []const u8 }{
            .{ .name = "bench-layout", .src = "benches/layout.zig" },
            .{ .name = "bench-shaping", .src = "benches/shaping.zig" },
            .{ .name = "bench-decoration-toggle", .src = "benches/decoration_toggle.zig" },
        }) |bench| {
            const bench_exe = b.addExecutable(.{
                .name = bench.name,
                .root_module = b.createModule(.{
                    .root_source_file = b.path(bench.src),
                    .target = target,
                    .optimize = bench_optimize,
                    .imports = &.{
                        .{ .name = "cozmic", .module = bench_core },
                        .{ .name = "build_options", .module = build_options },
                    },
                }),
            });
            const bench_run = b.addRunArtifact(bench_exe);
            bench_run.addPassthruArgs();
            bench_run.setCwd(b.path("."));
            // One at a time: parallel runs interleave JSON lines and contend for CPU.
            if (prev_bench) |prev| bench_run.step.dependOn(prev);
            bench_step.dependOn(&bench_run.step);
            prev_bench = &bench_run.step;
        }

        if (hasPath(b, "tools/bench_compare.py")) {
            const compare = b.addSystemCommand(&.{ "python3", "tools/bench_compare.py", "--zig-bin", b.graph.zig_exe });
            compare.addPassthruArgs();
            b.step("bench-compare", "Run cozmic + cosmic-text benches, join as table").dependOn(&compare.step);
        }
    }
}

/// Everything needed to instantiate the cozmic module graph at some optimize
/// mode. The main graph is exposed to dependents; the bench graph is a private
/// second instance at `-Dbench-optimize`.
const Graph = struct {
    target: std.Build.ResolvedTarget,
    build_options: *std.Build.Module,
    link_options: *std.Build.Module,
    libs: ?clibs.Libs,

    /// Returns the core (`src/root.zig`) module. With `expose` the modules are
    /// registered as package modules (`cozmic`, plus `dynload`/`freetype`/
    /// `harfbuzz`, kept importable by dependents).
    fn create(g: Graph, b: *std.Build, optimize: std.lang.Optimize, expose: bool) *std.Build.Module {
        const ezi = b.dependency("ezi_code", .{ .target = g.target, .optimize = optimize });

        // Runtime loader for `-Dsystem-libs`; also owns the process-wide lock
        // that serializes lazy font-file reads between shaping and raster.
        const dynload_mod = module(b, expose, "dynload", .{
            .root_source_file = b.path("src/dynload.zig"),
            .target = g.target,
            .optimize = optimize,
            .link_libc = true,
        });

        // Vendored binding modules. `c.zig` re-exports the static `extern`
        // declarations when bundled, or the generated function-pointer
        // bindings when loading system libraries.
        const freetype_mod = module(b, expose, "freetype", .{
            .root_source_file = b.path("src/freetype/main.zig"),
            .target = g.target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "dynload", .module = dynload_mod },
                .{ .name = "link_options", .module = g.link_options },
            },
        });
        const harfbuzz_mod = module(b, expose, "harfbuzz", .{
            .root_source_file = b.path("src/harfbuzz/main.zig"),
            .target = g.target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "freetype", .module = freetype_mod },
                .{ .name = "dynload", .module = dynload_mod },
                .{ .name = "link_options", .module = g.link_options },
            },
        });
        if (g.libs) |libs| {
            freetype_mod.linkLibrary(libs.freetype);
            harfbuzz_mod.linkLibrary(libs.harfbuzz);
        }

        // Consumers can only reach what `src/root.zig` re-exports.
        return module(b, expose, "cozmic", .{
            .root_source_file = b.path("src/root.zig"),
            .target = g.target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "build_options", .module = g.build_options },
                // Full UCD tables/algorithms; only `src/unicode.zig` imports it.
                .{ .name = "ezi_unicode", .module = ezi.module("unicode") },
                .{ .name = "harfbuzz", .module = harfbuzz_mod },
                .{ .name = "freetype", .module = freetype_mod },
                .{ .name = "dynload", .module = dynload_mod },
                .{ .name = "link_options", .module = g.link_options },
            },
        });
    }

    fn module(b: *std.Build, expose: bool, name: []const u8, opts: std.Build.Module.CreateOptions) *std.Build.Module {
        return if (expose) b.addModule(name, opts) else b.createModule(opts);
    }
};
