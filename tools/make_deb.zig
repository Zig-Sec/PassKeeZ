const std = @import("std");
const Io = std.Io;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();

    const args = try init.minimal.args.toSlice(arena);

    var opt_name: ?[]const u8 = null;
    var opt_version: ?[]const u8 = null;
    var opt_out_path: ?[]const u8 = null;
    var opt_arch: ?[]const u8 = null;

    {
        var i: usize = 1;
        while (i < args.len) : (i += 1) {
            const arg = args[i];

            if (std.mem.eql(u8, "--name", arg)) {
                i += 1;
                if (i > args.len) fatal("expected arg after '{s}'", .{arg});
                opt_name = args[i];
            } else if (std.mem.eql(u8, "--version", arg)) {
                i += 1;
                if (i > args.len) fatal("expected arg after '{s}'", .{arg});
                opt_version = args[i];
            } else if (std.mem.eql(u8, "--out", arg)) {
                i += 1;
                if (i > args.len) fatal("expected arg after '{s}'", .{arg});
                opt_out_path = args[i];
            } else if (std.mem.eql(u8, "--arch", arg)) {
                i += 1;
                if (i > args.len) fatal("expected arg after '{s}'", .{arg});
                opt_arch = args[i];
            }
        }
    }

    const name = opt_name orelse fatal("missing --name", .{});
    const version = opt_version orelse fatal("missing --version", .{});
    const out_path = opt_out_path orelse fatal("missing --out", .{});
    const arch = opt_arch orelse fatal("missing --arch", .{}); // amd64 arm64 arm7

    if (!std.mem.eql(u8, "amd64", arch) and !std.mem.eql(u8, "arm64", arch) and !std.mem.eql(u8, "arm7", arch)) {
        fatal("unsupported architecture '{s}'", .{arch});
    }

    const out_dir = Io.Dir.cwd().openDir(io, out_path, .{}) catch |err| {
        fatal("unable to open '{s}': {s}", .{ out_path, @errorName(err) });
    };
    defer out_dir.close(io);

    //try out_dir.createDirPath(io, "usr/bin", .{});

    const files: []const struct { Io.Dir, []const u8, Io.Dir, []const u8 } = &.{
        .{ Io.Dir.cwd(), "zig-out/bin/passkeez", out_dir, "usr/bin/passkeez" },
        .{ Io.Dir.cwd(), "package/deb/usr/share/doc/copyright", out_dir, "usr/share/doc/copyright" },
        .{ Io.Dir.cwd(), "package/deb/DEBIAN/postinst", out_dir, "DEBIAN/postinst" },
        .{ Io.Dir.cwd(), "package/deb/DEBIAN/postrm", out_dir, "DEBIAN/postrm" },
        .{ Io.Dir.cwd(), "package/deb/DEBIAN/preinst", out_dir, "DEBIAN/preinst" },
        .{ Io.Dir.cwd(), "package/deb/DEBIAN/prerm", out_dir, "DEBIAN/prerm" },
    };

    for (files) |file| {
        try Io.Dir.copyFile(
            file.@"0",
            file.@"1",
            file.@"2",
            file.@"3",
            io,
            .{
                .make_path = true,
            },
        );
    }

    // Write control file
    try out_dir.createDirPath(io, "DEBIAN");

    var fcontrol = try out_dir.createFile(
        io,
        "DEBIAN/control",
        .{},
    );
    defer fcontrol.close(io);

    var buffer: [4096]u8 = undefined;
    {
        var fcontrol_writer = fcontrol.writer(io, &buffer);
        try fcontrol_writer.interface.print(control, .{ name, version, arch });
        try fcontrol_writer.flush();
    }

    // Create deb package
    try Io.Dir.cwd().createDirPath(io, "zig-out/deb");
    const deb_file_path = try std.fmt.allocPrint(arena, "./zig-out/deb/{s}_{s}-1_{s}.deb", .{ name, version, arch });

    const r = try std.process.run(arena, io, .{
        .argv = &.{
            "dpkg",
            "--build",
            out_path,
            deb_file_path,
        },
    });

    switch (r.term.exited) {
        0 => {},
        else => fatal("unable to create .deb package: '{s}'", .{r.stderr}),
    }

    //std.debug.print("out: {s}\n", .{out_path});
}

fn fatal(comptime format: []const u8, args: anytype) noreturn {
    std.debug.print(format, args);
    std.process.exit(1);
}

const control =
    \\Package: {s} 
    \\Version: {s}
    \\Maintainer: David P. Sugar <software@thesugar.de>
    \\Depends: libc6, zigenity (>= 0.6.0)
    \\Architecture: {s}
    \\Hompage: https://codeberg.org/r4gus/PassKeeZ
    \\Description: PassKeeZ is a FIDO2/ Passkey compatible authenticator implementation for Linux
    \\
;
