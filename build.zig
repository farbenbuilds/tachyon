const std = @import("std");

const FuzzTarget = struct {
    name: []const u8,
    path: []const u8,
};

fn testRootModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    zslay: *std.Build.Module,
) *std.Build.Module {
    const tachyon = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zslay", .module = zslay },
        },
    });

    const support = b.createModule(.{
        .root_source_file = b.path("tests/support.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "tachyon", .module = tachyon },
            .{ .name = "zslay", .module = zslay },
        },
    });

    return b.createModule(.{
        .root_source_file = b.path("tests/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "tachyon", .module = tachyon },
            .{ .name = "zslay", .module = zslay },
            .{ .name = "support", .module = support },
        },
    });
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zslay = b.dependency("zslay", .{
        .target = target,
        .optimize = optimize,
    }).module("zslay");

    const mod = b.addModule("tachyon", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zslay", .module = zslay },
        },
    });

    const lib = b.addLibrary(.{
        .linkage = .static,
        .name = "tachyon",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/c_api.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zslay", .module = zslay }},
        }),
    });
    b.installArtifact(lib);
    b.installFile("include/tachyon.h", "include/tachyon.h");

    const c_api_smoke_target = if (target.query.isNative() and target.result.os.tag == .linux) blk: {
        // Nix build sandboxes lack the host /lib64 loader, so a dynamically
        // linked C smoke cannot be spawned there. A musl static executable is
        // still native code and keeps the smoke runnable without a loader.
        var query = target.query;
        query.abi = .musl;
        break :blk b.resolveTargetQuery(query);
    } else target;
    const c_api_smoke_module = b.createModule(.{
        .target = c_api_smoke_target,
        .optimize = optimize,
        .link_libc = true,
    });
    const c_api_smoke = b.addExecutable(.{
        .name = "tachyon-c-api-smoke",
        .root_module = c_api_smoke_module,
    });
    c_api_smoke.root_module.addCSourceFile(.{
        .file = b.path("tests/c-api-test/smoke.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    c_api_smoke.root_module.addIncludePath(b.path("include"));
    c_api_smoke.root_module.linkLibrary(lib);

    const c_api_smoke_step = b.step("c-api-smoke", "Build and run the C API smoke test");
    const consumer = b.addLibrary(.{
        .name = "tachyon-consumer",
        .linkage = .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/module-test/anchor.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tachyon", .module = mod }},
        }),
    });
    const mixed = b.addExecutable(.{
        .name = "tachyon-mixed",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/module-test/mixed.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "tachyon", .module = mod }},
        }),
    });
    mixed.root_module.linkLibrary(consumer);
    mixed.root_module.linkLibrary(lib);
    const run_mixed = b.addRunArtifact(mixed);
    const mixed_step = b.step("test-mixed", "Link two Zig consumers with the C archive");
    mixed_step.dependOn(if (target.query.isNative()) &run_mixed.step else &mixed.step);

    const autobahn_server = b.addExecutable(.{
        .name = "tachyon-autobahn",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/autobahn-test/server.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "tachyon", .module = mod },
            },
        }),
    });

    const install_autobahn = b.addInstallArtifact(autobahn_server, .{});
    const autobahn_step = b.step("autobahn-server", "Build and install the Autobahn echo server");
    autobahn_step.dependOn(&install_autobahn.step);

    const examples_step = b.step("examples", "Build and install the WebSocket examples");
    addExample(b, examples_step, "tachyon-echo-server", "examples/echo_server.zig", mod, target, optimize);
    addExample(b, examples_step, "tachyon-echo-server-split", "examples/echo_server_split.zig", mod, target, optimize);
    addExample(b, examples_step, "tachyon-echo-client", "examples/echo_client.zig", mod, target, optimize);

    const benches_step = b.step("benches", "Build and install the benchmark tools");
    addExample(b, benches_step, "tachyon-load-test", "benches/load_test.zig", mod, target, optimize);
    addExample(b, benches_step, "tachyon-unmask", "benches/unmask.zig", mod, target, optimize);

    const test_debug = b.addTest(.{
        .root_module = testRootModule(b, target, .debug, zslay),
    });
    const test_safe = b.addTest(.{
        .root_module = testRootModule(b, target, .safe, zslay),
    });

    const run_test_debug = b.addRunArtifact(test_debug);
    const run_test_safe = b.addRunArtifact(test_safe);

    const test_step = b.step("test", "Run the Debug and ReleaseSafe test suites");
    test_step.dependOn(&run_test_debug.step);
    test_step.dependOn(&run_test_safe.step);

    if (target.query.isNative()) {
        const run_c_api_smoke = b.addRunArtifact(c_api_smoke);
        test_step.dependOn(&run_c_api_smoke.step);
        test_step.dependOn(&run_mixed.step);
        c_api_smoke_step.dependOn(&run_c_api_smoke.step);
    } else {
        c_api_smoke_step.dependOn(&c_api_smoke.step);
    }

    const test_debug_step = b.step("test-debug", "Run only the Debug test suite");
    test_debug_step.dependOn(&run_test_debug.step);

    const check_step = b.step("check", "Type-check the library and tests");
    check_step.dependOn(&lib.step);
    check_step.dependOn(&test_debug.step);
    check_step.dependOn(&test_safe.step);
    check_step.dependOn(&c_api_smoke.step);

    const fuzz_library = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .safe,
        .imports = &.{
            .{ .name = "zslay", .module = zslay },
        },
    });

    const fuzz_support = b.createModule(.{
        .root_source_file = b.path("tests/support.zig"),
        .target = target,
        .optimize = .safe,
        .imports = &.{
            .{ .name = "tachyon", .module = fuzz_library },
            .{ .name = "zslay", .module = zslay },
        },
    });

    // Zig 0.17.1 prints one report block per fuzz run step and names only its
    // first fuzz test, so every target needs its own step to report and budget
    // independently.
    const fuzz_targets = [_]FuzzTarget{
        .{ .name = "tachyon-fuzz-utf8", .path = "tests/utf8-test/utf8_test.zig" },
        .{ .name = "tachyon-fuzz-handshake", .path = "tests/fuzz-test/handshake_fuzz_test.zig" },
        .{ .name = "tachyon-fuzz-deflate", .path = "tests/fuzz-test/deflate_fuzz_test.zig" },
        .{ .name = "tachyon-fuzz-connection", .path = "tests/fuzz-test/connection_fuzz_test.zig" },
        .{ .name = "tachyon-fuzz-messages", .path = "tests/fuzz-test/message_fuzz_test.zig" },
        .{ .name = "tachyon-fuzz-fragments", .path = "tests/fuzz-test/state_fuzz_test.zig" },
    };

    const fuzz_step = b.step("fuzz", "Run fuzz tests; add --fuzz to generate inputs");
    for (fuzz_targets) |fuzz_target| {
        const fuzz_module = b.createModule(.{
            .root_source_file = b.path(fuzz_target.path),
            .target = target,
            .optimize = .safe,
            .imports = &.{
                .{ .name = "tachyon", .module = fuzz_library },
                .{ .name = "zslay", .module = zslay },
                .{ .name = "support", .module = fuzz_support },
            },
        });
        const fuzz_test = b.addTest(.{
            .name = fuzz_target.name,
            .root_module = fuzz_module,
            .filters = &.{"fuzz"},
        });
        fuzz_step.dependOn(&b.addRunArtifact(fuzz_test).step);
    }

    const run_valgrind = b.addSystemCommand(&.{
        "valgrind", "--error-exitcode=1", "--leak-check=full", "--track-origins=yes",
    });
    run_valgrind.addArtifactArg2(test_debug, .{});
    const valgrind_step = b.step("valgrind", "Run the Debug suite under Valgrind Memcheck");
    valgrind_step.dependOn(&run_valgrind.step);

    // kcov needs DWARF line tables, so the coverage build must use the LLVM
    // backend even though the ordinary Debug suite does not.
    const coverage_test = b.addTest(.{
        .name = "tachyon-coverage",
        .root_module = testRootModule(b, target, .debug, zslay),
        .use_llvm = true,
    });
    const coverage_dir = b.option(
        []const u8,
        "coverage-dir",
        "Output directory for the kcov report (default: zig-out/coverage)",
    ) orelse b.root.joinString(b.allocator, "zig-out/coverage") catch @panic("OOM");
    const coverage_source_dir = b.root.joinString(b.allocator, "src") catch @panic("OOM");
    // kcov opens the output directory instead of creating missing parents, so a
    // fresh checkout needs zig-out to exist before the run.
    const create_coverage_dir = b.addSystemCommand(&.{ "mkdir", "-p" });
    create_coverage_dir.addArg(coverage_dir);
    const run_coverage = b.addSystemCommand(&.{"kcov"});
    run_coverage.addArg(b.fmt("--include-path={s}", .{coverage_source_dir}));
    run_coverage.addArg(coverage_dir);
    run_coverage.addArtifactArg2(coverage_test, .{});
    run_coverage.has_side_effects = true;
    run_coverage.step.dependOn(&create_coverage_dir.step);
    const coverage_step = b.step("coverage", "Run the Debug suite under kcov (requires kcov on PATH)");
    coverage_step.dependOn(&run_coverage.step);

    const sanitize_module = testRootModule(b, target, .safe, zslay);
    sanitize_module.sanitize_thread = true;
    const sanitize_test = b.addTest(.{
        .name = "tachyon-tsan",
        .root_module = sanitize_module,
        .use_llvm = true,
    });
    const sanitize_step = b.step("sanitize", "Run the ReleaseSafe suite under ThreadSanitizer");
    const run_sanitize = b.addRunArtifact(sanitize_test);
    run_sanitize.setEnvironmentVariable("TSAN_OPTIONS", "halt_on_error=1");
    run_sanitize.has_side_effects = true;
    sanitize_step.dependOn(&run_sanitize.step);
}

fn addExample(
    b: *std.Build,
    step: *std.Build.Step,
    name: []const u8,
    root_source_file: []const u8,
    tachyon: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) void {
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(root_source_file),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "tachyon", .module = tachyon },
            },
        }),
    });
    const install = b.addInstallArtifact(exe, .{});
    step.dependOn(&install.step);
}
