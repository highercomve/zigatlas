const std = @import("std");
const config = @import("src/config.zig");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "zigatlas",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    const test_step = b.step("test", "Run unit tests and the command-line fixtures");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    addFixtureTests(b, exe, test_step);

    // zigatlas maps itself: the CLI drives the pipeline, the renderers only
    // read the atlas, the checks and clone detection judge what scanning
    // collected, and the model and config sit underneath everything.
    _ = addAtlasRun(b, exe, .{
        .name = "zigatlas",
        .layers = &.{
            .{ .name = "cli", .paths = &.{"src/main.zig"}, .thin = true },
            .{ .name = "render", .paths = &.{"src/render.zig"} },
            .{ .name = "analysis", .paths = &.{ "src/checks.zig", "src/clones.zig" } },
            .{ .name = "scan", .paths = &.{ "src/scan.zig", "src/memory.zig", "src/walk.zig" } },
            .{ .name = "base", .paths = &.{ "src/config.zig", "src/model.zig" } },
        },
    });
}

/// Runs the built tool on `testdata/` the way a project would.
fn addFixtureTests(b: *std.Build, exe: *std.Build.Step.Compile, test_step: *std.Build.Step) void {
    // `--root .` must still see the layers and resolve imports: the fixture's
    // forbidden import fails `--check`, and the log names it.
    const dot_root = b.addRunArtifact(exe);
    dot_root.setCwd(b.path("testdata/layered"));
    dot_root.addArgs(&.{ "--root", ".", "--layer", "fs=src/fs", "--layer", "net=src/net", "--forbid", "fs:net", "--check", "--out" });
    _ = dot_root.addOutputDirectoryArg("atlas");
    dot_root.expectExitCode(1);
    dot_root.addCheck(.{ .expect_stderr_match = "src/fs/share.zig:1: error: forbidden_import" });
    test_step.dependOn(&dot_root.step);

    // Each memory finding reaches the `--check warn` log; `@atlas allow` mutes one.
    const leaky = b.addRunArtifact(exe);
    leaky.setCwd(b.path("testdata/memory"));
    leaky.addArgs(&.{ "--check", "warn", "--out" });
    _ = leaky.addOutputDirectoryArg("atlas");
    leaky.expectExitCode(1);
    for ([_][]const u8{
        "src/leaky.zig:6: warn: missing_errdefer",
        "src/leaky.zig:14: warn: returns_freed",
        "src/leaky.zig:19: warn: returns_stack_memory",
        "zigatlas: 3 findings at warn or above",
    }) |line| leaky.addCheck(.{ .expect_stderr_match = line });
    test_step.dependOn(&leaky.step);

    // A root that doesn't exist is an error, not an empty, passing atlas.
    const missing = b.addRunArtifact(exe);
    missing.setCwd(b.path("testdata/layered"));
    missing.addArgs(&.{ "--root", "nosuch", "--check", "--out" });
    _ = missing.addOutputDirectoryArg("atlas");
    missing.expectExitCode(2);
    missing.addCheck(.{ .expect_stderr_match = "cannot open root nosuch" });
    test_step.dependOn(&missing.step);

    // Regression fixtures from the whole-project review, under
    // testdata/cases/. Each run checks the exit code and a key line.
    addCaseRun(b, exe, test_step, "elseif", &.{ "--root", "src", "--check" }, 0, null, "1 files, 1 functions");
    addCaseRun(b, exe, test_step, "deep65", &.{ "--root", "src" }, 0, null, "1 files, 1 functions");
    addCaseRun(b, exe, test_step, "utf", &.{ "--root", "src" }, 0, null, "1 files, 1 functions");
    addCaseRun(b, exe, test_step, "frag_adj", &.{ "--root", "src", "--min-clone-tokens", "20", "--check", "info" }, 1, "duplicate_fragment: 39 tokens", null);
    addCaseRun(b, exe, test_step, "frag_triple", &.{ "--root", "src", "--min-clone-tokens", "20", "--check", "warn" }, 1, "duplicate_fragment: 93 tokens", null);
    addCaseRun(b, exe, test_step, "merge_inflate2", &.{ "--root", "src", "--min-clone-tokens", "20", "--check", "warn" }, 1, "duplicate_fragment: 50 tokens (~1 lines) repeated in 4 places", null);
    addCaseRun(b, exe, test_step, "dup2", &.{ "--root", "src", "--min-clone-tokens", "20", "--check", "warn" }, 1, "duplicate_fragment: 57 tokens", null);
    addCaseRun(b, exe, test_step, "clone_methods", &.{ "--root", "src", "--min-fn-tokens", "10", "--check", "warn" }, 0, null, null);
    addCaseRun(b, exe, test_step, "thick2", &.{ "--root", "src", "--layer", "cli=src/cli", "--thin", "cli", "--layer", "core=src/core", "--thin-max-complexity", "3", "--check", "warn" }, 1, "thick_frontend", null);
    addCaseRun(b, exe, test_step, "thick3", &.{ "--root", "src", "--layer", "cli=src/cli", "--thin", "cli", "--layer", "core=src/core", "--layer", "base=src/base", "--thin-max-complexity", "3", "--check", "warn" }, 1, "thick_frontend", null);
    addCaseRun(b, exe, test_step, "thickfield", &.{ "--root", "src", "--layer", "cli=src/cli", "--thin", "cli", "--layer", "core=src/core", "--layer", "base=src/util.zig", "--thin-max-complexity", "3", "--check", "warn" }, 0, null, null);
    addCaseRun(b, exe, test_step, "reflect_type2", &.{ "--root", "src", "--check", "info" }, 1, "Commands.never is public", null);
    addCaseRun(b, exe, test_step, "reflect_field2", &.{ "--root", "src", "--check", "info" }, 1, "Config.never is public", null);
    addCaseRun(b, exe, test_step, "reflect_bare", &.{ "--root", "src", "--check", "info" }, 0, null, null);
    addCaseRun(b, exe, test_step, "usage_decl", &.{ "--root", "src", "--check", "info" }, 1, "checksum is public", null);
    addCaseRun(b, exe, test_step, "excl", &.{ "--root", "src", "--exclude", "src/gen", "--check", "info" }, 0, null, null);
    addCaseRun(b, exe, test_step, "excl", &.{ "--root", "src/gen/g.zig", "--exclude", "src/gen/g.zig", "--root", "src/core", "--check", "info" }, 0, null, null);
    addCaseRun(b, exe, test_step, "hdr", &.{ "--root", "src", "--layer", "top=src/a", "--layer", "low=src/b", "--check" }, 1, "layer_violation", null);
    addCaseRun(b, exe, test_step, "dirloop", &.{ "--root", "src", "--layer", "app=src/app", "--layer", "net=src/net", "--check", "warn" }, 1, "stay in the same one", null);
    addCaseRun(b, exe, test_step, "dirloop_nolayer", &.{ "--root", "src", "--check", "warn" }, 1, "break the loop", null);
    addCaseRun(b, exe, test_step, "modscope", &.{
        "--root",         "src",
        "--module",       "backend=src/impl_a/root.zig",
        "--module-scope", "src/server.zig",
        "--module",       "backend=src/impl_b/root.zig",
        "--module-scope", "src/tool.zig",
        "--check",
    }, 0, null, null);
    addCaseRun(b, exe, test_step, "modscope", &.{ "--root", "src", "--check" }, 1, "unresolved_import", null);
    addCaseRun(b, exe, test_step, "modat", &.{ "--root", "src", "--root", "v@2/root.zig", "--module", "lib=v@2/root.zig", "--check" }, 0, null, null);
    addCaseRun(b, exe, test_step, "enum", &.{ "--root", "src", "--check" }, 0, null, "1 files, 0 functions");
    addCaseRun(b, exe, test_step, "alias9", &.{ "--root", "src", "--check" }, 0, null, "2 functions");
    addCaseRun(b, exe, test_step, "gen", &.{ "--root", "src", "--check" }, 0, null, "3 functions");
    addCaseRun(b, exe, test_step, "deps3", &.{ "--root", "src", "--check" }, 0, null, "5 files");
    addCaseRun(b, exe, test_step, "forbid_dot", &.{ "--root", ".", "--layer", "ui=src/ui", "--layer", "core=src/core", "--forbid", "uii:core", "--check" }, 2, "names neither a layer nor a path", null);
    addCaseRun(b, exe, test_step, "relpath", &.{ "--root", "src/../src/", "--layer", "ui=./src/ui", "--layer", "core=src/core", "--check" }, 1, "layer_violation", null);
    addCaseRun(b, exe, test_step, "rel2/sub", &.{ "--root", "src/core", "--root", "../sub/src/ui", "--layer", "ui=../sub/src/ui", "--layer", "core=../sub/src/core", "--check" }, 1, "layer_violation", null);
    addCaseRun(b, exe, test_step, "merge_gap2", &.{ "--root", "src", "--min-clone-tokens", "20", "--check", "warn" }, 0, null, null);
    addCaseRun(b, exe, test_step, "reflect_field", &.{ "--root", "src", "--check", "info" }, 0, null, null);
    addCaseRun(b, exe, test_step, "reflect_field3", &.{ "--root", "src", "--check", "info" }, 1, "unused_pub", null);
    addCaseRun(b, exe, test_step, "extmod", &.{ "--root", "src", "--check" }, 1, "unresolved_import", null);
    addCaseRun(b, exe, test_step, "extmod", &.{ "--root", "src", "--external-module", "oriel", "--check" }, 0, null, null);
}

