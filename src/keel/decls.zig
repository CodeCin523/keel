const std = @import("std");
const abi = @import("abi.zig");


// ################################################################################ //
// # NAMES                                                                        # //
// ################################################################################ //

pub const server = struct {
    pub const name = "keel_name";
    pub const version = "keel_version";
    pub const flags = "keel_flags";
    pub const actions = "keel_actions";
    pub const errors = "keel_errors";
    pub const dependencies = "keel_dependencies";
    pub const deinit = "keel_deinit";
    pub const patch = "keel_patch";

    pub const all = [_][]const u8{name, version, flags, actions, errors, dependencies, deinit, patch};
};

pub const field = struct {
    pub const kind = "keel_field_kind";
    pub const shape = "keel_field_shape";
    pub const size = "keel_field_size";
    pub const count = "keel_field_count";

    pub const all = [_][]const u8{kind, shape, size, count};
};

pub const action = "keel_action";

pub const symbol = struct {
    pub const package = abi.export_symbol_package;
    pub const build = abi.export_symbol_build;
};


// ################################################################################ //
// # CHECKS                                                                       # //
// ################################################################################ //

pub fn checkUnknown(comptime T: type, comptime names: []const []const u8) void {
    @setEvalBranchQuota(100_000);
    for (@typeInfo(T).@"struct".decl_names) |n| {
        if(!std.mem.startsWith(u8, n, "keel_")) continue;
        for (names) |k| {
            if(std.mem.eql(u8, k, n)) break;
        } else {
            if(closest(n, names)) |c| @compileError("keel: `" ++ @typeName(T) ++ "` declares unknown `" ++ n ++ "`, did you mean `" ++ c ++ "`?");
            @compileError("keel: `" ++ @typeName(T) ++ "` declares unknown `" ++ n ++ "`, the keel_ declarations are: " ++ joined(names));
        }
    }
}

pub fn checkRequired(comptime T: type, comptime names: []const []const u8, comptime what: []const u8) void {
    for (names) |n| {
        if(!@hasDecl(T, n)) @compileError("keel: `" ++ @typeName(T) ++ "` is not " ++ what ++ ", it needs `pub const " ++ n ++ "`");
    }
}


// ################################################################################ //
// # UTILS                                                                        # //
// ################################################################################ //

fn joined(comptime names: []const []const u8) []const u8 {
    var out: []const u8 = "";
    for (names, 0..) |k, i| out = out ++ (if(i == 0) "" else ", ") ++ k;
    return out;
}

fn closest(comptime name: []const u8, comptime names: []const []const u8) ?[]const u8 {
    @setEvalBranchQuota(100_000);
    var best: ?[]const u8 = null;
    var best_distance: usize = if(name.len / 3 > 2) name.len / 3 + 1 else 3;
    for (names) |k| {
        const d = distance(name, k);
        if(d < best_distance) {
            best = k;
            best_distance = d;
        }
    }
    return best;
}

fn distance(comptime a: []const u8, comptime b: []const u8) usize {
    @setEvalBranchQuota(100_000);
    var row: [b.len + 1]usize = undefined;
    for (&row, 0..) |*r, j| r.* = j;
    for (a, 0..) |ca, i| {
        var diagonal = row[0];
        row[0] = i + 1;
        for (b, 0..) |cb, j| {
            const above = row[j + 1];
            row[j + 1] = @min(@min(above + 1, row[j] + 1), diagonal + @intFromBool(ca != cb));
            diagonal = above;
        }
    }
    return row[b.len];
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

const testing = std.testing;

test "did you mean" {
    try testing.expectEqual(@as(usize, 1), comptime distance("keel_dependancies", "keel_dependencies"));
    try testing.expectEqualStrings("keel_dependencies", comptime closest("keel_dependancies", &server.all).?);
    try testing.expectEqualStrings("keel_patch", comptime closest("keel_pacth", &server.all).?);
    try testing.expectEqualStrings("keel_field_size", comptime closest("keel_field_sise", &field.all).?);
    try testing.expect(comptime closest("keel_something_else", &server.all) == null);
}

test "names match what keel generates" {
    const F = @import("field.zig").Opaque(u32);
    inline for (field.all) |n| try testing.expect(@hasDecl(F, n));

    const S = struct {
        pub const keel_name = "s";
        pub const keel_version = abi.Version.init(0, 1, 0);
        n: u32 = 0,
        fn get(s: *const @This()) void {
            _ = s;
        }
    };
    try testing.expect(@hasDecl(@import("action.zig").action(S.get, .{}), action));
}
