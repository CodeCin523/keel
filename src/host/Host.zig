const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const load = @import("load.zig");
const DynLib = @import("DynLib.zig");
const builder_ = @import("builder.zig");
const runtime_ = @import("runtime.zig");

const Host = @This();
pub const Thread = @import("Thread.zig");
pub const embedded = @import("embedded.zig");
pub const build_options = @import("keel_host_options");
// the servers built in, not the host
pub const version = @import("keel_server").version;

const safety = std.debug.runtime_safety;
const thread_chunk = 64;

var instance: if(safety) ?*Host else void = if(safety) null else {};

pub const Options = struct {
    max_servers: u16 = 1024,
    max_actions: u16 = 16384,
    scratch_size: u64 = 1 << 20,
};

pub const State = enum {
    building,
    running,
};

pub const ActionHot = extern struct {
    func: abi.ActionFn,
    arg_hash: abi.StructHash,
    ret_hash: abi.StructHash,
    flags: abi.ActionFlags,
    server: abi.ServerId,
};

pub const Guard = struct {
    lock: std.Io.RwLock,
    pinned: bool,
    self_sync: bool,
    alive: std.atomic.Value(bool),
    initializer: std.atomic.Value(?*Thread),
};

pub const hold_write: u16 = 0x8000;
pub const hold_count: u16 = 0x7FFF;
pub const ServerHot = extern struct {
    state: ?*anyopaque,
    state_hash: abi.StructHash,
};

pub const ActionCold = struct {
    manifest: abi.ActionManifest,
};
pub const ServerCold = struct {
    manifest: abi.ServerManifest,
    action_ids: std.StringArrayHashMapUnmanaged(abi.ActionId),
    plugin: u16,
};

pub const Library = struct {
    hash: u64,
    plugin: abi.Name,
    version: abi.Version,
    dependencies: []const abi.Dependency,
    // its file name, and its own name if it has one (soname, install name, export name)
    files: []const []const u8,
};

pub const Retired = struct {
    layout: ?*const abi.Struct,
    state: ?*anyopaque,
};

pub const Prepared = struct {
    action_ids: std.StringArrayHashMapUnmanaged(abi.ActionId),
    state: ?*anyopaque,
};

actions: []ActionHot,
servers: []ServerHot,
guards: []Guard,
action_count: u16,
server_count: u16,

action_cold: std.ArrayList(ActionCold),
server_cold: std.ArrayList(ServerCold),
server_ids: std.StringArrayHashMapUnmanaged(abi.ServerId),

gpa: std.mem.Allocator,
io: std.Io,
mutex: std.Io.Mutex,
tables: std.Io.RwLock,
epoch: std.atomic.Value(u32),
drained: std.atomic.Value(u32),

init_order: []abi.ServerId,
init_count: u16,

runtime: abi.Runtime,
main: *Thread,
free_threads: ?*Thread,
thread_chunks: std.ArrayList([]Thread),
scratch_size: u64,
live_threads: if(safety) u32 else void,

state: State,
builder: abi.Builder,
libraries: std.ArrayList(DynLib),
records: std.ArrayList(Library),
patch_dirs: std.ArrayList([]const u8),
retired: std.ArrayList(Retired),
current_candidate: u16,
staging: ?*std.ArrayList(load.Staged),
copies: u32,
copy_dir: [22]u8,
arena: std.heap.ArenaAllocator,


// ################################################################################ //
// # LIFETIME                                                                     # //
// ################################################################################ //

pub fn init(host: *Host, gpa: std.mem.Allocator, io: std.Io, options: Options) !void {
    try host.initTables(gpa, io, options);
    errdefer host.deinit();
    try embedded.install(host);
}

