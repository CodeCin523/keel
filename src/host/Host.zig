const std = @import("std");
const builtin = @import("builtin");
const keel = @import("keel");
const abi = keel.abi;
const ir = @import("ir.zig");

const Host = @This();

const safety = std.debug.runtime_safety;
const context_chunk = 64;

pub const Options = struct {
    max_servers: u16 = 1024,
    max_actions: u16 = 16384,
    scratch_size: u64 = 1 << 20,
};

const State = enum {
    building,
    running,
};

const ActionHot = extern struct {
    func: abi.ActionFn,
    arg_hash: abi.StructHash,
    ret_hash: abi.StructHash,
};
const ServerHot = extern struct {
    state: ?*anyopaque,
    state_hash: abi.StructHash,
};

const ActionCold = struct {
    manifest: abi.ActionManifest,
};
const ServerCold = struct {
    manifest: abi.ServerManifest,
    action_ids: std.StringArrayHashMapUnmanaged(abi.ActionId),
    alive: std.atomic.Value(bool),
    plugin: u16,
};

const Library = struct {
    file: []const u8,
    hash: u64,
    plugin: abi.Name,
    version: abi.Version,
    dependencies: []const abi.Dependency,
};

const Candidate = struct {
    lib: std.DynLib,
    manifest: *const abi.PluginManifest,
    build: abi.BuildFn,
    record: Library,
    existing: ?u16,
    mark: enum { none, visiting, done },
};

const Staged = struct {
    manifest: abi.ServerManifest,
    candidate: u16,
};

const Plan = struct {
    manifest: *const abi.ServerManifest,
    candidate: u16,
    sid: ?abi.ServerId,
    keep: bool,
    added: usize,
    moved: bool,
    state: ?*anyopaque,
    prepared: ?Prepared,
    mark: enum { none, visiting, done },
};

const View = struct {
    version: abi.Version,
    flags: abi.ServerFlags,
    alive: bool,
};

const Retired = struct {
    layout: ?*const abi.Struct,
    state: ?*anyopaque,
};

const Prepared = struct {
    action_ids: std.StringArrayHashMapUnmanaged(abi.ActionId),
    state: ?*anyopaque,
};

actions: []ActionHot,
servers: []ServerHot,
action_count: u16,
server_count: u16,

action_cold: std.ArrayList(ActionCold),
server_cold: std.ArrayList(ServerCold),
server_ids: std.StringArrayHashMapUnmanaged(abi.ServerId),

gpa: std.mem.Allocator,
io: std.Io,
mutex: std.Io.Mutex,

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
staging: ?*std.ArrayList(Staged),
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

    host.* = .{
        .actions = actions,
        .servers = servers,
        .action_count = 0,
        .server_count = 0,
        .action_cold = .empty,
        .server_cold = .empty,
        .server_ids = .empty,
        .gpa = gpa,
        .io = io,
        .mutex = .init,
        .init_order = init_order,
        .init_count = 0,
        .main = undefined,
        .free_contexts = null,
        .context_chunks = .empty,
        .scratch_size = options.scratch_size,
        .live_contexts = if(safety) 0 else {},
        .state = .building,
        .builder = builder_template,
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
    main.init(host, try gpa.alloc(u8, options.scratch_size));
    if(safety) main.owner = .init(std.Thread.getCurrentId());
    host.main = main;
}

pub fn build(host: *Host, dir_path: []const u8) !void {
    std.debug.assert(host.state == .building);
    host.main.last_error_len = 0;
    try host.load(dir_path);
}

pub fn start(host: *Host) keel.Runtime {
    std.debug.assert(host.state == .building);
    host.state = .running;
    return .{.raw = &host.main.runtime};
}

pub fn patch(host: *Host, dir_path: []const u8) !void {
    std.debug.assert(host.state == .running);
    if(safety) {
        host.mutex.lockUncancelable(host.io);
        defer host.mutex.unlock(host.io);
        std.debug.assert(host.live_contexts == 0);
        const owner = host.main.owner.load(.monotonic);
        std.debug.assert(owner == 0 or owner == std.Thread.getCurrentId());
    }
    host.main.last_error_len = 0;
    try host.load(dir_path);
}


// ################################################################################ //
// # LOADING                                                                      # //
// ################################################################################ //

fn load(host: *Host, dir_path: []const u8) !void {
    var cands: std.ArrayList(Candidate) = .empty;
    defer cands.deinit(host.gpa);
    var committed = false;
    defer if(!committed) for (cands.items) |*c| c.lib.close();

    try host.open(dir_path, &cands);
    if(cands.items.len == 0) return;
    try host.checkPlugins(cands.items);
    const order = try host.sortPlugins(cands.items);
    defer host.gpa.free(order);

    var staged: std.ArrayList(Staged) = .empty;
    defer staged.deinit(host.gpa);
    host.staging = &staged;
    defer host.staging = null;
    for (order) |i| {
        host.current_candidate = i;
        build_fn: {
            const outcome = cands.items[i].build(&host.builder);
            if(outcome.isOk()) break :build_fn;
            if(host.main.last_error_len == 0) host.main.setError(cands.items[i].record.plugin.slice());
            return outcome.check();
        }
    }
    host.staging = null;

    try host.commit(cands.items, staged.items);
    committed = true;
}

