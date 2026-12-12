const abi = @import("abi.zig");
const server = @import("server.zig");
const decls = @import("decls.zig");


// ################################################################################ //
// # PACKAGES                                                                     # //
// ################################################################################ //

pub const PackageOptions = struct {
    name: []const u8,
    version: abi.Version,
    servers: []const type,
    dependencies: []const abi.Dependency = &.{},
};

pub fn Package(comptime options: PackageOptions) type {
    return struct {
        pub const manifest: abi.PackageManifest = .{
            .abi = .abi,
            .name = .from(options.name),
            .version = options.version,
            .dependencies = .from(options.dependencies),
        };

        pub fn build(b: ?*const abi.Builder) callconv(.c) abi.Outcome {
            const bld = b orelse return .invalid_arg;
            inline for (options.servers) |S| {
                const o = bld.register_server(bld, &server.Server(S).manifest);
                if(!o.isOk()) return o;
            }
            return .ok;
        }
    };
}

pub fn exportPackage(comptime options: PackageOptions) void {
    const P = Package(options);
    @export(&P.manifest, .{.name = decls.symbol.package});
    @export(&P.build, .{.name = decls.symbol.build});
}
