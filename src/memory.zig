//! Finds likely memory mistakes in one function body from its syntax:
//! allocations an error can leak, and returns of freed or stack memory.
//!
//! There are no types here, so every rule stays quiet when it can't tell. A
//! value given to a function this file doesn't know counts as handed over, and
//! memory from an arena is never judged.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Ast = std.zig.Ast;
const Node = Ast.Node;
const TokenIndex = Ast.TokenIndex;
const walk = @import("walk.zig");

/// Expressions nested deeper than this are not followed.
const max_depth = 500;

pub const Kind = enum { missing_errdefer, returns_freed, returns_stack_memory };

/// A likely mistake, before it is given a severity and a message.
pub const Lead = struct {
    kind: Kind,
    /// The variable (or field path) it is about.
    name: []const u8,
    /// Where to look first: the allocation, or the `return`.
    at: TokenIndex,
    /// The other half: the early exit, the `defer`, or the local's declaration.
    other: TokenIndex,
    /// For `missing_errdefer`, the allocator and the call that releases the memory.
    allocator: []const u8 = "",
    release: []const u8 = "",
    /// The exit is a container call such as `append`, which takes the memory
    /// over when it doesn't fail.
    storing: bool = false,
    /// The parameter `allocator` is, counted from 0, when it is one: whether
    /// the memory can leak is then up to the callers.
    param: ?u32 = null,
};

/// Where an argument of a call comes from, as far as arenas go.
pub const Origin = union(enum) {
    arena,
    /// `std.testing.allocator`: tests look for leaks themselves.
    testing,
    /// The caller's own parameter, counted from 0.
    param: u32,
    /// `x.name()`: an arena if the functions called so return one.
    getter: []const u8,
    other,
};

pub const Call = struct {
    callee: Node.Index,
    args: []const Origin,
};

/// What `scanFunction` finds in one function.
pub const Result = struct {
    leads: std.ArrayList(Lead) = .empty,
    /// Every call with an argument.
    calls: std.ArrayList(Call) = .empty,
    /// All it does is return an arena (`return self.arena.allocator();`).
    returns_arena: bool = false,
};

pub const Options = struct {
    /// Project names for arena allocators, on top of those whose name, type or
    /// initializer says so.
    arenas: []const []const u8 = &.{},
    /// Names the file gives `std.testing.allocator`.
    testing: []const []const u8 = &.{},
    /// The program's entry point: what leaks on the way out doesn't matter.
    is_main: bool = false,
};

/// Allocator methods whose result the caller must release, with how many
/// arguments they take: a register allocator's `alloc(.gpr)` is none of them.
const alloc_methods = [_]struct { []const u8, usize }{
    .{ "create", 1 },        .{ "alloc", 2 },        .{ "dupe", 2 },             .{ "dupeZ", 2 },
    .{ "allocSentinel", 3 }, .{ "alignedAlloc", 3 }, .{ "allocWithOptions", 4 }, .{ "dupeSentinel", 3 },
};
/// Functions that allocate their result from the allocator in the first argument
/// (`replaceOwned`: the second).
const alloc_helpers = [_][]const u8{ "allocPrint", "allocPrintZ", "allocPrintSentinel", "concat", "concatWithSentinel", "join", "joinZ", "replaceOwned", "toOwnedSlice", "toOwnedSliceSentinel" };
/// Methods that end the life of the value they are called on.
const release_methods = [_][]const u8{ "deinit", "destroy", "free", "release", "close", "unref", "decRef", "dispose" };
/// Container methods that keep their argument, but only when they succeed.
const store_methods = [_][]const u8{ "append", "insert", "prepend", "put", "putNoClobber" };
/// std functions that only look at (or fill) the memory they are given.
const borrow_methods = [_][]const u8{
    "dupe",          "dupeZ",       "dupeSentinel", "allocPrint",     "allocPrintSentinel",
    "err",           "warn",        "info",         "debug",          "read",
    "readAll",       "readNoEof",   "readSliceAll", "readSliceShort", "readPositionalAll",
    "write",         "writeAll",    "print",        "bufPrint",       "eql",
    "startsWith",    "endsWith",    "indexOf",      "indexOfScalar",  "copyForwards",
    "copyBackwards", "appendSlice", "allocPrintZ",
};
/// Those of them that copy the elements: a list of pointers then holds them.
const copy_methods = [_][]const u8{ "dupe", "dupeZ", "dupeSentinel", "appendSlice" };
/// std's lists, whose `deinit` frees `.items`.
const list_types = [_][]const u8{ "ArrayList", "ArrayListUnmanaged", "ArrayListAligned", "ArrayListAlignedUnmanaged" };
/// std.testing's checks, as called without `testing.` in front.
const assertions = [_][]const u8{ "expect", "expectEqual", "expectEqualSlices", "expectEqualStrings", "expectError" };
/// Formatting functions that return a slice of the buffer they are given.
const buffer_printers = [_][]const u8{ "bufPrint", "bufPrintZ", "bufPrintSentinel" };

/// Adds what it finds in the function `proto` with body `body` to `out`.
/// The tree must have parsed without errors.
pub fn scanFunction(tmp: Allocator, tree: *const Ast, proto: Ast.full.FnProto, body: Node.Index, options: Options, out: *Result) Allocator.Error!void {
    var f: Function = .{
        .tmp = tmp,
        .tree = tree,
        .options = options,
        .out = out,
        // An inline function's locals live in its caller's frame.
        .is_inline = if (proto.extern_export_inline_token) |t| tree.tokenTag(t) == .keyword_inline else false,
    };
    var it = proto.iterate(tree);
    var index: u32 = 0;
    while (it.next()) |param| : (index += 1) {
        const token = param.name_token orelse continue;
        const type_node = param.type_expr orelse continue;
        const typed = std.mem.endsWith(u8, tree.getNodeSource(type_node), "Allocator");
        try f.locals.put(tmp, tree.tokenSlice(token), .{ .token = token, .declared = type_node, .allocator = typed, .param = index });
    }
    try f.visit(body);
    var buf: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buf, body) orelse return;
    if (statements.len != 1 or tree.nodeTag(statements[0]) != .@"return") return;
    if (tree.nodeData(statements[0]).opt_node.unwrap()) |value| out.returns_arena = f.mentionsArena(value);
}

const Local = struct {
    token: TokenIndex,
    /// The declaration, or a parameter's type: says what it was made from.
    declared: Node.Index,
    /// What `&name` and `name[a..b]` point at.
    storage: enum { other, stack_value, stack_array, stack_slice } = .other,
    /// For `stack_slice`, the variable it points into.
    target: ?Place = null,
    allocator: bool = false,
    param: ?u32 = null,
    /// An arena, or made from one; null until somebody asks.
    arena: ?bool = null,
};

/// A variable in stack memory.
const Place = struct { name: []const u8, token: TokenIndex };

const Freed = struct {
    path: []const u8,
    token: TokenIndex,
    /// It is a std list, whose `deinit` also frees `.items`.
    list: bool,

    fn covers(freed: Freed, path: []const u8) bool {
        if (!std.mem.startsWith(u8, path, freed.path)) return false;
        const rest = path[freed.path.len..];
        return rest.len == 0 or (freed.list and std.mem.eql(u8, rest, ".items"));
    }
};

