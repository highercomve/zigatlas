//! zigatlas: maps a Zig code base (files, imports, types, functions, calls)
//! and points at duplication and architecture problems, in forms an LLM agent
//! or a reviewer can read quickly. Run it through `zig build atlas`.
//!
//! This file only runs the stages: read the arguments, find the files, scan,
//! judge, write. Exit codes: 0 done, 1 `--check` failed, 2 bad usage or
//! nothing to scan.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const config = @import("config.zig");
const scan = @import("scan.zig");
const memory = @import("memory.zig");
const clones = @import("clones.zig");
const checks = @import("checks.zig");
const render = @import("render.zig");

/// Directories never scanned: build output, caches, vendored packages.
const skip_dirs = [_][]const u8{ "zig-out", "zig-cache", "zig-pkg", "node_modules", "build" };
/// Extra directories skipped when looking for uses of names under the default
/// usage root, so fixtures and vendored code don't hide unused API.
const usage_skip_dirs = [_][]const u8{ "testdata", "vendor", "third_party", "deps" };
/// Largest source file read.
const max_file_bytes = 64 << 20;
/// Failing findings printed by `--check`.
const max_check_lines = 50;

pub fn main(init: std.process.Init) !void {
    // One short run: everything lives until exit.
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    for (args[1..]) |a| {
        if (std.mem.eql(u8, a, "--help") or std.mem.eql(u8, a, "-h")) {
            try Io.File.stdout().writeStreamingAll(io, config.usage);
            return;
        }
    }
    const cwd = try std.process.currentPathAlloc(io, arena);
    const cfg = config.parse(arena, args[1..], cwd) catch std.process.exit(2);

    const atlas = try buildAtlas(arena, io, &cfg);
    const clean_cfg = try config.sanitized(arena, &cfg);
    const clean_atlas = try model.sanitizeAtlas(arena, atlas);
    try writeOutputs(arena, io, &clean_cfg, clean_atlas);

    const counts = model.countBySeverity(clean_atlas.findings);
    try Io.File.stdout().writeStreamingAll(io, try std.fmt.allocPrint(arena, "zigatlas: {d} files, {d} functions; {d} errors, {d} warnings, {d} notes → {s}/ATLAS.md\n", .{
        clean_atlas.stats.files, clean_atlas.stats.functions, counts[2], counts[1], counts[0], clean_cfg.out_dir,
    }));
    if (clean_cfg.check) |level| {
        if (!passesCheck(clean_atlas.findings, level)) std.process.exit(1);
    }
}

/// Finds the files, scans them, and runs every check.
fn buildAtlas(arena: Allocator, io: Io, cfg: *const config.Config) !model.Atlas {
    const paths = try collectFiles(arena, io, cfg, cfg.roots, true, true);
    if (paths.len == 0) fatal("no .zig files under the roots", "");

    var b = scan.Builder.init(arena, cfg);
    var scanned: std.StringHashMapUnmanaged(void) = .empty;
    for (paths) |path| {
        try scanned.put(arena, path, {});
        const source = Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(max_file_bytes), .of(u8), 0) catch |err| {
            try b.addUnreadable(path, err);
            continue;
        };
        try b.addFile(path, source);
    }
    // Uses of names in tests and tools count, so their callees aren't "unused".
    for (try collectFiles(arena, io, cfg, cfg.usage_roots, false, false)) |path| {
        if (scanned.contains(path)) continue;
        const source = Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(max_file_bytes), .of(u8), 0) catch |err| {
            std.debug.print("zigatlas: warning: cannot read {s}: {t}; skipping\n", .{ path, err });
            continue;
        };
        try b.countUsage(source);
    }

    try b.resolveCalls();
    try checks.run(arena, cfg, b.files.items, b.functions.items, b.containers.items, &b.names, &b.findings);
    try checks.memoryLeads(arena, b.memory_leads.items, &b.findings);
    try clones.detect(arena, cfg, b.bodies.items, b.functions.items, &b.findings);
    checks.sortFindings(b.findings.items);

    return .{
        .layers = cfg.layers,
        .files = b.files.items,
        .functions = b.functions.items,
        .containers = b.containers.items,
        .findings = b.findings.items,
        .stats = .compute(b.files.items, b.functions.items, b.containers.items),
    };
}

fn writeOutputs(arena: Allocator, io: Io, cfg: *const config.Config, atlas: model.Atlas) !void {
    var out_dir = try Io.Dir.cwd().createDirPathOpen(io, cfg.out_dir, .{});
    defer out_dir.close(io);
    const outputs = [_]struct { name: []const u8, data: []const u8 }{
        .{ .name = "ATLAS.md", .data = try render.overview(arena, cfg, atlas) },
        .{ .name = "api.md", .data = try render.api(arena, cfg, atlas) },
        .{ .name = "atlas.json", .data = try render.json(arena, atlas) },
        .{ .name = "deps.mmd", .data = try render.mermaid(arena, cfg, atlas) },
        .{ .name = "files.dot", .data = try render.dot(arena, atlas) },
    };
    for (outputs) |o| try out_dir.writeFile(io, .{ .sub_path = o.name, .data = o.data });
}

