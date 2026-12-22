const std = @import("std");
const AshetOS = @import("AshetOS");

const DiskBuildInterface = @import("dimmer").BuildInterface;
const kernel_package = @import("kernel");

const Machine = kernel_package.Machine;

const kernel_init_app_name = "init.ashex";

const app_packages = [_][]const u8{
    "init",
    "hello_world",
    "hello_gui",
    "gui_debugger",
    "clock",
    "paint",
    "test_behaviour",
    "desktop_classic",
    "dungeon",
    "ntp_client",
    "i2c_scan",
    "remote_rpc",
    "widgets",
    "slideshow",
    "2048",
    "revision2026",
    "shepard",
    // TODO: Include "wiki" again,
};

pub fn build(b: *std.Build) void {

    // Options:
    const machine = b.option(Machine, "machine", "What machine should AshetOS be built for?") orelse {
        std.log.err("Target 'machine' must be defined!", .{});
        b.invalid_user_input = true;
        return;
    };
    const optimize_kernel = b.option(bool, "optimize-kernel", "Should the kernel be optimized?") orelse false;
    const optimize_apps = b.option(std.builtin.OptimizeMode, "optimize-apps", "Optimization mode for the applications") orelse .debug;

    const init_app_name = b.option([]const u8, "init-app", "The name of the system init app. Defaults to 'default-init.ashex'") orelse "default-init.ashex";

    const platform = machine.get_platform();

    // Dependencies:

    const kernel_dep = b.dependency("kernel", .{
        .machine = machine,
        .release = optimize_kernel,
    });
    const assets_dep = b.dependency("assets", .{});

    const disk_image_dep = b.dependency("dimmer", .{});

    const limine_dep = b.dependency("zig_limine_install", .{ .target = b.graph.host, .optimize = .safe });

    // Build:

    const disk_image_tools = DiskBuildInterface.init(b, disk_image_dep);

    const machine_info = machine_info_map.get(machine);

    const kernel = kernel_dep.artifact("kernel");

    const kernel_exe = kernel.getEmittedBin();

    const result_files = b.addNamedWriteFiles("ashet-os");

    _ = result_files.addCopyFile(kernel_exe, machine.get_kernel_file_name());
    if (kernel.rootModuleTarget().ofmt == .coff) {
        _ = result_files.addCopyFile(kernel.getEmittedPdb(), "kernel.pdb");
    }

    // Phase 1: Target independent root fs:

    var rootfs = DiskBuildInterface.FileSystemBuilder.init(b);
    {
        // Add the rootfs part which is present on all deployments:
        rootfs.copyDirectory(b.path("../../rootfs/all-systems"), "/");

        // Add the rootfs part which is auto-generated during the build and contains converted files:
        const asset_source = assets_dep.namedWriteFiles("assets");
        rootfs.copyDirectory(asset_source.getDirectory(), "/");

        // Add the rootfs part which contains developer customizations:
        rootfs.copyDirectory(b.path("../../rootfs/dev"), "/");
    }

    // Phase 2: Platform dependent root fs

    var has_init_app = false;
    for (app_packages) |dep_name| {

        // std.log.err("dep: {s}", .{dep_name});

        const app_dep = b.dependency(dep_name, .{
            .target = platform,
            .optimize = optimize_apps,
        });

        const install_files = app_dep.namedWriteFiles("ashet.app.files");
        inline for (.{ install_files.embeds.items, install_files.copies.items }) |files| {
            for (files) |file| {
                const file_path = b.graph.wip_configuration.stringSlice(file.sub_path);
                _ = rootfs.copyFile(
                    install_files.getDirectory().path(b, file_path),
                    b.fmt("/{s}", .{file_path}),
                );
            }
        }
        const app_list = AshetOS.getApplications(app_dep);

        for (app_list) |app| {
            // std.log.err("- {s}", .{app.target_path});

            if (std.mem.eql(u8, app.target_path, kernel_init_app_name)) {
                @panic("No application package may export the system init process.");
            }

            const is_selected_init = std.mem.eql(u8, app.target_path, init_app_name);

            if (is_selected_init) {
                if (has_init_app)
                    @panic("Duplicate init app detected");
                has_init_app = true;
            }

            const app_path = b.fmt("/apps/{s}", .{app.target_path});

            // Copy the file into the disk image:
            if (std.fs.path.dirnamePosix(app_path)) |dir| {
                rootfs.mkdir(dir);
            }
            rootfs.copyFile(app.ashex_file, app_path);

            if (is_selected_init) {
                rootfs.copyFile(app.ashex_file, b.fmt("/apps/{s}", .{kernel_init_app_name}));
            }

            // TODO(fqu): Add means to also export the applications ELF file:
            _ = result_files.addCopyFile(
                app.elf_file,
                b.fmt("apps/{s}.elf", .{
                    app.target_path[0 .. app.target_path.len - ".ashex".len],
                }),
            );
            _ = result_files.addCopyFile(
                app.ashex_file,
                b.fmt("apps/{s}", .{app.target_path}),
            );
        }
    }

    if (!has_init_app)
        @panic("init application not found!");

    switch (platform) {
        else => {},
    }

    if (machine_info.rom_size) |rom_size| {
        const resize_exe = b.addExecutable(.{
            .name = "resize-bin",
            .root_module = b.createModule(.{
                .root_source_file = b.path("utils/padbin.zig"),
                .target = b.graph.host,
                .optimize = .debug,
            }),
        });

        const objcopy_kernel = b.addObjCopy(kernel_exe, .{
            .basename = "kernel.bin",
            .format = .binary,
        });

        const short_kernel_bin = objcopy_kernel.getOutput();

        const resize_kernel = b.addRunArtifact(resize_exe);
        resize_kernel.addFileArg(short_kernel_bin);
        const kernel_bin = resize_kernel.addOutputFileArg("kernel.bin");
        resize_kernel.addArg(b.fmt("{}", .{rom_size}));

        _ = result_files.addCopyFile(kernel_bin, "kernel.bin");

        const install_bin_file = b.addInstallFile(kernel_bin, "kernel.bin");
        b.getInstallStep().dependOn(&install_bin_file.step);
    }

    // Phase 4: Put all files in the rootfs into a named step as well:
    // MUST BE DONE BEFORE "rootfs.finalize()"!
    {
        const rootfs_files = b.addNamedWriteFiles("rootfs");

        for (rootfs.list.items) |item| {
            switch (item) {
                .empty_dir => |destination| {
                    _ = rootfs_files.addCopyDirectory(
                        b.path("empty-dir"),
                        destination,
                        .{
                            .exclude_extensions = &.{".gitignore"},
                        },
                    );
                },

                .copy_dir => |copy| {
                    _ = rootfs_files.addCopyDirectory(
                        copy.source,
                        copy.destination,
                        .{},
                    );
                },

                .copy_file => |copy| {
                    _ = rootfs_files.addCopyFile(
                        copy.source,
                        copy.destination,
                    );
                },

                .include_script => @panic("unsupported feature used!"),
            }
        }
    }

    // Phase 5: Create disk
    const disk_image = switch (machine) {
        .@"x86-pc-generic" => blk: {
            const bios_boot = true;
            const uefi_boot = true;
            const mbr_part = false;

            if (uefi_boot) {
                std.debug.assert(mbr_part == false); // UEFI requires GPT!
            }
            std.debug.assert(uefi_boot or bios_boot); // We must have at least one boot strategy available

            var boot_fs = DiskBuildInterface.FileSystemBuilder.init(b);

            // BIOS Setup
            if (bios_boot) {
                boot_fs.copyFile(limine_dep.namedLazyPath("limine-bios.sys"), "/limine-bios.sys");
            }

            // EFI Setup
            if (uefi_boot) {
                boot_fs.mkdir("/EFI");
                boot_fs.mkdir("/EFI/BOOT");
                boot_fs.copyFile(limine_dep.namedLazyPath("limine").path(b, "BOOTIA32.EFI"), "/EFI/BOOT/BOOTIA32.EFI");
                boot_fs.copyFile(limine_dep.namedLazyPath("limine").path(b, "BOOTX64.EFI"), "/EFI/BOOT/BOOTX64.EFI");
            }

            // Always required:
            boot_fs.copyFile(b.path("../../rootfs/pc-generic/limine.conf"), "/limine.conf");
            boot_fs.copyFile(kernel_exe, "/ashet-os");

            const raw_disk_file = disk_image_tools.createDisk(machine_info.disk_size, if (mbr_part)
                .{
                    .mbr_part_table = .{
                        .partitions = .{
                            &.{
                                .type = .predefined(.@"fat32-lba"),
                                .bootable = true,
                                .size = 33 * DiskBuildInterface.MiB,
                                .data = .{
                                    .vfat = .{
                                        .format = .fat32,
                                        .label = "BOOT",
                                        .tree = boot_fs.finalize(),
                                    },
                                },
                            },
                            &.{
                                .type = .id(0x7F), // "Reserved for individual use"
                                .data = .{
                                    .vfat = .{
                                        .format = .fat32,
                                        .label = "AshetOS",
                                        .tree = rootfs.finalize(),
                                    },
                                },
                            },
                            null,
                            null,
                        },
                    },
                }
            else
                .{
                    .gpt_part_table = .{
                        .partitions = &.{
                            .{
                                .type = .{ .name = .@"bios-boot" },
                                .name = "BIOS Bootloader",
                                .size = 0x8000,
                                .offset = 0x5000,
                                .data = .empty,
                            },
                            .{
                                .type = .{ .name = .@"efi-system" },
                                .name = "EFI System",
                                .offset = 0xD000,
                                .size = 33 * DiskBuildInterface.MiB,
                                .data = .{
                                    .vfat = .{
                                        .format = .fat32,
                                        .label = "UEFI",
                                        .tree = boot_fs.finalize(),
                                    },
                                },
                            },
                            .{
                                .type = .{ .guid = "1b279432-2c0a-4d6c-aa30-7edee4b7155f".* },
                                .name = "Ashet OS",
                                .offset = 0x210D000,
                                // .size = 0x210_0000,
                                .data = .{
                                    .vfat = .{
                                        .format = .fat32,
                                        .label = "AshetOS",
                                        .tree = rootfs.finalize(),
                                    },
                                },
                            },
                        },
                    },
                });

            const limine_install_exe = limine_dep.artifact("limine-install");

            if (bios_boot) {
                const add_limine_to_image = b.addRunArtifact(limine_install_exe);
                add_limine_to_image.addArg("-i");
                add_limine_to_image.addFileArg(raw_disk_file);
                add_limine_to_image.addArg("-o");
                const disk_file = add_limine_to_image.addOutputFileArg("image.bin");
                if (!mbr_part) {
                    add_limine_to_image.addArgs(&.{ "-p", "1" }); // set GPT partition index
                }
                break :blk disk_file;
            } else {
                break :blk raw_disk_file;
            }
        },

        else => disk_image_tools.createDisk(
            machine_info.disk_size,
            .{
                .vfat = .{
                    .label = "AshetOS",
                    .format = .fat16,
                    .tree = rootfs.finalize(),
                },
            },
        ),
    };

    _ = result_files.addCopyFile(disk_image, "disk.img");

    const install_disk_image = b.addInstallFile(disk_image, "disk.img");
    b.getInstallStep().dependOn(&install_disk_image.step);
}

