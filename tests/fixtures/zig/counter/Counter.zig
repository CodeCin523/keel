const std = @import("std");
const keel = @import("keel");
const options = @import("counter_options");

// one image per reload rule the host tests check
pub const Variant = enum { base, doubled, history, no_take, no_lifecycle, label_u64, pinned, cycle, copycat, reserved_plugin, reserved_server };
pub const variant = std.meta.stringToEnum(Variant, options.variant).?;

pub const Counter = extern struct {
    // `Keel*` is keel's own: a plugin claiming it is refused when it registers the server
    pub const keel_name = if(variant == .reserved_server) "KeelIo" else "counter";
    pub const keel_version = keel.Version.init(0, 1, @intFromEnum(variant) + 1);
    pub const keel_flags: keel.ServerFlags = .{.pinned = variant == .pinned, .no_lifecycle = variant == .no_lifecycle};
    pub const keel_errors = .{error.Full, error.Empty};
    pub const keel_actions = if(variant == .no_take) .{
        .init = keel.lifecycle(init, .{}),
        .add = keel.action(add, .{}),
        .peek = keel.action(peek, .{}),
        .count = keel.action(count, .{}),
        .patches = keel.action(patches, .{}),
    } else .{
        .init = if(variant == .no_lifecycle) keel.action(init, .{}) else keel.lifecycle(init, .{}),
        .add = keel.action(add, .{}),
        .take = keel.action(take, .{}),
        .peek = keel.action(peek, .{}),
        .count = keel.action(count, .{}),
        .patches = keel.action(patches, .{}),
    };
    pub const keel_patch = patch;

    total: i64 = 0,
    label: if(variant == .label_u64) u64 else [8:0]u8 = if(variant == .label_u64) 0 else @splat(0),
    patched: u32 = 0,
    history: if(variant == .history) u32 else void = if(variant == .history) 0 else {},

    pub const Amount = extern struct { amount: i64 = 1 };
    pub const Total = extern struct { total: i64 = 0 };
    pub const Count = extern struct { count: u64 = 0 };
    pub const Patches = extern struct { patches: u32 = 0 };
};

fn init(c: *Counter) void {
    c.total = 10;
}

fn add(c: *Counter, args: Counter.Amount) error{Full}!Counter.Total {
    const amount = if(variant == .doubled or variant == .history) args.amount * 2 else args.amount;
    if(c.total + amount > 100) return error.Full;
    c.total += amount;
    if(variant == .history) c.history += 1;
    return .{.total = c.total};
}

fn take(c: *Counter, args: Counter.Amount) error{Empty}!Counter.Total {
    if(c.total < args.amount) return error.Empty;
    c.total -= args.amount;
    return .{.total = c.total};
}

fn peek(c: *const Counter) Counter.Total {
    return .{.total = c.total};
}

fn count(c: *const Counter) Counter.Count {
    return .{.count = @intCast(c.total)};
}

fn patches(c: *const Counter) Counter.Patches {
    return .{.patches = c.patched};
}

fn patch(c: *Counter, rt: keel.Runtime) void {
    _ = rt;
    c.patched += 1;
}
