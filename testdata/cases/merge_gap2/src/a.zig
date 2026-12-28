fn ca(a: u32) u32 { var q: u32 = 1; q += a; q *%= 3; foo(); q += a; q *%= 3; return q; }
fn cb(a: u32) u32 { var q: u32 = 1; q += a; q *%= 3; bar(); q += a; q *%= 3; return q; }
fn foo() void {} fn bar() void {}
