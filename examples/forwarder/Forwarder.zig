const keel = @import("keel");
const Counter = @import("counter");
const options = @import("forwarder_options");

const Forwarder = @This();

pub const keel_name = "forwarder";
pub const keel_version = keel.Version.init(0, 1, 0);
pub const keel_dependencies = .{.{"counter", keel.Version.init(0, 1, 0)}};
pub const keel_errors = .{error.Full};
pub const keel_actions = .{
    .init = keel.lifecycle(init, .{}),
    .relay = keel.action(relay, .{}),
};
pub const keel_patch = patch;

fn init(f: *Forwarder) void {
    _ = f;
}

fn patch(f: *Forwarder, rt: keel.Runtime) error{Full}!void {
    _ = f;
    _ = rt;
    if(options.refuse_patch) return error.Full;
}

fn relay(f: *Forwarder, rt: keel.Runtime, args: Counter.Amount) (keel.abi.Error || error{Full})!Counter.Total {
    _ = f;
    const counter = try rt.server(Counter);
    return rt.call(try rt.action(counter, .add), args);
}
