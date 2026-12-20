pub const Host = @import("Host.zig");
pub const DynLib = @import("DynLib.zig");

test {
    _ = @import("ir.zig");
    _ = DynLib;
    _ = Host;
}
