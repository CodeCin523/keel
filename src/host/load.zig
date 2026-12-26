const std = @import("std");
const builtin = @import("builtin");
const keel = @import("keel");
const abi = keel.abi;
const ir = @import("ir.zig");
const builder = @import("builder.zig");
const embedded = @import("embedded.zig");
const DynLib = @import("DynLib.zig");
const Host = @import("Host.zig");
const Thread = Host.Thread;
const options = Host.build_options;

const ServerCold = Host.ServerCold;
const Library = Host.Library;
const Prepared = Host.Prepared;
const ActionHot = Host.ActionHot;
const ActionCold = Host.ActionCold;
const ServerHot = Host.ServerHot;

const Candidate = struct {
    lib: DynLib,
    manifest: *const abi.PluginManifest,
    build: abi.BuildFn,
    record: Library,
    copy: []const u8,
    existing: ?u16,
    hooked: bool,
    mark: enum { none, visiting, done },
};

pub const Staged = struct {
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


// ################################################################################ //
// # LOADING                                                                      # //
// ################################################################################ //

pub fn load(host: *Host, dir_path: []const u8, timeout: std.Io.Duration) !void {
    var cands: std.ArrayList(Candidate) = .empty;
    var committed = false;
    defer {
        for (cands.items) |*c| {
            if(!committed and !c.hooked) {
                c.lib.close();
                if(comptime options.hot_reload) std.Io.Dir.cwd().deleteFile(host.io, c.copy) catch {};
            }
            if(comptime options.hot_reload) host.gpa.free(c.copy);
        }
        cands.deinit(host.gpa);
    }

    try open(host, dir_path, &cands);
    if(cands.items.len == 0) return;
    try checkPlugins(host, cands.items);
    const order = try sortPlugins(host, cands.items);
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
            if(!Thread.hasError()) Thread.setError(cands.items[i].record.plugin.slice());
            return outcome.check();
        }
    }
    host.staging = null;

    const gated = host.state == .running;
    if(gated) try host.closeGate(timeout);
    defer if(gated) host.openGate();
    try commit(host, cands.items, staged.items);
    committed = true;
}

// a library of the directory, read before any of its code runs
const File = struct {
    name: []const u8,
    bytes: []const u8,
    needs: DynLib.Needs,
};

fn open(host: *Host, dir_path: []const u8, cands: *std.ArrayList(Candidate)) !void {
    var dir = try std.Io.Dir.cwd().openDir(host.io, dir_path, .{.iterate = true});
    defer dir.close(host.io);

    var files: std.ArrayList(File) = .empty;
    defer {
        for (files.items) |*f| {
            host.gpa.free(f.name);
            host.gpa.free(f.bytes);
            f.needs.deinit(host.gpa);
        }
        files.deinit(host.gpa);
    }
    var it = dir.iterate();
    while(try it.next(host.io)) |entry| {
        if(!isLibrary(entry)) continue;
        errdefer if(!Thread.hasError()) Thread.setError(entry.name);
        try files.ensureUnusedCapacity(host.gpa, 1);
        const name = try host.gpa.dupe(u8, entry.name);
        errdefer host.gpa.free(name);
        const bytes = try dir.readFileAlloc(host.io, entry.name, host.gpa, .unlimited);
        errdefer host.gpa.free(bytes);
        const needs = DynLib.needs(host.gpa, bytes) catch |e| return if(e == error.BadFormat) error.InvalidArg else e;
        files.appendAssumeCapacity(.{.name = name, .bytes = bytes, .needs = needs});
    }

    for (files.items, 0..) |f, fi| {
        errdefer if(!Thread.hasError()) Thread.setError(f.name);
        try checkNeeds(host, files.items, fi);
        const hash = if(comptime options.hot_reload) std.hash.Wyhash.hash(0, f.bytes) else 0;
        if(comptime options.hot_reload) {
            if(isLoaded(host, hash)) continue;
        }

        const path = if(comptime options.hot_reload) try copyLibrary(host, dir, dir_path, f.name, f.bytes) else try std.fs.path.join(host.gpa, &.{dir_path, f.name});
        var owned = false;
        defer if(!owned) host.gpa.free(path);
        errdefer if(comptime options.hot_reload) std.Io.Dir.cwd().deleteFile(host.io, path) catch {};
        var lib = DynLib.open(path) catch |e| {
            Thread.setErrorPair(f.name, DynLib.failure());
            return e;
        };
        errdefer lib.close();
        const m = lib.lookup(*const abi.PluginManifest, abi.export_symbol_plugin) orelse return error.MissingSymbol;
        const build_fn = lib.lookup(abi.BuildFn, abi.export_symbol_build) orelse return error.MissingSymbol;
        if(!abi.Version.abi.satisfies(m.abi)) return error.Version;
        if(!m.name.isValid() or m.name.len == 0 or !m.dependencies.isValid()) return error.InvalidArg;
        if(std.mem.eql(u8, m.name.slice(), embedded.reserved)) return refuse(f.name, embedded.reserved);
        for (m.dependencies.items()) |dep| {
            if(!dep.name.isValid() or dep.name.len == 0) return error.InvalidArg;
        }
        const existing = if(comptime options.hot_reload) findPlugin(host, m.name) else @as(?u16, null);

        const a = host.arena.allocator();
        const deps = try a.dupe(abi.Dependency, m.dependencies.items());
        for (deps) |*d| d.name = try builder.copyName(a, d.name);
        const files_of = try a.alloc([]const u8, if(f.needs.name != null) 2 else 1);
        files_of[0] = try a.dupe(u8, f.name);
        if(f.needs.name) |own| files_of[1] = try a.dupe(u8, std.fs.path.basename(own));
        try cands.append(host.gpa, .{
            .lib = lib,
            .manifest = m,
            .build = build_fn,
            .record = .{.hash = hash, .plugin = try builder.copyName(a, m.name), .version = m.version, .dependencies = deps, .files = files_of},
            .copy = if(comptime options.hot_reload) path else &.{},
            .existing = existing,
            .hooked = false,
            .mark = .none,
        });
        owned = options.hot_reload;
    }
}

