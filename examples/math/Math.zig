const std = @import("std");
const keel = @import("keel");

const Math = @This();

pub const keel_name = "math";
pub const keel_version = keel.Version.init(0, 1, 0);
pub const keel_flags: keel.abi.ServerFlags = .{.pinned = true};
pub const keel_errors = .{error.Overflow};
pub const keel_actions = .{
    .double = keel.action(double, .{}),
};

calls: u32 = 0,

fn double(m: *Math, v: i64) error{Overflow}!i64 {
    m.calls += 1;
    return std.math.mul(i64, v, 2) catch error.Overflow;
}
