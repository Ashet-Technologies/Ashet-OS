# Ashet OS Testsuite Runner

```sh
zig-0.17.1 build x86-pc-generic
zig-0.17.1 build --build-file src/testsuite/build.zig
test_qemu_bin="$(just --evaluate test_qemu_bin)"
PATH="$test_qemu_bin:$PATH" src/testsuite/zig-out/bin/testsuite \
  --config tests/configs/x86-pc-generic-bios.ini \
  tests/scripts/bios.lua
```

On Linux, `just test` and CI put the pinned QEMU from `zig-pkg` on `PATH`
for the smoke tests.

Each launch profile declares `target` in `[system]` using the Ashet OS machine
identifier, such as `x86-pc-generic` for both PC boot modes. Lua scripts can read
this value from `rpc.target` and its platform from `rpc.platform` (`x86`, `arm`,
or `rv32`).

QEMU profiles can put `arg=-serial $RPC` after `arg=-serial $SYSLOG` to
connect COM2 to Lua RPC. Profiles can also define `arg=-chardev $RPC,id=rpc_dev`
and attach a guest device with `chardev=rpc_dev`. Every run requires guest RPC.
The runner rejects QEMU profiles missing `$RPC` and supplies COM2 for hosted
profiles. It connects before executing the script.

## RV32 kernel coverage

On Linux, build the optional Zig collector with `pkg-config`, the elfutils
`libdw` development library, and the GLib headers required by QEMU's plugin API.
Use a plugin-enabled `qemu-system-riscv32` on `PATH` and the `qemu-plugin.h` from
that QEMU's version. The pinned QEMU used by `just test` has plugins disabled.

From the repository root, build a test image with debug info and run a smoke
script using the existing RV32 profile. Replace the include directory below
with the location of your QEMU header.

```sh
zig-0.17.1 build -Dtest-image rv32-qemu-virt
zig-0.17.1 build --build-file src/testsuite/build.zig --prefix zig-out install
zig-0.17.1 build --build-file src/testsuite/build.zig --prefix zig-out \
  -Dqemu-plugin-include=/path/to/qemu/include/plugins coverage-plugin
./zig-out/bin/testsuite --config tests/configs/rv32-qemu-virt.ini \
  --coverage-plugin zig-out/lib/libashet-coverage.so tests/scripts/bios.lua
```

The profile's `[symbols]` entry `kernel` must point to the unstripped ELF from
the same build as the boot image. The runner prints the path to `lcov.info` in
its run directory. The report lists executable lines in `src/kernel`, using
`1` if any instruction on a line was reached and `0` if it was missed. The
plugin writes the report at QEMU exit. A forced termination can leave it
absent. Check the run's `qemu.log` for plugin diagnostics.

Install [CoverLens](https://marketplace.visualstudio.com/items?itemName=fogio.coverlens)
in VS Code to see file totals in its Explorer panel and line coverage in the
editor. Open the repository root as the workspace. To view just one run, set
`coverlens.coverageFiles` to that report's workspace-relative path and run
**CoverLens: Reload Coverage Files**.

## Lua tests

Pass a Lua file to the testsuite. The runner compiles it before starting the
guest and executes it after the boot-ready message. Use ordinary Lua functions
and loops. `require` also searches the directory of the entry script for
helpers. The runner leaves the process working directory as it was.

| Function                                         | Behavior                                                                               |
| ------------------------------------------------ | -------------------------------------------------------------------------------------- |
| `test.wait "5s"`                                 | Sleep in host time. Durations use integer seconds or milliseconds.                     |
| `test.wait "ready!"`                             | Wait for a console substring and advance the wait cursor past the match.               |
| `test.wait_console "100ms"`                      | Match console text literally, even if it looks like a duration.                        |
| `test.assert.console "ready!"`                   | Check the console output currently visible since the last barrier.                     |
| `test.barrier()`                                 | Advance the assertion cursor to the end of the currently visible console output.       |
| `test.input.mouse.move(10, -50, "250ms")`        | Move right and up over 250 milliseconds.                                               |
| `test.input.mouse.left("down")`                  | Set a button state to `"down"` or `"up"`. Buttons also accept `lmb`, `mmb`, and `rmb`. |
| `test.input.mouse.scroll(1)`                     | Send one vertical step. Two arguments specify horizontal and vertical steps.           |
| `test.keymap "de"`                               | Select the runner's text map for the guest layout. Supported maps are `de` and `pl`.   |
| `test.input.type("foo", ashet.KeyUsageCode.tab)` | Type literal text and tap physical keys in argument order.                             |
| `test.screen.capture "foo.abm"`                  | Save an opaque ABM or GIF screenshot inside the run directory.                         |
| `test.assert.screen.contains "example.gif"`      | Return the first exact match's top-left coordinates or fail the assertion.             |

The file extension selects the capture format (`.abm` or `.gif`). Screen
assertions read reference files relative to the entry script. They check one
frame immediately. Use `test.wait` first if the guest needs time to draw.

```lua
local x, y = test.assert.screen.contains "example.gif"
```

The search scans each row from left to right, starting at the top. The
returned coordinates are absolute pixel positions measured from the screen's
top-left corner `(0, 0)`. Mouse movement commands take relative offsets.

References can be opaque ABMs produced by the runner or single-image, opaque
GIFs whose color tables contain only Ashet colors. Palette order and size can
differ. Every pixel in the reference rectangle must match the corresponding
Ashet color index. QEMU RGB captures use the same conversion to Ashet colors
for both output formats and assertions.

Positive wheel steps go right and down. `test.mouse` is an alias for
`test.input.mouse`.

```sh
zig-0.17.1 build x86-hosted-linux
zig-0.17.1 build --build-file src/testsuite/build.zig --prefix zig-out
./zig-out/bin/testsuite --config tests/configs/x86-hosted-linux.ini tests/scripts/rpc.lua
```