fn initTables(host: *Host, gpa: std.mem.Allocator, io: std.Io, options: Options) !void {
    if(safety) std.debug.assert(instance == null and Thread.local.current == null);
    const actions = try gpa.alloc(ActionHot, options.max_actions);
    errdefer gpa.free(actions);
    const servers = try gpa.alloc(ServerHot, options.max_servers);
    errdefer gpa.free(servers);
    const init_order = try gpa.alloc(abi.ServerId, options.max_servers);
    errdefer gpa.free(init_order);
    const guards = try gpa.alloc(Guard, options.max_servers);
    errdefer gpa.free(guards);

    host.* = .{
        .actions = actions,
        .servers = servers,
        .guards = guards,
        .action_count = 0,
        .server_count = 0,
        .action_cold = .empty,
        .server_cold = .empty,
        .server_ids = .empty,
        .gpa = gpa,
        .io = io,
        .mutex = .init,
        .tables = .init,
        .epoch = .init(0),
        .drained = .init(0),
        .init_order = init_order,
        .init_count = 0,
        .runtime = runtime_.template,
        .main = undefined,
        .free_threads = null,
        .thread_chunks = .empty,
        .scratch_size = options.scratch_size,
        .live_threads = if(safety) 0 else {},
        .state = .building,
        .builder = builder_.template,
        .libraries = .empty,
        .records = .empty,
        .patch_dirs = .empty,
        .retired = .empty,
        .current_candidate = 0,
        .staging = null,
        .copies = 0,
        .copy_dir = undefined,
        .arena = .init(gpa),
    };
    host.builder.ctx = host;
    host.runtime.host = host;
    var tag: [8]u8 = undefined;
    io.random(&tag);
    _ = std.fmt.bufPrint(&host.copy_dir, ".keel/{x:0>16}", .{std.mem.readInt(u64, &tag, .little)}) catch unreachable;

    errdefer host.freeThreads();
    host.main = try host.startThread();
    if(safety) instance = host;
}

pub fn deinit(host: *Host) void {
    host.deinitServers();

    for (host.server_cold.items, 0..) |*cold, i| {
        host.freeState(cold.manifest.state, host.servers[i].state);
        cold.action_ids.deinit(host.gpa);
    }
    for (host.retired.items) |r| host.freeState(r.layout, r.state);
    host.retired.deinit(host.gpa);
    host.records.deinit(host.gpa);
    host.server_cold.deinit(host.gpa);
    host.action_cold.deinit(host.gpa);
    host.server_ids.deinit(host.gpa);

    host.exitThread(host.main);
    host.freeThreads();
    if(safety) instance = null;

    host.gpa.free(host.init_order);
    host.gpa.free(host.guards);
    host.gpa.free(host.servers);
    host.gpa.free(host.actions);

    for (host.libraries.items) |*lib| lib.close();
    host.libraries.deinit(host.gpa);
    for (host.patch_dirs.items) |path| {
        var dir = std.Io.Dir.cwd().openDir(host.io, path, .{}) catch continue;
        defer dir.close(host.io);
        dir.deleteTree(host.io, &host.copy_dir) catch {};
        dir.deleteDir(host.io, ".keel") catch {};
    }
    host.patch_dirs.deinit(host.gpa);
    host.arena.deinit();
    host.* = undefined;
}

pub fn build(host: *Host, dir_path: []const u8) !void {
    std.debug.assert(host.state == .building);
    if(safety) std.debug.assert(Thread.local.current == host.main);
    Thread.clearError();
    try load.load(host, dir_path, .zero);
}

pub fn start(host: *Host) keel.Runtime {
    std.debug.assert(host.state == .building);
    host.state = .running;
    return .{.raw = &host.runtime};
}

pub fn patch(host: *Host, dir_path: []const u8, timeout: std.Io.Duration) !void {
    if(comptime !build_options.hot_reload) @compileError("keel: Host.patch needs -Dhot-reload=true");
    std.debug.assert(host.state == .running);
    if(safety) std.debug.assert(Thread.local.current == host.main and host.main.non_pinned == 0 and host.main.locks == 0);
    Thread.clearError();
    try load.load(host, dir_path, timeout);
}

pub fn fromRt(rt: ?*const abi.Runtime) abi.Error!*Host {
    const r = rt orelse return if(safety) error.InvalidArg else unreachable;
    const h = r.host orelse return if(safety) error.InvalidArg else unreachable;
    const host: *Host = @ptrCast(@alignCast(h));
    if(safety and r != &host.runtime) return error.InvalidArg;
    return host;
}


// ################################################################################ //
// # RELOAD                                                                       # //
// ################################################################################ //

