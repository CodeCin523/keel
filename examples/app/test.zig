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

    const forwarder = try rt.server(Forwarder);
    const relay = try rt.action(forwarder, .relay);
    try testing.expectError(error.NotAlive, rt.call(relay, .{.amount = 2}));
    try rt.lifecycle(try rt.action(forwarder, .init), .{});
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
    try testing.expectError(error.Capacity, rt.push(std.math.maxInt(u64), 8));
    try testing.expectError(error.Capacity, rt.push(16, 1 << 63));
    rt.restore(m);
    var nothing: ?*anyopaque = undefined;
    try testing.expectEqual(abi.Outcome.ok, rt.raw.alloc(rt.raw, 0, 8, &nothing));
    try testing.expectEqual(@as(?*anyopaque, null), nothing);

    rt.setError("custom");
    try testing.expectEqualStrings("custom", rt.lastError());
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

    const counter = try rt.server(Counter);
    const add = (try rt.action(counter, .add)).id;
    if(std.debug.runtime_safety) {
        try testing.expectError(error.Denied, rt.direct(try rt.action(counter, .add)));
        const mixed: abi.ActionId = .{.server = counter.id, .action = (try rt.action(math, .double)).id.action};
        try testing.expectEqual(abi.Outcome.invalid_arg, rt.raw.call_ptr(rt.raw, mixed, .none, null, .none, null));
    }
    var impl: ?abi.ActionFn = null;
    const disguised: abi.ActionId = .{.server = math.id, .action = add.action};
    if(!std.debug.runtime_safety) try testing.expectEqual(abi.Outcome.denied, rt.raw.action_impl(rt.raw, disguised, .none, .none, &impl));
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
    try rt.lifecycle(try rt.action(try rt.server(Forwarder), .init), .{});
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

fn countCopies(io: std.Io, dir: std.Io.Dir, copy_dir: []const u8) !usize {
    var copies = try dir.openDir(io, copy_dir, .{.iterate = true});
    defer copies.close(io);
    var it = copies.iterate();
    var count: usize = 0;
    while(try it.next(io)) |_| count += 1;
    return count;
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

    try replace(io, options.counter_v8_dir, tmp.dir, "counter" ++ lib);
    try testing.expectError(error.Cycle, host.patch(dir, .fromMilliseconds(1000)));
    try testing.expectEqualStrings("counter -> forwarder -> counter", rt.lastError());
    try replace(io, options.plugins_dir, tmp.dir, "counter" ++ lib);

    try replace(io, options.math_v2_dir, tmp.dir, "math" ++ lib);
    try testing.expectError(error.Incompatible, host.patch(dir, .fromMilliseconds(1000)));
    try testing.expectEqualStrings("math", rt.lastError());
    try replace(io, options.plugins_dir, tmp.dir, "math" ++ lib);

    try testing.expectEqual(@as(i64, 16), (try rt.call(add, .{})).total);
    try testing.expectEqual(@as(u32, 0), (try rt.call(try rt.action(counter, .patches), .{})).patches);
    try testing.expectEqual(@as(usize, 3), try countCopies(io, tmp.dir, &host.copy_dir));

    try replace(io, options.counter_v2_dir, tmp.dir, "counter" ++ lib);
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 18), (try rt.call(add, .{})).total);
    try testing.expectEqual(@as(usize, 4), try countCopies(io, tmp.dir, &host.copy_dir));
}

test "plugins are known by name, not by file" {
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
    try testing.expectEqual(@as(i64, 11), (try rt.call(add, .{})).total);

    try tmp.dir.deleteFile(io, "counter" ++ lib);
    var v2 = try std.Io.Dir.cwd().openDir(io, options.counter_v2_dir, .{});
    defer v2.close(io);
    try std.Io.Dir.copyFile(v2, "counter" ++ lib, tmp.dir, "renamed" ++ lib, io, .{});
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 13), (try rt.call(add, .{})).total);

    try host.patch(options.plugins_dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 14), (try rt.call(add, .{})).total);
}

test "libraries load from copies the host owns" {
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
    try tmp.dir.createDirPath(io, ".keel");
    try tmp.dir.writeFile(io, .{.sub_path = ".keel/foreign", .data = "not keel's"});

    var host: Host = undefined;
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    try host.build(dir);
    var copies = try tmp.dir.openDir(io, &host.copy_dir, .{.iterate = true});
    var it = copies.iterate();
    var count: usize = 0;
    while(try it.next(io)) |_| count += 1;
    copies.close(io);
    try testing.expectEqual(@as(usize, 3), count);
    const copy_dir = host.copy_dir;
    host.deinit();

    try testing.expectError(error.FileNotFound, tmp.dir.openDir(io, &copy_dir, .{}));
    var foreign: [16]u8 = undefined;
    try testing.expectEqualStrings("not keel's", try tmp.dir.readFile(io, ".keel/foreign", &foreign));
}

