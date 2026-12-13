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
    if(safety) {
        if(out == null) return .invalid_arg;
    }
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

    out.?.* = &new.runtime;
    return .ok;
}
fn runtimeDestroy(rt: ?*const abi.Runtime) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    const host = ctx.host;
    if(safety) {
        if(ctx == host.main) return .bad_state;
    }

    host.mutex.lockUncancelable(host.io);
    defer host.mutex.unlock(host.io);
    host.releaseContext(ctx);
    if(safety) host.live_contexts -= 1;
    return .ok;
}

fn parkEnter(rt: ?*const abi.Runtime) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(ctx.parked.raw or ctx.non_pinned != 0 or ctx.held != 0) return .bad_state;
    }
    ctx.parked.store(true, .seq_cst);
    if(comptime !options.thread_safe or !options.hot_reload) return .ok;
    if(ctx.host.epoch.load(.seq_cst) & 1 != 0) ctx.host.drain();
    return .ok;
}
fn parkLeave(rt: ?*const abi.Runtime) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(!ctx.parked.raw) return .bad_state;
    }
    if(comptime !options.thread_safe or !options.hot_reload) {
        ctx.parked.store(false, .seq_cst);
        return .ok;
    }
    while(true) {
        ctx.parked.store(false, .seq_cst);
        const epoch = ctx.host.epoch.load(.seq_cst);
        if(epoch & 1 == 0 or ctx == ctx.host.main) return .ok;
        ctx.parked.store(true, .seq_cst);
        ctx.host.drain();
        ctx.waitReload(epoch);
    }
}

fn findServer(rt: ?*const abi.Runtime, name: abi.Name, out: ?*abi.ServerId) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    if(safety) {
        if(ctx.parked.raw) return .bad_state;
        if(out == null or !name.isValid()) return .invalid_arg;
    }
    const o = out.?;

    o.* = ctx.host.server_ids.get(name.slice()) orelse .invalid;
    return if(o.*.isValid()) .ok else .not_found;
}
fn findAction(rt: ?*const abi.Runtime, server: abi.ServerId, name: abi.Name, out: ?*abi.ActionId) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    if(safety) {
        if(ctx.parked.raw) return .bad_state;
        if(out == null or !name.isValid() or !ctx.validServer(server)) return .invalid_arg;
    }
    const o = out.?;

    o.* = ctx.getServerCold(server).action_ids.get(name.slice()) orelse .invalid;
    return if(o.*.isValid()) .ok else .not_found;
}

fn serverInfo(rt: ?*const abi.Runtime, server: abi.ServerId, state: ?*?*const abi.Struct, version: ?*abi.Version, flags: ?*abi.ServerFlags, alive: ?*u8) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    if(safety) {
        if(ctx.parked.raw) return .bad_state;
        if(!ctx.validServer(server)) return .invalid_arg;
    }
    const cold = ctx.getServerCold(server);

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
    if(safety) {
        if(ctx.parked.raw) return .bad_state;
        if(!ctx.validAction(action)) return .invalid_arg;
    }
    const cold = ctx.getActionCold(action);

    if(arg) |p| p.* = cold.manifest.arg;
    if(ret) |p| p.* = cold.manifest.ret;
    if(flags) |p| p.* = cold.manifest.flags;
    return .ok;
}

fn serverWrite(rt: ?*const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: ?*?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    if(safety) {
        if(ctx.parked.raw) return .bad_state;
        if(out == null or !ctx.validServer(server)) return .invalid_arg;
    }
    if(!ctx.getServerCold(server).manifest.flags.pinned) return .denied;
    const hot = ctx.getServer(server);
    if(hot.state_hash != state) return .type_mismatch;

    out.?.* = hot.state;
    return .ok;
}
fn serverRead(rt: ?*const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: ?*?*const anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    if(safety) {
        if(ctx.parked.raw) return .bad_state;
        if(out == null or !ctx.validServer(server)) return .invalid_arg;
    }
    if(!ctx.getServerCold(server).manifest.flags.pinned) return .denied;
    const hot = ctx.getServer(server);
    if(hot.state_hash != state) return .type_mismatch;

    out.?.* = hot.state;
    return .ok;
}
fn actionImpl(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, ret_hash: abi.StructHash, out: ?*?abi.ActionFn) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.gateIn();
    defer ctx.gateOut();
    if(safety) {
        if(ctx.parked.raw) return .bad_state;
        if(out == null or !ctx.validAction(action)) return .invalid_arg;
    }
    if(!ctx.getServerCold(action.server).manifest.flags.pinned) return .denied;
    const hot = ctx.getAction(action);
    if(hot.arg_hash != arg_hash or hot.ret_hash != ret_hash) return .type_mismatch;

    out.?.* = hot.func;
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
    if(safety) {
        if(!ctx.validServer(server)) return .invalid_arg;
        if(options.thread_safe and ctx.holds[@intFromEnum(server)] == 0) return .bad_state;
    }
    if(comptime !options.thread_safe) return .ok;
    ctx.leaveServer(server);
    ctx.gateOut();
    return .ok;
}

