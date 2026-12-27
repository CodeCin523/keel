const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const c = @import("keel_abi_h");


// ################################################################################ //
// # LAYOUTS                                                                      # //
// ################################################################################ //

const Map = struct {
    zig: []const u8,
    c: []const u8,
    len: ?[]const u8 = null,
};

fn f(comptime zig: []const u8, comptime c_name: []const u8) Map {
    return .{.zig = zig, .c = c_name};
}
fn s(comptime zig: []const u8, comptime ptr: []const u8, comptime len: []const u8) Map {
    return .{.zig = zig, .c = ptr, .len = len};
}

comptime {
    @setEvalBranchQuota(1_000_000);
    for (.{
        .{abi.Version, c.KeelVersion}, .{abi.ServerId, c.KeelServerId}, .{abi.StructHash, c.KeelStructHash},
        .{abi.Outcome, c.KeelOutcome}, .{abi.FieldKind, c.KeelFieldKind}, .{abi.FieldShape, c.KeelFieldShape},
        .{abi.ActionFlags, c.KeelActionFlags}, .{abi.ServerFlags, c.KeelServerFlags}, .{abi.ValueKind, c.KeelValueKind},
    }) |p| checkSize(p[0], p[1]);

    checkLayout(abi.Name, c.KeelName, &.{f("ptr", "ptr"), f("len", "len")});
    checkLayout(abi.Slice(anyopaque), c.KeelSlice, &.{f("ptr", "ptr"), f("len", "len")});
    checkLayout(abi.ActionId, c.KeelActionId, &.{f("server", "_sid"), f("action", "_aid")});
    checkLayout(abi.Field, c.KeelField, &.{f("name", "name"), f("offset", "offset"), f("size", "size"), f("count", "count"), f("kind", "kind"), f("shape", "shape")});
    checkLayout(abi.Struct, c.KeelStruct, &.{f("name", "name"), f("size", "size"), f("alignment", "align"), s("fields", "fields", "field_count")});
    checkLayout(abi.Dependency, c.KeelDependency, &.{f("name", "name"), f("want", "want")});
    checkLayout(abi.ActionManifest, c.KeelActionManifest, &.{f("name", "name"), f("flags", "flags"), f("arg", "arg"), f("arg_default", "arg_default"), f("ret", "ret"), f("func", "fn")});
    checkLayout(abi.ServerManifest, c.KeelServerManifest, &.{
        f("name", "name"), f("version", "version"), f("flags", "flags"), f("state", "state"), f("state_default", "state_default"),
        f("deinit", "deinit"), f("patch", "patch"), s("actions", "actions", "action_count"), s("dependencies", "dependencies", "dependency_count"),
    });
    checkLayout(abi.PluginManifest, c.KeelPluginManifest, &.{f("abi", "abi"), f("name", "name"), f("version", "version"), s("dependencies", "dependencies", "dependency_count")});
    checkLayout(abi.Scalar, c.KeelScalar, &.{f("kind", "kind"), f("v", "v")});
    checkUnion(@FieldType(abi.Scalar, "v"), @FieldType(c.KeelScalar, "v"));
    checkLayout(abi.Arg, c.KeelArg, &.{f("path", "path"), s("values", "values", "value_count")});
    checkLayout(abi.ArgList, c.KeelArgList, &.{f("ptr", "args"), f("len", "arg_count")});
    checkLayout(abi.Runtime, c.KeelRuntime, same(abi.Runtime));
    checkLayout(abi.Builder, c.KeelBuilder, same(abi.Builder));
    checkFn("BuildFn", abi.BuildFn, c.KeelBuildFn);
}

fn checkSize(comptime Z: type, comptime C: type) void {
    if(@sizeOf(Z) != @sizeOf(C) or @alignOf(Z) != @alignOf(C)) disagree(@typeName(Z), "size or alignment");
}

fn checkLayout(comptime Z: type, comptime C: type, comptime map: []const Map) void {
    checkSize(Z, C);
    if(map.len != @typeInfo(Z).@"struct".field_names.len) disagree(@typeName(Z), "a Zig field is missing from the check");
    var c_fields: usize = 0;
    for (map) |m| {
        const at = @offsetOf(Z, m.zig);
        const name = @typeName(Z) ++ "." ++ m.zig;
        if(m.len) |len| {
            if(at != @offsetOf(C, m.c) or at + 8 != @offsetOf(C, len)) disagree(name, "offset");
            c_fields += 2;
            continue;
        }
        const ZF = @FieldType(Z, m.zig);
        const CF = @FieldType(C, m.c);
        if(at != @offsetOf(C, m.c) or @sizeOf(ZF) != @sizeOf(CF)) disagree(name, "offset or size");
        if(fnOf(ZF) != null) checkFn(name, ZF, CF);
        c_fields += 1;
    }
    if(c_fields != @typeInfo(C).@"struct".field_names.len) disagree(@typeName(Z), "a C field has no Zig twin");
}