// A plugin never links another: calls between plugins go through keel, and a plugin loaded as a
// dependency would run outside keel and never reload. The load-time side of the CMake rule
// (plugins are MODULE libraries), for libraries built any other way.
fn checkNeeds(host: *Host, files: []const File, at: usize) abi.Error!void {
    for (files[at].needs.libraries) |need| {
        const base = std.fs.path.basename(need);
        for (files, 0..) |o, i| {
            if(i == at) continue;
            const own = if(o.needs.name) |n| std.fs.path.basename(n) else "";
            if(eqlName(base, o.name) or eqlName(base, own)) return refuse(files[at].name, need);
        }
        for (host.records.items) |r| {
            for (r.files) |file| {
                if(eqlName(base, file)) return refuse(files[at].name, need);
            }
        }
    }
}

fn refuse(file: []const u8, need: []const u8) abi.Error {
    Thread.setErrorPair(file, need);
    return error.Denied;
}

// file names compare without case on Windows, as its loader does
fn eqlName(a: []const u8, b: []const u8) bool {
    return if(builtin.os.tag == .windows) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

fn copyLibrary(host: *Host, dir: std.Io.Dir, dir_path: []const u8, file: []const u8, bytes: []const u8) ![]u8 {
    try dir.createDirPath(host.io, &host.copy_dir);
    for (host.patch_dirs.items) |known| {
        if(std.mem.eql(u8, known, dir_path)) break;
    } else try host.patch_dirs.append(host.gpa, try host.arena.allocator().dupe(u8, dir_path));
    host.copies += 1;
    const copy_name = try std.fmt.allocPrint(host.gpa, "{s}/{d}.{s}", .{&host.copy_dir, host.copies, file});
    defer host.gpa.free(copy_name);
    try dir.writeFile(host.io, .{.sub_path = copy_name, .data = bytes, .flags = .{.exclusive = true}});
    return std.fs.path.join(host.gpa, &.{dir_path, copy_name});
}

fn checkPlugins(host: *Host, cands: []Candidate) abi.Error!void {
    for (cands, 0..) |*c, i| {
        errdefer if(!Thread.hasError()) Thread.setError(c.record.plugin.slice());
        for (cands[0..i]) |*o| {
            if(o.record.plugin.eql(c.record.plugin)) return error.Duplicate;
        }
        if(c.existing == null) {
            for (host.records.items) |r| {
                if(r.plugin.eql(c.record.plugin)) return error.Duplicate;
            }
        }
        for (c.record.dependencies) |dep| {
            const v = pluginVersion(host, cands, dep.name) orelse return error.NotFound;
            if(!v.satisfies(dep.want)) return error.Version;
        }
    }
    for (host.records.items, 0..) |r, ri| {
        if(findCandidate(cands, r.plugin) != null) continue;
        errdefer if(!Thread.hasError()) Thread.setError(host.records.items[ri].plugin.slice());
        for (r.dependencies) |dep| {
            const v = pluginVersion(host, cands, dep.name) orelse return error.NotFound;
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

const Mark = @FieldType(Candidate, "mark");

fn sortPlugins(host: *Host, cands: []Candidate) abi.Error![]u16 {
    const order = try host.gpa.alloc(u16, cands.len);
    errdefer host.gpa.free(order);
    const stack = try host.gpa.alloc(u16, cands.len + host.records.items.len);
    defer host.gpa.free(stack);
    const marks = try host.gpa.alloc(Mark, host.records.items.len);
    defer host.gpa.free(marks);
    @memset(marks, .none);
    var n: usize = 0;
    var depth: usize = 0;
    for (0..cands.len) |i| try visitPlugin(host, cands, marks, @intCast(i), order, &n, stack, &depth);
    return order;
}

fn visitPlugin(host: *Host, cands: []Candidate, marks: []Mark, i: u16, order: []u16, n: *usize, stack: []u16, depth: *usize) abi.Error!void {
    const mark = if(i < cands.len) &cands[i].mark else &marks[i - cands.len];
    switch(mark.*) {
        .done => return,
        .visiting => {
            var names: [16]abi.Name = undefined;
            var count: usize = 0;
            const from = std.mem.indexOfScalar(u16, stack[0..depth.*], i).?;
            for (stack[from..depth.*]) |j| {
                if(count == names.len) break;
                names[count] = pluginRecord(host, cands, j).plugin;
                count += 1;
            }
            Thread.setCycle(names[0..count]);
            return error.Cycle;
        },
        .none => {},
    }
    mark.* = .visiting;
    stack[depth.*] = i;
    depth.* += 1;
    for (pluginRecord(host, cands, i).dependencies) |dep| {
        if(pluginNode(host, cands, dep.name)) |j| try visitPlugin(host, cands, marks, j, order, n, stack, depth);
    }
    depth.* -= 1;
    mark.* = .done;
    if(i >= cands.len) return;
    order[n.*] = i;
    n.* += 1;
}

fn pluginNode(host: *Host, cands: []Candidate, name: abi.Name) ?u16 {
    if(findCandidate(cands, name)) |i| return i;
    for (host.records.items, 0..) |r, ri| {
        if(r.plugin.eql(name)) return @intCast(cands.len + ri);
    }
    return null;
}

fn pluginRecord(host: *Host, cands: []Candidate, i: u16) *const Library {
    return if(i < cands.len) &cands[i].record else &host.records.items[i - cands.len];
}

fn isLibrary(entry: std.Io.Dir.Entry) bool {
    if(entry.kind != .file and entry.kind != .sym_link) return false;
    return std.mem.endsWith(u8, entry.name, comptime builtin.target.dynamicLibSuffix());
}

fn isLoaded(host: *Host, hash: u64) bool {
    for (host.records.items) |r| {
        if(r.hash == hash) return true;
    }
    return false;
}

fn findPlugin(host: *Host, name: abi.Name) ?u16 {
    for (host.records.items, 0..) |r, i| {
        if(r.plugin.eql(name)) return @intCast(i);
    }
    return null;
}


// ################################################################################ //
// # COMMIT                                                                       # //
// ################################################################################ //

fn commit(host: *Host, cands: []Candidate, staged: []const Staged) !void {
    var plans: std.ArrayList(Plan) = .empty;
    defer plans.deinit(host.gpa);
    errdefer for (plans.items) |*p| dropPlan(host, p);
    try plans.ensureTotalCapacity(host.gpa, staged.len);

    for (host.server_cold.items) |*cold| {
        const ci = candidateOfRecord(cands, cold.plugin) orelse continue;
        for (staged) |*st| {
            if(st.candidate == ci and st.manifest.name.eql(cold.manifest.name)) break;
        } else {
            Thread.setError(cold.manifest.name.slice());
            return error.Incompatible;
        }
    }

    var new_servers: usize = 0;
    var new_actions: usize = 0;
    var moved: usize = 0;
    for (staged) |*st| {
        const m = &st.manifest;
        errdefer if(!Thread.hasError()) Thread.setError(m.name.slice());
        const sid = host.server_ids.get(m.name.slice()) orelse {
            new_servers += 1;
            new_actions += m.actions.len;
            plans.appendAssumeCapacity(.{.manifest = m, .candidate = st.candidate, .sid = null, .keep = false, .added = m.actions.len, .moved = false, .state = null, .prepared = null, .mark = .none});
            continue;
        };
        if(comptime !options.hot_reload) return error.Duplicate;
        const i = @intFromEnum(sid);
        const cold = &host.server_cold.items[i];
        if(candidateOfRecord(cands, cold.plugin) != st.candidate) return error.Duplicate;
        if(cold.manifest.flags.pinned or m.flags.pinned) {
            if(!cold.manifest.flags.pinned or !m.flags.pinned or !sameServer(&cold.manifest, m)) return error.Incompatible;
            plans.appendAssumeCapacity(.{.manifest = m, .candidate = st.candidate, .sid = sid, .keep = true, .added = 0, .moved = false, .state = null, .prepared = null, .mark = .done});
            continue;
        }
        if(cold.manifest.flags.no_lifecycle != m.flags.no_lifecycle or cold.manifest.flags.self_sync != m.flags.self_sync) return error.Incompatible;
        const added = try checkActions(cold, m);
        new_actions += added;
        plans.appendAssumeCapacity(.{.manifest = m, .candidate = st.candidate, .sid = sid, .keep = false, .added = added, .moved = false, .state = null, .prepared = null, .mark = .done});
        if(abi.StructHash.of(m.state) != host.servers[i].state_hash) {
            const plan = &plans.items[plans.items.len - 1];
            plan.state = try host.allocState(m.state, m.state_default);
            plan.moved = true;
            moved += 1;
            try migrateState(cold.manifest.state, host.servers[i].state, cold.manifest.state_default, m.state, plan.state);
        }
    }

    try checkServerDependencies(host, cands, plans.items);
    const alive_order = try sortNoLifecycle(host, plans.items);
    defer host.gpa.free(alive_order);

    if(host.server_count + new_servers > host.servers.len) return error.Capacity;
    if(host.action_count + new_actions > host.actions.len) return error.Capacity;
    try host.server_cold.ensureUnusedCapacity(host.gpa, new_servers);
    try host.server_ids.ensureUnusedCapacity(host.gpa, new_servers);
    try host.action_cold.ensureUnusedCapacity(host.gpa, new_actions);
    try host.retired.ensureUnusedCapacity(host.gpa, moved);
    try host.libraries.ensureUnusedCapacity(host.gpa, cands.len);
    try host.records.ensureUnusedCapacity(host.gpa, cands.len);
    var patched: std.ArrayList(Patched) = .empty;
    defer patched.deinit(host.gpa);
    try patched.ensureTotalCapacity(host.gpa, plans.items.len);
    var backups: std.ArrayList(Backup) = .empty;
    defer {
        for (backups.items) |bk| host.gpa.free(bk.bytes);
        backups.deinit(host.gpa);
    }
    if(comptime options.hot_reload) {
        for (plans.items) |*p| {
            if(p.keep or p.moved or p.manifest.patch == null) continue;
            const i = @intFromEnum(p.sid orelse continue);
            const cold = &host.server_cold.items[i];
            const layout = cold.manifest.state orelse continue;
            const state = host.servers[i].state orelse continue;
            if(!host.isAlive(p.sid.?)) continue;
            try backups.ensureUnusedCapacity(host.gpa, 1);
            backups.appendAssumeCapacity(.{.sid = p.sid.?, .bytes = try host.gpa.dupe(u8, @as([*]const u8, @ptrCast(state))[0..layout.size])});
        }
    }
    const record_of = try host.gpa.alloc(u16, cands.len);
    defer host.gpa.free(record_of);
    const old_records = try host.gpa.alloc(Library, cands.len);
    defer host.gpa.free(old_records);
    var saved: std.ArrayList(Saved) = .empty;
    defer saved.deinit(host.gpa);
    var saved_actions: std.ArrayList(SavedAction) = .empty;
    defer saved_actions.deinit(host.gpa);
    var updated_actions: usize = 0;
    for (plans.items) |*p| {
        if(p.keep) continue;
        if(p.sid) |sid| {
            const cold = &host.server_cold.items[@intFromEnum(sid)];
            try cold.action_ids.ensureUnusedCapacity(host.gpa, p.added);
            updated_actions += cold.action_ids.count();
        } else p.prepared = try host.prepareServer(p.manifest);
    }
    try saved.ensureTotalCapacity(host.gpa, plans.items.len);
    try saved_actions.ensureTotalCapacity(host.gpa, updated_actions);
    const before: Snapshot = .{
        .servers = host.server_count,
        .actions = host.action_count,
        .retired = host.retired.items.len,
        .records = host.records.items.len,
        .libraries = host.libraries.items.len,
    };

    for (cands, 0..) |*c, i| {
        host.libraries.appendAssumeCapacity(c.lib);
        if(c.existing) |ri| {
            old_records[i] = host.records.items[ri];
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
        if(comptime !options.hot_reload) unreachable;
        const i = @intFromEnum(sid);
        const cold = &host.server_cold.items[i];
        saved.appendAssumeCapacity(.{.sid = sid, .manifest = cold.manifest, .hot = host.servers[i], .added = p.added});
        for (p.manifest.actions.items()) |*a| {
            if(cold.action_ids.get(a.name.slice())) |aid| {
                const ai = @intFromEnum(aid.action);
                saved_actions.appendAssumeCapacity(.{.index = ai, .hot = host.actions[ai], .cold = host.action_cold.items[ai]});
                host.actions[ai] = .{.func = a.func.?, .arg_hash = .of(a.arg), .ret_hash = .of(a.ret), .flags = a.flags, .server = sid};
                host.action_cold.items[ai].manifest = a.*;
            } else host.addAction(&cold.action_ids, sid, a);
        }
        if(p.moved) {
            host.retired.appendAssumeCapacity(.{.layout = cold.manifest.state, .state = host.servers[i].state});
            host.servers[i] = .{.state = p.state, .state_hash = .of(p.manifest.state)};
            p.state = null;
        }
        cold.manifest = p.manifest.*;
        patched.appendAssumeCapacity(.{.sid = sid, .candidate = p.candidate});
    }

    const rt = &host.runtime;
    if(comptime options.hot_reload) {
        for (patched.items) |pt| {
            const outcome = callPatch(host, pt.sid, rt) orelse continue;
            cands[pt.candidate].hooked = true;
            if(outcome.isOk()) continue;
            if(!Thread.hasError()) Thread.setError(host.server_cold.items[@intFromEnum(pt.sid)].manifest.name.slice());
            undo(host, cands, record_of, old_records, saved.items, saved_actions.items, backups.items, before);
            return outcome.check();
        }
    }

    for (alive_order) |pi| host.markAlive(plans.items[pi].sid.?);
}

const Snapshot = struct {
    servers: u16,
    actions: u16,
    retired: usize,
    records: usize,
    libraries: usize,
};

const Saved = struct {
    sid: abi.ServerId,
    manifest: abi.ServerManifest,
    hot: ServerHot,
    added: usize,
};

const SavedAction = struct {
    index: u16,
    hot: ActionHot,
    cold: ActionCold,
};

const Patched = struct {
    sid: abi.ServerId,
    candidate: u16,
};

const Backup = struct {
    sid: abi.ServerId,
    bytes: []u8,
};

fn undo(host: *Host, cands: []Candidate, record_of: []const u16, old_records: []const Library, saved: []const Saved, saved_actions: []const SavedAction, backups: []const Backup, before: Snapshot) void {
    for (saved) |sv| {
        const i = @intFromEnum(sv.sid);
        const cold = &host.server_cold.items[i];
        for (0..sv.added) |_| _ = cold.action_ids.pop();
        if(host.servers[i].state != sv.hot.state) host.freeState(cold.manifest.state, host.servers[i].state);
        host.servers[i] = sv.hot;
        cold.manifest = sv.manifest;
    }
    for (backups) |bk| @memcpy(@as([*]u8, @ptrCast(host.servers[@intFromEnum(bk.sid)].state.?))[0..bk.bytes.len], bk.bytes);
    for (saved_actions) |sa| {
        host.actions[sa.index] = sa.hot;
        host.action_cold.items[sa.index] = sa.cold;
    }
    while(host.server_count > before.servers) {
        host.server_count -= 1;
        var cold = host.server_cold.pop().?;
        cold.action_ids.deinit(host.gpa);
        host.freeState(cold.manifest.state, host.servers[host.server_count].state);
        _ = host.server_ids.pop();
    }
    host.action_count = before.actions;
    host.action_cold.shrinkRetainingCapacity(before.actions);
    host.retired.shrinkRetainingCapacity(before.retired);
    for (cands, 0..) |c, i| {
        if(c.existing != null) host.records.items[record_of[i]] = old_records[i];
    }
    host.records.shrinkRetainingCapacity(before.records);
    host.libraries.shrinkRetainingCapacity(before.libraries);
    for (cands) |c| {
        if(c.hooked) host.libraries.appendAssumeCapacity(c.lib);
    }
}

fn candidateOfRecord(cands: []Candidate, ri: u16) ?u16 {
    for (cands, 0..) |c, i| {
        if(c.existing == ri) return @intCast(i);
    }
    return null;
}

fn view(host: *Host, cands: []Candidate, plans: []const Plan, name: abi.Name) ?View {
    for (plans) |p| {
        if(!p.manifest.name.eql(name)) continue;
        const alive = if(p.sid) |sid| host.isAlive(sid) else p.manifest.flags.no_lifecycle;
        return .{.version = p.manifest.version, .flags = p.manifest.flags, .alive = alive};
    }
    const sid = host.server_ids.get(name.slice()) orelse return null;
    const cold = &host.server_cold.items[@intFromEnum(sid)];
    if(candidateOfRecord(cands, cold.plugin) != null) return null;
    return .{.version = cold.manifest.version, .flags = cold.manifest.flags, .alive = host.isAlive(sid)};
}

fn checkServerDependencies(host: *Host, cands: []Candidate, plans: []const Plan) abi.Error!void {
    for (plans) |p| {
        errdefer if(!Thread.hasError()) Thread.setError(p.manifest.name.slice());
        const alive = if(p.sid) |sid| host.isAlive(sid) else p.manifest.flags.no_lifecycle;
        for (p.manifest.dependencies.items()) |dep| {
            const v = view(host, cands, plans, dep.name) orelse return error.NotFound;
            if(!v.version.satisfies(dep.want)) return error.Version;
            if(p.manifest.flags.no_lifecycle and !v.flags.no_lifecycle) return error.InvalidArg;
            if(alive and !v.alive) return error.NotAlive;
        }
    }
    for (host.server_cold.items) |*cold| {
        if(candidateOfRecord(cands, cold.plugin) != null) continue;
        errdefer if(!Thread.hasError()) Thread.setError(cold.manifest.name.slice());
        for (cold.manifest.dependencies.items()) |dep| {
            const v = view(host, cands, plans, dep.name) orelse return error.NotFound;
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
        if(p.sid == null and p.manifest.flags.no_lifecycle) try visitServer(host, plans, @intCast(i), order, &n);
    }
    return order;
}

fn visitServer(host: *Host, plans: []Plan, i: u16, order: []u16, n: *usize) abi.Error!void {
    const p = &plans[i];
    switch(p.mark) {
        .done => return,
        .visiting => {
            Thread.setError(p.manifest.name.slice());
            return error.Cycle;
        },
        .none => {},
    }
    p.mark = .visiting;
    for (p.manifest.dependencies.items()) |dep| {
        for (plans, 0..) |q, j| {
            if(q.manifest.name.eql(dep.name)) try visitServer(host, plans, @intCast(j), order, n);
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
    const ad = a.dependencies.items();
    const bd = b.dependencies.items();
    if(ad.len != bd.len) return false;
    for (ad, bd) |x, y| {
        if(!x.name.eql(y.name) or x.want.toInt() != y.want.toInt()) return false;
    }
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

fn migrateState(old: ?*const abi.Struct, old_state: ?*anyopaque, old_default: ?*const anyopaque, new: ?*const abi.Struct, new_state: ?*anyopaque) abi.Error!void {
    const os = old orelse return;
    const ns = new orelse return;
    const ob: []const u8 = if(old_state) |p| @as([*]const u8, @ptrCast(p))[0..os.size] else &.{};
    const od: ?[]const u8 = if(old_default) |p| @as([*]const u8, @ptrCast(p))[0..os.size] else null;
    const nb: []u8 = if(new_state) |p| @as([*]u8, @ptrCast(p))[0..ns.size] else &.{};
    ir.migrate(os, ob, od, ns, nb) catch |e| return switch(e) {
        error.OutOfMemory => e,
        else => error.Incompatible,
    };
}

fn callPatch(host: *Host, sid: abi.ServerId, rt: *const abi.Runtime) ?abi.Outcome {
    const i = @intFromEnum(sid);
    const cold = &host.server_cold.items[i];
    if(!host.isAlive(sid)) return null;
    const f = cold.manifest.patch orelse return null;
    const t = Thread.beginPatch();
    defer Thread.endPatch(t);
    return f(host.servers[i].state, rt);
}
