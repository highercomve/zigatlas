pub const Commands = struct { pub fn never() void {} };
pub fn f(c: Commands) void { _ = c; }
