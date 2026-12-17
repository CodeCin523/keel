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
    const host_options = b.addOptions();
    host_options.addOption(bool, "multi_threaded", b.option(bool, "multi-threaded", "Other threads than main may call keel: server locks and the reload gate (default: true)") orelse true);
    host_options.addOption(bool, "hot_reload", b.option(bool, "hot-reload", "Host.patch and everything reloading needs (default: true)") orelse true);
    host_options.addOption(bool, "ir", b.option(bool, "ir", "call_ir and the IR conversions (default: true)") orelse true);
    keel_host.addOptions("keel_host_options", host_options);

    b.addNamedLazyPath("include", b.path("include"));
    b.installDirectory(.{.source_dir = b.path("include"), .install_dir = .header, .install_subdir = ""});

    const dyn = target.result.dynamicLibSuffix();
    const options = b.addOptions();
    const plugins = b.addWriteFiles();

    var counter: *std.Build.Module = undefined;
    for (1..10) |variant| {
        const counter_options = b.addOptions();
        counter_options.addOption(u16, "variant", @intCast(variant));
        const counter_options_module = counter_options.createModule();
        const types = b.createModule(.{.root_source_file = b.path("examples/counter/Counter.zig"), .imports = &.{
            .{.name = "keel", .module = keel},
            .{.name = "counter_options", .module = counter_options_module},
        }});
        const lib = plugin(b, target, optimize, "counter", "examples/counter/plugin.zig", &.{
            .{.name = "keel", .module = keel},
            .{.name = "counter", .module = types},
            .{.name = "counter_options", .module = counter_options_module},
        });
        if(variant == 1) {
            counter = types;
            _ = plugins.addCopyFile(lib.getEmittedBin(), b.fmt("counter{s}", .{dyn}));
        } else {
            const dir = b.addWriteFiles();
            _ = dir.addCopyFile(lib.getEmittedBin(), b.fmt("counter{s}", .{dyn}));
            options.addOptionPathDirectory(b.fmt("counter_v{d}_dir", .{variant}), dir.getDirectory());
        }
    }

    var forwarder: *std.Build.Module = undefined;
    for (1..3) |variant| {
        const forwarder_options = b.addOptions();
        forwarder_options.addOption(bool, "refuse_patch", variant == 2);
        const types = b.createModule(.{.root_source_file = b.path("examples/forwarder/Forwarder.zig"), .imports = &.{
            .{.name = "keel", .module = keel},
            .{.name = "counter", .module = counter},
            .{.name = "forwarder_options", .module = forwarder_options.createModule()},
        }});
        const lib = plugin(b, target, optimize, "forwarder", "examples/forwarder/plugin.zig", &.{
            .{.name = "keel", .module = keel},
            .{.name = "forwarder", .module = types},
        });
        if(variant == 1) {
            forwarder = types;
            _ = plugins.addCopyFile(lib.getEmittedBin(), b.fmt("forwarder{s}", .{dyn}));
        } else {
            const dir = b.addWriteFiles();
            _ = dir.addCopyFile(lib.getEmittedBin(), b.fmt("forwarder{s}", .{dyn}));
            options.addOptionPathDirectory(b.fmt("forwarder_v{d}_dir", .{variant}), dir.getDirectory());
        }
    }

    var math: *std.Build.Module = undefined;
    for (1..3) |variant| {
        const math_options = b.addOptions();
        math_options.addOption(bool, "depends_on_counter", variant == 2);
        const types = b.createModule(.{.root_source_file = b.path("examples/math/Math.zig"), .imports = &.{
            .{.name = "keel", .module = keel},
            .{.name = "math_options", .module = math_options.createModule()},
        }});
        const lib = plugin(b, target, optimize, "math", "examples/math/plugin.zig", &.{
            .{.name = "keel", .module = keel},
            .{.name = "math", .module = types},
        });
        if(variant == 1) {
            math = types;
            _ = plugins.addCopyFile(lib.getEmittedBin(), b.fmt("math{s}", .{dyn}));
        } else {
            const dir = b.addWriteFiles();
            _ = dir.addCopyFile(lib.getEmittedBin(), b.fmt("math{s}", .{dyn}));
            options.addOptionPathDirectory(b.fmt("math_v{d}_dir", .{variant}), dir.getDirectory());
        }
    }
    options.addOptionPathDirectory("plugins_dir", plugins.getDirectory());

    for (1..3) |variant| {
        const c_flags = [_][]const u8{"-std=c11", "-Wall", "-Wextra", "-Werror", "-fvisibility=hidden"};
        const lib = b.addLibrary(.{.name = "ccounter", .linkage = .dynamic, .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
        })});
        lib.root_module.addIncludePath(b.path("include"));
        lib.root_module.addCSourceFile(.{
            .file = b.path("examples/cplugin/ccounter.c"),
            .flags = if(variant == 2) &(c_flags ++ .{"-DCCOUNTER_V2"}) else &c_flags,
        });
        const dir = b.addWriteFiles();
        _ = dir.addCopyFile(lib.getEmittedBin(), b.fmt("ccounter{s}", .{dyn}));
        options.addOptionPathDirectory(b.fmt("cplugin_v{d}_dir", .{variant}), dir.getDirectory());
    }

    const example_imports: []const std.Build.Module.Import = &.{
        .{.name = "keel", .module = keel},
        .{.name = "keel_host", .module = keel_host},
        .{.name = "counter", .module = counter},
        .{.name = "forwarder", .module = forwarder},
        .{.name = "math", .module = math},
        .{.name = "options", .module = options.createModule()},
    };

    const example = b.addExecutable(.{.name = "example", .root_module = b.createModule(.{
        .root_source_file = b.path("examples/app/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    })});
    b.step("run-example", "Run the example app with the example plugins").dependOn(&b.addRunArtifact(example).step);

    const test_step = b.step("test", "Run keel tests");
    const check_step = b.step("check", "Compile keel tests without running them");
    const example_tests = b.createModule(.{
        .root_source_file = b.path("examples/app/test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = example_imports,
    });
    const abi_h = b.addTranslateC(.{.root_source_file = b.path("include/keel/keel_abi.h"), .target = target, .optimize = optimize});
    const abi_check = b.createModule(.{
        .root_source_file = b.path("src/keel/abi_check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{.name = "keel", .module = keel},
            .{.name = "keel_abi_h", .module = abi_h.createModule()},
        },
    });
    for ([_]*std.Build.Module{keel, keel_host, example_tests, abi_check}) |mod| {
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

fn plugin(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, name: []const u8, root: []const u8, imports: []const std.Build.Module.Import) *std.Build.Step.Compile {
    return b.addLibrary(.{.name = name, .linkage = .dynamic, .root_module = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .imports = imports,
    })});
}
