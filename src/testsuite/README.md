# Ashet OS Testsuite Runner

```sh
zig-0.17.1 build x86-pc-generic
zig-0.17.1 build --build-file src/testsuite/build.zig
src/testsuite/zig-out/bin/testsuite \
  --config tests/configs/x86-pc-generic-bios.ini \
  tests/scripts/bios.smoke
```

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

## Lua and hosted serial

Each test script gets a Lua state on its first Lua command. Globals persist
across commands and repeat blocks. Lua errors fail the test and are reported
with the test command's location. An `os.exit` call raises a Lua error.
The script timeout bounds Lua instructions and RPC socket operations.

The runner provisions a dummy COM1 and a TCP COM2 for hosted Lua tests.
Leave serial device arguments out of these profiles. Once
the guest's `remote-rpc` app starts, Lua can use the generated `ashet` bindings,
`rpc` memory helpers, and `enum` and `bitstruct` conversions. QEMU profiles
provide the standard Lua libraries. See the [RPC client README](../tools/remote-rpc/README.md)
for the ABI value mappings.

The hosted kernel accepts `serial;dummy` and `serial;tcp;IP;PORT`. Ports
are assigned IDs starting at zero in argument order. The TCP device connects
to a listener at the specified numeric address and port. The dummy device
discards writes, and nonempty reads wait for cancellation or port closure.
After a TCP peer disconnects, reads wait for cancellation or port closure
once buffered input is consumed. Writes log the disconnection and discard
the bytes.

Run the showcase with the stock hosted Linux or Windows profile. The script
launches the RPC app with the existing mouse commands, then calls the same
Lua function twice.

```sh
zig-0.17.1 build x86-hosted-linux
zig-0.17.1 build --build-file src/testsuite/build.zig --prefix zig-out
./zig-out/bin/testsuite --config tests/configs/x86-hosted-linux.ini tests/scripts/rpc.smoke
```