fn open(host: *Host, dir_path: []const u8, cands: *std.ArrayList(Candidate)) !void {
    var dir = try std.Io.Dir.cwd().openDir(host.io, dir_path, .{.iterate = true});
    defer dir.close(host.io);
    var it = dir.iterate();
    while(try it.next(host.io)) |entry| {
        if(!isLibrary(entry)) continue;
        errdefer if(host.main.last_error_len == 0) host.main.setError(entry.name);

        const hash = try host.hashFile(dir, entry.name);
        const existing = host.findRecord(entry.name);
        if(existing) |ri| {
            if(host.records.items[ri].hash == hash) continue;
        }

        const path = if(existing != null) try host.copyLibrary(dir, dir_path, entry.name) else try std.fs.path.join(host.gpa, &.{dir_path, entry.name});
        defer host.gpa.free(path);
        var lib = try std.DynLib.open(path);
        errdefer lib.close();
        const m = lib.lookup(*const abi.PluginManifest, abi.export_symbol_plugin) orelse return error.MissingSymbol;
        const build_fn = lib.lookup(abi.BuildFn, abi.export_symbol_build) orelse return error.MissingSymbol;
        if(!m.name.isValid() or m.name.len == 0 or !m.dependencies.isValid()) return error.InvalidArg;
        if(!abi.Version.abi.satisfies(m.abi)) return error.Version;
        for (m.dependencies.items()) |dep| {
            if(!dep.name.isValid() or dep.name.len == 0) return error.InvalidArg;
        }

        const a = host.arena.allocator();
        const deps = try a.dupe(abi.Dependency, m.dependencies.items());
        for (deps) |*d| d.name = try copyName(a, d.name);
        try cands.append(host.gpa, .{
            .lib = lib,
            .manifest = m,
            .build = build_fn,
            .record = .{.file = try a.dupe(u8, entry.name), .hash = hash, .plugin = try copyName(a, m.name), .version = m.version, .dependencies = deps},
            .existing = existing,
            .mark = .none,
        });
    }
}

fn copyLibrary(host: *Host, dir: std.Io.Dir, dir_path: []const u8, file: []const u8) ![]u8 {
    try dir.createDirPath(host.io, ".keel");
    for (host.patch_dirs.items) |known| {
        if(std.mem.eql(u8, known, dir_path)) break;
    } else try host.patch_dirs.append(host.gpa, try host.arena.allocator().dupe(u8, dir_path));
    host.copies += 1;
    const copy_name = try std.fmt.allocPrint(host.gpa, ".keel/{d}.{s}", .{host.copies, file});
    defer host.gpa.free(copy_name);
    try std.Io.Dir.copyFile(dir, file, dir, copy_name, host.io, .{});
    return std.fs.path.join(host.gpa, &.{dir_path, copy_name});
}

fn checkPlugins(host: *Host, cands: []Candidate) abi.Error!void {
    for (cands, 0..) |*c, i| {
        errdefer if(host.main.last_error_len == 0) host.main.setError(c.record.plugin.slice());
        for (cands[0..i]) |*o| {
            if(o.record.plugin.eql(c.record.plugin)) return error.Duplicate;
        }
        if(c.existing) |ri| {
            if(!host.records.items[ri].plugin.eql(c.record.plugin)) return error.Incompatible;
        } else for (host.records.items) |r| {
            if(r.plugin.eql(c.record.plugin)) return error.Duplicate;
        }
        for (c.record.dependencies) |dep| {
            const v = host.pluginVersion(cands, dep.name) orelse return error.NotFound;
            if(!v.satisfies(dep.want)) return error.Version;
        }
    }
    for (host.records.items, 0..) |r, ri| {
        if(findCandidate(cands, r.plugin) != null) continue;
        errdefer if(host.main.last_error_len == 0) host.main.setError(host.records.items[ri].plugin.slice());
        for (r.dependencies) |dep| {
            const v = host.pluginVersion(cands, dep.name) orelse return error.NotFound;
            if(!v.satisfies(dep.want)) return error.Version;
        }
    }
}

fn pluginVersion(host: *Host, cands: []Candidate, name: abi.Name) ?abi.Version {
    if(findCandidate(cands, name)) |i| return cands[i].record.version;
    for (host.records.items) |r| {
        if(r.plugin.eql(name)) return r.version;
    }
    return null;
}

fn findCandidate(cands: []Candidate, name: abi.Name) ?u16 {
    for (cands, 0..) |c, i| {
        if(c.record.plugin.eql(name)) return @intCast(i);
    }
    return null;
}

fn sortPlugins(host: *Host, cands: []Candidate) abi.Error![]u16 {
    const order = try host.gpa.alloc(u16, cands.len);
    errdefer host.gpa.free(order);
    const stack = try host.gpa.alloc(u16, cands.len);
    defer host.gpa.free(stack);
    var n: usize = 0;
    var depth: usize = 0;
    for (0..cands.len) |i| try host.visitPlugin(cands, @intCast(i), order, &n, stack, &depth);
    return order;
}

fn visitPlugin(host: *Host, cands: []Candidate, i: u16, order: []u16, n: *usize, stack: []u16, depth: *usize) abi.Error!void {
    const c = &cands[i];
    switch(c.mark) {
        .done => return,
        .visiting => {
            var names: [16]abi.Name = undefined;
            var count: usize = 0;
            const from = std.mem.indexOfScalar(u16, stack[0..depth.*], i).?;
            for (stack[from..depth.*]) |j| {
                if(count == names.len) break;
                names[count] = cands[j].record.plugin;
                count += 1;
            }
            host.main.setCycle(names[0..count]);
            return error.Cycle;
        },
        .none => {},
    }
    c.mark = .visiting;
    stack[depth.*] = i;
    depth.* += 1;
    for (c.record.dependencies) |dep| {
        if(findCandidate(cands, dep.name)) |j| try host.visitPlugin(cands, j, order, n, stack, depth);
    }
    depth.* -= 1;
    c.mark = .done;
    order[n.*] = i;
    n.* += 1;
}


// ################################################################################ //
// # COMMIT                                                                       # //
// ################################################################################ //

