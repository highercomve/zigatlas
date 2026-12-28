fn ca(a: u32) u32 { var q: u32 = 1; q += a; q *%= 3; if (q > 9) return q; foo(a); bar(a); var q: u32 = 1; q += a; q *%= 3; if (q > 9) return q; return a; }
fn cb(a: u32) u32 { var q: u32 = 1; q += a; q *%= 3; if (q > 9) return q; baz(a); qux(a); var q: u32 = 1; q += a; q *%= 3; if (q > 9) return q; return a; }
fn foo(x: u32) void { _ = x; } fn bar(x: u32) void { _ = x; }
fn baz(x: u32) void { _ = x; } fn qux(x: u32) void { _ = x; }
