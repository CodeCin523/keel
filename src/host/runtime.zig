const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const ir = @import("ir.zig");
const Context = @import("Context.zig");

const safety = std.debug.runtime_safety;
const options = @import("Host.zig").build_options;
const validAlign = Context.validAlign;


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
    const holds = if(new.holds.len != 0) new.holds else host.gpa.alloc(u16, host.guards.len) catch {
        new.scratch_ptr = scratch;
        new.next_free = host.free_contexts;
        host.free_contexts = new;
        return .out_of_memory;
    };
    new.init(host, scratch, holds);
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
    ctx.gateIn();
    defer ctx.gateOut();
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    if(safety and !name.isValid()) return .invalid_arg;

    o.* = ctx.host.server_ids.get(name.slice()) orelse .invalid;
    return if(o.*.isValid()) .ok else .not_found;
}
fn findAction(rt: ?*const abi.Runtime, server: abi.ServerId, name: abi.Name, out: ?*abi.ActionId) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    if(safety and !name.isValid()) return .invalid_arg;
    const cold = ctx.getServerCold(server) orelse return .invalid_arg;

    o.* = cold.action_ids.get(name.slice()) orelse .invalid;
    return if(o.*.isValid()) .ok else .not_found;
}

fn serverInfo(rt: ?*const abi.Runtime, server: abi.ServerId, state: ?*?*const abi.Struct, version: ?*abi.Version, flags: ?*abi.ServerFlags, alive: ?*u8) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    const cold = ctx.getServerCold(server) orelse return .invalid_arg;

    if(state) |p| p.* = cold.manifest.state;
    if(version) |p| p.* = cold.manifest.version;
    if(flags) |p| p.* = cold.manifest.flags;
    if(alive) |p| p.* = @intFromBool(cold.alive.load(.acquire));
    return .ok;
}
fn actionInfo(rt: ?*const abi.Runtime, action: abi.ActionId, arg: ?*?*const abi.Struct, ret: ?*?*const abi.Struct, flags: ?*abi.ActionFlags) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    const cold = ctx.getActionCold(action) orelse return .invalid_arg;

    if(arg) |p| p.* = cold.manifest.arg;
    if(ret) |p| p.* = cold.manifest.ret;
    if(flags) |p| p.* = cold.manifest.flags;
    return .ok;
}

fn serverWrite(rt: ?*const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: ?*?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    const hot = ctx.getServer(server) orelse return .invalid_arg;
    if(safety and !(ctx.getServerCold(server) orelse return .invalid_arg).manifest.flags.pinned) return .denied;
    if(hot.state_hash != state) return .type_mismatch;

    o.* = hot.state;
    return .ok;
}
fn serverRead(rt: ?*const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: ?*?*const anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    const o = out orelse return if(safety) .invalid_arg else unreachable;
    const hot = ctx.getServer(server) orelse return .invalid_arg;
    if(safety and !(ctx.getServerCold(server) orelse return .invalid_arg).manifest.flags.pinned) return .denied;
    if(hot.state_hash != state) return .type_mismatch;

    o.* = hot.state;
    return .ok;
}
fn safepoint(rt: ?*const abi.Runtime, window_ns: u64) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    if(comptime !options.thread_safe) return .ok;
    if(ctx.non_pinned != 0 or ctx.held != 0) return .bad_state;
    const host = ctx.host;
    if(ctx == host.main) return .ok;

    const depth = ctx.depth.raw;
    ctx.depth.store(0, .seq_cst);
    var seen = host.epoch.load(.seq_cst);
    if(seen & 1 != 0) host.drain();
    const deadline: std.Io.Clock.Timestamp = .fromNow(host.io, .{.raw = .fromNanoseconds(window_ns), .clock = .awake});
    while(true) {
        if(seen & 1 != 0) {
            ctx.waitReload(seen);
            break;
        }
        if(std.Io.Clock.Timestamp.now(host.io, .awake).compare(.gte, deadline)) break;
        host.io.futexWaitTimeout(u32, &host.epoch.raw, seen, .{.deadline = deadline}) catch {};
        const epoch = host.epoch.load(.seq_cst);
        if(epoch == seen) continue;
        if(epoch & 1 == 0) break;
        seen = epoch;
    }
    ctx.rejoin(depth);
    return .ok;
}

