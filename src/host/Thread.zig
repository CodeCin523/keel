const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const Host = @import("Host.zig");

const Thread = @This();
const options = Host.build_options;

const safety = std.debug.runtime_safety;
const hold_write = Host.hold_write;
const hold_count = Host.hold_count;

pub const Local = struct {
    current: ?*Thread = null,
    patching: bool = false,
    error_buf: [256]u8 = undefined,
    error_len: u16 = 0,
};
pub threadlocal var local: Local = .{};

host: *Host,
scratch: []u8,
scratch_cur: u64,
holds: []u16,
non_pinned: u32,
locks: u32,
started: bool,
parked: std.atomic.Value(bool),
next_free: ?*Thread,

pub const Entered = enum { ok, reloaded, denied, capacity };

pub fn init(t: *Thread, host: *Host) void {
    t.host = host;
    t.scratch_cur = 0;
    t.non_pinned = 0;
    t.locks = 0;
    t.started = true;
    t.parked = .init(false);
    t.next_free = null;
}

pub fn fromRt(rt: ?*const abi.Runtime) abi.Error!*Thread {
    _ = try Host.fromRt(rt);
    return local.current orelse if(safety) error.BadState else unreachable;
}

pub fn beginPatch() ?*Thread {
    const t = local.current;
    local.current = null;
    local.patching = true;
    return t;
}
pub fn endPatch(t: ?*Thread) void {
    local.current = t;
    local.patching = false;
}

pub inline fn enterServer(t: *Thread, server: abi.ServerId, write: bool) Entered {
    const i = @intFromEnum(server);
    const guard = &t.host.guards[i];
    const h = t.holds[i];
    var entered: Entered = .ok;
    if(h != 0) {
        if(write and h & hold_write == 0) return .denied;
        if(h & hold_count == hold_count) return .capacity;
        t.holds[i] = h + 1;
    } else {
        if(!guard.self_sync) {
            if(comptime options.multi_threaded) {
                const got = if(write) guard.lock.tryLock(t.host.io) else guard.lock.tryLockShared(t.host.io);
                if(!got and t.waitLock(&guard.lock, write)) entered = .reloaded;
            }
            t.locks += 1;
        }
        t.holds[i] = if(write) hold_write | 1 else 1;
    }
    if(!guard.pinned) t.non_pinned += 1;
    return entered;
}

fn waitLock(t: *Thread, lock: *std.Io.RwLock, write: bool) bool {
    const host = t.host;
    if(!options.hot_reload or t.non_pinned != 0 or t.locks != 0) {
        if(write) lock.lockUncancelable(host.io) else lock.lockSharedUncancelable(host.io);
        return false;
    }
    t.parked.store(true, .seq_cst);
    const start = host.epoch.load(.seq_cst);
    if(start & 1 != 0) host.drain();
    while(true) {
        if(write) lock.lockUncancelable(host.io) else lock.lockSharedUncancelable(host.io);
        t.parked.store(false, .seq_cst);
        const epoch = host.epoch.load(.seq_cst);
        if(epoch & 1 == 0) return epoch != start;
        if(write) lock.unlock(host.io) else lock.unlockShared(host.io);
        t.parked.store(true, .seq_cst);
        host.drain();
        host.waitReload(epoch);
    }
}

pub fn unpark(t: *Thread) void {
    const host = t.host;
    while(true) {
        t.parked.store(false, .seq_cst);
        const epoch = host.epoch.load(.seq_cst);
        if(epoch & 1 == 0) return;
        t.parked.store(true, .seq_cst);
        host.drain();
        host.waitReload(epoch);
    }
}

pub inline fn leaveServer(t: *Thread, server: abi.ServerId) void {
    const i = @intFromEnum(server);
    const guard = &t.host.guards[i];
    const h = t.holds[i];
    if(!guard.pinned) t.non_pinned -= 1;
    if(h & hold_count > 1) {
        t.holds[i] = h - 1;
        return;
    }
    t.holds[i] = 0;
    if(guard.self_sync) return;
    t.locks -= 1;
    if(comptime !options.multi_threaded) return;
    if(h & hold_write != 0) guard.lock.unlock(t.host.io) else guard.lock.unlockShared(t.host.io);
}

pub inline fn push(t: *Thread, size: u64, alignment: u64) ?[*]u8 {
    if(safety and !validAlign(alignment)) return null;
    const base = @intFromPtr(t.scratch.ptr);
    const end = std.math.add(u64, base + t.scratch_cur, alignment - 1) catch return null;
    const offset = (end & ~(alignment - 1)) - base;
    if(offset > t.scratch.len or size > t.scratch.len - offset) return null;
    t.scratch_cur = offset + size;
    return t.scratch.ptr + offset;
}
pub inline fn mark(t: *Thread) u64 {
    return t.scratch_cur;
}
pub inline fn restore(t: *Thread, m: u64) void {
    std.debug.assert(m <= t.scratch_cur);
    t.scratch_cur = m;
}

pub fn scratchAllocator(t: *Thread) std.mem.Allocator {
    return .{.ptr = t, .vtable = &.{
        .alloc = scratchAlloc,
        .resize = std.mem.Allocator.noResize,
        .remap = std.mem.Allocator.noRemap,
        .free = std.mem.Allocator.noFree,
    }};
}
fn scratchAlloc(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, _: usize) ?[*]u8 {
    const t: *Thread = @ptrCast(@alignCast(ptr));
    return t.push(len, alignment.toByteUnits());
}

pub inline fn validAlign(alignment: u64) bool {
    return alignment != 0 and alignment & (alignment - 1) == 0;
}


// ################################################################################ //
// # ERRORS                                                                       # //
// ################################################################################ //

pub fn lastError() []const u8 {
    return local.error_buf[0..local.error_len];
}
pub fn hasError() bool {
    return local.error_len != 0;
}
pub fn clearError() void {
    local.error_len = 0;
}

pub fn setError(msg: []const u8) void {
    const len = @min(msg.len, local.error_buf.len);
    @memcpy(local.error_buf[0..len], msg[0..len]);
    local.error_len = @intCast(len);
}

// "a: b", e.g. a library and why it can't load
pub fn setErrorPair(a: []const u8, b: []const u8) void {
    local.error_len = @intCast(appendError(appendError(0, a, ": "), b, ""));
}

pub fn setCycle(names: []const abi.Name) void {
    var len: usize = 0;
    for (names) |n| len = appendError(len, n.slice(), " -> ");
    if(names.len != 0) len = appendError(len, names[0].slice(), "");
    local.error_len = @intCast(len);
}

fn appendError(at: usize, text: []const u8, sep: []const u8) usize {
    var len = at;
    for ([_][]const u8{text, sep}) |part| {
        const n = @min(part.len, local.error_buf.len - len);
        @memcpy(local.error_buf[len..][0..n], part[0..n]);
        len += n;
    }
    return len;
}

pub fn fail(outcome: abi.Outcome) abi.Outcome {
    if(local.error_len == 0) {
        if(std.enums.tagName(abi.Outcome, outcome)) |name| setError(name);
    }
    return outcome;
}
