const keel = @import("keel");
const Forwarder = @import("forwarder").Forwarder;

comptime {
    keel.exportPlugin(.{
        .name = "forwarder",
        .version = keel.Version.init(0, 1, 0),
        .servers = &.{Forwarder},
        .dependencies = &.{.{.name = .from("counter"), .want = keel.Version.init(0, 1, 0)}},
    });
}
