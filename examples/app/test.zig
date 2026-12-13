const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const Host = @import("keel_host").Host;
const Counter = @import("counter");
const Forwarder = @import("forwarder");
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
    try testing.expectEqual(@as(i64, 15), (try rt.call(peek, .{})).total);
    try testing.expectEqual(@as(i64, 16), (try rt.call(add, .{})).total);
    try testing.expectEqual(@as(u64, 16), (try rt.call(try rt.action(counter, .count), .{})).count);

    try testing.expectError(error.Full, rt.call(add, .{.amount = 1000}));
    try testing.expectEqualStrings("Full", rt.lastError());
    try testing.expectEqual(abi.Outcome.type_mismatch, rt.raw.call_ptr(rt.raw, add.id, .none, null, .none, null));
    try testing.expectEqualStrings("type_mismatch", rt.lastError());
    _ = try rt.call(peek, .{});
    try testing.expectEqualStrings("", rt.lastError());

    const relay = try rt.action(try rt.server(Forwarder), .relay);
    try testing.expectEqual(@as(i64, 18), (try rt.call(relay, .{.amount = 2})).total);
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
    if(comptime !Host.build_options.ir) return error.SkipZigTest;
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
    try testing.expectEqualStrings("count", counted[0].path.slice());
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
    if(comptime !Host.build_options.ir) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

    const ir_double = try rt.findAction(try rt.findServer("math"), "double");
    const m = rt.mark();
    const seven = [_]abi.Arg{.{.path = .from("v"), .values = .from(&[_]abi.Scalar{.fromI64(7)})}};
    try testing.expectEqual(@as(i64, 14), (try rt.callIr(ir_double, &seven))[0].values.items()[0].v.i);
    try testing.expectEqual(@as(i64, 0), (try rt.callIr(ir_double, &.{}))[0].values.items()[0].v.i);
    rt.restore(m);

    const math = try rt.server(Math);
    const double = try rt.direct(try rt.action(math, .double));
    try testing.expectEqual(@as(i64, 42), (try rt.call(double, .{.v = 21})).v);

    const overflow = rt.call(double, .{.v = std.math.maxInt(i64)}) catch |e| switch(e) {
        error.Overflow => Math.Value{.v = -1},
        else => return e,
    };
    try testing.expectEqual(@as(i64, -1), overflow.v);
    try testing.expectEqual(@as(u32, 4), (try rt.read(math)).calls);

    if(std.debug.runtime_safety) {
        const counter = try rt.server(Counter);
        try testing.expectError(error.Denied, rt.direct(try rt.action(counter, .add)));
    }
}

fn hasError(comptime T: type, comptime name: []const u8) bool {
    const E = @typeInfo(T).error_union.error_set;
    for (@typeInfo(E).error_set.error_names.?) |n| {
        if(std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

test "patch" {
    if(comptime !Host.build_options.hot_reload) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(testing.allocator, &.{".zig-cache", "tmp", &tmp.sub_path});
    defer testing.allocator.free(dir);
    const lib = comptime @import("builtin").target.dynamicLibSuffix();

    var plugins = try std.Io.Dir.cwd().openDir(io, options.plugins_dir, .{});
    defer plugins.close(io);
    inline for (.{"counter", "forwarder", "math"}) |name| {
        try std.Io.Dir.copyFile(plugins, name ++ lib, tmp.dir, name ++ lib, io, .{});
    }

    var host: Host = undefined;
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try host.build(dir);
    const rt = host.start();

    const counter = try rt.server(Counter);
    const add = try rt.action(counter, .add);
    const patches = try rt.action(counter, .patches);
    const relay = try rt.action(try rt.server(Forwarder), .relay);
    try rt.lifecycle(try rt.action(counter, .init), .{});
    try testing.expectEqual(@as(i64, 15), (try rt.call(add, .{.amount = 5})).total);

    try replace(io, options.counter_v2_dir, tmp.dir, "counter" ++ lib);
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 25), (try rt.call(add, .{.amount = 5})).total);
    try testing.expectEqual(@as(u32, 1), (try rt.call(patches, .{})).patches);
    try testing.expectEqual(keel.Version.init(0, 1, 2), (try rt.serverInfo(counter.id)).version);

    try replace(io, options.counter_v3_dir, tmp.dir, "counter" ++ lib);
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 27), (try rt.call(add, .{.amount = 1})).total);
    try testing.expectEqual(@as(i64, 31), (try rt.call(relay, .{.amount = 2})).total);
    try testing.expectEqual(@as(u32, 2), (try rt.call(patches, .{})).patches);
    const state = (try rt.serverInfo(counter.id)).state.?;
    try testing.expectEqualStrings("history", state.fields.items()[state.fields.len - 1].name.slice());

    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(u32, 2), (try rt.call(patches, .{})).patches);
}

