const keel = @import("keel");
const Clock = @import("clock").Clock;

comptime {
    keel.exportPlugin(.{
        .name = "clock",
        .version = keel.Version.init(0, 1, 0),
        .servers = &.{Clock},
    });
}
