const std = @import("std");

/// Build script for ztiff — a pure-Zig TIFF/BigTIFF decoder (ported from the
/// reading path of geotiffjs/geotiff.js).
///
/// Primary targets:
///   * native (macOS ARM on this machine) — produces the `ztiff` CLI
///   * wasm32-freestanding (reactor)       — produces a memory-API WASM library
///
/// The whole reading pipeline is pure Zig: TIFF/BigTIFF parsing, IFD/tag
/// decoding, decompression (raw, LZW, PackBits, Deflate via
/// `std.compress.flate`, Zstd via `std.compress.zstd`), predictors, sample
/// normalization and RGB conversion. The same source compiles natively and to
/// WebAssembly with no C dependencies.
///
/// Usage:
///   zig build              # build the native CLI
///   zig build run -- ...   # build and run the CLI with arguments
///   zig build test         # run the unit tests
///   zig build wasm         # build the WebAssembly reactor library
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // --- Shared library module ---------------------------------------------
    const lib_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    // --- Native CLI executable ---------------------------------------------
    const exe = b.addExecutable(.{
        .name = "ztiff",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "ztiff", .module = lib_module },
            },
        }),
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Build and run the ztiff CLI");
    run_step.dependOn(&run_cmd.step);

    // --- WebAssembly library (freestanding reactor, memory in/out API) -----
    const wasm_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        // Enable widely-baseline WASM extensions: simd128 unlocks @Vector /
        // LLVM autovectorization; bulk_memory lets @memcpy/@memset lower to
        // memory.copy/memory.fill (hot in scatter + inflate copyMatch).
        .cpu_features_add = std.Target.wasm.featureSet(&.{
            .simd128,
            .bulk_memory,
            .nontrapping_fptoint,
            .sign_ext,
        }),
    });
    const wasm_module = b.createModule(.{
        .root_source_file = b.path("src/wasm.zig"),
        .target = wasm_target,
        .optimize = if (optimize == .Debug) .ReleaseSmall else optimize,
    });
    const wasm_lib = b.addExecutable(.{
        .name = "ztiff",
        .root_module = wasm_module,
    });
    wasm_lib.entry = .disabled;
    wasm_lib.rdynamic = true;
    const wasm_install = b.addInstallArtifact(wasm_lib, .{});
    const wasm_step = b.step("wasm", "Build the WebAssembly reactor library");
    wasm_step.dependOn(&wasm_install.step);

    // --- Unit tests --------------------------------------------------------
    const test_module = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    const tests = b.addTest(.{ .root_module = test_module });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}
