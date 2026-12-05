const std = @import("std");
const shimizu_build = @import("shimizu");
const abiBuild = @import("ashet-abi");
const Platform = abiBuild.Platform;

pub const Machine = @import("port/machine_id.zig").MachineID;

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Runs the kernel tests");

    // Options:
    const machine_id = b.option(Machine, "machine", "Selects the machine for which the kernel should be built.") orelse @panic("-Dmachine required!");
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .safe });
    // const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .fast });
    const validate_mode = b.option(bool, "no-emit-bin", "Disables installing the kernel and makes the build way quicker.") orelse false;

    // Target configuration:
    const platform_id = machine_id.get_platform();

    const machine_config = machine_info_map.get(machine_id);
    const platform_config = platform_info_map.get(platform_id);

    const kernel_target = b.resolveTargetQuery(machine_config.target);

    // Dependencies:
    const mkicon_dep = b.dependency("mkicon", .{});
    const abi_dep = b.dependency("ashet-abi", .{});
    const virtio_dep = b.dependency("virtio", .{});
    const ashet_fs_dep = b.dependency("ashet_fs", .{});
    const ashet_std_dep = b.dependency("ashet_std", .{});
    const args_dep = b.dependency("args", .{});
    const network_dep = b.dependency("network", .{});
    const vnc_dep = b.dependency("vnc", .{});
    const lwip_dep = b.dependency("lwip", .{ .target = kernel_target, .optimize = .fast });
    const libc_dep = b.dependency("foundation-libc", .{
        .target = kernel_target,
        .optimize = optimize,
        .single_threaded = true,
    });
    const zfat_dep = b.dependency("zfat", .{
        .libc = true,
        .target = kernel_target,
        .optimize = optimize,
        .max_long_name_len = @as(u8, 121),
        .code_page = .us,
        .@"volume-count" = @as(u8, 8),
        .@"static-rtc" = @as([]const u8, "2022-07-10"), // TODO: Fix this
        .mkfs = true,
    });
    const libashetos_dep = b.dependency("libashetos", .{
        .target = platform_id,
    });
    const agp_dep = b.dependency("agp", .{});
    const agp_swrast_dep = b.dependency("agp_swrast", .{});
    const agp_tiled_rast_dep = b.dependency("agp_tiled_rast", .{});
    const turtlefont_dep = b.dependency("turtlefont", .{});
    const ashex_dep = b.dependency("ashex", .{});
    const xcvt_dep = b.dependency("xcvt", .{});

    // const shimizu_dep = b.dependency("shimizu", .{});
    // const wayland_dep = b.dependency("wayland", .{});
    // const wayland_protocols_dep = b.dependency("wayland-protocols", .{});

    // const wayland_unstable_dir = shimizu_build.generateProtocolZig(shimizu_dep.builder, shimizu_dep.artifact("shimizu-scanner"), .{
    //     .output_directory_name = "wayland-unstable",
    //     .source_files = &.{
    //         wayland_protocols_dep.path("unstable/xdg-decoration/xdg-decoration-unstable-v1.xml"),
    //     },
    //     .interface_versions = &.{
    //         .{ .interface = "zxdg_decoration_manager_v1", .version = 1 },
    //     },
    //     .imports = &.{
    //         .{ .file = wayland_dep.path("protocol/wayland.xml"), .import_string = "@import(\"core\")" },
    //         .{ .file = wayland_protocols_dep.path("stable/xdg-shell/xdg-shell.xml"), .import_string = "@import(\"wayland-protocols\").xdg_shell" },
    //     },
    // });
    // const wayland_unstable_module = b.addModule("wayland-unstable", .{
    //     .root_source_file = wayland_unstable_dir.output_directory.?.path(b, "root.zig"),
    //     .target = kernel_target,
    //     .optimize = optimize,
    //     .imports = &.{
    //         .{ .name = "wire", .module = shimizu_dep.module("wire") },
    //         .{ .name = "core", .module = shimizu_dep.module("core") },
    //         .{ .name = "wayland-protocols", .module = shimizu_dep.module("wayland-protocols") },
    //     },
    // });

    // const zigx_dep = b.dependency("zigx", .{});

    const expcard_dep = b.dependency("expcard", .{});

    // Modules:

    const abi_mod = abi_dep.module("ashet-abi");
    const abi_impl_mod = abi_dep.module("ashet-abi-provider");
    const virtio_mod = virtio_dep.module("virtio");
    const ashet_fs_mod = ashet_fs_dep.module("ashet-fs");
    const ashet_std_mod = ashet_std_dep.module("ashet-std");
    const args_mod = args_dep.module("args");
    const network_mod = network_dep.module("network");
    const vnc_mod = vnc_dep.module("vnc");
    const zfat_mod = zfat_dep.module("zfat");
    const lwip_mod = lwip_dep.module("lwip");
    const ashetos_mod = libashetos_dep.module("ashet");
    const agp_mod = agp_dep.module("agp");
    const agp_swrast_mod = agp_swrast_dep.module("agp-swrast");
    const agp_tiled_rast_mod = agp_tiled_rast_dep.module("agp-tiled-rast");
    const turtlefont_mod = turtlefont_dep.module("turtlefont");
    const ashex_mod = ashex_dep.module("ashex");
    const xcvt_mod = xcvt_dep.module("cvt");
    // const shimizu_mod = shimizu_dep.module("shimizu");
    // const wayland_protocols_mod = shimizu_dep.module("wayland-protocols");
    // const zig_mod = zigx_dep.module("x11");
    const expcard_mod = expcard_dep.module("expcard");

    // Build:

    const mkicon_exe = mkicon_dep.artifact("mkicon");

    const convert_splashscreen = b.addRunArtifact(mkicon_exe);
    convert_splashscreen.addArgs(&.{ "--geometry", "256x128" });
    convert_splashscreen.addArgs(&.{ "--format", "raw" });
    convert_splashscreen.addFileArg(b.path("../../assets/images/bootsplash.png"));
    const bootsplash_path = convert_splashscreen.addPrefixedOutputFileArg("--output=", "splashscreen-256x128.raw");

    const machine_info_module = blk: {
        const machine_info = renderMachineInfo(
            b,
            machine_id,
            platform_id,
        ) catch @panic("out of memory!");

        const write_file_step = b.addWriteFile("machine-info.zig", machine_info);

        const module = b.createModule(.{
            .root_source_file = .{
                .generated = .{
                    .index = write_file_step.generated_directory,
                    .sub_path = "machine-info.zig",
                },
            },
        });

        break :blk module;
    };

    const kernel_mod = b.createModule(.{
        .target = kernel_target,
        .optimize = optimize,
        .root_source_file = b.path("main.zig"),
        .imports = &.{
            .{ .name = "machine-info", .module = machine_info_module },
            .{ .name = "ashet-abi", .module = abi_mod },
            .{ .name = "ashet-abi-impl", .module = abi_impl_mod },
            .{ .name = "ashet-std", .module = ashet_std_mod },
            .{ .name = "virtio", .module = virtio_mod },
            .{ .name = "ashet-fs", .module = ashet_fs_mod },
            .{ .name = "args", .module = args_mod },
            .{ .name = "fatfs", .module = zfat_mod },
            .{ .name = "vnc", .module = vnc_mod },
            .{ .name = "ashet", .module = ashetos_mod },
            .{ .name = "agp", .module = agp_mod },
            .{ .name = "agp-swrast", .module = agp_swrast_mod },
            .{ .name = "agp-tiled-rast", .module = agp_tiled_rast_mod },
            .{ .name = "turtlefont", .module = turtlefont_mod },
            .{ .name = "ashex", .module = ashex_mod },
            .{ .name = "cvt", .module = xcvt_mod },
            .{ .name = "expcard", .module = expcard_mod },

            // data
            .{ .name = "splashscreen-256x128.raw", .module = b.createModule(.{ .root_source_file = bootsplash_path }) },
        },
    });

    kernel_mod.addImport("lwip", lwip_mod);
    var lwip_c: @import("translate_c").Translator = .init(b.dependency("translate_c", .{}), .{
        .c_source_file = b.path("components/network/bindings.h"),
        .target = kernel_target,
        .optimize = .fast,
        .link_libc = false,
    });
    lwip_c.addIncludePath(lwip_dep.builder.dependency("lwip", .{}).path("src/include"));
    lwip_c.addIncludePath(b.path("components/network/include"));
    lwip_c.addIncludePath(libc_dep.artifact("foundation").getEmittedIncludeTree());
    kernel_mod.addImport("lwip-c", lwip_c.mod);

    kernel_mod.addIncludePath(b.path("components/network/include"));
    lwip_mod.addIncludePath(b.path("components/network/include"));
    for (lwip_mod.include_dirs.items) |dir| {
        kernel_mod.include_dirs.append(b.allocator, dir) catch @panic("out of memory");
    }

    if (machine_id == .@"arm-ashet-hc") {
        const regz_dep = b.dependency("regz", .{
            .optimize = .safe,
        });
        const propan_dep = b.dependency("propan", .{
            .optimize = .safe,
        });

        const propan_exe = propan_dep.artifact("propan");
        const regz_exe = regz_dep.artifact("regz");

        const regz_run = b.addRunArtifact(regz_exe);
        regz_run.addArg("--format");
        regz_run.addArg("svd");

        regz_run.addArg("--output_path"); // Write to a file
        const rp2350_register_dir = regz_run.addOutputDirectoryArg("rp2350-registers");

        const rp2350_register_file = rp2350_register_dir.path(b, "RP2350.zig");

        regz_run.addArg("--patch_path");
        regz_run.addFileArg(b.path("port/machine/arm/ashet-hc/patches/rp2350.zon"));

        regz_run.addFileArg(b.path("port/machine/arm/ashet-hc/rp2350.svd"));

        const microzig_shim_mod = b.createModule(.{
            .root_source_file = b.path("utils/microzig-shim.zig"),
            .imports = &.{
                .{ .name = "kernel", .module = kernel_mod },
            },
        });

        const rp2350_mod = b.createModule(.{
            .root_source_file = rp2350_register_file,
            .imports = &.{
                .{ .name = "microzig", .module = microzig_shim_mod },
            },
        });

        kernel_mod.addImport("rp2350", rp2350_mod);

        // const hal_dep = b.dependency("rp2xxx-hal", .{});

        const hal_dep = b.dependency("mz_port_raspberrypi_rp2xxx", .{});

        const hal_mod = b.createModule(.{
            .root_source_file = hal_dep.path("src/hal.zig"),
            .imports = &.{
                .{ .name = "microzig", .module = microzig_shim_mod },
                .{ .name = "bounded-array", .module = microzig_shim_mod },
                .{ .name = "ashet-std", .module = ashet_std_mod },
            },
        });

        // var pio_test_c: @import("translate_c").Translator = .init(b.dependency("translate_c", .{}), .{
        //     .c_source_file = hal_dep.path("hal/pio/assembler/comparison_tests.h"),
        //     .target = kernel_target,
        //     .optimize = .debug,
        // });
        // pio_test_c.addIncludePath(hal_dep.path("hal/pio/assembler"));
        // hal_mod.addImport("pio-test-c", pio_test_c.mod);

        microzig_shim_mod.addImport("rp2350-chip", rp2350_mod);
        microzig_shim_mod.addImport("rp2350-hal", hal_mod);

        kernel_mod.addImport("rp2350-hal", hal_mod);
        kernel_mod.addImport("microzig", microzig_shim_mod);

        const p2_bootrom_asm = b.addRunArtifact(propan_exe);
        p2_bootrom_asm.addArg("--format=flat");
        p2_bootrom_asm.addFileArg(b.path("port/machine/arm/ashet-hc/p2-bootrom.propan"));
        const p2_bootrom_bin = p2_bootrom_asm.addPrefixedOutputFileArg("--output=", "p2-bootrom.bin");

        kernel_mod.addImport("propeller2.bin", b.createModule(.{ .root_source_file = p2_bootrom_bin }));
    }

    const start_file = if (machine_id.is_hosted())
        b.path("port/platform/startup/hosted.zig")
    else
        b.path("port/platform/startup/generic.zig");

    const kernel_exe = b.addExecutable(.{
        .name = "kernel",
        .root_module = b.createModule(.{
            .root_source_file = start_file,
            .target = kernel_target,
            .optimize = optimize,
        }),
    });

    if (machine_id == .@"arm-ashet-hc" and optimize == .debug) {
        std.debug.print("arm-ashet-hc has no C sanitization enabled in Debug mode!\nSee https://github.com/ziglang/zig/issues/23052 and https://github.com/ziglang/zig/issues/23216 for more details!\n", .{});
        kernel_exe.root_module.sanitize_c = .off;
    }

    if (kernel_target.result.cpu.arch.isThumb()) {
        // Disable LTO on arm as it fails hard on the linker:
        kernel_exe.lto = .none;
    }

    machine_info_module.root_source_file.?.addStepDependencies(&kernel_exe.step);
    kernel_exe.root_module.addImport("kernel", kernel_mod);

    // TODO(fqu): kernel_exe.root_module.code_model = .small;
    kernel_exe.bundle_compiler_rt = true;
    // kernel_exe.rdynamic = true; // Prevent the compiler from garbage collecting exported symbols
    kernel_exe.root_module.single_threaded = !machine_id.is_hosted();
    kernel_exe.root_module.omit_frame_pointer = false;
    kernel_exe.root_module.strip = false; // never strip debug info
    if (optimize == .debug) {
        // we always want frame pointers in debug build!
        kernel_exe.root_module.omit_frame_pointer = false;
    }

    kernel_exe.setLinkerScript(b.path(machine_config.linker_script));

    // for (options.platforms.include_paths.get(machine_spec.platform).items) |path| {
    //     kernel_exe.root_module.addSystemIncludePath(path);
    // }

    _ = platform_config;

    if (machine_id.is_hosted()) {
        // kernel_mod.linkSystemLibrary("sdl2", .{
        //     .use_pkg_config = .force,
        //     .search_strategy = .mode_first,
        // });

        // only required on hosted instances:
        kernel_mod.addImport("network", network_mod);

        // TODO(0.17-1): Add back X11 support:
        // kernel_mod.addImport("x11", zig_mod);

        // .{ .name = "sdl", .module = options.modules.sd

        // TODO(0.17-1): Add back wayland support:
        // kernel_mod.addImport("shimizu", shimizu_mod);
        // kernel_mod.addImport("wayland-protocols", wayland_protocols_mod);
        // kernel_mod.addImport("wayland-unstable", wayland_unstable_module);

        kernel_exe.linkage = .static;
        kernel_exe.root_module.link_libc = true;
    } else {
        const libc = libc_dep.artifact("foundation");

        const genfile_exe = b.addExecutable(.{
            .name = "genfile",
            .root_module = b.createModule(.{
                .root_source_file = b.path("build-utils/genfile.zig"),
                .target = b.graph.host,
                .optimize = .debug,
            }),
        });

        const gen_libc_txt = b.addRunArtifact(genfile_exe);
        gen_libc_txt.addPrefixedDirectoryArg("include_dir=", libc.getEmittedIncludeTree());
        gen_libc_txt.addPrefixedDirectoryArg("sys_include_dir=", libc.getEmittedIncludeTree());
        gen_libc_txt.addPrefixedDirectoryArg("crt_dir=", libc.getEmittedBinDirectory());
        gen_libc_txt.addArg("msvc_lib_dir=");
        gen_libc_txt.addArg("kernel32_lib_dir=");
        gen_libc_txt.addArg("gcc_dir=");
        gen_libc_txt.addArg("darwin_sdk_dir=");

        const libc_txt_path = gen_libc_txt.captureStdOut(.{});

        kernel_exe.setLibCFile(libc_txt_path);
        kernel_exe.root_module.link_libc = true;

        kernel_exe.root_module.linkLibrary(libc);
    }

    // // Create a patched version of the stdlib
    // {
    //     const create_derivation_exe = b.addExecutable(.{
    //         .name = "create-derivation",
    //         .root_module = b.createModule(.{
    //             .root_source_file = b.path("build-utils/create-derivation.zig"),
    //             .target = b.graph.host,
    //             .optimize = .safe,
    //         }),
    //     });

    //     const create_derivation_run = b.addRunArtifact(create_derivation_exe);

    //     create_derivation_run.addPrefixedDirectoryArg("--source=", .{ .cwd_relative = b.graph.zig_lib_directory.path.? });
    //     const patched_zig_lib_dir = create_derivation_run.addPrefixedOutputDirectoryArg("--output=", "ashet-lib");

    //     create_derivation_run.addPrefixedFileArg("--patch=", b.path("std_patches/0000-compiler_rt_common.zpatch"));

    //     kernel_exe.zig_lib_dir = patched_zig_lib_dir.dupe(b);
    //     patched_zig_lib_dir.addStepDependencies(&kernel_exe.step);

    //     b.installDirectory(.{
    //         .source_dir = patched_zig_lib_dir,
    //         .install_dir = .lib,
    //         .install_subdir = ".",
    //     });
    // }

    {
        const test_exe = b.addTest(.{
            .root_module = kernel_mod,
        });

        test_step.dependOn(&b.addRunArtifact(test_exe).step);
    }

    if (validate_mode) {
        b.getInstallStep().dependOn(&kernel_exe.step);
    } else {
        b.installArtifact(kernel_exe);
    }
}

