const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const ir = @import("ir.zig");
const Host = @import("Host.zig");
const Thread = @import("Thread.zig");

const safety = std.debug.runtime_safety;
const options = Host.build_options;
const validAlign = Thread.validAlign;


// ################################################################################ //
// # LIMITED RUNTIME                                                              # //
// ################################################################################ //

fn findServer(rt: ?*const abi.Runtime, name: abi.Name, out: ?*abi.ServerId) callconv(.c) abi.Outcome {
    const host = Host.fromRt(rt) catch |e| return .fromError(e);
    const locked = host.readTables();
    defer host.doneTables(locked);
    if(safety) {
        if(out == null or !name.isValid()) return .invalid_arg;
    }
    const o = out.?;

    o.* = host.server_ids.get(name.slice()) orelse .invalid;
    return if(o.*.isValid()) .ok else .not_found;
}
fn findAction(rt: ?*const abi.Runtime, server: abi.ServerId, name: abi.Name, out: ?*abi.ActionId) callconv(.c) abi.Outcome {
    const host = Host.fromRt(rt) catch |e| return .fromError(e);
    const locked = host.readTables();
    defer host.doneTables(locked);
    if(safety) {
        if(out == null or !name.isValid() or !host.validServer(server)) return .invalid_arg;
    }
    const o = out.?;

    o.* = host.getServerCold(server).action_ids.get(name.slice()) orelse .invalid;
    return if(o.*.isValid()) .ok else .not_found;
}

fn serverInfo(rt: ?*const abi.Runtime, server: abi.ServerId, state: ?*?*const abi.Struct, version: ?*abi.Version, flags: ?*abi.ServerFlags, alive: ?*u8) callconv(.c) abi.Outcome {
    const host = Host.fromRt(rt) catch |e| return .fromError(e);
    const locked = host.readTables();
    defer host.doneTables(locked);
    if(safety) {
        if(!host.validServer(server)) return .invalid_arg;
    }
    const cold = host.getServerCold(server);

    if(state) |p| p.* = cold.manifest.state;
    if(version) |p| p.* = cold.manifest.version;
    if(flags) |p| p.* = cold.manifest.flags;
    if(alive) |p| p.* = @intFromBool(host.isAlive(server));
    return .ok;
}
fn actionInfo(rt: ?*const abi.Runtime, action: abi.ActionId, arg: ?*?*const abi.Struct, ret: ?*?*const abi.Struct, flags: ?*abi.ActionFlags) callconv(.c) abi.Outcome {
    const host = Host.fromRt(rt) catch |e| return .fromError(e);
    const locked = host.readTables();
    defer host.doneTables(locked);
    if(safety) {
        if(!host.validAction(action)) return .invalid_arg;
    }
    const cold = host.getActionCold(action);

    if(arg) |p| p.* = cold.manifest.arg;
    if(ret) |p| p.* = cold.manifest.ret;
    if(flags) |p| p.* = cold.manifest.flags;
    return .ok;
}

fn alloc(rt: ?*const abi.Runtime, size: u64, alignment: u64, out: ?*?*anyopaque) callconv(.c) abi.Outcome {
    const host = Host.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(out == null or !validAlign(alignment)) return .invalid_arg;
    }

    if(size == 0) {
        out.?.* = null;
        return .ok;
    }
    out.?.* = host.gpa.rawAlloc(size, .fromByteUnits(alignment), @returnAddress()) orelse return .out_of_memory;
    return .ok;
}
fn free(rt: ?*const abi.Runtime, ptr: ?*anyopaque, size: u64, alignment: u64) callconv(.c) void {
    const host = Host.fromRt(rt) catch return;
    if(safety) {
        if(!validAlign(alignment)) return;
    }
    const p = ptr orelse return;
    if(size == 0) return;

    host.gpa.rawFree(@as([*]u8, @ptrCast(p))[0..size], .fromByteUnits(alignment), @returnAddress());
}

fn setError(rt: ?*const abi.Runtime, message: abi.Name) callconv(.c) void {
    _ = Host.fromRt(rt) catch return;
    if(safety) {
        if(!message.isValid()) return;
    }
    Thread.setError(message.slice());
}
fn lastError(rt: ?*const abi.Runtime) callconv(.c) abi.Name {
    _ = Host.fromRt(rt) catch return .empty;
    return .from(Thread.lastError());
}


// ################################################################################ //
// # THREADS                                                                      # //
// ################################################################################ //

