const std = @import("std");
const abi = @import("abi.zig");
const field = @import("field.zig");
const errors = @import("errors.zig");
const servers = @import("server.zig");

const Rt = @This();

raw: *const abi.Runtime,


// ################################################################################ //
// # COMPTIME PATH                                                                # //
// ################################################################################ //

pub fn Sid(comptime S: type) type {
    return struct {
        id: abi.ServerId,
        unguarded: bool,

        pub const Server = S;
    };
}

pub fn Aid(comptime A: type) type {
    return struct {
        id: abi.ActionId,

        pub const Action = A;
    };
}

pub fn Direct(comptime A: type) type {
    return struct {
        func: abi.ActionFn,
        state: ?*anyopaque,

        pub const Action = A;
    };
}

pub fn server(rt: Rt, comptime S: type) abi.Error!Sid(S) {
    var sid: abi.ServerId = .invalid;
    try rt.raw.find_server(rt.raw, .from(servers.Decls(S).name), &sid).check();
    var flags: abi.ServerFlags = .{};
    try rt.raw.server_info(rt.raw, sid, null, null, &flags, null).check();
    return .{.id = sid, .unguarded = flags.pinned and flags.self_sync};
}

pub fn read(rt: Rt, sid: anytype) abi.Error!*const @TypeOf(sid).Server {
    const S = @TypeOf(sid).Server;
    if(comptime !isPinned(S)) @compileError("keel: the state of `" ++ @typeName(S) ++ "` is private, only pinned servers can be read directly");
    var state: ?*const anyopaque = null;
    try rt.raw.server_read(rt.raw, sid.id, field.Describe(S).hash, &state).check();
    return if(@sizeOf(S) == 0) &zero(S).value else @ptrCast(@alignCast(state.?));
}

pub fn write(rt: Rt, sid: anytype) abi.Error!*@TypeOf(sid).Server {
    const S = @TypeOf(sid).Server;
    if(comptime !isPinned(S)) @compileError("keel: the state of `" ++ @typeName(S) ++ "` is private, only pinned servers can be written directly");
    var state: ?*anyopaque = null;
    try rt.raw.server_write(rt.raw, sid.id, field.Describe(S).hash, &state).check();
    return if(@sizeOf(S) == 0) &zero(S).value else @ptrCast(@alignCast(state.?));
}

pub fn action(rt: Rt, sid: anytype, comptime name: anytype) abi.Error!Aid(ActionOf(@TypeOf(sid).Server, name)) {
    const A = ActionOf(@TypeOf(sid).Server, name);
    var aid: abi.ActionId = .invalid;
    try rt.raw.find_action(rt.raw, sid.id, .from(@tagName(name)), &aid).check();

    var arg: ?*const abi.Struct = null;
    var ret: ?*const abi.Struct = null;
    try rt.raw.action_info(rt.raw, aid, &arg, &ret, null).check();
    if(abi.StructHash.of(arg) != argHash(A)) return rt.mismatch(@tagName(name), "arg", A.Arg, arg);
    if(abi.StructHash.of(ret) != retHash(A)) return rt.mismatch(@tagName(name), "ret", A.Ret, ret);
    return .{.id = aid};
}

fn mismatch(rt: Rt, comptime name: []const u8, comptime side: []const u8, comptime Mine: ?type, theirs: ?*const abi.Struct) abi.Error {
    const mine: ?abi.Struct = comptime if(Mine) |T| field.Describe(T).desc else null;
    var buf: [256]u8 = undefined;
    rt.setError(std.fmt.bufPrint(&buf, "{s}: {s} is {s} of {d} bytes in the caller, {s} of {d} bytes in the server", .{
        name, side,
        if(mine) |m| m.name.slice() else "nothing", if(mine) |m| m.size else 0,
        if(theirs) |t| t.name.slice() else "nothing", if(theirs) |t| t.size else 0,
    }) catch name ++ ": " ++ side ++ " does not match the server");
    return error.TypeMismatch;
}

pub fn direct(rt: Rt, aid: anytype) abi.Error!Direct(@TypeOf(aid).Action) {
    const A = @TypeOf(aid).Action;
    if(A.flags.lifecycle) @compileError("keel: a lifecycle action cannot be called directly");
    var func: ?abi.ActionFn = null;
    try rt.raw.action_impl(rt.raw, aid.id, argHash(A), retHash(A), &func).check();
    var state: ?*anyopaque = null;
    try rt.raw.server_write(rt.raw, aid.id.server, field.Describe(A.Server).hash, &state).check();
    return .{.func = func.?, .state = state};
}

