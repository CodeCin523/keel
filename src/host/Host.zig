const std = @import("std");
const abi = @import("keel").abi;
const ir = @import("ir.zig");

const Host = @This();

const safety = std.debug.runtime_safety;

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
};

actions: []ActionHot,
servers: []ServerHot,
action_count: u16,
server_count: u16,

action_cold: std.ArrayList(ActionCold),
server_cold: std.ArrayList(ServerCold),
server_ids: std.StringArrayHashMapUnmanaged(abi.ServerId),


// ################################################################################ //
// # UTILS                                                                        # //
// ################################################################################ //

inline fn fromRt(rt: *const abi.Runtime) *Host {
    return @ptrCast(@alignCast(rt.ctx.?));
}

inline fn getServer(host: *Host, server: abi.ServerId) ?*ServerHot {
    const i = @intFromEnum(server);
    if(safety and i >= host.server_count) return null;
    return &host.servers[i];
}
inline fn getAction(host: *Host, action: abi.ActionId) ?*ActionHot {
    if(safety and @intFromEnum(action.server) >= host.server_count) return null;
    const i = @intFromEnum(action.action);
    if(safety and i >= host.action_count) return null;
    return &host.actions[i];
}

inline fn getServerCold(host: *Host, server: abi.ServerId) ?*ServerCold {
    const i = @intFromEnum(server);
    if(safety and i >= host.server_cold.items.len) return null;
    return &host.server_cold.items[i];
}
inline fn getActionCold(host: *Host, action: abi.ActionId) ?*ActionCold {
    if(safety and @intFromEnum(action.server) >= host.server_cold.items.len) return null;
    const i = @intFromEnum(action.action);
    if(safety and i >= host.action_cold.items.len) return null;
    return &host.action_cold.items[i];
}

fn scratchAllocator(rt: *const abi.Runtime) std.mem.Allocator {
    return .{.ptr = @constCast(rt), .vtable = &.{
        .alloc = scratchAlloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = std.mem.Allocator.noFree,
    }};
}
fn scratchAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const rt: *const abi.Runtime = @ptrCast(@alignCast(ctx));
    var ptr: ?*anyopaque = null;
    if(!rt.scratch_push(rt, len, alignment.toByteUnits(), &ptr).isOk()) return null;
    return @ptrCast(ptr);
}


// ################################################################################ //
// # RUNTIME TEMPLATE                                                             # //
// ################################################################################ //

fn findServer(rt: *const abi.Runtime, name: abi.Name, out: *abi.ServerId) callconv(.c) abi.Outcome {
    const host = fromRt(rt);
    if(safety and !name.isValid()) return .invalid_arg;

    out.* = host.server_ids.get(name.slice()) orelse .invalid;
    return if(out.*.isValid()) .ok else .not_found;
}
fn findAction(rt: *const abi.Runtime, server: abi.ServerId, name: abi.Name, out: *abi.ActionId) callconv(.c) abi.Outcome {
    const host = fromRt(rt);
    if(safety and !name.isValid()) return .invalid_arg;
    const cold = host.getServerCold(server) orelse return .invalid_arg;

    out.* = cold.action_ids.get(name.slice()) orelse .invalid;
    return if(out.*.isValid()) .ok else .not_found;
}

fn serverWrite(rt: *const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: *?*anyopaque) callconv(.c) abi.Outcome {
    const hot = fromRt(rt).getServer(server) orelse return .invalid_arg;
    if(hot.state_hash != state) return .type_mismatch;

    out.* = hot.state;
    return .ok;
}
fn serverRead(rt: *const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: *?*const anyopaque) callconv(.c) abi.Outcome {
    const hot = fromRt(rt).getServer(server) orelse return .invalid_arg;
    if(hot.state_hash != state) return .type_mismatch;

    out.* = hot.state;
    return .ok;
}
fn actionImpl(rt: *const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, ret_hash: abi.StructHash, out: *?abi.ActionFn) callconv(.c) abi.Outcome {
    const host = fromRt(rt);
    const scold = host.getServerCold(action.server) orelse return .invalid_arg;
    const ahot = host.getAction(action) orelse return .invalid_arg;
    if(!scold.manifest.flags.pinned) return .unsupported;
    if(ahot.arg_hash != arg_hash or ahot.ret_hash != ret_hash) return .type_mismatch;

    out.* = ahot.func;
    return .ok;
}

fn callPtr(rt: *const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const host = fromRt(rt);
    const hot = host.getAction(action) orelse return .invalid_arg;
    if(hot.arg_hash != arg_hash or hot.ret_hash != ret_hash) return .type_mismatch;
    if(safety and arg_hash != .none and arg == null) return .invalid_arg;
    if(safety and ret_hash != .none and ret == null) return .invalid_arg;

    const mark = rt.scratch_mark(rt);
    defer rt.scratch_restore(rt, mark);
    return hot.func(host.servers[@intFromEnum(action.server)].state, rt, arg, ret);
}
fn callIr(rt: *const abi.Runtime, action: abi.ActionId, args: *const abi.ArgList, rets: *abi.ArgList) callconv(.c) abi.Outcome {
    const host = fromRt(rt);
    rets.* = .empty;
    const hot = host.getAction(action) orelse return .invalid_arg;
    const cold = host.getActionCold(action) orelse return .invalid_arg;

    var ret: ?*anyopaque = null;
    if(cold.manifest.ret) |t| {
        const outcome = rt.scratch_push(rt, t.size, t.alignment, &ret);
        if(!outcome.isOk()) return outcome;
    }
    const mark = rt.scratch_mark(rt);

    var arg: ?*anyopaque = null;
    if(cold.manifest.arg) |t| {
        const outcome = rt.scratch_push(rt, t.size, t.alignment, &arg);
        if(!outcome.isOk()) return outcome;
        const bytes = @as([*]u8, @ptrCast(arg.?))[0..t.size];
        if(cold.manifest.arg_default) |d| @memcpy(bytes, @as([*]const u8, @ptrCast(d))) else @memset(bytes, 0);
        ir.decode(t, args.*, bytes) catch |e| {
            rt.scratch_restore(rt, mark);
            return .fromError(e);
        };
    } else if(args.len != 0) return .not_found;

    const outcome = hot.func(host.servers[@intFromEnum(action.server)].state, rt, arg, ret);
    rt.scratch_restore(rt, mark);
    if(!outcome.isOk()) return outcome;

    if(cold.manifest.ret) |t| {
        rets.* = ir.encode(t, @as([*]const u8, @ptrCast(ret.?))[0..t.size], scratchAllocator(rt)) catch |e| {
            rt.scratch_restore(rt, mark);
            return .fromError(e);
        };
    }
    return .ok;
}

const template : abi.Runtime = .{
    .abi = .abi,
    .ctx = null,
    .find_server = findServer,
    .find_action = findAction,
    .server_write = serverWrite,
    .server_read = serverRead,
    .action_impl = actionImpl,
    .call_ptr = callPtr,
    .call_ir = callIr,

};