fn serverEnterRead(rt: ?*const abi.Runtime, server: abi.ServerId) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    return ctx.enter(server, false);
}
fn serverEnterWrite(rt: ?*const abi.Runtime, server: abi.ServerId) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    return ctx.enter(server, true);
}
fn serverLeave(rt: ?*const abi.Runtime, server: abi.ServerId) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    if(comptime !options.thread_safe) return .ok;
    if(safety and (ctx.getServer(server) == null or ctx.holds[@intFromEnum(server)] == 0)) return .bad_state;
    ctx.leaveServer(server);
    ctx.gateOut();
    return .ok;
}

fn actionImpl(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, ret_hash: abi.StructHash, out: ?*?abi.ActionFn) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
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
    ctx.gateIn();
    defer ctx.gateOut();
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

    const entered = ctx.enterServer(action.server, true);
    if(!entered.isOk()) return ctx.fail(entered);
    const mark = ctx.mark();
    const outcome = hot.func(host.servers[@intFromEnum(action.server)].state, rt, arg, ret);
    ctx.restore(mark);
    ctx.leaveServer(action.server);
    if(!outcome.isOk()) return ctx.fail(outcome);
    host.markAlive(action.server);
    return .ok;
}
fn callPtr(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.last_error_len = 0;
    ctx.gateIn();
    defer ctx.gateOut();
    const hot = ctx.getAction(action) orelse return ctx.fail(.invalid_arg);
    if(hot.arg_hash != arg_hash or hot.ret_hash != ret_hash) return ctx.fail(.type_mismatch);
    if(safety and arg_hash != .none and arg == null) return ctx.fail(.invalid_arg);
    if(safety and ret_hash != .none and ret == null) return ctx.fail(.invalid_arg);
    if(safety) {
        const cold = ctx.getActionCold(action) orelse return ctx.fail(.invalid_arg);
        if(cold.manifest.flags.lifecycle) return ctx.fail(.denied);
        if(cold.manifest.flags.main_thread and ctx != ctx.host.main) return ctx.fail(.wrong_thread);
    }

    const entered = ctx.enterServer(action.server, !hot.flags.readonly);
    if(!entered.isOk()) return ctx.fail(entered);
    const mark = ctx.mark();
    const outcome = hot.func(ctx.host.servers[@intFromEnum(action.server)].state, rt, arg, ret);
    ctx.restore(mark);
    ctx.leaveServer(action.server);
    return if(outcome.isOk()) .ok else ctx.fail(outcome);
}
fn callIr(rt: ?*const abi.Runtime, action: abi.ActionId, args: ?*const abi.ArgList, rets: ?*abi.ArgList) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.last_error_len = 0;
    if(comptime !options.ir) {
        if(rets) |r| r.* = .empty;
        return ctx.fail(.unsupported);
    }
    const a = args orelse return if(safety) ctx.fail(.invalid_arg) else unreachable;
    const r = rets orelse return if(safety) ctx.fail(.invalid_arg) else unreachable;
    r.* = .empty;
    ctx.gateIn();
    defer ctx.gateOut();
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

    const entered = ctx.enterServer(action.server, !hot.flags.readonly);
    if(!entered.isOk()) {
        ctx.restore(top);
        return ctx.fail(entered);
    }
    const outcome = hot.func(ctx.host.servers[@intFromEnum(action.server)].state, rt, @ptrCast(arg), @ptrCast(ret));
    ctx.leaveServer(action.server);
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

pub const template: abi.Runtime = .{
    .abi = .abi,
    .ctx = null,
    .runtime_create = runtimeCreate,
    .runtime_destroy = runtimeDestroy,
    .safepoint = safepoint,
    .find_server = findServer,
    .find_action = findAction,
    .server_info = serverInfo,
    .action_info = actionInfo,
    .server_write = serverWrite,
    .server_read = serverRead,
    .action_impl = actionImpl,
    .server_enter_read = serverEnterRead,
    .server_enter_write = serverEnterWrite,
    .server_leave = serverLeave,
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
