const std = @import("std");
const abi = @import("abi.zig");
const field = @import("field.zig");
const actions_ = @import("action.zig");
const Runtime = @import("Runtime.zig");


// ################################################################################ //
// # SERVERS                                                                      # //
// ################################################################################ //

pub fn isServer(comptime S: type) bool {
    return @typeInfo(S) == .@"struct" and @hasDecl(S, "keel_name") and @hasDecl(S, "keel_version");
}

pub fn Server(comptime S: type) type {
    if(!isServer(S)) @compileError("keel: `" ++ @typeName(S) ++ "` is not a server, it needs `keel_name` and `keel_version`");

    const action_decls = if(@hasDecl(S, "keel_actions")) S.keel_actions else .{};
    const action_names = @typeInfo(@TypeOf(action_decls)).@"struct".field_names;
    const dep_decls = if(@hasDecl(S, "keel_dependencies")) S.keel_dependencies else .{};

    return struct {
        const state = field.Describe(S);

        const actions: [action_names.len]abi.ActionManifest = blk: {
            var out: [action_names.len]abi.ActionManifest = undefined;
            for (action_names, 0..) |name, i| {
                const A = @field(action_decls, name);
                if(@TypeOf(A) != type or !actions_.isAction(A))
                    @compileError("keel: action `" ++ name ++ "` of `" ++ @typeName(S) ++ "` must be built with keel.action or keel.lifecycle");
                if(A.Server != S)
                    @compileError("keel: action `" ++ name ++ "` of `" ++ @typeName(S) ++ "` takes `" ++ @typeName(A.Server) ++ "` as self");
                out[i] = .{
                    .name = .from(name),
                    .flags = A.flags,
                    .arg = if(A.ArgWire) |T| &field.Describe(T).desc else null,
                    .arg_default = if(A.Arg) |T| (if(actions_.Wire(T) == T) &field.Describe(T).default else null) else null,
                    .ret = if(A.RetWire) |T| &field.Describe(T).desc else null,
                    .func = A.shim,
                };
            }
            break :blk out;
        };

        const dependencies: [dep_decls.len]abi.Dependency = blk: {
            var out: [dep_decls.len]abi.Dependency = undefined;
            for (dep_decls, 0..) |d, i| out[i] = dependency(d);
            break :blk out;
        };

        fn deinitShim(raw_state: ?*anyopaque, raw: ?*const abi.Runtime) callconv(.c) void {
            S.keel_deinit(self(raw_state), .{.raw = raw.?});
        }
        fn patchShim(raw_state: ?*anyopaque, raw: ?*const abi.Runtime) callconv(.c) void {
            S.keel_patch(self(raw_state), .{.raw = raw.?});
        }

        var empty: S = .{};
        fn self(raw_state: ?*anyopaque) *S {
            return if(@sizeOf(S) == 0) &empty else @ptrCast(@alignCast(raw_state.?));
        }

        pub const manifest: abi.ServerManifest = .{
            .name = .from(S.keel_name),
            .version = S.keel_version,
            .flags = if(@hasDecl(S, "keel_flags")) S.keel_flags else .{},
            .state = &state.desc,
            .state_default = &state.default,
            .deinit = if(@hasDecl(S, "keel_deinit")) deinitShim else null,
            .patch = if(@hasDecl(S, "keel_patch")) patchShim else null,
            .actions = .from(&actions),
            .dependencies = .from(&dependencies),
        };
    };
}

fn dependency(comptime d: anytype) abi.Dependency {
    if(@TypeOf(d) == type) {
        if(!isServer(d)) @compileError("keel: dependency `" ++ @typeName(d) ++ "` is not a server");
        return .{.server = .from(d.keel_name), .want = d.keel_version};
    }
    return .{.server = .from(d[0]), .want = d[1]};
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

const testing = std.testing;
const errors = @import("errors.zig");

const Counter = struct {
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

    pub const AddArgs = struct { amount: i64 = 1 };
    pub const Total = struct { total: i64 = 0 };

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

const Watcher = struct {
    pub const keel_name = "watcher";
    pub const keel_version = abi.Version.init(0, 2, 0);
    pub const keel_dependencies = .{Counter, .{"audio", abi.Version.init(0, 1, 0)}};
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
    try testing.expectEqualStrings("counter", deps[0].server.slice());
    try testing.expectEqual(Counter.keel_version, deps[0].want);
    try testing.expectEqualStrings("audio", deps[1].server.slice());
}
