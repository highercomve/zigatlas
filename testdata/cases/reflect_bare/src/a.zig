pub const Commands = struct { pub fn open() void {} };
pub fn main() void { run(.{ .commands = Commands }); }
fn run(x: anytype) void { _ = x; }