fn addCaseRun(
    b: *std.Build,
    exe: *std.Build.Step.Compile,
    test_step: *std.Build.Step,
    case: []const u8,
    args: []const []const u8,
    exit_code: u8,
    stderr_match: ?[]const u8,
    stdout_match: ?[]const u8,
) void {
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path(b.fmt("testdata/cases/{s}", .{case})));
    run.addArgs(args);
    run.addArgs(&.{"--out"});
    _ = run.addOutputDirectoryArg("atlas");
    run.expectExitCode(exit_code);
    if (stderr_match) |m| run.addCheck(.{ .expect_stderr_match = m });
    if (stdout_match) |m| run.addCheck(.{ .expect_stdout_match = m });
    test_step.dependOn(&run.step);
}

/// A layer of the architecture. Give layers top (front ends) to bottom
/// (foundations): a layer may import itself and the layers below it.
pub const Layer = config.Layer;

/// Imports that must not happen even though the layer order allows them,
/// e.g. a layer skipping the one below it.
pub const Rule = config.Rule;

/// `@import("name")` resolving to a project file that the build graph
/// doesn't show (see `addAtlasStep`).
pub const Module = config.Module;

const defaults: config.Config = .{};

pub const Options = struct {
    /// Project name for the report; defaults to the build root's directory name.
    name: ?[]const u8 = null,
    step_name: []const u8 = "atlas",
    step_description: []const u8 = "Map the code (imports, API, calls) and report duplication and architecture problems",
    roots: []const []const u8 = &.{"src"},
    /// Where else to look for uses of names (tests, tools); default: the
    /// whole build root.
    usage_roots: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},
    layers: []const Layer = &.{},
    forbid: []const Rule = &.{},
    /// Extra `@import` names, on top of the ones found in the build graph.
    modules: []const Module = &.{},
    /// Extra external `@import` names (dependencies), on top of the ones
    /// found in the build graph.
    external_modules: []const []const u8 = &.{},
    /// Names of allocators that are arenas though their name doesn't say so
    /// (`tmp`, `scratch`): memory from them needs no `errdefer`.
    arenas: []const []const u8 = &.{},
    /// Output directory under the install prefix (zig-out by default).
    output: []const u8 = "atlas",
    min_clone_tokens: u32 = defaults.min_clone_tokens,
    min_fn_tokens: u32 = defaults.min_fn_tokens,
    max_fn_lines: u32 = defaults.max_fn_lines,
    max_complexity: u32 = defaults.max_complexity,
    max_params: u32 = defaults.max_params,
    max_file_lines: u32 = defaults.max_file_lines,
    thin_max_complexity: u32 = defaults.thin_max_complexity,
};