const PlatformConfig = struct {
    source_file: []const u8,
};

const MachineConfig = struct {
    target: std.Target.Query,

    linker_script: []const u8,
    source_file: []const u8,
};

fn constructTargetQuery(spec: std.Target.Query) std.Target.Query {
    var base: std.Target.Query = spec;

    if (base.os_tag == null) {
        std.debug.assert(base.dynamic_linker == null);
        std.debug.assert(base.ofmt == null);
        base.os_tag = .freestanding;
        base.ofmt = .elf;
    } else {
        std.debug.assert(base.os_tag != .freestanding);
        // We're in a hosted environment, explicit os is set
    }

    return base;
}

const platform_info_map = std.EnumArray(Platform, PlatformConfig).init(.{
    .x86 = .{
        .source_file = "port/platform/x86.zig",
    },
    .arm = .{
        .source_file = "port/platform/arm.zig",
    },
    .rv32 = .{
        .source_file = "port/platform/riscv.zig",
    },
});

const machine_info_map = std.EnumArray(Machine, MachineConfig).init(.{
    .@"x86-pc-generic" = .{
        .target = constructTargetQuery(generic_x86),

        .source_file = "port/machine/x86/pc-generic/pc-generic.zig",
        .linker_script = "port/machine/x86/pc-generic/linker.ld",
    },

    .@"rv32-qemu-virt" = .{
        .target = constructTargetQuery(generic_rv32),

        .source_file = "port/machine/rv32/qemu-virt/rv32-qemu-virt.zig",
        .linker_script = "port/machine/rv32/qemu-virt/linker.ld",
    },

    .@"rv32-ashet-base" = .{
        .target = constructTargetQuery(baseline_rv32),

        .source_file = "port/machine/rv32/ashet-base/ashet-base.zig",
        .linker_script = "port/machine/rv32/ashet-base/linker.ld",
    },

    .@"arm-ashet-vhc" = .{
        .target = constructTargetQuery(arm_cortex_m33),

        .source_file = "port/machine/arm/ashet-vhc/ashet-vhc.zig",
        .linker_script = "port/machine/arm/ashet-vhc/linker.ld",
    },

    .@"arm-ashet-hc" = .{
        .target = constructTargetQuery(arm_cortex_m33),

        .source_file = "port/machine/arm/ashet-hc/ashet-hc.zig",
        .linker_script = "port/machine/arm/ashet-hc/linker.ld",
    },

    .@"arm-qemu-virt" = .{
        .target = constructTargetQuery(generic_arm),

        .source_file = "port/machine/arm/qemu-virt/qemu-virt.zig",
        .linker_script = "port/machine/arm/qemu-virt/linker.ld",
    },

    .@"x86-hosted-linux" = .{
        .target = constructTargetQuery(.{
            .cpu_arch = .x86,
            .os_tag = .linux,
            .abi = .musl,
            .cpu_model = .{ .explicit = &std.Target.x86.cpu.i686 },
        }),

        .source_file = "port/machine/x86/hosted-linux/hosted-linux.zig",
        .linker_script = "port/machine/x86/hosted-linux/linker.ld",
    },

    .@"x86-hosted-windows" = .{
        .target = constructTargetQuery(.{
            .cpu_arch = .x86,
            .os_tag = .windows,
            .abi = .gnu,
            .cpu_model = .{ .explicit = &std.Target.x86.cpu.i686 },
        }),

        .source_file = "port/machine/x86/hosted-windows/hosted-windows.zig",
        .linker_script = "port/machine/x86/hosted-windows/linker.ld",
    },
});