fn threadStart(rt: ?*const abi.Runtime) callconv(.c) abi.Outcome {
    const host = Host.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(Thread.local.current != null or Thread.local.patching) return .bad_state;
    }
    if(comptime !options.multi_threaded) return .unsupported;

    _ = host.startThread() catch |e| return .fromError(e);
    return .ok;
}
fn threadExit(rt: ?*const abi.Runtime) callconv(.c) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(t == t.host.main) return .bad_state;
        if(!std.mem.allEqual(u16, t.holds, 0)) return .bad_state;
    }

    t.host.exitThread(t);
    return .ok;
}

fn safepoint(rt: ?*const abi.Runtime, min_delay_ns: u64) callconv(.c) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(t.non_pinned != 0 or t.locks != 0) return .bad_state;
    }
    const host = t.host;
    const delay: std.Io.Duration = .fromNanoseconds(min_delay_ns);

    if(comptime !options.multi_threaded or !options.hot_reload) {
        if(min_delay_ns != 0) host.io.sleep(delay, .awake) catch {};
        return .ok;
    }
    t.parked.store(true, .seq_cst);
    if(host.epoch.load(.seq_cst) & 1 != 0) host.drain();
    if(min_delay_ns != 0) host.io.sleep(delay, .awake) catch {};
    t.unpark();
    return .ok;
}


// ################################################################################ //
// # REFUSALS                                                                     # //
// ################################################################################ //

fn failWith(what: abi.Name, outcome: abi.Outcome) abi.Outcome {
    if(std.enums.tagName(abi.Outcome, outcome)) |why| Thread.setErrorPair(what.slice(), why) else Thread.setError(what.slice());
    return outcome;
}

// A caller knows its own types and not the server's, so a mismatch reports the half it cannot see.
fn failLayout(subject: []const u8, side: []const u8, mine: ?*const abi.Struct) abi.Outcome {
    var buf: [256]u8 = undefined;
    Thread.setError(std.fmt.bufPrint(&buf, "{s}: {s} is {s} of {d} bytes in the server", .{
        subject, side,
        if(mine) |s| s.name.slice() else "nothing",
        if(mine) |s| s.size else 0,
    }) catch subject);
    return .type_mismatch;
}

fn failAction(host: *Host, action: abi.ActionId, side: []const u8, mine: ?*const abi.Struct) abi.Outcome {
    var buf: [128]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}.{s}", .{
        host.getServerCold(action.server).manifest.name.slice(),
        host.getActionCold(action).manifest.name.slice(),
    }) catch host.getActionCold(action).manifest.name.slice();
    return failLayout(path, side, mine);
}


// ################################################################################ //
// # SERVERS                                                                      # //
// ################################################################################ //

fn serverWrite(rt: ?*const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: ?*?*anyopaque) callconv(.c) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(out == null or !t.host.validServer(server)) return .invalid_arg;
    }
    const cold = t.host.getServerCold(server);
    if(!cold.manifest.flags.pinned) return failWith(cold.manifest.name, .denied);
    if(!t.host.reachable(t, server)) return failWith(cold.manifest.name, .not_alive);
    const hot = t.host.getServer(server);
    if(hot.state_hash != state) return failLayout(cold.manifest.name.slice(), "the state", cold.manifest.state);

    out.?.* = hot.state;
    return .ok;
}
fn serverRead(rt: ?*const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: ?*?*const anyopaque) callconv(.c) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(out == null or !t.host.validServer(server)) return .invalid_arg;
    }
    const cold = t.host.getServerCold(server);
    if(!cold.manifest.flags.pinned) return failWith(cold.manifest.name, .denied);
    if(!t.host.reachable(t, server)) return failWith(cold.manifest.name, .not_alive);
    const hot = t.host.getServer(server);
    if(hot.state_hash != state) return failLayout(cold.manifest.name.slice(), "the state", cold.manifest.state);

    out.?.* = hot.state;
    return .ok;
}
fn actionImpl(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, ret_hash: abi.StructHash, out: ?*?abi.ActionFn) callconv(.c) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(out == null or !t.host.validAction(action)) return .invalid_arg;
    }
    const hot = t.host.getAction(action);
    const scold = t.host.getServerCold(hot.server);
    const acold = t.host.getActionCold(action);
    if(!scold.manifest.flags.pinned) return failWith(scold.manifest.name, .denied);
    if(!t.host.reachable(t, hot.server)) return failWith(scold.manifest.name, .not_alive);
    if(hot.arg_hash != arg_hash) return failAction(t.host, action, "arg", acold.manifest.arg);
    if(hot.ret_hash != ret_hash) return failAction(t.host, action, "ret", acold.manifest.ret);

    out.?.* = hot.func;
    return .ok;
}