fn commit(host: *Host, cands: []Candidate, staged: []const Staged) !void {
    var plans: std.ArrayList(Plan) = .empty;
    defer plans.deinit(host.gpa);
    errdefer for (plans.items) |*p| host.dropPlan(p);
    try plans.ensureTotalCapacity(host.gpa, staged.len);

    for (host.server_cold.items) |*cold| {
        const ci = host.candidateOfRecord(cands, cold.plugin) orelse continue;
        for (staged) |*st| {
            if(st.candidate == ci and st.manifest.name.eql(cold.manifest.name)) break;
        } else {
            host.main.setError(cold.manifest.name.slice());
            return error.Incompatible;
        }
    }

    var new_servers: usize = 0;
    var new_actions: usize = 0;
    var moved: usize = 0;
    for (staged) |*st| {
        const m = &st.manifest;
        errdefer if(host.main.last_error_len == 0) host.main.setError(m.name.slice());
        const sid = host.server_ids.get(m.name.slice()) orelse {
            new_servers += 1;
            new_actions += m.actions.len;
            plans.appendAssumeCapacity(.{.manifest = m, .candidate = st.candidate, .sid = null, .keep = false, .added = m.actions.len, .moved = false, .state = null, .prepared = null, .mark = .none});
            continue;
        };
        const i = @intFromEnum(sid);
        const cold = &host.server_cold.items[i];
        if(host.candidateOfRecord(cands, cold.plugin) != st.candidate) return error.Duplicate;
        if(cold.manifest.flags.pinned or m.flags.pinned) {
            if(!cold.manifest.flags.pinned or !m.flags.pinned or !sameServer(&cold.manifest, m)) return error.Incompatible;
            plans.appendAssumeCapacity(.{.manifest = m, .candidate = st.candidate, .sid = sid, .keep = true, .added = 0, .moved = false, .state = null, .prepared = null, .mark = .done});
            continue;
        }
        if(cold.manifest.flags.no_lifecycle != m.flags.no_lifecycle) return error.Incompatible;
        const added = try checkActions(cold, m);
        new_actions += added;
        plans.appendAssumeCapacity(.{.manifest = m, .candidate = st.candidate, .sid = sid, .keep = false, .added = added, .moved = false, .state = null, .prepared = null, .mark = .done});
        if(abi.StructHash.of(m.state) != host.servers[i].state_hash) {
            const plan = &plans.items[plans.items.len - 1];
            plan.state = try host.allocState(m.state, m.state_default);
            plan.moved = true;
            moved += 1;
            try migrateState(cold.manifest.state, host.servers[i].state, m.state, plan.state);
        }
    }

    try host.checkServerDependencies(cands, plans.items);
    const alive_order = try host.sortNoLifecycle(plans.items);
    defer host.gpa.free(alive_order);

    if(host.server_count + new_servers > host.servers.len) return error.Capacity;
    if(host.action_count + new_actions > host.actions.len) return error.Capacity;
    try host.server_cold.ensureUnusedCapacity(host.gpa, new_servers);
    try host.server_ids.ensureUnusedCapacity(host.gpa, new_servers);
    try host.action_cold.ensureUnusedCapacity(host.gpa, new_actions);
    try host.retired.ensureUnusedCapacity(host.gpa, moved);
    try host.libraries.ensureUnusedCapacity(host.gpa, cands.len);
    try host.records.ensureUnusedCapacity(host.gpa, cands.len);
    var patched: std.ArrayList(abi.ServerId) = .empty;
    defer patched.deinit(host.gpa);
    try patched.ensureTotalCapacity(host.gpa, plans.items.len);
    const record_of = try host.gpa.alloc(u16, cands.len);
    defer host.gpa.free(record_of);
    for (plans.items) |*p| {
        if(p.keep) continue;
        if(p.sid) |sid| {
            try host.server_cold.items[@intFromEnum(sid)].action_ids.ensureUnusedCapacity(host.gpa, p.added);
        } else p.prepared = try host.prepareServer(p.manifest);
    }

    for (cands, 0..) |*c, i| {
        host.libraries.appendAssumeCapacity(c.lib);
        if(c.existing) |ri| {
            host.records.items[ri] = c.record;
            record_of[i] = ri;
        } else {
            host.records.appendAssumeCapacity(c.record);
            record_of[i] = @intCast(host.records.items.len - 1);
        }
    }

    for (plans.items) |*p| {
        if(p.keep) continue;
        const sid = p.sid orelse {
            p.sid = host.commitServer(p.manifest.*, p.prepared.?, record_of[p.candidate]);
            p.prepared = null;
            continue;
        };
        const i = @intFromEnum(sid);
        const cold = &host.server_cold.items[i];
        for (p.manifest.actions.items()) |*a| {
            if(cold.action_ids.get(a.name.slice())) |aid| {
                const ai = @intFromEnum(aid.action);
                host.actions[ai] = .{.func = a.func.?, .arg_hash = .of(a.arg), .ret_hash = .of(a.ret)};
                host.action_cold.items[ai].manifest = a.*;
            } else host.addAction(&cold.action_ids, sid, a);
        }
        if(p.moved) {
            host.retired.appendAssumeCapacity(.{.layout = cold.manifest.state, .state = host.servers[i].state});
            host.servers[i] = .{.state = p.state, .state_hash = .of(p.manifest.state)};
            p.state = null;
        }
        cold.manifest = p.manifest.*;
        patched.appendAssumeCapacity(sid);
    }

    for (alive_order) |pi| host.markAlive(plans.items[pi].sid.?);

    const rt = &host.main.runtime;
    for (patched.items) |sid| host.callPatch(sid, rt);
}

fn candidateOfRecord(host: *Host, cands: []Candidate, ri: u16) ?u16 {
    _ = host;
    for (cands, 0..) |c, i| {
        if(c.existing == ri) return @intCast(i);
    }
    return null;
}

fn view(host: *Host, cands: []Candidate, plans: []const Plan, name: abi.Name) ?View {
    for (plans) |p| {
        if(!p.manifest.name.eql(name)) continue;
        const alive = if(p.sid) |sid| host.server_cold.items[@intFromEnum(sid)].alive.load(.acquire) else p.manifest.flags.no_lifecycle;
        return .{.version = p.manifest.version, .flags = p.manifest.flags, .alive = alive};
    }
    const sid = host.server_ids.get(name.slice()) orelse return null;
    const cold = &host.server_cold.items[@intFromEnum(sid)];
    if(host.candidateOfRecord(cands, cold.plugin) != null) return null;
    return .{.version = cold.manifest.version, .flags = cold.manifest.flags, .alive = cold.alive.load(.acquire)};
}

