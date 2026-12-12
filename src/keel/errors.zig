const std = @import("std");
const abi = @import("abi.zig");
const Runtime = @import("Runtime.zig");
const server = @import("server.zig");


// ################################################################################ //
// # ERRORS                                                                       # //
// ################################################################################ //

pub fn Errors(comptime list: anytype) type {
    checkErrors(list);
    var E = abi.Error;
    inline for (list) |e| E = E || @TypeOf(e);
    return E;
}

pub fn checkErrors(comptime list: anytype) void {
    inline for (list, 0..) |e, i| {
        if(@typeInfo(@TypeOf(e)) != .error_set) @compileError("keel: keel_errors only holds errors");
        const name = @errorName(e);
        if(comptime isAbiError(name)) @compileError("keel: error." ++ name ++ " is a builtin keel error, it cannot be in keel_errors");
        inline for (list, 0..) |other, j| {
            if(j < i and comptime std.mem.eql(u8, @errorName(other), name)) @compileError("keel: error." ++ name ++ " is listed twice in keel_errors");
        }
    }
}

fn errorsOf(comptime S: type) @TypeOf(server.Decls(S).errors) {
    return server.Decls(S).errors;
}

fn isAbiError(comptime name: []const u8) bool {
    for (@typeInfo(abi.Error).error_set.error_names.?) |n| {
        if(std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

fn outcomeOf(comptime S: type, comptime err: anyerror) abi.Outcome {
    const name = @errorName(err);
    if(isAbiError(name)) return .fromError(@field(abi.Error, name));
    inline for (errorsOf(S), 0..) |e, i| {
        if(comptime std.mem.eql(u8, @errorName(e), name)) return @enumFromInt(abi.Outcome.user_base + 1 + i);
    }
    @compileError("keel: `" ++ @typeName(S) ++ "` returns error." ++ name ++ " which is not in its keel_errors");
}

pub fn errorOutcome(comptime S: type, e: anytype) abi.Outcome {
    switch(e) {
        inline else => |err| return comptime outcomeOf(S, err),
    }
}

pub fn outcomeError(comptime S: type, comptime E: type, o: abi.Outcome) E!void {
    if(o.isOk()) return;
    if(o.isUser()) {
        const i = @intFromEnum(o) - abi.Outcome.user_base;
        inline for (errorsOf(S), 0..) |e, j| {
            if(i == j + 1) {
                if(comptime inSet(E, @errorName(e))) return @field(E, @errorName(e));
                return error.User;
            }
        }
        return error.User;
    }
    return o.check();
}

fn inSet(comptime E: type, comptime name: []const u8) bool {
    for (@typeInfo(E).error_set.error_names.?) |n| {
        if(std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

pub fn fail(comptime S: type, rt: Runtime, e: anytype) abi.Outcome {
    if(rt.raw.last_error(rt.raw).len == 0) rt.raw.set_error(rt.raw, .from(@errorName(e)));
    return errorOutcome(S, e);
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

const testing = std.testing;

const Sample = struct {
    pub const keel_name = "sample";
    pub const keel_version = abi.Version.init(0, 1, 0);
    pub const keel_errors = .{error.Full, error.Locked};
    pub const Error = Errors(keel_errors);
};

test "errors" {
    try testing.expectEqual(@as(u32, abi.Outcome.user_base + 1), @intFromEnum(errorOutcome(Sample, error.Full)));
    try testing.expectEqual(@as(u32, abi.Outcome.user_base + 2), @intFromEnum(errorOutcome(Sample, error.Locked)));
    try testing.expectEqual(abi.Outcome.not_found, errorOutcome(Sample, @as(Sample.Error, error.NotFound)));

    try testing.expectError(error.Full, outcomeError(Sample, Sample.Error, @enumFromInt(abi.Outcome.user_base + 1)));
    try testing.expectError(error.Locked, outcomeError(Sample, Sample.Error, @enumFromInt(abi.Outcome.user_base + 2)));
    try testing.expectError(error.User, outcomeError(Sample, Sample.Error, @enumFromInt(abi.Outcome.user_base + 9)));
    try testing.expectError(error.NotFound, outcomeError(Sample, Sample.Error, .not_found));
    try outcomeError(Sample, Sample.Error, .ok);

    const Narrow = abi.Error || error{Full};
    try testing.expectError(error.Full, outcomeError(Sample, Narrow, @enumFromInt(abi.Outcome.user_base + 1)));
    try testing.expectError(error.User, outcomeError(Sample, Narrow, @enumFromInt(abi.Outcome.user_base + 2)));
}
