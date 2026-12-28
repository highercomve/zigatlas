//! The atlas: everything zigatlas learns about a code base, in the shape it is
//! written to atlas.json. Scanning fills it, checks add findings to it and the
//! renderers only read it. Field changes are additive; `schema` goes up when
//! one is not.
const std = @import("std");

/// atlas.json format version.
pub const schema_version = 1;

/// Enum <-> backing integer conversions. Avoids `@intFromEnum`/`@enumFromInt`
/// because Zig 0.17's formatter rewrites them to builtins 0.16 does not have.
/// Enums in Zig have the layout of their backing integer, so these are lossless.
pub fn enumToInt(e: anytype) @typeInfo(@TypeOf(e)).@"enum".tag_type {
    const Backing = @typeInfo(@TypeOf(e)).@"enum".tag_type;
    return @as(*const Backing, @ptrCast(&e)).*;
}

pub fn enumFromInt(comptime T: type, value: anytype) T {
    const Backing = @typeInfo(T).@"enum".tag_type;
    var out: T = undefined;
    @as(*Backing, @ptrCast(&out)).* = @intCast(value);
    return out;
}

pub const Atlas = struct {
    schema: u32 = schema_version,
    /// The layers the run checked, top to bottom.
    layers: []const Layer = &.{},
    files: []File,
    functions: []Function,
    containers: []Container,
    findings: []Finding,
    stats: Stats,
};

/// A layer of the architecture (configured in config.zig, recorded in the atlas).
pub const Layer = struct {
    name: []const u8,
    /// Path prefixes (directories or single files) that belong to the layer.
    paths: []const []const u8,
    /// Front ends: should only parse input and present output.
    thin: bool = false,
};

pub const Stats = struct {
    files: u32 = 0,
    lines: u32 = 0,
    functions: u32 = 0,
    pub_functions: u32 = 0,
    containers: u32 = 0,
    tests: u32 = 0,
    import_edges: u32 = 0,

    pub fn compute(files: []const File, functions: []const Function, containers: []const Container) Stats {
        var s: Stats = .{
            .files = @intCast(files.len),
            .functions = @intCast(functions.len),
            .containers = @intCast(containers.len),
        };
        for (files) |f| {
            s.lines += f.lines;
            s.tests += f.tests;
            for (f.imports) |imp| {
                if (imp.resolved != null) s.import_edges += 1;
            }
        }
        for (functions) |f| {
            if (f.is_pub) s.pub_functions += 1;
        }
        return s;
    }
};

pub const File = struct {
    /// Relative to the project root, always with '/'.
    path: []const u8,
    dir: []const u8,
    layer: ?[]const u8 = null,
    /// First line of the file's `//!` doc comment.
    doc: []const u8 = "",
    lines: u32 = 0,
    tests: u32 = 0,
    imports: []Import = &.{},
    /// Files importing this one (resolved imports only).
    fan_in: u32 = 0,
    parse_errors: u32 = 0,
    /// Line of the first parse error (0 when there is none).
    parse_error_line: u32 = 0,
    /// Why the file was not parsed at all, when it wasn't.
    parse_note: []const u8 = "",
    /// Reason from an `@atlas allow` in the `//!` header; mutes file-level findings.
    allowed: ?[]const u8 = null,
};

pub const Import = struct {
    /// The name the importing file binds, e.g. `fs` in `const fs = @import("fs/mod.zig");`.
    alias: []const u8,
    /// The literal `@import` argument.
    target: []const u8,
    /// Project file the import resolves to, null for std and other packages.
    resolved: ?[]const u8 = null,
    line: u32,
    /// Reason from an `@atlas allow` annotation; findings on this import are muted.
    allowed: ?[]const u8 = null,
};

pub const Function = struct {
    /// `path/to/file.zig:Type.name`
    id: []const u8,
    name: []const u8,
    /// Containing type chain inside the file, empty at file scope. Methods of
    /// a generic type (`fn List(T) type { return struct {...} }`) are owned by
    /// the function's name.
    owner: []const u8,
    file: []const u8,
    line: u32,
    end_line: u32,
    lines: u32,
    params: u32,
    /// Cyclomatic estimate: 1 + branches (if, while, for, catch, orelse, and, or, extra switch prongs).
    complexity: u32,
    /// Deepest block nesting inside the body (struct literals don't count).
    depth: u32,
    is_pub: bool,
    /// `export fn`: called from C or another language, never by name here.
    is_export: bool = false,
    /// `extern fn` prototype: no body.
    is_extern: bool = false,
    signature: []const u8,
    doc: []const u8 = "",
    /// Body size in tokens, the unit clone detection works in.
    tokens: u32 = 0,
    /// Cross-file calls through import aliases, re-exports and typed
    /// parameters, as `file.zig:Name.path`.
    calls: [][]const u8 = &.{},
    allowed: ?[]const u8 = null,
};

