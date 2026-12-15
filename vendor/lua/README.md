# Lua 5.4.7

This package forks the [allyourcodebase Lua 5.4.7 tag](https://github.com/allyourcodebase/lua/tree/5.4.7).
The Zig 0.17.1 port was written by GPT-6.2 Sol. The package builds the original
Lua 5.4.7 C sources using the source pin in its manifest.

Run `zig-0.17.1 build` to install the library, interpreter, and bytecode compiler.
Dependents can link the static `lua` artifact and use the `headers` named path for
the C API.
