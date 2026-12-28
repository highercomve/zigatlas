pub const Commands = struct { pub fn never() void {} };
pub const Opts = struct { commands: u8 };
pub fn main() void { _ = Opts{ .commands = 1 }; _ = Commands; }