pub fn closeGate(host: *Host, timeout: std.Io.Duration) abi.Error!void {
    if(comptime !build_options.multi_threaded) return;
    _ = host.epoch.fetchAdd(1, .seq_cst);
    const deadline: std.Io.Clock.Timestamp = .fromNow(host.io, .{.raw = timeout, .clock = .awake});
    while(true) {
        const seen = host.drained.load(.seq_cst);
        if(host.othersParked()) {
            host.tables.lockUncancelable(host.io);
            if(host.othersParked()) return;
            host.tables.unlock(host.io);
        }
        const now: std.Io.Clock.Timestamp = .now(host.io, .awake);
        if(now.compare(.gte, deadline)) {
            host.endReload();
            return error.Busy;
        }
        const recheck = now.addDuration(.{.raw = .fromMilliseconds(1), .clock = .awake});
        const until = if(recheck.compare(.lt, deadline)) recheck else deadline;
        host.io.futexWaitTimeout(u32, &host.drained.raw, seen, .{.deadline = until}) catch {};
    }
}

pub fn openGate(host: *Host) void {
    if(comptime !build_options.multi_threaded) return;
    host.tables.unlock(host.io);
    host.endReload();
}

fn endReload(host: *Host) void {
    _ = host.epoch.fetchAdd(1, .seq_cst);
    host.io.futexWake(u32, &host.epoch.raw, std.math.maxInt(u32));
}

pub fn drain(host: *Host) void {
    _ = host.drained.fetchAdd(1, .seq_cst);
    host.io.futexWake(u32, &host.drained.raw, 1);
}

pub fn waitReload(host: *Host, epoch: u32) void {
    while(host.epoch.load(.seq_cst) == epoch) host.io.futexWaitUncancelable(u32, &host.epoch.raw, epoch);
}

fn othersParked(host: *Host) bool {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    for (host.thread_chunks.items) |chunk| {
        for (chunk) |*t| {
            if(t.started and t != host.main and !t.parked.load(.seq_cst)) return false;
        }
    }
    return true;
}

pub fn readTables(host: *Host) bool {
    if(comptime !build_options.multi_threaded or !build_options.hot_reload) return false;
    if(Thread.local.current != null or Thread.local.patching) return false;
    host.tables.lockSharedUncancelable(host.io);
    return true;
}

pub fn doneTables(host: *Host, locked: bool) void {
    if(locked) host.tables.unlockShared(host.io);
}


// ################################################################################ //
// # SERVERS                                                                      # //
// ################################################################################ //

pub fn deinitServers(host: *Host) void {
    if(safety) {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        std.debug.assert(host.live_threads == 1 and Thread.local.current == host.main);
    }

    const rt = &host.runtime;
    while(host.init_count > 0) {
        const alive = host.init_order[0..host.init_count];
        const next = lastUnneeded(host.server_cold.items, alive);
        const sid = @intFromEnum(alive[next]);
        std.mem.copyForwards(abi.ServerId, alive[next..alive.len - 1], alive[next + 1..]);
        host.init_count -= 1;
        const cold = &host.server_cold.items[sid];
        if(cold.manifest.deinit) |d| d(host.servers[sid].state, rt);
        host.guards[sid].alive.store(false, .release);
    }
}

fn lastUnneeded(cold: []const ServerCold, alive: []const abi.ServerId) usize {
    var i = alive.len;
    next: while(i > 0) {
        i -= 1;
        const name = cold[@intFromEnum(alive[i])].manifest.name;
        for (alive) |other| {
            if(other == alive[i]) continue;
            for (cold[@intFromEnum(other)].manifest.dependencies.items()) |dep| {
                if(dep.name.eql(name)) continue :next;
            }
        }
        return i;
    }
    return alive.len - 1;
}

pub fn prepareServer(host: *Host, m: *const abi.ServerManifest) std.mem.Allocator.Error!Prepared {
    try host.server_cold.ensureUnusedCapacity(host.gpa, 1);
    try host.action_cold.ensureUnusedCapacity(host.gpa, m.actions.len);
    try host.server_ids.ensureUnusedCapacity(host.gpa, 1);
    var action_ids: std.StringArrayHashMapUnmanaged(abi.ActionId) = .empty;
    try action_ids.ensureTotalCapacity(host.gpa, m.actions.len);
    errdefer action_ids.deinit(host.gpa);
    return .{.action_ids = action_ids, .state = try host.allocState(m.state, m.state_default)};
}