fn checkUnion(comptime Z: type, comptime C: type) void {
    checkSize(Z, C);
    const names = @typeInfo(Z).@"union".field_names;
    if(names.len != @typeInfo(C).@"union".field_names.len) disagree(@typeName(Z), "member count");
    for (names) |n| {
        if(@sizeOf(@FieldType(Z, n)) != @sizeOf(@FieldType(C, n))) disagree(@typeName(Z) ++ "." ++ n, "size");
    }
}

fn checkFn(comptime name: []const u8, comptime Z: type, comptime C: type) void {
    const z = fnOf(Z) orelse disagree(name, "not a function on the Zig side");
    const cf = fnOf(C) orelse disagree(name, "not a function on the C side");
    if(z.param_types.len != cf.param_types.len) disagree(name, "parameter count");
    for (z.param_types, cf.param_types, 0..) |a, b, i| {
        if(@sizeOf(a.?) != @sizeOf(b.?)) disagree(name, std.fmt.comptimePrint("parameter {d} size", .{i}));
    }
    if(@sizeOf(z.return_type.?) != @sizeOf(cf.return_type.?)) disagree(name, "return size");
}

fn fnOf(comptime T: type) ?std.builtin.Type.Fn {
    const P = if(@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
    if(@typeInfo(P) != .pointer) return null;
    const F = @typeInfo(P).pointer.child;
    return if(@typeInfo(F) == .@"fn") @typeInfo(F).@"fn" else null;
}

fn same(comptime T: type) []const Map {
    var out: []const Map = &.{};
    for (@typeInfo(T).@"struct".field_names) |n| out = out ++ [_]Map{f(n, n)};
    return out;
}

fn disagree(comptime what: []const u8, comptime how: []const u8) noreturn {
    @compileError("keel_abi.h and abi.zig disagree on " ++ what ++ ": " ++ how);
}


// ################################################################################ //
// # CONSTANTS                                                                    # //
// ################################################################################ //

comptime {
    @setEvalBranchQuota(1_000_000);
    checkEnum(abi.Outcome, "KEEL_OUTCOME_", &.{"KEEL_OUTCOME_USER_BASE"});
    checkEnum(abi.FieldKind, "KEEL_FIELD_KIND_", &.{});
    checkEnum(abi.FieldShape, "KEEL_FIELD_SHAPE_", &.{});
    checkEnum(abi.ValueKind, "KEEL_VALUE_KIND_", &.{});
    checkFlags(abi.ActionFlags, "KEEL_ACTION_FLAG_");
    checkFlags(abi.ServerFlags, "KEEL_SERVER_FLAG_");

    for (.{.{"major", "MAJOR"}, .{"minor", "MINOR"}, .{"patch", "PATCH"}}) |part| {
        if(@bitOffsetOf(abi.Version, part[0]) != @field(c, "KEEL_VERSION_" ++ part[1] ++ "_SHIFT")) disagree("Version." ++ part[0], "shift");
        if(std.math.maxInt(@FieldType(abi.Version, part[0])) != @field(c, "KEEL_VERSION_" ++ part[1] ++ "_MASK")) disagree("Version." ++ part[0], "mask");
    }
    if(abi.Outcome.user_base != c.KEEL_OUTCOME_USER_BASE) disagree("Outcome.user_base", "value");
    if(@intFromEnum(abi.ServerId.invalid) != c.KEEL_SERVER_ID_INVALID) disagree("ServerId.invalid", "value");
    if(@intFromEnum(abi.ActionIndex.invalid) != c.KEEL_ACTION_ID_INVALID) disagree("ActionIndex.invalid", "value");
    if(abi.StructHash.domain != c.KEEL_HASH_DOMAIN) disagree("StructHash.domain", "value");
    if(!std.mem.eql(u8, abi.export_symbol_plugin, c.KEEL_EXPORT_SYMBOL_PLUGIN)) disagree("export_symbol_plugin", "value");
    if(!std.mem.eql(u8, abi.export_symbol_build, c.KEEL_EXPORT_SYMBOL_BUILD)) disagree("export_symbol_build", "value");
}

fn checkEnum(comptime E: type, comptime prefix: []const u8, comptime skip: []const []const u8) void {
    const info = @typeInfo(E).@"enum";
    for (info.field_names, info.field_values) |n, v| {
        const name = prefix ++ upper(n);
        if(!@hasDecl(c, name)) disagree(@typeName(E) ++ "." ++ n, "missing from the header");
        if(@field(c, name) != v) disagree(@typeName(E) ++ "." ++ n, "value");
    }
    next: for (@typeInfo(c).@"struct".decl_names) |d| {
        if(!std.mem.startsWith(u8, d, prefix)) continue;
        for (skip) |k| {
            if(std.mem.eql(u8, k, d)) continue :next;
        }
        for (info.field_names) |n| {
            if(std.mem.eql(u8, prefix ++ upper(n), d)) continue :next;
        }
        disagree(d, "missing from abi.zig");
    }
}

fn checkFlags(comptime F: type, comptime prefix: []const u8) void {
    const names = @typeInfo(F).@"struct".field_names;
    for (names) |n| {
        if(std.mem.eql(u8, n, "_reserved")) continue;
        var flags: F = .{};
        @field(flags, n) = true;
        const name = prefix ++ upper(n);
        if(!@hasDecl(c, name)) disagree(@typeName(F) ++ "." ++ n, "missing from the header");
        if(@as(u32, @bitCast(flags)) != @field(c, name)) disagree(@typeName(F) ++ "." ++ n, "bit");
    }
    next: for (@typeInfo(c).@"struct".decl_names) |d| {
        if(!std.mem.startsWith(u8, d, prefix)) continue;
        for (names) |n| {
            if(std.mem.eql(u8, prefix ++ upper(n), d)) continue :next;
        }
        disagree(d, "missing from abi.zig");
    }
}

fn upper(comptime name: []const u8) []const u8 {
    var out: [name.len]u8 = undefined;
    for (name, &out) |ch, *o| o.* = std.ascii.toUpper(ch);
    const final = out;
    return &final;
}


// ################################################################################ //
// # INLINE HELPERS                                                               # //
// ################################################################################ //

const testing = std.testing;

const Vec = extern struct { x: f32 = 0, y: f32 = 0 };
const Mode = enum(u8) { a, b, _ };
const Sample = extern struct {
    flag: bool = false,
    count: u32 = 0,
    ratio: f64 = 0,
    name: [8:0]u8 = @splat(0),
    grid: [2][3]i16 = @splat(@splat(0)),
    pos: Vec = .{},
    mode: Mode = .a,
    target: ?*u32 = null,
    view: keel.Name = .empty,
    items: keel.ConstSlice(u64) = .empty,
    verts: keel.ConstSlice(Vec) = .empty,
    blob: keel.field.Opaque(u64) = .{.value = 0},
};

test "keel_struct_hash matches StructHash.of" {
    inline for (.{Sample, Vec, extern struct { amount: i64 = 1 }}) |T| {
        const desc = &keel.field.Describe(T).desc;
        try testing.expectEqual(@intFromEnum(abi.StructHash.of(desc)), c.keel_struct_hash(@ptrCast(desc))._h);
    }
    try testing.expectEqual(@as(u64, 0), c.keel_struct_hash(null)._h);
}

test "keel_field_footprint matches Field.footprint" {
    for (keel.field.Describe(Sample).fields) |*field| {
        try testing.expectEqual(field.footprint().?, c.keel_field_footprint(@ptrCast(field)));
    }
}

test "keel_version_satisfies matches Version.satisfies" {
    for (0..27) |i| {
        for (0..27) |j| {
            const have: abi.Version = .init(@intCast(i / 9), @intCast(i / 3 % 3), @intCast(i % 3));
            const want: abi.Version = .init(@intCast(j / 9), @intCast(j / 3 % 3), @intCast(j % 3));
            try testing.expectEqual(have.satisfies(want), c.keel_version_satisfies(.{._v = have.toInt()}, .{._v = want.toInt()}) != 0);
        }
    }
}

test "keel_name_eq matches Name.eql" {
    const names = [_]abi.Name{.from("keel"), .from("keel"), .from("kee"), .from(""), .empty};
    for (names) |a| {
        for (names) |b| {
            try testing.expectEqual(a.eql(b), c.keel_name_eq(.{.ptr = a.ptr, .len = a.len}, .{.ptr = b.ptr, .len = b.len}) != 0);
        }
    }
}
