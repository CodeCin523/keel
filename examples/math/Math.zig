const std = @import("std");
const keel = @import("keel");

const Math = @This();

pub const keel_name = "math";
pub const keel_version = keel.Version.init(0, 1, 0);
pub const keel_flags: keel.ServerFlags = .{.pinned = true, .no_lifecycle = true};
pub const keel_errors = .{error.Overflow};
pub const keel_actions = .{
    .double = keel.action(double, .{}),
};

calls: u32 = 0,

pub const Value = struct { v: i64 = 0 };

fn double(m: *Math, args: Value) error{Overflow}!Value {
    m.calls += 1;
    return .{.v = std.math.mul(i64, args.v, 2) catch return error.Overflow};
}
