// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 AstraLibernis

const std = @import("std");

/// Compute shaders in shaders/<name>.comp; each is importable as "<name>.spv".
const shaders = [_][]const u8{ "s5_distances", "s6_matmul", "m3_trees", "m4_dense", "m6_adam" };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // zstrata is used as a library: its thread pool is the one every threaded variant runs on,
    // and its Vulkan layer is the one every GPU variant runs on.
    // Its `zstrata` module has the pool, its `gpu` module the Vulkan layer with the bindings it
    // is built with; `program = false` leaves its measuring program out.
    const zstrata = b.dependency("zstrata", .{ .target = target, .optimize = optimize, .program = false });

    const mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        // libc so the Vulkan loader can be opened with the system's own loader on Linux.
        .link_libc = true,
        .imports = &.{
            .{ .name = "zstrata", .module = zstrata.module("zstrata") },
            .{ .name = "gpu", .module = zstrata.module("gpu") },
        },
    });
    for (shaders) |name| {
        mod.addAnonymousImport(b.fmt("{s}.spv", .{name}), .{ .root_source_file = compileShader(b, name) });
    }
    // The version printed by `--version` and written into exports comes from build.zig.zon.
    const build_options = b.addOptions();
    build_options.addOption([]const u8, "version", @import("build.zig.zon").version);
    mod.addOptions("build_options", build_options);

    const exe = b.addExecutable(.{ .name = "zstrata-bench", .root_module = mod });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.setCwd(b.path("."));
    run.addPassthruArgs();
    b.step("run", "run | look | map | list | check | answer | one (see docs/GUIDE.md)").dependOn(&run.step);

    // GPU tests open the real card; without one they skip the GPU variants. In Debug the
    // Khronos validation layer is used when it can be found.
    const tests = b.addRunArtifact(b.addTest(.{ .root_module = mod }));
    useLocalLayers(b, tests);
    const test_step = b.step("test", "Every variant of every job against its reference");
    test_step.dependOn(&tests.step);

    // Saved measurements of two machines against each other, and the full Linux run
    // (tools/machines.zig).
    const machines_mod = b.createModule(.{ .root_source_file = b.path("tools/machines.zig"), .target = target, .optimize = optimize });
    const machines_exe = b.addExecutable(.{ .name = "machines", .root_module = machines_mod });
    inline for (.{
        .{ "ceiling", "Is the Linux work at its ceiling target: zig build ceiling [-- LINUX WINDOWS]" },
        .{ "cmp-machines", "Two machines' saved measurements: zig build cmp-machines -- A B [--min 1.10]" },
        .{ "fullrun", "Every job again under the custom GPU profile (Linux): zig build fullrun [-- run args]" },
    }) |cmd| {
        const machines = b.addRunArtifact(machines_exe);
        machines.setCwd(b.path("."));
        machines.addArg(cmd[0]);
        machines.addPassthruArgs();
        useLocalVulkan(b, machines);
        b.step(cmd[0], cmd[1]).dependOn(&machines.step);
    }
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = machines_mod })).step);
}

/// On Linux, point a run at the Vulkan loader and RADV driver kept under `$VKPREFIX` (default
/// `~/.local/vulkan/usr`), as zstrata's tools/env.sh does, when they are there.
fn useLocalVulkan(b: *std.Build, run: *std.Build.Step.Run) void {
    if (b.graph.host.result.os.tag != .linux) return;
    const env = &b.graph.environ_map;
    const prefix = env.get("VKPREFIX") orelse b.fmt("{s}/.local/vulkan/usr", .{env.get("HOME") orelse return});
    const icd = b.fmt("{s}/share/vulkan/icd.d/radeon_icd.x86_64.json", .{prefix});
    std.Io.Dir.accessAbsolute(b.graph.io, icd, .{}) catch return;
    const lib = b.fmt("{s}/lib64", .{prefix});
    run.setEnvironmentVariable("LD_LIBRARY_PATH", if (env.get("LD_LIBRARY_PATH")) |old| b.fmt("{s}:{s}", .{ lib, old }) else lib);
    run.setEnvironmentVariable("VK_DRIVER_FILES", icd);
    run.setEnvironmentVariable("VK_ADD_LAYER_PATH", b.fmt("{s}/share/vulkan/explicit_layer.d", .{prefix}));
    run.setEnvironmentVariable("AMDGPU_ASIC_ID_TABLE_PATHS", b.fmt("{s}/share/libdrm", .{prefix}));
    run.setEnvironmentVariable("MESA_VK_IGNORE_CONFORMANCE_WARNING", "1");
}

/// shaders/<name>.comp -> SPIR-V with glslc from `$VKPREFIX/bin` (default: the per-user shaderc
/// at `%USERPROFILE%\.local\shaderc` on Windows, `~/.local/vulkan/usr` elsewhere).
fn compileShader(b: *std.Build, name: []const u8) std.Build.LazyPath {
    const env = &b.graph.environ_map;
    const windows = b.graph.host.result.os.tag == .windows;
    const prefix = env.get("VKPREFIX") orelse if (windows)
        b.fmt("{s}/.local/shaderc", .{env.get("USERPROFILE") orelse @panic("set VKPREFIX to find glslc")})
    else
        b.fmt("{s}/.local/vulkan/usr", .{env.get("HOME") orelse @panic("set VKPREFIX to find glslc")});
    const glslc = b.addSystemCommand(&.{ b.fmt("{s}/bin/{s}", .{ prefix, if (windows) "glslc.exe" else "glslc" }), "--target-env=vulkan1.3", "-O", "-o" });
    const spv = glslc.addOutputFileArg(b.fmt("{s}.spv", .{name}));
    glslc.addFileArg(b.path(b.fmt("shaders/{s}.comp", .{name})));
    return spv;
}

/// Lets the tests find the validation layer in the per-user folder (`$VKLAYERS` overrides).
fn useLocalLayers(b: *std.Build, run: *std.Build.Step.Run) void {
    const env = &b.graph.environ_map;
    if (env.get("VKLAYERS")) |layers| {
        run.setEnvironmentVariable("VK_ADD_LAYER_PATH", layers);
    } else if (b.graph.host.result.os.tag == .windows) {
        if (env.get("USERPROFILE")) |home| run.setEnvironmentVariable("VK_ADD_LAYER_PATH", b.fmt("{s}/.local/vk-layers", .{home}));
    }
}