fn checkServerDependencies(host: *Host, cands: []Candidate, plans: []const Plan) abi.Error!void {
    for (plans) |p| {
        errdefer if(host.main.last_error_len == 0) host.main.setError(p.manifest.name.slice());
        const alive = if(p.sid) |sid| host.server_cold.items[@intFromEnum(sid)].alive.load(.acquire) else p.manifest.flags.no_lifecycle;
        for (p.manifest.dependencies.items()) |dep| {
            const v = host.view(cands, plans, dep.name) orelse return error.NotFound;
            if(!v.version.satisfies(dep.want)) return error.Version;
            if(p.manifest.flags.no_lifecycle and !v.flags.no_lifecycle) return error.InvalidArg;
            if(alive and !v.alive) return error.NotAlive;
        }
    }
    for (host.server_cold.items) |*cold| {
        if(host.candidateOfRecord(cands, cold.plugin) != null) continue;
        errdefer if(host.main.last_error_len == 0) host.main.setError(cold.manifest.name.slice());
        for (cold.manifest.dependencies.items()) |dep| {
            const v = host.view(cands, plans, dep.name) orelse return error.NotFound;
            if(!v.version.satisfies(dep.want)) return error.Version;
        }
    }
}

fn sortNoLifecycle(host: *Host, plans: []Plan) abi.Error![]u16 {
    var count: usize = 0;
    for (plans) |p| {
        if(p.sid == null and p.manifest.flags.no_lifecycle) count += 1;
    }
    const order = try host.gpa.alloc(u16, count);
    errdefer host.gpa.free(order);
    var n: usize = 0;
    for (plans, 0..) |p, i| {
        if(p.sid == null and p.manifest.flags.no_lifecycle) try host.visitServer(plans, @intCast(i), order, &n);
    }
    return order;
}

fn visitServer(host: *Host, plans: []Plan, i: u16, order: []u16, n: *usize) abi.Error!void {
    const p = &plans[i];
    switch(p.mark) {
        .done => return,
        .visiting => {
            host.main.setError(p.manifest.name.slice());
            return error.Cycle;
        },
        .none => {},
    }
    p.mark = .visiting;
    for (p.manifest.dependencies.items()) |dep| {
        for (plans, 0..) |q, j| {
            if(q.manifest.name.eql(dep.name)) try host.visitServer(plans, @intCast(j), order, n);
        }
    }
    p.mark = .done;
    order[n.*] = i;
    n.* += 1;
}

fn dropPlan(host: *Host, p: *Plan) void {
    host.freeState(p.manifest.state, p.state);
    if(p.prepared) |*prepared| host.dropPrepared(p.manifest, prepared);
}

fn sameServer(a: *const abi.ServerManifest, b: *const abi.ServerManifest) bool {
    if(a.version.toInt() != b.version.toInt() or @as(u32, @bitCast(a.flags)) != @as(u32, @bitCast(b.flags))) return false;
    if(abi.StructHash.of(a.state) != abi.StructHash.of(b.state)) return false;
    const aa = a.actions.items();
    const ba = b.actions.items();
    if(aa.len != ba.len) return false;
    for (aa, ba) |x, y| {
        if(!x.name.eql(y.name) or @as(u32, @bitCast(x.flags)) != @as(u32, @bitCast(y.flags))) return false;
        if(abi.StructHash.of(x.arg) != abi.StructHash.of(y.arg) or abi.StructHash.of(x.ret) != abi.StructHash.of(y.ret)) return false;
    }
    return true;
}

fn checkActions(cold: *const ServerCold, m: *const abi.ServerManifest) abi.Error!usize {
    const actions = m.actions.items();
    for (cold.manifest.actions.items()) |*old| {
        const new = for (actions) |*a| {
            if(a.name.eql(old.name)) break a;
        } else return error.Incompatible;
        if(new.flags.lifecycle != old.flags.lifecycle) return error.Incompatible;
    }
    var added: usize = 0;
    for (actions) |*a| {
        if(!cold.action_ids.contains(a.name.slice())) added += 1;
    }
    return added;
}

fn migrateState(old: ?*const abi.Struct, old_state: ?*anyopaque, new: ?*const abi.Struct, new_state: ?*anyopaque) abi.Error!void {
    const os = old orelse return;
    const ns = new orelse return;
    const ob: []const u8 = if(old_state) |p| @as([*]const u8, @ptrCast(p))[0..os.size] else &.{};
    const nb: []u8 = if(new_state) |p| @as([*]u8, @ptrCast(p))[0..ns.size] else &.{};
    ir.migrate(os, ob, ns, nb) catch |e| return switch(e) {
        error.OutOfMemory => e,
        else => error.Incompatible,
    };
}

fn callPatch(host: *Host, sid: abi.ServerId, rt: *const abi.Runtime) void {
    const i = @intFromEnum(sid);
    const cold = &host.server_cold.items[i];
    if(!cold.alive.load(.acquire)) return;
    if(cold.manifest.patch) |f| f(host.servers[i].state, rt);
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
        }
        host.gpa.free(chunk);
    }
    host.context_chunks.deinit(host.gpa);

    host.gpa.free(host.init_order);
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

fn isLibrary(entry: std.Io.Dir.Entry) bool {
    if(entry.kind != .file and entry.kind != .sym_link) return false;
    return std.mem.endsWith(u8, entry.name, comptime builtin.target.dynamicLibSuffix());
}

fn hashFile(host: *Host, dir: std.Io.Dir, file: []const u8) !u64 {
    const bytes = try dir.readFileAlloc(host.io, file, host.gpa, .unlimited);
    defer host.gpa.free(bytes);
    return std.hash.Wyhash.hash(0, bytes);
}

