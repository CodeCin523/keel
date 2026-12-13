const std = @import("std");

comptime {
    if (@sizeOf(*anyopaque) != 8) @compileError("Keel supports 64-bit targets only");
}


// ################################################################################ //
// # VERSION                                                                      # //
// ################################################################################ //

pub const Version = packed struct(u32) {
    patch: u12,
    minor: u10,
    major: u10,

    pub const abi: Version = .init(0,5,0);

    pub fn init(major: u10, minor: u10, patch: u12) Version {
        return .{.major = major, .minor = minor, .patch = patch};
    }

    pub fn fromParts(major: u32, minor: u32, patch: u32) ?Version {
        if(!fits(major, minor, patch)) return null;
        return .init(@intCast(major), @intCast(minor), @intCast(patch));
    }
    pub fn fromInt(raw: u32) Version {
        return @bitCast(raw);
    }
    pub fn toInt(v: Version) u32 {
        return @bitCast(v);
    }

    pub fn satisfies(have: Version, want: Version) bool {
        if(have.major != want.major) return false;
        if(have.major == 0 and have.minor != want.minor) return false;
        return have.minorPatch() >= want.minorPatch();
    }

    fn fits(major: u32, minor: u32, patch: u32) bool {
        return major <= std.math.maxInt(u10) and minor <= std.math.maxInt(u10) and patch <= std.math.maxInt(u12);
    }
    fn minorPatch(v: Version) u22 {
        return (@as(u22, v.minor) << 12) | v.patch;
    }
};


// ################################################################################ //
// # NAME && SLICE                                                                # //
// ################################################################################ //

pub const Name = extern struct {
    ptr: ?[*]const u8,
    len: u64,

    pub const empty:Name = .{.ptr = null, .len = 0};

    pub fn from(s: [] const u8) Name {
        return .{.ptr = s.ptr, .len = s.len};
    }

    pub fn isValid(n: Name) bool {
        return n.ptr != null or n.len == 0; 
    }

    pub fn slice(n: Name) []const u8 {
        std.debug.assert(isValid(n));
        return if (n.ptr) |p| p[0..n.len] else &.{};
    }

    pub fn eql(a: Name, b: Name) bool {
        return std.mem.eql(u8, a.slice(), b.slice());
    }
};

pub fn Slice(comptime T: type) type {
    return SliceOf(T, false);
}
pub fn ConstSlice(comptime T: type) type {
    return SliceOf(T, true);
}

pub fn isSlice(comptime S: type) bool {
    if (@typeInfo(S) != .@"struct") return false;
    if (!@hasDecl(S, "Elem") or !@hasDecl(S, "is_const")) return false;
    if (@TypeOf(S.Elem) != type or @TypeOf(S.is_const) != bool) return false;
    return S == SliceOf(S.Elem, S.is_const);
}

fn SliceOf(comptime T: type, comptime is_const_: bool) type {
    const erased = T == anyopaque;
    const Ptr = if (erased)
        (if (is_const_) *const anyopaque else *anyopaque)
    else
        (if (is_const_) [*]const T else [*]T);
    const Items = if (erased) void else if (is_const_) []const T else []T;

    return extern struct {
        ptr: ?Ptr,
        len: u64,

        const Self = @This();

        pub const Elem = T;
        pub const is_const = is_const_;
        pub const empty: Self = .{ .ptr = null, .len = 0 };

        pub fn isValid(s: Self) bool {
            return s.ptr != null or s.len == 0;
        }

        pub fn from(items_: Items) Self {
            if (erased) @compileError("an anyopaque slice has no element type: build a typed slice and call .erase()");
            return .{ .ptr = items_.ptr, .len = items_.len };
        }

        pub fn items(s: Self) Items {
            if (erased) @compileError("an anyopaque slice has no element type: call .cast(T) first");
            std.debug.assert(s.isValid());
            const p = s.ptr orelse return &.{};
            return p[0..s.len];
        }

        pub fn erase(s: Self) SliceOf(anyopaque, is_const_) {
            if (erased) return s;
            return .{ .ptr = @ptrCast(s.ptr), .len = s.len };
        }

        pub fn cast(s: Self, comptime U: type) SliceOf(U, is_const_) {
            if (!erased) @compileError("cast() is only for anyopaque slices; use .erase() first");
            const p = s.ptr orelse return .{ .ptr = null, .len = s.len };
            return .{ .ptr = @ptrCast(@alignCast(p)), .len = s.len };
        }
        
        pub fn toConst(s: Self) SliceOf(T, true) {
            if (is_const_) return s;
            return .{ .ptr = s.ptr, .len = s.len };
        }
    };
}


