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
    patching,
    failed,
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
    images: u32,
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
current_plugin: u16,
staging: ?*std.ArrayList(abi.ServerManifest),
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
        .current_plugin = 0,
        .staging = null,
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

    const Plugin = struct {
        lib: std.DynLib,
        manifest: *const abi.PluginManifest,
        build: abi.BuildFn,
        file: []const u8,
        hash: u64,
        done: bool,
    };
    var plugins: std.ArrayList(Plugin) = .empty;
    defer plugins.deinit(host.gpa);
    var owned = false;
    errdefer if(!owned) for (plugins.items) |*p| p.lib.close();

    var dir = try std.Io.Dir.cwd().openDir(host.io, dir_path, .{.iterate = true});
    defer dir.close(host.io);
    var it = dir.iterate();
    while(try it.next(host.io)) |entry| {
        if(!isLibrary(entry)) continue;
        errdefer host.main.setError(entry.name);

        const hash = try host.hashFile(dir, entry.name);
        const file = try host.arena.allocator().dupe(u8, entry.name);
        const path = try std.fs.path.join(host.gpa, &.{dir_path, entry.name});
        defer host.gpa.free(path);
        var lib = try std.DynLib.open(path);
        errdefer lib.close();
        const manifest = lib.lookup(*const abi.PluginManifest, abi.export_symbol_plugin) orelse return error.MissingSymbol;
        const build_fn = lib.lookup(abi.BuildFn, abi.export_symbol_build) orelse return error.MissingSymbol;
        try plugins.append(host.gpa, .{.lib = lib, .manifest = manifest, .build = build_fn, .file = file, .hash = hash, .done = false});
    }

    const list = plugins.items;
    for (list, 0..) |p, i| {
        const m = p.manifest;
        if(!m.name.isValid() or m.name.len == 0 or !m.dependencies.isValid()) return error.InvalidArg;
        errdefer host.main.setError(m.name.slice());
        if(!abi.Version.abi.satisfies(m.abi)) return error.Version;
        for (list[0..i]) |q| {
            if(q.manifest.name.eql(m.name)) return error.Duplicate;
        }
        for (m.dependencies.items()) |dep| {
            if(!dep.name.isValid()) return error.InvalidArg;
            const q = findPlugin(list, dep.name) orelse return error.NotFound;
            if(!q.manifest.version.satisfies(dep.want)) return error.Version;
        }
    }

    const order = try host.gpa.alloc(usize, list.len);
    defer host.gpa.free(order);
    var n: usize = 0;
    while(n < list.len) {
        const before = n;
        for (list, 0..) |*p, i| {
            if(p.done) continue;
            const ready = for (p.manifest.dependencies.items()) |dep| {
                if(!findPlugin(list, dep.name).?.done) break false;
            } else true;
            if(!ready) continue;
            p.done = true;
            order[n] = i;
            n += 1;
        }
        if(n == before) return error.Cycle;
    }

    try host.libraries.ensureUnusedCapacity(host.gpa, list.len);
    try host.records.ensureUnusedCapacity(host.gpa, list.len);
    for (list) |p| host.libraries.appendAssumeCapacity(p.lib);
    owned = true;

    for (order) |i| {
        host.current_plugin = try host.addRecord(list[i].file, list[i].hash, list[i].manifest);
        list[i].build(&host.builder).check() catch |e| {
            host.state = .failed;
            host.main.setError(list[i].manifest.name.slice());
            return e;
        };
    }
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

    var dir = try std.Io.Dir.cwd().openDir(host.io, dir_path, .{.iterate = true});
    defer dir.close(host.io);

    var files: std.ArrayList([]const u8) = .empty;
    defer {
        for (files.items) |f| host.gpa.free(f);
        files.deinit(host.gpa);
    }
    var it = dir.iterate();
    while(try it.next(host.io)) |entry| {
        if(!isLibrary(entry)) continue;
        const name = try host.gpa.dupe(u8, entry.name);
        errdefer host.gpa.free(name);
        try files.append(host.gpa, name);
    }

    for (files.items) |file| {
        errdefer if(host.main.last_error_len == 0) host.main.setError(file);
        const hash = try host.hashFile(dir, file);
        if(host.findRecord(file)) |ri| {
            if(host.records.items[ri].hash != hash) try host.reload(dir, dir_path, ri, hash);
        } else try host.loadNew(dir_path, file, hash);
    }
}