/// Walks a whole body, keeping the locals and `defer`s of the open scopes. Zig
/// has no shadowing, so a name means one thing while its scope is open.
const Function = struct {
    tmp: Allocator,
    tree: *const Ast,
    options: Options,
    out: *Result,
    is_inline: bool,
    locals: std.StringArrayHashMapUnmanaged(Local) = .empty,
    freed: std.ArrayList(Freed) = .empty,
    depth: u32 = 0,

    pub fn visit(f: *Function, node: Node.Index) Allocator.Error!void {
        if (f.depth == max_depth) return;
        f.depth += 1;
        defer f.depth -= 1;
        const tree = f.tree;
        var buf: [2]Node.Index = undefined;
        if (tree.blockStatements(&buf, node)) |statements| return f.block(statements);
        switch (tree.nodeTag(node)) {
            .@"comptime" => return,
            .@"defer" => try f.noteFreed(tree.nodeData(node).node, tree.nodeMainToken(node)),
            .@"return" => if (tree.nodeData(node).opt_node.unwrap()) |value| try f.checkReturned(value, tree.nodeMainToken(node)),
            .call, .call_comma, .call_one, .call_one_comma => try f.noteCall(node),
            else => {},
        }
        try walk.eachChild(tree, node, f);
    }

    fn block(f: *Function, statements: []const Node.Index) Allocator.Error!void {
        const locals = f.locals.count();
        const freed = f.freed.items.len;
        defer f.locals.shrinkRetainingCapacity(locals);
        defer f.freed.shrinkRetainingCapacity(freed);
        for (statements, 1..) |statement, next| {
            try f.visit(statement);
            const decl = f.tree.fullVarDecl(statement) orelse continue;
            try f.checkAllocation(decl, statements[next..]);
            try f.noteLocal(decl, statement);
        }
    }

    // ---- what the locals are ------------------------------------------

    fn noteLocal(f: *Function, decl: Ast.full.VarDecl, node: Node.Index) !void {
        const tree = f.tree;
        const token = decl.ast.mut_token + 1;
        var local: Local = .{ .token = token, .declared = node };
        const init = decl.ast.init_node.unwrap();
        if (tree.tokenTag(decl.ast.mut_token) == .keyword_var) {
            if (decl.comptime_token == null) local.storage = if (f.isArray(decl)) .stack_array else .stack_value;
        } else if (init) |value| {
            // A `const` array may live in static memory, so only slices of a
            // `var` count.
            local.target = f.stackOrigin(value);
            if (local.target != null) local.storage = .stack_slice;
        }
        try f.locals.put(f.tmp, tree.tokenSlice(token), local);
    }

    fn isArray(f: *Function, decl: Ast.full.VarDecl) bool {
        const tree = f.tree;
        if (decl.ast.type_node.unwrap()) |t| return tree.fullArrayType(t) != null;
        var init = decl.ast.init_node.unwrap() orelse return false;
        // `[_]u8{0} ** 64`
        if (tree.nodeTag(init) == .array_mult) init = tree.nodeData(init).node_and_node[0];
        var buf: [2]Node.Index = undefined;
        const array = tree.fullArrayInit(&buf, init) orelse return false;
        const type_node = array.ast.type_expr.unwrap() orelse return false;
        return tree.fullArrayType(type_node) != null;
    }

    /// The local that the value of `node` points into, when that is stack memory.
    fn stackOrigin(f: *Function, node: Node.Index) ?Place {
        if (f.depth == max_depth) return null;
        f.depth += 1;
        defer f.depth -= 1;
        const tree = f.tree;
        const data = tree.nodeData(node);
        switch (tree.nodeTag(node)) {
            .grouped_expression => return f.stackOrigin(data.node_and_token[0]),
            .@"try" => return f.stackOrigin(data.node),
            .@"catch" => return f.stackOrigin(data.node_and_node[0]),
            .identifier => return f.localWith(node, .stack_slice),
            .address_of => {
                if (tree.nodeTag(data.node) == .array_access) return f.localWith(tree.nodeData(data.node).node_and_node[0], .stack_array);
                return f.localWith(data.node, .stack_value) orelse f.localWith(data.node, .stack_array);
            },
            else => {},
        }
        if (tree.fullSlice(node)) |slice| {
            return f.localWith(slice.ast.sliced, .stack_array) orelse f.localWith(slice.ast.sliced, .stack_slice);
        }
        var buf: [1]Node.Index = undefined;
        const call = tree.fullCall(&buf, node) orelse return null;
        if (call.ast.params.len == 0 or !isOneOf(calledName(tree, call), &buffer_printers)) return null;
        return f.stackOrigin(call.ast.params[0]);
    }

    fn localWith(f: *Function, node: Node.Index, storage: @FieldType(Local, "storage")) ?Place {
        if (f.tree.nodeTag(node) != .identifier) return null;
        const name = f.tree.getNodeSource(node);
        const local = f.locals.get(name) orelse return null;
        if (local.storage != storage) return null;
        return local.target orelse .{ .name = name, .token = local.token };
    }

    // ---- arenas and allocators ----------------------------------------

    fn noteCall(f: *Function, node: Node.Index) !void {
        var buf: [1]Node.Index = undefined;
        const call = f.tree.fullCall(&buf, node).?;
        if (call.ast.params.len == 0) return;
        const args = try f.tmp.alloc(Origin, call.ast.params.len);
        for (call.ast.params, args) |param, *arg| arg.* = f.origin(param);
        try f.out.calls.append(f.tmp, .{ .callee = call.ast.fn_expr, .args = args });
    }

    fn origin(f: *Function, node: Node.Index) Origin {
        const tree = f.tree;
        switch (tree.nodeTag(node)) {
            .identifier => {
                const name = tree.getNodeSource(node);
                if (f.mentionsArena(node)) return .arena;
                if (isOneOf(name, f.options.testing)) return .testing;
                const local = f.locals.get(name) orelse return .other;
                if (local.param) |index| return .{ .param = index };
                const decl = tree.fullVarDecl(local.declared) orelse return .other;
                const init = decl.ast.init_node.unwrap() orelse return .other;
                return if (isTestingAllocator(tree, init)) .testing else .other;
            },
            .field_access => {
                if (isTestingAllocator(tree, node)) return .testing;
                return if (f.mentionsArena(node)) .arena else .other;
            },
            .call_one, .call_one_comma => {
                if (f.mentionsArena(node)) return .arena;
                var buf: [1]Node.Index = undefined;
                const call = tree.fullCall(&buf, node).?;
                return if (call.ast.params.len == 0) .{ .getter = calledName(tree, call) } else .other;
            },
            else => return .other,
        }
    }

    fn isArenaName(f: *Function, name: []const u8) bool {
        if (std.ascii.indexOfIgnoreCase(name, "arena") != null) return true;
        return std.mem.eql(u8, name, "FixedBufferAllocator") or isOneOf(name, f.options.arenas);
    }

    /// Whether any name in this code is an arena or a local made from one.
    fn mentionsArena(f: *Function, node: Node.Index) bool {
        const tree = f.tree;
        var t = tree.firstToken(node);
        const last = tree.lastToken(node);
        while (t <= last) : (t += 1) {
            if (tree.tokenTag(t) != .identifier) continue;
            const name = tree.tokenSlice(t);
            if (f.isArenaName(name)) return true;
            if (tree.tokenTag(t - 1) == .period) {
                if (std.mem.eql(u8, name, "allocator") and isBuild(tree, t - 2)) return true;
                continue;
            }
            if (f.isArenaLocal(name)) return true;
        }
        return false;
    }

    fn isArenaLocal(f: *Function, name: []const u8) bool {
        const local = f.locals.getPtr(name) orelse return false;
        if (local.arena) |known| return known;
        if (f.depth == max_depth) return true;
        f.depth += 1;
        defer f.depth -= 1;
        // Its own declaration names it as well: no arena, as far as that goes.
        local.arena = false;
        const arena = f.mentionsArena(local.declared);
        local.arena = arena;
        return arena;
    }

    fn isList(f: *Function, node: Node.Index) bool {
        const tree = f.tree;
        const local = f.locals.get(tree.getNodeSource(node)) orelse return false;
        const declared = if (tree.fullVarDecl(local.declared)) |decl|
            decl.ast.type_node.unwrap() orelse decl.ast.init_node.unwrap() orelse return false
        else
            local.declared;
        // Only the type itself, `std.ArrayList` in `std.ArrayList(u8).empty`: a
        // struct may well have a list in one of its fields.
        var t = tree.firstToken(ungrouped(tree, declared));
        while (true) : (t += 1) switch (tree.tokenTag(t)) {
            .identifier => if (isOneOf(tree.tokenSlice(t), &list_types)) return true,
            .period, .asterisk, .keyword_try => {},
            else => return false,
        };
    }

    /// Whether this expression is an allocator that needs its memory released:
    /// it is named like one or is a parameter typed as one, and is no arena.
    fn isHeap(f: *Function, node: Node.Index) bool {
        const tree = f.tree;
        if (f.mentionsArena(node)) return false;
        const name = switch (tree.nodeTag(node)) {
            .identifier => tree.getNodeSource(node),
            .field_access => tree.tokenSlice(tree.nodeData(node).node_and_token[1]),
            else => {
                // `gpa_state.allocator()`
                var buf: [1]Node.Index = undefined;
                const call = tree.fullCall(&buf, node) orelse return false;
                return std.mem.eql(u8, calledName(tree, call), "allocator");
            },
        };
        if (std.ascii.indexOfIgnoreCase(name, "alloc") != null or std.ascii.indexOfIgnoreCase(name, "gpa") != null) return true;
        if (tree.nodeTag(node) != .identifier) return false;
        return if (f.locals.get(name)) |local| local.allocator else false;
    }

    // ---- the checks ---------------------------------------------------

    /// `const x = try gpa.alloc(...)` followed by a way out of the function
    /// that neither frees `x` nor has handed it over.
    fn checkAllocation(f: *Function, decl: Ast.full.VarDecl, rest: []const Node.Index) !void {
        if (f.options.is_main) return;
        const tree = f.tree;
        var init = decl.ast.init_node.unwrap() orelse return;
        switch (tree.nodeTag(init)) {
            .@"try" => init = tree.nodeData(init).node,
            .@"catch" => {
                const sides = tree.nodeData(init).node_and_node;
                if (!leaves(tree, sides[1])) return;
                init = sides[0];
            },
            else => return,
        }
        var buf: [1]Node.Index = undefined;
        const call = tree.fullCall(&buf, init) orelse return;
        const method = calledName(tree, call);
        const create = std.mem.eql(u8, method, "create");
        const allocator = if (isAllocMethod(tree, method, call.ast.params))
            receiver(tree, call) orelse return
        else if (isOneOf(method, &alloc_helpers)) helper: {
            const index = @intFromBool(std.mem.eql(u8, method, "replaceOwned"));
            if (index >= call.ast.params.len) return;
            break :helper call.ast.params[index];
        } else return;
        if (!f.isHeap(allocator)) return;

        const token = decl.ast.mut_token + 1;
        var tracker: Tracker = .{ .tree = tree, .name = tree.tokenSlice(token), .allocator = tree.getNodeSource(allocator) };
        const exit = try tracker.firstLeak(rest) orelse return;
        try f.out.leads.append(f.tmp, .{
            .kind = .missing_errdefer,
            .name = tracker.name,
            .at = token,
            .other = exit,
            .allocator = tracker.allocator,
            .release = if (create) "destroy" else "free",
            .storing = tracker.leaks_storing,
            .param = if (f.locals.get(tracker.allocator)) |local| local.param else null,
        });
    }

    /// Records what a `defer` releases, unless an arena makes that a no-op.
    fn noteFreed(f: *Function, node: Node.Index, token: TokenIndex) Allocator.Error!void {
        const tree = f.tree;
        var two: [2]Node.Index = undefined;
        var nested: [2]Node.Index = undefined;
        if (tree.blockStatements(&two, node)) |statements| {
            // Only what always runs: a nested block may be a branch.
            for (statements) |s| if (tree.blockStatements(&nested, s) == null) try f.noteFreed(s, token);
            return;
        }
        var one: [1]Node.Index = undefined;
        const call = tree.fullCall(&one, node) orelse return;
        const on = receiver(tree, call) orelse return;
        if (f.mentionsArena(on)) return;
        const method = calledName(tree, call);
        if (std.mem.eql(u8, method, "deinit")) {
            for (call.ast.params) |param| if (f.mentionsArena(param)) return;
            if (isPath(tree, on)) try f.freed.append(f.tmp, .{ .path = tree.getNodeSource(on), .token = token, .list = f.isList(on) });
        } else if (std.mem.eql(u8, method, "free") or std.mem.eql(u8, method, "destroy")) {
            if (call.ast.params.len != 1 or !isPath(tree, call.ast.params[0])) return;
            try f.freed.append(f.tmp, .{ .path = tree.getNodeSource(call.ast.params[0]), .token = token, .list = false });
        }
    }

    /// Looks through a returned value for memory that is gone once the
    /// function returns.
    fn checkReturned(f: *Function, node: Node.Index, at: TokenIndex) Allocator.Error!void {
        if (f.depth == max_depth) return;
        f.depth += 1;
        defer f.depth -= 1;
        const tree = f.tree;
        var buf: [2]Node.Index = undefined;
        if (tree.fullStructInit(&buf, node)) |init| {
            for (init.ast.fields) |value| try f.checkReturned(value, at);
            return;
        }
        if (tree.fullArrayInit(&buf, node)) |init| {
            for (init.ast.elements) |value| try f.checkReturned(value, at);
            return;
        }
        if (tree.fullSwitch(node)) |full| {
            for (full.ast.cases) |case| try f.checkReturned(tree.fullSwitchCase(case).?.ast.target_expr, at);
            return;
        }
        if (tree.fullIf(node)) |full| {
            try f.checkReturned(full.ast.then_expr, at);
            if (full.ast.else_expr.unwrap()) |e| try f.checkReturned(e, at);
            return;
        }
        switch (tree.nodeTag(node)) {
            .grouped_expression => return f.checkReturned(tree.nodeData(node).node_and_token[0], at),
            .@"orelse", .@"catch" => {
                try f.checkReturned(tree.nodeData(node).node_and_node[0], at);
                return f.checkReturned(tree.nodeData(node).node_and_node[1], at);
            },
            else => {},
        }
        if (!f.is_inline) if (f.stackOrigin(node)) |place| {
            try f.out.leads.append(f.tmp, .{ .kind = .returns_stack_memory, .name = place.name, .at = at, .other = place.token });
            return;
        };
        const base = if (tree.fullSlice(node)) |slice| slice.ast.sliced else node;
        if (!isPath(tree, base)) return;
        const path = tree.getNodeSource(base);
        for (f.freed.items) |freed| {
            if (!freed.covers(path)) continue;
            try f.out.leads.append(f.tmp, .{ .kind = .returns_freed, .name = path, .at = at, .other = freed.token });
            return;
        }
    }
};

