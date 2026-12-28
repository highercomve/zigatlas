const core = @import("../core/svc.zig");
fn parse(cfg: *core.Config, a: u32) void { var n: u32 = 0; if (a == 1) n += 1; if (a == 2) n += 2; if (a == 3) n += 3; if (a == 4) n += 4; cfg.names.append(a); }
