const keel = @import("keel");
const Counter = @import("counter");

comptime {
    keel.exportPlugin(.{
        .name = if(Counter.variant == .copycat) "copycat" else "counter",
        .version = keel.Version.init(0, 1, 0),
        .servers = &.{Counter},
        .dependencies = if(Counter.variant == .cycle) &.{.{.name = .from("forwarder"), .want = keel.Version.init(0, 1, 0)}} else &.{},
    });
}
