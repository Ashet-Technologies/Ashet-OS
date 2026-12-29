# Kernel syscall tests

Each `.lua` entry file boots a fresh RV32 test image and checks one kernel feature
through the syscall ABI. The image's remote RPC process forwards calls. The
filesystem and font tests use the system fonts installed by the image build.

Run from the repository root with a plugin-enabled `qemu-system-riscv32` on
`PATH`. Building the plugin requires the matching QEMU plugin header, the
libdw and GLib development headers, and `pkg-config`.

```sh
just test-rv32 tests/scripts/kernel/clock.lua
```

The runner prints the path to each test's `lcov.info`. To run a single test,
pass its `.lua` path to `just test-rv32`. To use a nondefault QEMU header
directory, pass it as the second recipe argument.