pub fn call(rt: Rt, aid: anytype, args: ArgOf(@TypeOf(aid).Action)) CallError(@TypeOf(aid).Action)!RetOf(@TypeOf(aid).Action) {
    const A = @TypeOf(aid).Action;
    if(A.flags.lifecycle) @compileError("keel: this is a lifecycle action, use Runtime.lifecycle");
    if(@TypeOf(aid) == Direct(A)) return invokeDirect(rt, aid, args);
    return invoke(rt, aid, args, rt.raw.call_ptr);
}

pub fn lifecycle(rt: Rt, aid: anytype, args: ArgOf(@TypeOf(aid).Action)) CallError(@TypeOf(aid).Action)!RetOf(@TypeOf(aid).Action) {
    const A = @TypeOf(aid).Action;
    if(!A.flags.lifecycle) @compileError("keel: this is not a lifecycle action, use Runtime.call");
    return invoke(rt, aid, args, rt.raw.call_lifecycle);
}

fn invoke(rt: Rt, aid: anytype, args: ArgOf(@TypeOf(aid).Action), f: abi.CallPtrFn) CallError(@TypeOf(aid).Action)!RetOf(@TypeOf(aid).Action) {
    const A = @TypeOf(aid).Action;
    var ret: RetOf(A) = undefined;
    const arg_ptr: ?*const anyopaque = if(A.Arg != null) &args else null;
    const ret_ptr: ?*anyopaque = if(A.Ret != null) &ret else null;
    try errors.outcomeError(A.Server, CallError(A), f(rt.raw, aid.id, argHash(A), arg_ptr, retHash(A), ret_ptr));
    return ret;
}

fn invokeDirect(rt: Rt, d: anytype, args: ArgOf(@TypeOf(d).Action)) CallError(@TypeOf(d).Action)!RetOf(@TypeOf(d).Action) {
    const A = @TypeOf(d).Action;
    var ret: RetOf(A) = undefined;
    const arg_ptr: ?*const anyopaque = if(A.Arg != null) &args else null;
    const ret_ptr: ?*anyopaque = if(A.Ret != null) &ret else null;
    try errors.outcomeError(A.Server, CallError(A), d.func(d.state, rt.raw, arg_ptr, ret_ptr));
    return ret;
}

fn isPinned(comptime S: type) bool {
    return servers.Decls(S).pinned;
}

pub fn ActionOf(comptime S: type, comptime name: anytype) type {
    const tag = @tagName(name);
    const table = servers.Decls(S).actions;
    if(!@hasField(@TypeOf(table), tag)) @compileError("keel: `" ++ @typeName(S) ++ "` has no action `" ++ tag ++ "`");
    return @field(table, tag);
}

pub fn ArgOf(comptime A: type) type {
    return if(A.Arg) |T| T else struct {};
}
pub fn RetOf(comptime A: type) type {
    return if(A.Ret) |T| T else void;
}
pub fn CallError(comptime A: type) type {
    return if(A.ErrorSet) |E| abi.Error || E else abi.Error;
}

fn argHash(comptime A: type) abi.StructHash {
    return if(A.Arg) |T| field.Describe(T).hash else .none;
}
fn retHash(comptime A: type) abi.StructHash {
    return if(A.Ret) |T| field.Describe(T).hash else .none;
}

fn zero(comptime S: type) type {
    return struct {
        var value: S = .{};
    };
}


// ################################################################################ //
// # DYNAMIC PATH                                                                 # //
// ################################################################################ //

pub const ServerInfo = struct {
    state: ?*const abi.Struct,
    version: abi.Version,
    flags: abi.ServerFlags,
    alive: bool,
};

pub const ActionInfo = struct {
    arg: ?*const abi.Struct,
    ret: ?*const abi.Struct,
    flags: abi.ActionFlags,
};

pub fn findServer(rt: Rt, name: []const u8) abi.Error!abi.ServerId {
    var sid: abi.ServerId = .invalid;
    try rt.raw.find_server(rt.raw, .from(name), &sid).check();
    return sid;
}

pub fn findAction(rt: Rt, sid: abi.ServerId, name: []const u8) abi.Error!abi.ActionId {
    var aid: abi.ActionId = .invalid;
    try rt.raw.find_action(rt.raw, sid, .from(name), &aid).check();
    return aid;
}

