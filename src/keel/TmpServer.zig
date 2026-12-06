const k = @import("root.zig");

pub const Tmp = extern struct {
    pool: []u32,

    pub const keel_name = "TmpServer";
    pub const keel_version = k.Version.init(1, 0, 0);
    pub const keel_dependencies = .{
        .{"OtherServer", k.Version.init(1,0,1)}
    };
    pub const keel_actions = .{
        .init = init
    };

    fn init() void {}
};