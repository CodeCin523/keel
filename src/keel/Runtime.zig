const std = @import("std");
const abi = @import("abi.zig");

const Rt = @This();

raw: *const abi.Runtime,




// ################################################################################ //
// # "DYNAMIC" PATH                                                               # //
// ################################################################################ //

pub fn findServerDyn(rt: *Rt, name : []u8) ?abi.ServerId {
    var sid: abi.ServerId = .invalid;
    if(!rt.raw.find_server(.from(name), &sid).isOk())
        return null;
    return sid;
}
pub fn findActionDyn(rt: *Rt, sid: abi.ServerId, name : []u8) ?abi.ActionId {
    var aid: abi.ActionId = .invalid;
    if(!rt.raw.find_action(sid, .from(name), &aid).isOk())
        return null;
    return aid;
}

pub fn callIrDyn(rt: *Rt, aid : abi.ActionId) void {
    _ = .{rt, aid};
}