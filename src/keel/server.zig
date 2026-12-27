const std = @import("std");
const abi = @import("abi.zig");
const field = @import("field.zig");
const actions_ = @import("action.zig");
const errors_ = @import("errors.zig");
const decls = @import("decls.zig");
const Runtime = @import("Runtime.zig");


// ################################################################################ //
// # DECLARATIONS                                                                 # //
// ################################################################################ //

const names = decls.server;

pub fn isServer(comptime S: type) bool {
    return @typeInfo(S) == .@"struct" and @hasDecl(S, names.name) and @hasDecl(S, names.version);
}

pub fn Decls(comptime S: type) type {
    if(@typeInfo(S) != .@"struct") @compileError("keel: a server must be a struct, found `" ++ @typeName(S) ++ "`");
    decls.checkUnknown(S, &names.all);
    decls.checkRequired(S, &.{names.name, names.version}, "a server");
    if(!isString(@TypeOf(@field(S, names.name)))) @compileError("keel: `" ++ @typeName(S) ++ "." ++ names.name ++ "` must be a string");
    if(@TypeOf(@field(S, names.version)) != abi.Version) @compileError("keel: `" ++ @typeName(S) ++ "." ++ names.version ++ "` must be a keel.Version");
    if(@hasDecl(S, names.errors)) errors_.checkErrors(@field(S, names.errors));

    return struct {
        pub const name: []const u8 = @field(S, names.name);
        pub const version: abi.Version = @field(S, names.version);
        pub const flags: abi.ServerFlags = if(@hasDecl(S, names.flags)) flagsOf(S) else .{};
        pub const pinned = flags.pinned;
        pub const actions = if(@hasDecl(S, names.actions)) actionsOf(S) else .{};
        pub const errors = if(@hasDecl(S, names.errors)) @field(S, names.errors) else .{};
        pub const dependencies = if(@hasDecl(S, names.dependencies)) dependenciesOf(S) else .{};
        pub const deinit = if(@hasDecl(S, names.deinit)) hook(S, @field(S, names.deinit), names.deinit, false) else null;
        pub const patch = if(@hasDecl(S, names.patch)) hook(S, @field(S, names.patch), names.patch, true) else null;
    };
}

fn flagsOf(comptime S: type) abi.ServerFlags {
    const value = @field(S, names.flags);
    const F = @TypeOf(value);
    if(F == abi.ServerFlags) return value;
    if(@typeInfo(F) != .@"struct") @compileError("keel: `" ++ @typeName(S) ++ "." ++ names.flags ++ "` must be a keel.ServerFlags");
    for (@typeInfo(F).@"struct".field_names) |n| {
        if(std.mem.eql(u8, n, "_reserved") or !@hasField(abi.ServerFlags, n))
            @compileError("keel: `" ++ @typeName(S) ++ "." ++ names.flags ++ "` has unknown flag `" ++ n ++ "`");
    }
    return value;
}

fn actionsOf(comptime S: type) @TypeOf(@field(S, names.actions)) {
    const value = @field(S, names.actions);
    const info = @typeInfo(@TypeOf(value));
    if(info != .@"struct" or info.@"struct".is_tuple)
        @compileError("keel: `" ++ @typeName(S) ++ "." ++ names.actions ++ "` must be `.{ .name = keel.action(f, .{}), ... }`");
    for (info.@"struct".field_names) |name| {
        const A = @field(value, name);
        if(@TypeOf(A) != type or !actions_.isAction(A))
            @compileError("keel: action `" ++ name ++ "` of `" ++ @typeName(S) ++ "` must be built with keel.action, keel.lifecycle or keel.remote");
        if(A.Server != S)
            @compileError("keel: action `" ++ name ++ "` of `" ++ @typeName(S) ++ "` takes `" ++ @typeName(A.Server) ++ "` as self");
    }
    return value;
}