pub const Container = struct {
    id: []const u8,
    name: []const u8,
    kind: []const u8,
    file: []const u8,
    line: u32,
    is_pub: bool,
    /// A tuple struct: fields are named by position.
    tuple: bool = false,
    doc: []const u8 = "",
    fields: []Field = &.{},
    methods: u32 = 0,
    allowed: ?[]const u8 = null,
};

pub const Field = struct {
    name: []const u8,
    type: []const u8,
};

pub const Severity = enum {
    info,
    warn,
    @"error",

    pub fn rank(s: Severity) u8 {
        return enumToInt(s);
    }
};

/// Findings per severity, indexed by `Severity.rank()`.
pub fn countBySeverity(findings: []const Finding) [3]u32 {
    var counts = [_]u32{ 0, 0, 0 };
    for (findings) |f| counts[f.severity.rank()] += 1;
    return counts;
}

pub const FindingKind = enum {
    /// Two or more functions whose bodies are the same once local names and literals are ignored.
    duplicate_function,
    /// A long run of identical code inside different functions.
    duplicate_fragment,
    /// Structs whose fields are (nearly) the same set of names.
    duplicate_shape,
    /// The same top-level function name implemented in several files.
    parallel_implementation,
    /// An import from a lower layer up into a higher one.
    layer_violation,
    /// An import forbidden by an explicit rule (e.g. a layer skipping the one below it).
    forbidden_import,
    /// Files or directories that import each other in a loop.
    import_cycle,
    /// A layer marked thin (front ends) carrying real logic.
    thick_frontend,
    long_function,
    complex_function,
    many_params,
    large_file,
    /// A public function whose name appears nowhere else in the project.
    unused_pub,
    /// A non-standard `@import("name")` the configuration does not resolve to a project file.
    unresolved_import,
    /// An allocation that an error can leak before it is freed or handed over.
    missing_errdefer,
    /// A returned value that a `defer` in the same function frees.
    returns_freed,
    /// A returned pointer or slice into a local variable.
    returns_stack_memory,
    parse_error,
    /// An `@atlas layer` annotation naming a layer the configuration doesn't have.
    unknown_layer,
};

pub const Location = struct {
    file: []const u8,
    line: u32,
    end_line: u32 = 0,
    symbol: []const u8 = "",
};

pub const Finding = struct {
    kind: FindingKind,
    severity: Severity,
    message: []const u8,
    locations: []Location,
};

/// Replaces invalid UTF-8 bytes with `?`, keeping valid text as it is. Used
/// at the output boundary so every string in atlas.json and api.md is valid
/// UTF-8, including paths and source identifiers.
pub fn sanitizeText(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(text)) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        const len: usize = std.unicode.utf8ByteSequenceLength(text[i]) catch 0;
        const valid = len > 0 and i + len <= text.len and (std.unicode.utf8Decode(text[i .. i + len]) catch null) != null;
        if (valid) {
            try out.appendSlice(arena, text[i .. i + len]);
            i += len;
        } else {
            try out.append(arena, '?');
            i += 1;
        }
    }
    return out.items;
}