test "a failing keel_patch undoes the whole batch" {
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
    try rt.lifecycle(try rt.action(counter, .init), .{});
    try rt.lifecycle(try rt.action(try rt.server(Forwarder), .init), .{});

    const libraries = host.libraries.items.len;
    try replace(io, options.counter_v2_dir, tmp.dir, "counter" ++ lib);
    try replace(io, options.forwarder_v2_dir, tmp.dir, "forwarder" ++ lib);
    try testing.expectError(error.User, host.patch(dir, .fromMilliseconds(1000)));
    try testing.expectEqualStrings("Full", rt.lastError());
    try testing.expectEqual(libraries + 2, host.libraries.items.len);
    try testing.expectEqual(@as(u32, 0), (try rt.call(patches, .{})).patches);
    try testing.expectEqual(@as(i64, 15), (try rt.call(add, .{.amount = 5})).total);

    try replace(io, options.plugins_dir, tmp.dir, "forwarder" ++ lib);
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(u32, 1), (try rt.call(patches, .{})).patches);
    try testing.expectEqual(@as(i64, 25), (try rt.call(add, .{.amount = 5})).total);
}

test "two plugins can't register the same server" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try std.fs.path.join(testing.allocator, &.{".zig-cache", "tmp", &tmp.sub_path});
    defer testing.allocator.free(dir);
    const lib = comptime @import("builtin").target.dynamicLibSuffix();

    var copycat = try std.Io.Dir.cwd().openDir(io, options.counter_v9_dir, .{});
    defer copycat.close(io);
    try std.Io.Dir.copyFile(copycat, "counter" ++ lib, tmp.dir, "copycat" ++ lib, io, .{});

    var host: Host = undefined;
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try host.build(options.plugins_dir);
    try testing.expectError(error.Duplicate, host.build(dir));
    try testing.expectEqualStrings("counter", Host.Thread.lastError());
}

test "a C plugin" {
    const Amount = struct { amount: i64 = 1 };
    const Total = struct { total: i64 = 0 };
    const Patches = struct { patches: u32 = 0 };
    const amount = keel.field.Describe(Amount).hash;
    const total = keel.field.Describe(Total).hash;
    const user_full: abi.Outcome = @enumFromInt(abi.Outcome.user_base + 1);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    try host.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try host.build(options.plugins_dir);
    try host.build(options.cplugin_v1_dir);
    const rt = host.start();

    const sid = try rt.findServer("ccounter");
    const init = try rt.findAction(sid, "init");
    const add = try rt.findAction(sid, "add");
    const relay = try rt.findAction(sid, "relay");
    var ret: Total = .{};

    try testing.expectEqual(abi.Outcome.not_alive, rt.raw.call_ptr(rt.raw, add, amount, &Amount{.amount = 5}, total, &ret));
    try testing.expectEqual(abi.Outcome.not_alive, rt.raw.call_lifecycle(rt.raw, init, .none, null, .none, null));
    try testing.expectEqualStrings("counter", rt.lastError());
    const counter = try rt.server(Counter);
    try rt.lifecycle(try rt.action(counter, .init), .{});
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_lifecycle(rt.raw, init, .none, null, .none, null));

    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, add, amount, &Amount{.amount = 5}, total, &ret));
    try testing.expectEqual(@as(i64, 15), ret.total);
    try testing.expectEqual(user_full, rt.raw.call_ptr(rt.raw, add, amount, &Amount{.amount = 1000}, total, &ret));
    try testing.expectEqualStrings("Full", rt.lastError());

    if(comptime Host.build_options.ir) {
        const m = rt.mark();
        const three = [_]abi.Arg{.{.path = .from("amount"), .values = .from(&[_]abi.Scalar{.fromI64(3)})}};
        try testing.expectEqual(@as(i64, 18), (try rt.callIr(add, &three))[0].values.items()[0].v.i);
        rt.restore(m);
    }

    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, relay, amount, &Amount{.amount = 2}, total, &ret));
    try testing.expectEqual(@as(i64, 12), ret.total);
    try testing.expectEqual(@as(i64, 12), (try rt.call(try rt.action(counter, .peek), .{})).total);
    try testing.expectEqual(user_full, rt.raw.call_ptr(rt.raw, relay, amount, &Amount{.amount = 1000}, total, &ret));
    try testing.expectEqualStrings("Full", rt.lastError());

    if(comptime Host.build_options.hot_reload) {
        try host.patch(options.cplugin_v2_dir, .fromMilliseconds(1000));
        var p: Patches = .{};
        try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, try rt.findAction(sid, "patches"), .none, null, keel.field.Describe(Patches).hash, &p));
        try testing.expectEqual(@as(u32, 1), p.patches);
        try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, try rt.findAction(sid, "peek"), .none, null, total, &ret));
        const before = ret.total;
        try testing.expectEqual(@as(i64, if(Host.build_options.ir) 18 else 15), before);
        try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, add, amount, &Amount{.amount = 1}, total, &ret));
        try testing.expectEqual(before + 2, ret.total);
    }
}

