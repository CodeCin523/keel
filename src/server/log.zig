const keel = @import("keel");
const Io = @import("io.zig").Io;

pub const Log = extern struct {
    pub const keel_name = "KeelLog";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_dependencies = .{Io};
    pub const keel_actions = .{.init = keel.lifecycle(init, .{})};

    fn init(_: *Log) void {}
};
