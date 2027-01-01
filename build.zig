const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const zid = b.dependency("zid", .{ .target = target, .optimize = optimize }).module("zid");
    const vaxis = b.dependency("vaxis", .{ .target = target, .optimize = optimize }).module("vaxis");

    // The pure core. It does not know about files or terminals.
    const core = b.addModule("nixos_history", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "zid", .module = zid }},
    });

    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);

    const main = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "core", .module = core },
            .{ .name = "vaxis", .module = vaxis },
            .{ .name = "zid", .module = zid },
            .{ .name = "build_options", .module = options.createModule() },
        },
    });
    const exe = b.addExecutable(.{ .name = "nixos-history", .root_module = main });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run nixos-history, e.g. zig build run -- --dir testdata/state").dependOn(&run.step);

    const test_step = b.step("test", "Run the tests");
    for ([_]*std.Build.Module{ core, main }) |module|
        test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = module })).step);
}
