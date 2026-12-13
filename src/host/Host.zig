const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const load = @import("load.zig");
const builder_ = @import("builder.zig");

const Host = @This();
pub const Context = @import("Context.zig");
pub const build_options = @import("keel_host_options");

const safety = std.debug.runtime_safety;
const context_chunk = 64;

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
};

pub const Guard = struct {
    lock: std.Io.RwLock,
    pinned: bool,
    self_sync: bool,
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
    alive: std.atomic.Value(bool),
    plugin: u16,
};

pub const Library = struct {
    file: []const u8,
    hash: u64,
    plugin: abi.Name,
    version: abi.Version,
    dependencies: []const abi.Dependency,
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
epoch: std.atomic.Value(u32),
drained: std.atomic.Value(u32),
patch_timeout: std.Io.Duration,

init_order: []abi.ServerId,
init_count: u16,

main: *Context,
free_contexts: ?*Context,
context_chunks: std.ArrayList([]Context),
scratch_size: u64,
live_contexts: if(safety) u32 else void,

state: State,
builder: abi.Builder,
libraries: std.ArrayList(std.DynLib),
records: std.ArrayList(Library),
patch_dirs: std.ArrayList([]const u8),
retired: std.ArrayList(Retired),
current_candidate: u16,
staging: ?*std.ArrayList(load.Staged),
copies: u32,
arena: std.heap.ArenaAllocator,


// ################################################################################ //
// # LIFETIME                                                                     # //
// ################################################################################ //

pub fn init(host: *Host, gpa: std.mem.Allocator, io: std.Io, options: Options) !void {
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
        .epoch = .init(0),
        .drained = .init(0),
        .patch_timeout = .fromNanoseconds(0),
        .init_order = init_order,
        .init_count = 0,
        .main = undefined,
        .free_contexts = null,
        .context_chunks = .empty,
        .scratch_size = options.scratch_size,
        .live_contexts = if(safety) 0 else {},
        .state = .building,
        .builder = builder_.template,
        .libraries = .empty,
        .records = .empty,
        .patch_dirs = .empty,
        .retired = .empty,
        .current_candidate = 0,
        .staging = null,
        .copies = 0,
        .arena = .init(gpa),
    };
    host.builder.ctx = host;

    errdefer {
        for (host.context_chunks.items) |chunk| gpa.free(chunk);
        host.context_chunks.deinit(gpa);
    }
    const main = try host.acquireContext();
    const scratch = try gpa.alloc(u8, options.scratch_size);
    errdefer gpa.free(scratch);
    main.init(host, scratch, try gpa.alloc(u16, options.max_servers));
    if(safety) main.owner = .init(std.Thread.getCurrentId());
    host.main = main;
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

    for (host.context_chunks.items) |chunk| {
        for (chunk) |*c| {
            if(c.scratch_ptr.len != 0) host.gpa.free(c.scratch_ptr);
            if(c.holds.len != 0) host.gpa.free(c.holds);
        }
        host.gpa.free(chunk);
    }
    host.context_chunks.deinit(host.gpa);

    host.gpa.free(host.init_order);
    host.gpa.free(host.guards);
    host.gpa.free(host.servers);
    host.gpa.free(host.actions);

    for (host.libraries.items) |*lib| lib.close();
    host.libraries.deinit(host.gpa);
    for (host.patch_dirs.items) |path| {
        var dir = std.Io.Dir.cwd().openDir(host.io, path, .{}) catch continue;
        defer dir.close(host.io);
        dir.deleteTree(host.io, ".keel") catch {};
    }
    host.patch_dirs.deinit(host.gpa);
    host.arena.deinit();
    host.* = undefined;
}

pub fn build(host: *Host, dir_path: []const u8) !void {
    std.debug.assert(host.state == .building);
    host.main.last_error_len = 0;
    try load.load(host, dir_path);
}

pub fn start(host: *Host) keel.Runtime {
    std.debug.assert(host.state == .building);
    host.state = .running;
    return .{.raw = &host.main.runtime};
}

pub fn patch(host: *Host, dir_path: []const u8, timeout: std.Io.Duration) !void {
    if(comptime !build_options.hot_reload) @compileError("keel: Host.patch needs -Dhot-reload=true");
    std.debug.assert(host.state == .running);
    if(safety) {
        const owner = host.main.owner.load(.monotonic);
        std.debug.assert(owner == 0 or owner == std.Thread.getCurrentId());
        std.debug.assert(host.main.depth.raw == 0);
    }
    host.main.last_error_len = 0;
    host.patch_timeout = timeout;
    try load.load(host, dir_path);
}


// ################################################################################ //
// # GATE                                                                         # //
// ################################################################################ //

