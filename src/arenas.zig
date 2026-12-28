//! Follows allocators from callers to callees: memory a function gets from an
//! allocator parameter can't leak when every call passes an arena.
//!
//! A caller that may have been missed keeps the finding: a function used as a
//! value, a call the scan didn't follow, or one that could mean another
//! function of the same name.
const std = @import("std");
const Allocator = std.mem.Allocator;
const model = @import("model.zig");
const scan = @import("scan.zig");

/// The memory leads that are not about an arena after all.
pub fn withoutArenas(b: *scan.Builder) ![]const scan.MemoryLead {
    var callers: Callers = .{ .b = b };
    try callers.index();
    const asked = try b.arena.alloc(?usize, b.memory_leads.items.len);
    for (b.memory_leads.items, asked) |lead, *node| {
        const param = if (lead.kind == .missing_errdefer) lead.param else null;
        node.* = if (param) |p| try callers.node(.{ .function = lead.function, .param = p }) else null;
    }
    const from_arena = try callers.solve();
    var kept: std.ArrayList(scan.MemoryLead) = .empty;
    for (b.memory_leads.items, asked) |lead, node| {
        if (node == null or !from_arena[node.?]) try kept.append(b.arena, lead);
    }
    return kept.items;
}

const Param = struct { function: u32, param: u32 };

const Callee = union(enum) {
    function: u32,
    /// `f(...)`: one of this name in the caller's file.
    in_file,
    /// Any function of this name.
    unknown,
    std,
};

/// What the calls pass for one parameter.
const Passed = struct {
    arena: bool = false,
    /// Something that is, or may be, no arena, or nothing that is known.
    other: bool = false,
    /// Parameters of the callers that are passed on.
    params: []const usize = &.{},
};