fn serverEnterRead(rt: ?*const abi.Runtime, server: abi.ServerId) callconv(.c) abi.Outcome {
    return enter(rt, server, false);
}
fn serverEnterWrite(rt: ?*const abi.Runtime, server: abi.ServerId) callconv(.c) abi.Outcome {
    return enter(rt, server, true);
}
fn enter(rt: ?*const abi.Runtime, server: abi.ServerId, write: bool) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(!t.host.validServer(server)) return .invalid_arg;
    }
    const name = t.host.getServerCold(server).manifest.name;
    if(!t.host.reachable(t, server)) return failWith(name, .not_alive);
    return switch(t.enterServer(server, write)) {
        .ok, .reloaded => .ok,
        .denied => failWith(name, .denied),
        .capacity => failWith(name, .capacity),
    };
}
fn serverLeave(rt: ?*const abi.Runtime, server: abi.ServerId) callconv(.c) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(!t.host.validServer(server)) return .invalid_arg;
        if(t.holds[@intFromEnum(server)] == 0) return .bad_state;
    }
    t.leaveServer(server);
    return .ok;
}


// ################################################################################ //
// # CALLS                                                                        # //
// ################################################################################ //

fn callLifecycle(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    Thread.clearError();
    const host = t.host;
    if(safety) {
        if(!host.validAction(action)) return Thread.fail(.invalid_arg);
        if((arg_hash != .none and arg == null) or (ret_hash != .none and ret == null)) return Thread.fail(.invalid_arg);
    }
    const hot = host.getAction(action);
    while(true) {
        const acold = host.getActionCold(action);
        const scold = host.getServerCold(action.server);
        if(!acold.manifest.flags.lifecycle) return failWith(acold.manifest.name, .denied);
        if(hot.arg_hash != arg_hash) return failAction(host, action, "arg", acold.manifest.arg);
        if(hot.ret_hash != ret_hash) return failAction(host, action, "ret", acold.manifest.ret);
        if(acold.manifest.flags.main_thread and t != host.main) return failWith(acold.manifest.name, .wrong_thread);

        for (scold.manifest.dependencies.items()) |dep| {
            const sid = host.server_ids.get(dep.name.slice()) orelse {
                Thread.setError(dep.name.slice());
                return .not_found;
            };
            const dcold = &host.server_cold.items[@intFromEnum(sid)];
            if(!dcold.manifest.version.satisfies(dep.want)) {
                Thread.setError(dep.name.slice());
                return .version;
            }
            if(!host.isAlive(sid)) {
                Thread.setError(dep.name.slice());
                return .not_alive;
            }
        }

        switch(t.enterServer(action.server, true)) {
            .ok => break,
            .reloaded => t.leaveServer(action.server),
            .denied => return failWith(scold.manifest.name, .denied),
            .capacity => return failWith(scold.manifest.name, .capacity),
        }
    }
    const initializer = &host.guards[@intFromEnum(action.server)].initializer;
    const outer = initializer.swap(t, .monotonic);
    const mark = t.mark();
    const outcome = hot.func(host.servers[@intFromEnum(action.server)].state, rt, arg, ret);
    t.restore(mark);
    initializer.store(outer, .monotonic);
    t.leaveServer(action.server);
    if(!outcome.isOk()) return Thread.fail(outcome);
    host.markAlive(action.server);
    return .ok;
}
fn callPtr(rt: ?*const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    Thread.clearError();
    const host = t.host;
    if(safety) {
        if(!host.validAction(action)) return Thread.fail(.invalid_arg);
        if((arg_hash != .none and arg == null) or (ret_hash != .none and ret == null)) return Thread.fail(.invalid_arg);
    }
    const hot = host.getAction(action);
    while(true) {
        const acold = host.getActionCold(action);
        const scold = host.getServerCold(action.server);
        if(hot.arg_hash != arg_hash) return failAction(host, action, "arg", acold.manifest.arg);
        if(hot.ret_hash != ret_hash) return failAction(host, action, "ret", acold.manifest.ret);
        if(hot.flags.lifecycle) return failWith(acold.manifest.name, .denied);
        if(hot.flags.main_thread and t != host.main) return failWith(acold.manifest.name, .wrong_thread);
        if(!host.reachable(t, action.server)) return failWith(scold.manifest.name, .not_alive);

        switch(t.enterServer(action.server, !hot.flags.readonly)) {
            .ok => break,
            .reloaded => t.leaveServer(action.server),
            .denied => return failWith(scold.manifest.name, .denied),
            .capacity => return failWith(scold.manifest.name, .capacity),
        }
    }
    const mark = t.mark();
    const outcome = hot.func(host.servers[@intFromEnum(action.server)].state, rt, arg, ret);
    t.restore(mark);
    t.leaveServer(action.server);
    return if(outcome.isOk()) .ok else Thread.fail(outcome);
}
fn callIr(rt: ?*const abi.Runtime, action: abi.ActionId, args: ?*const abi.ArgList, rets: ?*abi.ArgList) callconv(.c) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    Thread.clearError();
    const host = t.host;
    if(safety) {
        if(args == null or rets == null or !host.validAction(action)) return Thread.fail(.invalid_arg);
    }
    const a = args.?;
    const r = rets.?;
    r.* = .empty;
    if(comptime !options.ir) return Thread.fail(.unsupported);
    const hot = host.getAction(action);
    const top = t.mark();
    var ret: ?[*]u8 = null;
    var ret_layout: ?*const abi.Struct = null;
    var arg: ?[*]u8 = null;
    var mark: u64 = top;
    while(true) {
        const cold = host.getActionCold(action);
        const server = host.getServerCold(action.server).manifest.name;
        if(cold.manifest.flags.lifecycle) return failWith(cold.manifest.name, .denied);
        if(cold.manifest.flags.main_thread and t != host.main) return failWith(cold.manifest.name, .wrong_thread);
        if(!host.reachable(t, action.server)) return failWith(server, .not_alive);

        ret = null;
        ret_layout = cold.manifest.ret;
        if(ret_layout) |s| ret = t.push(s.size, s.alignment) orelse return Thread.fail(.capacity);
        mark = t.mark();

        arg = null;
        if(cold.manifest.arg) |s| {
            arg = t.push(s.size, s.alignment) orelse {
                t.restore(top);
                return Thread.fail(.capacity);
            };
            const bytes = arg.?[0..s.size];
            if(cold.manifest.arg_default) |d| @memcpy(bytes, @as([*]const u8, @ptrCast(d))) else @memset(bytes, 0);
            ir.decode(s, a.*, bytes) catch |e| {
                t.restore(top);
                return Thread.fail(.fromError(e));
            };
        } else if(a.len != 0) {
            t.restore(top);
            return Thread.fail(.not_found);
        }

        switch(t.enterServer(action.server, !hot.flags.readonly)) {
            .ok => break,
            .reloaded => t.leaveServer(action.server),
            .denied => {
                t.restore(top);
                return failWith(server, .denied);
            },
            .capacity => {
                t.restore(top);
                return failWith(server, .capacity);
            },
        }
        t.restore(top);
    }
    const outcome = hot.func(host.servers[@intFromEnum(action.server)].state, rt, @ptrCast(arg), @ptrCast(ret));
    t.leaveServer(action.server);
    t.restore(mark);
    if(!outcome.isOk()) {
        t.restore(top);
        return Thread.fail(outcome);
    }

    if(ret_layout) |s| {
        r.* = ir.encode(s, ret.?[0..s.size], t.scratchAllocator()) catch |e| {
            t.restore(top);
            return Thread.fail(.fromError(e));
        };
    }
    return .ok;
}


