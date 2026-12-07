const keel = @import("keel");
const options = @import("counter_options");

const Counter = @This();

pub const keel_name = "counter";
pub const keel_version = keel.Version.init(0, 1, options.variant);
pub const keel_errors = .{error.Full, error.Empty};
pub const keel_actions = .{
    .init = keel.lifecycle(init, .{}),
    .add = keel.action(add, .{}),
    .take = keel.action(take, .{}),
    .peek = keel.action(peek, .{}),
    .count = keel.action(count, .{}),
    .patches = keel.action(patches, .{}),
};
pub const keel_patch = patch;

total: i64 = 0,
label: [8:0]u8 = @splat(0),
patched: u32 = 0,
history: if(options.variant >= 3) u32 else void = if(options.variant >= 3) 0 else {},

pub const Amount = struct { amount: i64 = 1 };
pub const Total = struct { total: i64 = 0 };

fn init(c: *Counter) void {
    c.total = 10;
}

fn add(c: *Counter, args: Amount) error{Full}!Total {
    const amount = if(options.variant >= 2) args.amount * 2 else args.amount;
    if(c.total + amount > 100) return error.Full;
    c.total += amount;
    if(options.variant >= 3) c.history += 1;
    return .{.total = c.total};
}

fn take(c: *Counter, args: Amount) error{Empty}!Total {
    if(c.total < args.amount) return error.Empty;
    c.total -= args.amount;
    return .{.total = c.total};
}

fn peek(c: *const Counter) Total {
    return .{.total = c.total};
}

fn count(c: *const Counter) u64 {
    return @intCast(c.total);
}

fn patches(c: *const Counter) u32 {
    return c.patched;
}

fn patch(c: *Counter, rt: keel.Runtime) void {
    _ = rt;
    c.patched += 1;
}
