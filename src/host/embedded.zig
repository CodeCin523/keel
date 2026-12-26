const std = @import("std");

pub const reserved = "keel";

pub fn reservedServer(name: []const u8) bool {
    if(!std.mem.startsWith(u8, name, "Keel")) return false;
    return name.len == 4 or std.ascii.isUpper(name[4]);
}


test "keel's own server names are reserved, and only those" {
    const expect = std.testing.expect;
    try expect(reservedServer("Keel"));
    try expect(reservedServer("KeelIo"));
    try expect(reservedServer("KeelPlatform"));
    // a capital after `Keel` is what makes it keel's: an author's own word stays theirs
    try expect(!reservedServer("Keelhaul"));
    try expect(!reservedServer("KeelhaulWorld"));
    try expect(!reservedServer("keelIo"));
    try expect(!reservedServer("MyKeelIo"));
    try expect(!reservedServer("Kee"));
    try expect(!reservedServer(""));
}