// ################################################################################ //
// # IDs                                                                          # //
// ################################################################################ //

pub const ServerId = enum(u16) {
    invalid = 0xFFFF,
    _,

    pub fn isValid(id: ServerId) bool {
        return id != .invalid;
    }
};
pub const ActionIndex = enum(u16) {
    invalid = 0xFFFF,
    _,
};

pub const ActionId = extern struct {
    server: ServerId,
    action: ActionIndex,

    pub const invalid: ActionId = .{.server = .invalid, .action = .invalid};

    pub fn isValid(id: ActionId) bool {
        return id.server != .invalid and id.action != .invalid;
    }
};


// ################################################################################ //
// # OUTCOME                                                                      # //
// ################################################################################ //

pub const Outcome = enum(u32) {
    ok = 0,
    not_found = 1,
    type_mismatch = 2,
    invalid_arg = 3,
    bad_state = 4,
    duplicate = 5,
    version = 6,
    out_of_memory = 7,
    unsupported = 8,
    not_alive = 9,
    value_range = 10,
    stale = 11,
    wrong_thread = 12,
    denied = 13,
    capacity = 14,
    cycle = 15,
    incompatible = 16,
    busy = 17,
    _,

    pub const user_base: u32 = 0x10000;

    pub fn isOk(o: Outcome) bool {
        return o == .ok;
    }

    pub fn isUser(o: Outcome) bool {
        return @intFromEnum(o) >= user_base;
    }

    pub fn fromError(e: Error) Outcome {
        return switch(e) {
            error.NotFound => .not_found,
            error.TypeMismatch => .type_mismatch,
            error.InvalidArg => .invalid_arg,
            error.BadState => .bad_state,
            error.Duplicate => .duplicate,
            error.Version => .version,
            error.OutOfMemory => .out_of_memory,
            error.Unsupported => .unsupported,
            error.NotAlive => .not_alive,
            error.ValueRange => .value_range,
            error.Stale => .stale,
            error.WrongThread => .wrong_thread,
            error.Denied => .denied,
            error.Capacity => .capacity,
            error.Cycle => .cycle,
            error.Incompatible => .incompatible,
            error.Busy => .busy,
            error.User => @enumFromInt(user_base),
        };
    }

    pub fn check(o: Outcome) Error!void {
        return switch(o) {
            .ok => {},
            .not_found => error.NotFound,
            .type_mismatch => error.TypeMismatch,
            .invalid_arg => error.InvalidArg,
            .bad_state => error.BadState,
            .duplicate => error.Duplicate,
            .version => error.Version,
            .out_of_memory => error.OutOfMemory,
            .unsupported => error.Unsupported,
            .not_alive => error.NotAlive,
            .value_range => error.ValueRange,
            .stale => error.Stale,
            .wrong_thread => error.WrongThread,
            .denied => error.Denied,
            .capacity => error.Capacity,
            .cycle => error.Cycle,
            .incompatible => error.Incompatible,
            .busy => error.Busy,
            _ => if(o.isUser()) error.User else error.Unsupported,
        };
    }
};

pub const Error = error{
    NotFound,
    TypeMismatch,
    InvalidArg,
    BadState,
    Duplicate,
    Version,
    OutOfMemory,
    Unsupported,
    NotAlive,
    ValueRange,
    Stale,
    WrongThread,
    Denied,
    Capacity,
    Cycle,
    Incompatible,
    Busy,
    User,
};


// ################################################################################ //
// # CONSTANTS                                                                    # //
// ################################################################################ //

pub const FieldKind = enum(u32) {
    bool = 0,
    uint = 1,
    sint = 2,
    float = 3,
    text = 4,
    @"opaque" = 5,
    _,
};
pub const FieldShape = enum(u32) {
    @"inline" = 0,
    pointer = 1,
    slice = 2,
    _,
};

