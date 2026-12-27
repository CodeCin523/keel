const std = @import("std");
const keel = @import("keel");

// reloadable: edit it while the app runs, `zig build plugins`, and it keeps its frames
pub const Game = extern struct {
    pub const keel_name = "game";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_dependencies = .{Counter};
    pub const keel_actions = .{
        .init = keel.lifecycle(init, .{}),
        .frame = keel.action(frame, .{}),
        .status = keel.action(status, .{}),
    };
    pub const keel_patch = patch;

    frames: u64 = 0,
    resets: u32 = 0,

    pub const Status = extern struct { frames: u64 = 0, total: i64 = 0, resets: u32 = 0 };
};

fn init(g: *Game) void {
    g.* = .{};
}

// counts one per frame; when the counter is full, resets it
fn frame(g: *Game, rt: keel.Runtime) keel.abi.Error!void {
    g.frames += 1;
    const counter = try rt.server(Counter);
    _ = rt.call(try rt.action(counter, .add), .{.amount = 1}) catch |e| switch(e) {
        error.Full => {
            try rt.call(try rt.action(counter, .reset), .{});
            g.resets += 1;
            return;
        },
        else => |other| return other,
    };
}

// *const: READONLY, other threads could call it at the same time
fn status(g: *const Game, rt: keel.Runtime) keel.abi.Error!Game.Status {
    const total = try rt.call(try rt.action(try rt.server(Counter), .peek), .{});
    return .{.frames = g.frames, .total = total.total, .resets = g.resets};
}

// runs after a reload, before anyone calls the new code
fn patch(g: *Game) void {
    std.debug.print("[game] reloaded at frame {d}\n", .{g.frames});
}

// the C++ counter, seen from Zig: its name, version, errors and signatures, no bodies
pub const Counter = extern struct {
    pub const keel_name = "counter";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_errors = .{error.Full};
    pub const keel_actions = .{
        .add = keel.remote(fn (*Counter, Amount) error{Full}!Total, .{}),
        .reset = keel.remote(fn (*Counter) void, .{}),
        .peek = keel.remote(fn (*const Counter) Total, .{}),
    };

    pub const Amount = extern struct { amount: i64 = 1 };
    pub const Total = extern struct { total: i64 = 0 };
};
