const std = @import("std");
const abi = @import("abi.zig");
const decls = @import("decls.zig");


// ################################################################################ //
// # EXPLICIT FIELDS                                                              # //
// ################################################################################ //

pub const Desc = struct {
    kind: abi.FieldKind,
    shape: abi.FieldShape = .@"inline",
    size: u64,
    count: u64 = 1,
    alignment: ?u29 = null,
    as: ?type = null,
};

const names = decls.field;

pub fn Field(comptime T: type, comptime desc: Desc) type {
    if(isExtern(T)) return extern struct {
        pub const keel_field_kind = desc.kind;
        pub const keel_field_shape = desc.shape;
        pub const keel_field_size = desc.size;
        pub const keel_field_count = desc.count;

        value: T align(desc.alignment orelse @alignOf(T)),

        // Const follows the state it came from: read-only through `Runtime.read`, writable through `Runtime.write` or a `*Self`.
        pub fn get(f: anytype) Ptr(@TypeOf(f), desc.as orelse T) {
            return @ptrCast(@alignCast(&f.value));
        }
    };
    return struct {
        pub const keel_field_kind = desc.kind;
        pub const keel_field_shape = desc.shape;
        pub const keel_field_size = desc.size;
        pub const keel_field_count = desc.count;

        value: T align(desc.alignment orelse @alignOf(T)),

        pub fn get(f: anytype) Ptr(@TypeOf(f), desc.as orelse T) {
            return @ptrCast(@alignCast(&f.value));
        }
    };
}

fn Ptr(comptime P: type, comptime V: type) type {
    const info = @typeInfo(P);
    if(info != .pointer or info.pointer.size != .one)
        @compileError("keel: call `get` on a field, as `state.name.get()`, not on `" ++ @typeName(P) ++ "`");
    return if(info.pointer.attrs.@"const") *const V else *V;
}

fn isExtern(comptime T: type) bool {
    return switch(@typeInfo(T)) {
        .bool, .float => true,
        .int => |i| i.bits == 8 or i.bits == 16 or i.bits == 32 or i.bits == 64,
        .pointer => |p| p.size != .slice,
        .optional => |o| @typeInfo(o.child) == .pointer and @typeInfo(o.child).pointer.size != .slice,
        .array => |a| isExtern(a.child),
        .@"struct" => |s| s.layout != .auto,
        .@"enum" => |e| isExtern(e.tag_type),
        else => false,
    };
}

pub fn Opaque(comptime T: type) type {
    if(isExtern(T)) return Field(T, .{.kind = .@"opaque", .size = @sizeOf(T)});
    return Field([@sizeOf(T)]u8, .{.kind = .@"opaque", .size = @sizeOf(T), .alignment = @alignOf(T), .as = T});
}
pub fn isExplicit(comptime T: type) bool {
    return @typeInfo(T) == .@"struct" and @hasDecl(T, names.kind);
}

pub fn isPlainStruct(comptime T: type) bool {
    const info = @typeInfo(T);
    if(info != .@"struct" or info.@"struct".is_tuple or info.@"struct".layout == .@"packed") return false;
    return T != abi.Name and !abi.isSlice(T) and !isExplicit(T);
}

pub fn Bytes(comptime n: usize) type {
    return Field([n]u8, .{.kind = .uint, .size = 1, .count = n});
}
// `n` bytes, the last of them the terminator, so a C mirror writes `char[n]`
pub fn Text(comptime n: usize) type {
    if(n == 0) @compileError("keel: a text field needs room for its terminator, the smallest is Text(1)");
    return Field([n - 1:0]u8, .{.kind = .text, .size = 1, .count = n});
}


// ################################################################################ //
// # DESCRIBE                                                                     # //
// ################################################################################ //

pub fn Describe(comptime T: type) type {
    if(!isPlainStruct(T)) @compileError("keel: `" ++ @typeName(T) ++ "` is not a plain struct, put it inside a field of one");
    if(@typeInfo(T).@"struct".layout != .@"extern") @compileError("keel: `" ++ @typeName(T) ++ "` must be an `extern struct`: " ++
        "keel describes where its fields sit, and a plain struct's offsets are the compiler's to choose, so no other language could mirror them. " ++
        "A file's own struct is always a plain one, so a server written as `const S = @This()` has to become a named `extern struct` instead.");

    return struct {
        pub const fields: []const abi.Field = collect(T, "", 0);
        pub const desc: abi.Struct = .{
            .name = .from(@typeName(T)),
            .size = @sizeOf(T),
            .alignment = @alignOf(T),
            .fields = .from(fields),
        };
        pub const hash: abi.StructHash = .of(&desc);
        pub const default: T = defaultOf(T);
    };
}