/// Follows one allocation through the statements after it, in evaluation
/// order, to the first way out of the function that leaks it.
const Tracker = struct {
    tree: *const Ast,
    name: []const u8,
    /// What it was allocated from, as written.
    allocator: []const u8,
    /// Nothing else owns the memory yet, on the path being followed.
    live: bool = true,
    /// The path being followed has left the block (`return`, `break`, ...).
    ended: bool = false,
    /// How often the memory was freed or handed over, on any path.
    moves: u32 = 0,
    leak: ?TokenIndex = null,
    /// The leak is a container call that failed to take the memory.
    leaks_storing: bool = false,
    /// What the `catch` being followed calls the error.
    caught: []const u8 = "err",
    /// Inside a `defer`, where any method called on it may release it.
    deferred: bool = false,
    depth: u32 = 0,

    fn firstLeak(t: *Tracker, statements: []const Node.Index) Allocator.Error!?TokenIndex {
        for (statements) |s| {
            try t.visit(s);
            if (t.leak != null or !t.live or t.ended) break;
        }
        return t.leak;
    }

    pub fn visit(t: *Tracker, node: Node.Index) Allocator.Error!void {
        _ = try t.eval(node);
    }

    fn move(t: *Tracker) void {
        t.live = false;
        t.moves += 1;
    }

    fn exit(t: *Tracker, token: TokenIndex) void {
        if (t.live and !t.ended and t.leak == null) t.leak = token;
    }

    /// Follows `node` and says whether its value is, or holds, the memory.
    fn eval(t: *Tracker, node: Node.Index) Allocator.Error!bool {
        if (t.depth == max_depth) {
            t.move();
            return false;
        }
        t.depth += 1;
        defer t.depth -= 1;
        const tree = t.tree;
        const data = tree.nodeData(node);
        const token = tree.nodeMainToken(node);
        switch (tree.nodeTag(node)) {
            .identifier => return std.mem.eql(u8, tree.getNodeSource(node), t.name),
            .grouped_expression, .unwrap_optional => return t.eval(data.node_and_token[0]),
            .address_of => {
                const held = try t.eval(data.node);
                // `&x.node` keeps `x` reachable, as in an intrusive list.
                return held or t.isPartOf(data.node);
            },
            .@"nosuspend" => return t.eval(data.node),
            .field_access => {
                const held = try t.eval(data.node_and_token[0]);
                return held and std.mem.eql(u8, tree.tokenSlice(data.node_and_token[1]), "ptr");
            },
            .@"try" => {
                var buf: [1]Node.Index = undefined;
                const call = tree.fullCall(&buf, ungrouped(tree, data.node)) orelse {
                    try t.visit(data.node);
                    t.exit(token);
                    return false;
                };
                const taken = try t.evalCall(call);
                // A failed assertion ends the test; its leaks don't matter.
                if (isAssertion(tree, call)) return false;
                t.exitCall(token, taken);
                return false;
            },
            .@"catch" => return t.evalCatch(node),
            .@"orelse" => {
                const held = try t.eval(data.node_and_node[0]);
                return try t.branches(&.{data.node_and_node[1]}, true) or held;
            },
            .assign => {
                const target = data.node_and_node[0];
                // Reassigned: what the name means from here on is unclear.
                if (try t.eval(target)) t.move();
                const discard = std.mem.eql(u8, tree.getNodeSource(target), "_");
                if (try t.eval(data.node_and_node[1]) and !discard) t.move();
                return false;
            },
            // `x ++ y`, or a pointer packed with a tag, still holds it.
            .array_cat, .array_mult, .bit_or, .bit_xor, .add, .sub => {
                const left = try t.eval(data.node_and_node[0]);
                return try t.eval(data.node_and_node[1]) or left;
            },
            .assign_destructure => {
                const full = tree.assignDestructure(node);
                var kept = false;
                for (full.ast.variables) |target| {
                    if (try t.eval(target)) t.move();
                    if (!std.mem.eql(u8, tree.getNodeSource(target), "_")) kept = true;
                }
                if (try t.eval(full.ast.value_expr) and kept) t.move();
                return false;
            },
            .@"return" => return t.evalReturn(data.opt_node.unwrap(), token),
            .@"break", .@"continue" => {
                if (data.opt_token_and_opt_node[1].unwrap()) |value| if (try t.eval(value)) t.move();
                t.ended = true;
                return false;
            },
            .unreachable_literal => {
                t.ended = true;
                return false;
            },
            // It covers the exits after it if it releases the memory or gives
            // it to a function that may. Logging `x.len` does neither.
            .@"defer", .@"errdefer" => {
                const before = t.moves;
                const outer = t.deferred;
                t.deferred = true;
                try walk.eachChild(tree, node, t);
                t.deferred = outer;
                // Also if it was only in a branch: `errdefer if (!moved) ...`
                // is how code keeps track of who owns it.
                if (t.moves != before) t.live = false;
                return false;
            },
            .@"comptime" => {
                if (t.isNamedIn(node)) t.move();
                return false;
            },
            else => return t.evalFull(node),
        }
    }

    /// The node kinds std has a `full` accessor for.
    fn evalFull(t: *Tracker, node: Node.Index) Allocator.Error!bool {
        const tree = t.tree;
        var one: [1]Node.Index = undefined;
        var two: [2]Node.Index = undefined;
        if (tree.fullCall(&one, node)) |call| {
            const taken = try t.evalCall(call);
            if (taken == .stored) t.move();
            return taken == .part;
        }
        if (tree.builtinCallParams(&two, node)) |params| return t.evalBuiltin(tree.tokenSlice(tree.nodeMainToken(node)), params);
        if (tree.fullStructInit(&two, node)) |init| return t.any(init.ast.fields);
        if (tree.fullArrayInit(&two, node)) |init| return t.any(init.ast.elements);
        if (tree.fullSlice(node)) |slice| {
            const held = try t.eval(slice.ast.sliced);
            try t.visit(slice.ast.start);
            if (slice.ast.end.unwrap()) |end| try t.visit(end);
            return held;
        }
        if (tree.fullVarDecl(node)) |decl| {
            // Under a second name we no longer follow it.
            if (decl.ast.init_node.unwrap()) |init| if (try t.eval(init)) t.move();
            return false;
        }
        if (tree.fullIf(node)) |full| {
            const outer = t.caught;
            defer t.caught = outer;
            if (full.error_token) |e| {
                t.caught = tree.tokenSlice(e);
                if (tree.fullCall(&one, ungrouped(tree, full.ast.cond_expr))) |call| {
                    const taken = try t.evalCall(call);
                    // `if (list.append(gpa, x)) |_| {} else |e| ...`
                    if (taken == .stored) return t.failed(full.ast.else_expr.unwrap().?, taken);
                } else try t.visit(full.ast.cond_expr);
            } else try t.visit(full.ast.cond_expr);
            const else_expr = full.ast.else_expr.unwrap() orelse return t.branches(&.{full.ast.then_expr}, true);
            return t.branches(&.{ full.ast.then_expr, else_expr }, false);
        }
        if (tree.fullSwitch(node)) |full| {
            try t.visit(full.ast.condition);
            const before = t.moves;
            const held = try t.branches(full.ast.cases, false);
            // `continue :sw` goes on in another case.
            if (full.label_token != null) t.join(before);
            return held;
        }
        if (tree.fullSwitchCase(node)) |case| return t.eval(case.ast.target_expr);
        if (tree.blockStatements(&two, node)) |statements| {
            const brace = tree.nodeMainToken(node);
            const labeled = brace > 0 and tree.tokenTag(brace - 1) == .colon;
            const before = t.moves;
            for (statements) |s| {
                if (t.ended) break;
                try t.visit(s);
            }
            if (labeled) t.join(before);
            return false;
        }
        if (tree.fullWhile(node) != null or tree.fullFor(node) != null) {
            const before = t.moves;
            const outer = t.caught;
            defer t.caught = outer;
            if (tree.fullWhile(node)) |full| if (full.error_token) |e| {
                t.caught = tree.tokenSlice(e);
            };
            // Each part once: nested ones would double the work per level.
            if (tree.fullFor(node)) |full| {
                for (full.ast.inputs) |input| {
                    // `for ([_][]u8{ x, y }) |s|` gives it a second name.
                    if (try t.eval(input) and isArrayLiteral(tree, input)) t.move();
                }
                try t.visit(full.ast.then_expr);
                if (full.ast.else_expr.unwrap()) |e| try t.visit(e);
            } else try walk.eachChild(tree, node, t);
            t.join(before);
            return false;
        }
        try walk.eachChild(tree, node, t);
        return false;
    }

    /// After a loop or a labeled block, which `break` can leave from anywhere:
    /// the memory is only still ours if no path inside gave it away.
    fn join(t: *Tracker, moves_before: u32) void {
        t.ended = false;
        if (t.moves != moves_before) t.live = false;
    }

    /// Follows alternatives from the same starting point. Afterwards the memory
    /// is ours only if every path that carries on still has it.
    fn branches(t: *Tracker, nodes: []const Node.Index, may_skip: bool) Allocator.Error!bool {
        const live = t.live;
        const ended = t.ended;
        var live_after = true;
        var ended_after = !may_skip or ended;
        if (may_skip) live_after = live;
        var held = false;
        for (nodes) |n| {
            t.live = live;
            t.ended = ended;
            if (try t.eval(n)) held = true;
            if (t.ended) continue;
            ended_after = false;
            live_after = live_after and t.live;
        }
        t.live = live_after;
        t.ended = ended_after;
        return held;
    }

    fn any(t: *Tracker, nodes: []const Node.Index) Allocator.Error!bool {
        var held = false;
        for (nodes) |n| {
            if (try t.eval(n)) held = true;
        }
        return held;
    }

    /// What a call did with the memory.
    const Taken = enum {
        /// Nothing, or it is assumed to own it from now on.
        done,
        /// It keeps it if, and only if, it succeeds.
        stored,
        /// It was a method of the memory; the result may point back at it.
        part,
    };

    /// Any call this file doesn't know that is given the memory is assumed to
    /// own it from then on, also if it fails.
    fn evalCall(t: *Tracker, call: Ast.full.Call) Allocator.Error!Taken {
        const name = calledName(t.tree, call);
        var part = false;
        if (receiver(t.tree, call)) |on| {
            part = try t.eval(on);
            if (part and (t.deferred or isOneOf(name, &release_methods))) t.move();
        }
        var held = false;
        var listed = false;
        for (call.ast.params) |param| if (try t.eval(param)) {
            held = true;
            // `dupe(*T, &.{x})`
            if (isArrayLiteral(t.tree, param)) listed = true;
        };
        if (!held) return if (part) .part else .done;
        if (listed and isOneOf(name, &copy_methods)) return .stored;
        if (isOneOf(name, &borrow_methods)) return .done;
        if (isOneOf(name, &store_methods)) return .stored;
        t.move();
        return .done;
    }

    /// The error of a call leaves the function: the memory leaks if it is
    /// still ours then. Without the error it is the container's.
    fn exitCall(t: *Tracker, token: TokenIndex, taken: Taken) void {
        const found = t.leak != null;
        t.exit(token);
        if (taken != .stored) return;
        if (!found and t.leak != null) t.leaks_storing = true;
        t.move();
    }

    /// `call() catch |e| ...`: the handler runs only if the call failed, so
    /// what the call would have stored is still ours in there.
    fn evalCatch(t: *Tracker, node: Node.Index) Allocator.Error!bool {
        const tree = t.tree;
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        var buf: [1]Node.Index = undefined;
        var taken: Taken = .done;
        var held = false;
        if (tree.fullCall(&buf, ungrouped(tree, lhs))) |call| {
            taken = try t.evalCall(call);
            held = taken == .part;
        } else held = try t.eval(lhs);

        const outer = t.caught;
        defer t.caught = outer;
        const pipe = tree.nodeMainToken(node) + 1;
        if (tree.tokenTag(pipe) == .pipe) t.caught = tree.tokenSlice(pipe + 1);
        return try t.failed(rhs, taken) or held;
    }

    /// Follows what runs only if a call failed. If the call would have stored
    /// the memory, it is the container's afterwards.
    fn failed(t: *Tracker, handler: Node.Index, taken: Taken) Allocator.Error!bool {
        const found = t.leak != null;
        const held = try t.branches(&.{handler}, true);
        if (taken == .stored) {
            if (!found and t.leak != null) t.leaks_storing = true;
            t.move();
        }
        return held;
    }

    fn evalReturn(t: *Tracker, returned: ?Node.Index, token: TokenIndex) Allocator.Error!bool {
        const tree = t.tree;
        if (returned) |value| {
            if (try t.returnedStore(value)) |taken|
                t.exitCall(token, taken)
            else if (try t.eval(value)) t.move();
            if (tree.nodeTag(value) == .error_value or std.mem.eql(u8, tree.getNodeSource(value), t.caught)) t.exit(token);
        }
        t.ended = true;
        return false;
    }

    /// `return list.append(gpa, x)`. Without the allocator it may be a container
    /// that can't fail, such as a linked list.
    fn returnedStore(t: *Tracker, value: Node.Index) Allocator.Error!?Taken {
        var buf: [1]Node.Index = undefined;
        const call = t.tree.fullCall(&buf, ungrouped(t.tree, value)) orelse return null;
        if (!isOneOf(calledName(t.tree, call), &store_methods)) return null;
        if (call.ast.params.len < 2 or !std.mem.eql(u8, t.tree.getNodeSource(call.ast.params[0]), t.allocator)) return null;
        return try t.evalCall(call);
    }

    /// `x.a.b`, `x.*.a` or `x[1].c`: a place inside the memory.
    fn isPartOf(t: *Tracker, node: Node.Index) bool {
        const tree = t.tree;
        var n = node;
        while (true) switch (tree.nodeTag(n)) {
            .deref => n = tree.nodeData(n).node,
            .grouped_expression, .field_access => n = tree.nodeData(n).node_and_token[0],
            .array_access => n = tree.nodeData(n).node_and_node[0],
            else => return tree.nodeTag(n) == .identifier and std.mem.eql(u8, tree.getNodeSource(n), t.name),
        };
    }

    fn evalBuiltin(t: *Tracker, name: []const u8, params: []const Node.Index) Allocator.Error!bool {
        if (std.mem.startsWith(u8, name, "@mem") and params.len == 2) {
            try t.visit(params[0]);
            // Copies what it points at, unless it stores the pointer itself:
            // `@memcpy(out, &[_][]u8{x})`, `@memset(out, x)`.
            const from = try t.eval(params[1]);
            if (from and (std.mem.eql(u8, name, "@memset") or isArrayLiteral(t.tree, params[1]))) t.move();
            return false;
        }
        if ((std.mem.startsWith(u8, name, "@atomic") or std.mem.startsWith(u8, name, "@cmpxchg")) and params.len > 2) {
            // The second argument is where it writes, the rest what it writes.
            try t.visit(params[1]);
            if (try t.any(params[2..])) t.move();
            return false;
        }
        const held = try t.any(params);
        if (std.mem.eql(u8, name, "@panic")) t.ended = true;
        if (held and std.mem.eql(u8, name, "@call")) t.move();
        // Casts pass it on.
        return held;
    }

    fn isNamedIn(t: *Tracker, node: Node.Index) bool {
        const tree = t.tree;
        var i = tree.firstToken(node);
        const last = tree.lastToken(node);
        while (i <= last) : (i += 1) {
            if (tree.tokenTag(i) == .identifier and tree.tokenTag(i - 1) != .period and std.mem.eql(u8, tree.tokenSlice(i), t.name)) return true;
        }
        return false;
    }
};

