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
