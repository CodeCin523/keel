const std = @import("std");
const abi = @import("keel").abi;


// ################################################################################ //
// # VALIDATE                                                                     # //
// ################################################################################ //

pub fn validate(s: *const abi.Struct) abi.Error!void {
    if(!s.name.isValid() or !s.fields.isValid()) return error.InvalidArg;
    if(s.alignment == 0 or s.alignment & (s.alignment - 1) != 0) return error.InvalidArg;

    const fields = s.fields.items();
    for (fields, 0..) |f, i| {
        if(!f.name.isValid() or f.name.len == 0) return error.InvalidArg;
        for (fields[0..i]) |g| {
            if(g.name.eql(f.name)) return error.Duplicate;
        }

        switch(f.kind) {
            .bool, .uint, .sint, .float, .text, .@"opaque" => {},
            _ => return error.Unsupported,
        }
        switch(f.shape) {
            .@"inline", .pointer, .slice => {},
            _ => return error.Unsupported,
        }

        if(f.shape == .@"inline") {
            if(f.count == 0) return error.InvalidArg;
            const size_ok = switch(f.kind) {
                .bool, .text => f.size == 1,
                .uint, .sint => f.size == 1 or f.size == 2 or f.size == 4 or f.size == 8,
                .float => f.size == 4 or f.size == 8,
                else => true,
            };
            if(!size_ok) return error.InvalidArg;
        }

        const footprint = f.footprint() orelse return error.InvalidArg;
        const end = std.math.add(u64, f.offset, footprint) catch return error.InvalidArg;
        if(end > s.size) return error.InvalidArg;
    }
}


// ################################################################################ //
// # DECODE                                                                       # //
// ################################################################################ //

/// `out` already holds the defaults; absent fields and trailing array elements keep them.
pub fn decode(s: *const abi.Struct, args: abi.ArgList, out: []u8) abi.Error!void {
    if(out.len != s.size or !args.isValid()) return error.InvalidArg;

    const list = args.items();
    for (list, 0..) |arg, i| {
        if(!arg.path.isValid() or !arg.values.isValid()) return error.InvalidArg;
        for (list[0..i]) |prev| {
            if(prev.path.eql(arg.path)) return error.Duplicate;
        }
        const f = findField(s, arg.path) orelse return error.NotFound;
        try writeField(f, arg.values.items(), out[f.offset..]);
    }
}

fn writeField(f: *const abi.Field, values: []const abi.Scalar, dst: []u8) abi.Error!void {
    if(f.kind == .@"opaque" and f.shape == .@"inline") return error.Unsupported;

    switch(f.shape) {
        .pointer => store(?*anyopaque, dst, (try single(values, .ptr)).v.ptr),
        .slice => if(f.kind == .text) {
            const s = (try single(values, .str)).v.str;
            if(!s.isValid()) return error.InvalidArg;
            store(abi.Name, dst, s);
        } else {
            const s = (try single(values, .slice)).v.slc;
            if(!s.isValid()) return error.InvalidArg;
            store(abi.Slice(anyopaque), dst, s);
        },
        .@"inline" => {
            if(f.kind == .text) {
                const text = (try single(values, .str)).v.str;
                if(!text.isValid()) return error.InvalidArg;
                const bytes = text.slice();
                if(bytes.len > f.count) return error.ValueRange;
                @memcpy(dst[0..bytes.len], bytes);
                @memset(dst[bytes.len..f.count], 0);
                return;
            }
            if(values.len == 0) return error.InvalidArg;
            if(values.len > f.count) return error.ValueRange;
            for (values, 0..) |v, i| try writeScalar(f.kind, f.size, v, dst[i * f.size ..]);
        },
        _ => return error.Unsupported,
    }
}

fn writeScalar(kind: abi.FieldKind, size: u64, v: abi.Scalar, dst: []u8) abi.Error!void {
    switch(kind) {
        .bool => {
            if(v.kind != .bool) return error.TypeMismatch;
            dst[0] = @intFromBool(v.v.b != 0);
        },
        .uint, .sint => switch(v.kind) {
            .u64 => try writeInt(kind == .sint, size, dst, v.v.u),
            .i64 => try writeInt(kind == .sint, size, dst, v.v.i),
            else => return error.TypeMismatch,
        },
        .float => {
            if(v.kind != .f64) return error.TypeMismatch;
            if(size == 8) return store(f64, dst, v.v.f);
            if(std.math.isFinite(v.v.f) and @abs(v.v.f) > std.math.floatMax(f32)) return error.ValueRange;
            store(f32, dst, @floatCast(v.v.f));
        },
        else => return error.Unsupported,
    }
}

