const net = @import("net.zig");
pub fn Queue(comptime T: type) type {
    return struct {
        items: []T,
        pub fn push(self: *@This(), x: T) void { _ = self; _ = x; net.send(); }
    };
}
