const std = @import("std");

// zig build                 the headers into zig-out/include
// zig build test            every test (unit, host, wrappers, refusals, standards, the example app,
//                           and the C/C++ example plugins through CMake when cmake is installed)
// zig build check           compiles what `test` runs, runs nothing
// zig build plugins         the example plugins into zig-out/plugins
// zig build run-example     the example app over zig-out/plugins, reloading them as they change
pub fn build(b: *std.Build) void {
    const ctx = Ctx.init(b);
    const scene = examples(ctx);

    const options = b.addOptions();
    const zig = zigFixtures(ctx, options);
    cFixtures(ctx, options);
    suites(ctx, zig, options);
    exampleRuns(ctx, scene);
    cmakeRuns(ctx, scene);
    refusals(ctx);
    standards(ctx);
    otherSystems(ctx);
}


// ################################################################################ //
// # KEEL                                                                         # //
// ################################################################################ //

const Ctx = struct {
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    keel: *std.Build.Module,
    keel_server: *std.Build.Module,
    keel_host: *std.Build.Module,
    host_options: *std.Build.Step.Options,
    test_step: *std.Build.Step,
    check_step: *std.Build.Step,

    fn init(b: *std.Build) Ctx {
        const target = b.standardTargetOptions(.{});
        const optimize = b.standardOptimizeOption(.{});

        // ######################################## //
        // # MODULES                              # //
        // ######################################## //

        const keel = b.addModule("keel", .{
            .root_source_file = b.path("src/keel/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        const keel_server = b.addModule("keel_server", .{
            .root_source_file = b.path("src/server/root.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{.name = "keel", .module = keel}},
        });
        const keel_host = b.addModule("keel_host", .{
            .root_source_file = b.path("src/host/root.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{.name = "keel", .module = keel}},
        });

        // ######################################## //
        // # HOST OPTIONS                         # //
        // ######################################## //

        const host_options = b.addOptions();
        host_options.addOption(bool, "multi_threaded", b.option(bool, "multi-threaded", "Other threads than main may call keel: server locks and the reload gate (default: true)") orelse true);
        host_options.addOption(bool, "hot_reload", b.option(bool, "hot-reload", "Host.patch and everything reloading needs (default: true)") orelse true);
        host_options.addOption(bool, "ir", b.option(bool, "ir", "call_ir and the IR conversions (default: true)") orelse true);
        const server_io = b.option(bool, "server-io", "Build the KeelIo server into the host (default: true)") orelse true;
        const server_log = b.option(bool, "server-log", "Build the KeelLog server into the host (default: true)") orelse true;
        // a server whose dependency was left out could never be started
        if(server_log and !server_io) std.debug.panic("keel: -Dserver-log needs -Dserver-io, KeelLog depends on KeelIo", .{});
        host_options.addOption(bool, "server_io", server_io);
        host_options.addOption(bool, "server_log", server_log);
        keel_host.addOptions("keel_host_options", host_options);
        keel_host.addImport("keel_server", keel_server);

        // ######################################## //
        // # HEADERS                              # //
        // ######################################## //

        b.addNamedLazyPath("include", b.path("include"));
        b.installDirectory(.{.source_dir = b.path("include"), .install_dir = .header, .install_subdir = ""});

        return .{
            .b = b,
            .target = target,
            .optimize = optimize,
            .keel = keel,
            .keel_server = keel_server,
            .keel_host = keel_host,
            .host_options = host_options,
            .test_step = b.step("test", "Run every keel test"),
            .check_step = b.step("check", "Compile the keel tests without running them"),
        };
    }

    fn module(ctx: Ctx, root: []const u8, imports: []const std.Build.Module.Import) *std.Build.Module {
        const mod = ctx.b.createModule(.{.root_source_file = ctx.b.path(root), .target = ctx.target, .optimize = ctx.optimize, .imports = imports});
        mod.addImport("keel", ctx.keel);
        return mod;
    }

    fn zigPlugin(ctx: Ctx, name: []const u8, root: []const u8, imports: []const std.Build.Module.Import) *std.Build.Step.Compile {
        return ctx.b.addLibrary(.{.name = name, .linkage = .dynamic, .root_module = ctx.module(root, imports)});
    }

    fn cPlugin(ctx: Ctx, name: []const u8, src: []const u8, flags: []const []const u8) *std.Build.Step.Compile {
        return ctx.cPluginFor(ctx.target, name, src, flags);
    }

    fn cPluginFor(ctx: Ctx, target: std.Build.ResolvedTarget, name: []const u8, src: []const u8, flags: []const []const u8) *std.Build.Step.Compile {
        const lib = ctx.b.addLibrary(.{.name = name, .linkage = .dynamic, .root_module = ctx.b.createModule(.{
            .target = target,
            .optimize = ctx.optimize,
            .link_libc = true,
            .link_libcpp = std.mem.endsWith(u8, src, ".cpp"),
        })});
        lib.root_module.addIncludePath(ctx.b.path("include"));
        lib.root_module.addCSourceFile(.{.file = ctx.b.path(src), .flags = flags});
        return lib;
    }

    fn libName(ctx: Ctx, name: []const u8) []const u8 {
        return ctx.b.fmt("{s}{s}", .{name, ctx.target.result.dynamicLibSuffix()});
    }

    // a directory holding only this library, under its plugin's file name
    fn dirOf(ctx: Ctx, lib: *std.Build.Step.Compile, name: []const u8) std.Build.LazyPath {
        const dir = ctx.b.addWriteFiles();
        _ = dir.addCopyFile(lib.getEmittedBin(), ctx.libName(name));
        return dir.getDirectory();
    }

    fn concat(ctx: Ctx, a: []const []const u8, b: []const []const u8) []const []const u8 {
        return std.mem.concat(ctx.b.allocator, []const u8, &.{a, b}) catch @panic("OOM");
    }
};

const c_flags = [_][]const u8{"-std=c11", "-Wall", "-Wextra", "-Werror", "-fvisibility=hidden"};
const cpp_flags = [_][]const u8{"-std=c++20", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-fvisibility=hidden"};


// ################################################################################ //
// # EXAMPLES                                                                     # //
// ################################################################################ //

const Logger = enum { c, abi };

const Scene = struct {
    app: *std.Build.Step.Compile,
    // clock and game, the plugins only zig builds
    zig_libs: [2]*std.Build.Step.Compile,
    // every plugin library, with each logger
    dirs: [2]std.Build.LazyPath,
};

// the scene: a pinned Zig clock, a Zig game, a C++ counter and a C logger (keel.h or keel_abi.h)
fn examples(ctx: Ctx) Scene {
    const b = ctx.b;
    const logger = b.option(Logger, "logger", "Which example logger to load: c (keel.h) or abi (keel_abi.h) (default: c)") orelse .c;

    // ######################################## //
    // # PLUGINS                              # //
    // ######################################## //

    const clock = ctx.module("examples/zig/clock/Clock.zig", &.{});
    const game = ctx.module("examples/zig/game/Game.zig", &.{});
    const libs = [_]*std.Build.Step.Compile{
        ctx.zigPlugin("clock", "examples/zig/clock/plugin.zig", &.{.{.name = "clock", .module = clock}}),
        ctx.zigPlugin("game", "examples/zig/game/plugin.zig", &.{.{.name = "game", .module = game}}),
        ctx.cPlugin("counter", "examples/cpp/counter/counter.cpp", &cpp_flags),
    };
    const loggers = [_]*std.Build.Step.Compile{
        ctx.cPlugin("logger", "examples/c/logger/logger.c", &c_flags),
        ctx.cPlugin("logger", "examples/abi/logger/logger.c", &c_flags),
    };

    const plugins = b.step("plugins", "Build the example plugins into zig-out/plugins (the running example reloads them)");
    for (libs ++ .{loggers[@intFromEnum(logger)]}) |lib| {
        plugins.dependOn(&b.addInstallArtifact(lib, .{.dest_dir = .{.override = .{.custom = "plugins"}}}).step);
    }

    // ######################################## //
    // # APP                                  # //
    // ######################################## //

    const app = b.addExecutable(.{.name = "example", .root_module = ctx.module("examples/app/main.zig", &.{
        .{.name = "keel_host", .module = ctx.keel_host},
        .{.name = "clock", .module = clock},
        .{.name = "game", .module = game},
    })});
    const run = b.addRunArtifact(app);
    run.addDirectoryArg(b.graph.path(.install_prefix, "plugins"));
    run.addPassthruArgs();
    run.step.dependOn(plugins);
    b.step("run-example", "Run the example app; edit a plugin and `zig build plugins` while it runs").dependOn(&run.step);

    var dirs: [2]std.Build.LazyPath = undefined;
    for (loggers, &dirs) |l, *dir| {
        const files = b.addWriteFiles();
        for (libs ++ .{l}) |lib| _ = files.addCopyFile(lib.getEmittedBin(), ctx.libName(lib.name));
        dir.* = files.getDirectory();
    }
    return .{.app = app, .zig_libs = .{libs[0], libs[1]}, .dirs = dirs};
}


// ################################################################################ //
// # TESTS                                                                        # //
// ################################################################################ //

// Fixtures are the plugins the tests load: built only for them, never shown as examples.
// Each fixture image lands in its own directory, handed to the tests as an `options` path.

// ######################################## //
// # ZIG FIXTURES                         # //
// ######################################## //

const ZigFixtures = struct { counter: *std.Build.Module, forwarder: *std.Build.Module, math: *std.Build.Module };

// counter in one image per reload rule the host tests check, forwarder and math in two;
// the base images share one directory, `zig_dir`
fn zigFixtures(ctx: Ctx, options: *std.Build.Step.Options) ZigFixtures {
    const b = ctx.b;
    const zig_dir = b.addWriteFiles();
    var out: ZigFixtures = undefined;

    for ([_][]const u8{"base", "doubled", "history", "no_take", "no_lifecycle", "label_u64", "pinned", "cycle", "copycat", "reserved_plugin", "reserved_server"}) |variant| {
        const counter_options = b.addOptions();
        counter_options.addOption([]const u8, "variant", variant);
        const types = ctx.module("tests/fixtures/zig/counter/Counter.zig", &.{.{.name = "counter_options", .module = counter_options.createModule()}});
        const lib = ctx.zigPlugin("counter", "tests/fixtures/zig/counter/plugin.zig", &.{.{.name = "counter", .module = types}});
        if(std.mem.eql(u8, variant, "base")) {
            out.counter = types;
            _ = zig_dir.addCopyFile(lib.getEmittedBin(), ctx.libName("counter"));
        } else {
            options.addOptionPathDirectory(b.fmt("counter_{s}_dir", .{variant}), ctx.dirOf(lib, "counter"));
        }
    }

    for ([_]bool{false, true}) |refuse_patch| {
        const forwarder_options = b.addOptions();
        forwarder_options.addOption(bool, "refuse_patch", refuse_patch);
        const types = ctx.module("tests/fixtures/zig/forwarder/Forwarder.zig", &.{
            .{.name = "counter", .module = out.counter},
            .{.name = "forwarder_options", .module = forwarder_options.createModule()},
        });
        const lib = ctx.zigPlugin("forwarder", "tests/fixtures/zig/forwarder/plugin.zig", &.{.{.name = "forwarder", .module = types}});
        if(refuse_patch) {
            options.addOptionPathDirectory("forwarder_refuse_patch_dir", ctx.dirOf(lib, "forwarder"));
        } else {
            out.forwarder = types;
            _ = zig_dir.addCopyFile(lib.getEmittedBin(), ctx.libName("forwarder"));
        }
    }

    for ([_]bool{false, true}) |depends_on_counter| {
        const math_options = b.addOptions();
        math_options.addOption(bool, "depends_on_counter", depends_on_counter);
        const types = ctx.module("tests/fixtures/zig/math/Math.zig", &.{.{.name = "math_options", .module = math_options.createModule()}});
        const lib = ctx.zigPlugin("math", "tests/fixtures/zig/math/plugin.zig", &.{.{.name = "math", .module = types}});
        if(depends_on_counter) {
            options.addOptionPathDirectory("math_depends_on_counter_dir", ctx.dirOf(lib, "math"));
        } else {
            out.math = types;
            _ = zig_dir.addCopyFile(lib.getEmittedBin(), ctx.libName("math"));
        }
    }

    options.addOptionPathDirectory("zig_dir", zig_dir.getDirectory());
    return out;
}

// ######################################## //
// # C AND C++ FIXTURES                   # //
// ######################################## //

// the same counter against keel_abi.h, keel.h and keel.hpp; `history` is the reload target
fn cFixtures(ctx: Ctx, options: *std.Build.Step.Options) void {
    const b = ctx.b;
    for ([_]struct { []const u8, []const u8, []const []const u8 }{
        .{"abi_counter", "tests/fixtures/abi/counter.c", &c_flags},
        .{"c_counter", "tests/fixtures/c/counter.c", &c_flags},
        .{"cpp_counter", "tests/fixtures/cpp/counter.cpp", &cpp_flags},
    }) |f| {
        options.addOptionPathDirectory(b.fmt("{s}_dir", .{f[0]}), ctx.dirOf(ctx.cPlugin(f[0], f[1], f[2]), f[0]));
        const history = ctx.cPlugin(f[0], f[1], ctx.concat(f[2], &.{"-DCOUNTER_HISTORY"}));
        options.addOptionPathDirectory(b.fmt("{s}_history_dir", .{f[0]}), ctx.dirOf(history, f[0]));
    }
    // linked_user links linked_base: refused before it runs
    const linked_base = ctx.cPlugin("linked_base", "tests/fixtures/abi/linked.c", &c_flags);
    const linked_user = ctx.cPlugin("linked_user", "tests/fixtures/abi/linked.c", ctx.concat(&c_flags, &.{"-DLINKED_USER"}));
    linked_user.root_module.linkLibrary(linked_base);
    const linked = b.addWriteFiles();
    _ = linked.addCopyFile(linked_base.getEmittedBin(), ctx.libName("linked_base"));
    _ = linked.addCopyFile(linked_user.getEmittedBin(), ctx.libName("linked_user"));
    options.addOptionPathDirectory("linked_dir", linked.getDirectory());
    options.addOptionPathDirectory("linked_base_dir", ctx.dirOf(linked_base, "linked_base"));
    options.addOptionPathDirectory("linked_user_dir", ctx.dirOf(linked_user, "linked_user"));

    // one library per file format, whatever the host, for DynLib.needs
    for ([_]struct { []const u8, []const u8 }{
        .{"needs_elf", "x86_64-linux-gnu"},
        .{"needs_pe", "x86_64-windows-gnu"},
        .{"needs_macho", "aarch64-macos"},
    }) |f| {
        const target = b.resolveTargetQuery(std.Target.Query.parse(.{.arch_os_abi = f[1]}) catch unreachable);
        options.addOptionPath(f[0], ctx.cPluginFor(target, "logger", "examples/c/logger/logger.c", &c_flags).getEmittedBin());
    }

    // the hud sees the counter's header, as `PLUGINS cpp_counter` does in tests/cmake
    const hud = ctx.cPlugin("cpp_hud", "tests/fixtures/cpp/hud.cpp", &cpp_flags);
    hud.root_module.addIncludePath(b.path("tests/fixtures/cpp"));
    options.addOptionPathDirectory("cpp_hud_dir", ctx.dirOf(hud, "cpp_hud"));
}

// ######################################## //
// # SUITES                               # //
// ######################################## //

// keel's and the host's unit tests, the header against abi.zig, and tests/ over the fixtures
fn suites(ctx: Ctx, zig: ZigFixtures, options: *std.Build.Step.Options) void {
    const b = ctx.b;
    const host_tests = ctx.module("tests/root.zig", &.{
        .{.name = "keel_host", .module = ctx.keel_host},
        .{.name = "counter", .module = zig.counter},
        .{.name = "forwarder", .module = zig.forwarder},
        .{.name = "math", .module = zig.math},
        .{.name = "options", .module = options.createModule()},
    });
    const abi_h = b.addTranslateC(.{.root_source_file = b.path("include/keel/keel_abi.h"), .target = ctx.target, .optimize = ctx.optimize});
    const abi_check = ctx.module("src/keel/abi_check.zig", &.{.{.name = "keel_abi_h", .module = abi_h.createModule()}});

    for ([_]*std.Build.Module{ctx.keel, ctx.keel_server, ctx.keel_host, host_tests, abi_check}) |mod| {
        const t = b.addTest(.{.root_module = mod});
        ctx.test_step.dependOn(&b.addRunArtifact(t).step);
        ctx.check_step.dependOn(&t.step);
    }
}

// ######################################## //
// # EXAMPLE RUNS                         # //
// ######################################## //

// the example app, 250 frames with each logger: the counter fills up twice
fn exampleRuns(ctx: Ctx, scene: Scene) void {
    for (scene.dirs) |dir| exampleRun(ctx, scene, dir);
    ctx.check_step.dependOn(&scene.app.step);
}

fn exampleRun(ctx: Ctx, scene: Scene, dir: std.Build.LazyPath) void {
    const run = ctx.b.addRunArtifact(scene.app);
    run.addDirectoryArg(dir);
    run.addArg("250");
    run.expectStdErrMatch("frame   240  counter 38  resets 2  clock 4.0s");
    run.expectExitCode(0);
    ctx.test_step.dependOn(&run.step);
}

// ######################################## //
// # CMAKE                                # //
// ######################################## //

// with the system compiler, when cmake is installed:
// - the C and C++ example plugins through keel_add_plugin, then the example app over them;
// - tests/cmake: a plugin seeing another's headers and linking an outside library, and CMake
//   refusing to link a plugin into another
fn cmakeRuns(ctx: Ctx, scene: Scene) void {
    const b = ctx.b;
    const cmake = b.findProgram(.{.names = &.{"cmake"}}) orelse return;

    const examples_out = cmakeBuild(ctx, cmake, ".", &.{"-DKEEL_EXAMPLES=ON"}, 0);
    const dir = b.addWriteFiles();
    dir.step.dependOn(examples_out.step);
    for (scene.zig_libs) |lib| _ = dir.addCopyFile(lib.getEmittedBin(), ctx.libName(lib.name));
    for ([_][]const u8{"counter", "logger"}) |name| {
        const file = b.fmt("{s}{s}", .{ctx.target.result.libPrefix(), ctx.libName(name)});
        _ = dir.addCopyFile(examples_out.dir.path(b, b.fmt("examples/{s}", .{file})), ctx.libName(name));
    }
    exampleRun(ctx, scene, dir.getDirectory());

    ctx.test_step.dependOn(cmakeBuild(ctx, cmake, "tests/cmake", &.{}, 0).step);
    ctx.test_step.dependOn(cmakeBuild(ctx, cmake, "tests/cmake", &.{"-DKEEL_LINK_A_PLUGIN=ON"}, 1).step);
}

const CMakeOut = struct { dir: std.Build.LazyPath, step: *std.Build.Step };

// configures `src`; when that must succeed (`code` 0) builds it too
fn cmakeBuild(ctx: Ctx, cmake: []const u8, src: []const u8, defines: []const []const u8, code: u8) CMakeOut {
    const b = ctx.b;
    const configure = b.addSystemCommand(&.{cmake, "-S"});
    configure.addDirectoryArg(b.path(src));
    configure.addArg("-B");
    const out = configure.addOutputDirectoryArg("cmake");
    configure.addArgs(defines);
    configure.has_side_effects = true;
    configure.expectExitCode(code);
    if(code != 0) {
        configure.expectStdErrMatch("may not be linked into another");
        return .{.dir = out, .step = &configure.step};
    }
    const compile = b.addSystemCommand(&.{cmake, "--build"});
    compile.addDirectoryArg(out);
    compile.has_side_effects = true;
    compile.expectExitCode(0);
    return .{.dir = out, .step = &compile.step};
}

// ######################################## //
// # REFUSALS                             # //
// ######################################## //

// what the wrappers must refuse to compile, and the message they give
fn refusals(ctx: Ctx) void {
    const b = ctx.b;
    for ([_]struct { []const u8, []const u8 }{
        .{"c/scalar_char.c", "keel_a_scalar_char_is_not_text_use_uint8_t_or_char_N"},
        .{"c/array_of_structs.c", "keel_arrays_hold_numbers_or_char_write_2d_arrays_flat_and_wrap_structs_in_KEEL_OPAQUE"},
        .{"c/char_pointer.c", "keel_char_pointers_are_not_text_use_KeelName_or_uint8_t"},
        .{"c/raw_slice.c", "keel_a_KeelSlice_has_no_element_type_use_KEEL_SLICE_E"},
        .{"c/char_slice.c", "keel_char_slices_are_not_text_use_KeelName"},
        .{"c/too_deep.c", "keel_structs_nest_at_most_four_levels_deep"},
        .{"c/wrong_signature.c", "S_add must be KeelOutcome S_add"},
        .{"c/readonly_flag.c", "READONLY comes from a const self"},
        .{"c/no_lifecycle.c", "needs a lifecycle action"},
        .{"c/const_lifecycle.c", "can't take a const self"},
        .{"c/in_cplusplus.cpp", "use keel.hpp in C++"},
        .{"cpp/not_trivially_copyable.cpp", "must be trivially copyable"},
        .{"cpp/not_aggregate.cpp", "must be an aggregate"},
        .{"cpp/scalar_char.cpp", "a char outside an inline char[N]"},
        .{"cpp/unfixed_enum.cpp", "fixed underlying type"},
        .{"cpp/array_of_structs.cpp", "arrays hold numbers only"},
        .{"cpp/reserved_member.cpp", "keel_member_names_starting_with_keel_are_reserved"},
        .{"cpp/error_zero.cpp", "an error enum has no value 0"},
        .{"cpp/no_lifecycle.cpp", "needs a lifecycle action"},
        .{"cpp/duplicate_action.cpp", "share a name"},
        .{"cpp/const_lifecycle.cpp", "a lifecycle action can't be const"},
        .{"cpp/lifecycle_through_call.cpp", "use Runtime::lifecycle"},
        .{"cpp/unknown_action.cpp", "no such action"},
        .{"cpp/read_not_pinned.cpp", "only pinned servers can be read"},
        .{"cpp/contract_mismatch.cpp", "differs from its keel_contract"},
        .{"cpp/in_c.c", "use keel.h in C"},
    }) |r| {
        const cpp = std.mem.endsWith(u8, r[0], ".cpp");
        const run = b.addSystemCommand(&.{b.graph.zig_exe, if(cpp) "c++" else "cc", if(cpp) "-std=c++20" else "-std=c11", "-Wall", "-Wextra", "-Werror", "-fno-exceptions", "-c", "-o"});
        _ = run.addOutputFileArg("refused.o");
        run.addPrefixedDirectoryArg("-I", b.path("include"));
        run.addFileArg(b.path(b.fmt("tests/refuse/{s}", .{r[0]})));
        run.expectExitCode(1);
        run.expectStdErrMatch(r[1]);
        ctx.test_step.dependOn(&run.step);
    }
}

// ######################################## //
// # STANDARDS                            # //
// ######################################## //

// the wrappers under the other standards they claim, and the raw ABI header alone
fn standards(ctx: Ctx) void {
    const b = ctx.b;
    const header = b.addWriteFiles();
    for ([_]struct { std.Build.LazyPath, []const u8 }{
        .{b.path("tests/fixtures/c/counter.c"), "-std=c17"},
        .{b.path("tests/fixtures/c/counter.c"), "-std=c23"},
        .{b.path("tests/fixtures/cpp/counter.cpp"), "-std=c++23"},
        .{b.path("tests/fixtures/cpp/hud.cpp"), "-std=c++23"},
        .{header.add("header.c", "#include \"keel/keel_abi.h\"\n"), "-std=c11"},
        .{header.add("header.cpp", "#include \"keel/keel_abi.h\"\n"), "-std=c++11"},
    }) |m| {
        const obj = b.addObject(.{.name = "standard", .root_module = b.createModule(.{
            .target = ctx.target,
            .optimize = ctx.optimize,
            .link_libc = true,
            .link_libcpp = std.mem.startsWith(u8, m[1], "-std=c++"),
        })});
        obj.root_module.addIncludePath(b.path("include"));
        obj.root_module.addIncludePath(b.path("tests/fixtures/cpp"));
        obj.root_module.addCSourceFile(.{.file = m[0], .flags = &.{m[1], "-Wall", "-Wextra", "-Wmissing-braces", "-Werror", "-fno-exceptions"}});
        ctx.test_step.dependOn(&obj.step);
        ctx.check_step.dependOn(&obj.step);
    }
}

// ######################################## //
// # OTHER SYSTEMS                          # //
// ######################################## //

// the host and the example app compiled, not run, for the systems this machine can't run: the
// library wrapper's other backends (LoadLibraryExW, dlopen on macOS) at least compile
fn otherSystems(ctx: Ctx) void {
    const b = ctx.b;
    for ([_][]const u8{"x86_64-windows", "aarch64-macos"}) |triple| {
        const target = b.resolveTargetQuery(std.Target.Query.parse(.{.arch_os_abi = triple}) catch unreachable);
        const keel = b.createModule(.{.root_source_file = b.path("src/keel/root.zig"), .target = target, .optimize = ctx.optimize});
        const keel_server = b.createModule(.{
            .root_source_file = b.path("src/server/root.zig"),
            .target = target,
            .optimize = ctx.optimize,
            .imports = &.{.{.name = "keel", .module = keel}},
        });
        const keel_host = b.createModule(.{
            .root_source_file = b.path("src/host/root.zig"),
            .target = target,
            .optimize = ctx.optimize,
            .link_libc = true,
            .imports = &.{.{.name = "keel", .module = keel}, .{.name = "keel_server", .module = keel_server}},
        });
        keel_host.addOptions("keel_host_options", ctx.host_options);
        const with_keel: []const std.Build.Module.Import = &.{.{.name = "keel", .module = keel}};
        const app = b.addExecutable(.{.name = "example", .root_module = b.createModule(.{
            .root_source_file = b.path("examples/app/main.zig"),
            .target = target,
            .optimize = ctx.optimize,
            .imports = &.{
                .{.name = "keel", .module = keel},
                .{.name = "keel_host", .module = keel_host},
                .{.name = "clock", .module = b.createModule(.{.root_source_file = b.path("examples/zig/clock/Clock.zig"), .target = target, .optimize = ctx.optimize, .imports = with_keel})},
                .{.name = "game", .module = b.createModule(.{.root_source_file = b.path("examples/zig/game/Game.zig"), .target = target, .optimize = ctx.optimize, .imports = with_keel})},
            },
        })});
        const host_tests = b.addTest(.{.root_module = keel_host});
        for ([_]*std.Build.Step{&app.step, &host_tests.step}) |step| {
            ctx.test_step.dependOn(step);
            ctx.check_step.dependOn(step);
        }
    }
}