fn collect(comptime T: type, comptime prefix: []const u8, comptime base: u64) []const abi.Field {
    @setEvalBranchQuota(100_000);
    const info = @typeInfo(T).@"struct";
    var out: []const abi.Field = &.{};
    for (info.field_names, info.field_types, info.field_attrs) |name, F, attrs| {
        if(attrs.@"comptime" or F == void) continue;
        const path = prefix ++ name;
        const offset = base + @offsetOf(T, name);

        if(@typeInfo(F) == .@"struct" and @typeInfo(F).@"struct".layout == .@"packed" and !isExplicit(F)) {
            @compileError("keel: field `" ++ path ++ "` of `" ++ @typeName(T) ++ "` is a packed struct, keel cannot track its bit layout, " ++
                "wrap it in keel.field.Opaque(" ++ @typeName(F) ++ ")");
        } else if(@typeInfo(F) == .@"enum" and @typeInfo(F).@"enum".mode == .exhaustive) {
            @compileError("keel: field `" ++ path ++ "` of `" ++ @typeName(T) ++ "` is an exhaustive enum, keel can write any value into it, " ++
                "make it non-exhaustive with `_` or wrap it in keel.field.Opaque(" ++ @typeName(F) ++ ")");
        } else if(isExplicit(F)) {
            out = out ++ [_]abi.Field{explicit(F, path, offset + @offsetOf(F, "value"))};
        } else if(map(F)) |m| {
            out = out ++ [_]abi.Field{.{.name = .from(path), .offset = offset, .size = m.size, .count = m.count, .kind = m.kind, .shape = m.shape}};
        } else if(@typeInfo(F) == .@"struct" and !@typeInfo(F).@"struct".is_tuple) {
            // the root is checked in `Describe`; nesting is where reordering actually bites
            if(@typeInfo(F).@"struct".layout != .@"extern") @compileError("keel: field `" ++ path ++ "` of `" ++ @typeName(T) ++
                "` is `" ++ @typeName(F) ++ "`, which must be an `extern struct` for keel to describe where its fields sit");
            out = out ++ collect(F, path ++ ".", offset);
        } else if(@typeInfo(F) == .pointer and @typeInfo(F).pointer.size != .slice) {
            @compileError("keel: field `" ++ path ++ "` of `" ++ @typeName(T) ++ "` is a pointer, which may be null once it crosses keel, " ++
                "use ?" ++ @typeName(F) ++ " or keel.field.Opaque(" ++ @typeName(F) ++ ")");
        } else if(@typeInfo(F) == .pointer and @typeInfo(F).pointer.size == .slice) {
            @compileError("keel: field `" ++ path ++ "` of `" ++ @typeName(T) ++ "` is a Zig slice, which has no fixed layout, " ++
                "use keel.Slice, keel.ConstSlice or keel.Name instead");
        } else {
            @compileError("keel: field `" ++ path ++ "` of `" ++ @typeName(T) ++ "` has type `" ++ @typeName(F) ++
                "` that keel cannot map, wrap it in keel.field.Opaque(" ++ @typeName(F) ++ ")");
        }
    }
    return out;
}

fn explicit(comptime F: type, comptime path: []const u8, comptime offset: u64) abi.Field {
    decls.checkUnknown(F, &names.all);
    decls.checkRequired(F, &names.all, "an explicit field");
    if(!@hasField(F, "value")) @compileError("keel: `" ++ @typeName(F) ++ "` is an explicit field, it needs a `value` field");
    if(@TypeOf(@field(F, names.kind)) != abi.FieldKind) @compileError("keel: `" ++ @typeName(F) ++ "." ++ names.kind ++ "` must be a keel.abi.FieldKind");
    if(@TypeOf(@field(F, names.shape)) != abi.FieldShape) @compileError("keel: `" ++ @typeName(F) ++ "." ++ names.shape ++ "` must be a keel.abi.FieldShape");

    const V = @FieldType(F, "value");
    const f: abi.Field = .{
        .name = .from(path),
        .offset = offset,
        .size = @field(F, names.size),
        .count = @field(F, names.count),
        .kind = @field(F, names.kind),
        .shape = @field(F, names.shape),
    };
    const footprint = switch(f.shape) {
        .@"inline" => f.size * f.count,
        .pointer => @sizeOf(*anyopaque),
        .slice => @sizeOf(abi.Slice(anyopaque)),
        _ => @compileError("keel: field `" ++ path ++ "` has an unknown shape"),
    };
    if(footprint != @sizeOf(V)) @compileError(std.fmt.comptimePrint(
        "keel: field `{s}` is described as {d} bytes but `{s}` is {d} bytes", .{path, footprint, @typeName(V), @sizeOf(V)}));
    return f;
}