fn loadNew(host: *Host, dir_path: []const u8, file: []const u8, hash: u64) !void {
    const path = try std.fs.path.join(host.gpa, &.{dir_path, file});
    defer host.gpa.free(path);
    var lib = try std.DynLib.open(path);
    var keep = false;
    defer if(!keep) lib.close();
    const manifest = lib.lookup(*const abi.PluginManifest, abi.export_symbol_plugin) orelse return error.MissingSymbol;
    const build_fn = lib.lookup(abi.BuildFn, abi.export_symbol_build) orelse return error.MissingSymbol;

    if(!manifest.name.isValid() or manifest.name.len == 0 or !manifest.dependencies.isValid()) return error.InvalidArg;
    if(!abi.Version.abi.satisfies(manifest.abi)) return error.Version;
    for (host.records.items) |r| {
        if(r.plugin.eql(manifest.name)) return error.Duplicate;
    }
    for (manifest.dependencies.items()) |dep| {
        const r = for (host.records.items) |r| {
            if(r.plugin.eql(dep.name)) break r;
        } else return error.NotFound;
        if(!r.version.satisfies(dep.want)) return error.Version;
    }

    try host.libraries.ensureUnusedCapacity(host.gpa, 1);
    host.current_plugin = try host.addRecord(file, hash, manifest);
    host.libraries.appendAssumeCapacity(lib);
    keep = true;

    host.state = .patching;
    const outcome = build_fn(&host.builder);
    host.state = if(outcome.isOk()) .running else .failed;
    try outcome.check();
}

fn reload(host: *Host, dir: std.Io.Dir, dir_path: []const u8, ri: u16, hash: u64) !void {
    const rec = &host.records.items[ri];
    try dir.createDirPath(host.io, ".keel");
    for (host.patch_dirs.items) |known| {
        if(std.mem.eql(u8, known, dir_path)) break;
    } else try host.patch_dirs.append(host.gpa, try host.arena.allocator().dupe(u8, dir_path));
    const copy_name = try std.fmt.allocPrint(host.gpa, ".keel/{s}.{d}", .{rec.file, rec.images + 1});
    defer host.gpa.free(copy_name);
    try std.Io.Dir.copyFile(dir, rec.file, dir, copy_name, host.io, .{});
    const path = try std.fs.path.join(host.gpa, &.{dir_path, copy_name});
    defer host.gpa.free(path);

    var lib = try std.DynLib.open(path);
    var keep = false;
    defer if(!keep) lib.close();
    const manifest = lib.lookup(*const abi.PluginManifest, abi.export_symbol_plugin) orelse return error.MissingSymbol;
    const build_fn = lib.lookup(abi.BuildFn, abi.export_symbol_build) orelse return error.MissingSymbol;
    if(!abi.Version.abi.satisfies(manifest.abi)) return error.Version;
    if(!manifest.name.eql(rec.plugin)) return error.Incompatible;

    var staged: std.ArrayList(abi.ServerManifest) = .empty;
    defer staged.deinit(host.gpa);
    host.staging = &staged;
    host.state = .patching;
    const outcome = build_fn(&host.builder);
    host.staging = null;
    host.state = .running;
    try outcome.check();

    try host.libraries.ensureUnusedCapacity(host.gpa, 1);
    try host.applyReload(ri, staged.items);
    host.libraries.appendAssumeCapacity(lib);
    keep = true;
    rec.hash = hash;
    rec.version = manifest.version;
    rec.images += 1;
}

