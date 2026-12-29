# Kernel syscall tests

Each `.smoke` file boots a fresh RV32 test image and checks one kernel feature
through the syscall ABI. The image's remote RPC process forwards calls. The
filesystem and font tests use the system fonts installed by the image build.

Run from the repository root with a plugin-enabled `qemu-system-riscv32` on
`PATH`. Building the plugin requires the matching QEMU plugin header, the
libdw and GLib development headers, and `pkg-config`.

```sh
zig-0.17.1 build -Dtest-image -Doptimize-kernel=false -Doptimize-apps=debug rv32-qemu-virt
zig-0.17.1 build --build-file src/testsuite/build.zig --prefix zig-out \
  -Dqemu-plugin-include=/path/to/qemu/include/plugins install coverage-plugin

for script in tests/scripts/kernel/*.smoke; do
  ./zig-out/bin/testsuite --config tests/configs/rv32-qemu-virt.ini \
    --coverage-plugin zig-out/lib/libashet-coverage.so "$script" || exit 1
done
```

The runner prints the path to each test's `lcov.info`. To run a single test,
pass its `.smoke` path to the same command.