const MachineDependentOsConfig = struct {
    disk_size: usize,
    rom_size: ?usize,
};

const machine_info_map = std.EnumArray(Machine, MachineDependentOsConfig).init(.{
    .@"x86-pc-generic" = .{
        .rom_size = null,
        .disk_size = 67 * DiskBuildInterface.MiB,
    },
    .@"rv32-qemu-virt" = .{
        .disk_size = 0x0200_0000,
        .rom_size = 0x0200_0000,
    },
    .@"rv32-ashet-base" = .{
        .disk_size = 0x0100_0000, // TODO: Adjust to reality
        .rom_size = 0x0100_0000, // TODO: Adjust to reality
    },
    .@"arm-qemu-virt" = .{
        .disk_size = 0x0400_0000,
        .rom_size = 0x0400_0000,
    },
    .@"x86-hosted-linux" = .{
        .disk_size = 0x0400_0000,
        .rom_size = null,
    },
    .@"x86-hosted-windows" = .{
        .disk_size = 0x0400_0000,
        .rom_size = null,
    },
    .@"arm-ashet-vhc" = .{
        .disk_size = 0x0400_0000,
        .rom_size = null,
    },
    .@"arm-ashet-hc" = .{
        .disk_size = 0x0080_0000, // 4 MB, we store the disk inside the system image (upper half of the flash)
        .rom_size = 0x0080_0000, // 4 MB, we store the kernel inside the system image (lower half of the flash)
    },
});

