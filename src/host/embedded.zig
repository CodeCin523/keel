const std = @import("std");
const keel = @import("keel");
const servers = @import("keel_server");
const Host = @import("Host.zig");
const opts = Host.build_options;

pub const reserved = "keel";

pub fn reservedServer(name: []const u8) bool {
    if(!std.mem.startsWith(u8, name, "Keel")) return false;
    return name.len == 4 or std.ascii.isUpper(name[4]);
}

const entries = .{
    .{servers.Io, opts.server_io},
    .{servers.Log, opts.server_log},
};

// what install will take of the tables, counting only the servers this build compiled in
const wanted = blk: {
    var servers_: u16 = 0;
    var actions_: u16 = 0;
    for (entries) |e| {
        if(e[1]) {
            servers_ += 1;
            actions_ += @intCast(keel.Server(e[0]).manifest.actions.len);
        }
    }
    break :blk .{.servers = servers_, .actions = actions_};
};

pub fn install(host: *Host) !void {
    // the loading path checks this for libraries; nothing checks it for us
    if(host.server_count + wanted.servers > host.servers.len) return error.Capacity;
    if(host.action_count + wanted.actions > host.actions.len) return error.Capacity;

    const plugin: u16 = @intCast(host.records.items.len);
    try host.records.append(host.gpa, .{
        .hash = 0,
        .plugin = .from(reserved),
        .version = servers.version,
        .dependencies = &.{},
        .files = &.{},
    });

    inline for (entries) |e| {
        if(comptime e[1]) {
            const S = e[0];
            const m = &keel.Server(S).manifest;
            const sid = host.commitServer(m.*, try host.prepareServer(m), plugin);
            // a server without a lifecycle is alive now; the rest once their init has run
            if(m.flags.no_lifecycle) host.markAlive(sid);
            if(comptime @hasDecl(S, "setup")) {
                // a server with no state of its own was allocated none: any aligned address will do
                const raw = host.servers[@intFromEnum(sid)].state orelse @as(*anyopaque, @ptrFromInt(@alignOf(S)));
                const state: *S = @ptrCast(@alignCast(raw));
                state.setup(host.io);
            }
        }
    }
}

const both_servers = opts.server_io and opts.server_log;

test "the host registers the servers it was built with" {
    if(comptime !both_servers) return error.SkipZigTest;
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();

    var host: Host = undefined;
    try host.init(testing.allocator, threaded.io(), .{.max_servers = 4, .max_actions = 8, .scratch_size = 1024});
    defer host.deinit();

    // all of them under one record, the one no library may claim
    try testing.expectEqual(@as(usize, 1), host.records.items.len);
    try testing.expectEqualStrings(reserved, host.records.items[0].plugin.slice());

    const rt = host.start();
    const io = try rt.server(servers.Io);
    const log = try rt.server(servers.Log);

    const host_io = try rt.action(io, .host_io);
    const log_init = try rt.action(log, .init);
    try testing.expectError(error.NotAlive, rt.call(host_io, .{}));
    try testing.expectError(error.NotAlive, rt.lifecycle(log_init, .{}));
    try testing.expectEqualStrings("KeelIo", rt.lastError());

    try rt.lifecycle(try rt.action(io, .init), .{});
    try rt.lifecycle(log_init, .{});

    const got = try rt.call(host_io, .{});
    try testing.expectEqual(threaded.io().userdata, got.unwrap().userdata);
    try testing.expectEqual(threaded.io().vtable, got.unwrap().vtable);
}

test "a host too small for keel's own servers says so" {
    if(comptime wanted.servers == 0) return error.SkipZigTest;
    const testing = std.testing;
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();

    var host: Host = undefined;
    try testing.expectError(error.Capacity, host.init(testing.allocator, threaded.io(), .{.max_servers = 4, .max_actions = 0, .scratch_size = 1024}));
}

test "keel's own server names are reserved, and only those" {
    const expect = std.testing.expect;
    try expect(reservedServer("Keel"));
    try expect(reservedServer("KeelIo"));
    try expect(reservedServer("KeelPlatform"));
    // a capital after `Keel` is what makes it keel's: an author's own word stays theirs
    try expect(!reservedServer("Keelhaul"));
    try expect(!reservedServer("KeelhaulWorld"));
    try expect(!reservedServer("keelIo"));
    try expect(!reservedServer("MyKeelIo"));
    try expect(!reservedServer("Kee"));
    try expect(!reservedServer(""));
}
