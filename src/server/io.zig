const std = @import("std");
const keel = @import("keel");

pub const Io = extern struct {
    pub const keel_name = "KeelIo";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_actions = .{.init = keel.lifecycle(init, .{})};

    // the host's own Io, which the ABI cannot carry: a pointer and a vtable, so other languages see
    // opaque bytes. `setup` fills it as the host registers the server, before anyone can look.
    io: keel.field.Opaque(std.Io) = .{.value = @splat(0)},

    pub fn setup(self: *Io, io: std.Io) void {
        self.io.get().* = io;
    }

    // takes nothing yet: whoever starts KeelIo is the one who says where paths are rooted
    fn init(_: *Io) void {}
};


test "the host's Io survives setup" {
    var threaded: std.Io.Threaded = .init(std.testing.allocator, .{});
    defer threaded.deinit();

    var self: Io = .{};
    self.setup(threaded.io());
    try std.testing.expectEqual(threaded.io().userdata, self.io.get().userdata);
}
