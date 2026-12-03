const std = @import("std");

const build_targets = struct {
    target: std.Target.Query,
    path: []const u8,
};
const targets: [3]build_targets = .{
    .{ .target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .msvc }, .path = "windows" },
    .{ .target = .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .android }, .path = "android/arm64" },
    .{ .target = .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .android }, .path = "android/x86_64" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const server = b.addExecutable(.{
        .name = "server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("server.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const client = b.addExecutable(.{
        .name = "client",
        .root_module = b.createModule(.{
            .root_source_file = b.path("client.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const clienta = b.addExecutable(.{
        .name = "clienta",
        .root_module = b.createModule(.{
            .root_source_file = b.path("client.zig"),
            .target = b.resolveTargetQuery(.{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .android }),
            .optimize = .debug,
        }),
    });

    b.installArtifact(server);
    b.installArtifact(client);
    const lib = b.addInstallArtifact(clienta, .{});
    
    const server_step = b.step("server", "Run the server");
    const client_step = b.step("client", "Run the client");
    const clienta_step = b.step("clienta", "Run the client");
    clienta_step.dependOn(&lib.step);

    const server_cmd = b.addRunArtifact(server);
    const client_cmd = b.addRunArtifact(client);

    server_step.dependOn(&server_cmd.step);
    client_step.dependOn(&client_cmd.step);

    server_cmd.step.dependOn(b.getInstallStep());
    client_cmd.step.dependOn(b.getInstallStep());

    client_cmd.addPassthruArgs();

    const all = b.step("all", "Build all native libraries (backend.dll / .so)");
    for (targets) |system| {
        const lib_build = b.addLibrary(.{
            .name = "backend",
            .root_module = b.createModule(.{
                .root_source_file = b.path("api.zig"),
                .target = b.resolveTargetQuery(system.target),
                // Debug builds use so much stack that the app (which calls the
                // library from a Dart worker thread) crashes during sync.
                .optimize = if (optimize == .debug) .safe else optimize,
            }),
            .linkage = .dynamic,
        });
        const install = b.addInstallArtifact(lib_build, .{
            .dest_dir = .{ .override = .{ .custom = system.path } },
        });
        all.dependOn(&install.step);
    }
}
