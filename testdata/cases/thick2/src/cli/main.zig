const core = @import("../core/svc.zig");
fn handle(svc: *core.Service, a: u32) void { var n: u32 = 0; if (a == 1) n += 1; if (a == 2) n += 2; if (a == 3) n += 3; if (a == 4) n += 4; svc.charge(n); }