fn dependenciesOf(comptime S: type) @TypeOf(@field(S, names.dependencies)) {
    const value = @field(S, names.dependencies);
    const info = @typeInfo(@TypeOf(value));
    if(info != .@"struct" or !info.@"struct".is_tuple)
        @compileError("keel: `" ++ @typeName(S) ++ "." ++ names.dependencies ++ "` must be a tuple of servers or `.{\"name\", keel.Version}`");
    inline for (value) |d| {
        if(@TypeOf(d) == type) {
            _ = Decls(d);
        } else {
            const di = @typeInfo(@TypeOf(d));
            if(di != .@"struct" or !di.@"struct".is_tuple or di.@"struct".field_names.len != 2 or !isString(@TypeOf(d[0])) or @TypeOf(d[1]) != abi.Version)
                @compileError("keel: a dependency of `" ++ @typeName(S) ++ "` must be a server or `.{\"name\", keel.Version}`");
        }
    }
    return value;
}

fn dependency(comptime d: anytype) abi.Dependency {
    if(@TypeOf(d) == type) return .{.name = .from(Decls(d).name), .want = Decls(d).version};
    return .{.name = .from(d[0]), .want = d[1]};
}

fn hook(comptime S: type, comptime f: anytype, comptime name: []const u8, comptime can_fail: bool) @TypeOf(f) {
    const ret = if(can_fail) "!void" else " void";
    const bad = "keel: `" ++ @typeName(S) ++ "." ++ name ++ "` must be `fn(*" ++ @typeName(S) ++ ")" ++ ret ++ "` or `fn(*" ++ @typeName(S) ++ ", keel.Runtime)" ++ ret ++ "`";
    const F = @TypeOf(f);
    if(@typeInfo(F) != .@"fn") @compileError(bad);
    const info = @typeInfo(F).@"fn";
    const R = info.return_type.?;
    const returns_void = R == void or (can_fail and @typeInfo(R) == .error_union and @typeInfo(R).error_union.payload == void);
    if(!returns_void or info.param_types.len == 0 or info.param_types.len > 2) @compileError(bad);
    if(info.param_types[0] != *S) @compileError(bad);
    if(info.param_types.len == 2 and info.param_types[1] != Runtime) @compileError(bad);
    return f;
}

fn isString(comptime T: type) bool {
    const info = @typeInfo(T);
    if(info != .pointer) return false;
    const p = info.pointer;
    if(p.size == .slice) return p.child == u8;
    return p.size == .one and @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8;
}


// ################################################################################ //
// # SERVERS                                                                      # //
// ################################################################################ //

pub fn Server(comptime S: type) type {
    const D = Decls(S);
    const action_names = @typeInfo(@TypeOf(D.actions)).@"struct".field_names;
    comptime {
        var has_lifecycle = false;
        for (action_names) |name| has_lifecycle = has_lifecycle or @field(D.actions, name).flags.lifecycle;
        if(has_lifecycle and D.flags.no_lifecycle)
            @compileError("keel: `" ++ @typeName(S) ++ "` declares `no_lifecycle` but has a lifecycle action");
        if(!has_lifecycle and !D.flags.no_lifecycle)
            @compileError("keel: `" ++ @typeName(S) ++ "` has no lifecycle action, declare `pub const keel_flags: keel.ServerFlags = .{.no_lifecycle = true};`");
    }

    return struct {
        const state = field.Describe(S);

        const actions: [action_names.len]abi.ActionManifest = blk: {
            var out: [action_names.len]abi.ActionManifest = undefined;
            for (action_names, 0..) |name, i| {
                const A = @field(D.actions, name);
                if(!@hasDecl(A, "shim")) @compileError("keel: action `" ++ name ++ "` of `" ++ @typeName(S) ++ "` is a keel.remote, a view can't be exported");
                out[i] = .{
                    .name = .from(name),
                    .flags = A.flags,
                    .arg = if(A.Arg) |T| &field.Describe(T).desc else null,
                    .arg_default = if(A.Arg) |T| &field.Describe(T).default else null,
                    .ret = if(A.Ret) |T| &field.Describe(T).desc else null,
                    .func = A.shim,
                };
            }
            break :blk out;
        };

        const dependencies: [D.dependencies.len]abi.Dependency = blk: {
            var out: [D.dependencies.len]abi.Dependency = undefined;
            for (D.dependencies, 0..) |d, i| out[i] = dependency(d);
            break :blk out;
        };

        pub const manifest: abi.ServerManifest = .{
            .name = .from(D.name),
            .version = D.version,
            .flags = D.flags,
            .state = &state.desc,
            .state_default = &state.default,
            .deinit = if(@TypeOf(D.deinit) == @TypeOf(null)) null else &DeinitHook(S, D.deinit).shim,
            .patch = if(@TypeOf(D.patch) == @TypeOf(null)) null else &PatchHook(S, D.patch).shim,
            .actions = .from(&actions),
            .dependencies = .from(&dependencies),
        };
    };
}