fn writeInt(signed: bool, size: u64, dst: []u8, v: anytype) abi.Error!void {
    switch(size) {
        1 => if(signed) try castStore(i8, dst, v) else try castStore(u8, dst, v),
        2 => if(signed) try castStore(i16, dst, v) else try castStore(u16, dst, v),
        4 => if(signed) try castStore(i32, dst, v) else try castStore(u32, dst, v),
        8 => if(signed) try castStore(i64, dst, v) else try castStore(u64, dst, v),
        else => unreachable,
    }
}

fn castStore(comptime T: type, dst: []u8, v: anytype) abi.Error!void {
    store(T, dst, std.math.cast(T, v) orelse return error.ValueRange);
}

fn single(values: []const abi.Scalar, kind: abi.ValueKind) abi.Error!abi.Scalar {
    if(values.len != 1) return error.InvalidArg;
    if(values[0].kind != kind) return error.TypeMismatch;
    return values[0];
}


// ################################################################################ //
// # ENCODE                                                                       # //
// ################################################################################ //

/// Everything returned lives in `scratch`. Inline OPAQUE fields are skipped.
pub fn encode(s: *const abi.Struct, bytes: []const u8, scratch: std.mem.Allocator) abi.Error!abi.ArgList {
    if(bytes.len != s.size) return error.InvalidArg;

    const fields = s.fields.items();
    var n: usize = 0;
    for (fields) |*f| {
        if(!hidden(f)) n += 1;
    }

    const args = try scratch.alloc(abi.Arg, n);
    var i: usize = 0;
    for (fields) |*f| {
        if(hidden(f)) continue;
        args[i] = .{.path = f.name, .values = .from(try readField(f, bytes[f.offset..], scratch))};
        i += 1;
    }
    return .from(args);
}

fn readField(f: *const abi.Field, src: []const u8, scratch: std.mem.Allocator) abi.Error![]const abi.Scalar {
    switch(f.shape) {
        .pointer => return one(scratch, .fromPtr(load(?*anyopaque, src))),
        .slice => return one(scratch, if(f.kind == .text) .fromStr(load(abi.Name, src)) else .fromSlice(load(abi.Slice(anyopaque), src))),
        .@"inline" => {
            if(f.kind == .text) {
                const buf = src[0..f.count];
                const len = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
                return one(scratch, .fromStr(.from(try scratch.dupe(u8, buf[0..len]))));
            }
            const values = try scratch.alloc(abi.Scalar, f.count);
            for (values, 0..) |*v, i| v.* = readScalar(f.kind, f.size, src[i * f.size ..]);
            return values;
        },
        _ => return error.Unsupported,
    }
}

fn readScalar(kind: abi.FieldKind, size: u64, src: []const u8) abi.Scalar {
    return switch(kind) {
        .bool => .{.kind = .bool, .v = .{.b = @intFromBool(src[0] != 0)}},
        .uint => .fromU64(switch(size) {
            1 => load(u8, src),
            2 => load(u16, src),
            4 => load(u32, src),
            else => load(u64, src),
        }),
        .sint => .fromI64(switch(size) {
            1 => load(i8, src),
            2 => load(i16, src),
            4 => load(i32, src),
            else => load(i64, src),
        }),
        .float => .fromF64(if(size == 4) load(f32, src) else load(f64, src)),
        else => unreachable,
    };
}

fn one(scratch: std.mem.Allocator, v: abi.Scalar) abi.Error![]const abi.Scalar {
    const out = try scratch.alloc(abi.Scalar, 1);
    out[0] = v;
    return out;
}


// ################################################################################ //
// # MIGRATE                                                                      # //
// ################################################################################ //