pub const ActionFlags = packed struct(u32) {
    readonly: bool = false,
    lifecycle: bool = false,
    main_thread: bool = false,
    /// Bits the ABI does not define. Must be zero; kept so they can be detected.
    _reserved: u29 = 0,

    pub fn hasUnknown(f: ActionFlags) bool {
        return f._reserved != 0;
    }
};
pub const ServerFlags = packed struct(u32) {
    pinned: bool = false,
    no_lifecycle: bool = false,
    self_sync: bool = false,
    /// Bits the ABI does not define. Must be zero; kept so they can be detected.
    _reserved: u29 = 0,

    pub fn hasUnknown(f: ServerFlags) bool {
        return f._reserved != 0;
    }
};

pub const ValueKind = enum(u32) {
    bool = 0,
    i64 = 1,
    u64 = 2,
    f64 = 3,
    str = 4,
    slice = 5,
    ptr = 6,
    _,
};


// ################################################################################ //
// # STRUCT TYPES                                                                 # //
// ################################################################################ //

pub const Field = extern struct {
    name: Name,
    offset: u64,
    size: u64,
    count: u64,
    kind: FieldKind,
    shape: FieldShape,

    pub fn footprint(f: Field) ?u64 {
        return switch(f.shape) {
            .slice => @sizeOf(Slice(anyopaque)),
            .pointer => @sizeOf(*anyopaque),
            else => std.math.mul(u64, f.size, f.count) catch null,
        };
    }
};

pub const Struct = extern struct {
    name: Name,
    size: u64,
    alignment: u64,
    fields: ConstSlice(Field),

    pub fn hash(s: *const Struct) StructHash {
        return .of(s);
    }
};


// ################################################################################ //
// # STRUCT HASH                                                                  # //
// ################################################################################ //

pub const StructHash = enum(u64) {
    none = 0,
    _,

    pub const domain: u32 = 0x4B45454C;
    const fnv_offset: u64 = 0xCBF29CE484222325;
    const fnv_prime: u64 = 0x100000001B3;

    pub fn of(maybe_s: ?*const Struct) StructHash {
        const s = maybe_s orelse return .none;
        @setEvalBranchQuota(100_000);
        var h: u64 = fnv_offset;
        h = fnv(h, domain, 4);
        h = fnv(h, s.size, 8);
        h = fnv(h, s.alignment, 8);
        h = fnv(h, s.fields.len, 8);
        for (s.fields.items()) |*f| {
            h = fnvName(h, f.name);
            h = fnv(h, f.offset, 8);
            h = fnv(h, f.size, 8);
            h = fnv(h, f.count, 8);
            h = fnv(h, @intFromEnum(f.kind), 4);
            h = fnv(h, @intFromEnum(f.shape), 4);
        }
        return @enumFromInt(if (h != 0) h else 1);
    }

    fn fnv(h0: u64, v: u64, comptime nbytes: u4) u64 {
        var h = h0;
        inline for (0..nbytes) |i| {
            h ^= @as(u8, @truncate(v >> (8 * i)));
            h *%= fnv_prime;
        }
        return h;
    }
    fn fnvName(h0: u64, n: Name) u64 {
        var h = fnv(h0, n.len, 8);
        for (n.slice()) |c| {
            h ^= c;
            h *%= fnv_prime;
        }
        return h;
    }
};


// ################################################################################ //
// # PLUGIN                                                                       # //
// ################################################################################ //

pub const ServerDeinitFn = *const fn (state: ?*anyopaque, rt: ?*const Runtime) callconv(.c) void;
pub const ServerPatchFn = *const fn (state: ?*anyopaque, rt: ?*const Runtime) callconv(.c) Outcome;
pub const ActionFn = *const fn (state: ?*anyopaque, rt: ?*const Runtime, arg: ?*const anyopaque, ret: ?*anyopaque) callconv(.c) Outcome;

pub const Dependency = extern struct {
    name: Name,
    want: Version,
};

pub const ActionManifest = extern struct {
    name: Name,
    flags: ActionFlags,
    arg: ?*const Struct,
    arg_default: ?*const anyopaque,
    ret: ?*const Struct,
    func: ?ActionFn,
};

