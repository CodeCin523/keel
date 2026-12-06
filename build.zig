const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // const gpu_server = b.option(bool, "gpu-server", "Build the GpuServer") orelse true;
    // const options = b.addOptions();
    // options.addOption(bool, "gpu_server", gpu_server);

    const keel = b.addModule("keel", .{
        .root_source_file = b.path("src/keel/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    // keel.addOptions("keel_options", options);

    const keel_host = b.addModule("keel_host", .{
        .root_source_file = b.path("src/host/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{.name = "keel", .module = keel}},
    });

    b.addNamedLazyPath("include", b.path("include"));
    b.installDirectory(.{.source_dir = b.path("include"), .install_dir = .header, .install_subdir = ""});

    const test_step = b.step("test", "Run keel tests");
    const check_step = b.step("check", "Compile keel tests without running them");
    const runtime_tests = b.createModule(.{
        .root_source_file = b.path("test/runtime.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{.name = "keel", .module = keel},
            .{.name = "keel_host", .module = keel_host},
        },
    });
    for ([_]*std.Build.Module{keel, keel_host, runtime_tests}) |mod| {
        const tests = b.addTest(.{.root_module = mod});
        test_step.dependOn(&b.addRunArtifact(tests).step);
        check_step.dependOn(&tests.step);
    }

    const header = b.addWriteFiles();
    const header_c = header.add("header.c", "#include \"keel/keel_abi.h\"\n");
    const header_cpp = header.add("header.cpp", "#include \"keel/keel_abi.h\"\n");
    const warnings = [_][]const u8{"-Wall", "-Wextra", "-Wmissing-braces", "-Werror"};
    for ([_]struct { std.Build.LazyPath, []const u8 }{.{header_c, "-std=c11"}, .{header_cpp, "-std=c++11"}}) |src| {
        const obj = b.addObject(.{.name = "header_check", .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        })});
        obj.root_module.addIncludePath(b.path("include"));
        obj.root_module.addCSourceFile(.{.file = src[0], .flags = &(warnings ++ .{src[1]})});
        test_step.dependOn(&obj.step);
        check_step.dependOn(&obj.step);
    }
}