/// `new_bytes` already holds the new defaults; fields missing from `old` keep them.
/// Old array elements past the new count must still hold `old_default`'s value.
pub fn migrate(old: *const abi.Struct, old_bytes: []const u8, old_default: ?[]const u8, new: *const abi.Struct, new_bytes: []u8) abi.Error!void {
    if(old_bytes.len != old.size or new_bytes.len != new.size) return error.InvalidArg;
    if(old_default) |d| {
        if(d.len != old.size) return error.InvalidArg;
    }
    for (new.fields.items()) |*nf| {
        const of = findField(old, nf.name) orelse continue;
        try migrateField(of, old_bytes[of.offset..], if(old_default) |d| d[of.offset..] else null, nf, new_bytes[nf.offset..]);
    }
}

fn migrateField(of: *const abi.Field, src: []const u8, default: ?[]const u8, nf: *const abi.Field, dst: []u8) abi.Error!void {
    if(of.kind == nf.kind and of.shape == nf.shape and of.size == nf.size and of.count == nf.count) {
        const n = nf.footprint().?;
        @memcpy(dst[0..n], src[0..n]);
        return;
    }
    if(of.shape != nf.shape or of.kind == .@"opaque" or nf.kind == .@"opaque") return error.TypeMismatch;
    if(nf.shape != .@"inline") return error.TypeMismatch;

    if(nf.kind == .text or of.kind == .text) {
        if(nf.kind != of.kind) return error.TypeMismatch;
        const buf = src[0..of.count];
        const len = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
        if(len > nf.count) return error.ValueRange;
        @memcpy(dst[0..len], buf[0..len]);
        @memset(dst[len..nf.count], 0);
        return;
    }

    for (0..@min(of.count, nf.count)) |i| {
        try writeScalar(nf.kind, nf.size, readScalar(of.kind, of.size, src[i * of.size ..]), dst[i * nf.size ..]);
    }
    if(of.count > nf.count) {
        const dropped = src[nf.count * of.size .. of.count * of.size];
        if(default) |d| {
            if(!std.mem.eql(u8, dropped, d[nf.count * of.size .. of.count * of.size])) return error.ValueRange;
        } else if(!std.mem.allEqual(u8, dropped, 0)) return error.ValueRange;
    }
}


// ################################################################################ //
// # UTILS                                                                        # //
// ################################################################################ //

fn hidden(f: *const abi.Field) bool {
    return f.kind == .@"opaque" and f.shape == .@"inline";
}

fn findField(s: *const abi.Struct, name: abi.Name) ?*const abi.Field {
    for (s.fields.items()) |*f| {
        if(f.name.eql(name)) return f;
    }
    return null;
}

fn store(comptime T: type, dst: []u8, v: T) void {
    std.debug.assert(dst.len >= @sizeOf(T));
    @as(*align(1) T, @ptrCast(dst.ptr)).* = v;
}