fn DeinitHook(comptime S: type, comptime f: anytype) type {
    return struct {
        var empty: S = .{};

        pub fn shim(state: ?*anyopaque, raw: ?*const abi.Runtime) callconv(.c) void {
            const self: *S = if(@sizeOf(S) == 0) &empty else @ptrCast(@alignCast(state.?));
            if(comptime @typeInfo(@TypeOf(f)).@"fn".param_types.len == 2) @call(.always_inline, f, .{self, Runtime{.raw = raw.?}}) else @call(.always_inline, f, .{self});
        }
    };
}

fn PatchHook(comptime S: type, comptime f: anytype) type {
    return struct {
        var empty: S = .{};

        pub fn shim(state: ?*anyopaque, raw: ?*const abi.Runtime) callconv(.c) abi.Outcome {
            const self: *S = if(@sizeOf(S) == 0) &empty else @ptrCast(@alignCast(state.?));
            const rt: Runtime = .{.raw = raw.?};
            const result = if(comptime @typeInfo(@TypeOf(f)).@"fn".param_types.len == 2) @call(.always_inline, f, .{self, rt}) else @call(.always_inline, f, .{self});
            if(@typeInfo(@TypeOf(result)) == .error_union) result catch |e| return errors_.fail(S, rt, e);
            return .ok;
        }
    };
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

const testing = std.testing;
const errors = errors_;

const Counter = extern struct {
    pub const keel_name = "counter";
    pub const keel_version = abi.Version.init(0, 1, 0);
    pub const keel_errors = .{error.Full};
    pub const Error = errors.Errors(keel_errors);
    pub const keel_actions = .{
        .init = actions_.lifecycle(init, .{.main_thread = true}),
        .add = actions_.action(add, .{}),
        .peek = actions_.action(peek, .{}),
    };

    total: i64 = 0,

    pub const AddArgs = extern struct { amount: i64 = 1 };
    pub const Total = extern struct { total: i64 = 0 };

    fn init(c: *Counter) void {
        c.total = 0;
    }
    fn add(c: *Counter, args: AddArgs) Error!Total {
        if(c.total + args.amount > 100) return error.Full;
        c.total += args.amount;
        return .{.total = c.total};
    }
    fn peek(c: *const Counter, rt: Runtime) Total {
        _ = rt;
        return .{.total = c.total};
    }
};

const Watcher = extern struct {
    pub const keel_name = "watcher";
    pub const keel_version = abi.Version.init(0, 2, 0);
    pub const keel_dependencies = .{Counter, .{"audio", abi.Version.init(0, 1, 0)}};
    pub const keel_flags: abi.ServerFlags = .{.no_lifecycle = true};
    raw: [4]u8 = @splat(0),
};

test "manifest" {
    const m = Server(Counter).manifest;
    try testing.expectEqualStrings("counter", m.name.slice());
    const acts = m.actions.items();
    try testing.expectEqual(@as(usize, 3), acts.len);
    try testing.expect(acts[0].flags.lifecycle and acts[0].flags.main_thread);
    try testing.expect(acts[0].arg == null and acts[0].ret == null);
    try testing.expect(!acts[1].flags.readonly and acts[1].arg != null and acts[1].ret != null);
    try testing.expectEqual(@as(i64, 1), @as(*const Counter.AddArgs, @ptrCast(@alignCast(acts[1].arg_default.?))).amount);
    try testing.expect(acts[2].flags.readonly);

    const deps = Server(Watcher).manifest.dependencies.items();
    try testing.expectEqualStrings("counter", deps[0].name.slice());
    try testing.expectEqual(Counter.keel_version, deps[0].want);
    try testing.expectEqualStrings("audio", deps[1].name.slice());
}
