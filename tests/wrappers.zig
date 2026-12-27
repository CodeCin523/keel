const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const Host = @import("keel_host").Host;
const Counter = @import("counter").Counter;
const options = @import("options");

const testing = std.testing;

test "a plugin written against keel_abi.h" {
    const Amount = extern struct { amount: i64 = 1 };
    const Total = extern struct { total: i64 = 0 };
    const Patches = extern struct { patches: u32 = 0 };
    const amount = keel.field.Describe(Amount).hash;
    const total = keel.field.Describe(Total).hash;
    const user_full: abi.Outcome = @enumFromInt(abi.Outcome.user_base + 1);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    try host.init(testing.allocator, threaded.io(), .{.max_servers = 8, .max_actions = 32, .scratch_size = 4096});
    defer host.deinit();
    try host.build(options.zig_dir);
    try host.build(options.abi_counter_dir);
    const rt = host.start();

    const sid = try rt.findServer("abi_counter");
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
        try host.patch(options.abi_counter_history_dir, .fromMilliseconds(1000));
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

const Vec = extern struct { x: f32 = 0, y: f32 = 0 };
const Mapped = extern struct {
    flag: bool = false,
    small: u8 = 0,
    delta: i16 = 0,
    count: u32 = 0,
    big: i64 = 0,
    ratio: f32 = 0,
    precise: f64 = 0,
    name: keel.field.Text(8) = .{.value = @splat(0)},
    raw: [4]u8 = @splat(0),
    grid: [6]i32 = @splat(0),
    pos: Vec = .{},
    view: keel.Name = .empty,
    items: keel.Slice(u64) = .empty,
    verts: keel.Slice(Vec) = .empty,
    bytes: keel.Slice(anyopaque) = .empty,
    target: ?*u32 = null,
    obj: ?*Vec = null,
    any: ?*anyopaque = null,
    callback: ?*const fn () callconv(.c) void = null,
    blob: keel.field.Opaque(u64) = .{.value = 0},
};

fn expectSameStruct(want: *const abi.Struct, have: *const abi.Struct) !void {
    const wf = want.fields.items();
    const hf = have.fields.items();
    try testing.expectEqual(wf.len, hf.len);
    for (wf, hf) |w, h| {
        try testing.expectEqualStrings(w.name.slice(), h.name.slice());
        try testing.expectEqual(w.offset, h.offset);
        try testing.expectEqual(w.size, h.size);
        try testing.expectEqual(w.count, h.count);
        try testing.expectEqual(w.kind, h.kind);
        try testing.expectEqual(w.shape, h.shape);
    }
    try testing.expectEqual(want.size, have.size);
    try testing.expectEqual(want.alignment, have.alignment);
    try testing.expectEqual(abi.StructHash.of(want), abi.StructHash.of(have));
}

fn expectMirror(rt: keel.Runtime, mirror: abi.ActionId) !void {
    const mapped = keel.field.Describe(Mapped).hash;
    var x: u32 = 7;
    const in: Mapped = .{.flag = true, .big = 41, .name = .{.value = "mirror\x00".*}, .target = &x};
    var out: Mapped = .{};
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, mirror, mapped, &in, mapped, &out));
    try testing.expect(out.flag);
    try testing.expectEqual(@as(i64, 42), out.big);
    try testing.expectEqualStrings("mirror", std.mem.sliceTo(&out.name.value, 0));
    try testing.expectEqual(&x, out.target.?);
}

test "a C plugin written with keel.h" {
    const Amount = extern struct { amount: i64 = 1 };
    const Total = extern struct { total: i64 = 0 };
    const Patches = extern struct { patches: u32 = 0 };
    const Frame = extern struct { frame: u64 = 0 };
    const amount = keel.field.Describe(Amount).hash;
    const total = keel.field.Describe(Total).hash;
    const full: abi.Outcome = @enumFromInt(abi.Outcome.user_base + 1);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    try host.init(testing.allocator, threaded.io(), .{.max_servers = 16, .max_actions = 64, .scratch_size = 4096});
    defer host.deinit();
    try host.build(options.zig_dir);
    try host.build(options.c_counter_dir);
    const rt = host.start();

    const sid = try rt.findServer("c_counter");
    const mirror = try rt.findAction(sid, "mirror");
    const info = try rt.actionInfo(mirror);
    try expectSameStruct(&keel.field.Describe(Mapped).desc, info.arg.?);
    try expectSameStruct(&keel.field.Describe(Mapped).desc, info.ret.?);
    try testing.expect(info.flags.readonly);
    try testing.expect(!(try rt.actionInfo(try rt.findAction(sid, "add"))).flags.readonly);

    const counter = try rt.server(Counter);
    try rt.lifecycle(try rt.action(counter, .init), .{});
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_lifecycle(rt.raw, try rt.findAction(sid, "init"), .none, null, .none, null));

    const add = try rt.findAction(sid, "add");
    var ret: Total = .{};
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, add, amount, &Amount{.amount = 5}, total, &ret));
    try testing.expectEqual(@as(i64, 15), ret.total);
    try testing.expectEqual(full, rt.raw.call_ptr(rt.raw, add, amount, &Amount{.amount = 1000}, total, &ret));
    try testing.expectEqualStrings("Full", rt.lastError());

    const relay = try rt.findAction(sid, "relay");
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, relay, amount, &Amount{.amount = 3}, total, &ret));
    try testing.expectEqual(@as(i64, 13), ret.total);
    try testing.expectEqual(full, rt.raw.call_ptr(rt.raw, relay, amount, &Amount{.amount = 1000}, total, &ret));

    var frame: Frame = .{};
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, try rt.findAction(sid, "tick"), amount, &Amount{.amount = 5}, keel.field.Describe(Frame).hash, &frame));
    try testing.expectEqual(@as(u64, 105), frame.frame);
    try expectMirror(rt, mirror);

    if(comptime Host.build_options.hot_reload) {
        try host.patch(options.c_counter_history_dir, .fromMilliseconds(1000));
        var p: Patches = .{};
        try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, try rt.findAction(sid, "patches"), .none, null, keel.field.Describe(Patches).hash, &p));
        try testing.expectEqual(@as(u32, 1), p.patches);
        try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, add, amount, &Amount{.amount = 1}, total, &ret));
        try testing.expectEqual(@as(i64, 17), ret.total);
        try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, relay, amount, &Amount{.amount = 1}, total, &ret));
        try testing.expectEqual(@as(i64, 14), ret.total);
    }
}

