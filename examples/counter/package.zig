const keel = @import("keel");
const Counter = @import("counter");

comptime {
    keel.exportPackage(.{
        .name = "counter",
        .version = keel.Version.init(0, 1, 0),
        .servers = &.{Counter},
    });
}
