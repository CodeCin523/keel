const keel = @import("keel");
const counter = @import("counter");

comptime {
    keel.exportPlugin(.{
        // `keel` is the plugin of the host's own servers: a library claiming it is refused on load
        .name = switch(counter.variant) {
            .copycat => "copycat",
            .reserved_plugin => "keel",
            else => "counter",
        },
        .version = keel.Version.init(0, 1, 0),
        .servers = &.{counter.Counter},
        .dependencies = if(counter.variant == .cycle) &.{.{.name = .from("forwarder"), .want = keel.Version.init(0, 1, 0)}} else &.{},
    });
}
