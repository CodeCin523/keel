const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const Host = @import("Host.zig");
const runtime_ = @import("runtime.zig");

const Context = @This();
const options = Host.build_options;

const safety = std.debug.runtime_safety;
const ServerHot = Host.ServerHot;
const ActionHot = Host.ActionHot;
const ServerCold = Host.ServerCold;
const ActionCold = Host.ActionCold;
const hold_write = Host.hold_write;
const hold_count = Host.hold_count;

runtime: abi.Runtime,
host: *Host,

scratch_ptr: []u8,
scratch_cur: u64,
last_error: [256]u8,
last_error_len: u16,

alive: bool,
next_free: ?*Context,
owner: if(safety) std.atomic.Value(std.Thread.Id) else void,

depth: std.atomic.Value(u32),
holds: []u16,
held: u32,
non_pinned: u32,

pub fn init(ctx: *Context, host: *Host, scratch: []u8, holds: []u16) void {
    @memset(holds, 0);
    ctx.* = .{
        .runtime = runtime_.template,
        .host = host,
        .scratch_ptr = scratch,
        .scratch_cur = 0,
        .last_error = undefined,
        .last_error_len = 0,
        .alive = true,
        .next_free = null,
        .owner = if(safety) .init(0) else {},
        .depth = .init(0),
        .holds = holds,
        .held = 0,
        .non_pinned = 0,
    };
    ctx.runtime.ctx = ctx;
}

pub inline fn gateIn(ctx: *Context) void {
    if(comptime !options.thread_safe) return;
    const depth = ctx.depth.raw;
    if(depth != 0 or ctx == ctx.host.main) return ctx.depth.store(depth + 1, .monotonic);
    ctx.rejoin(1);
}

pub inline fn gateOut(ctx: *Context) void {
    if(comptime !options.thread_safe) return;
    const depth = ctx.depth.raw - 1;
    ctx.depth.store(depth, .release);
    if(depth == 0 and ctx.host.epoch.load(.monotonic) & 1 != 0) ctx.host.drain();
}

pub fn rejoin(ctx: *Context, depth: u32) void {
    while(true) {
        ctx.depth.store(depth, .seq_cst);
        const epoch = ctx.host.epoch.load(.seq_cst);
        if(epoch & 1 == 0) return;
        ctx.depth.store(0, .seq_cst);
        ctx.host.drain();
        ctx.waitReload(epoch);
    }
}

pub fn waitReload(ctx: *Context, epoch: u32) void {
    while(ctx.host.epoch.load(.seq_cst) == epoch) ctx.host.io.futexWaitUncancelable(u32, &ctx.host.epoch.raw, epoch);
}

pub inline fn enterServer(ctx: *Context, server: abi.ServerId, write: bool) abi.Outcome {
    if(comptime !options.thread_safe) return .ok;
    const i = @intFromEnum(server);
    const guard = &ctx.host.guards[i];
    const h = ctx.holds[i];
    if(h != 0) {
        if(write and h & hold_write == 0) return .denied;
        if(h & hold_count == hold_count) return .capacity;
        ctx.holds[i] = h + 1;
    } else {
        if(!guard.self_sync) {
            if(write) guard.lock.lockUncancelable(ctx.host.io) else guard.lock.lockSharedUncancelable(ctx.host.io);
        }
        ctx.holds[i] = if(write) hold_write | 1 else 1;
        ctx.held += 1;
    }
    if(!guard.pinned) ctx.non_pinned += 1;
    return .ok;
}

pub fn enter(ctx: *Context, server: abi.ServerId, write: bool) abi.Outcome {
    ctx.gateIn();
    if(ctx.getServer(server) == null) {
        ctx.gateOut();
        return .invalid_arg;
    }
    const o = ctx.enterServer(server, write);
    if(!o.isOk()) ctx.gateOut();
    return o;
}

pub inline fn leaveServer(ctx: *Context, server: abi.ServerId) void {
    if(comptime !options.thread_safe) return;
    const i = @intFromEnum(server);
    const guard = &ctx.host.guards[i];
    const h = ctx.holds[i];
    if(!guard.pinned) ctx.non_pinned -= 1;
    if(h & hold_count > 1) {
        ctx.holds[i] = h - 1;
        return;
    }
    ctx.holds[i] = 0;
    ctx.held -= 1;
    if(guard.self_sync) return;
    if(h & hold_write != 0) guard.lock.unlock(ctx.host.io) else guard.lock.unlockShared(ctx.host.io);
}

pub inline fn fromRt(rt: ?*const abi.Runtime) abi.Error!*Context {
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

pub inline fn getServer(ctx: *Context, server: abi.ServerId) ?*ServerHot {
    const i = @intFromEnum(server);
    if(safety and i >= ctx.host.server_count) return null;
    return &ctx.host.servers[i];
}
pub inline fn getAction(ctx: *Context, action: abi.ActionId) ?*ActionHot {
    if(safety and @intFromEnum(action.server) >= ctx.host.server_count) return null;
    const i = @intFromEnum(action.action);
    if(safety and i >= ctx.host.action_count) return null;
    return &ctx.host.actions[i];
}

pub inline fn getServerCold(ctx: *Context, server: abi.ServerId) ?*ServerCold {
    const i = @intFromEnum(server);
    if(safety and i >= ctx.host.server_cold.items.len) return null;
    return &ctx.host.server_cold.items[i];
}
pub inline fn getActionCold(ctx: *Context, action: abi.ActionId) ?*ActionCold {
    if(safety and @intFromEnum(action.server) >= ctx.host.server_cold.items.len) return null;
    const i = @intFromEnum(action.action);
    if(safety and i >= ctx.host.action_cold.items.len) return null;
    return &ctx.host.action_cold.items[i];
}

pub inline fn push(ctx: *Context, size: u64, alignment: u64) ?[*]u8 {
    if(safety and !validAlign(alignment)) return null;
    const base = @intFromPtr(ctx.scratch_ptr.ptr);
    const offset = std.mem.alignForward(u64, base + ctx.scratch_cur, alignment) - base;
    if(offset + size > ctx.scratch_ptr.len) return null;
    ctx.scratch_cur = offset + size;
    return ctx.scratch_ptr.ptr + offset;
}
pub inline fn mark(ctx: *Context) u64 {
    return ctx.scratch_cur;
}
pub inline fn restore(ctx: *Context, m: u64) void {
    std.debug.assert(m <= ctx.scratch_cur);
    ctx.scratch_cur = m;
}

pub fn setError(ctx: *Context, msg: []const u8) void {
    const len = @min(msg.len, ctx.last_error.len);
    @memcpy(ctx.last_error[0..len], msg[0..len]);
    ctx.last_error_len = @intCast(len);
}

pub fn setCycle(ctx: *Context, names: []const abi.Name) void {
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

pub fn fail(ctx: *Context, outcome: abi.Outcome) abi.Outcome {
    if(ctx.last_error_len == 0) {
        if(std.enums.tagName(abi.Outcome, outcome)) |name| ctx.setError(name);
    }
    return outcome;
}

pub fn scratchAllocator(ctx: *Context) std.mem.Allocator {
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

pub inline fn validAlign(alignment: u64) bool {
    return alignment != 0 and alignment & (alignment - 1) == 0;
}
