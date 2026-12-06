const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const Host = @import("keel_host").Host;

const testing = std.testing;

var deinit_calls: u32 = 0;

const Counter = struct {
    pub const keel_name = "counter";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_errors = .{error.Full, error.Empty};
    pub const keel_actions = .{
        .init = keel.lifecycle(init, .{}),
        .add = keel.action(add, .{}),
        .take = keel.action(take, .{}),
        .peek = keel.action(peek, .{}),
        .count = keel.action(count, .{}),
    };
    pub const keel_deinit = deinit;

    total: i64 = 0,
    label: [8:0]u8 = @splat(0),

    pub const AddArgs = struct { amount: i64 = 1 };
    pub const Total = struct { total: i64 = 0 };

    fn init(c: *Counter) void {
        c.total = 10;
    }
    fn add(c: *Counter, args: AddArgs) error{Full}!Total {
        if(c.total + args.amount > 100) return error.Full;
        c.total += args.amount;
        return .{.total = c.total};
    }
    fn take(c: *Counter, args: AddArgs) error{Empty}!Total {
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
    fn deinit(c: *Counter, rt: keel.Runtime) void {
        _ = .{c, rt};
        deinit_calls += 1;
    }
};

const Forwarder = struct {
    pub const keel_name = "forwarder";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_dependencies = .{Counter};
    pub const keel_errors = .{error.Full};
    pub const Error = keel.Errors(keel_errors);
    pub const keel_actions = .{
        .relay = keel.action(relay, .{}),
    };

    fn relay(f: *Forwarder, rt: keel.Runtime, args: Counter.AddArgs) Error!Counter.Total {
        _ = f;
        const counter = try rt.server(Counter);
        return rt.call(try rt.action(counter, .add), args);
    }
};

const Math = struct {
    pub const keel_name = "math";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_flags: abi.ServerFlags = .{.pinned = true};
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
};

const Pkg = keel.Package(.{
    .name = "test",
    .version = keel.Version.init(0, 1, 0),
    .servers = &.{Counter, Forwarder, Math},
});

test "typed runtime end to end" {
    deinit_calls = 0;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    try host.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();

    try testing.expectEqual(abi.Outcome.ok, Pkg.build(&host.builder));
    const rt = host.start();

    const counter = try rt.server(Counter);
    const init = try rt.action(counter, .init);
    const add = try rt.action(counter, .add);
    const peek = try rt.action(counter, .peek);

    try rt.lifecycle(init, .{});
    try testing.expectEqual(@as(i64, 15), (try rt.call(add, .{.amount = 5})).total);
    try testing.expectEqual(@as(i64, 15), (try rt.read(counter)).total);
    try testing.expectEqual(@as(i64, 15), (try rt.call(peek, .{})).total);
    (try rt.write(counter)).total = 20;
    try testing.expectEqual(@as(i64, 21), (try rt.call(add, .{})).total);

    try testing.expectError(error.Full, rt.call(add, .{.amount = 1000}));
    try testing.expectEqualStrings("Full", rt.lastError());

    try testing.expectEqual(abi.Outcome.type_mismatch, rt.raw.call_ptr(rt.raw, add.id, .none, null, .none, null));
    try testing.expectEqualStrings("type_mismatch", rt.lastError());

    _ = try rt.call(peek, .{});
    try testing.expectEqualStrings("", rt.lastError());

    const forwarder = try rt.server(Forwarder);
    const relay = try rt.action(forwarder, .relay);
    try testing.expectEqual(@as(i64, 23), (try rt.call(relay, .{.amount = 2})).total);
    try testing.expectError(error.Full, rt.call(relay, .{.amount = 1000}));
    try testing.expectEqualStrings("Full", rt.lastError());

    const args = [_]abi.Arg{.{.path = .from("amount"), .values = .from(&[_]abi.Scalar{.fromI64(7)})}};
    var rets: abi.ArgList = undefined;
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ir(rt.raw, add.id, &.from(&args), &rets));
    try testing.expectEqualStrings("total", rets.items()[0].path.slice());
    try testing.expectEqual(@as(i64, 30), rets.items()[0].values.items()[0].v.i);

    var flags: abi.ActionFlags = .{};
    try testing.expectEqual(abi.Outcome.ok, rt.raw.action_info(rt.raw, peek.id, null, null, &flags));
    try testing.expect(flags.readonly);

    const count = try rt.action(counter, .count);
    try testing.expectEqual(@as(u64, 30), try rt.call(count, .{}));
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ir(rt.raw, count.id, &.empty, &rets));
    try testing.expectEqualStrings("value", rets.items()[0].path.slice());
    try testing.expectEqual(@as(u64, 30), rets.items()[0].values.items()[0].v.u);
}

