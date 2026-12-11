const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Static MIPS32 little-endian target for Ingenic JZ4740/XBurst (Noah
    // devices) — same CPU model as OpenNoah/bootrom. The vendor toolchain's
    // "MIPS-I" ELF stamps are a kernel CPU-code bug; the cores are MIPS32.
    const mipsel_target = b.resolveTargetQuery(.{
        .cpu_arch = .mipsel,
        .cpu_model = .{ .explicit = &std.Target.mips.cpu.mips32 },
        .os_tag = .linux,
        .abi = .musleabi,
    });

    const tools = .{
        .{ "mkpkg", "src/main.zig" },
        .{ "pkginfo", "src/pkginfo.zig" },
        .{ "xor", "src/xor.zig" },
        .{ "conv", "src/conv.zig" },
    };

    inline for (tools) |tool| {
        // Host executable
        const exe = b.addExecutable(.{
            .name = tool[0],
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool[1]),
                .target = target,
                .optimize = optimize,
            }),
        });
        b.installArtifact(exe);

        // Static mipsel executable for the devices (ReleaseSafe, musl)
        const mexe = b.addExecutable(.{
            .name = tool[0] ++ ".mipsel",
            .root_module = b.createModule(.{
                .root_source_file = b.path(tool[1]),
                .target = mipsel_target,
                .optimize = .ReleaseSafe,
            }),
        });
        b.installArtifact(mexe);
    }

    // nimg — NIMG container <-> raw image converter. Host-only: the devices
    // flash NIMG containers directly (vendor write_qc), they never convert.
    {
        const exe = b.addExecutable(.{
            .name = "nimg",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/nimgtool.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        b.installArtifact(exe);
    }

    // ubifs — UBIFS volume (ubirefimg) file extractor. Host-only, like nimg.
    {
        const exe = b.addExecutable(.{
            .name = "ubifs",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/ubifstool.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        b.installArtifact(exe);
    }

    // Unit tests (crc32/codec/fstype primitives)
    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests.zig"),
            .target = target,
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_tests.step);
}