/// Adds `zig build atlas` (or `options.step_name`) to a project that depends
/// on zigatlas. Extra arguments go to the tool: `zig build atlas -- --check`
/// fails the build when error findings (layer breaks, forbidden imports) exist.
///
/// Call it at the end of `build()`: `@import` names are read from the modules
/// and compile steps defined so far.
pub fn addAtlasStep(b: *std.Build, options: Options) *std.Build.Step {
    return addAtlasStepFrom(b, b.dependencyFromBuildZig(@This(), .{ .optimize = .ReleaseSafe }), options);
}

/// `addAtlasStep` for a package that offers the step to its own users: `b` is
/// the user's build, which doesn't know zigatlas, and `zigatlas` the
/// dependency as the package in between resolved it, with `.optimize =
/// .ReleaseSafe` (without it the tool is a slow Debug build).
pub fn addAtlasStepFrom(b: *std.Build, zigatlas: *std.Build.Dependency, options: Options) *std.Build.Step {
    return addAtlasRun(b, zigatlas.artifact("zigatlas"), options);
}

fn addAtlasRun(b: *std.Build, exe: *std.Build.Step.Compile, options: Options) *std.Build.Step {
    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    // Inputs are whole source trees the build system does not track.
    run.has_side_effects = true;

    run.addArgs(&.{ "--name", options.name orelse buildRootName(b) });
    for (options.roots) |r| run.addArgs(&.{ "--root", r });
    for (options.usage_roots) |r| run.addArgs(&.{ "--usage-root", r });
    for (options.exclude) |e| run.addArgs(&.{ "--exclude", e });
    for (options.layers) |layer| {
        run.addArgs(&.{ "--layer", b.fmt("{s}={s}", .{ layer.name, joinPaths(b, layer.paths) }) });
        if (layer.thin) run.addArgs(&.{ "--thin", layer.name });
    }
    for (options.forbid) |r| run.addArgs(&.{ "--forbid", b.fmt("{s}:{s}:{s}", .{ r.from, r.to, r.reason }) });
    for (options.modules) |m| addModuleArg(b, run, m.name, m.path, m.scope);
    for (options.external_modules) |name| addExternalModuleArg(run, name);
    addModuleArgs(b, run);
    for (options.arenas) |name| run.addArgs(&.{ "--arena", name });

    const numbers = [_]struct { []const u8, u32 }{
        .{ "--min-clone-tokens", options.min_clone_tokens },
        .{ "--min-fn-tokens", options.min_fn_tokens },
        .{ "--max-fn-lines", options.max_fn_lines },
        .{ "--max-complexity", options.max_complexity },
        .{ "--max-params", options.max_params },
        .{ "--max-file-lines", options.max_file_lines },
        .{ "--thin-max-complexity", options.thin_max_complexity },
    };
    for (numbers) |n| run.addArgs(&.{ n[0], b.fmt("{d}", .{n[1]}) });
    if (comptime @hasDecl(std.Build.Step.Run, "addPassthruArgs")) {
        run.addPassthruArgs();
    } else if (b.args) |args| run.addArgs(args);

    const step = b.step(options.step_name, options.step_description);
    if (comptime @hasDecl(std.Build, "getInstallPath")) {
        run.addArgs(&.{ "--out", b.getInstallPath(.prefix, options.output) });
        step.dependOn(&run.step);
    } else {
        // 0.17+: install paths resolve in the make phase, so the tool writes
        // to a generated directory that is installed under the prefix.
        run.addArgs(&.{"--out"});
        const out_dir = run.addOutputDirectoryArg2(options.output, .{});
        const install = b.addInstallDirectory(.{
            .source_dir = out_dir,
            .install_dir = .prefix,
            .install_subdir = options.output,
        });
        step.dependOn(&install.step);
    }
    return step;
}

