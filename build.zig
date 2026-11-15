const std = @import("std");

const zon = @import("build.zig.zon");

const name = "passkeez";
const version = zon.version;

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const keylib_dep = b.dependency("keylib", .{
        .target = target,
        .optimize = optimize,
    });

    const kdbx_dep = b.dependency("kdbx", .{
        .target = target,
        .optimize = optimize,
    });

    const uuid_dep = b.dependency("uuid", .{
        .target = target,
        .optimize = optimize,
    });

    const nightwatch = b.dependency("nightwatch", .{
        .target = target,
        .optimize = optimize,
    });

    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });

    const dvui_dep = b.dependency(
        "dvui",
        .{
            .target = target,
            .optimize = optimize,
            .backend = .sdl3,
        },
    );

    const exe = b.addExecutable(.{
        .name = name,
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .root_source_file = b.path("src/main.zig"),
            .imports = &.{
                .{ .name = "keylib", .module = keylib_dep.module("keylib") },
                .{ .name = "uhid", .module = keylib_dep.module("uhid") },
                .{ .name = "zbor", .module = keylib_dep.module("zbor") },
                .{ .name = "kdbx", .module = kdbx_dep.module("kdbx") },
                .{ .name = "uuid", .module = uuid_dep.module("uuid") },
                .{ .name = "c", .module = translate_c.createModule() },
            },
            .link_libc = true,
        }),
    });

    exe.root_module.addImport("nightwatch", nightwatch.module("nightwatch"));

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    //const unit_tests = b.addTest(.{
    //    .root_source_file = .{ .path = "src/main.zig" },
    //    .target = target,
    //    .optimize = optimize,
    //});

    //const run_unit_tests = b.addRunArtifact(unit_tests);

    //const test_step = b.step("test", "Run unit tests");
    //test_step.dependOn(&run_unit_tests.step);

    const manager_exe = b.addExecutable(.{
        .name = "passkeez-gui",
        .root_module = b.createModule(.{
            .target = target,
            .optimize = optimize,
            .root_source_file = b.path("src/gui.zig"),
            .imports = &.{
                .{ .name = "client", .module = keylib_dep.module("clientlib") },
                .{ .name = "kdbx", .module = kdbx_dep.module("kdbx") },
                .{ .name = "uuid", .module = uuid_dep.module("uuid") },
                .{ .name = "dvui", .module = dvui_dep.module("dvui_sdl3") },
            },
        }),
    });
    const install_step = b.addInstallArtifact(manager_exe, .{});
    const manager_step = b.step("gui", "Compile the PassKeeZ password manager GUI application");
    manager_step.dependOn(&install_step.step);

    // #######################################################
    //                   .DEB Package
    // #######################################################

    const arch_str = switch (target.result.cpu.arch) {
        .aarch64, .aarch64_be => "arm64",
        .x86_64 => "amd64",
        else => "unsupported",
    };

    const deb_tool = b.addExecutable(.{
        .name = "make_deb",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/make_deb.zig"),
            .target = b.graph.host,
        }),
    });

    const deb_tool_step = b.addRunArtifact(deb_tool);
    deb_tool_step.step.dependOn(b.getInstallStep());

    deb_tool_step.addArgs(&.{ "--name", name });
    deb_tool_step.addArgs(&.{ "--version", version });
    deb_tool_step.addArg("--out");
    _ = deb_tool_step.addOutputDirectoryArg2(b.fmt("deb/{s}_{s}-1_{s}", .{
        name,
        version,
        arch_str,
    }), .{});
    deb_tool_step.addArgs(&.{ "--arch", arch_str });

    const apt_step = b.step("apt-package", "Build a apt package");
    apt_step.dependOn(&deb_tool_step.step);
}
