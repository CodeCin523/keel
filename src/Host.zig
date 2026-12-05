const std = @import("std");
const abi = @import("abi.zig");
const ir = @import("ir.zig");

const Host = @This();

const safety = std.debug.runtime_safety;

const ActionImpl = struct {
    manifest: abi.ActionManifest,
    arg_hash: abi.StructHash,
    arg_size: u64,
    arg_align: u64,
    ret_hash: abi.StructHash,
    ret_size: u64,
    ret_align: u64,
};
const ServerImpl = struct {
    manifest: abi.ServerManifest,
    state: *anyopaque,
    state_hash: abi.StructHash,
    action_ids: std.StringArrayHashMapUnmanaged(abi.ActionId),
};

servers: std.ArrayList(ServerImpl),
server_ids: std.StringArrayHashMapUnmanaged(abi.ServerId),
actions: std.ArrayList(ActionImpl),


// ################################################################################ //
// # UTILS                                                                        # //
// ################################################################################ //

inline fn fromRt(rt: *const abi.Runtime) *Host {
    return @ptrCast(@alignCast(rt.ctx.?));
}

inline fn getServer(host: *Host, server: abi.ServerId) ?*ServerImpl {
    const i = @intFromEnum(server);
    if(safety and i >= host.servers.items.len) return null;
    return &host.servers.items[i];
}
inline fn getAction(host: *Host, action: abi.ActionId) ?*ActionImpl {
    if(safety and @intFromEnum(action.server) >= host.servers.items.len) return null;
    const i = @intFromEnum(action.action);
    if(safety and i >= host.actions.items.len) return null;
    return &host.actions.items[i];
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
    const simpl = host.getServer(server) orelse return .invalid_arg;

    out.* = simpl.action_ids.get(name.slice()) orelse .invalid;
    return if(out.*.isValid()) .ok else .not_found;
}

fn serverWrite(rt: *const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: *?*anyopaque) callconv(.c) abi.Outcome {
    const simpl = fromRt(rt).getServer(server) orelse return .invalid_arg;
    if(simpl.state_hash != state) return .type_mismatch;

    out.* = simpl.state;
    return .ok;
}
fn serverRead(rt: *const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: *?*const anyopaque) callconv(.c) abi.Outcome {
    const simpl = fromRt(rt).getServer(server) orelse return .invalid_arg;
    if(simpl.state_hash != state) return .type_mismatch;

    out.* = simpl.state;
    return .ok;
}
fn actionImpl(rt: *const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, ret_hash: abi.StructHash, out: *?abi.ActionFn) callconv(.c) abi.Outcome {
    const host = fromRt(rt);
    const simpl = host.getServer(action.server) orelse return .invalid_arg;
    const aimpl = host.getAction(action) orelse return .invalid_arg;
    if(!simpl.manifest.flags.pinned) return .unsupported;
    if(aimpl.arg_hash != arg_hash or aimpl.ret_hash != ret_hash) return .type_mismatch;

    out.* = aimpl.manifest.func;
    return .ok;
}

fn callPtr(rt: *const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const host = fromRt(rt);
    const simpl = host.getServer(action.server) orelse return .invalid_arg;
    const aimpl = host.getAction(action) orelse return .invalid_arg;
    if(aimpl.arg_hash != arg_hash or aimpl.ret_hash != ret_hash) return .type_mismatch;
    if(safety and aimpl.manifest.arg != null and arg == null) return .invalid_arg;
    if(safety and aimpl.manifest.ret != null and ret == null) return .invalid_arg;

    const mark = rt.scratch_mark(rt);
    defer rt.scratch_restore(rt, mark);
    return aimpl.manifest.func.?(simpl.state, rt, arg, ret);
}
fn callIr(rt: *const abi.Runtime, action: abi.ActionId, args: *const abi.ArgList, rets: *abi.ArgList) callconv(.c) abi.Outcome {
    const host = fromRt(rt);
    rets.* = .empty;
    const simpl = host.getServer(action.server) orelse return .invalid_arg;
    const aimpl = host.getAction(action) orelse return .invalid_arg;

    var ret: ?*anyopaque = null;
    if(aimpl.manifest.ret) |t| {
        const outcome = rt.scratch_push(rt, t.size, t.alignment, &ret);
        if(!outcome.isOk()) return outcome;
    }
    const mark = rt.scratch_mark(rt);

    var arg: ?*anyopaque = null;
    if(aimpl.manifest.arg) |t| {
        const outcome = rt.scratch_push(rt, t.size, t.alignment, &arg);
        if(!outcome.isOk()) return outcome;
        const bytes = @as([*]u8, @ptrCast(arg.?))[0..t.size];
        if(aimpl.manifest.arg_default) |d| @memcpy(bytes, @as([*]const u8, @ptrCast(d))) else @memset(bytes, 0);
        ir.decode(t, args.*, bytes) catch |e| {
            rt.scratch_restore(rt, mark);
            return .fromError(e);
        };
    } else if(args.len != 0) return .not_found;

    const outcome = aimpl.manifest.func.?(simpl.state, rt, arg, ret);
    rt.scratch_restore(rt, mark);
    if(!outcome.isOk()) return outcome;

    if(aimpl.manifest.ret) |t| {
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
