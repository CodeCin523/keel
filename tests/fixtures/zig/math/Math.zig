const std = @import("std");
const keel = @import("keel");
const options = @import("math_options");

pub const Math = extern struct {
    pub const keel_name = "math";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_flags: keel.ServerFlags = .{.pinned = true, .no_lifecycle = true};
    pub const keel_dependencies = if(options.depends_on_counter) .{.{"counter", keel.Version.init(0, 1, 0)}} else .{};
    pub const keel_errors = .{error.Overflow};
    pub const keel_actions = .{
        .double = keel.action(double, .{}),
    };

    calls: u32 = 0,

    pub const Value = extern struct { v: i64 = 0 };
};

fn double(m: *Math, args: Math.Value) error{Overflow}!Math.Value {
    m.calls += 1;
    return .{.v = std.math.mul(i64, args.v, 2) catch return error.Overflow};
}
