const keel = @import("keel");
const Counter = @import("counter").Counter;
const options = @import("forwarder_options");

pub const Forwarder = extern struct {
    pub const keel_name = "forwarder";
    pub const keel_version = keel.Version.init(0, 1, 0);
    pub const keel_dependencies = .{.{"counter", keel.Version.init(0, 1, 0)}};
    pub const keel_errors = .{error.Full};
    pub const keel_actions = .{
        .init = keel.lifecycle(init, .{}),
        .relay = keel.action(relay, .{}),
    };
    pub const keel_patch = patch;
    pub const keel_deinit = deinit;
};

fn init(f: *Forwarder, rt: keel.Runtime) (keel.abi.Error || error{Full})!void {
    _ = f;
    _ = try rt.call(try rt.action(try rt.server(Forwarder), .relay), .{.amount = 0});
}

fn deinit(f: *Forwarder, rt: keel.Runtime) void {
    _ = f;
    const counter = rt.server(Counter) catch @panic("forwarder: counter is gone");
    _ = rt.call(rt.action(counter, .peek) catch unreachable, .{}) catch @panic("forwarder: counter was torn down first");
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
