//! One of each memory finding, and an allowed one.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn pair(gpa: Allocator) !struct { []u8, []u8 } {
    const first = try gpa.alloc(u8, 4);
    const second = try gpa.alloc(u8, 4);
    return .{ first, second };
}

pub fn freed(gpa: Allocator) ![]u8 {
    const bytes = try gpa.alloc(u8, 4);
    defer gpa.free(bytes);
    return bytes;
}

pub fn dangling(n: u32) ![]const u8 {
    var buf: [16]u8 = undefined;
    return std.fmt.bufPrint(&buf, "{d}", .{n});
}

pub fn accepted(gpa: Allocator) ![]u8 {
    // @atlas allow: callers pass an arena
    const first = try gpa.alloc(u8, 4);
    try std.Io.sleep();
    return first;
}