fn findRecord(host: *Host, file: []const u8) ?u16 {
    for (host.records.items, 0..) |r, i| {
        if(std.mem.eql(u8, r.file, file)) return @intCast(i);
    }
    return null;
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

fn prepareServer(host: *Host, m: *const abi.ServerManifest) std.mem.Allocator.Error!Prepared {
    try host.server_cold.ensureUnusedCapacity(host.gpa, 1);
    try host.action_cold.ensureUnusedCapacity(host.gpa, m.actions.len);
    try host.server_ids.ensureUnusedCapacity(host.gpa, 1);
    var action_ids: std.StringArrayHashMapUnmanaged(abi.ActionId) = .empty;
    try action_ids.ensureTotalCapacity(host.gpa, m.actions.len);
    errdefer action_ids.deinit(host.gpa);
    return .{.action_ids = action_ids, .state = try host.allocState(m.state, m.state_default)};
}

fn dropPrepared(host: *Host, m: *const abi.ServerManifest, prepared: *Prepared) void {
    prepared.action_ids.deinit(host.gpa);
    host.freeState(m.state, prepared.state);
}

fn commitServer(host: *Host, m: abi.ServerManifest, prepared: Prepared, plugin: u16) abi.ServerId {
    var p = prepared;
    const sid: abi.ServerId = @enumFromInt(host.server_count);
    for (m.actions.items()) |*a| host.addAction(&p.action_ids, sid, a);
    host.servers[host.server_count] = .{.state = p.state, .state_hash = .of(m.state)};
    host.server_cold.appendAssumeCapacity(.{.manifest = m, .action_ids = p.action_ids, .alive = .init(false), .plugin = plugin});
    host.server_ids.putAssumeCapacity(m.name.slice(), sid);
    host.server_count += 1;
    return sid;
}

fn addAction(host: *Host, ids: *std.StringArrayHashMapUnmanaged(abi.ActionId), sid: abi.ServerId, a: *const abi.ActionManifest) void {
    ids.putAssumeCapacity(a.name.slice(), .{.server = sid, .action = @enumFromInt(host.action_count)});
    host.actions[host.action_count] = .{.func = a.func.?, .arg_hash = .of(a.arg), .ret_hash = .of(a.ret)};
    host.action_cold.appendAssumeCapacity(.{.manifest = a.*});
    host.action_count += 1;
}

fn allocState(host: *Host, layout: ?*const abi.Struct, default: ?*const anyopaque) std.mem.Allocator.Error!?*anyopaque {
    const t = layout orelse return null;
    if(t.size == 0) return null;
    const p = host.gpa.rawAlloc(t.size, .fromByteUnits(t.alignment), @returnAddress()) orelse return error.OutOfMemory;
    if(default) |d| @memcpy(p[0..t.size], @as([*]const u8, @ptrCast(d))) else @memset(p[0..t.size], 0);
    return p;
}

fn freeState(host: *Host, layout: ?*const abi.Struct, state: ?*anyopaque) void {
    const t = layout orelse return;
    const p = state orelse return;
    host.gpa.rawFree(@as([*]u8, @ptrCast(p))[0..t.size], .fromByteUnits(t.alignment), @returnAddress());
}

fn markAlive(host: *Host, server: abi.ServerId) void {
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

fn acquireContext(host: *Host) abi.Error!*Context {
    if(host.free_contexts) |c| {
        host.free_contexts = c.next_free;
        return c;
    }

    const chunk = try host.gpa.alloc(Context, context_chunk);
    errdefer host.gpa.free(chunk);
    try host.context_chunks.append(host.gpa, chunk);

    for (chunk) |*c| c.scratch_ptr = &.{};
    for (chunk[1..]) |*c| {
        c.next_free = host.free_contexts;
        host.free_contexts = c;
    }
    return &chunk[0];
}

fn releaseContext(host: *Host, ctx: *Context) void {
    ctx.alive = false;
    ctx.scratch_cur = 0;
    if(safety) return;
    ctx.next_free = host.free_contexts;
    host.free_contexts = ctx;
}


// ################################################################################ //
// # RUNTIME CONTEXT                                                              # //
// ################################################################################ //

const Context = struct {
    runtime: abi.Runtime,
    host: *Host,

    scratch_ptr: []u8,
    scratch_cur: u64,
    last_error: [256]u8,
    last_error_len: u16,

    alive: bool,
    next_free: ?*Context,
    owner: if(safety) std.atomic.Value(std.Thread.Id) else void,

    fn init(ctx: *Context, host: *Host, scratch: []u8) void {
        ctx.* = .{
            .runtime = template,
            .host = host,
            .scratch_ptr = scratch,
            .scratch_cur = 0,
            .last_error = undefined,
            .last_error_len = 0,
            .alive = true,
            .next_free = null,
            .owner = if(safety) .init(0) else {},
        };
        ctx.runtime.ctx = ctx;
    }

    inline fn fromRt(rt: ?*const abi.Runtime) abi.Error!*Context {
        const r = rt orelse return if(safety) error.InvalidArg else unreachable;
        const ctx: *Context = @constCast(@as(*const Context, @fieldParentPtr("runtime", r)));
        if(safety) {
            if(r.ctx != @as(?*anyopaque, ctx)) return error.InvalidArg;
            if(!ctx.alive) return error.Stale;
            const tid = std.Thread.getCurrentId();
            const owner = ctx.owner.cmpxchgStrong(0, tid, .monotonic, .monotonic) orelse tid;
            if(owner != tid) return error.WrongThread;
        }
        return ctx;
    }

    inline fn getServer(ctx: *Context, server: abi.ServerId) ?*ServerHot {
        const i = @intFromEnum(server);
        if(safety and i >= ctx.host.server_count) return null;
        return &ctx.host.servers[i];
    }
    inline fn getAction(ctx: *Context, action: abi.ActionId) ?*ActionHot {
        if(safety and @intFromEnum(action.server) >= ctx.host.server_count) return null;
        const i = @intFromEnum(action.action);
        if(safety and i >= ctx.host.action_count) return null;
        return &ctx.host.actions[i];
    }

    inline fn getServerCold(ctx: *Context, server: abi.ServerId) ?*ServerCold {
        const i = @intFromEnum(server);
        if(safety and i >= ctx.host.server_cold.items.len) return null;
        return &ctx.host.server_cold.items[i];
    }
    inline fn getActionCold(ctx: *Context, action: abi.ActionId) ?*ActionCold {
        if(safety and @intFromEnum(action.server) >= ctx.host.server_cold.items.len) return null;
        const i = @intFromEnum(action.action);
        if(safety and i >= ctx.host.action_cold.items.len) return null;
        return &ctx.host.action_cold.items[i];
    }

    inline fn push(ctx: *Context, size: u64, alignment: u64) ?[*]u8 {
        if(safety and !validAlign(alignment)) return null;
        const base = @intFromPtr(ctx.scratch_ptr.ptr);
        const offset = std.mem.alignForward(u64, base + ctx.scratch_cur, alignment) - base;
        if(offset + size > ctx.scratch_ptr.len) return null;
        ctx.scratch_cur = offset + size;
        return ctx.scratch_ptr.ptr + offset;
    }
    inline fn mark(ctx: *Context) u64 {
        return ctx.scratch_cur;
    }
    inline fn restore(ctx: *Context, m: u64) void {
        std.debug.assert(m <= ctx.scratch_cur);
        ctx.scratch_cur = m;
    }

    fn setError(ctx: *Context, msg: []const u8) void {
        const len = @min(msg.len, ctx.last_error.len);
        @memcpy(ctx.last_error[0..len], msg[0..len]);
        ctx.last_error_len = @intCast(len);
    }

    fn setCycle(ctx: *Context, names: []const abi.Name) void {
        var len: usize = 0;
        for (names) |n| len = ctx.appendError(len, n.slice(), " -> ");
        if(names.len != 0) len = ctx.appendError(len, names[0].slice(), "");
        ctx.last_error_len = @intCast(len);
    }

    fn appendError(ctx: *Context, at: usize, text: []const u8, sep: []const u8) usize {
        var len = at;
        for ([_][]const u8{text, sep}) |part| {
            const n = @min(part.len, ctx.last_error.len - len);
            @memcpy(ctx.last_error[len..][0..n], part[0..n]);
            len += n;
        }
        return len;
    }

    fn fail(ctx: *Context, outcome: abi.Outcome) abi.Outcome {
        if(ctx.last_error_len == 0) {
            if(std.enums.tagName(abi.Outcome, outcome)) |name| ctx.setError(name);
        }
        return outcome;
    }

    fn scratchAllocator(ctx: *Context) std.mem.Allocator {
        return .{.ptr = ctx, .vtable = &.{
            .alloc = scratchAlloc,
            .resize = std.mem.Allocator.noResize,
            .remap = std.mem.Allocator.noRemap,
            .free = std.mem.Allocator.noFree,
        }};
    }
    fn scratchAlloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
        const ctx: *Context = @ptrCast(@alignCast(ptr));
        return ctx.push(len, alignment.toByteUnits());
    }
};

inline fn validAlign(alignment: u64) bool {
    return alignment != 0 and alignment & (alignment - 1) == 0;
}


// ################################################################################ //
// # RUNTIME TEMPLATE                                                             # //
// ################################################################################ //

fn runtimeCreate(rt: ?*const abi.Runtime, out: ?**const abi.Runtime) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    const host = ctx.host;

    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);

    const new = host.acquireContext() catch |e| return .fromError(e);
    const scratch = if(new.scratch_ptr.len != 0) new.scratch_ptr else host.gpa.alloc(u8, host.scratch_size) catch {
        new.next_free = host.free_contexts;
        host.free_contexts = new;
        return .out_of_memory;
    };
    new.init(host, scratch);
    if(safety) host.live_contexts += 1;

    o.* = &new.runtime;
    return .ok;
}
fn runtimeDestroy(rt: ?*const abi.Runtime) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const host = ctx.host;
    if(safety and ctx == host.main) return .bad_state;

    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    host.releaseContext(ctx);
    if(safety) host.live_contexts -= 1;
    return .ok;
}

