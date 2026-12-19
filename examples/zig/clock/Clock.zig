const keel = @import("keel");

const Clock = @This();

// pinned: it never reloads and its state is public. The app ticks it with a direct call
// every frame, the C++ counter reads it.
pub const keel_name = "clock";
pub const keel_version = keel.Version.init(0, 1, 0);
pub const keel_flags: keel.ServerFlags = .{.pinned = true, .no_lifecycle = true};
pub const keel_actions = .{
    .tick = keel.action(tick, .{}),
};

now: Now = .{},

// shared with C++: an extern struct keeps the declared layout, so both sides describe it the same
pub const Now = extern struct { frame: u64 = 0, seconds: f64 = 0 };
pub const Delta = extern struct { seconds: f64 = 0 };

fn tick(c: *Clock, d: Delta) Now {
    c.now.frame += 1;
    c.now.seconds += d.seconds;
    return c.now;
}