/// The last name of what is called: `alloc` in `self.gpa.alloc(...)`.
fn calledName(tree: *const Ast, call: Ast.full.Call) []const u8 {
    const callee = call.ast.fn_expr;
    return switch (tree.nodeTag(callee)) {
        .identifier => tree.getNodeSource(callee),
        .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
        else => "",
    };
}

/// `testing.expect(...)`, or one of its names on its own. A parser's
/// `p.expect(.comma)` is no assertion.
fn isAssertion(tree: *const Ast, call: Ast.full.Call) bool {
    const name = calledName(tree, call);
    const on = receiver(tree, call) orelse return isOneOf(name, &assertions);
    return std.mem.startsWith(u8, name, "expect") and std.mem.endsWith(u8, tree.getNodeSource(on), "testing");
}

/// `self.gpa` in `self.gpa.alloc(...)`.
fn receiver(tree: *const Ast, call: Ast.full.Call) ?Node.Index {
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    return tree.nodeData(call.ast.fn_expr).node_and_token[0];
}

fn isAllocMethod(tree: *const Ast, name: []const u8, args: []const Node.Index) bool {
    for (alloc_methods) |method| {
        if (!std.mem.eql(u8, method[0], name)) continue;
        if (args.len != method[1]) return false;
        return switch (tree.nodeTag(args[0])) {
            // The first argument is a type.
            .enum_literal, .number_literal, .string_literal => false,
            else => true,
        };
    }
    return false;
}

