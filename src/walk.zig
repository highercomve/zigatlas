//! std.zig.Ast utilities that std itself lacks: a generic walk over a node's
//! direct children, and a version-proof wrapper around `Ast.parse`.
const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

/// Parses with error recovery. The options type moved after 0.16: the mode
/// became a struct field instead of the last argument.
pub fn parseAst(gpa: Allocator, source: [:0]const u8) Allocator.Error!Ast {
    if (comptime @hasDecl(Ast, "ParseOptions")) {
        return Ast.parse(gpa, source, .{ .recover = true, .mode = .zig });
    } else {
        return Ast.parse(gpa, source, .zig);
    }
}

/// `x ** y`: 0.16 gives it its own tag, newer versions parse it as a plain
/// `*` whose main token is the second of two consecutive asterisks.
pub fn isArrayMult(tree: *const Ast, node: Node.Index) bool {
    if (comptime @hasField(Node.Tag, "array_mult")) return tree.nodeTag(node) == .array_mult;
    if (tree.nodeTag(node) != .mul) return false;
    const t = tree.nodeMainToken(node);
    return t > 0 and tree.tokenTag(t - 1) == .asterisk;
}

/// `x ++ y`: the tag was renamed after 0.17.
pub fn isConcat(tree: *const Ast, node: Node.Index) bool {
    if (comptime @hasField(Node.Tag, "cat")) return tree.nodeTag(node) == .cat;
    return tree.nodeTag(node) == .array_cat;
}

/// Calls `visitor.visit(child)` for each child expression or statement of
/// `node`, in evaluation order. Type expressions, nested containers and
/// function prototypes are not entered: they run no code of this function.
pub fn eachChild(tree: *const Ast, node: Node.Index, visitor: anytype) Allocator.Error!void {
    const data = tree.nodeData(node);
    // `x ** y` and `x ++ y` are binary operators whose tags moved between
    // versions (see `isArrayMult` and `isConcat`); both sides run, like the
    // other binary operators in the switch below.
    if (isArrayMult(tree, node) or isConcat(tree, node)) {
        return both(data.node_and_node, visitor);
    }
    const tag = tree.nodeTag(node);
    switch (tag) {
        // Most nodes: spares them the accessors below.
        .identifier, .number_literal, .string_literal, .enum_literal, .char_literal, .error_value, .unreachable_literal => {},
        .@"catch", .@"orelse", .equal_equal, .bang_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal => try both(data.node_and_node, visitor),
        .assign_mul, .assign_div, .assign_mod, .assign_add, .assign_sub, .assign_shl, .assign_shl_sat, .assign_shr => try both(data.node_and_node, visitor),
        .assign_bit_and, .assign_bit_xor, .assign_bit_or, .assign_mul_wrap, .assign_add_wrap, .assign_sub_wrap => try both(data.node_and_node, visitor),
        .assign_mul_sat, .assign_add_sat, .assign_sub_sat, .assign => try both(data.node_and_node, visitor),
        .mul, .div, .mod, .mul_wrap, .mul_sat, .add, .sub, .add_wrap, .sub_wrap, .add_sat, .sub_sat => try both(data.node_and_node, visitor),
        .shl, .shl_sat, .shr, .bit_and, .bit_xor, .bit_or, .bool_and, .bool_or, .array_access, .switch_range => try both(data.node_and_node, visitor),
        .field_access, .unwrap_optional, .grouped_expression => try visitor.visit(data.node_and_token[0]),
        .deref, .bool_not, .negation, .bit_not, .negation_wrap, .address_of, .@"try" => try visitor.visit(data.node),
        .@"comptime", .@"nosuspend", .@"suspend", .@"resume", .@"defer" => try visitor.visit(data.node),
        // 0.16 keeps the optional payload token in the node data; newer
        // versions store only the deferred expression.
        .@"errdefer" => if (comptime @hasDecl(Ast, "ParseOptions"))
            try visitor.visit(data.node)
        else
            try visitor.visit(data.opt_token_and_node[1]),
        .@"return" => try maybe(data.opt_node, visitor),
        .@"break", .@"continue" => try maybe(data.opt_token_and_opt_node[1], visitor),
        .for_range => {
            try visitor.visit(data.node_and_opt_node[0]);
            try maybe(data.node_and_opt_node[1], visitor);
        },
        .assign_destructure => {
            const full = tree.assignDestructure(node);
            try all(full.ast.variables, visitor);
            try visitor.visit(full.ast.value_expr);
        },
        else => try fullChildren(tree, node, visitor),
    }
}

/// The node kinds std has a `full` accessor for.
fn fullChildren(tree: *const Ast, node: Node.Index, visitor: anytype) Allocator.Error!void {
    var one: [1]Node.Index = undefined;
    var two: [2]Node.Index = undefined;
    if (tree.blockStatements(&two, node)) |statements| {
        try all(statements, visitor);
    } else if (tree.fullCall(&one, node)) |call| {
        try visitor.visit(call.ast.fn_expr);
        try all(call.ast.params, visitor);
    } else if (tree.builtinCallParams(&two, node)) |params| {
        try all(params, visitor);
    } else if (tree.fullVarDecl(node)) |decl| {
        try maybe(decl.ast.init_node, visitor);
    } else if (tree.fullStructInit(&two, node)) |init| {
        try all(init.ast.fields, visitor);
    } else if (tree.fullArrayInit(&two, node)) |init| {
        try all(init.ast.elements, visitor);
    } else if (tree.fullSlice(node)) |slice| {
        try visitor.visit(slice.ast.sliced);
        try visitor.visit(slice.ast.start);
        try maybe(slice.ast.end, visitor);
    } else if (tree.fullIf(node)) |full| {
        try visitor.visit(full.ast.cond_expr);
        try visitor.visit(full.ast.then_expr);
        try maybe(full.ast.else_expr, visitor);
    } else if (tree.fullWhile(node)) |full| {
        try visitor.visit(full.ast.cond_expr);
        try visitor.visit(full.ast.then_expr);
        try maybe(full.ast.cont_expr, visitor);
        try maybe(full.ast.else_expr, visitor);
    } else if (tree.fullFor(node)) |full| {
        try all(full.ast.inputs, visitor);
        try visitor.visit(full.ast.then_expr);
        try maybe(full.ast.else_expr, visitor);
    } else if (tree.fullSwitch(node)) |full| {
        try visitor.visit(full.ast.condition);
        try all(full.ast.cases, visitor);
    } else if (tree.fullSwitchCase(node)) |case| {
        try visitor.visit(case.ast.target_expr);
    }
}

fn both(nodes: struct { Node.Index, Node.Index }, visitor: anytype) Allocator.Error!void {
    try visitor.visit(nodes[0]);
    try visitor.visit(nodes[1]);
}

fn all(nodes: []const Node.Index, visitor: anytype) Allocator.Error!void {
    for (nodes) |n| try visitor.visit(n);
}

fn maybe(node: Node.OptionalIndex, visitor: anytype) Allocator.Error!void {
    if (node.unwrap()) |n| try visitor.visit(n);
}
