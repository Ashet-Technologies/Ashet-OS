
zig := "zig-0.17.1"

optimize_kernel := "false"
optimize_apps := "debug"

default_params := "-freference-trace=10"

DEBUG_PORT := "/dev/waveshare-BCD6EEABCD.0"
rpc_dir := "zig-out/rpc"

export ZIG_LOCAL_CACHE_DIR := join(justfile_directory(), ".zig-cache")
export ZIG_LOCAL_PKG_DIR   := join(justfile_directory(), "zig-pkg")

[windows]
test_qemu_bin := join(ZIG_LOCAL_PKG_DIR, "ashet_qemu-11.1.4-b0rKmGV6ACE9FhdziE8r4ebtuOoDjiGTqAvXjQsEW4kI", "x86_64-windows")

[linux]
test_qemu_bin := join(ZIG_LOCAL_PKG_DIR, "ashet_qemu-11.1.4-b0rKmGV6ACE9FhdziE8r4ebtuOoDjiGTqAvXjQsEW4kI", "x86_64-linux")

# Builds the regular kernel images.
build:
    {{zig}} build {{default_params}} --summary none -Doptimize-kernel={{optimize_kernel}} -Doptimize-apps={{optimize_apps}} rv32-qemu-virt
    {{zig}} build {{default_params}} --summary none -Doptimize-kernel={{optimize_kernel}} -Doptimize-apps={{optimize_apps}}

# Builds the kernel images with the remote-rpc as init process.
build-test-image:
    {{zig}} build {{default_params}} --summary none -Doptimize-kernel={{optimize_kernel}} -Doptimize-apps={{optimize_apps}} -Dtest-image

# Builds the testsuite and runs the RPC unit tests.
build-testsuite:
    {{zig}} build {{default_params}} --build-file src/tools/remote-rpc/build.zig test
    {{zig}} build {{default_params}} --build-file src/testsuite/build.zig --prefix zig-out install test

run-avap-simulation:
    {{zig}} build {{default_params}} --summary none -Doptimize-kernel={{optimize_kernel}} -Doptimize-apps={{optimize_apps}} tools x86-hosted-linux

    zig-out/bin/debug-filter --elf kernel=./zig-out/x86-hosted-linux/kernel.elf \
        ./zig-out/x86-hosted-linux/kernel.elf \
        "drive;zig-out/x86-hosted-linux/disk.img" \
        "video;avap-v1;640;400;/dev/serial/by-id/usb-Ashet_Technologies_Fast_Bridge_AT-FB-00001-if00-port0"  \
        "input;evdev;/dev/input/event24" \
        "input;evdev;/dev/input/event7"

run machine:
    {{zig}} build {{default_params}} --summary none -Doptimize-kernel={{optimize_kernel}} -Doptimize-apps={{optimize_apps}} -Dmachine={{machine}} tools run


# Build the OS images and run the smoke test for every config.
[env("PATH", test_qemu_bin + PATH_VAR_SEP + env("PATH"))]
test: build-test-image build-testsuite    
    ./zig-out/bin/testsuite --config tests/configs/x86-hosted-linux.ini   tests/scripts/video.smoke
    ./zig-out/bin/testsuite --config tests/configs/x86-hosted-windows.ini tests/scripts/video.smoke

    # TODO: ./zig-out/bin/testsuite --config tests/configs/arm-ashet-hc.ini       tests/scripts/bios.smoke
    ./zig-out/bin/testsuite --config tests/configs/arm-ashet-vhc.ini       tests/scripts/bios.smoke
    # TODO: ./zig-out/bin/testsuite --config tests/configs/rv32-ashet-base.ini    tests/scripts/bios.smoke
    ./zig-out/bin/testsuite --config tests/configs/rv32-qemu-virt.ini      tests/scripts/bios.smoke
    ./zig-out/bin/testsuite --config tests/configs/x86-hosted-linux.ini    tests/scripts/bios.smoke
    ./zig-out/bin/testsuite --config tests/configs/x86-hosted-windows.ini  tests/scripts/bios.smoke
    ./zig-out/bin/testsuite --config tests/configs/x86-pc-generic-bios.ini tests/scripts/bios.smoke
    ./zig-out/bin/testsuite --config tests/configs/x86-pc-generic-uefi.ini tests/scripts/bios.smoke
    
    ./zig-out/bin/testsuite --config tests/configs/x86-hosted-linux.ini    tests/scripts/rpc.smoke
    ./zig-out/bin/testsuite --config tests/configs/x86-hosted-windows.ini  tests/scripts/rpc.smoke
    ./zig-out/bin/testsuite --config tests/configs/x86-pc-generic-bios.ini tests/scripts/rpc.smoke
    ./zig-out/bin/testsuite --config tests/configs/x86-pc-generic-uefi.ini tests/scripts/rpc.smoke