fn findServer(rt: ?*const abi.Runtime, name: abi.Name, out: ?*abi.ServerId) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    if(safety and !name.isValid()) return .invalid_arg;

    o.* = ctx.host.server_ids.get(name.slice()) orelse .invalid;
    return if(o.*.isValid()) .ok else .not_found;
}
fn findAction(rt: ?*const abi.Runtime, server: abi.ServerId, name: abi.Name, out: ?*abi.ActionId) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    if(safety and !name.isValid()) return .invalid_arg;
    const cold = ctx.getServerCold(server) orelse return .invalid_arg;

    o.* = cold.action_ids.get(name.slice()) orelse .invalid;
    return if(o.*.isValid()) .ok else .not_found;
}

fn serverInfo(rt: ?*const abi.Runtime, server: abi.ServerId, state: ?*?*const abi.Struct, version: ?*abi.Version, flags: ?*abi.ServerFlags, alive: ?*u8) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const cold = ctx.getServerCold(server) orelse return .invalid_arg;

    if(state) |p| p.* = cold.manifest.state;
    if(version) |p| p.* = cold.manifest.version;
    if(flags) |p| p.* = cold.manifest.flags;
    if(alive) |p| p.* = @intFromBool(cold.alive.load(.acquire));
    return .ok;
}
fn actionInfo(rt: ?*const abi.Runtime, action: abi.ActionId, arg: ?*?*const abi.Struct, ret: ?*?*const abi.Struct, flags: ?*abi.ActionFlags) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const cold = ctx.getActionCold(action) orelse return .invalid_arg;

    if(arg) |p| p.* = cold.manifest.arg;
    if(ret) |p| p.* = cold.manifest.ret;
    if(flags) |p| p.* = cold.manifest.flags;
    return .ok;
}

fn serverWrite(rt: ?*const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: ?*?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    const hot = ctx.getServer(server) orelse return .invalid_arg;
    if(safety and !(ctx.getServerCold(server) orelse return .invalid_arg).manifest.flags.pinned) return .denied;
    if(hot.state_hash != state) return .type_mismatch;

    o.* = hot.state;
    return .ok;
}
fn serverRead(rt: ?*const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: ?*?*const anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    const hot = ctx.getServer(server) orelse return .invalid_arg;
    if(safety and !(ctx.getServerCold(server) orelse return .invalid_arg).manifest.flags.pinned) return .denied;
    if(hot.state_hash != state) return .type_mismatch;

    o.* = hot.state;
    return .ok;
}
fn actionImpl(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, ret_hash: abi.StructHash, out: ?*?abi.ActionFn) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    const scold = ctx.getServerCold(action.server) orelse return .invalid_arg;
    const ahot = ctx.getAction(action) orelse return .invalid_arg;
    if(safety and !scold.manifest.flags.pinned) return .denied;
    if(ahot.arg_hash != arg_hash or ahot.ret_hash != ret_hash) return .type_mismatch;

    o.* = ahot.func;
    return .ok;
}