const Callers = struct {
    b: *scan.Builder,
    /// By id; null when two functions share it.
    functions: std.StringHashMapUnmanaged(?u32) = .empty,
    /// The functions used as values, and names that may mean any of theirs.
    values: std.AutoHashMapUnmanaged(u32, void) = .empty,
    value_names: std.StringHashMapUnmanaged(void) = .empty,
    /// Types by file and name (`a.zig:T`), wherever in the file they are.
    types: std.StringHashMapUnmanaged(void) = .empty,
    /// Containers without fields: reflection reaches what is in them.
    namespaces: std.StringHashMapUnmanaged(void) = .empty,
    callees: []Callee = &.{},
    /// Calls by the name of what they call.
    by_name: std.StringHashMapUnmanaged(std.ArrayList(u32)) = .empty,
    /// The parameters looked at so far, and what they are passed.
    nodes: std.AutoArrayHashMapUnmanaged(Param, Passed) = .empty,

    fn index(c: *Callers) !void {
        const b = c.b;
        for (b.functions.items, 0..) |f, i| {
            const gop = try c.functions.getOrPut(b.arena, f.id);
            gop.value_ptr.* = if (gop.found_existing) null else @intCast(i);
        }
        for (b.containers.items) |container| {
            try c.types.put(b.arena, try std.fmt.allocPrint(b.arena, "{s}:{s}", .{ container.file, scan.lastName(container.name) }), {});
            if (container.fields.len == 0) try c.namespaces.put(b.arena, container.id, {});
        }
        c.callees = try b.arena.alloc(Callee, b.call_sites.items.len);
        for (b.call_sites.items, c.callees, 0..) |site, *callee, i| {
            const caller = b.functions.items[site.caller];
            callee.* = if (site.is_std) .std else try c.resolve(caller.file, caller.owner, site.path, site.target);
            const name = switch (callee.*) {
                .function => |f| b.functions.items[f].name,
                else => scan.lastName(site.path),
            };
            const gop = try c.by_name.getOrPutValue(b.arena, name, .empty);
            try gop.value_ptr.append(b.arena, @intCast(i));
        }
        for (b.value_uses.items) |use| switch (try c.resolve(use.file, "", use.path, use.target)) {
            .function => |f| try c.values.put(b.arena, f, {}),
            .in_file => try c.value_names.put(b.arena, try std.fmt.allocPrint(b.arena, "{s}:{s}", .{ use.file, use.path }), {}),
            .unknown => if (!try c.isMember(use)) try c.value_names.put(b.arena, scan.lastName(use.path), {}),
            .std => {},
        };
    }

    /// Whether it is `T.x` for a known type that is known to have no function
    /// `x`: an enum's value or a constant.
    fn isMember(c: *Callers, use: scan.ValueUse) !bool {
        const arena = c.b.arena;
        const id = if (use.target) |target| try c.b.resolveTarget(target) else try std.fmt.allocPrint(arena, "{s}:{s}", .{ use.file, use.path });
        const colon = std.mem.indexOfScalar(u8, id, ':').?;
        const name = scan.lastName(id[colon + 1 ..]);
        if (name.len == id.len - colon - 1) return false;
        const owner = scan.lastName(id[colon + 1 .. id.len - name.len - 1]);
        if (!c.types.contains(try std.fmt.allocPrint(arena, "{s}:{s}", .{ id[0..colon], owner }))) return false;
        for (c.b.functions.items) |f| {
            if (std.mem.eql(u8, f.name, name) and std.mem.eql(u8, f.file, id[0..colon]) and std.mem.eql(u8, scan.lastName(f.owner), owner)) return false;
        }
        return true;
    }

    /// The function `path` means in `file`, inside the type `owner`.
    fn resolve(c: *Callers, file: []const u8, owner: []const u8, path: []const u8, target: ?[]const u8) !Callee {
        const arena = c.b.arena;
        if (target) |t| return c.byId(try c.b.resolveTarget(t)) orelse .unknown;
        const name = scan.lastName(path);
        if (name.len == path.len) return .in_file;
        const base = path[0 .. path.len - name.len - 1];
        if (std.mem.eql(u8, base, "self")) {
            return c.byId(try std.fmt.allocPrint(arena, "{s}:{s}.{s}", .{ file, owner, name })) orelse .unknown;
        }
        // `Type.f` with a type of this file, seen from the owner outwards.
        var scope = owner;
        while (true) {
            const dot = if (scope.len > 0) "." else "";
            if (c.byId(try std.fmt.allocPrint(arena, "{s}:{s}{s}{s}", .{ file, scope, dot, path }))) |found| return found;
            if (scope.len == 0) return .unknown;
            scope = if (std.mem.lastIndexOfScalar(u8, scope, '.')) |at| scope[0..at] else "";
        }
    }

    fn byId(c: *Callers, id: []const u8) ?Callee {
        return .{ .function = (c.functions.get(id) orelse return null) orelse return null };
    }

    /// The node of a parameter, with what it is passed still to be found out.
    fn node(c: *Callers, param: Param) !usize {
        const gop = try c.nodes.getOrPutValue(c.b.arena, param, .{});
        return gop.index;
    }

    /// For each node, whether only arenas are ever passed.
    fn solve(c: *Callers) ![]const bool {
        const arena = c.b.arena;
        // Looking at one may add its callers.
        var i: usize = 0;
        while (i < c.nodes.count()) : (i += 1) {
            const passed = try c.passedTo(c.nodes.keys()[i]);
            c.nodes.values()[i] = passed;
        }
        const nodes = c.nodes.values();
        const tainted = try arena.alloc(bool, nodes.len);
        for (nodes, tainted) |n, *t| t.* = n.other;
        c.spread(tainted);
        // Functions that only call each other never saw an arena either.
        const reached = try arena.alloc(bool, nodes.len);
        for (nodes, reached) |n, *r| r.* = n.arena;
        c.spread(reached);
        const result = try arena.alloc(bool, nodes.len);
        for (result, tainted, reached) |*r, t, a| r.* = a and !t;
        return result;
    }

    /// Marks every node that is passed a marked one.
    fn spread(c: *Callers, marks: []bool) void {
        var changed = true;
        while (changed) {
            changed = false;
            for (c.nodes.values(), marks) |n, *mark| {
                if (mark.*) continue;
                for (n.params) |p| if (marks[p]) {
                    mark.* = true;
                    changed = true;
                };
            }
        }
    }

    fn passedTo(c: *Callers, to: Param) !Passed {
        const b = c.b;
        const f = b.functions.items[to.function];
        if (f.is_export or c.isReflected(f)) return .{ .other = true };
        const use = b.fn_uses.get(f.name) orelse return .{ .other = true };
        if (use.called != use.seen or c.values.contains(to.function) or c.value_names.contains(f.name)) return .{ .other = true };
        if (c.value_names.contains(try std.fmt.allocPrint(b.arena, "{s}:{s}", .{ f.file, f.name }))) return .{ .other = true };
        const calls = c.by_name.get(f.name) orelse return .{ .other = true };

        var passed: Passed = .{};
        var params: std.ArrayList(usize) = .empty;
        var called = false;
        for (calls.items) |i| {
            const site = b.call_sites.items[i];
            const exact = switch (c.callees[i]) {
                .std => continue,
                .function => |callee| if (callee == to.function) true else continue,
                .in_file => if (std.mem.eql(u8, b.functions.items[site.caller].file, f.file)) false else continue,
                .unknown => false,
            };
            // `x.f(a)` leaves out the first parameter, `x` itself.
            const bound = f.params -% @as(u32, @intCast(site.args.len));
            if (site.on_value and !exact and bound != 1) continue;
            if (bound > 1 or to.param < bound) {
                if (!exact) continue;
                return .{ .other = true };
            }
            called = true;
            switch (site.args[to.param - bound]) {
                .arena => passed.arena = true,
                .testing => {},
                .param => |p| try params.append(b.arena, try c.node(.{ .function = site.caller, .param = p })),
                .getter => |name| {
                    const getter: scan.FnUse = b.fn_uses.get(name) orelse .{};
                    if (getter.returns_arena orelse false) passed.arena = true else passed.other = true;
                },
                .other => passed.other = true,
            }
        }
        if (!called) passed.other = true;
        passed.params = params.items;
        return passed;
    }

    /// Whether its file or its namespace is passed on as a value.
    fn isReflected(c: *Callers, f: model.Function) bool {
        if (!f.is_pub) return false;
        if (f.owner.len == 0) return c.b.value_files.contains(f.file);
        const id = f.id[0 .. f.id.len - f.name.len - 1];
        return c.namespaces.contains(id) and c.b.names.bare.contains(scan.lastName(f.owner));
    }
};