pub const ServerManifest = extern struct {
    name: Name,
    version: Version,
    flags: ServerFlags,
    state: ?*const Struct,
    state_default: ?*const anyopaque,
    deinit: ?ServerDeinitFn,
    patch: ?ServerPatchFn,
    actions: ConstSlice(ActionManifest),
    dependencies: ConstSlice(Dependency),
};

pub const PluginManifest = extern struct {
    abi: Version,
    name: Name,
    version: Version,
    dependencies: ConstSlice(Dependency),
};


// ################################################################################ //
// # EXPORT                                                                       # //
// ################################################################################ //

pub const export_symbol_plugin = "keel_plugin";
pub const export_symbol_build = "keel_build";

/// C: `KeelBuildFn`
pub const BuildFn = *const fn (b: ?*const Builder) callconv(.c) Outcome;


// ################################################################################ //
// # RUNTIME IR                                                                   # //
// ################################################################################ //

pub const Scalar = extern struct {
    kind: ValueKind,
    v: extern union {
        b: u8,
        i: i64,
        u: u64,
        f: f64,
        str: Name,
        slc: Slice(anyopaque),
        ptr: ?*anyopaque,
    },

    pub fn fromBool(x: bool) Scalar {
        return .{ .kind = .bool, .v = .{ .b = @intFromBool(x) } };
    }
    pub fn fromI64(x: i64) Scalar {
        return .{ .kind = .i64, .v = .{ .i = x } };
    }
    pub fn fromU64(x: u64) Scalar {
        return .{ .kind = .u64, .v = .{ .u = x } };
    }
    pub fn fromF64(x: f64) Scalar {
        return .{ .kind = .f64, .v = .{ .f = x } };
    }
    pub fn fromSlice(x: Slice(anyopaque)) Scalar {
        return .{ .kind = .slice, .v = .{ .slc = x } };
    }
    pub fn fromPtr(x: ?*anyopaque) Scalar {
        return .{ .kind = .ptr, .v = .{ .ptr = x } };
    }
    pub fn fromStr(x: Name) Scalar {
        return .{ .kind = .str, .v = .{ .str = x } };
    }
};

pub const Arg = extern struct {
    path: Name,
    values: ConstSlice(Scalar),
};
pub const ArgList = ConstSlice(Arg);


// ################################################################################ //
// # RUNTIME && BUILDER                                                           # //
// ################################################################################ //

pub const RuntimeCreateFn = *const fn (rt: ?*const Runtime, out: ?**const Runtime) callconv(.c) Outcome;
pub const RuntimeDestroyFn = *const fn (rt: ?*const Runtime) callconv(.c) Outcome;
pub const SafepointFn = *const fn (rt: ?*const Runtime, window_ns: u64) callconv(.c) Outcome;

pub const FindServerFn = *const fn (rt: ?*const Runtime, name: Name, out: ?*ServerId) callconv(.c) Outcome;
pub const FindActionFn = *const fn (rt: ?*const Runtime, server: ServerId, name: Name, out: ?*ActionId) callconv(.c) Outcome;

pub const ServerInfoFn = *const fn (rt: ?*const Runtime, server: ServerId, state: ?*?*const Struct, version: ?*Version, flags: ?*ServerFlags, alive: ?*u8) callconv(.c) Outcome;
pub const ActionInfoFn = *const fn (rt: ?*const Runtime, action: ActionId, arg: ?*?*const Struct, ret: ?*?*const Struct, flags: ?*ActionFlags) callconv(.c) Outcome;

pub const ServerWriteFn = *const fn (rt: ?*const Runtime, server: ServerId, state: StructHash, out: ?*?*anyopaque) callconv(.c) Outcome;
pub const ServerReadFn = *const fn (rt: ?*const Runtime, server: ServerId, state: StructHash, out: ?*?*const anyopaque) callconv(.c) Outcome;
pub const ActionImplFn = *const fn (rt: ?*const Runtime, action: ActionId, arg_hash: StructHash, ret_hash: StructHash, out: ?*?ActionFn) callconv(.c) Outcome;

