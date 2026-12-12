const keel = @import("keel");
const Counter = @import("counter");

const Forwarder = @This();

pub const keel_name = "forwarder";
pub const keel_version = keel.Version.init(0, 1, 0);
pub const keel_dependencies = .{.{"counter", keel.Version.init(0, 1, 0)}};
pub const keel_errors = .{error.Full};
pub const keel_actions = .{
    .init = keel.lifecycle(init, .{}),
    .relay = keel.action(relay, .{}),
};

fn init(f: *Forwarder) void {
    _ = f;
}

fn relay(f: *Forwarder, rt: keel.Runtime, args: Counter.Amount) (keel.abi.Error || error{Full})!Counter.Total {
    _ = f;
    const counter = try rt.server(Counter);
    return rt.call(try rt.action(counter, .add), args);
}
