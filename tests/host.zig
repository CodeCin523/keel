const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const Host = @import("keel_host").Host;
const DynLib = @import("keel_host").DynLib;
const Counter = @import("counter").Counter;
const Forwarder = @import("forwarder").Forwarder;
const Math = @import("math").Math;
const options = @import("options");

const testing = std.testing;

const lib = @import("builtin").target.dynamicLibSuffix();

fn start(host: *Host, io: std.Io) !keel.Runtime {
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    errdefer host.deinit();
    try host.build(options.zig_dir);
    return host.start();
}

// a plugin directory of its own, filled with fixture libraries
const Scratch = struct {
    io: std.Io,
    tmp: testing.TmpDir,
    path: []const u8,

    fn init(io: std.Io) !Scratch {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try std.fs.path.join(testing.allocator, &.{".zig-cache", "tmp", &tmp.sub_path});
        return .{.io = io, .tmp = tmp, .path = path};
    }

    fn deinit(s: *Scratch) void {
        testing.allocator.free(s.path);
        s.tmp.cleanup();
    }

    fn copy(s: *Scratch, from: []const u8, names: []const []const u8) !void {
        for (names) |name| try s.copyAs(from, name, name);
    }

    fn copyAs(s: *Scratch, from: []const u8, name: []const u8, as: []const u8) !void {
        var src = try std.Io.Dir.cwd().openDir(s.io, from, .{});
        defer src.close(s.io);
        var a: [64]u8 = undefined;
        var b: [64]u8 = undefined;
        try std.Io.Dir.copyFile(src, try std.fmt.bufPrint(&a, "{s}{s}", .{name, lib}), s.tmp.dir, try std.fmt.bufPrint(&b, "{s}{s}", .{as, lib}), s.io, .{});
    }

    fn delete(s: *Scratch, name: []const u8) !void {
        var a: [64]u8 = undefined;
        try s.tmp.dir.deleteFile(s.io, try std.fmt.bufPrint(&a, "{s}{s}", .{name, lib}));
    }

    fn count(s: *Scratch, sub: []const u8) !usize {
        var dir = try s.tmp.dir.openDir(s.io, sub, .{.iterate = true});
        defer dir.close(s.io);
        var it = dir.iterate();
        var n: usize = 0;
        while(try it.next(s.io)) |_| n += 1;
        return n;
    }
};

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
    // the host knows what the server has, not what the caller brought, so it reports its own half
    var expected: [256]u8 = undefined;
    try testing.expectEqual(abi.Outcome.type_mismatch, rt.raw.call_ptr(rt.raw, add.id, .none, null, .none, null));
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected, "counter.add: arg is {s} of {d} bytes in the server",
        .{@typeName(Counter.Amount), @sizeOf(Counter.Amount)}), rt.lastError());
    _ = try rt.call(peek, .{});
    try testing.expectEqualStrings("", rt.lastError());

    const forwarder = try rt.server(Forwarder);
    const relay = try rt.action(forwarder, .relay);
    try testing.expectError(error.NotAlive, rt.call(relay, .{.amount = 2}));
    // and which server was not alive, rather than only that one was not
    try testing.expectEqualStrings("forwarder: not_alive", rt.lastError());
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

// the counter as a plugin built before `Amount` grew a field still sees it: same name, same action, an argument two sides no longer agree on
const Stale = struct {
    pub const keel_name = "counter";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_errors = .{error.Full};
    pub const keel_actions = .{
        .add = keel.remote(fn (*Stale, Amount) error{Full}!Total, .{}),
        .peek = keel.remote(fn (*const Stale) Total, .{}),
    };

    pub const Amount = extern struct { amount: i64 = 1, scale: i64 = 1 };
    pub const Total = extern struct { total: i64 = 0 };
};

// the same, one version later: the argument agrees again, the return is what grew
const Grown = struct {
    pub const keel_name = "counter";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_actions = .{.peek = keel.remote(fn (*const Grown) Total, .{})};

    pub const Total = extern struct { total: i64 = 0, peeks: u64 = 0 };
};

