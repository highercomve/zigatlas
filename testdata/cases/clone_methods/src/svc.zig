pub const Service = struct {
 fn stepA(x: u32) u32 { return x; }
 fn stepB(x: u32) u32 { return x; }
 fn writeLog(x: u32) void { _ = x; }
 fn sendPacket(x: u32) void { _ = x; }
 pub fn logged(n: u32) u32 { const v = stepA(n); if (v > 1) return stepA(v + 1); writeLog(v); return v; }
 pub fn sent(n: u32) u32 { const v = stepB(n); if (v > 1) return stepB(v + 1); sendPacket(v); return v; }
};