fn callLifecycle(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.last_error_len = 0;
    const host = ctx.host;
    const hot = ctx.getAction(action) orelse return ctx.fail(.invalid_arg);
    const acold = ctx.getActionCold(action) orelse return ctx.fail(.invalid_arg);
    const scold = ctx.getServerCold(action.server) orelse return ctx.fail(.invalid_arg);
    if(safety and !acold.manifest.flags.lifecycle) return ctx.fail(.denied);
    if(hot.arg_hash != arg_hash or hot.ret_hash != ret_hash) return ctx.fail(.type_mismatch);
    if(safety and arg_hash != .none and arg == null) return ctx.fail(.invalid_arg);
    if(safety and ret_hash != .none and ret == null) return ctx.fail(.invalid_arg);
    if(safety and acold.manifest.flags.main_thread and ctx != host.main) return ctx.fail(.wrong_thread);

    for (scold.manifest.dependencies.items()) |dep| {
        const sid = host.server_ids.get(dep.name.slice()) orelse {
            ctx.setError(dep.name.slice());
            return .not_found;
        };
        const dcold = &host.server_cold.items[@intFromEnum(sid)];
        if(!dcold.manifest.version.satisfies(dep.want)) {
            ctx.setError(dep.name.slice());
            return .version;
        }
        if(!dcold.alive.load(.acquire)) {
            ctx.setError(dep.name.slice());
            return .not_alive;
        }
    }

    const mark = ctx.mark();
    const outcome = hot.func(host.servers[@intFromEnum(action.server)].state, rt, arg, ret);
    ctx.restore(mark);
    if(!outcome.isOk()) return ctx.fail(outcome);
    host.markAlive(action.server);
    return .ok;
}
fn callPtr(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.last_error_len = 0;
    const hot = ctx.getAction(action) orelse return ctx.fail(.invalid_arg);
    if(hot.arg_hash != arg_hash or hot.ret_hash != ret_hash) return ctx.fail(.type_mismatch);
    if(safety and arg_hash != .none and arg == null) return ctx.fail(.invalid_arg);
    if(safety and ret_hash != .none and ret == null) return ctx.fail(.invalid_arg);
    if(safety) {
        const cold = ctx.getActionCold(action) orelse return ctx.fail(.invalid_arg);
        if(cold.manifest.flags.lifecycle) return ctx.fail(.denied);
        if(cold.manifest.flags.main_thread and ctx != ctx.host.main) return ctx.fail(.wrong_thread);
    }

    const mark = ctx.mark();
    const outcome = hot.func(ctx.host.servers[@intFromEnum(action.server)].state, rt, arg, ret);
    ctx.restore(mark);
    return if(outcome.isOk()) .ok else ctx.fail(outcome);
}
fn callIr(rt: ?*const abi.Runtime, action: abi.ActionId, args: ?*const abi.ArgList, rets: ?*abi.ArgList) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.last_error_len = 0;
    const a = args orelse return if(safety) ctx.fail(.invalid_arg) else unreachable;
    const r = rets orelse return if(safety) ctx.fail(.invalid_arg) else unreachable;
    r.* = .empty;
    const hot = ctx.getAction(action) orelse return ctx.fail(.invalid_arg);
    const cold = ctx.getActionCold(action) orelse return ctx.fail(.invalid_arg);
    if(safety and cold.manifest.flags.lifecycle) return ctx.fail(.denied);
    if(safety and cold.manifest.flags.main_thread and ctx != ctx.host.main) return ctx.fail(.wrong_thread);

    const top = ctx.mark();
    var ret: ?[*]u8 = null;
    if(cold.manifest.ret) |t| ret = ctx.push(t.size, t.alignment) orelse return ctx.fail(.capacity);
    const mark = ctx.mark();

    var arg: ?[*]u8 = null;
    if(cold.manifest.arg) |t| {
        arg = ctx.push(t.size, t.alignment) orelse {
            ctx.restore(top);
            return ctx.fail(.capacity);
        };
        const bytes = arg.?[0..t.size];
        if(cold.manifest.arg_default) |d| @memcpy(bytes, @as([*]const u8, @ptrCast(d))) else @memset(bytes, 0);
        ir.decode(t, a.*, bytes) catch |e| {
            ctx.restore(top);
            return ctx.fail(.fromError(e));
        };
    } else if(a.len != 0) {
        ctx.restore(top);
        return ctx.fail(.not_found);
    }

    const outcome = hot.func(ctx.host.servers[@intFromEnum(action.server)].state, rt, @ptrCast(arg), @ptrCast(ret));
    ctx.restore(mark);
    if(!outcome.isOk()) {
        ctx.restore(top);
        return ctx.fail(outcome);
    }

    if(cold.manifest.ret) |t| {
        r.* = ir.encode(t, ret.?[0..t.size], ctx.scratchAllocator()) catch |e| {
            ctx.restore(top);
            return ctx.fail(.fromError(e));
        };
    }
    return .ok;
}

fn alloc(rt: ?*const abi.Runtime, size: u64, alignment: u64, out: ?*?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    if(safety and !validAlign(alignment)) return .invalid_arg;

    o.* = ctx.host.gpa.rawAlloc(size, .fromByteUnits(alignment), @returnAddress()) orelse return .out_of_memory;
    return .ok;
}
fn free(rt: ?*const abi.Runtime, ptr: ?*anyopaque, size: u64, alignment: u64) callconv(.c) void {
    const ctx = Context.fromRt(rt) catch return;
    const p = ptr orelse return;
    if(safety and !validAlign(alignment)) return;

    ctx.host.gpa.rawFree(@as([*]u8, @ptrCast(p))[0..size], .fromByteUnits(alignment), @returnAddress());
}
fn scratchPush(rt: ?*const abi.Runtime, size: u64, alignment: u64, out: ?*?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    if(safety and !validAlign(alignment)) return .invalid_arg;

    o.* = ctx.push(size, alignment) orelse return .capacity;
    return .ok;
}
fn scratchMark(rt: ?*const abi.Runtime) callconv(.c) u64 {
    const ctx = Context.fromRt(rt) catch return 0;
    return ctx.mark();
}
fn scratchRestore(rt: ?*const abi.Runtime, m: u64) callconv(.c) void {
    const ctx = Context.fromRt(rt) catch return;
    if(safety and m > ctx.scratch_cur) return;
    ctx.restore(m);
}