const generic_x86: std.Target.Query = .{
    .cpu_arch = .x86,
    .abi = .eabi,
    .cpu_model = .{ .explicit = &std.Target.x86.cpu.i686 },
    .cpu_features_add = std.Target.x86.featureSet(&.{
        .soft_float,
    }),
    .cpu_features_sub = std.Target.x86.featureSet(&.{
        .x87,
    }),
};

const generic_arm: std.Target.Query = .{
    .cpu_arch = .thumb,
    .abi = .eabi,
    .cpu_model = .{
        // .explicit = &std.Target.arm.cpu.cortex_a7, // this seems to be a pretty reasonable base line
        // .explicit = &std.Target.arm.cpu.generic,
        .explicit = &std.Target.arm.cpu.cortex_a7,
    },
    // .cpu_features_add = std.Target.arm.featureSet(&.{
    //     .v7a,
    // }),
    // .cpu_features_sub = std.Target.arm.featureSet(&.{
    //     .v7a, // this is stupid, but it keeps out all the neon stuff we don't wnat

    //     // drop everything FPU related:
    //     .neon,
    //     .neonfp,
    //     .neon_fpmovs,
    //     .fp64,
    //     .fpregs,
    //     .fpregs64,
    //     .vfp2,
    //     .vfp2sp,
    //     .vfp3,
    //     .vfp3d16,
    //     .vfp3d16sp,
    //     .vfp3sp,
    // }),
};

