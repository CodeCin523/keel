const keel = @import("keel");
const counter = @import("root.zig");

comptime {
    keel.exportPackage(.{
        .name = "counter",
        .version = keel.Version.init(0, 1, 0),
        .servers = &.{counter.Counter, counter.Forwarder},
    });
}
