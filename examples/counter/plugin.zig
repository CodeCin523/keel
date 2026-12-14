const keel = @import("keel");
const Counter = @import("counter");
const options = @import("counter_options");

comptime {
    keel.exportPlugin(.{
        .name = if(options.variant == 9) "copycat" else "counter",
        .version = keel.Version.init(0, 1, 0),
        .servers = &.{Counter},
        .dependencies = if(options.variant == 8) &.{.{.name = .from("forwarder"), .want = keel.Version.init(0, 1, 0)}} else &.{},
    });
}