test "a type mismatch names the side, both structs and both sizes" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    const rt = try start(&host, threaded.io());
    defer host.deinit();

    const stale = try rt.server(Stale);
    try testing.expectError(error.TypeMismatch, rt.action(stale, .add));

    var expected: [256]u8 = undefined;
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected,
        "add: arg is {s} of {d} bytes in the caller, {s} of {d} bytes in the server",
        .{@typeName(Stale.Amount), @sizeOf(Stale.Amount), @typeName(Counter.Amount), @sizeOf(Counter.Amount)}),
        rt.lastError());

    // `peek` takes nothing and returns the same thing on both sides, so it still resolves
    _ = try rt.action(stale, .peek);

    // the return side, reported on an action that takes no argument at all
    const grown = try rt.server(Grown);
    try testing.expectError(error.TypeMismatch, rt.action(grown, .peek));
    try testing.expectEqualStrings(try std.fmt.bufPrint(&expected,
        "peek: ret is {s} of {d} bytes in the caller, {s} of {d} bytes in the server",
        .{@typeName(Grown.Total), @sizeOf(Grown.Total), @typeName(Counter.Total), @sizeOf(Counter.Total)}),
        rt.lastError());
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
    var scratch: Scratch = try .init(io);
    defer scratch.deinit();
    const dir = scratch.path;

    try scratch.copy(options.zig_dir, &.{"counter", "forwarder", "math"});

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

    try scratch.copy(options.counter_doubled_dir, &.{"counter"});
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 25), (try rt.call(add, .{.amount = 5})).total);
    try testing.expectEqual(@as(u32, 1), (try rt.call(patches, .{})).patches);
    try testing.expectEqual(keel.Version.init(0, 1, 2), (try rt.serverInfo(counter.id)).version);

    try scratch.copy(options.counter_history_dir, &.{"counter"});
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 27), (try rt.call(add, .{.amount = 1})).total);
    try testing.expectEqual(@as(i64, 31), (try rt.call(relay, .{.amount = 2})).total);
    try testing.expectEqual(@as(u32, 2), (try rt.call(patches, .{})).patches);
    const state = (try rt.serverInfo(counter.id)).state.?;
    try testing.expectEqualStrings("history", state.fields.items()[state.fields.len - 1].name.slice());

    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(u32, 2), (try rt.call(patches, .{})).patches);
}

test "refused reloads keep the old image" {
    if(comptime !Host.build_options.hot_reload) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var scratch: Scratch = try .init(io);
    defer scratch.deinit();
    const dir = scratch.path;

    try scratch.copy(options.zig_dir, &.{"counter", "forwarder", "math"});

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
        .{options.counter_no_take_dir, error.Incompatible},
        .{options.counter_no_lifecycle_dir, error.Incompatible},
        .{options.counter_label_u64_dir, error.Incompatible},
        .{options.counter_pinned_dir, error.Incompatible},
    };
    inline for (refused) |r| {
        try scratch.copy(r[0], &.{"counter"});
        try testing.expectError(r[1], host.patch(dir, .fromMilliseconds(1000)));
        try testing.expectEqualStrings("counter", rt.lastError());
    }

    try scratch.copy(options.counter_cycle_dir, &.{"counter"});
    try testing.expectError(error.Cycle, host.patch(dir, .fromMilliseconds(1000)));
    try testing.expectEqualStrings("counter -> forwarder -> counter", rt.lastError());
    try scratch.copy(options.zig_dir, &.{"counter"});

    try scratch.copy(options.math_depends_on_counter_dir, &.{"math"});
    try testing.expectError(error.Incompatible, host.patch(dir, .fromMilliseconds(1000)));
    try testing.expectEqualStrings("math", rt.lastError());
    try scratch.copy(options.zig_dir, &.{"math"});

    try testing.expectEqual(@as(i64, 16), (try rt.call(add, .{})).total);
    try testing.expectEqual(@as(u32, 0), (try rt.call(try rt.action(counter, .patches), .{})).patches);
    try testing.expectEqual(@as(usize, 3), try scratch.count(&host.copy_dir));

    try scratch.copy(options.counter_doubled_dir, &.{"counter"});
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 18), (try rt.call(add, .{})).total);
    try testing.expectEqual(@as(usize, 4), try scratch.count(&host.copy_dir));
}

test "plugins are known by name, not by file" {
    if(comptime !Host.build_options.hot_reload) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var scratch: Scratch = try .init(io);
    defer scratch.deinit();
    const dir = scratch.path;

    try scratch.copy(options.zig_dir, &.{"counter", "forwarder", "math"});

    var host: Host = undefined;
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try host.build(dir);
    const rt = host.start();

    const counter = try rt.server(Counter);
    const add = try rt.action(counter, .add);
    try rt.lifecycle(try rt.action(counter, .init), .{});
    try testing.expectEqual(@as(i64, 11), (try rt.call(add, .{})).total);

    try scratch.delete("counter");
    try scratch.copyAs(options.counter_doubled_dir, "counter", "renamed");
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 13), (try rt.call(add, .{})).total);

    try host.patch(options.zig_dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(i64, 14), (try rt.call(add, .{})).total);
}

test "libraries load from copies the host owns" {
    if(comptime !Host.build_options.hot_reload) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var scratch: Scratch = try .init(io);
    defer scratch.deinit();
    const dir = scratch.path;

    try scratch.copy(options.zig_dir, &.{"counter", "forwarder", "math"});
    try scratch.tmp.dir.createDirPath(io, ".keel");
    try scratch.tmp.dir.writeFile(io, .{.sub_path = ".keel/foreign", .data = "not keel's"});

    var host: Host = undefined;
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    try host.build(dir);
    try testing.expectEqual(@as(usize, 3), try scratch.count(&host.copy_dir));
    const copy_dir = host.copy_dir;
    host.deinit();

    try testing.expectError(error.FileNotFound, scratch.tmp.dir.openDir(io, &copy_dir, .{}));
    var foreign: [16]u8 = undefined;
    try testing.expectEqualStrings("not keel's", try scratch.tmp.dir.readFile(io, ".keel/foreign", &foreign));
}

