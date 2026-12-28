fn ca(a: u32) u32 { var q: u32 = a; if (q > 9) return q; while (q < 5) q += 1; q += 2; q += 3; q += 4; q += 5; q += 6; q += 7; foo(); var q: u32 = a; if (q > 9) return q; while (q < 5) q += 1; q += 2; q += 3; q += 4; q += 5; q += 6; q += 7; return q; }
fn cb(a: u32) u32 { var q: u32 = a; if (q > 9) return q; while (q < 5) q += 1; q += 2; q += 3; q += 4; q += 5; q += 6; q += 7; bar(); var q: u32 = a; if (q > 9) return q; while (q < 5) q += 1; q += 2; q += 3; q += 4; q += 5; q += 6; q += 7; return q; }
fn foo() void {} fn bar() void {}
