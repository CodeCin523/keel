const keel = @import("keel");
const Math = @import("Math.zig");

comptime {
    keel.exportPackage(.{
        .name = "math",
        .version = keel.Version.init(0, 1, 0),
        .servers = &.{Math},
    });
}