test "a failing keel_patch undoes the whole batch" {
    if(comptime !Host.build_options.hot_reload) return error.SkipZigTest;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var scratch: Scratch = try .init(io);
    defer scratch.deinit();
    const dir = scratch.path;

    try scratch.copy(options.zig_dir, &.{"counter", "forwarder", "math"});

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
    try scratch.copy(options.counter_doubled_dir, &.{"counter"});
    try scratch.copy(options.forwarder_refuse_patch_dir, &.{"forwarder"});
    try testing.expectError(error.User, host.patch(dir, .fromMilliseconds(1000)));
    try testing.expectEqualStrings("Full", rt.lastError());
    try testing.expectEqual(libraries + 2, host.libraries.items.len);
    try testing.expectEqual(@as(u32, 0), (try rt.call(patches, .{})).patches);
    try testing.expectEqual(@as(i64, 15), (try rt.call(add, .{.amount = 5})).total);

    try scratch.copy(options.zig_dir, &.{"forwarder"});
    try host.patch(dir, .fromMilliseconds(1000));
    try testing.expectEqual(@as(u32, 1), (try rt.call(patches, .{})).patches);
    try testing.expectEqual(@as(i64, 25), (try rt.call(add, .{.amount = 5})).total);
}

test "two plugins can't register the same server" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var scratch: Scratch = try .init(io);
    defer scratch.deinit();
    const dir = scratch.path;

    try scratch.copyAs(options.counter_copycat_dir, "counter", "copycat");

    var host: Host = undefined;
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try host.build(options.zig_dir);
    try testing.expectError(error.Duplicate, host.build(dir));
    try testing.expectEqualStrings("counter", Host.Thread.lastError());
}

test "a plugin can't need another plugin's library" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();

    var together: Host = undefined;
    try together.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    try testing.expectError(error.Denied, together.build(options.linked_dir));
    try testing.expectEqualStrings("linked_user" ++ lib ++ ": liblinked_base" ++ lib, Host.Thread.lastError());
    together.deinit();

    // linked_base loaded earlier, from another directory
    var apart: Host = undefined;
    try apart.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer apart.deinit();
    try apart.build(options.linked_base_dir);
    try testing.expectError(error.Denied, apart.build(options.linked_user_dir));
    try testing.expectEqualStrings("linked_user" ++ lib ++ ": liblinked_base" ++ lib, Host.Thread.lastError());
}

test "keel's own names are not an author's to take" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();

    // `keel` is the plugin the host's own servers belong to, refused while the manifest is read
    var named: Host = undefined;
    try named.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    try testing.expectError(error.Denied, named.build(options.counter_reserved_plugin_dir));
    try testing.expectEqualStrings("counter" ++ lib ++ ": keel", Host.Thread.lastError());
    named.deinit();

    // `Keel*` is a server name of keel's, refused later, as the plugin registers it
    var server: Host = undefined;
    try server.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer server.deinit();
    try testing.expectError(error.Denied, server.build(options.counter_reserved_server_dir));
    try testing.expectEqualStrings("KeelIo", Host.Thread.lastError());
}

test "needs reads ELF, PE and Mach-O" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    for ([_]struct { []const u8, DynLib.Format, []const u8, []const u8 }{
        .{options.needs_elf, .elf, "liblogger.so", "libc.so.6"},
        .{options.needs_pe, .pe, "logger.dll", "KERNEL32.dll"},
        .{options.needs_macho, .macho, "liblogger.dylib", "/usr/lib/libSystem.B.dylib"},
    }) |c| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, c[0], testing.allocator, .unlimited);
        defer testing.allocator.free(bytes);
        var needs = try DynLib.needs(testing.allocator, bytes);
        defer needs.deinit(testing.allocator);
        try testing.expectEqual(c[1], needs.format);
        try testing.expectEqualStrings(c[2], std.fs.path.basename(needs.name.?));
        for (needs.libraries) |l| {
            if(std.mem.eql(u8, l, c[3])) break;
        } else return error.TestExpectedEqual;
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
    try host.build(options.counter_pinned_dir);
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
    var scratch: Scratch = try .init(io);
    defer scratch.deinit();
    const dir = scratch.path;

    try scratch.copy(options.zig_dir, &.{"counter", "forwarder"});

    var host: Host = undefined;
    try host.init(testing.allocator, io, .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try host.build(dir);
    const rt = host.start();
    try rt.lifecycle(try rt.action(try rt.server(Counter), .init), .{});
    try rt.lifecycle(try rt.action(try rt.server(Forwarder), .init), .{});
    try scratch.copy(options.zig_dir, &.{"math"});

    var crowd: Crowd = .{.rt = rt, .io = io, .host = &host};
    var threads: [3]std.Thread = undefined;
    threads[0] = try std.Thread.spawn(.{}, holder, .{&crowd});
    while(!crowd.held.load(.acquire)) try io.sleep(.fromMilliseconds(1), .awake);
    threads[1] = try std.Thread.spawn(.{}, waiter, .{&crowd});
    threads[2] = try std.Thread.spawn(.{}, relayer, .{&crowd});
    try io.sleep(.fromMilliseconds(20), .awake);

    try scratch.copy(options.counter_doubled_dir, &.{"counter"});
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
