// SPDX-License-Identifier: GPL-2.0-or-later
const std = @import("std");
const builtin = @import("builtin");

const required_zig = "0.17.1";
const font = "assets/font/spleen-8x16.bdf";

comptime {
    // Every minor release of Zig changes the language, and minimum_zig_version is only advice.
    if (!std.mem.eql(u8, builtin.zig_version_string, required_zig))
        @compileError("uefi-elf-loader needs exactly Zig " ++ required_zig ++ ", this is " ++
            builtin.zig_version_string ++ "; ./dev provides the right one");
}

/// Safety checks stay on in both programs: a failed bounds or overflow check ends in a
/// message with a reason, not in a corrupted handoff. `debug` would keep them too, but the
/// loader grows from 32 to 214 KB and the probe takes 119 instead of 24 ms under TCG.
const optimize: std.lang.Optimize = .safe;

pub fn build(b: *std.Build) void {
    const nonce = b.option([]const u8, "nonce", "16 lowercase hex digits the probe reports at start") orelse
        "0000000000000000";
    if (!validNonce(nonce))
        std.process.fatal("-Dnonce must be 16 lowercase hex digits, got '{s}'", .{nonce});

    addProgram(b, "loader", addLoader(b));
    addProgram(b, "probe", addProbe(b, nonce));
    addTests(b);
}

/// Part of `zig build`, and a step of its own: tests/break_test.py rebuilds only what it broke.
fn addProgram(b: *std.Build, name: []const u8, program: *std.Build.Step.Compile) void {
    const install = b.addInstallArtifact(program, .{});
    b.getInstallStep().dependOn(&install.step);
    b.step(name, b.fmt("Build only the {s}", .{name})).dependOn(&install.step);
}

fn validNonce(nonce: []const u8) bool {
    for (nonce) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return false,
    };
    return nonce.len == 16;
}

fn addLoader(b: *std.Build) *std.Build.Step.Compile {
    const module = b.createModule(.{
        .root_source_file = b.path("loader/main.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .x86_64,
            .os_tag = .uefi,
            .cpu_model = .baseline,
        }),
        .optimize = optimize,
        .single_threaded = true,
        .imports = &.{.{ .name = "boot_info", .module = bootInfo(b) }},
    });
    module.addAssemblyFile(b.path("loader/enter.S"));
    return b.addExecutable(.{
        .name = "BOOTX64",
        .root_module = module,
        // Both are the defaults for UEFI in 0.17.1. Stated so that a new default is a decision.
        .use_llvm = true,
        .use_lld = true,
    });
}

fn addProbe(b: *std.Build, nonce: []const u8) *std.Build.Step.Compile {
    const x86 = std.Target.x86;
    const module = b.createModule(.{
        .root_source_file = b.path("probe/main.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .x86_64,
            .os_tag = .freestanding,
            .abi = .none,
            .cpu_model = .{ .explicit = &x86.cpu.x86_64 },
            // The handoff promises nothing about the SSE and x87 state.
            .cpu_features_sub = x86.featureSet(&.{ .x87, .mmx, .sse, .sse2 }),
            .cpu_features_add = x86.featureSet(&.{.soft_float}),
        }),
        .optimize = optimize,
        .single_threaded = true,
        .code_model = .kernel,
        .pic = false,
        .red_zone = false,
        .stack_check = false,
        .stack_protector = false,
        .unwind_tables = .none,
        .imports = &.{.{ .name = "boot_info", .module = bootInfo(b) }},
    });
    embed(b, module, font);
    module.addAssemblyFile(b.path("probe/entry.S"));

    const options = b.addOptions();
    options.addOption([]const u8, "nonce", nonce);
    module.addOptions("build_options", options);

    const probe = b.addExecutable(.{
        .name = "probe.elf",
        .root_module = module,
        .use_llvm = true,
        .use_lld = true,
    });
    probe.pie = false;
    probe.entry = .{ .symbol_name = "_start" };
    probe.link_z_max_page_size = 4096;
    probe.setLinkerScript(b.path("probe/linker.ld"));
    return probe;
}

fn addTests(b: *std.Build) void {
    const step = b.step("test", "Run the unit tests on this machine");
    const Suite = struct { name: []const u8, root: []const u8, files: []const []const u8 = &.{} };
    const suites = [_]Suite{
        .{ .name = "test-common", .root = "common/boot_info.zig", .files = &.{
            "vectors/boot_info.bin",
            "vectors/memory_regions.bin",
            "vectors/expected.json",
        } },
        .{ .name = "test-loader", .root = "loader/tests.zig" },
        .{ .name = "test-probe", .root = "probe/tests.zig", .files = &.{font} },
    };
    for (suites) |suite| {
        const module = b.createModule(.{
            .root_source_file = b.path(suite.root),
            .target = b.graph.host,
            .optimize = .debug,
        });
        module.addImport("boot_info", bootInfo(b));
        for (suite.files) |path| embed(b, module, path);
        const tests = b.addTest(.{ .name = suite.name, .root_module = module, .use_llvm = true, .use_lld = true });
        step.dependOn(&b.addRunArtifact(tests).step);
    }
}

/// Makes a file available to `@embedFile` under its name without the folder.
fn embed(b: *std.Build, module: *std.Build.Module, path: []const u8) void {
    module.addAnonymousImport(std.fs.path.basename(path), .{ .root_source_file = b.path(path) });
}

fn bootInfo(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("common/boot_info.zig") });
}
