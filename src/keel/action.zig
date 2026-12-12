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

fn Action(comptime f: anytype, comptime options: ActionOptions, comptime is_lifecycle: bool) type {
    const F = @TypeOf(f);
    if(@typeInfo(F) != .@"fn") @compileError("keel.action expects a function, found `" ++ @typeName(F) ++ "`");
    const info = @typeInfo(F).@"fn";
    if(info.is_generic) @compileError("keel: an action cannot be generic");

    const params = info.param_types;
    if(params.len == 0) @compileError("keel: an action takes `*Server` or `*const Server` first");
    const SelfPtr = params[0].?;
    const self_info = @typeInfo(SelfPtr);
    if(self_info != .pointer or self_info.pointer.size != .one)
        @compileError("keel: an action takes `*Server` or `*const Server` first, found `" ++ @typeName(SelfPtr) ++ "`");

    const has_rt = params.len > 1 and params[1].? == Runtime;
    const arg_index = if(has_rt) 2 else 1;
    const ArgT: ?type = if(params.len > arg_index) params[arg_index].? else null;
    if(params.len > arg_index + 1) @compileError("keel: an action takes at most `self`, a `keel.Runtime` and one argument struct");
    if(ArgT) |A| {
        if(!field.isPlainStruct(A)) @compileError("keel: an action argument must be a plain struct, found `" ++ @typeName(A) ++ "`");
    }

    const R = info.return_type.?;
    const ErrorSetT: ?type = if(@typeInfo(R) == .error_union) @typeInfo(R).error_union.error_set else null;
    const Payload = if(@typeInfo(R) == .error_union) @typeInfo(R).error_union.payload else R;
    const RetT: ?type = if(Payload == void) null else Payload;
    if(RetT) |T| {
        if(!field.isPlainStruct(T)) @compileError("keel: an action returns void or a plain struct, found `" ++ @typeName(T) ++ "`");
    }

    const S = self_info.pointer.child;
    return struct {
        pub const keel_action = {};
        pub const Server = S;
        pub const Arg = ArgT;
        pub const Ret = RetT;
        pub const ErrorSet = ErrorSetT;
        pub const flags: abi.ActionFlags = .{
            .readonly = self_info.pointer.attrs.@"const",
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