fn callLifecycle(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    ctx.last_error_len = 0;
    ctx.gateIn();
    defer ctx.gateOut();
    if(safety) {
        if(ctx.parked.raw) return ctx.fail(.bad_state);
        if(!ctx.validAction(action)) return ctx.fail(.invalid_arg);
        if((arg_hash != .none and arg == null) or (ret_hash != .none and ret == null)) return ctx.fail(.invalid_arg);
    }
    const host = ctx.host;
    const hot = ctx.getAction(action);
    const acold = ctx.getActionCold(action);
    const scold = ctx.getServerCold(action.server);
    if(!acold.manifest.flags.lifecycle) return ctx.fail(.denied);
    if(hot.arg_hash != arg_hash or hot.ret_hash != ret_hash) return ctx.fail(.type_mismatch);
    if(acold.manifest.flags.main_thread and ctx != host.main) return ctx.fail(.wrong_thread);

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
    if(safety) {
        if(ctx.parked.raw) return ctx.fail(.bad_state);
        if(!ctx.validAction(action)) return ctx.fail(.invalid_arg);
        if((arg_hash != .none and arg == null) or (ret_hash != .none and ret == null)) return ctx.fail(.invalid_arg);
    }
    const hot = ctx.getAction(action);
    if(hot.arg_hash != arg_hash or hot.ret_hash != ret_hash) return ctx.fail(.type_mismatch);
    if(hot.flags.lifecycle) return ctx.fail(.denied);
    if(hot.flags.main_thread and ctx != ctx.host.main) return ctx.fail(.wrong_thread);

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
    ctx.gateIn();
    defer ctx.gateOut();
    if(safety) {
        if(ctx.parked.raw) return ctx.fail(.bad_state);
        if(args == null or rets == null or !ctx.validAction(action)) return ctx.fail(.invalid_arg);
    }
    const a = args.?;
    const r = rets.?;
    r.* = .empty;
    if(comptime !options.ir) return ctx.fail(.unsupported);
    const hot = ctx.getAction(action);
    const cold = ctx.getActionCold(action);
    if(cold.manifest.flags.lifecycle) return ctx.fail(.denied);
    if(cold.manifest.flags.main_thread and ctx != ctx.host.main) return ctx.fail(.wrong_thread);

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
    if(safety) {
        if(out == null or !validAlign(alignment)) return .invalid_arg;
    }

    out.?.* = ctx.host.gpa.rawAlloc(size, .fromByteUnits(alignment), @returnAddress()) orelse return .out_of_memory;
    return .ok;
}
fn free(rt: ?*const abi.Runtime, ptr: ?*anyopaque, size: u64, alignment: u64) callconv(.c) void {
    const ctx = Context.fromRt(rt) catch return;
    if(safety) {
        if(!validAlign(alignment)) return;
    }
    const p = ptr orelse return;

    ctx.host.gpa.rawFree(@as([*]u8, @ptrCast(p))[0..size], .fromByteUnits(alignment), @returnAddress());
}
fn scratchPush(rt: ?*const abi.Runtime, size: u64, alignment: u64, out: ?*?*anyopaque) callconv(.c) abi.Outcome {
    const ctx = Context.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(out == null or !validAlign(alignment)) return .invalid_arg;
    }

    out.?.* = ctx.push(size, alignment) orelse return .capacity;
    return .ok;
}
fn scratchMark(rt: ?*const abi.Runtime) callconv(.c) u64 {
    const ctx = Context.fromRt(rt) catch return 0;
    return ctx.mark();
}
fn scratchRestore(rt: ?*const abi.Runtime, m: u64) callconv(.c) void {
    const ctx = Context.fromRt(rt) catch return;
    if(safety) {
        if(m > ctx.scratch_cur) return;
    }
    ctx.restore(m);
}

fn setError(rt: ?*const abi.Runtime, message: abi.Name) callconv(.c) void {
    const ctx = Context.fromRt(rt) catch return;
    if(safety) {
        if(!message.isValid()) return;
    }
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
    .park_enter = parkEnter,
    .park_leave = parkLeave,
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