pub fn dropPrepared(host: *Host, m: *const abi.ServerManifest, prepared: *Prepared) void {
    prepared.action_ids.deinit(host.gpa);
    host.freeState(m.state, prepared.state);
}

pub fn commitServer(host: *Host, m: abi.ServerManifest, prepared: Prepared, plugin: u16) abi.ServerId {
    var p = prepared;
    const sid: abi.ServerId = @enumFromInt(host.server_count);
    for (m.actions.items()) |*a| host.addAction(&p.action_ids, sid, a);
    host.servers[host.server_count] = .{.state = p.state, .state_hash = .of(m.state)};
    host.guards[host.server_count] = .{.lock = .init, .pinned = m.flags.pinned, .self_sync = m.flags.self_sync, .alive = .init(false), .initializer = .init(null)};
    host.server_cold.appendAssumeCapacity(.{.manifest = m, .action_ids = p.action_ids, .plugin = plugin});
    host.server_ids.putAssumeCapacity(m.name.slice(), sid);
    host.server_count += 1;
    return sid;
}

pub fn addAction(host: *Host, ids: *std.StringArrayHashMapUnmanaged(abi.ActionId), sid: abi.ServerId, a: *const abi.ActionManifest) void {
    ids.putAssumeCapacity(a.name.slice(), .{.server = sid, .action = @enumFromInt(host.action_count)});
    host.actions[host.action_count] = .{.func = a.func.?, .arg_hash = .of(a.arg), .ret_hash = .of(a.ret), .flags = a.flags, .server = sid};
    host.action_cold.appendAssumeCapacity(.{.manifest = a.*});
    host.action_count += 1;
}

pub fn allocState(host: *Host, layout: ?*const abi.Struct, default: ?*const anyopaque) std.mem.Allocator.Error!?*anyopaque {
    const t = layout orelse return null;
    if(t.size == 0) return null;
    const p = host.gpa.rawAlloc(t.size, .fromByteUnits(t.alignment), @returnAddress()) orelse return error.OutOfMemory;
    if(default) |d| @memcpy(p[0..t.size], @as([*]const u8, @ptrCast(d))) else @memset(p[0..t.size], 0);
    return p;
}

pub fn freeState(host: *Host, layout: ?*const abi.Struct, state: ?*anyopaque) void {
    const t = layout orelse return;
    const p = state orelse return;
    host.gpa.rawFree(@as([*]u8, @ptrCast(p))[0..t.size], .fromByteUnits(t.alignment), @returnAddress());
}

pub fn markAlive(host: *Host, server: abi.ServerId) void {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);

    const guard = &host.guards[@intFromEnum(server)];
    if(guard.alive.load(.monotonic)) return;
    std.debug.assert(host.init_count < host.init_order.len);
    host.init_order[host.init_count] = server;
    host.init_count += 1;
    guard.alive.store(true, .release);
}

pub fn isAlive(host: *Host, server: abi.ServerId) bool {
    return host.guards[@intFromEnum(server)].alive.load(.acquire);
}

pub inline fn reachable(host: *Host, t: *Thread, server: abi.ServerId) bool {
    const guard = &host.guards[@intFromEnum(server)];
    return guard.alive.load(.acquire) or guard.initializer.load(.monotonic) == t;
}


pub fn validServer(host: *Host, server: abi.ServerId) bool {
    return @intFromEnum(server) < host.server_count;
}
pub fn validAction(host: *Host, action: abi.ActionId) bool {
    return @intFromEnum(action.action) < host.action_count and host.actions[@intFromEnum(action.action)].server == action.server;
}

pub inline fn getServer(host: *Host, server: abi.ServerId) *ServerHot {
    return &host.servers[@intFromEnum(server)];
}
pub inline fn getAction(host: *Host, action: abi.ActionId) *ActionHot {
    return &host.actions[@intFromEnum(action.action)];
}
pub inline fn getServerCold(host: *Host, server: abi.ServerId) *ServerCold {
    return &host.server_cold.items[@intFromEnum(server)];
}
pub inline fn getActionCold(host: *Host, action: abi.ActionId) *ActionCold {
    return &host.action_cold.items[@intFromEnum(action.action)];
}