const arm_cortex_m33: std.Target.Query = .{
    .cpu_arch = .thumb,
    .abi = .eabi,
    .cpu_model = .{
        .explicit = &std.Target.arm.cpu.cortex_m33,
    },
    .cpu_features_sub = std.Target.arm.featureSet(&.{}),
};

const generic_rv32: std.Target.Query = .{
    .cpu_arch = .riscv32,
    .abi = .eabi,
    .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
    .cpu_features_add = std.Target.riscv.featureSet(&[_]std.Target.riscv.Feature{
        .i, // integer
        .m, // multiplication
        .c, // compressed
        .zbb, // bit instructions
        .zicsr, // control registers
        // .reserve_x4, // Don't allow LLVM to use the "tp" register. We want that for our own purposes
    }),
};

const baseline_rv32: std.Target.Query = .{
    .cpu_arch = .riscv32,
    .abi = .eabi,
    .cpu_model = .{ .explicit = &std.Target.riscv.cpu.generic_rv32 },
    .cpu_features_add = std.Target.riscv.featureSet(&[_]std.Target.riscv.Feature{
        .i, // integer
        .m, // multiplication
        .c, // compressed
        // .zbb, // bit instructions
        // .zicsr, // control registers
        // .reserve_x4, // Don't allow LLVM to use the "tp" register. We want that for our own purposes
    }),
};

fn renderMachineInfo(
    b: *std.Build,
    machine_id: Machine,
    platform_id: Platform,
    // machine_spec: *const build_targets.MachineSpec,
    // platform_spec: *const build_targets.PlatformSpec,
) ![]const u8 {
    var stream: std.Io.Writer.Allocating = .init(b.allocator);
    defer stream.deinit();

    const writer = &stream.writer;

    try writer.writeAll("//! This is a machine-generated description of the Ashet OS target machine.\n\n");

    try writer.print("pub const machine_id = .{f};\n", .{
        std.zig.fmtId(@tagName(machine_id)),
    });
    try writer.print("pub const machine_name = \"{f}\";\n", .{
        std.zig.fmtString(machine_id.get_display_name()),
    });
    try writer.print("pub const platform_id = .{f};\n", .{
        std.zig.fmtId(@tagName(platform_id)),
    });
    try writer.print("pub const platform_name = \"{f}\";\n", .{
        std.zig.fmtString(platform_id.get_display_name()),
    });

    return try stream.toOwnedSlice();
}