/// Passes every `@import` name this build wires to one of its own files, the
/// way the compiler resolves it: public modules (`b.addModule`) by their
/// registered name everywhere, and each module's imports (`addImport`, also
/// on `createModule` modules and compile steps) by their import name inside
/// the importing module's directory.
fn addModuleArgs(b: *std.Build, run: *std.Build.Step.Run) void {
    if (comptime @hasField(std.Build, "modules")) {
        addModuleArgsFrom(b, run, &b.modules, &b.top_level_steps);
    } else {
        addModuleArgsFrom(b, run, &b.package.modules, &b.package.top_level_steps);
    }
    addDependencyModuleArgs(b, run);
}

/// Dependency packages (Oriel, zigward, ...) expose modules such as
/// `oriel_app` that scanned files import but that never enter the root
/// package's import table. They are external to this build by definition.
fn addDependencyModuleArgs(b: *std.Build, run: *std.Build.Step.Run) void {
    const graph = b.graph;
    if (comptime @hasField(@TypeOf(graph.*), "package_instances")) {
        for (graph.package_instances.values()) |dep| addDependencyModules(run, dep);
    } else if (comptime @hasField(@TypeOf(graph.*), "dependency_cache")) {
        if (comptime @hasDecl(@TypeOf(graph.dependency_cache), "values")) {
            for (graph.dependency_cache.values()) |dep| addDependencyModules(run, dep);
        } else {
            var it = graph.dependency_cache.valueIterator();
            while (it.next()) |dep| addDependencyModules(run, dep.*);
        }
    }
}