fn defaultOf(comptime T: type) T {
    const info = @typeInfo(T).@"struct";
    for (info.field_names, info.field_attrs) |name, attrs| {
        if(!attrs.@"comptime" and attrs.default_value_ptr == null)
            @compileError("keel: field `" ++ name ++ "` of `" ++ @typeName(T) ++ "` needs a default value");
    }
    return .{};
}


// ################################################################################ //
// # MAPPING                                                                      # //
// ################################################################################ //

const Mapping = struct {
    kind: abi.FieldKind,
    shape: abi.FieldShape = .@"inline",
    size: u64,
    count: u64 = 1,
};

fn map(comptime F: type) ?Mapping {
    if(F == abi.Name) return .{.kind = .text, .shape = .slice, .size = 1};
    if(abi.isSlice(F)) {
        const e = element(F.Elem);
        return .{.kind = e.kind, .shape = .slice, .size = e.size};
    }
    return switch(@typeInfo(F)) {
        .bool => .{.kind = .bool, .size = 1},
        .int => |i| switch(i.bits) {
            8, 16, 32, 64 => .{.kind = if(i.signedness == .signed) .sint else .uint, .size = i.bits / 8},
            else => null,
        },
        .float => |f| switch(f.bits) {
            32, 64 => .{.kind = .float, .size = f.bits / 8},
            else => null,
        },
        .@"enum" => |e| map(e.tag_type),
        .pointer => |p| if(p.size == .c) pointer(p.child) else null,
        .optional => |o| switch(@typeInfo(o.child)) {
            .pointer => |p| if(p.size == .slice) null else pointer(p.child),
            else => null,
        },
        .array => |a| array(a),
        else => null,
    };
}

fn array(comptime a: std.builtin.Type.Array) ?Mapping {
    if(a.len == 0) return null;
    if(a.child == u8) {
        if(a.sentinel()) |s| {
            // the terminator counts: `[8:0]u8` occupies nine bytes and a C mirror writes `char[9]`
            if(s == 0) return .{.kind = .text, .size = 1, .count = a.len + 1};
        } else return .{.kind = .uint, .size = 1, .count = a.len};
    }
    const e = map(a.child) orelse return null;
    if(e.shape != .@"inline" or e.kind == .text) return null;
    return .{.kind = e.kind, .size = e.size, .count = e.count * a.len};
}

fn pointer(comptime E: type) Mapping {
    const e = element(E);
    return .{.kind = e.kind, .shape = .pointer, .size = e.size};
}