// ---- tests ------------------------------------------------------------------

/// Expects a finding in exactly these functions of a project with these files.
fn expectLeaks(expected: []const []const u8, arenas: []const []const u8, files: []const [2][:0]const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const cfg: @import("config.zig").Config = .{ .arenas = arenas };
    var b = scan.Builder.init(arena_state.allocator(), &cfg);
    for (files) |f| try b.addFile(f[0], f[1]);
    try b.resolveCalls();
    const kept = try withoutArenas(&b);
    errdefer for (kept) |lead| std.debug.print("found: {s}\n", .{lead.symbol});
    try std.testing.expectEqual(expected.len, kept.len);
    for (expected, kept) |e, lead| try std.testing.expectEqualStrings(e, lead.symbol);
}

/// Allocates from its parameter, and leaks it when `check` fails.
const pair =
    \\pub fn pair(gpa: Allocator, n: usize) !void {
    \\    const x = try gpa.alloc(u8, n);
    \\    try check(x.len);
    \\    keep(x);
    \\}
    \\
;

test "a function that only gets arenas leaks nothing, however they reach it" {
    // Directly, through another function, and from a getter.
    try expectLeaks(&.{}, &.{}, &.{.{
        "a.zig",
        pair ++
            \\fn middle(alloc: Allocator) !void {
            \\    try pair(alloc, 1);
            \\}
            \\fn top(b: *B) !void {
            \\    var state: std.heap.ArenaAllocator = .init(b.gpa);
            \\    try middle(state.allocator());
            \\    try pair(b.arena, 2);
            \\}
            \\const S = struct {
            \\    arena: std.heap.ArenaAllocator,
            \\    fn a(s: *S) Allocator {
            \\        return s.arena.allocator();
            \\    }
            \\    fn run(s: *S) !void {
            \\        try pair(s.a(), 3);
            \\    }
            \\};
            \\test pair {
            \\    try pair(std.testing.allocator, 4);
            \\}
    }});
    // Through imports, a re-export and a helper that tests share.
    try expectLeaks(&.{}, &.{}, &.{
        .{ "a.zig", pair },
        .{ "root.zig", "pub const a = @import(\"a.zig\");\npub const pair = a.pair;\n" },
        .{ "b.zig", "const root = @import(\"root.zig\");\nfn f(arena: Allocator) !void {\n    try root.a.pair(arena, 1);\n    try root.pair(arena, 1);\n}\n" },
        .{ "b_test.zig", "const pair = @import(\"a.zig\").pair;\nconst t = std.testing.allocator;\nfn help() !void {\n    try pair(t, 1);\n}\n" },
    });
    // Methods, called on a value or on the type.
    try expectLeaks(&.{}, &.{}, &.{.{
        "a.zig",
        \\const T = struct {
        \\    x: u8,
        \\    fn load(self: *T, gpa: Allocator) !void {
        \\        const x = try gpa.create(u8);
        \\        try self.check();
        \\        self.x = x;
        \\    }
        \\    fn both(self: *T, arena: Allocator) !void {
        \\        try self.load(arena);
        \\        try T.load(self, arena);
        \\    }
        \\};
        \\fn f(t: *Holder, arena: Allocator) !void {
        \\    try t.inner.load(arena);
        \\}
    }});
}