fn load(comptime T: type, src: []const u8) T {
    std.debug.assert(src.len >= @sizeOf(T));
    return @as(*align(1) const T, @ptrCast(src.ptr)).*;
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

const testing = std.testing;

const Sample = extern struct {
    flag: u8 = 1,
    small: u16 = 7,
    neg: i32 = -5,
    ratio: f32 = 0.5,
    big: f64 = 2.0,
    name: [8]u8 = "hello\x00\x00\x00".*,
    arr: [3]u32 = .{10, 20, 30},
    ptr: ?*u32 = null,
    view: abi.Name = .empty,
    blob: u64 = 0xDEAD,
};

fn sampleField(comptime name: []const u8, size: u64, count: u64, kind: abi.FieldKind, shape: abi.FieldShape) abi.Field {
    return .{.name = .from(name), .offset = @offsetOf(Sample, name), .size = size, .count = count, .kind = kind, .shape = shape};
}

const sample_fields = [_]abi.Field{
    sampleField("flag", 1, 1, .bool, .@"inline"),
    sampleField("small", 2, 1, .uint, .@"inline"),
    sampleField("neg", 4, 1, .sint, .@"inline"),
    sampleField("ratio", 4, 1, .float, .@"inline"),
    sampleField("big", 8, 1, .float, .@"inline"),
    sampleField("name", 1, 8, .text, .@"inline"),
    sampleField("arr", 4, 3, .uint, .@"inline"),
    sampleField("ptr", 4, 1, .uint, .pointer),
    sampleField("view", 1, 1, .text, .slice),
    sampleField("blob", 8, 1, .@"opaque", .@"inline"),
};

fn sampleStruct(fields: []const abi.Field) abi.Struct {
    return .{.name = .from("Sample"), .size = @sizeOf(Sample), .alignment = @alignOf(Sample), .fields = .from(fields)};
}
const sample = sampleStruct(&sample_fields);

fn sampleArg(comptime path: []const u8, values: []const abi.Scalar) abi.Arg {
    return .{.path = .from(path), .values = .from(values)};
}

fn decodeOne(t: *Sample, a: abi.Arg) abi.Error!void {
    const list = [_]abi.Arg{a};
    return decode(&sample, .from(&list), std.mem.asBytes(t));
}

test "validate" {
    try validate(&sample);

    var bad = sample_fields;
    bad[1].size = 3;
    try testing.expectError(error.InvalidArg, validate(&sampleStruct(&bad)));

    bad = sample_fields;
    bad[6].count = 100;
    try testing.expectError(error.InvalidArg, validate(&sampleStruct(&bad)));

    bad = sample_fields;
    bad[2].name = .from("flag");
    try testing.expectError(error.Duplicate, validate(&sampleStruct(&bad)));

    bad = sample_fields;
    bad[0].kind = @enumFromInt(99);
    try testing.expectError(error.Unsupported, validate(&sampleStruct(&bad)));
}

test "decode" {
    var x: u32 = 42;
    const args = [_]abi.Arg{
        sampleArg("flag", &.{.{.kind = .bool, .v = .{.b = 0}}}),
        sampleArg("small", &.{.fromI64(300)}),
        sampleArg("neg", &.{.fromU64(9)}),
        sampleArg("big", &.{.fromF64(-1.25)}),
        sampleArg("name", &.{.fromStr(.from("hi"))}),
        sampleArg("arr", &.{.fromU64(1)}),
        sampleArg("ptr", &.{.fromPtr(&x)}),
        sampleArg("view", &.{.fromStr(.from("borrowed"))}),
    };
    var t: Sample = .{};
    try decode(&sample, .from(&args), std.mem.asBytes(&t));

    try testing.expectEqual(@as(u8, 0), t.flag);
    try testing.expectEqual(@as(u16, 300), t.small);
    try testing.expectEqual(@as(i32, 9), t.neg);
    try testing.expectEqual(@as(f32, 0.5), t.ratio);
    try testing.expectEqual(@as(f64, -1.25), t.big);
    try testing.expectEqualSlices(u8, "hi\x00\x00\x00\x00\x00\x00", &t.name);
    try testing.expectEqualSlices(u32, &.{1, 20, 30}, &t.arr);
    try testing.expectEqual(&x, t.ptr.?);
    try testing.expectEqualStrings("borrowed", t.view.slice());
    try testing.expectEqual(@as(u64, 0xDEAD), t.blob);

    try decodeOne(&t, sampleArg("flag", &.{.{.kind = .bool, .v = .{.b = 7}}}));
    try testing.expectEqual(@as(u8, 1), t.flag);
}

test "decode refusals" {
    var t: Sample = .{};
    try testing.expectError(error.ValueRange, decodeOne(&t, sampleArg("small", &.{.fromU64(70000)})));
    try testing.expectError(error.ValueRange, decodeOne(&t, sampleArg("small", &.{.fromI64(-1)})));
    try testing.expectError(error.ValueRange, decodeOne(&t, sampleArg("ratio", &.{.fromF64(1e300)})));
    try testing.expectError(error.ValueRange, decodeOne(&t, sampleArg("name", &.{.fromStr(.from("too long!"))})));
    try testing.expectError(error.ValueRange, decodeOne(&t, sampleArg("arr", &.{.fromU64(1), .fromU64(2), .fromU64(3), .fromU64(4)})));
    try testing.expectError(error.TypeMismatch, decodeOne(&t, sampleArg("small", &.{.fromF64(1)})));
    try testing.expectError(error.TypeMismatch, decodeOne(&t, sampleArg("flag", &.{.fromU64(1)})));
    try testing.expectError(error.InvalidArg, decodeOne(&t, sampleArg("arr", &.{})));
    try testing.expectError(error.NotFound, decodeOne(&t, sampleArg("nope", &.{.fromU64(1)})));
    try testing.expectError(error.Unsupported, decodeOne(&t, sampleArg("blob", &.{.fromU64(1)})));

    const dup = [_]abi.Arg{sampleArg("small", &.{.fromU64(1)}), sampleArg("small", &.{.fromU64(2)})};
    try testing.expectError(error.Duplicate, decode(&sample, .from(&dup), std.mem.asBytes(&t)));
}

test "encode" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    var x: u32 = 0;
    const t: Sample = .{.flag = 2, .ptr = &x, .view = .from("view")};
    const list = (try encode(&sample, std.mem.asBytes(&t), arena.allocator())).items();

    try testing.expectEqual(sample_fields.len - 1, list.len);
    try testing.expectEqualStrings("flag", list[0].path.slice());
    try testing.expectEqual(@as(u8, 1), list[0].values.items()[0].v.b);
    try testing.expectEqual(@as(i64, -5), list[2].values.items()[0].v.i);
    try testing.expectEqual(@as(f64, 0.5), list[3].values.items()[0].v.f);
    try testing.expectEqualStrings("hello", list[5].values.items()[0].v.str.slice());
    try testing.expectEqual(@as(usize, 3), list[6].values.len);
    try testing.expectEqual(@as(u64, 30), list[6].values.items()[2].v.u);
    try testing.expectEqual(@as(?*anyopaque, &x), list[7].values.items()[0].v.ptr);
    try testing.expectEqual(t.view.ptr, list[8].values.items()[0].v.str.ptr);
}