fn replace(io: std.Io, from: []const u8, to: std.Io.Dir, name: []const u8) !void {
    var src = try std.Io.Dir.cwd().openDir(io, from, .{});
    defer src.close(io);
    try std.Io.Dir.copyFile(src, name, to, name, io, .{});
}

test "refused reloads keep the old image" {
    if(comptime !Host.build_options.hot_reload) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(testing.allocator, &.{".zig-cache", "tmp", &tmp.sub_path});
    defer testing.allocator.free(dir);
    const lib = comptime @import("builtin").target.dynamicLibSuffix();

    var plugins = try std.Io.Dir.cwd().openDir(io, options.plugins_dir, .{});
    defer plugins.close(io);
    inline for (.{"counter", "forwarder", "math"}) |name| {
        try std.Io.Dir.copyFile(plugins, name ++ lib, tmp.dir, name ++ lib, io, .{});
    }

    var host: Host = undefined;
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try host.build(dir);
    const rt = host.start();

    const counter = try rt.server(Counter);
    const add = try rt.action(counter, .add);
    try rt.lifecycle(try rt.action(counter, .init), .{});
    try testing.expectEqual(@as(i64, 15), (try rt.call(add, .{.amount = 5})).total);

    const refused = .{
        .{options.counter_v4_dir, error.Incompatible},
        .{options.counter_v5_dir, error.Incompatible},
        .{options.counter_v6_dir, error.Incompatible},
        .{options.counter_v7_dir, error.Incompatible},
    };
    inline for (refused) |r| {
        try replace(io, r[0], tmp.dir, "counter" ++ lib);
        try testing.expectError(r[1], host.patch(dir, .fromMilliseconds(1000)));
        try testing.expectEqualStrings("counter", rt.lastError());
    }
    try testing.expectEqual(@as(i64, 16), (try rt.call(add, .{})).total);
    try testing.expectEqual(@as(u32, 0), (try rt.call(try rt.action(counter, .patches), .{})).patches);

    try replace(io, options.counter_v2_dir, tmp.dir, "counter" ++ lib);
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 18), (try rt.call(add, .{})).total);
}

test "lifecycle dependencies" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

    const forwarder_init = try rt.action(try rt.server(Forwarder), .init);
    try testing.expectError(error.NotAlive, rt.lifecycle(forwarder_init, .{}));
    try testing.expectEqualStrings("counter", rt.lastError());

    try rt.lifecycle(try rt.action(try rt.server(Counter), .init), .{});
    try rt.lifecycle(forwarder_init, .{});
    try testing.expect((try rt.serverInfo(try rt.findServer("forwarder"))).alive);
}

test "runtimes" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

    var children: [70]keel.Runtime = undefined;
    for (&children) |*c| c.* = try rt.create();
    for (children) |c| _ = try c.findServer("counter");

    if(std.debug.runtime_safety) {
        var result: ?anyerror = null;
        const thread = try std.Thread.spawn(.{}, useFrom, .{children[0], &result});
        thread.join();
        try testing.expectEqual(@as(?anyerror, error.WrongThread), result);
    }

    const fresh = try rt.create();
    var result: ?anyerror = error.Unexpected;
    const thread = try std.Thread.spawn(.{}, useAndDestroy, .{fresh, &result});
    thread.join();
    try testing.expectEqual(@as(?anyerror, null), result);

    for (children) |c| try c.destroy();
    if(std.debug.runtime_safety) try testing.expectError(error.Stale, children[0].findServer("counter"));
}

fn useFrom(rt: keel.Runtime, result: *?anyerror) void {
    _ = rt.findServer("counter") catch |e| {
        result.* = e;
        return;
    };
    result.* = null;
}

fn useAndDestroy(rt: keel.Runtime, result: *?anyerror) void {
    _ = rt.findServer("counter") catch |e| {
        result.* = e;
        return;
    };
    rt.destroy() catch |e| {
        result.* = e;
        return;
    };
    result.* = null;
}