test "a C++ plugin written with keel.hpp" {
    const Amount = extern struct { amount: i64 = 1 };
    const Total = extern struct { total: i64 = 0 };
    const Patches = extern struct { patches: u32 = 0 };
    const Frame = extern struct { frame: u64 = 0 };
    const amount = keel.field.Describe(Amount).hash;
    const total = keel.field.Describe(Total).hash;
    const full: abi.Outcome = @enumFromInt(abi.Outcome.user_base + 1);

    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var host: Host = undefined;
    try host.init(testing.allocator, threaded.io(), .{.max_servers = 16, .max_actions = 64, .scratch_size = 4096});
    defer host.deinit();
    try host.build(options.zig_dir);
    try host.build(options.c_counter_dir);
    try host.build(options.cpp_counter_dir);
    try host.build(options.cpp_hud_dir);
    const rt = host.start();

    const sid = try rt.findServer("cpp_counter");
    const mirror = try rt.findAction(sid, "mirror");
    const info = try rt.actionInfo(mirror);
    try expectSameStruct(&keel.field.Describe(Mapped).desc, info.arg.?);
    try expectSameStruct(&keel.field.Describe(Mapped).desc, info.ret.?);
    try testing.expect(info.flags.readonly);

    const counter = try rt.server(Counter);
    try rt.lifecycle(try rt.action(counter, .init), .{});
    const c_counter = try rt.findServer("c_counter");
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_lifecycle(rt.raw, try rt.findAction(c_counter, "init"), .none, null, .none, null));
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_lifecycle(rt.raw, try rt.findAction(sid, "init"), .none, null, .none, null));

    const add = try rt.findAction(sid, "add");
    var ret: Total = .{};
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, add, amount, &Amount{.amount = 5}, total, &ret));
    try testing.expectEqual(@as(i64, 15), ret.total);
    try testing.expectEqual(full, rt.raw.call_ptr(rt.raw, add, amount, &Amount{.amount = 1000}, total, &ret));
    try testing.expectEqualStrings("Full", rt.lastError());

    const relay = try rt.findAction(sid, "relay");
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, relay, amount, &Amount{.amount = 2}, total, &ret));
    try testing.expectEqual(@as(i64, 12), ret.total);
    try testing.expectEqual(full, rt.raw.call_ptr(rt.raw, relay, amount, &Amount{.amount = 1000}, total, &ret));
    try testing.expectEqualStrings("Full", rt.lastError());

    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, try rt.findAction(sid, "relay_c"), amount, &Amount{.amount = 3}, total, &ret));
    try testing.expectEqual(@as(i64, 13), ret.total);
    try expectMirror(rt, mirror);

    const hud = try rt.findServer("cpp_hud");
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_lifecycle(rt.raw, try rt.findAction(hud, "init"), .none, null, .none, null));
    const show = try rt.findAction(hud, "show");
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, show, amount, &Amount{.amount = 4}, total, &ret));
    try testing.expectEqual(@as(i64, 19), ret.total);
    try testing.expectEqual(full, rt.raw.call_ptr(rt.raw, show, amount, &Amount{.amount = 1000}, total, &ret));
    var frame: Frame = .{};
    try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, try rt.findAction(hud, "clock"), amount, &Amount{.amount = 7}, keel.field.Describe(Frame).hash, &frame));
    try testing.expectEqual(@as(u64, 107), frame.frame);

    if(comptime Host.build_options.hot_reload) {
        try host.patch(options.cpp_counter_history_dir, .fromMilliseconds(1000));
        var p: Patches = .{};
        try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, try rt.findAction(sid, "patches"), .none, null, keel.field.Describe(Patches).hash, &p));
        try testing.expectEqual(@as(u32, 1), p.patches);
        try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, add, amount, &Amount{.amount = 1}, total, &ret));
        try testing.expectEqual(@as(i64, 21), ret.total);
        try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, relay, amount, &Amount{.amount = 1}, total, &ret));
        try testing.expectEqual(@as(i64, 13), ret.total);
        try testing.expectEqual(abi.Outcome.ok, rt.raw.call_ptr(rt.raw, show, amount, &Amount{.amount = 1}, total, &ret));
        try testing.expectEqual(@as(i64, 23), ret.total);
    }
}