test "call errors follow the action signature" {
    deinit_calls = 0;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    try host.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try testing.expectEqual(abi.Outcome.ok, Pkg.build(&host.builder));
    const rt = host.start();

    const counter = try rt.server(Counter);
    try rt.lifecycle(try rt.action(counter, .init), .{});
    const add = try rt.action(counter, .add);
    const take = try rt.action(counter, .take);
    const peek = try rt.action(counter, .peek);

    const added = rt.call(add, .{.amount = 1000}) catch |e| switch(e) {
        error.Full => Counter.Total{.total = -1},
        else => return e,
    };
    try testing.expectEqual(@as(i64, -1), added.total);

    const taken = rt.call(take, .{.amount = 1000}) catch |e| switch(e) {
        error.Empty => Counter.Total{.total = -2},
        else => return e,
    };
    try testing.expectEqual(@as(i64, -2), taken.total);

    try testing.expect(hasError(@TypeOf(rt.call(add, .{})), "Full"));
    try testing.expect(!hasError(@TypeOf(rt.call(add, .{})), "Empty"));
    try testing.expect(hasError(@TypeOf(rt.call(take, .{})), "Empty"));
    try testing.expect(!hasError(@TypeOf(rt.call(take, .{})), "Full"));
    try testing.expect(!hasError(@TypeOf(rt.call(peek, .{})), "Full"));
    try testing.expect(hasError(@TypeOf(rt.call(peek, .{})), "TypeMismatch"));

    host.deinitServers();
    try testing.expectEqual(@as(u32, 1), deinit_calls);
}

fn hasError(comptime T: type, comptime name: []const u8) bool {
    const E = @typeInfo(T).error_union.error_set;
    for (@typeInfo(E).error_set.error_names.?) |n| {
        if(std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

test "dynamic path" {
    deinit_calls = 0;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    try host.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try testing.expectEqual(abi.Outcome.ok, Pkg.build(&host.builder));
    const rt = host.start();

    const sid = try rt.findServer("counter");
    try testing.expectError(error.NotFound, rt.findServer("nope"));
    const init = try rt.findAction(sid, "init");
    const add = try rt.findAction(sid, "add");
    try testing.expectError(error.NotFound, rt.findAction(sid, "nope"));

    try testing.expect(!(try rt.serverInfo(sid)).alive);
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_lifecycle(rt.raw, init, .none, null, .none, null));
    const info = try rt.serverInfo(sid);
    try testing.expect(info.alive);
    try testing.expectEqual(Counter.keel_version, info.version);

    const add_info = try rt.actionInfo(add);
    try testing.expectEqualStrings("amount", add_info.arg.?.fields.items()[0].name.slice());
    try testing.expectEqualStrings("total", add_info.ret.?.fields.items()[0].name.slice());
    try testing.expect(!add_info.flags.readonly);

    const m = rt.mark();
    const five = [_]abi.Arg{.{.path = .from("amount"), .values = .from(&[_]abi.Scalar{.fromI64(5)})}};
    const rets = try rt.callIr(add, &five);
    try testing.expectEqual(@as(i64, 15), rets[0].values.items()[0].v.i);

    const big = [_]abi.Arg{.{.path = .from("amount"), .values = .from(&[_]abi.Scalar{.fromI64(1000)})}};
    try testing.expectError(error.User, rt.callIr(add, &big));
    try testing.expectEqualStrings("Full", rt.lastError());
    rt.restore(m);
    try testing.expectEqual(m, rt.mark());

    const gpa = rt.allocator();
    const buf = try gpa.alloc(u64, 8);
    gpa.free(buf);
    const tmp = try rt.scratchAllocator().alloc(u8, 32);
    try testing.expectEqual(@as(usize, 32), tmp.len);
    rt.restore(m);

    rt.setError("custom");
    try testing.expectEqualStrings("custom", rt.lastError());

    const child = try rt.create();
    try testing.expectEqual(sid, try child.findServer("counter"));
    try child.destroy();
}

test "direct calls on pinned servers" {
    deinit_calls = 0;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    try host.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try testing.expectEqual(abi.Outcome.ok, Pkg.build(&host.builder));
    const rt = host.start();

    const math = try rt.server(Math);
    const double = try rt.direct(try rt.action(math, .double));
    try testing.expectEqual(@as(i64, 42), (try rt.call(double, .{.v = 21})).v);

    const overflow = rt.call(double, .{.v = std.math.maxInt(i64)}) catch |e| switch(e) {
        error.Overflow => Math.Value{.v = -1},
        else => return e,
    };
    try testing.expectEqual(@as(i64, -1), overflow.v);
    try testing.expectEqual(@as(u32, 2), (try rt.read(math)).calls);

    if(std.debug.runtime_safety) {
        const counter = try rt.server(Counter);
        try testing.expectError(error.Unsupported, rt.direct(try rt.action(counter, .add)));
    }
}