/// By convention `b`, and a `step.owner`, is a std.Build: its allocator is an arena.
fn isBuild(tree: *const Ast, token: TokenIndex) bool {
    const name = tree.tokenSlice(token);
    if (std.mem.eql(u8, name, "b")) return true;
    return std.mem.eql(u8, name, "owner") and tree.tokenTag(token - 1) == .period and std.mem.eql(u8, tree.tokenSlice(token - 2), "step");
}

/// Whether this handler of a failed allocation never carries on after it.
fn leaves(tree: *const Ast, node: Node.Index) bool {
    var buf: [2]Node.Index = undefined;
    const last = if (tree.blockStatements(&buf, node)) |statements|
        if (statements.len > 0) statements[statements.len - 1] else return false
    else
        node;
    return switch (tree.nodeTag(last)) {
        .@"return", .@"continue", .unreachable_literal => true,
        // `break :blk fallback` carries on with another value.
        .@"break" => tree.nodeData(last).opt_token_and_opt_node[1] == .none,
        else => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(last)), "@panic"),
    };
}

/// `[_]T{ ... }`, `.{ ... }` or a pointer to one.
/// `testing.allocator`, `std.testing.allocator`
pub fn isTestingAllocator(tree: *const Ast, node: Node.Index) bool {
    return std.mem.endsWith(u8, tree.getNodeSource(node), "testing.allocator");
}