fn element(comptime E: type) Mapping {
    switch(@typeInfo(E)) {
        .@"opaque", .@"fn" => return .{.kind = .@"opaque", .size = 0},
        else => {},
    }
    if(map(E)) |m| {
        if(m.shape == .@"inline" and m.kind != .text and m.count == 1) return .{.kind = m.kind, .size = m.size};
    }
    return .{.kind = .@"opaque", .size = @sizeOf(E)};
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

const testing = std.testing;

const Vec = extern struct { x: f32 = 0, y: f32 = 0 };
const Mode = enum(u8) { a, b, _ };
const anchor: u32 = 0;
const Flags = packed struct(u16) { on: bool = false, _pad: u15 = 0 };

const Sample = extern struct {
    flag: bool = false,
    count: u32 = 0,
    delta: i16 = 0,
    ratio: f64 = 0,
    name: [8:0]u8 = @splat(0),
    raw: [4]u8 = @splat(0),
    grid: [2][3]i32 = @splat(@splat(0)),
    pos: Vec = .{},
    mode: Mode = .a,
    flags: Opaque(Flags) = .{.value = .{}},
    target: ?*u32 = null,
    view: abi.Name = .empty,
    items: abi.ConstSlice(u64) = .empty,
    handle: Opaque(std.ArrayList(u8)) = .{.value = @splat(0)},
    label: Text(4) = .{.value = @splat(0)},
    own: Opaque(*const u32) = .{.value = &anchor},
    verts: abi.ConstSlice(Vec) = .empty,
    obj: ?*Vec = null,
    any: ?*anyopaque = null,
    callback: ?*const fn () void = null,
};

fn find(fields: []const abi.Field, name: []const u8) abi.Field {
    for (fields) |f| {
        if(std.mem.eql(u8, f.name.slice(), name)) return f;
    }
    unreachable;
}

test "mapping" {
    const d = Describe(Sample);
    const f = d.fields;
    try testing.expectEqual(abi.FieldKind.bool, find(f, "flag").kind);
    try testing.expectEqual(@as(u64, 4), find(f, "count").size);
    try testing.expectEqual(abi.FieldKind.sint, find(f, "delta").kind);
    try testing.expectEqual(abi.FieldKind.float, find(f, "ratio").kind);

    const name = find(f, "name");
    try testing.expectEqual(abi.FieldKind.text, name.kind);
    // the terminator is described, so the footprint is the storage
    try testing.expectEqual(@as(u64, 9), name.count);
    try testing.expectEqual(@as(u64, @sizeOf([8:0]u8)), name.footprint().?);
    try testing.expectEqual(abi.FieldKind.uint, find(f, "raw").kind);
    try testing.expectEqual(@as(u64, 6), find(f, "grid").count);

    try testing.expectEqual(@as(u64, @offsetOf(Sample, "pos") + @offsetOf(Vec, "y")), find(f, "pos.y").offset);
    try testing.expectEqual(@as(u64, 1), find(f, "mode").size);
    try testing.expectEqual(@as(u64, 2), find(f, "flags").size);
    try testing.expectEqual(abi.FieldShape.pointer, find(f, "target").shape);
    try testing.expectEqual(abi.FieldShape.slice, find(f, "view").shape);
    try testing.expectEqual(abi.FieldKind.text, find(f, "view").kind);
    try testing.expectEqual(@as(u64, 8), find(f, "items").size);

    const handle = find(f, "handle");
    try testing.expectEqual(abi.FieldKind.@"opaque", handle.kind);
    try testing.expectEqual(@as(u64, @sizeOf(std.ArrayList(u8))), handle.size);
    try testing.expectEqual(abi.FieldKind.text, find(f, "label").kind);
    try testing.expectEqual(abi.FieldKind.@"opaque", find(f, "own").kind);

    const verts = find(f, "verts");
    try testing.expect(verts.kind == .@"opaque" and verts.shape == .slice and verts.size == @sizeOf(Vec));
    const obj = find(f, "obj");
    try testing.expect(obj.kind == .@"opaque" and obj.shape == .pointer and obj.size == @sizeOf(Vec));
    const any = find(f, "any");
    try testing.expect(any.kind == .@"opaque" and any.shape == .pointer and any.size == 0);
    try testing.expectEqual(@as(u64, 0), find(f, "callback").size);

    try testing.expect(d.hash != .none);
    try testing.expectEqual(d.hash, abi.StructHash.of(&d.desc));
    try testing.expectEqual(@as(u32, 0), d.default.count);
}

test "an opaque field keeps its type's alignment and hands the type back" {
    try testing.expectEqual(@alignOf(std.ArrayList(u8)), @alignOf(Opaque(std.ArrayList(u8))));
    try testing.expectEqual(@sizeOf(std.ArrayList(u8)), @sizeOf(Opaque(std.ArrayList(u8))));

    var s: Sample = .{};
    try s.handle.get().append(testing.allocator, 7);
    defer s.handle.get().deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), s.handle.get().items.len);
    // a type with a C layout is kept as itself, so `get` is just a typed pointer to `value`
    try testing.expectEqual(&s.flags.value, s.flags.get());

    // const follows the state: what `Runtime.read` hands out cannot be written through
    const ro: *const Sample = &s;
    try testing.expectEqual(*const std.ArrayList(u8), @TypeOf(ro.handle.get()));
    try testing.expectEqual(*std.ArrayList(u8), @TypeOf(s.handle.get()));
    try testing.expectEqual(@as(usize, 1), ro.handle.get().items.len);
}

test "an optional pointer to a type with no C layout is describable" {
    const Private = struct { lock: u64 = 0, list: std.ArrayList(u8) = .empty };
    const State = extern struct { count: u32 = 0, inner: ?*Private = null };

    const inner = find(Describe(State).fields, "inner");
    try testing.expectEqual(abi.FieldShape.pointer, inner.shape);
    try testing.expectEqual(abi.FieldKind.@"opaque", inner.kind);
    try testing.expectEqual(@as(u64, @sizeOf(Private)), inner.size);
}
