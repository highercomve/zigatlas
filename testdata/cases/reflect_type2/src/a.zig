pub const Commands = struct { pub fn never() void {} };
fn f(c: Commands) void { _ = c; }
