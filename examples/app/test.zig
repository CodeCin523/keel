const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const Host = @import("keel_host").Host;
const Counter = @import("counter").Counter;
const Forwarder = @import("counter").Forwarder;
const Math = @import("math");
const options = @import("options");

const testing = std.testing;

fn start(host: *Host, io: std.Io) !keel.Runtime {
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    errdefer host.deinit();
    try host.build(options.plugins_dir);
    return host.start();
}

test "typed runtime" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

    const counter = try rt.server(Counter);
    const add = try rt.action(counter, .add);
    const peek = try rt.action(counter, .peek);

    try rt.lifecycle(try rt.action(counter, .init), .{});
    try testing.expectEqual(@as(i64, 15), (try rt.call(add, .{.amount = 5})).total);
    try testing.expectEqual(@as(i64, 15), (try rt.read(counter)).total);
    try testing.expectEqual(@as(i64, 15), (try rt.call(peek, .{})).total);
    (try rt.write(counter)).total = 20;
    try testing.expectEqual(@as(i64, 21), (try rt.call(add, .{})).total);
    try testing.expectEqual(@as(u64, 21), try rt.call(try rt.action(counter, .count), .{}));

    try testing.expectError(error.Full, rt.call(add, .{.amount = 1000}));
    try testing.expectEqualStrings("Full", rt.lastError());
    try testing.expectEqual(abi.Outcome.type_mismatch, rt.raw.call_ptr(rt.raw, add.id, .none, null, .none, null));
    try testing.expectEqualStrings("type_mismatch", rt.lastError());
    _ = try rt.call(peek, .{});
    try testing.expectEqualStrings("", rt.lastError());

    const relay = try rt.action(try rt.server(Forwarder), .relay);
    try testing.expectEqual(@as(i64, 23), (try rt.call(relay, .{.amount = 2})).total);
    try testing.expectError(error.Full, rt.call(relay, .{.amount = 1000}));
    try testing.expectEqualStrings("Full", rt.lastError());
}

test "call errors follow the action signature" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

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
}

test "dynamic path" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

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

    const count = try rt.findAction(sid, "count");
    const counted = try rt.callIr(count, &.{});
    try testing.expectEqualStrings("value", counted[0].path.slice());
    try testing.expectEqual(@as(u64, 15), counted[0].values.items()[0].v.u);
    rt.restore(m);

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
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

    const ir_double = try rt.findAction(try rt.findServer("math"), "double");
    const m = rt.mark();
    const seven = [_]abi.Arg{.{.path = .from("value"), .values = .from(&[_]abi.Scalar{.fromI64(7)})}};
    try testing.expectEqual(@as(i64, 14), (try rt.callIr(ir_double, &seven))[0].values.items()[0].v.i);
    try testing.expectEqual(@as(i64, 0), (try rt.callIr(ir_double, &.{}))[0].values.items()[0].v.i);
    rt.restore(m);

    const math = try rt.server(Math);
    const double = try rt.direct(try rt.action(math, .double));
    try testing.expectEqual(@as(i64, 42), try rt.call(double, 21));

    const overflow = rt.call(double, std.math.maxInt(i64)) catch |e| switch(e) {
        error.Overflow => -1,
        else => return e,
    };
    try testing.expectEqual(@as(i64, -1), overflow);
    try testing.expectEqual(@as(u32, 4), (try rt.read(math)).calls);

    if(std.debug.runtime_safety) {
        const counter = try rt.server(Counter);
        try testing.expectError(error.Unsupported, rt.direct(try rt.action(counter, .add)));
    }
}

fn hasError(comptime T: type, comptime name: []const u8) bool {
    const E = @typeInfo(T).error_union.error_set;
    for (@typeInfo(E).error_set.error_names.?) |n| {
        if(std.mem.eql(u8, n, name)) return true;
    }
    return false;
}
