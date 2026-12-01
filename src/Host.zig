const std = @import("std");
const abi = @import("abi.zig");

const Host = @This();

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
    action_ids: std.StringArrayHashMapUnmanaged(abi.ActionId)
};

servers: std.ArrayList(ServerImpl),
server_ids: std.StringArrayHashMapUnmanaged(abi.ServerId),
actions: std.ArrayList(ActionImpl),


// ################################################################################ //
// # UTILS                                                                        # //
// ################################################################################ //

inline fn validateServerId(host: *Host, server: abi.ServerId) bool {
    return server.isValid() and server < host.servers.capacity;
}
inline fn validateActionId(host: *Host, action: abi.ActionId) bool {
    return action.isValid() and action.server < host.servers.capacity and action.action < host.actions.capacity;
}


// ################################################################################ //
// # RUNTIME TEMPLATE                                                             # //
// ################################################################################ //

fn findServer(rt: *const abi.Runtime, name: abi.Name, out: *abi.ServerId) callconv(.c) abi.Outcome {
    const host: *Host = rt.ctx;
    
    if(out == null)
        return .invalid_arg;
    if(!name.isValid())
        return .invalid_arg;

    out.* = host.server_ids.get(name) orelse .invalid;
    
    return if(out.*.isValid()) .ok else .not_found;
}
fn findAction(rt: *const abi.Runtime, server: abi.ServerId, name: abi.Name, out: *abi.ActionId) callconv(.c) abi.Outcome {
    const host: *Host = rt.ctx;

    if(out == null)
        return .invalid_arg;
    if(!name.isValid())
        return .invalid_arg;
    if(!validateServerId(host, server))
        return .invalid_arg;

    const simpl: *ServerImpl = host.servers.items[server];
    out.* = simpl.action_ids.get(name) orelse .invalid;

    return if(out.*.isValid()) .ok else .not_found;
}

fn serverWrite(rt: *const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: *?*anyopaque) callconv(.c) abi.Outcome {
    const host: *Host = rt.ctx;

    if(out == null)
        return .invalid_arg;
    if(!validateServerId(host, server))
        return .invalid_arg;

    const simpl: *ServerImpl = host.servers.items[server];   
    if(simpl.state_hash != state)
        return .type_mismatch;

    out.* = simpl.state;
    return .ok; 
}
fn serverRead(rt: *const abi.Runtime, server: abi.ServerId, state: abi.StructHash, out: *?*const anyopaque) callconv(.c) abi.Outcome {
    const host: *Host = rt.ctx;

    if(out == null)
        return .invalid_arg;
    if(!validateServerId(host, server))
        return .invalid_arg;

    const simpl: *ServerImpl = host.servers.items[server];   
    if(simpl.state_hash != state)
        return .type_mismatch;

    out.* = simpl.state;
    return .ok; 
}
fn actionImpl(rt: *const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, ret_hash: abi.StructHash, out: *?abi.ActionFn) callconv(.c) abi.Outcome {
    const host: *Host = rt.ctx;

    if(out == null)
        return .invalid_arg;
    if(!validateActionId(host, action))
        return .invalid_arg;
    
    const aimpl: *ActionImpl = host.actions.items[action.action];
    if(aimpl.arg_hash != arg_hash or aimpl.ret_hash != ret_hash)
        return .type_mismatch;

    out.* = aimpl.manifest.func;
    return .ok;
}

fn callPtr(rt: *const abi.Runtime, action: abi.ActionId, arg_hash: abi.StructHash, arg: ?*const anyopaque, ret_hash: abi.StructHash, ret: ?*anyopaque) callconv(.c) abi.Outcome {
    const host: *Host = rt.ctx;

    if(!validateActionId(host, action))
        return .invalid_arg;
    
    const simpl: *ServerImpl = host.servers.items[action.server];   
    const aimpl: *ActionImpl = host.actions.items[action.action];

    if(aimpl.manifest.arg != null and arg == null or aimpl.arg_hash == arg_hash)
        return .type_mismatch;
    if(aimpl.manifest.ret != null and ret == null or aimpl.ret_hash == ret_hash)
        return .type_mismatch;
    
    const mark = rt.scratch_mark();
    const outcome = aimpl.manifest.func(simpl.state, rt, arg, ret);
    rt.scratch_restore(mark);

    return outcome;
}
fn callIr(rt: *const abi.Runtime, action: abi.ActionId, args: *const abi.ArgList, rets: *abi.ArgList) callconv(.c) abi.Outcome {
    const host: *Host = rt.ctx;

    if(!validateActionId(host, action))
        return .invalid_arg;
    
    const simpl: *ServerImpl = host.servers.items[action.server];   
    const aimpl: *ActionImpl = host.actions.items[action.action];

    if(aimpl.manifest.arg == null and (args != null or args.args.len == 0))
        return .type_mismatch;
    if(rets == null)
        return .type_mismatch;

    // probably do not work
    var rets_list: ?abi.ArgList = null;
    if(aimpl.ret_hash != 0) {
        var rets_array: *anyopaque = null;
        if(!rt.scratch_push(aimpl.manifest.ret.?.fields.len * @sizeOf(abi.Arg), @alignOf(abi.Arg), &rets_array).isOk())
            return .out_of_memory;
        rets_list = .{.len = aimpl.manifest.ret.?.fields.len, .ptr = rets_array};
    }
    
    const mark = rt.scratch_mark();
    const outcome = aimpl.manifest.func(simpl.state, rt, arg, ret);
    rt.scratch_restore(mark);

    return outcome;
}

const template : abi.Runtime = .{
    .abi = .abi,
    .ctx = null,
    .find_server = findServer,
    .find_action = findAction,
    .server_write = serverWrite,
    .server_read = serverRead,
    .action_impl = actionImpl,

};