const InstallBootloaderStep = struct {
    step: std.Build.Step,
    output_file: *std.Build.GeneratedFile,
    input_file: std.Build.LazyPath,
    bootloader: std.Build.LazyPath,

    pub fn create(builder: *std.Build, bootloader: std.Build.LazyPath, input_file: std.Build.LazyPath) *InstallBootloaderStep {
        const bundle = builder.allocator.create(InstallBootloaderStep) catch @panic("oom");
        errdefer builder.allocator.destroy(bundle);

        const outfile = builder.allocator.create(std.Build.GeneratedFile) catch @panic("oom");
        errdefer builder.allocator.destroy(outfile);

        outfile.* = .{ .step = &bundle.step };

        bundle.* = InstallBootloaderStep{
            .step = std.Build.Step.init(.{
                .id = .custom,
                .name = "install bootloader",
                .owner = builder,
                .makeFn = make,
                .first_ret_addr = null,
                .max_rss = 0,
            }),
            .bootloader = bootloader,
            .input_file = input_file,
            .output_file = outfile,
        };
        input_file.addStepDependencies(&bundle.step);
        bootloader.addStepDependencies(&bundle.step);

        return bundle;
    }

    fn make(step: *std.Build.Step, options: std.Build.Step.MakeOptions) !void {
        _ = options;

        const iss: *InstallBootloaderStep = @fieldParentPtr("step", step);
        const b = step.owner;

        const disk_image = iss.input_file.getPath2(b, step);

        var man = b.graph.cache.obtain();
        defer man.deinit();

        _ = try man.addFile(disk_image, null);

        step.result_cached = try step.cacheHit(&man);
        const digest = man.final();

        const output_components = .{ "o", &digest, "disk.img" };
        const output_sub_path = b.pathJoin(&output_components);
        const output_sub_dir_path = std.fs.path.dirname(output_sub_path).?;
        b.cache_root.handle.makePath(output_sub_dir_path) catch |err| {
            return step.fail("unable to make path '{}{s}': {s}", .{
                b.cache_root, output_sub_dir_path, @errorName(err),
            });
        };

        iss.output_file.path = try b.cache_root.join(b.allocator, &output_components);

        if (step.result_cached)
            return;

        try std.fs.Dir.copyFile(
            b.cache_root.handle,
            disk_image,
            b.cache_root.handle,
            iss.output_file.path.?,
            .{},
        );

        _ = step.owner.run(&.{
            iss.bootloader.getPath2(b, step),
            "bios-install",
            iss.output_file.path.?,
        });

        try step.writeManifest(&man);
    }
};