test "a caller that has no arena, or may be missed, keeps the finding" {
    const arena_call = "fn good(arena: Allocator) !void {\n    try pair(arena, 1);\n}\n";
    const callers = [_][:0]const u8{
        // A real allocator, directly, through another function and a getter.
        "fn bad(gpa: Allocator) !void {\n    try pair(gpa, 1);\n}\n",
        "fn middle(a: Allocator) !void {\n    try pair(a, 1);\n}\nfn bad(s: *S) !void {\n    try middle(s.gpa);\n}\n",
        "const S = struct {\n    fn a(s: *S) Allocator {\n        return s.gpa;\n    }\n    fn bad(s: *S) !void {\n        try pair(s.a(), 1);\n    }\n};\n",
        // Used as a value: called from who knows where.
        "const T = struct {\n    const pair2 = 1;\n    fn all() void {\n        each(@This().pair);\n    }\n};\n",
        "const table = .{ .run = pair };\n",
        "fn start() !void {\n    _ = try std.Thread.spawn(.{}, pair, .{ gpa, 1 });\n}\n",
        // In a type inside a function, and in a comptime block: not followed.
        "fn bad() !void {\n    const C = struct {\n        fn run(gpa: Allocator) !void {\n            try pair(gpa, 1);\n        }\n    };\n    try C.run(heap);\n}\n",
        "comptime {\n    pair(gpa, 1) catch {};\n}\n",
    };
    inline for (callers) |caller| {
        errdefer std.debug.print("with:\n{s}\n", .{caller});
        try expectLeaks(&.{"a.zig:pair"}, &.{}, &.{.{ "a.zig", pair ++ arena_call ++ caller }});
    }
    // Nobody calls it, only tests do, or only itself.
    try expectLeaks(&.{"a.zig:pair"}, &.{}, &.{.{ "a.zig", pair }});
    try expectLeaks(&.{"a.zig:pair"}, &.{}, &.{.{ "a.zig", pair ++ "test pair {\n    try pair(std.testing.allocator, 1);\n}\n" }});
    try expectLeaks(&.{"a.zig:pair"}, &.{}, &.{.{ "a.zig", pair ++ "fn loop(g: Allocator) !void {\n    try pair(g, 1);\n    try loop(g);\n}\n" }});
}