pub fn serverInfo(rt: Rt, sid: abi.ServerId) abi.Error!ServerInfo {
    var info: ServerInfo = undefined;
    var alive: u8 = 0;
    try rt.raw.server_info(rt.raw, sid, &info.state, &info.version, &info.flags, &alive).check();
    info.alive = alive != 0;
    return info;
}

pub fn actionInfo(rt: Rt, aid: abi.ActionId) abi.Error!ActionInfo {
    var info: ActionInfo = undefined;
    try rt.raw.action_info(rt.raw, aid, &info.arg, &info.ret, &info.flags).check();
    return info;
}

pub fn callIr(rt: Rt, aid: abi.ActionId, args: []const abi.Arg) abi.Error![]const abi.Arg {
    var rets: abi.ArgList = .empty;
    try rt.raw.call_ir(rt.raw, aid, &.from(args), &rets).check();
    return rets.items();
}


// ################################################################################ //
// # MEMORY                                                                       # //
// ################################################################################ //

pub fn allocator(rt: Rt) std.mem.Allocator {
    return .{.ptr = @constCast(rt.raw), .vtable = &.{
        .alloc = gpaAlloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = gpaFree,
    }};
}

pub fn scratchAllocator(rt: Rt) std.mem.Allocator {
    return .{.ptr = @constCast(rt.raw), .vtable = &.{
        .alloc = scratchAlloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = std.mem.Allocator.noFree,
    }};
}

pub fn push(rt: Rt, size: u64, alignment: u64) abi.Error![]u8 {
    var ptr: ?*anyopaque = null;
    try rt.raw.scratch_push(rt.raw, size, alignment, &ptr).check();
    return @as([*]u8, @ptrCast(ptr.?))[0..size];
}

pub fn mark(rt: Rt) u64 {
    return rt.raw.scratch_mark(rt.raw);
}

pub fn restore(rt: Rt, m: u64) void {
    rt.raw.scratch_restore(rt.raw, m);
}

fn gpaAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const raw: *const abi.Runtime = @ptrCast(@alignCast(ctx));
    var ptr: ?*anyopaque = null;
    if(!raw.alloc(raw, len, alignment.toByteUnits(), &ptr).isOk()) return null;
    return @ptrCast(ptr);
}
fn gpaFree(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, _: usize) void {
    const raw: *const abi.Runtime = @ptrCast(@alignCast(ctx));
    raw.free(raw, memory.ptr, memory.len, alignment.toByteUnits());
}
fn scratchAlloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const raw: *const abi.Runtime = @ptrCast(@alignCast(ctx));
    var ptr: ?*anyopaque = null;
    if(!raw.scratch_push(raw, len, alignment.toByteUnits(), &ptr).isOk()) return null;
    return @ptrCast(ptr);
}


// ################################################################################ //
// # THREADS                                                                      # //
// ################################################################################ //

pub fn threadStart(rt: Rt) abi.Error!void {
    try rt.raw.thread_start(rt.raw).check();
}

pub fn threadExit(rt: Rt) abi.Error!void {
    try rt.raw.thread_exit(rt.raw).check();
}

pub fn safepoint(rt: Rt, min_delay_ns: u64) abi.Error!void {
    try rt.raw.safepoint(rt.raw, min_delay_ns).check();
}

pub fn enterRead(rt: Rt, sid: anytype) abi.Error!void {
    if(unguarded(sid)) return;
    try rt.raw.server_enter_read(rt.raw, serverId(sid)).check();
}

pub fn enterWrite(rt: Rt, sid: anytype) abi.Error!void {
    if(unguarded(sid)) return;
    try rt.raw.server_enter_write(rt.raw, serverId(sid)).check();
}

pub fn leave(rt: Rt, sid: anytype) abi.Error!void {
    if(unguarded(sid)) return;
    try rt.raw.server_leave(rt.raw, serverId(sid)).check();
}

fn serverId(sid: anytype) abi.ServerId {
    return if(@TypeOf(sid) == abi.ServerId) sid else sid.id;
}

fn unguarded(sid: anytype) bool {
    return if(@TypeOf(sid) == abi.ServerId) false else sid.unguarded;
}


// ################################################################################ //
// # ERRORS                                                                       # //
// ################################################################################ //

pub fn lastError(rt: Rt) []const u8 {
    return rt.raw.last_error(rt.raw).slice();
}

pub fn setError(rt: Rt, message: []const u8) void {
    rt.raw.set_error(rt.raw, .from(message));
}
