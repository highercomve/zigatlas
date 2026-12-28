pub const Config = struct { pub fn never() void {} };
pub const Opts = struct { Config: u8 };
pub fn main() void { _ = Opts{ .Config = 1 }; }
