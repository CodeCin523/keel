const std = @import("std");
const keel = @import("keel");
const Host = @import("keel_host").Host;
const Counter = @import("counter");
const Math = @import("math");
const options = @import("options");

pub fn main() !void {
    const gpa = std.heap.smp_allocator;
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();

    var host: Host = undefined;
    try host.init(gpa, threaded.io(), .{});
    defer host.deinit();
    try host.build(options.plugins_dir);
    const rt = host.start();

    const counter = try rt.server(Counter);
    try rt.lifecycle(try rt.action(counter, .init), .{});
    const total = try rt.call(try rt.action(counter, .add), .{.amount = 5});
    std.debug.print("counter: {d}\n", .{total.total});

    const double = try rt.direct(try rt.action(try rt.server(Math), .double));
    std.debug.print("math: {d}\n", .{(try rt.call(double, .{.v = 21})).v});
}
