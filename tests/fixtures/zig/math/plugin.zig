const keel = @import("keel");
const Math = @import("math").Math;

comptime {
    keel.exportPlugin(.{
        .name = "math",
        .version = keel.Version.init(0, 1, 0),
        .servers = &.{Math},
    });
}