/// Deep copy of an atlas with every string sanitised to valid UTF-8.
pub fn sanitizeAtlas(arena: std.mem.Allocator, atlas: Atlas) !Atlas {
    const layers = try arena.alloc(Layer, atlas.layers.len);
    for (atlas.layers, 0..) |layer, i| {
        const paths = try arena.alloc([]const u8, layer.paths.len);
        for (layer.paths, 0..) |path, j| paths[j] = try sanitizeText(arena, path);
        layers[i] = .{
            .name = try sanitizeText(arena, layer.name),
            .paths = paths,
            .thin = layer.thin,
        };
    }

    const files = try arena.alloc(File, atlas.files.len);
    for (atlas.files, 0..) |file, i| {
        var out = file;
        out.path = try sanitizeText(arena, file.path);
        out.dir = try sanitizeText(arena, file.dir);
        out.layer = if (file.layer) |layer| try sanitizeText(arena, layer) else null;
        out.doc = try sanitizeText(arena, file.doc);
        out.parse_note = try sanitizeText(arena, file.parse_note);
        out.allowed = if (file.allowed) |reason| try sanitizeText(arena, reason) else null;
        const imports = try arena.alloc(Import, file.imports.len);
        for (file.imports, 0..) |imp, j| {
            imports[j] = .{
                .alias = try sanitizeText(arena, imp.alias),
                .target = try sanitizeText(arena, imp.target),
                .resolved = if (imp.resolved) |resolved| try sanitizeText(arena, resolved) else null,
                .line = imp.line,
                .allowed = if (imp.allowed) |reason| try sanitizeText(arena, reason) else null,
            };
        }
        out.imports = imports;
        files[i] = out;
    }

    const functions = try arena.alloc(Function, atlas.functions.len);
    for (atlas.functions, 0..) |fun, i| {
        var out = fun;
        out.id = try sanitizeText(arena, fun.id);
        out.name = try sanitizeText(arena, fun.name);
        out.owner = try sanitizeText(arena, fun.owner);
        out.file = try sanitizeText(arena, fun.file);
        out.signature = try sanitizeText(arena, fun.signature);
        out.doc = try sanitizeText(arena, fun.doc);
        out.allowed = if (fun.allowed) |reason| try sanitizeText(arena, reason) else null;
        const calls = try arena.alloc([]const u8, fun.calls.len);
        for (fun.calls, 0..) |call, j| calls[j] = try sanitizeText(arena, call);
        out.calls = calls;
        functions[i] = out;
    }

    const containers = try arena.alloc(Container, atlas.containers.len);
    for (atlas.containers, 0..) |ct, i| {
        var out = ct;
        out.id = try sanitizeText(arena, ct.id);
        out.name = try sanitizeText(arena, ct.name);
        out.kind = try sanitizeText(arena, ct.kind);
        out.file = try sanitizeText(arena, ct.file);
        out.doc = try sanitizeText(arena, ct.doc);
        out.allowed = if (ct.allowed) |reason| try sanitizeText(arena, reason) else null;
        const fields = try arena.alloc(Field, ct.fields.len);
        for (ct.fields, 0..) |field, j| {
            fields[j] = .{
                .name = try sanitizeText(arena, field.name),
                .type = try sanitizeText(arena, field.type),
            };
        }
        out.fields = fields;
        containers[i] = out;
    }

    const findings = try arena.alloc(Finding, atlas.findings.len);
    for (atlas.findings, 0..) |finding, i| {
        const locs = try arena.alloc(Location, finding.locations.len);
        for (finding.locations, 0..) |loc, j| {
            locs[j] = .{
                .file = try sanitizeText(arena, loc.file),
                .line = loc.line,
                .end_line = loc.end_line,
                .symbol = try sanitizeText(arena, loc.symbol),
            };
        }
        findings[i] = .{
            .kind = finding.kind,
            .severity = finding.severity,
            .message = try sanitizeText(arena, finding.message),
            .locations = locs,
        };
    }

    return .{
        .schema = atlas.schema,
        .layers = layers,
        .files = files,
        .functions = functions,
        .containers = containers,
        .findings = findings,
        .stats = atlas.stats,
    };
}

test "sanitizeText replaces invalid UTF-8 and keeps valid text" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try std.testing.expectEqualStrings("caf? ok", try sanitizeText(a, "caf\xe9 ok"));
    try std.testing.expectEqualStrings("café", try sanitizeText(a, "café"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(try sanitizeText(a, "na\xefve \xff")));
}

test "sanitizeAtlas sanitises every source-derived string" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const bad = "na\xefve";
    const imports = [_]Import{.{ .alias = bad, .target = bad, .resolved = bad, .line = 1, .allowed = bad }};
    const files = [_]File{.{ .path = bad, .dir = bad, .layer = bad, .doc = bad, .parse_note = bad, .imports = @constCast(&imports), .allowed = bad }};
    const calls = [_][]const u8{bad};
    const functions = [_]Function{.{
        .id = bad,
        .name = bad,
        .owner = bad,
        .file = bad,
        .line = 1,
        .end_line = 1,
        .lines = 1,
        .params = 0,
        .complexity = 1,
        .depth = 0,
        .is_pub = false,
        .signature = bad,
        .doc = bad,
        .calls = @constCast(&calls),
        .allowed = bad,
    }};
    const fields = [_]Field{.{ .name = bad, .type = bad }};
    const containers = [_]Container{.{
        .id = bad,
        .name = bad,
        .kind = bad,
        .file = bad,
        .line = 1,
        .is_pub = false,
        .doc = bad,
        .fields = @constCast(&fields),
        .allowed = bad,
    }};
    const locations = [_]Location{.{ .file = bad, .line = 1, .symbol = bad }};
    const findings = [_]Finding{.{ .kind = .unused_pub, .severity = .info, .message = bad, .locations = @constCast(&locations) }};
    const clean = try sanitizeAtlas(a, .{
        .files = @constCast(&files),
        .functions = @constCast(&functions),
        .containers = @constCast(&containers),
        .findings = @constCast(&findings),
        .stats = .{},
    });
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean.files[0].path));
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean.files[0].imports[0].target));
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean.files[0].allowed.?));
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean.functions[0].calls[0]));
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean.functions[0].signature));
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean.containers[0].fields[0].name));
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean.findings[0].message));
    try std.testing.expect(std.unicode.utf8ValidateSlice(clean.findings[0].locations[0].file));
}
