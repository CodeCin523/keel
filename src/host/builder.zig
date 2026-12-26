const std = @import("std");
const keel = @import("keel");
const abi = keel.abi;
const ir = @import("ir.zig");
const embedded = @import("embedded.zig");
const Host = @import("Host.zig");

const safety = std.debug.runtime_safety;


// ################################################################################ //
// # BUILDER TEMPLATE                                                             # //
// ################################################################################ //

fn registerServer(b: ?*const abi.Builder, manifest: ?*const abi.ServerManifest) callconv(.c) abi.Outcome {
    const bld = b orelse return if(safety) .invalid_arg else unreachable;
    const host: *Host = @constCast(@as(*const Host, @alignCast(@fieldParentPtr("builder", bld))));
    if(safety and bld.ctx != @as(?*anyopaque, host)) return .invalid_arg;
    const staged = host.staging orelse return if(safety) .bad_state else unreachable;
    const m = manifest orelse return if(safety) .invalid_arg else unreachable;

    if(!m.name.isValid() or m.name.len == 0 or !m.actions.isValid() or !m.dependencies.isValid()) return .invalid_arg;
    if(m.flags.hasUnknown()) return .unsupported;
    if(embedded.reservedServer(m.name.slice())) {
        Host.Thread.setError(m.name.slice());
        return .denied;
    }
    if(m.state) |t| ir.validate(t) catch |e| return .fromError(e);
    if(m.state != null and m.state_default == null) return .invalid_arg;
    for (m.dependencies.items()) |dep| {
        if(!dep.name.isValid() or dep.name.len == 0) return .invalid_arg;
    }

    const actions = m.actions.items();
    var has_lifecycle = false;
    for (actions, 0..) |*a, i| {
        if(!a.name.isValid() or a.name.len == 0 or a.func == null) return .invalid_arg;
        if(a.flags.hasUnknown()) return .unsupported;
        if(a.arg != null and a.arg_default == null) return .invalid_arg;
        has_lifecycle = has_lifecycle or a.flags.lifecycle;
        if(a.arg) |t| ir.validate(t) catch |e| return .fromError(e);
        if(a.ret) |t| ir.validate(t) catch |e| return .fromError(e);
        for (actions[0..i]) |*prev| {
            if(prev.name.eql(a.name)) return .duplicate;
        }
    }

    if(has_lifecycle == m.flags.no_lifecycle) return .invalid_arg;

    for (staged.items) |*other| {
        if(other.manifest.name.eql(m.name)) return .duplicate;
    }
    const copy = copyServer(host.arena.allocator(), m) catch return .out_of_memory;
    staged.append(host.gpa, .{.manifest = copy, .candidate = host.current_candidate}) catch return .out_of_memory;
    return .ok;
}

fn copyServer(a: std.mem.Allocator, m: *const abi.ServerManifest) std.mem.Allocator.Error!abi.ServerManifest {
    var out = m.*;
    out.name = try copyName(a, m.name);
    out.state = try copyStruct(a, m.state);
    out.state_default = try copyDefault(a, m.state, m.state_default);

    const deps = try a.dupe(abi.Dependency, m.dependencies.items());
    for (deps) |*d| d.name = try copyName(a, d.name);
    out.dependencies = .from(deps);

    const actions = try a.dupe(abi.ActionManifest, m.actions.items());
    for (actions) |*act| {
        act.name = try copyName(a, act.name);
        act.arg_default = try copyDefault(a, act.arg, act.arg_default);
        act.arg = try copyStruct(a, act.arg);
        act.ret = try copyStruct(a, act.ret);
    }
    out.actions = .from(actions);
    return out;
}

pub fn copyName(a: std.mem.Allocator, n: abi.Name) std.mem.Allocator.Error!abi.Name {
    return .from(try a.dupe(u8, n.slice()));
}

fn copyStruct(a: std.mem.Allocator, s: ?*const abi.Struct) std.mem.Allocator.Error!?*const abi.Struct {
    const t = s orelse return null;
    const fields = try a.dupe(abi.Field, t.fields.items());
    for (fields) |*f| f.name = try copyName(a, f.name);
    const out = try a.create(abi.Struct);
    out.* = .{.name = try copyName(a, t.name), .size = t.size, .alignment = t.alignment, .fields = .from(fields)};
    return out;
}

fn copyDefault(a: std.mem.Allocator, s: ?*const abi.Struct, default: ?*const anyopaque) std.mem.Allocator.Error!?*const anyopaque {
    const t = s orelse return null;
    const d = default orelse return null;
    if(t.size == 0) return null;
    const p = a.rawAlloc(t.size, .fromByteUnits(t.alignment), @returnAddress()) orelse return error.OutOfMemory;
    @memcpy(p[0..t.size], @as([*]const u8, @ptrCast(d)));
    return p;
}

pub const template: abi.Builder = .{
    .abi = .abi,
    .ctx = null,
    .register_server = registerServer,
};
