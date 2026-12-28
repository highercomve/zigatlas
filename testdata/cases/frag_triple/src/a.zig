fn f(a: u32, b:u32,c:u32,d:u32,e:u32,f:u32,g:u32) void {
 var x=0;
    for (0..1) |_| { a += 1; b += 2; c += 3; d += 4; e += 5; f += 6; g += 7; }
std.debug.print("x", .{});
    for (0..1) |_| { a += 1; b += 2; c += 3; d += 4; e += 5; f += 6; g += 7; }
std.debug.print("y", .{});
    for (0..1) |_| { a += 1; b += 2; c += 3; d += 4; e += 5; f += 6; g += 7; }
_ = x;
}