// ################################################################################ //
// # SCRATCH                                                                      # //
// ################################################################################ //

fn scratchPush(rt: ?*const abi.Runtime, size: u64, alignment: u64, out: ?*?*anyopaque) callconv(.c) abi.Outcome {
    const t = Thread.fromRt(rt) catch |e| return .fromError(e);
    if(safety) {
        if(out == null or !validAlign(alignment)) return .invalid_arg;
    }

    out.?.* = t.push(size, alignment) orelse return .capacity;
    return .ok;
}
fn scratchMark(rt: ?*const abi.Runtime) callconv(.c) u64 {
    const t = Thread.fromRt(rt) catch return 0;
    return t.mark();
}
fn scratchRestore(rt: ?*const abi.Runtime, m: u64) callconv(.c) void {
    const t = Thread.fromRt(rt) catch return;
    if(safety) {
        if(m > t.scratch_cur) return;
    }
    t.restore(m);
}

pub const template: abi.Runtime = .{
    .abi = .abi,
    .host = null,
    .find_server = findServer,
    .find_action = findAction,
    .server_info = serverInfo,
    .action_info = actionInfo,
    .alloc = alloc,
    .free = free,
    .set_error = setError,
    .last_error = lastError,
    .thread_start = threadStart,
    .thread_exit = threadExit,
    .safepoint = safepoint,
    .server_write = serverWrite,
    .server_read = serverRead,
    .action_impl = actionImpl,
    .server_enter_read = serverEnterRead,
    .server_enter_write = serverEnterWrite,
    .server_leave = serverLeave,
    .call_lifecycle = callLifecycle,
    .call_ptr = callPtr,
    .call_ir = callIr,
    .scratch_push = scratchPush,
    .scratch_mark = scratchMark,
    .scratch_restore = scratchRestore,
};