test "calls need an alive server" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

    const counter = try rt.server(Counter);
    const add = try rt.action(counter, .add);
    try testing.expectError(error.NotAlive, rt.call(add, .{}));
    try testing.expectError(error.NotAlive, rt.enterWrite(counter));
    if(comptime Host.build_options.ir) {
        try testing.expectError(error.NotAlive, rt.callIr(add.id, &.{}));
    }

    try rt.lifecycle(try rt.action(counter, .init), .{});
    try rt.lifecycle(try rt.action(try rt.server(Forwarder), .init), .{});
    try testing.expectEqual(@as(i64, 11), (try rt.call(add, .{})).total);

    host.deinitServers();
    try testing.expectError(error.NotAlive, rt.call(add, .{}));
    try testing.expect(!(try rt.serverInfo(counter.id)).alive);
}

test "direct access needs an alive server" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    try host.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try host.build(options.counter_v7_dir);
    const rt = host.start();

    const sid = try rt.findServer("counter");
    const init = try rt.findAction(sid, "init");
    const peek = try rt.findAction(sid, "peek");
    var state: ?*const anyopaque = null;
    var impl: ?abi.ActionFn = null;
    try testing.expectEqual(abi.Outcome.not_alive, rt.raw.server_read(rt.raw, sid, .none, &state));
    try testing.expectEqual(abi.Outcome.not_alive, rt.raw.action_impl(rt.raw, peek, .none, .none, &impl));

    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_lifecycle(rt.raw, init, .none, null, .none, null));
    try testing.expectEqual(abi.Outcome.type_mismatch, rt.raw.server_read(rt.raw, sid, .none, &state));
    try testing.expectEqual(abi.Outcome.type_mismatch, rt.raw.action_impl(rt.raw, peek, .none, .none, &impl));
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

test "single and multi-threaded builds keep the same rules" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

    const counter = try rt.server(Counter);
    try rt.lifecycle(try rt.action(counter, .init), .{});
    const add = try rt.action(counter, .add);

    try rt.enterRead(counter);
    try testing.expectError(error.Denied, rt.call(add, .{}));
    if(std.debug.runtime_safety) {
        try testing.expectError(error.BadState, rt.safepoint(0));
        try testing.expectError(error.BadState, rt.threadExit());
    }
    try rt.leave(counter);
    if(std.debug.runtime_safety) try testing.expectError(error.BadState, rt.leave(counter));
    try rt.safepoint(0);
    try testing.expectEqual(@as(i64, 11), (try rt.call(add, .{})).total);
}

test "threads" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

    var result: ?anyerror = error.Unexpected;
    const thread = try std.Thread.spawn(.{}, work, .{rt, &result});
    thread.join();
    try testing.expectEqual(@as(?anyerror, null), result);

    if(std.debug.runtime_safety) {
        try testing.expectError(error.BadState, rt.threadStart());
        try testing.expectError(error.BadState, rt.threadExit());
    }
}

const Crowd = struct {
    rt: keel.Runtime,
    io: std.Io,
    host: *Host,
    held: std.atomic.Value(bool) = .init(false),
    released: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    results: [3]?anyerror = @splat(error.Unexpected),
};