/// Prints the findings at `level` or above, so a failing CI log says what failed.
fn passesCheck(findings: []const model.Finding, level: model.Severity) bool {
    var failing: u32 = 0;
    for (findings) |f| {
        if (f.severity.rank() < level.rank()) continue;
        failing += 1;
        if (failing > max_check_lines) continue;
        const loc: model.Location = if (f.locations.len > 0) f.locations[0] else .{ .file = "?", .line = 0 };
        std.debug.print("{s}:{d}: {t}: {t}: {s}\n", .{ loc.file, loc.line, f.severity, f.kind, f.message });
    }
    if (failing == 0) return true;
    if (failing > max_check_lines) std.debug.print("… {d} more\n", .{failing - max_check_lines});
    std.debug.print("zigatlas: {d} findings at {t} or above\n", .{ failing, level });
    return false;
}

/// Every .zig file under `roots`, normalised, sorted and without duplicates.
/// A scan root (`required`) that can't be opened is fatal; a usage root warns
/// and is skipped. `--exclude` only applies to scan roots: uses in excluded
/// or generated files still count.
fn collectFiles(arena: Allocator, io: Io, cfg: *const config.Config, roots: []const []const u8, required: bool, apply_exclude: bool) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (roots) |root| {
        var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
            error.NotDir => {
                if (!(apply_exclude and isExcluded(cfg, root))) try out.append(arena, root);
                continue;
            },
            else => {
                if (required) fatalErr("cannot open root", root, err);
                std.debug.print("zigatlas: warning: cannot open usage root {s}: {t}; skipping\n", .{ root, err });
                continue;
            },
        };
        defer dir.close(io);
        try walkRoot(arena, io, cfg, dir, root, &out, required, apply_exclude);
    }
    std.mem.sort([]const u8, out.items, {}, lessString);
    // Overlapping roots (`src` and `src/core`) find the same files twice.
    var unique: std.ArrayList([]const u8) = .empty;
    for (out.items) |path| {
        if (unique.items.len > 0 and std.mem.eql(u8, unique.items[unique.items.len - 1], path)) continue;
        try unique.append(arena, path);
    }
    return unique.items;
}

const WalkItem = struct {
    dir: Io.Dir,
    path: []const u8,
    iter: Io.Dir.Iterator,
    owned: bool,
};

/// Walks `dir` with an explicit stack so an unreadable entry can be reported
/// with its path: fatal under a scan root, a warning and skip under a usage
/// root. Hidden directories and build/cache directories are never entered.
fn walkRoot(arena: Allocator, io: Io, cfg: *const config.Config, dir: Io.Dir, root: []const u8, out: *std.ArrayList([]const u8), required: bool, apply_exclude: bool) !void {
    var stack: std.ArrayList(WalkItem) = .empty;
    defer {
        for (stack.items) |item| if (item.owned) item.dir.close(io);
        stack.deinit(arena);
    }
    try stack.append(arena, .{ .dir = dir, .path = root, .iter = dir.iterate(), .owned = false });
    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        const maybe_entry = top.iter.next(io) catch |err| {
            const failed_path = top.path;
            const failed_dir = top.dir;
            const owned = top.owned;
            _ = stack.pop();
            if (owned) failed_dir.close(io);
            if (required) fatalErr("cannot read directory", failed_path, err);
            std.debug.print("zigatlas: warning: cannot read {s}: {t}; skipping\n", .{ failed_path, err });
            continue;
        };
        const entry = maybe_entry orelse {
            const done = stack.pop().?;
            if (done.owned) done.dir.close(io);
            continue;
        };
        switch (entry.kind) {
            .directory => {
                if (entry.name.len == 0 or entry.name[0] == '.' or isSkipped(entry.name)) continue;
                if (!required and isUsageSkipped(entry.name)) continue;
                const sub_path = try std.fs.path.resolvePosix(arena, &.{ top.path, entry.name });
                std.mem.replaceScalar(u8, sub_path, '\\', '/');
                if (apply_exclude and isExcluded(cfg, sub_path)) continue;
                const sub_dir = top.dir.openDir(io, entry.name, .{ .iterate = true }) catch |err| {
                    if (required) fatalErr("cannot open root", sub_path, err);
                    std.debug.print("zigatlas: warning: cannot open {s}: {t}; skipping\n", .{ sub_path, err });
                    continue;
                };
                stack.append(arena, .{ .dir = sub_dir, .path = sub_path, .iter = sub_dir.iterate(), .owned = true }) catch |err| {
                    sub_dir.close(io);
                    return err;
                };
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                const path = try std.fs.path.resolvePosix(arena, &.{ top.path, entry.name });
                std.mem.replaceScalar(u8, path, '\\', '/');
                if (apply_exclude and isExcluded(cfg, path)) continue;
                try out.append(arena, path);
            },
            else => {},
        }
    }
}

fn fatal(what: []const u8, arg: []const u8) noreturn {
    std.debug.print("zigatlas: {s}{s}{s}\n", .{ what, if (arg.len > 0) ": " else "", arg });
    std.process.exit(2);
}

fn fatalErr(what: []const u8, path: []const u8, err: anyerror) noreturn {
    std.debug.print("zigatlas: {s} {s}: {t}\n", .{ what, path, err });
    std.process.exit(2);
}

fn lessString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn isSkipped(name: []const u8) bool {
    for (skip_dirs) |d| {
        if (std.mem.eql(u8, d, name)) return true;
    }
    return false;
}

fn isUsageSkipped(name: []const u8) bool {
    for (usage_skip_dirs) |d| {
        if (std.mem.eql(u8, d, name)) return true;
    }
    return false;
}

fn isExcluded(cfg: *const config.Config, path: []const u8) bool {
    for (cfg.exclude) |prefix| {
        if (config.pathHasPrefix(path, prefix)) return true;
    }
    return false;
}

test {
    _ = config;
    _ = scan;
    _ = memory;
    _ = clones;
    _ = checks;
    _ = render;
}