pub fn closeGate(host: *Host) abi.Error!void {
    if(comptime !build_options.thread_safe) return;
    _ = host.epoch.fetchAdd(1, .seq_cst);
    const deadline: std.Io.Clock.Timestamp = .fromNow(host.io, .{.raw = host.patch_timeout, .clock = .awake});
    while(true) {
        const seen = host.drained.load(.seq_cst);
        if(host.othersIdle()) return;
        const now: std.Io.Clock.Timestamp = .now(host.io, .awake);
        if(now.compare(.gte, deadline)) {
            host.openGate();
            return error.Busy;
        }
        const recheck = now.addDuration(.{.raw = .fromMilliseconds(1), .clock = .awake});
        const until = if(recheck.compare(.lt, deadline)) recheck else deadline;
        host.io.futexWaitTimeout(u32, &host.drained.raw, seen, .{.deadline = until}) catch {};
    }
}

pub fn openGate(host: *Host) void {
    if(comptime !build_options.thread_safe) return;
    _ = host.epoch.fetchAdd(1, .seq_cst);
    host.io.futexWake(u32, &host.epoch.raw, std.math.maxInt(u32));
}

pub fn drain(host: *Host) void {
    _ = host.drained.fetchAdd(1, .seq_cst);
    host.io.futexWake(u32, &host.drained.raw, 1);
}

pub fn othersIdle(host: *Host) bool {
    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    for (host.context_chunks.items) |chunk| {
        for (chunk) |*c| {
            if(c != host.main and c.depth.load(.seq_cst) != 0 and !c.parked.load(.seq_cst)) return false;
        }
    }
    return true;
}


// ################################################################################ //
// # SERVERS                                                                      # //
// ################################################################################ //

pub fn deinitServers(host: *Host) void {
    if(safety) {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        std.debug.assert(host.live_contexts == 0);
        const owner = host.main.owner.load(.monotonic);
        std.debug.assert(owner == 0 or owner == std.Thread.getCurrentId());
    }

    const rt = &host.main.runtime;
    while(host.init_count > 0) {
        host.init_count -= 1;
        const sid = @intFromEnum(host.init_order[host.init_count]);
        const cold = &host.server_cold.items[sid];
        cold.alive.store(false, .release);
        if(cold.manifest.deinit) |d| d(host.servers[sid].state, rt);
    }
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
    host.guards[host.server_count] = .{.lock = .init, .pinned = m.flags.pinned, .self_sync = m.flags.self_sync};
    host.server_cold.appendAssumeCapacity(.{.manifest = m, .action_ids = p.action_ids, .alive = .init(false), .plugin = plugin});
    host.server_ids.putAssumeCapacity(m.name.slice(), sid);
    host.server_count += 1;
    return sid;
}

pub fn addAction(host: *Host, ids: *std.StringArrayHashMapUnmanaged(abi.ActionId), sid: abi.ServerId, a: *const abi.ActionManifest) void {
    ids.putAssumeCapacity(a.name.slice(), .{.server = sid, .action = @enumFromInt(host.action_count)});
    host.actions[host.action_count] = .{.func = a.func.?, .arg_hash = .of(a.arg), .ret_hash = .of(a.ret), .flags = a.flags};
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

    const cold = &host.server_cold.items[@intFromEnum(server)];
    if(cold.alive.load(.monotonic)) return;
    std.debug.assert(host.init_count < host.init_order.len);
    host.init_order[host.init_count] = server;
    host.init_count += 1;
    cold.alive.store(true, .release);
}


// ################################################################################ //
// # CONTEXT POOL                                                                 # //
// ################################################################################ //

pub fn acquireContext(host: *Host) abi.Error!*Context {
    if(host.free_contexts) |c| {
        host.free_contexts = c.next_free;
        return c;
    }

    const chunk = try host.gpa.alloc(Context, context_chunk);
    errdefer host.gpa.free(chunk);
    try host.context_chunks.append(host.gpa, chunk);

    for (chunk) |*c| {
        c.scratch_ptr = &.{};
        c.holds = &.{};
        c.alive = false;
        c.depth = .init(0);
    }
    for (chunk[1..]) |*c| {
        c.next_free = host.free_contexts;
        host.free_contexts = c;
    }
    return &chunk[0];
}

pub fn releaseContext(host: *Host, ctx: *Context) void {
    ctx.alive = false;
    ctx.scratch_cur = 0;
    ctx.depth.store(0, .seq_cst);
    ctx.parked.store(false, .seq_cst);
    if(safety) return;
    ctx.next_free = host.free_contexts;
    host.free_contexts = ctx;
}
