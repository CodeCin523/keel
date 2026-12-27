const std = @import("std");
const keel = @import("keel");

pub const version = keel.Version.init(0, 1, 0);

pub const Io = @import("io.zig").Io;
pub const Log = @import("log.zig").Log;

test {
    _ = @import("io.zig");
    _ = @import("log.zig");
}

test "what the host will register is a well formed server" {
    const testing = std.testing;
    const io = &keel.Server(Io).manifest;
    const log = &keel.Server(Log).manifest;
    try testing.expectEqualStrings("KeelIo", io.name.slice());
    try testing.expectEqualStrings("KeelLog", log.name.slice());

    // Registering them is unordered: nothing resolves a dependency as a server is committed. What
    // is ordered is the `init` calls, since the host requires a dependency to be alive by then.
    try testing.expectEqual(@as(u64, 1), log.dependencies.len);
    try testing.expectEqualStrings("KeelIo", log.dependencies.items()[0].name.slice());
    for ([_]*const keel.abi.ServerManifest{io, log}) |m| {
        try testing.expect(!m.flags.no_lifecycle);
        try testing.expectEqualStrings("init", m.actions.items()[0].name.slice());
        try testing.expect(m.actions.items()[0].flags.lifecycle);
    }

    // KeelIo also hands out the host's Io, which only reads and is not part of starting it
    try testing.expectEqual(@as(u64, 1), log.actions.len);
    try testing.expectEqual(@as(u64, 2), io.actions.len);
    const host_io = io.actions.items()[1];
    try testing.expectEqualStrings("host_io", host_io.name.slice());
    try testing.expect(host_io.flags.readonly and !host_io.flags.lifecycle);

    // both state shapes: KeelIo holds the host's Io, KeelLog is allocated nothing at all
    try testing.expectEqual(@as(u64, @sizeOf(Io)), io.state.?.size);
    try testing.expectEqual(@as(u64, 0), log.state.?.size);
}
