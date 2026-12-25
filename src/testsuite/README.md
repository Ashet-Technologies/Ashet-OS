# Ashet OS Testsuite Runner

```sh
zig-0.17.1 build x86-pc-generic
zig-0.17.1 build --build-file src/testsuite/build.zig
test_qemu_bin="$(just --evaluate test_qemu_bin)"
PATH="$test_qemu_bin:$PATH" src/testsuite/zig-out/bin/testsuite \
  --config tests/configs/x86-pc-generic-bios.ini \
  tests/scripts/bios.smoke
```

On Linux, `just test` and CI put the pinned QEMU from `zig-pkg` on `PATH`
for the smoke tests.

QEMU profiles can put `arg=-serial $RPC` after `arg=-serial $SYSLOG` to
connect COM2 to Lua RPC. Profiles can also define `arg=-chardev $RPC,id=rpc_dev`
and attach a guest device with `chardev=rpc_dev`. The runner opens the RPC
socket for scripts with Lua commands and uses QEMU's `null` backend otherwise.

## Script commands

| Statement                                        | Behavior                                                                                                                            |
| ------------------------------------------------ | ----------------------------------------------------------------------------------------------------------------------------------- |
| `wait 5s`                                        | Sleep in host time. Durations use integer seconds or milliseconds.                                                                  |
| `wait "ready!"`                                  | Wait for a serial substring and advance the wait cursor past the match.                                                             |
| `assert console "foo"`                           | Check the serial bytes currently visible since the last barrier.                                                                    |
| `barrier`                                        | Move the assertion cursor to the end of the currently visible serial output.                                                        |
| `repeat 5 { ... }`                               | Repeat a block. Blocks can nest.                                                                                                    |
| `mouse move 10 -50 250ms`                        | Move right and up over 250 milliseconds.                                                                                            |
| `mouse left down`, `mouse lmb up`                | Change a button state. Right and middle also accept `rmb` and `mmb`.                                                                |
| `mouse scroll 50`, `mouse scroll 50 25`          | Send vertical or horizontal and vertical wheel steps. Positive steps go right and down.                                             |
| `keymap de`, `keymap pl`                         | Select the runner’s text mapping for the layout already active in the guest. The stock BIOS image and runner default to `de`.       |
| `type f3, "foo", tab, tab, Return, "hello", tab` | Type quoted text through the selected layout and tap named keys in the given order. Separate inputs with spaces or optional commas. |
| `screenshot foo.abm`                             | Save an opaque ABM bitmap inside the run directory.                                                                                 |
| `lua-load ./fixture.lua`                         | Execute a Lua file in this test's Lua state. Resolve relative paths from the test script's directory.                               |
| `lua-call check_rpc "hello" 42`                  | Call a global Lua function. Both arguments are strings, and return values are discarded.                                            |

```sh
zig-0.17.1 build x86-hosted-linux
zig-0.17.1 build --build-file src/testsuite/build.zig --prefix zig-out
./zig-out/bin/testsuite --config tests/configs/x86-hosted-linux.ini tests/scripts/rpc.smoke
```