# [env("PATH", test_qemu_bin + PATH_VAR_SEP + env("PATH"))]
test-rv32:
    {{zig}} build {{default_params}} --summary none -Doptimize-kernel={{optimize_kernel}} -Doptimize-apps={{optimize_apps}} -Dtest-image rv32-qemu-virt
    {{zig}} build {{default_params}} --build-file src/testsuite/build.zig --prefix zig-out install test
    
    rm -rf zig-out/testsuite-runs/*

    # ./zig-out/bin/testsuite --config tests/configs/rv32-qemu-virt.ini      tests/scripts/bios.smoke
    ./zig-out/bin/testsuite \
        --config tests/configs/rv32-qemu-virt.coverage.ini \
        --coverage-plugin zig-out/lib/libashet-coverage.so \
        tests/scripts/video.smoke

    # ./zig-out/bin/debug-filter --elf kernel=./zig-out/rv32-qemu-virt/kernel.elf \
        qemu-system-riscv32 \
            -machine virt \
            -cpu rv32 \
            -m 32M \
            -bios none \
            -no-reboot \
            -no-shutdown \
            -snapshot \
            -d guest_errors,int \
            -display gtk,show-tabs=on \
            -global virtio-mmio.force-legacy=false \
            -device virtio-gpu-device,id=screen,xres=640,yres=400 \
            -device virtio-keyboard-device \
            -device virtio-mouse-device \
            -netdev user,id=hostnet \
            -device virtio-net-device,netdev=hostnet,mac=52:54:00:12:34:56 \
            -drive if=pflash,index=0,format=raw,file=zig-out/rv32-qemu-virt/kernel.bin \
            -drive if=pflash,index=1,format=raw,file=zig-out/rv32-qemu-virt/disk.img \
            -chardev vc,id=com1 \
            -chardev vc,id=com2 \
            -serial stdio \
            -device virtio-serial-device,max_ports=2 \
            -device virtconsole,nr=0,name=console,chardev=com1 \
            -device virtserialport,nr=1,name=rpc_port,chardev=com2

[working-directory: 'src/kernel']
build-kernel:
    {{zig}} build {{default_params}} -Dmachine=x86-hosted-linux -Dno-emit-bin

    {{zig}} build {{default_params}} -Dmachine=arm-ashet-hc
    {{zig}} build {{default_params}} -Dmachine=arm-ashet-vhc
    {{zig}} build {{default_params}} -Dmachine=arm-qemu-virt
    {{zig}} build {{default_params}} -Dmachine=rv32-qemu-virt
    {{zig}} build {{default_params}} -Dmachine=rv32-ashet-base
    {{zig}} build {{default_params}} -Dmachine=x86-pc-generic
    {{zig}} build {{default_params}} -Dmachine=x86-hosted-linux
    {{zig}} build {{default_params}} -Dmachine=x86-hosted-windows

[working-directory: 'src/userland/apps/wiki']
build-wiki:
    {{zig}} build -Dtarget=rv32

[working-directory: 'src/abi']
abi-test:
    {{zig}} build test

[working-directory: 'src/tools/debug-filter']
debug-filter:
    echo "building..."
    {{zig}} build install test

    echo "testing..."
    ./zig-out/bin/debug-filter --elf main=../../../zig-out/bin/sermon echo 'main:0x0106da60'
    ./zig-out/bin/debug-filter --elf main=../../../zig-out/bin/sermon echo 'main:0x01071a90'
    ./zig-out/bin/debug-filter --elf main=../../../zig-out/bin/elfstack echo 'main:0x0112f550'
    ./zig-out/bin/debug-filter --elf i2c=../../../zig-out/arm-ashet-hc/apps/i2c-scan.elf echo 'i2c:0x0002013d' # definition.io.i2c.open
    ./zig-out/bin/debug-filter --elf i2c=../../../zig-out/arm-ashet-hc/apps/i2c-scan.elf echo 'i2c:0x00049bb8' # std.options
    ./zig-out/bin/debug-filter --elf i2c=../../../zig-out/arm-ashet-hc/apps/i2c-scan.elf echo 'i2c:0x0004e754' # builtin.target
    ./zig-out/bin/debug-filter --elf i2c=../../../zig-out/arm-ashet-hc/apps/i2c-scan.elf echo 'i2c:0x0004ea93' # builtin.target
    ./zig-out/bin/debug-filter \
        --elf one=../../../zig-out/bin/sermon \
        --elf two=../../../zig-out/bin/elfstack \
        echo -e 'one:0x0106da60' '\n' 'two:0x0112f550'
    ./zig-out/bin/debug-filter \
        --elf one=../../../zig-out/bin/sermon \
        --elf two=../../../zig-out/bin/elfstack \
        --elf i2c=../../../zig-out/arm-ashet-hc/apps/i2c-scan.elf \
        echo -e 'one:0x0106da60' '\n' 'two:0x0112f550' '\n' 'i2c:0x0002013d' '\n' 'i2c:0x00049bb8'

build-tools:
    {{zig}} build {{default_params}} tools 

# Boot a PC guest with a COM2 socket for the RPC shell.
rpc-launch:
    #!/usr/bin/env bash
    set -e
    {{zig}} build {{default_params}} --summary none -Doptimize-kernel={{optimize_kernel}} -Doptimize-apps={{optimize_apps}} x86-pc-generic tools

    rpc_dir="{{rpc_dir}}"
    mkdir -m 700 -- "$rpc_dir"
    cleanup() {
        rm -f -- "$rpc_dir/com1.log" "$rpc_dir/com2.sock"
        rmdir -- "$rpc_dir"
    }
    trap cleanup EXIT

    echo "Double-click remote-rpc on the Ashet desktop, then run just rpc-shell in another terminal."
    qemu-system-x86_64 \
        -name ashet-rpc -display gtk \
        -machine pc -cpu pentium2 -snapshot -nic none \
        -drive if=ide,index=0,format=raw,file=zig-out/x86-pc-generic/disk.img \
        -vga none -device VGA,xres=640,yres=400,xmax=640,ymax=400,edid=true \
        -serial "stdio" \
        -serial "unix:$rpc_dir/com2.sock,server=on,wait=off"

# Connect the interactive Lua shell to the running PC guest.
rpc-shell:
    ./zig-out/bin/ashet-remote-rpc --unix "{{rpc_dir}}/com2.sock"

build-vhc:
    rm -rf zig-out/arm-ashet-vhc
    {{zig}} build {{default_params}} --summary none -Doptimize-apps=ReleaseSmall arm-ashet-vhc
    ./src/tools/exe-tool/zig-out/bin/ashet-exe dump zig-out/arm-ashet-vhc/apps/init.ashex -a > /tmp/init.ashex.txt
    ( \
        readelf --dynamic --section-headers --program-headers --wide --relocs --symbols --dyn-syms zig-out/arm-ashet-vhc/apps/init.elf ; \
        llvm-objdump -d zig-out/arm-ashet-vhc/apps/init.elf \
    ) > /tmp/dump.txt

run-vhc: build-vhc
    {{zig}} build {{default_params}} --summary none -Dmachine=arm-ashet-vhc -Doptimize-apps=ReleaseSmall install run

debug-vhc: build-vhc
    {{zig}} build {{default_params}} --summary none -Dmachine=arm-ashet-vhc -Doptimize-apps=ReleaseSmall install run -- -S ; stty sane

[working-directory: 'src/tools/exe-tool']
exe-tool:
    {{zig}} build {{default_params}}

[working-directory: 'src/tools/mkfont']
mkfont:
    {{zig}} build {{default_params}}

test-mkfont: \
    (test-mkfont-face "mono-6") \
    (test-mkfont-face "mono-8") \
    (test-mkfont-face "sans-6") \
    (test-mkfont-face "sans")

[working-directory: 'src/tools/mkfont']
test-mkfont-face font: mkfont
    ./zig-out/bin/mkfont -o ./zig-out/{{font}}.font ../../../assets/fonts/{{font}}/{{font}}.font.json
    hexdump -C ./zig-out/{{font}}.font
    wc -c ./zig-out/{{font}}.font

[working-directory: 'src/tools/mkicon']
mkicon:
    {{zig}} build {{default_params}}

dump-libashet: \
    (dump-libashet-target "arm") \
    (dump-libashet-target "x86") \
    (dump-libashet-target "rv32")

[working-directory: 'src/userland/libs/libAshetOS']
dump-libashet-target target:
    {{zig}} build {{default_params}} -Dtarget={{target}} install debug
    llvm-readelf --dynamic \
        --section-headers \
        --program-headers \
        --wide \
        --relocs \
        --symbols \
        --dyn-syms \
        --hex-dump=.ashet.patch \
        --hex-dump=.ashet.strings \
        --string-dump=.ashet.strings \
        zig-out/bin/libAshetOS.{{target}} \
        > /tmp/libashet.{{target}}.txt
    llvm-objdump -d \
        --wide \
        zig-out/bin/libAshetOS.{{target}} \
        >> /tmp/libashet.{{target}}.txt

dump-init: \
    (dump-init-target "arm") \
    (dump-init-target "x86") \
    (dump-init-target "rv32")

[working-directory: 'src/userland/apps/init']
dump-init-target target: (dump-libashet-target target) exe-tool
    {{zig}} build {{default_params}} -Dtarget={{target}} install

    llvm-readelf --dynamic \
        --section-headers \
        --program-headers \
        --wide \
        --relocs \
        --symbols \
        --dyn-syms \
        --hex-dump=.ashet.patch \
        --hex-dump=.ashet.strings \
        --string-dump=.ashet.strings \
        zig-out/bin/init \
        > /tmp/init.elf.{{target}}.txt
    llvm-objdump -d \
        --wide \
        zig-out/bin/init \
        >> /tmp/init.elf.{{target}}.txt
    
    ../../../tools/exe-tool/zig-out/bin/ashet-exe dump \
        --all \
        zig-out/apps/init.ashex  \
        > /tmp/init.ashex.{{target}}.txt
    
    @printf "\n  %s output:\n  |- %s\n  '- %s\n\n" \
        "{{target}}" \
        "/tmp/init.elf.{{target}}.txt" \
        "/tmp/init.ashex.{{target}}.txt"

[working-directory: 'research/x86-farcall']
farcall:
    {{zig}} build-exe -target x86-linux-musl -O ReleaseSmall -fno-strip -lc --name farcall farcall.S
    llvm-objdump -d ./farcall | grep -F '<main>' -A20
    gdb ./farcall --quiet --command ./gdbscript

[working-directory: 'src/tools/mkexp']
mkexp:
    {{zig}} build {{default_params}}
    ./zig-out/bin/mkexp render-md
    ./zig-out/bin/mkexp encode examples/quad-ps2.json | hexdump -C


# build the project for the RP2350
rp2350-build:
    {{zig}} build {{default_params}} -Doptimize-kernel -Dmachine=arm-ashet-hc tools install 
    llvm-size zig-out/arm-ashet-hc/kernel.elf

    ./zig-out/bin/elfstack zig-out/arm-ashet-hc/kernel.elf > zig-out/arm-ashet-hc/kernel.elfstack.svg

    arm-none-eabi-objdump -phdS zig-out/arm-ashet-hc/kernel.elf  > zig-out/arm-ashet-hc/kernel.S

    # convert kernel image to UF2 file, family=rp2350_arm_s, offset=0M
    picotool uf2 convert \
        --family 0xe48bff59 \
        --offset 0x10000000 \
        zig-out/arm-ashet-hc/kernel.elf \
        zig-out/arm-ashet-hc/kernel.uf2 \
        --verbose

    # convert disk image to UF2 file, family=data, offset=8M
    picotool uf2 convert \
        --family 0xe48bff58 \
        --offset 0x10800000 \
        zig-out/arm-ashet-hc/disk.img -t bin \
        zig-out/arm-ashet-hc/disk.uf2 \
        --verbose

# upload rp2350 code through UF2 interface
rp2350-upload-kernel: rp2350-build
    picotool load \
        --family 0xe48bff59 \
        --update \
        --verify \
        --execute \
        zig-out/arm-ashet-hc/kernel.uf2

rp2350-launch:  openocd-bootloader rp2350-upload-kernel

# upload rp2350 file system through UF2 interface
rp2350-upload-fs: rp2350-build
    picotool load \
        --update \
        --verify \
        zig-out/arm-ashet-hc/disk.uf2

rp2350-flash: rp2350-build
    arm-none-eabi-gdb \
        --batch \
        --command scripts/gdb-flash-rp2350 \
        zig-out/arm-ashet-hc/kernel.elf
# openocd -s tcl \
#     -f interface/cmsis-dap.cfg \
#     -f target/rp2350.cfg \
#     -c 'adapter speed 5000' \
#     -c "program zig-out/arm-ashet-hc/kernel.elf verify reset exit"

# launch openocd for attached rp2350
rp2350-openocd:
    openocd -s tcl \
        -f interface/cmsis-dap.cfg \
        -f target/rp2350.cfg \
        -c 'adapter speed 12000'


rp2350-reset:
    openocd -s tcl \
        -f interface/cmsis-dap.cfg \
        -f target/rp2350.cfg \
        -c 'adapter speed 5000' \
        -c 'init' \
        -c 'reset halt' \
        -c 'reset run' \
        -c 'exit'

rp2350-gdb:
    arm-none-eabi-gdb \
        -ex 'set pagination off' \
        --command "scripts/gdb-rp2350" \
        zig-out/arm-ashet-hc/kernel.elf 

rp2350-monitor:
    ./zig-out/bin/debug-filter \
        --elf kernel=zig-out/arm-ashet-hc/kernel.elf \
        --elf ntp-client.ashex=zig-out/arm-ashet-hc/apps/ntp-client.elf \
        --elf i2c-scan.ashex=zig-out/arm-ashet-hc/apps/i2c-scan.elf \
        ./zig-out/bin/sermon --baud 2000000 {{DEBUG_PORT}}

# arm-none-eabi-gdb \
qemu-gdb target:
    riscv32-elf-gdb \
        --command "scripts/gdb" \
        zig-out/{{target}}/kernel.elf 

[working-directory: 'src/website']
website:
    {{zig}} build --prominent-compile-errors -freference-trace=10
    
cmd_bootloader := "adapter speed 12000
    init
    reset halt
    rp2xxx rom_api_call RB 2
    resume
    exit"
openocd-bootloader:
    openocd -s tcl \
        -f interface/cmsis-dap.cfg \
        -f target/rp2350.cfg \
        -c '{{cmd_bootloader}}'
    sleep 0.5


slideshow:
    ./zig-out/bin/mkicon -g 600x350 -o rootfs/dev/data/slideshow/debris.abm             assets/slides/debris.png
    ./zig-out/bin/mkicon -g 600x350 -o rootfs/dev/data/slideshow/heritages.abm          assets/slides/heritages.png
    ./zig-out/bin/mkicon -g 600x350 -o rootfs/dev/data/slideshow/hoody.abm              assets/slides/hoody.png
    ./zig-out/bin/mkicon -g 600x350 -o rootfs/dev/data/slideshow/opium.abm              assets/slides/opium.png
    ./zig-out/bin/mkicon -g 600x350 -o rootfs/dev/data/slideshow/r-cade.abm             assets/slides/r-cade.png
    ./zig-out/bin/mkicon -g 600x350 -o rootfs/dev/data/slideshow/velocity.abm           assets/slides/velocity.png
    ./zig-out/bin/mkicon -g 600x350 -o rootfs/dev/data/slideshow/modern-furnishing.abm  assets/slides/modern-furnishing.png


trace:
    python scripts/profiler.py \
        > .tmp/trace.log
    
    cut -d " " -f 3 .tmp/trace.log \
        | sort \
        | uniq -c \
        | sort -h \
        > .tmp/trace.stat