test "round trip" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const src: Sample = .{.flag = 0, .small = 9, .neg = -100, .ratio = 4.0, .name = "keel\x00\x00\x00\x00".*, .arr = .{4, 5, 6}};
    const ir = try encode(&sample, std.mem.asBytes(&src), arena.allocator());
    var dst: Sample = .{};
    try decode(&sample, ir, std.mem.asBytes(&dst));
    dst.blob = src.blob;
    try testing.expectEqualSlices(u8, std.mem.asBytes(&src), std.mem.asBytes(&dst));
}

test "opaque pointers and slices" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    const Vec = extern struct { x: f32, y: f32 };
    const Handles = extern struct { blob: u64 = 0, obj: ?*Vec = null, verts: abi.Slice(Vec) = .empty };
    const fields = [_]abi.Field{
        .{.name = .from("blob"), .offset = @offsetOf(Handles, "blob"), .size = 8, .count = 1, .kind = .@"opaque", .shape = .@"inline"},
        .{.name = .from("obj"), .offset = @offsetOf(Handles, "obj"), .size = @sizeOf(Vec), .count = 1, .kind = .@"opaque", .shape = .pointer},
        .{.name = .from("verts"), .offset = @offsetOf(Handles, "verts"), .size = @sizeOf(Vec), .count = 1, .kind = .@"opaque", .shape = .slice},
    };
    const s: abi.Struct = .{.name = .from("Handles"), .size = @sizeOf(Handles), .alignment = @alignOf(Handles), .fields = .from(&fields)};
    try validate(&s);

    var vecs = [_]Vec{.{.x = 1, .y = 2}, .{.x = 3, .y = 4}};
    const args = [_]abi.Arg{
        sampleArg("obj", &.{.fromPtr(&vecs[0])}),
        sampleArg("verts", &.{.fromSlice(abi.Slice(Vec).from(&vecs).erase())}),
    };
    var h: Handles = .{};
    try decode(&s, .from(&args), std.mem.asBytes(&h));
    try testing.expectEqual(&vecs[0], h.obj.?);
    try testing.expectEqual(@as(u64, 2), h.verts.len);
    try testing.expectEqual(@as(?[*]Vec, &vecs), h.verts.ptr);

    const blob = [_]abi.Arg{sampleArg("blob", &.{.fromU64(1)})};
    try testing.expectError(error.Unsupported, decode(&s, .from(&blob), std.mem.asBytes(&h)));

    const list = (try encode(&s, std.mem.asBytes(&h), arena.allocator())).items();
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("obj", list[0].path.slice());
    try testing.expectEqual(@as(?*anyopaque, &vecs[0]), list[0].values.items()[0].v.ptr);
    try testing.expectEqual(@as(u64, 2), list[1].values.items()[0].v.slc.len);
}

