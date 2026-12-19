const std = @import("std");
const abi = @import("abi.zig");
const errors = @import("errors.zig");
const decls = @import("decls.zig");
const field = @import("field.zig");
const Runtime = @import("Runtime.zig");


// ################################################################################ //
// # ACTIONS                                                                      # //
// ################################################################################ //

pub const ActionOptions = struct {
    main_thread: bool = false,
};

pub fn isAction(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, decls.action);
}

pub fn action(comptime f: anytype, comptime options: ActionOptions) type {
    return Action(f, options, false);
}
pub fn lifecycle(comptime f: anytype, comptime options: ActionOptions) type {
    return Action(f, options, true);
}

// an action of a server written in another language, seen from Zig: its signature, no body.
// `.add = keel.remote(fn (*Counter, Amount) error{Full}!Total, .{})` in a view's keel_actions
pub const RemoteOptions = struct {
    lifecycle: bool = false,
    main_thread: bool = false,
};

pub fn remote(comptime F: type, comptime options: RemoteOptions) type {
    const sig = Signature(F, "keel.remote");
    return struct {
        pub const keel_action = {};
        pub const Server = sig.Server;
        pub const Arg = sig.Arg;
        pub const Ret = sig.Ret;
        pub const ErrorSet = sig.ErrorSet;
        pub const flags: abi.ActionFlags = .{.readonly = sig.readonly, .lifecycle = options.lifecycle, .main_thread = options.main_thread};
    };
}

fn Signature(comptime F: type, comptime what: []const u8) type {
    if(@typeInfo(F) != .@"fn") @compileError(what ++ " expects a function, found `" ++ @typeName(F) ++ "`");
    const info = @typeInfo(F).@"fn";
    if(info.is_generic) @compileError("keel: an action cannot be generic");

    const params = info.param_types;
    if(params.len == 0) @compileError("keel: an action takes `*Server` or `*const Server` first");
    const SelfPtr = params[0].?;
    const self_info = @typeInfo(SelfPtr);
    if(self_info != .pointer or self_info.pointer.size != .one)
        @compileError("keel: an action takes `*Server` or `*const Server` first, found `" ++ @typeName(SelfPtr) ++ "`");

    const has_rt_ = params.len > 1 and params[1].? == Runtime;
    const arg_index_ = if(has_rt_) 2 else 1;
    const ArgT: ?type = if(params.len > arg_index_) params[arg_index_].? else null;
    if(params.len > arg_index_ + 1) @compileError("keel: an action takes at most `self`, a `keel.Runtime` and one argument struct");
    if(ArgT) |A| {
        if(!field.isPlainStruct(A)) @compileError("keel: an action argument must be a plain struct, found `" ++ @typeName(A) ++ "`");
    }

    const R = info.return_type.?;
    const Payload = if(@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else R;
    const RetT: ?type = if(Payload == void) null else Payload;
    if(RetT) |T| {
        if(!field.isPlainStruct(T)) @compileError("keel: an action returns void or a plain struct, found `" ++ @typeName(T) ++ "`");
    }

    return struct {
        pub const Server = self_info.pointer.child;
        pub const Arg = ArgT;
        pub const Ret = RetT;
        pub const ErrorSet: ?type = if(@typeInfo(R) == .error_union) @typeInfo(R).error_union.error_set else null;
        pub const readonly = self_info.pointer.attrs.@"const";
        pub const has_rt = has_rt_;
        pub const arg_index = arg_index_;
    };
}

fn Action(comptime f: anytype, comptime options: ActionOptions, comptime is_lifecycle: bool) type {
    const F = @TypeOf(f);
    const sig = Signature(F, "keel.action");
    const S = sig.Server;
    const has_rt = sig.has_rt;
    const arg_index = sig.arg_index;
    return struct {
        pub const keel_action = {};
        pub const Server = S;
        pub const Arg = sig.Arg;
        pub const Ret = sig.Ret;
        pub const ErrorSet = sig.ErrorSet;
        pub const flags: abi.ActionFlags = .{
            .readonly = sig.readonly,
            .lifecycle = is_lifecycle,
            .main_thread = options.main_thread,
        };

        var empty: S = .{};

        pub fn shim(state: ?*anyopaque, raw: ?*const abi.Runtime, arg: ?*const anyopaque, ret: ?*anyopaque) callconv(.c) abi.Outcome {
            const rt: Runtime = .{.raw = raw.?};
            var args: std.meta.ArgsTuple(F) = undefined;
            args[0] = if(@sizeOf(S) == 0) &empty else @ptrCast(@alignCast(state.?));
            if(has_rt) args[1] = rt;
            if(Arg) |A| args[arg_index] = if(@sizeOf(A) == 0) .{} else @as(*const A, @ptrCast(@alignCast(arg.?))).*;

            const result = @call(.always_inline, f, args);
            const value = if(ErrorSet != null) result catch |e| return errors.fail(S, rt, e) else result;
            if(Ret) |T| {
                if(@sizeOf(T) != 0) @as(*T, @ptrCast(@alignCast(ret.?))).* = value;
            }
            return .ok;
        }
    };
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

const testing = std.testing;

const Sample = struct {
    pub const keel_name = "sample";
    pub const keel_version = abi.Version.init(0, 1, 0);

    n: i64 = 0,

    const Args = struct { v: i64 = 0 };
    const Ret = struct { v: i64 = 0 };

    fn write(s: *Sample, args: Args) Ret {
        s.n = args.v;
        return .{.v = s.n};
    }
    fn read(s: *const Sample, rt: Runtime) void {
        _ = .{s, rt};
    }
    fn find(s: *const Sample, args: Args) error{Missing}!Ret {
        if(args.v != s.n) return error.Missing;
        return .{.v = s.n};
    }
};

test "remote actions carry types only" {
    const W = remote(fn (*Sample, Sample.Args) Sample.Ret, .{});
    try testing.expect(W.Server == Sample and W.Arg.? == Sample.Args and W.Ret.? == Sample.Ret and !W.flags.readonly);
    const F = remote(fn (*const Sample, Sample.Args) error{Missing}!Sample.Ret, .{});
    try testing.expect(F.flags.readonly and F.ErrorSet.? == error{Missing} and !@hasDecl(F, "shim"));
    try testing.expect(remote(fn (*Sample) void, .{.lifecycle = true}).flags.lifecycle);
}

test "action flags and types" {
    const W = action(Sample.write, .{});
    try testing.expect(W.Server == Sample and W.Arg.? == Sample.Args and W.Ret.? == Sample.Ret);
    try testing.expect(!W.flags.readonly and !W.flags.lifecycle);

    const R = lifecycle(Sample.read, .{.main_thread = true});
    try testing.expect(R.Arg == null and R.Ret == null);
    try testing.expect(R.flags.readonly and R.flags.lifecycle and R.flags.main_thread);

    const F = action(Sample.find, .{});
    try testing.expect(F.Ret.? == Sample.Ret and F.ErrorSet.? == error{Missing});
}
