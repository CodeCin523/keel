const std = @import("std");
const abi = @import("keel").abi;
const ir = @import("ir.zig");

const Host = @This();

const safety = std.debug.runtime_safety;
const context_chunk = 64;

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
        const start = std.mem.alignForward(u64, base + ctx.scratch_cur, alignment) - base;
        if(start + size > ctx.scratch_ptr.len) return null;
        ctx.scratch_cur = start + size;
        return ctx.scratch_ptr.ptr + start;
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
    if(hot.state_hash != state) return .type_mismatch;

    o.* = hot.state;
    return .ok;
}
fn serverRead(rt: ?*const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: ?*?*const anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    const hot = ctx.getServer(server) orelse return .invalid_arg;
    if(hot.state_hash != state) return .type_mismatch;

    o.* = hot.state;
    return .ok;
}
fn actionImpl(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, ret_hash: abi.StructHash, out: ?*?abi.ActionFn) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    const scold = ctx.getServerCold(action.server) orelse return .invalid_arg;
    const ahot = ctx.getAction(action) orelse return .invalid_arg;
    if(safety and !scold.manifest.flags.pinned) return .unsupported;
    if(ahot.arg_hash != arg_hash or ahot.ret_hash != ret_hash) return .type_mismatch;

    o.* = ahot.func;
    return .ok;
}

fn callLifecycle(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const host = ctx.host;
    const hot = ctx.getAction(action) orelse return .invalid_arg;
    const acold = ctx.getActionCold(action) orelse return .invalid_arg;
    const scold = ctx.getServerCold(action.server) orelse return .invalid_arg;
    if(safety and !acold.manifest.flags.lifecycle) return .type_mismatch;
    if(hot.arg_hash != arg_hash or hot.ret_hash != ret_hash) return .type_mismatch;
    if(safety and arg_hash != .none and arg == null) return .invalid_arg;
    if(safety and ret_hash != .none and ret == null) return .invalid_arg;
    if(safety and acold.manifest.flags.main_thread and ctx != host.main) return .wrong_thread;

    for (scold.manifest.dependencies.items()) |dep| {
        const sid = host.server_ids.get(dep.server.slice()) orelse {
            ctx.setError(dep.server.slice());
            return .not_found;
        };
        const dcold = &host.server_cold.items[@intFromEnum(sid)];
        if(!dcold.manifest.version.satisfies(dep.want)) {
            ctx.setError(dep.server.slice());
            return .version;
        }
        if(!dcold.alive.load(.acquire)) {
            ctx.setError(dep.server.slice());
            return .not_alive;
        }
    }

    const mark = ctx.mark();
    const outcome = hot.func(host.servers[@intFromEnum(action.server)].state, rt, arg, ret);
    ctx.restore(mark);
    if(outcome.isOk()) host.markAlive(action.server);
    return outcome;
}
fn callPtr(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const hot = ctx.getAction(action) orelse return .invalid_arg;
    if(hot.arg_hash != arg_hash or hot.ret_hash != ret_hash) return .type_mismatch;
    if(safety and arg_hash != .none and arg == null) return .invalid_arg;
    if(safety and ret_hash != .none and ret == null) return .invalid_arg;
    if(safety) {
        const cold = ctx.getActionCold(action) orelse return .invalid_arg;
        if(cold.manifest.flags.lifecycle) return .type_mismatch;
        if(cold.manifest.flags.main_thread and ctx != ctx.host.main) return .wrong_thread;
    }

    const mark = ctx.mark();
    defer ctx.restore(mark);
    return hot.func(ctx.host.servers[@intFromEnum(action.server)].state, rt, arg, ret);
}
fn callIr(rt: ?*const abi.Runtime, action: abi.ActionId, args: ?*const abi.ArgList, rets: ?*abi.ArgList) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const a = args orelse return if(safety) .invalid_arg else unreachable;
    const r = rets orelse return if(safety) .invalid_arg else unreachable;
    r.* = .empty;
    const hot = ctx.getAction(action) orelse return .invalid_arg;
    const cold = ctx.getActionCold(action) orelse return .invalid_arg;
    if(safety and cold.manifest.flags.lifecycle) return .type_mismatch;
    if(safety and cold.manifest.flags.main_thread and ctx != ctx.host.main) return .wrong_thread;

    const top = ctx.mark();
    var ret: ?[*]u8 = null;
    if(cold.manifest.ret) |t| ret = ctx.push(t.size, t.alignment) orelse return .out_of_memory;
    const mark = ctx.mark();

    var arg: ?[*]u8 = null;
    if(cold.manifest.arg) |t| {
        arg = ctx.push(t.size, t.alignment) orelse {
            ctx.restore(top);
            return .out_of_memory;
        };
        const bytes = arg.?[0..t.size];
        if(cold.manifest.arg_default) |d| @memcpy(bytes, @as([*]const u8, @ptrCast(d))) else @memset(bytes, 0);
        ir.decode(t, a.*, bytes) catch |e| {
            ctx.restore(top);
            return .fromError(e);
        };
    } else if(a.len != 0) {
        ctx.restore(top);
        return .not_found;
    }

    const outcome = hot.func(ctx.host.servers[@intFromEnum(action.server)].state, rt, @ptrCast(arg), @ptrCast(ret));
    ctx.restore(mark);
    if(!outcome.isOk()) {
        ctx.restore(top);
        return outcome;
    }

    if(cold.manifest.ret) |t| {
        r.* = ir.encode(t, ret.?[0..t.size], ctx.scratchAllocator()) catch |e| {
            ctx.restore(top);
            return .fromError(e);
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

    o.* = ctx.push(size, alignment) orelse return .out_of_memory;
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