pub const ServerEnterFn = *const fn (rt: ?*const Runtime, server: ServerId) callconv(.c) Outcome;
pub const ServerLeaveFn = *const fn (rt: ?*const Runtime, server: ServerId) callconv(.c) Outcome;

pub const CallLifecycleFn = *const fn (rt: ?*const Runtime, action: ActionId, arg_hash: StructHash, arg: ?*const anyopaque, ret_hash: StructHash, ret: ?*anyopaque) callconv(.c) Outcome;
pub const CallPtrFn = *const fn (rt: ?*const Runtime, action: ActionId, arg_hash: StructHash, arg: ?*const anyopaque, ret_hash: StructHash, ret: ?*anyopaque) callconv(.c) Outcome;
pub const CallIrFn = *const fn (rt: ?*const Runtime, action: ActionId, args: ?*const ArgList, rets: ?*ArgList) callconv(.c) Outcome;

pub const AllocFn = *const fn (rt: ?*const Runtime, size: u64, @"align": u64, out: ?*?*anyopaque) callconv(.c) Outcome;
pub const FreeFn = *const fn (rt: ?*const Runtime, ptr: ?*anyopaque, size: u64, @"align": u64) callconv(.c) void;
pub const ScratchPushFn = *const fn (rt: ?*const Runtime, size: u64, @"align": u64, out: ?*?*anyopaque) callconv(.c) Outcome;
pub const ScratchMarkFn = *const fn (rt: ?*const Runtime) callconv(.c) u64;
pub const ScratchRestoreFn = *const fn (rt: ?*const Runtime, mark: u64) callconv(.c) void;

pub const SetErrorFn = *const fn (rt: ?*const Runtime, message: Name) callconv(.c) void;
pub const LastErrorFn = *const fn (rt: ?*const Runtime) callconv(.c) Name;

pub const Runtime = extern struct {
    abi: Version,
    ctx: ?*anyopaque,

    runtime_create: RuntimeCreateFn,
    runtime_destroy: RuntimeDestroyFn,
    safepoint: SafepointFn,

    find_server: FindServerFn,
    find_action: FindActionFn,

    server_info: ServerInfoFn,
    action_info: ActionInfoFn,

    server_write: ServerWriteFn,
    server_read: ServerReadFn,
    action_impl: ActionImplFn,
    server_enter_read: ServerEnterFn,
    server_enter_write: ServerEnterFn,
    server_leave: ServerLeaveFn,

    call_lifecycle: CallLifecycleFn,
    call_ptr: CallPtrFn,
    call_ir: CallIrFn,

    alloc: AllocFn,
    free: FreeFn,
    scratch_push: ScratchPushFn,
    scratch_mark: ScratchMarkFn,
    scratch_restore: ScratchRestoreFn,

    set_error: SetErrorFn,
    last_error: LastErrorFn,
};

pub const RegisterServerFn = *const fn (b: ?*const Builder, m: ?*const ServerManifest) callconv(.c) Outcome;

pub const Builder = extern struct {
    abi: Version,
    ctx: ?*anyopaque,

    register_server: RegisterServerFn,
};


// ################################################################################ //
// # FROZEN LAYOUTS (64-bit). Mirrors the static asserts in the header.           # //
// ################################################################################ //