test "migrate" {
    const Old = extern struct { a: u16 = 0, b: i32 = 0, gone: u8 = 0, name: [4]u8 = @splat(0) };
    const New = extern struct { name: [8]u8 = @splat(0), b: i64 = 0, a: u64 = 0, fresh: u32 = 77 };
    const of = [_]abi.Field{
        .{.name = .from("a"), .offset = @offsetOf(Old, "a"), .size = 2, .count = 1, .kind = .uint, .shape = .@"inline"},
        .{.name = .from("b"), .offset = @offsetOf(Old, "b"), .size = 4, .count = 1, .kind = .sint, .shape = .@"inline"},
        .{.name = .from("gone"), .offset = @offsetOf(Old, "gone"), .size = 1, .count = 1, .kind = .uint, .shape = .@"inline"},
        .{.name = .from("name"), .offset = @offsetOf(Old, "name"), .size = 1, .count = 4, .kind = .text, .shape = .@"inline"},
    };
    const nf = [_]abi.Field{
        .{.name = .from("name"), .offset = @offsetOf(New, "name"), .size = 1, .count = 8, .kind = .text, .shape = .@"inline"},
        .{.name = .from("b"), .offset = @offsetOf(New, "b"), .size = 8, .count = 1, .kind = .sint, .shape = .@"inline"},
        .{.name = .from("a"), .offset = @offsetOf(New, "a"), .size = 8, .count = 1, .kind = .uint, .shape = .@"inline"},
        .{.name = .from("fresh"), .offset = @offsetOf(New, "fresh"), .size = 4, .count = 1, .kind = .uint, .shape = .@"inline"},
    };
    const os: abi.Struct = .{.name = .from("Old"), .size = @sizeOf(Old), .alignment = @alignOf(Old), .fields = .from(&of)};
    const ns: abi.Struct = .{.name = .from("New"), .size = @sizeOf(New), .alignment = @alignOf(New), .fields = .from(&nf)};

    const old: Old = .{.a = 7, .b = -3, .gone = 9, .name = "kee\x00".*};
    const old_default = std.mem.asBytes(&Old{});
    var new: New = .{};
    try migrate(&os, std.mem.asBytes(&old), old_default, &ns, std.mem.asBytes(&new));
    try testing.expectEqual(@as(u64, 7), new.a);
    try testing.expectEqual(@as(i64, -3), new.b);
    try testing.expectEqual(@as(u32, 77), new.fresh);
    try testing.expectEqualSlices(u8, "kee\x00\x00\x00\x00\x00", &new.name);

    var bad = nf;
    bad[1].kind = .float;
    const bs: abi.Struct = .{.name = .from("New"), .size = @sizeOf(New), .alignment = @alignOf(New), .fields = .from(&bad)};
    try testing.expectError(error.TypeMismatch, migrate(&os, std.mem.asBytes(&old), old_default, &bs, std.mem.asBytes(&new)));
}

test "migrate a shrinking array" {
    const Old = extern struct { slots: [4]u32 = .{0, 0, 5, 5} };
    const New = extern struct { slots: [2]u16 = @splat(0) };
    const of = [_]abi.Field{.{.name = .from("slots"), .offset = 0, .size = 4, .count = 4, .kind = .uint, .shape = .@"inline"}};
    const nf = [_]abi.Field{.{.name = .from("slots"), .offset = 0, .size = 2, .count = 2, .kind = .uint, .shape = .@"inline"}};
    const os: abi.Struct = .{.name = .from("Old"), .size = @sizeOf(Old), .alignment = @alignOf(Old), .fields = .from(&of)};
    const ns: abi.Struct = .{.name = .from("New"), .size = @sizeOf(New), .alignment = @alignOf(New), .fields = .from(&nf)};
    const old_default = std.mem.asBytes(&Old{});

    var new: New = .{};
    const unused: Old = .{.slots = .{1, 2, 5, 5}};
    try migrate(&os, std.mem.asBytes(&unused), old_default, &ns, std.mem.asBytes(&new));
    try testing.expectEqualSlices(u16, &.{1, 2}, &new.slots);

    const used: Old = .{.slots = .{1, 2, 3, 5}};
    try testing.expectError(error.ValueRange, migrate(&os, std.mem.asBytes(&used), old_default, &ns, std.mem.asBytes(&new)));
    try testing.expectError(error.ValueRange, migrate(&os, std.mem.asBytes(&unused), null, &ns, std.mem.asBytes(&new)));
}
