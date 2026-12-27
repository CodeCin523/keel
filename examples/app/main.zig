const std = @import("std");
const keel = @import("keel");
const Host = @import("keel_host").Host;
const Clock = @import("clock").Clock;
const Game = @import("game").Game;

// A frame loop over the example plugins. While it runs, edit a plugin and `zig build plugins`:
// the app sees the library change and reloads it, states and all.
//   zig build run-example                   runs until stopped
//   zig build run-example -- 600            runs 600 frames
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if(args.len < 2) return error.MissingPluginDir;
    const dir = args[1];
    const frames: ?u64 = if(args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else null;

    var host: Host = undefined;
    try host.init(init.gpa, init.io, .{});
    defer host.deinit();
    try host.build(dir);
    try run(&host, host.start(), dir, frames);
}

fn run(host: *Host, rt: keel.Runtime, dir: []const u8, frames: ?u64) !void {
    // lifecycles run in dependency order: the logger, the counter that logs, the game that counts
    // (the clock is pinned and has none)
    for ([_][]const u8{"logger", "counter", "game"}) |name| {
        const action = try rt.findAction(try rt.findServer(name), "init");
        try rt.raw.call_lifecycle(rt.raw, action, .none, null, .none, null).check();
    }

    const clock = try rt.server(Clock);
    const tick = try rt.direct(try rt.action(clock, .tick));
    const game = try rt.server(Game);
    const frame = try rt.action(game, .frame);
    const status = try rt.action(game, .status);

    var stamp = try libraries(host.io, dir);
    var n: u64 = 0;
    while(frames == null or n < frames.?) : (n += 1) {
        // a direct call skips keel, so taking the clock's lock is ours to do
        try rt.enterWrite(clock);
        const now = rt.call(tick, .{.seconds = 1.0 / 60.0});
        try rt.leave(clock);
        try rt.call(frame, .{});

        if(n % 60 == 59) {
            const s = try rt.call(status, .{});
            std.debug.print("frame {d:>5}  counter {d}  resets {d}  clock {d:.1}s\n", .{s.frames, s.total, s.resets, (try now).seconds});
            if(comptime Host.build_options.hot_reload) try reload(host, rt, dir, &stamp);
        }
        if(frames == null) try std.Io.sleep(host.io, .fromMilliseconds(16), .awake);
    }
}

fn reload(host: *Host, rt: keel.Runtime, dir: []const u8, stamp: *u64) !void {
    const latest = try libraries(host.io, dir);
    if(latest == stamp.*) return;
    stamp.* = latest;
    if(host.patch(dir, .fromMilliseconds(1000))) {
        std.debug.print("reloaded\n", .{});
    } else |e| {
        std.debug.print("reload refused: {s} ({s})\n", .{@errorName(e), rt.lastError()});
    }
}

// changes when a library in the directory is added, removed or rebuilt
fn libraries(io: std.Io, dir_path: []const u8) !u64 {
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{.iterate = true});
    defer dir.close(io);
    var hash: std.hash.Wyhash = .init(0);
    var it = dir.iterate();
    while(try it.next(io)) |entry| {
        if(!std.mem.endsWith(u8, entry.name, @import("builtin").target.dynamicLibSuffix())) continue;
        const stat = try dir.statFile(io, entry.name, .{});
        hash.update(entry.name);
        hash.update(std.mem.asBytes(&stat.mtime.nanoseconds));
        hash.update(std.mem.asBytes(&stat.size));
    }
    return hash.final();
}