const Plan = struct {
    manifest: *const abi.ServerManifest,
    sid: ?abi.ServerId,
    added: usize,
    moved: bool,
    state: ?*anyopaque,
    prepared: ?Prepared,
};

fn applyReload(host: *Host, ri: u16, staged: []const abi.ServerManifest) !void {
    for (host.server_cold.items) |*cold| {
        if(cold.plugin != ri) continue;
        for (staged) |*m| {
            if(m.name.eql(cold.manifest.name)) break;
        } else {
            host.main.setError(cold.manifest.name.slice());
            return error.Incompatible;
        }
    }

    var plans: std.ArrayList(Plan) = .empty;
    defer plans.deinit(host.gpa);
    errdefer for (plans.items) |*p| host.dropPlan(p);
    try plans.ensureTotalCapacity(host.gpa, staged.len);

    var new_servers: usize = 0;
    var new_actions: usize = 0;
    var moved: usize = 0;
    for (staged) |*m| {
        errdefer if(host.main.last_error_len == 0) host.main.setError(m.name.slice());
        const sid = host.server_ids.get(m.name.slice()) orelse {
            new_servers += 1;
            new_actions += m.actions.len;
            plans.appendAssumeCapacity(.{.manifest = m, .sid = null, .added = m.actions.len, .moved = false, .state = null, .prepared = null});
            continue;
        };
        const i = @intFromEnum(sid);
        const cold = &host.server_cold.items[i];
        if(cold.plugin != ri) return error.Duplicate;
        if(cold.manifest.flags.pinned or m.flags.pinned) return error.Incompatible;
        const added = try checkActions(cold, m);
        try host.checkDependents(m);
        if(cold.alive.load(.acquire)) try host.checkDependencies(m);
        new_actions += added;

        plans.appendAssumeCapacity(.{.manifest = m, .sid = sid, .added = added, .moved = false, .state = null, .prepared = null});
        if(abi.StructHash.of(m.state) != host.servers[i].state_hash) {
            const plan = &plans.items[plans.items.len - 1];
            plan.state = try host.allocState(m.state, m.state_default);
            plan.moved = true;
            moved += 1;
            try migrateState(cold.manifest.state, host.servers[i].state, m.state, plan.state);
        }
    }

    if(host.server_count + new_servers > host.servers.len) return error.Capacity;
    if(host.action_count + new_actions > host.actions.len) return error.Capacity;
    try host.server_cold.ensureUnusedCapacity(host.gpa, new_servers);
    try host.server_ids.ensureUnusedCapacity(host.gpa, new_servers);
    try host.action_cold.ensureUnusedCapacity(host.gpa, new_actions);
    try host.retired.ensureUnusedCapacity(host.gpa, moved);
    var patched: std.ArrayList(abi.ServerId) = .empty;
    defer patched.deinit(host.gpa);
    try patched.ensureTotalCapacity(host.gpa, staged.len);
    for (plans.items) |*p| {
        if(p.sid) |sid| {
            try host.server_cold.items[@intFromEnum(sid)].action_ids.ensureUnusedCapacity(host.gpa, p.added);
        } else p.prepared = try host.prepareServer(p.manifest);
    }

    for (plans.items) |*p| {
        const sid = p.sid orelse {
            host.commitServer(p.manifest.*, p.prepared.?, ri);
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

    const rt = &host.main.runtime;
    for (patched.items) |sid| host.callPatch(sid, rt);
}

fn dropPlan(host: *Host, p: *Plan) void {
    host.freeState(p.manifest.state, p.state);
    if(p.prepared) |*prepared| host.dropPrepared(p.manifest, prepared);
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

fn checkDependents(host: *Host, m: *const abi.ServerManifest) abi.Error!void {
    for (host.server_cold.items) |*c| {
        if(!c.alive.load(.acquire)) continue;
        for (c.manifest.dependencies.items()) |dep| {
            if(dep.name.eql(m.name) and !m.version.satisfies(dep.want)) return error.Version;
        }
    }
}

fn checkDependencies(host: *Host, m: *const abi.ServerManifest) abi.Error!void {
    for (m.dependencies.items()) |dep| {
        const sid = host.server_ids.get(dep.name.slice()) orelse return error.NotFound;
        const d = &host.server_cold.items[@intFromEnum(sid)];
        if(!d.manifest.version.satisfies(dep.want)) return error.Version;
        if(!d.alive.load(.acquire)) return error.NotAlive;
    }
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

fn findPlugin(list: anytype, name: abi.Name) ?@TypeOf(&list[0]) {
    for (list) |*p| {
        if(p.manifest.name.eql(name)) return p;
    }
    return null;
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

fn addRecord(host: *Host, file: []const u8, hash: u64, m: *const abi.PluginManifest) !u16 {
    const a = host.arena.allocator();
    try host.records.append(host.gpa, .{
        .file = try a.dupe(u8, file),
        .hash = hash,
        .plugin = try copyName(a, m.name),
        .version = m.version,
        .images = 0,
    });
    return @intCast(host.records.items.len - 1);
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

fn commitServer(host: *Host, m: abi.ServerManifest, prepared: Prepared, plugin: u16) void {
    var p = prepared;
    const sid: abi.ServerId = @enumFromInt(host.server_count);
    var has_lifecycle = false;
    for (m.actions.items()) |*a| {
        host.addAction(&p.action_ids, sid, a);
        has_lifecycle = has_lifecycle or a.flags.lifecycle;
    }
    host.servers[host.server_count] = .{.state = p.state, .state_hash = .of(m.state)};
    host.server_cold.appendAssumeCapacity(.{.manifest = m, .action_ids = p.action_ids, .alive = .init(false), .plugin = plugin});
    host.server_ids.putAssumeCapacity(m.name.slice(), sid);
    host.server_count += 1;
    if(!has_lifecycle) host.markAlive(sid);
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
    if(safety and host.state != .building and host.state != .patching) return .bad_state;
    const m = manifest orelse return if(safety) .invalid_arg else unreachable;

    if(!m.name.isValid() or m.name.len == 0 or !m.actions.isValid() or !m.dependencies.isValid()) return .invalid_arg;
    if(m.flags.hasUnknown()) return .unsupported;
    if(m.state) |t| ir.validate(t) catch |e| return .fromError(e);
    for (m.dependencies.items()) |dep| {
        if(!dep.name.isValid() or dep.name.len == 0) return .invalid_arg;
    }

    const actions = m.actions.items();
    for (actions, 0..) |*a, i| {
        if(!a.name.isValid() or a.name.len == 0 or a.func == null) return .invalid_arg;
        if(a.flags.hasUnknown()) return .unsupported;
        if(a.arg) |t| ir.validate(t) catch |e| return .fromError(e);
        if(a.ret) |t| ir.validate(t) catch |e| return .fromError(e);
        for (actions[0..i]) |*prev| {
            if(prev.name.eql(a.name)) return .duplicate;
        }
    }

    const copy = copyServer(host.arena.allocator(), m) catch return .out_of_memory;
    if(host.staging) |staged| {
        for (staged.items) |*other| {
            if(other.name.eql(copy.name)) return .duplicate;
        }
        staged.append(host.gpa, copy) catch return .out_of_memory;
        return .ok;
    }

    if(host.server_ids.contains(copy.name.slice())) return .duplicate;
    if(host.server_count >= host.servers.len) return .capacity;
    if(actions.len > host.actions.len - host.action_count) return .capacity;
    const prepared = host.prepareServer(&copy) catch return .out_of_memory;
    host.commitServer(copy, prepared, host.current_plugin);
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