// ################################################################################ //
// # THREAD POOL                                                                  # //
// ################################################################################ //

pub fn startThread(host: *Host) abi.Error!*Thread {
    const locked = host.readTables();
    defer host.doneTables(locked);
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);

    const t = host.free_threads orelse try host.growThreads();
    if(t.scratch.len == 0) t.scratch = try host.gpa.alloc(u8, host.scratch_size);
    if(t.holds.len == 0) {
        t.holds = try host.gpa.alloc(u16, host.guards.len);
        @memset(t.holds, 0);
    }
    host.free_threads = t.next_free;
    t.init(host);
    if(safety) host.live_threads += 1;
    Thread.local.current = t;
    return t;
}

pub fn exitThread(host: *Host, t: *Thread) void {
    Thread.local.current = null;
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);

    t.started = false;
    t.parked.store(false, .seq_cst);
    t.next_free = host.free_threads;
    host.free_threads = t;
    if(safety) host.live_threads -= 1;
}

fn growThreads(host: *Host) abi.Error!*Thread {
    const chunk = try host.gpa.alloc(Thread, thread_chunk);
    errdefer host.gpa.free(chunk);
    try host.thread_chunks.append(host.gpa, chunk);

    for (chunk) |*t| {
        t.* = .{.host = host, .scratch = &.{}, .scratch_cur = 0, .holds = &.{}, .non_pinned = 0, .locks = 0, .started = false, .parked = .init(false), .next_free = host.free_threads};
        host.free_threads = t;
    }
    return host.free_threads.?;
}

fn freeThreads(host: *Host) void {
    for (host.thread_chunks.items) |chunk| {
        for (chunk) |*t| {
            if(t.scratch.len != 0) host.gpa.free(t.scratch);
            if(t.holds.len != 0) host.gpa.free(t.holds);
        }
        host.gpa.free(chunk);
    }
    host.thread_chunks.deinit(host.gpa);
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

const testing = std.testing;

fn testServer(comptime name: []const u8, dependencies: []const abi.Dependency) ServerCold {
    return .{.manifest = .{
        .name = .from(name),
        .version = .init(0, 1, 0),
        .flags = .{},
        .state = null,
        .state_default = null,
        .deinit = null,
        .patch = null,
        .actions = .empty,
        .dependencies = .from(dependencies),
    }, .action_ids = .empty, .plugin = 0};
}

test "deinit order follows dependencies" {
    const on_n = [_]abi.Dependency{.{.name = .from("n"), .want = .init(0, 1, 0)}};
    const on_s = [_]abi.Dependency{.{.name = .from("s"), .want = .init(0, 1, 0)}};
    const on_p = [_]abi.Dependency{.{.name = .from("p"), .want = .init(0, 1, 0)}};
    const on_q = [_]abi.Dependency{.{.name = .from("q"), .want = .init(0, 1, 0)}};
    const cold = [_]ServerCold{
        testServer("a", &.{}), testServer("s", &on_n), testServer("n", &.{}), testServer("x", &on_s),
        testServer("p", &on_q), testServer("q", &on_p),
    };
    const id = struct {
        fn of(i: u16) abi.ServerId {
            return @enumFromInt(i);
        }
    }.of;

    try testing.expectEqual(@as(usize, 1), lastUnneeded(&cold, &.{id(0), id(1), id(2)}));
    try testing.expectEqual(@as(usize, 1), lastUnneeded(&cold, &.{id(0), id(2)}));
    try testing.expectEqual(@as(usize, 1), lastUnneeded(&cold, &.{id(0), id(3), id(1), id(2)}));
    try testing.expectEqual(@as(usize, 1), lastUnneeded(&cold, &.{id(2), id(0)}));
    try testing.expectEqual(@as(usize, 0), lastUnneeded(&cold, &.{id(0), id(4), id(5)}));
    try testing.expectEqual(@as(usize, 1), lastUnneeded(&cold, &.{id(4), id(5)}));
}
