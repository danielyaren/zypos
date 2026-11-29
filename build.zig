const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Shared dictionary binary format module (used by both dictgen and runtime)
    const dict_format_mod = b.createModule(.{
        .root_source_file = b.path("src/dict/format.zig"),
        .target = target,
        .optimize = optimize,
    });

    // Build-time dictionary compiler tool (runs on host in ReleaseFast for speed)
    const dictgen_format_mod = b.createModule(.{
        .root_source_file = b.path("src/dict/format.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseFast,
    });
    const dictgen_mod = b.createModule(.{
        .root_source_file = b.path("tools/dictgen/main.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseFast,
        .imports = &.{
            .{ .name = "dict_format", .module = dictgen_format_mod },
        },
    });
    const dictgen_exe = b.addExecutable(.{
        .name = "dictgen",
        .root_module = dictgen_mod,
    });
    const dictgen_step = b.step("dictgen", "Build the dictionary compiler tool");
    dictgen_step.dependOn(&b.addInstallArtifact(dictgen_exe, .{}).step);

    // Run dictgen at build time (cached automatically by Zig's build system)
    const run_dictgen = b.addRunArtifact(dictgen_exe);
    run_dictgen.addFileArg(b.path("assets/upstream/words.csv"));
    run_dictgen.addFileArg(b.path("assets/upstream/allowed.csv"));
    run_dictgen.addFileArg(b.path("assets/upstream/varcon.txt"));
    const dict_bin = run_dictgen.addOutputFileArg("dict.bin");
    const vars_bin = run_dictgen.addOutputFileArg("vars.bin");

    // Core zypos library module
    const zypos_mod = b.addModule("zypos", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "dict_format", .module = dict_format_mod },
        },
    });
    zypos_mod.addAnonymousImport("dict_bin", .{ .root_source_file = dict_bin });
    zypos_mod.addAnonymousImport("vars_bin", .{ .root_source_file = vars_bin });

    // Main zypos CLI executable
    const exe = b.addExecutable(.{
        .name = "zypos",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "zypos", .module = zypos_mod },
            },
        }),
    });
    b.installArtifact(exe);

    // Run step: `zig build run -- [args...]`
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run zypos");
    run_step.dependOn(&run_cmd.step);

    // Benchmark step: `zig build bench-dict`
    const dict_bench_exe = b.addExecutable(.{
        .name = "dict_bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/dict_bench.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "zypos", .module = zypos_mod },
            },
        }),
    });
    const bench_dict_step = b.step("bench-dict", "Run dictionary lookup microbenchmark");
    bench_dict_step.dependOn(&b.addRunArtifact(dict_bench_exe).step);

    // Full-corpus parity test against assets/upstream/words.csv
    const parity_mod = b.createModule(.{
        .root_source_file = b.path("tests/dict_parity.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zypos", .module = zypos_mod },
        },
    });
    parity_mod.addAnonymousImport("words_csv", .{
        .root_source_file = b.path("assets/upstream/words.csv"),
    });
    const parity_tests = b.addTest(.{ .root_module = parity_mod });

    // Test step: runs tests for core module, CLI executable, format, dictgen, and parity
    const format_tests = b.addTest(.{ .root_module = dict_format_mod });
    const mod_tests = b.addTest(.{ .root_module = zypos_mod });
    const exe_tests = b.addTest(.{ .root_module = exe.root_module });
    const dictgen_tests = b.addTest(.{ .root_module = dictgen_mod });

    const test_step = b.step("test", "Run all unit tests");
    test_step.dependOn(&b.addRunArtifact(format_tests).step);
    test_step.dependOn(&b.addRunArtifact(mod_tests).step);
    test_step.dependOn(&b.addRunArtifact(exe_tests).step);
    test_step.dependOn(&b.addRunArtifact(dictgen_tests).step);
    test_step.dependOn(&b.addRunArtifact(parity_tests).step);
}