test "callers in other files count, under any name" {
    const good = .{ "good.zig", "const a = @import(\"a.zig\");\nfn f(arena: Allocator) !void {\n    try a.pair(arena, 1);\n}\n" };
    const bad = [_][:0]const u8{
        "const a = @import(\"a.zig\");\nfn f(gpa: Allocator) !void {\n    try a.pair(gpa, 1);\n}\n",
        "const other = @import(\"a.zig\").pair;\nfn f(gpa: Allocator) !void {\n    try other(gpa, 1);\n}\n",
        "fn f(gpa: Allocator) !void {\n    const a = @import(\"a.zig\");\n    try a.pair(gpa, 1);\n}\n",
        "fn f(gpa: Allocator) !void {\n    try @import(\"a.zig\").pair(gpa, 1);\n}\n",
        "const a = @import(\"a.zig\");\nconst x = a.pair;\n",
        "const a = @import(\"a.zig\");\nfn f(gpa: Allocator) !void {\n    const p = a.pair;\n    try p(gpa, 1);\n}\n",
        // The whole file goes to something that calls by reflection.
        "const a = @import(\"a.zig\");\nfn f() void {\n    serve(a);\n}\n",
        // It didn't parse: whoever it calls is unknown.
        "const a = @import(\"a.zig\");\nfn f(gpa: Allocator) !void {\n    try a.pair(gpa, 1)\n}\n",
    };
    inline for (bad) |source| {
        errdefer std.debug.print("with:\n{s}\n", .{source});
        try expectLeaks(&.{"a.zig:pair"}, &.{}, &.{ .{ "a.zig", pair }, good, .{ "b.zig", source } });
    }
    // An enum's value, a field and std's functions are no use of it.
    try expectLeaks(&.{}, &.{}, &.{.{ "a.zig", "const T = struct {\n    " ++ pair ++ "};\nfn f(arena: Allocator) !void {\n    var pair = true;\n    defer if (pair) stop();\n    try T.pair(arena, 1);\n    pair = false;\n}\n" }});
    try expectLeaks(&.{}, &.{}, &.{ .{ "a.zig", pair }, good, .{ "b.zig", "const std = @import(\"std\");\nconst K = enum { pair, one };\nfn f(x: *X, gpa: Allocator) void {\n    if (x.pair == K.pair) return;\n    x.pair(gpa, 1);\n    run(std.meta.pair, @import(\"pkg\").pair);\n}\n" } });
    // Other functions of that name are not callers' business.
    try expectLeaks(&.{}, &.{}, &.{ .{ "a.zig", pair }, good, .{ "b.zig", "fn pair(gpa: Allocator, n: usize) void {}\nfn f(gpa: Allocator) void {\n    pair(gpa, 1);\n    std.x.pair(gpa, 1);\n}\nconst std = @import(\"std\");\n" } });
}

test "an arena named where it enters reaches what is called from there" {
    const files = [_][2][:0]const u8{
        .{ "src/work.zig", pair },
        .{ "src/main.zig", "const work = @import(\"work.zig\");\npub const Commands = struct {\n    pub fn pair(gpa: Allocator) !void {\n        const x = try gpa.create(u8);\n        try work.pair(gpa, x.*);\n    }\n};\nconst app = App(Commands);\n" },
    };
    try expectLeaks(&.{ "src/work.zig:pair", "src/main.zig:Commands.pair" }, &.{}, &files);
    try expectLeaks(&.{}, &.{"src/main.zig:gpa"}, &files);
    try expectLeaks(&.{ "src/work.zig:pair", "src/main.zig:Commands.pair" }, &.{"src/other:gpa"}, &files);
}