fn setError(rt: ?*const abi.Runtime, message: abi.Name) callconv(.c) void {
    const ctx = Context.fromRt(rt) catch return;
    if(safety and !message.isValid()) return;
    ctx.setError(message.slice());
}
fn lastError(rt: ?*const abi.Runtime) callconv(.c) abi.Name {
    const ctx = Context.fromRt(rt) catch return .empty;
    return .from(ctx.last_error[0..ctx.last_error_len]);
}

const template: abi.Runtime = .{
    .abi = .abi,
    .ctx = null,
    .runtime_create = runtimeCreate,
    .runtime_destroy = runtimeDestroy,
    .find_server = findServer,
    .find_action = findAction,
    .server_info = serverInfo,
    .action_info = actionInfo,
    .server_write = serverWrite,
    .server_read = serverRead,
    .action_impl = actionImpl,
    .call_lifecycle = callLifecycle,
    .call_ptr = callPtr,
    .call_ir = callIr,
    .alloc = alloc,
    .free = free,
    .scratch_push = scratchPush,
    .scratch_mark = scratchMark,
    .scratch_restore = scratchRestore,
    .set_error = setError,
    .last_error = lastError,
};


// ################################################################################ //
// # BUILDER TEMPLATE                                                             # //
// ################################################################################ //

fn registerServer(b: ?*const abi.Builder, manifest: ?*const abi.ServerManifest) callconv(.c) abi.Outcome {
    const bld = b orelse return if(safety) .invalid_arg else unreachable;
    const host: *Host = @constCast(@as(*const Host, @fieldParentPtr("builder", bld)));
    if(safety and bld.ctx != @as(?*anyopaque, host)) return .invalid_arg;
    const staged = host.staging orelse return if(safety) .bad_state else unreachable;
    const m = manifest orelse return if(safety) .invalid_arg else unreachable;

    if(!m.name.isValid() or m.name.len == 0 or !m.actions.isValid() or !m.dependencies.isValid()) return .invalid_arg;
    if(m.flags.hasUnknown()) return .unsupported;
    if(m.state) |t| ir.validate(t) catch |e| return .fromError(e);
    if(m.state != null and m.state_default == null) return .invalid_arg;
    for (m.dependencies.items()) |dep| {
        if(!dep.name.isValid() or dep.name.len == 0) return .invalid_arg;
    }

    const actions = m.actions.items();
    var has_lifecycle = false;
    for (actions, 0..) |*a, i| {
        if(!a.name.isValid() or a.name.len == 0 or a.func == null) return .invalid_arg;
        if(a.flags.hasUnknown()) return .unsupported;
        if(a.arg != null and a.arg_default == null) return .invalid_arg;
        has_lifecycle = has_lifecycle or a.flags.lifecycle;
        if(a.arg) |t| ir.validate(t) catch |e| return .fromError(e);
        if(a.ret) |t| ir.validate(t) catch |e| return .fromError(e);
        for (actions[0..i]) |*prev| {
            if(prev.name.eql(a.name)) return .duplicate;
        }
    }

    if(has_lifecycle == m.flags.no_lifecycle) return .invalid_arg;

    for (staged.items) |*other| {
        if(other.manifest.name.eql(m.name)) return .duplicate;
    }
    const copy = copyServer(host.arena.allocator(), m) catch return .out_of_memory;
    staged.append(host.gpa, .{.manifest = copy, .candidate = host.current_candidate}) catch return .out_of_memory;
    return .ok;
}

fn copyServer(a: std.mem.Allocator, m: *const abi.ServerManifest) std.mem.Allocator.Error!abi.ServerManifest {
    var out = m.*;
    out.name = try copyName(a, m.name);
    out.state = try copyStruct(a, m.state);
    out.state_default = try copyDefault(a, m.state, m.state_default);

    const deps = try a.dupe(abi.Dependency, m.dependencies.items());
    for (deps) |*d| d.name = try copyName(a, d.name);
    out.dependencies = .from(deps);

    const actions = try a.dupe(abi.ActionManifest, m.actions.items());
    for (actions) |*act| {
        act.name = try copyName(a, act.name);
        act.arg_default = try copyDefault(a, act.arg, act.arg_default);
        act.arg = try copyStruct(a, act.arg);
        act.ret = try copyStruct(a, act.ret);
    }
    out.actions = .from(actions);
    return out;
}

fn copyName(a: std.mem.Allocator, n: abi.Name) std.mem.Allocator.Error!abi.Name {
    return .from(try a.dupe(u8, n.slice()));
}

fn copyStruct(a: std.mem.Allocator, s: ?*const abi.Struct) std.mem.Allocator.Error!?*const abi.Struct {
    const t = s orelse return null;
    const fields = try a.dupe(abi.Field, t.fields.items());
    for (fields) |*f| f.name = try copyName(a, f.name);
    const out = try a.create(abi.Struct);
    out.* = .{.name = try copyName(a, t.name), .size = t.size, .alignment = t.alignment, .fields = .from(fields)};
    return out;
}

fn copyDefault(a: std.mem.Allocator, s: ?*const abi.Struct, default: ?*const anyopaque) std.mem.Allocator.Error!?*const anyopaque {
    const t = s orelse return null;
    const d = default orelse return null;
    if(t.size == 0) return null;
    const p = a.rawAlloc(t.size, .fromByteUnits(t.alignment), @returnAddress()) orelse return error.OutOfMemory;
    @memcpy(p[0..t.size], @as([*]const u8, @ptrCast(d)));
    return p;
}

const builder_template: abi.Builder = .{
    .abi = .abi,
    .ctx = null,
    .register_server = registerServer,
};