fn addDependencyModules(run: *std.Build.Step.Run, dep: *std.Build.Dependency) void {
    const modules = if (comptime @hasField(std.Build.Dependency, "builder"))
        dep.builder.modules
    else
        dep.package.modules;
    for (modules.keys()) |name| addExternalModuleArg(run, name);
}

fn addModuleArgsFrom(b: *std.Build, run: *std.Build.Step.Run, modules: anytype, top_level_steps: anytype) void {
    for (modules.keys(), modules.values()) |name, module| {
        if (ownPath(b, module)) |path| addModuleArg(b, run, name, path, "") else addExternalModuleArg(run, name);
    }

    var seen: std.AutoHashMapUnmanaged(*std.Build.Module, void) = .empty;
    var queue: std.ArrayList(*std.Build.Module) = .empty;
    for (modules.values()) |m| enqueue(b, &seen, &queue, m);
    var steps: std.AutoHashMapUnmanaged(*std.Build.Step, void) = .empty;
    for (top_level_steps.values()) |tls| collectCompileModules(b, &tls.step, &steps, &seen, &queue);

    var i: usize = 0;
    while (i < queue.items.len) : (i += 1) {
        const module = queue.items[i];
        // Scope an imported module first to the importing module's root file
        // (so two modules sharing a directory don't clash) and also to that
        // file's directory (for the rest of the module's files).
        const root = ownPath(b, module) orelse continue;
        const dir = std.fs.path.dirname(root) orelse ".";
        for (module.import_table.keys(), module.import_table.values()) |name, imported| {
            if (ownPath(b, imported)) |path| {
                addModuleArg(b, run, name, path, root);
                if (!std.mem.eql(u8, dir, root)) addModuleArg(b, run, name, path, dir);
            } else addExternalModuleArg(run, name);
            enqueue(b, &seen, &queue, imported);
        }
    }
}

fn collectCompileModules(
    b: *std.Build,
    step: *std.Build.Step,
    steps: *std.AutoHashMapUnmanaged(*std.Build.Step, void),
    seen: *std.AutoHashMapUnmanaged(*std.Build.Module, void),
    queue: *std.ArrayList(*std.Build.Module),
) void {
    const gop = steps.getOrPut(b.allocator, step) catch @panic("OOM");
    if (gop.found_existing) return;
    if (step.cast(std.Build.Step.Compile)) |compile| enqueue(b, seen, queue, compile.root_module);
    for (step.dependencies.items) |dep| collectCompileModules(b, dep, steps, seen, queue);
}

fn enqueue(b: *std.Build, seen: *std.AutoHashMapUnmanaged(*std.Build.Module, void), queue: *std.ArrayList(*std.Build.Module), m: *std.Build.Module) void {
    const gop = seen.getOrPut(b.allocator, m) catch @panic("OOM");
    if (!gop.found_existing) queue.append(b.allocator, m) catch @panic("OOM");
}

/// The module's root file, when it is a source file of this build.
fn ownPath(b: *std.Build, m: *std.Build.Module) ?[]const u8 {
    const root = m.root_source_file orelse return null;
    return switch (root) {
        .src_path => |p| if (p.owner == b) p.sub_path else null,
        else => null,
    };
}

fn addModuleArg(b: *std.Build, run: *std.Build.Step.Run, name: []const u8, path: []const u8, scope: []const u8) void {
    run.addArgs(&.{ "--module", b.fmt("{s}={s}", .{ name, path }) });
    if (scope.len > 0) run.addArgs(&.{ "--module-scope", scope });
}

fn addExternalModuleArg(run: *std.Build.Step.Run, name: []const u8) void {
    run.addArgs(&.{ "--external-module", name });
}

/// Directory name of the build root, across Zig's Build API versions.
fn buildRootName(b: *std.Build) []const u8 {
    if (comptime @hasField(std.Build, "build_root")) {
        return std.fs.path.basename(b.build_root.path orelse ".");
    } else if (comptime @hasField(std.Build, "root")) {
        return std.fs.path.basename(b.root.sub_path);
    } else {
        return std.fs.path.basename(b.root().sub_path);
    }
}

fn joinPaths(b: *std.Build, paths: []const []const u8) []const u8 {
    return std.mem.join(b.allocator, ",", paths) catch @panic("OOM");
}