fn isArrayLiteral(tree: *const Ast, node: Node.Index) bool {
    const value = if (tree.nodeTag(node) == .address_of) tree.nodeData(node).node else node;
    var buf: [2]Node.Index = undefined;
    return tree.fullArrayInit(&buf, value) != null;
}

/// `a` in `((a))`.
fn ungrouped(tree: *const Ast, node: Node.Index) Node.Index {
    var n = node;
    while (tree.nodeTag(n) == .grouped_expression) n = tree.nodeData(n).node_and_token[0];
    return n;
}

/// `a` or `a.b.c`.
fn isPath(tree: *const Ast, node: Node.Index) bool {
    var n = node;
    while (tree.nodeTag(n) == .field_access) n = tree.nodeData(n).node_and_token[0];
    return tree.nodeTag(n) == .identifier;
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

// ---- tests ------------------------------------------------------------------

/// Expects these leads (`kind name`, in order) in a function with this body.
fn expectLeads(expected: []const []const u8, body: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try std.fmt.allocPrintSentinel(arena, "fn f(gpa: Allocator, ally: std.mem.Allocator, fixed: *std.heap.FixedBufferAllocator, list: *List, input: []const u8) !void {{\n{s}\n}}", .{body}, 0);
    const tree = try Ast.parse(arena, source, .zig);
    try std.testing.expectEqual(@as(usize, 0), tree.errors.len);
    var buf: [1]Node.Index = undefined;
    const node = tree.rootDecls()[0];
    var result: Result = .{};
    try scanFunction(arena, &tree, tree.fullFnProto(&buf, node).?, tree.nodeData(node).node_and_node[1], .{ .arenas = &.{"tmp_alloc"} }, &result);

    var found: std.ArrayList([]const u8) = .empty;
    for (result.leads.items) |l| try found.append(arena, try std.fmt.allocPrint(arena, "{t} {s}", .{ l.kind, l.name }));
    errdefer std.debug.print("body:\n{s}\n", .{body});
    try std.testing.expectEqual(expected.len, found.items.len);
    for (expected, found.items) |e, actual| try std.testing.expectEqualStrings(e, actual);
}

test "missing_errdefer: an error between the allocation and its owner is reported" {
    const leaks = [_][]const u8{
        "const x = try gpa.alloc(u8, 4); const y = try gpa.alloc(u8, 4); return .{ x, y };",
        // The parameter's type says it allocates, not its name.
        "const x = try ally.create(T); try x.start(); return x;",
        "const x = try gpa.dupe(u8, input); try list.append(gpa, x);",
        "const x = try gpa.alloc(u8, 4); try file.readAll(x); return x;",
        "const x = try std.fmt.allocPrint(gpa, \"{s}\", .{input}); if (input.len > 3) return error.TooLong; return x;",
        "const x = gpa.alloc(u8, 4) catch return error.OutOfMemory; check() catch |err| return err; return x;",
        // The struct is never finished when the second `try` fails.
        "const x = try gpa.alloc(u8, 4); return .{ .a = x, .b = try gpa.alloc(u8, 4) };",
        "const x = try gpa.alloc(u8, 4); for (input) |c| { try check(c); } return x;",
        "const x = try gpa.alloc(u8, 4); switch (input.len) { 0 => try check(), else => {} } return x;",
        // Freed on one path that leaves; still ours on the other.
        "const x = try gpa.alloc(u8, 4); if (bad) { gpa.free(x); return error.Bad; } try check(); return x;",
        "while (more()) { const x = try gpa.alloc(u8, 4); try check(); gpa.free(x); }",
        "const x = try gpa.alloc(u8, 4); @memcpy(x, input); x[0] = try check(); return x;",
        // Only the success of `append` takes it.
        "const x = try gpa.alloc(u8, 4); list.append(gpa, x) catch |e| return e;",
        "const x = try gpa.alloc(u8, 4); list.append(gpa, x) catch return error.OutOfMemory;",
        "const x = try gpa.alloc(u8, 4); check() catch |e| return e; return x;",
        "const x = try gpa.alloc(u8, 4); (list.append(gpa, x)) catch |e| return e;",
        "const x = try gpa.alloc(u8, 4); try (list.append(gpa, x));",
        "const x = gpa.alloc(u8, 4) catch { log(); return error.Bad; }; try check(); return x;",
        "const x = gpa.alloc(u8, 4) catch @panic(\"OOM\"); try check(); return x;",
        "const x = try gpa.alloc(u8, 4); if (check()) |_| {} else |e| return e; return x;",
        // A copy leaves the original where it was.
        "const x = try gpa.alloc(u8, 4); self.name = try gpa.dupe(u8, x); gpa.free(x);",
        // Reading it is no cleanup.
        "const x = try gpa.alloc(u8, 4); errdefer std.log.err(\"{d}\", .{x.len}); try check(); return x;",
        "const x = try gpa.alloc(u8, 4); self.name = try std.fmt.allocPrintZ(gpa, \"{s}\", .{x}); gpa.free(x);",
        "const x = try gpa.alloc(u8, 4); return list.append(gpa, x);",
        "const x = try gpa.alloc(u8, 4); if (list.append(gpa, x)) |_| {} else |e| return e;",
        "const x = try gpa.create(T); try list.appendSlice(gpa, &.{x}); try check();",
        "const x = try gpa.alloc(u8, 4); while (next()) |_| {} else |e| return e; return x;",
        // Any struct can have an `owner`.
        "const alloc = owner.allocator; const x = try alloc.alloc(u8, 4); try check(); return x;",
        // Writing into it hands nothing over.
        "const x = try gpa.alloc(u8, 4); @memcpy(x, &[_]u8{ 1, 2, 3, 4 }); try check(); return x;",
        "const x = try gpa.alloc(u8, 4); _ = @atomicLoad(u8, &x[0], .monotonic); try check(); return x;",
        "const x = try gpa.create(T); @atomicStore(u32, &x.refs, 1, .monotonic); try check(); return x;",
        "while (more()) { const x = gpa.alloc(u8, 4) catch break; try check(); gpa.free(x); }",
        // A parser's method, not an assertion.
        "const x = try gpa.create(T); x.lhs = try p.expectToken(.l_paren); return x;",
        "const x = try gpa.create(T); x.lhs = try p.expect(.l_paren); return x;",
        "const x = try std.mem.replaceOwned(u8, gpa, input, a, b); try check(); return x;",
    };
    for (leaks) |body| try expectLeads(&.{"missing_errdefer x"}, body);
}

test "missing_errdefer: freed, handed over or arena memory is not reported" {
    const fine = [_][]const u8{
        "const x = try gpa.alloc(u8, 4); errdefer gpa.free(x); try check(); return x;",
        "const x = try gpa.alloc(u8, 4); defer gpa.free(x); try check();",
        "const x = try gpa.alloc(u8, 4); return x;",
        "const x = try gpa.alloc(u8, 4); gpa.free(x); try check();",
        "const x = try gpa.alloc(u8, 4); try testing.expect(x.len == 4); gpa.free(x);",
        "const x = try gpa.alloc(u8, 4); self.buf = x; try check();",
        "const x = try gpa.alloc(u8, 4); list.appendAssumeCapacity(x); try check();",
        // Unknown functions may take it, also when they fail.
        "const x = try gpa.alloc(u8, 4); try adopt(x); try check();",
        "const x = try gpa.create(T); x.deinit(); try check();",
        "const x = try gpa.alloc(u8, 4); list.append(gpa, x) catch |err| { gpa.free(x); return err; }; try check();",
        "const x = try gpa.alloc(u8, 4); const y = x[0..2]; try check(); return y;",
        "const x = try gpa.alloc(u8, 4); if (a) { gpa.free(x); } else { list.x = x; } try check();",
        "const x = try gpa.alloc(u8, 4); while (true) { if (a) { list.x = x; break; } } try check();",
        "const x = try gpa.alloc(u8, 4); const y = blk: { break :blk x; }; try check(); return y;",
        "const x = try gpa.alloc(u8, 4); check() catch |err| { gpa.free(x); return err; }; return x;",
        "var state = std.heap.ArenaAllocator.init(gpa); const alloc = state.allocator(); const x = try alloc.alloc(u8, 4); try check(); return x;",
        "const x = try self.arena.dupe(u8, input); try check(); return x;",
        "const x = try tmp_alloc.dupe(u8, input); try check(); return x;",
        "const x = try fixed.allocator().alloc(u8, 4); try check(); return x;",
        "const x = try b.allocator.dupe(u8, input); try check(); return x;",
        "const alloc = b.allocator; const x = try alloc.dupe(u8, input); try check(); return x;",
        "const x = try std.mem.join(arena, alloc_sep, parts); try check(); return x;",
        "const alloc = step.owner.allocator; const x = try alloc.dupe(u8, input); try check(); return x;",
        // Other threads can reach it.
        "const x = try gpa.create(T); @atomicStore(?*T, &head, x, .release); try check();",
        "const x = try gpa.create(T); _ = @cmpxchgStrong(?*T, &head, null, x, .release, .monotonic); try check();",
        "const x = try gpa.create(T); self.tagged = @intFromPtr(x) | 1; try check();",
        "const x = try gpa.alloc(u8, 4); @memcpy(out, &[_][]u8{x}); try check();",
        "const x = try gpa.create(T); @memset(slots, x); try check();",
        // The copy holds the pointer.
        "const x = try gpa.create(T); q.nodes = gpa.dupe(*T, &.{x}) catch |err| { gpa.destroy(x); return err; }; try check();",
        "const x = try gpa.create(T); q.list.appendSlice(gpa, &.{x}) catch |err| { gpa.destroy(x); return err; }; try check();",
        "const x = try gpa.create(T); q.table = [_]*T{x} ** 4; try check();",
        "const x = try gpa.create(T); if (list.append(gpa, x)) |_| {} else |e| { gpa.destroy(x); return e; } try check();",
        // This `append` may be one that can't fail.
        "const x = try gpa.create(T); return queue.append(x);",
        "const x = try gpa.create(T); x.decRef(); try check();",
        "const x = try gpa.create(T); sw: switch (s) { .a => { q.x = x; continue :sw .b; }, .b => {} } try check();",
        // Not always from the allocator.
        "const x = gpa.alloc(u8, 4) catch blk: { log(); break :blk &fallback; }; try check(); return x;",
        // An ownership flag. That it could also be a mistake can't be seen.
        "const x = try gpa.alloc(u8, 4); errdefer if (!moved) gpa.free(x); try check(); q.x = x; moved = true; try check();",
        "const x = try gpa.create(T); errdefer { defer log(); x.giveBack(); } try check(); return x;",
        // Reachable through a part of it, a second name or its own method.
        "const x = try gpa.create(T); q.list.append(&x.node); try check();",
        "const x = try gpa.create(T); q.head = &x.*.node; try check();",
        "const x = try gpa.alloc(u8, 4); q.a, q.b = .{ x, 1 }; try check();",
        "const x = try gpa.alloc(u8, 4); const a, const c = .{ x, 1 }; try check(); return .{ a, c };",
        "const x = try gpa.create(T); q.setHandler(x.handler()); try check();",
        "const x = try gpa.create(T); const h = x.handler(); q.h = h; try check();",
        "const x = try gpa.alloc(u8, 4); for ([_][]u8{x}) |s| q.a = s; try check();",
        "const x = try gpa.create(T); errdefer x.giveBack(); try check(); return x;",
        "const x = try gpa.alloc(u8, 4); errdefer { log(); gpa.free(x); } try check(); return x;",
        "const x = try gpa.alloc(u8, 4); try std.testing.expectEqual(4, x.len); gpa.free(x);",
        "const x = try gpa.alloc(u8, 4); try expectEqual(4, x.len); gpa.free(x);",
        // Not allocators.
        "const x = try self.reg_alloc.alloc(.gpr); try check(); return x;",
        "const x = try self.id_allocator.create(.node); try check(); return x;",
        "const x = try factory.create(T); try check(); return x;",
        "const x = try path.join(input, input); try check(); return x;",
    };
    for (fine) |body| try expectLeads(&.{}, body);
}

test "returns_freed: what a defer frees is reported, copies and arenas are not" {
    try expectLeads(&.{"returns_freed x"}, "const x = try gpa.alloc(u8, 4); defer gpa.free(x); return x;");
    try expectLeads(&.{"returns_freed x"}, "const x = try gpa.alloc(u8, 4); defer { log(); gpa.free(x); } return x[0..2];");
    try expectLeads(&.{"returns_freed x"}, "const x = try gpa.create(T); defer gpa.destroy(x); return .{ .node = x };");
    try expectLeads(&.{"returns_freed out.items"}, "var out: std.ArrayList(u8) = .empty; defer out.deinit(gpa); return out.items;");
    try expectLeads(&.{"returns_freed x"}, "const x = try gpa.alloc(u8, 4); defer { gpa.free(\n x,\n ); } return .{ x, 1 };");
    try expectLeads(&.{"returns_freed x"}, "const x = try gpa.alloc(u8, arena_len); defer gpa.free(x); return x;");
    try expectLeads(&.{"returns_freed out.items"}, "var out = try std.ArrayList(u8).initCapacity(gpa, 4); defer out.deinit(gpa); return out.items;");
    try expectLeads(&.{"returns_freed out.items"}, "var out = (std.ArrayList(u8).empty); defer out.deinit(gpa); return out.items;");
    try expectLeads(&.{"returns_freed self.buf"}, "defer gpa.free(self.buf); if (a) return self.buf;");

    const fine = [_][]const u8{
        "const x = try gpa.alloc(u8, 4); errdefer gpa.free(x); return x;",
        "const x = try gpa.alloc(u8, 4); defer gpa.free(x); return x.len;",
        "const x = try gpa.alloc(u8, 4); defer gpa.free(x); return gpa.dupe(u8, x);",
        "var out: List = .empty; defer out.deinit(gpa); return out.toOwnedSlice(gpa);",
        "var out: List = .empty; defer out.deinit(gpa); return out.items.len;",
        "var out: std.ArrayList(u8) = .empty; defer out.deinit(arena); return out.items;",
        "var out = std.ArrayList(u8).init(arena); defer out.deinit(); return out.items;",
        // Who knows what this `deinit` frees.
        "const view: View = .{ .items = input }; defer view.deinit(gpa); return view.items;",
        "const view: ArrayListView = .{ .items = input }; defer view.deinit(gpa); return view.items;",
        "var view = View{ .items = input, .owned = std.ArrayList(u8).empty }; defer view.deinit(gpa); return view.items;",
        // The defer's scope is over.
        "{ const x = try gpa.alloc(u8, 4); defer gpa.free(x); } return x;",
        "defer if (failed) gpa.free(x); return x;",
        "defer { if (failed) { gpa.free(x); } } return x;",
    };
    for (fine) |body| try expectLeads(&.{}, body);
}

test "returns_stack_memory: pointers into a local var are reported, values are not" {
    const dangling = [_][]const u8{
        "var x: [16]u8 = undefined; return &x;",
        "var x: [16]u8 = undefined; return x[0..4];",
        "var x = [_]u8{0} ** 16; return &x[2];",
        "var x: Thing = .{}; return &x;",
        "var x: [16]u8 = undefined; const s = x[0..4]; return s;",
        "var x: [16]u8 = undefined; return std.fmt.bufPrint(&x, \"{d}\", .{1});",
        "var x: [16]u8 = undefined; const s = try std.fmt.bufPrint(&x, \"{d}\", .{1}); return .{ .name = s };",
        "var x: [16]u8 = undefined; return if (a) x[0..4] else input;",
        "var x: [16]u8 = undefined; return .{ x[0..4], 1 };",
        "var x: [16]u8 = undefined; return switch (a) { 0 => x[0..4], else => input };",
        "var x: [16]u8 = undefined; return maybe catch x[0..4];",
    };
    for (dangling) |body| try expectLeads(&.{"returns_stack_memory x"}, body);

    const fine = [_][]const u8{
        "var x: [16]u8 = undefined; return x;",
        "var x: [16]u8 = undefined; return x[0..4].*;",
        "var x: [16]u8 = undefined; return x[2];",
        "var x: []u8 = input; return x[0..4];",
        // A constant array can live in static memory.
        "const x = [_]u8{ 1, 2 }; return &x;",
        "var x: [16]u8 = undefined; return parse(&x);",
        "var x: *Thing = input; return &x.field;",
        "var x: [16]u8 = undefined; return gpa.dupe(u8, x[0..4]);",
        "{ var x: [4]u8 = undefined; use(&x); } for (input) |x| return x[0..2];",
    };
    for (fine) |body| try expectLeads(&.{}, body);
}

test "main and inline functions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try Ast.parse(arena,
        \\pub fn main() !void { const x = try gpa.alloc(u8, 4); try check(); gpa.free(x); }
        \\inline fn frame() []u8 { var x: [4]u8 = undefined; return &x; }
    , .zig);
    var result: Result = .{};
    for (tree.rootDecls()) |node| {
        var buf: [1]Node.Index = undefined;
        try scanFunction(arena, &tree, tree.fullFnProto(&buf, node).?, tree.nodeData(node).node_and_node[1], .{ .is_main = true }, &result);
    }
    try std.testing.expectEqual(@as(usize, 0), result.leads.items.len);
}

test "long chains don't overflow the stack" {
    // The parser takes these in a loop, so nothing before us bounds them.
    try expectLeads(&.{}, "const x = a" ++ " catch a" ** 20_000 ++ "; return a" ++ " catch a" ** 20_000 ++ ";");
    try expectLeads(&.{}, "const x = try gpa.alloc(u8, 4); y = a" ++ " ++ a" ** 20_000 ++ "; try check(); return x;");
}

test "nested literals are followed once per level" {
    // Following a part twice would take 2^40 steps here.
    try expectLeads(&.{"missing_errdefer x"}, "const x = try gpa.create(T); _ = gpa.dupe(*T, " ++ "&.{ y, gpa.dupe(*T, " ** 40 ++ "z" ++ ") }" ** 40 ++ "); try check(); return x;");
    try expectLeads(&.{"missing_errdefer x"}, "const x = try gpa.create(T); " ++ "for ([_]u8{ b: { " ** 40 ++ "g();" ++ " break :b 1; } }) |_| {}" ** 40 ++ " try check(); return x;");
}