comptime {
    const expect = .{
        .{ Version, 4 },         .{ Name, 16 },             .{ Slice(anyopaque), 16 }, .{ ConstSlice(anyopaque), 16 },
        .{ ServerId, 2 },        .{ ActionId, 4 },          .{ Outcome, 4 },
        .{ FieldKind, 4 },       .{ FieldShape, 4 },        .{ ActionFlags, 4 },
        .{ ServerFlags, 4 },     .{ ValueKind, 4 },         .{ Field, 48 },
        .{ Struct, 48 },         .{ StructHash, 8 },        .{ Dependency, 24 },
        .{ ActionManifest, 56 }, .{ ServerManifest, 88 },   .{ PluginManifest, 48 },
        .{ Scalar, 24 },         .{ Arg, 32 },              .{ ArgList, 16 },
        .{ Runtime, 200 },       .{ Builder, 24 },
    };
    for (expect) |e| {
        if (@sizeOf(e[0]) != e[1])
            @compileError(std.fmt.comptimePrint("{s}: size {d}, expected {d}", .{ @typeName(e[0]), @sizeOf(e[0]), e[1] }));
    }
    if (@offsetOf(PluginManifest, "abi") != 0) @compileError("abi must be first");
    if (@offsetOf(Runtime, "abi") != 0) @compileError("abi must be first");
    if (@offsetOf(Builder, "abi") != 0) @compileError("abi must be first");
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

test "version" {
    const v = Version.init(1, 2, 3);
    try std.testing.expectEqual(@as(u32, (1 << 22) | (2 << 12) | 3), v.toInt());
    try std.testing.expect(Version.init(1, 4, 0).satisfies(.init(1, 2, 9)));
    try std.testing.expect(!Version.init(2, 0, 0).satisfies(.init(1, 0, 0)));
    try std.testing.expect(!Version.init(0, 3, 0).satisfies(.init(0, 2, 0)));
    try std.testing.expect(Version.fromParts(1024, 0, 0) == null);
}

test "name" {
    try std.testing.expect(Name.empty.eql(.from("")));
    try std.testing.expect(Name.from("abc").eql(.from("abc")));
    try std.testing.expect(!(Name{ .ptr = null, .len = 3 }).isValid());
}

test "outcome" {
    try std.testing.expectEqual({}, Outcome.ok.check());
    var code: u32 = 1;
    while(code <= @intFromEnum(Outcome.busy)) : (code += 1) {
        const o: Outcome = @enumFromInt(code);
        try std.testing.expectEqual(o, Outcome.fromError(if(o.check()) |_| unreachable else |e| e));
    }
    try std.testing.expectError(error.User, @as(Outcome, @enumFromInt(Outcome.user_base + 7)).check());
    try std.testing.expect(Outcome.fromError(error.User).isUser());
    try std.testing.expectError(error.Unsupported, @as(Outcome, @enumFromInt(@intFromEnum(Outcome.busy) + 1)).check());
}

test "slice" {
    var buf = [_]u32{ 1, 2, 3 };
    const s: Slice(u32) = .from(&buf);
    try std.testing.expectEqual(@as(u32, 2), s.items()[1]);
    s.items()[0] = 9; // mutable, like the header's `void *ptr`
    try std.testing.expectEqual(@as(u32, 9), buf[0]);

    const e = s.erase();
    try std.testing.expectEqual(Slice(anyopaque), @TypeOf(e));
    try std.testing.expectEqualSlices(u32, s.items(), e.cast(u32).items());

    try std.testing.expectEqual(@as(usize, 0), Slice(f64).empty.items().len);
    try std.testing.expectEqual(@as(usize, 0), Slice(anyopaque).empty.cast(f64).items().len);
    try std.testing.expect(!(Slice(u8){ .ptr = null, .len = 1 }).isValid());

    try std.testing.expect(Slice(u32) == Slice(u32));
    try std.testing.expect(isSlice(Slice(u32)) and isSlice(Slice(anyopaque)) and isSlice(Slice(Name)));
    try std.testing.expect(isSlice(ConstSlice(u32)) and ConstSlice(u32).is_const and !Slice(u32).is_const);
    try std.testing.expect(!isSlice(u32) and !isSlice(Name) and !isSlice(struct {
        pub const Elem = u32;
        pub const is_const = false;
    }));

    const cs = s.toConst();
    try std.testing.expectEqual(ConstSlice(u32), @TypeOf(cs));
    try std.testing.expectEqual(ConstSlice(anyopaque), @TypeOf(cs.erase()));
    const fixed = [_]u32{ 4, 5 };
    try std.testing.expectEqualSlices(u32, &fixed, ConstSlice(u32).from(&fixed).items());
}

test "struct hash is comptime-evaluable and never zero" {
    const fields = comptime [_]Field{.{ .name = .from("x"), .offset = 0, .size = 4, .count = 1, .kind = .uint, .shape = .@"inline" }};
    const s: Struct = comptime .{ .name = .from("S"), .size = 4, .alignment = 4, .fields = .from(&fields) };
    const h = comptime s.hash();
    try std.testing.expect(h != .none);
    try std.testing.expectEqual(h, s.hash());
    try std.testing.expectEqual(StructHash.none, StructHash.of(null));
}