test "patch while threads wait on a server lock" {
    if(comptime !Host.build_options.hot_reload or !Host.build_options.multi_threaded) return error.SkipZigTest;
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
    inline for (.{"counter", "forwarder"}) |name| {
        try std.Io.Dir.copyFile(plugins, name ++ lib, tmp.dir, name ++ lib, io, .{});
    }

    var host: Host = undefined;
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try host.build(dir);
    const rt = host.start();
    try rt.lifecycle(try rt.action(try rt.server(Counter), .init), .{});
    try rt.lifecycle(try rt.action(try rt.server(Forwarder), .init), .{});
    try std.Io.Dir.copyFile(plugins, "math" ++ lib, tmp.dir, "math" ++ lib, io, .{});

    var crowd: Crowd = .{.rt = rt, .io = io, .host = &host};
    var threads: [3]std.Thread = undefined;
    threads[0] = try std.Thread.spawn(.{}, holder, .{&crowd});
    while(!crowd.held.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
    threads[1] = try std.Thread.spawn(.{}, waiter, .{&crowd});
    threads[2] = try std.Thread.spawn(.{}, relayer, .{&crowd});
    try io.sleep(.fromMilliseconds(20), .awake);

    try replace(io, options.counter_v2_dir, tmp.dir, "counter" ++ lib);
    host.action_cold.shrinkAndFree(testing.allocator, host.action_cold.items.len);
    const patched = host.patch(dir, .fromMilliseconds(2000));
    crowd.done.store(true, .release);
    for (threads) |th| th.join();
    try patched;
    for (crowd.results) |r| try testing.expectEqual(@as(?anyerror, null), r);
    try testing.expectEqual(@as(u32, 1), (try rt.call(try rt.action(try rt.server(Counter), .patches), .{})).patches);
}

fn holder(c: *Crowd) void {
    c.results[0] = holderErr(c);
}
fn holderErr(c: *Crowd) ?anyerror {
    c.rt.threadStart() catch |e| return e;
    const counter = c.rt.server(Counter) catch |e| return e;
    c.rt.enterWrite(counter) catch |e| return e;
    c.held.store(true, .release);
    while(c.host.epoch.load(.seq_cst) & 1 == 0) c.io.sleep(.fromMilliseconds(1), .awake) catch {};
    c.io.sleep(.fromMilliseconds(20), .awake) catch {};
    c.rt.leave(counter) catch |e| return e;
    c.released.store(true, .release);
    return settle(c);
}

fn waiter(c: *Crowd) void {
    c.results[1] = waiterErr(c);
}
fn waiterErr(c: *Crowd) ?anyerror {
    c.rt.threadStart() catch |e| return e;
    const add = c.rt.action(c.rt.server(Counter) catch |e| return e, .add) catch |e| return e;
    if(comptime Host.build_options.ir) {
        const rets = c.rt.callIr(add.id, &.{}) catch |e| return e;
        if(!std.mem.eql(u8, rets[0].path.slice(), "total")) return error.Unexpected;
    } else _ = c.rt.call(add, .{}) catch |e| return e;
    return settle(c);
}

fn relayer(c: *Crowd) void {
    c.results[2] = relayerErr(c);
}
fn relayerErr(c: *Crowd) ?anyerror {
    c.rt.threadStart() catch |e| return e;
    const relay = c.rt.action(c.rt.server(Forwarder) catch |e| return e, .relay) catch |e| return e;
    while(!c.released.load(.acquire)) c.io.sleep(.fromMilliseconds(1), .awake) catch {};
    c.io.sleep(.fromMilliseconds(20), .awake) catch {};
    _ = c.rt.call(relay, .{}) catch |e| return e;
    return settle(c);
}

fn settle(c: *Crowd) ?anyerror {
    while(!c.done.load(.acquire)) c.rt.safepoint(1_000_000) catch |e| return e;
    c.rt.threadExit() catch |e| return e;
    return null;
}

fn work(rt: keel.Runtime, result: *?anyerror) void {
    result.* = workErr(rt);
}

fn workErr(rt: keel.Runtime) ?anyerror {
    const double = rt.action(rt.server(Math) catch |e| return e, .double) catch |e| return e;
    if(std.debug.runtime_safety) {
        if(rt.call(double, .{.v = 1})) |_| return error.Unexpected else |e| if(e != error.BadState) return e;
    }
    if(comptime !Host.build_options.multi_threaded) {
        if(rt.threadStart()) |_| return error.Unexpected else |e| return if(e == error.Unsupported) null else e;
    }
    rt.threadStart() catch |e| return e;
    const v = rt.call(double, .{.v = 2}) catch |e| return e;
    if(v.v != 4) return error.Unexpected;
    rt.safepoint(0) catch |e| return e;
    rt.threadExit() catch |e| return e;
    return null;
}
