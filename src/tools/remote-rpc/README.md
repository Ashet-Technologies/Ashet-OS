# remote-rpc client library

**AI-written.** This module has been written by "GPT-6.2 Sol".

This package contains the Zig client library, the reference CLI, and the generator for syscall and ARC codecs.

## Lua CLI

Start `remote-rpc` on the Ashet desktop, then connect to its serial port or the
Unix socket that QEMU exposes for COM2.

```sh
ashet-remote-rpc --unix /tmp/ashet-com2.sock
ashet-remote-rpc --serial /dev/ttyUSB0 -e 'print(ashet.clock.monotonic())'
ashet-remote-rpc --unix /tmp/ashet-com2.sock run example.lua first-argument
```

With no command, the tool opens a REPL. Enter an expression to print its result,
or enter Lua statements across one or more lines. Send EOF or call `os.exit()`
to close the session.
Use `run -` to execute a script from stdin without prompts. Script arguments
are available in `arg` and `...`. The `smoke` and `dump` commands remain available.

### How the ABI maps to Lua

The build turns the ABI into RPC codecs and a list of entries for the Lua
interpreter to register. Names and capitalization come from the ABI. [ashet.abi](../../abi/src/ashet.abi)

| ABI declaration                | Lua mapping                                                                                |
| ------------------------------ | ------------------------------------------------------------------------------------------ |
| `namespace clock`              | `ashet.clock` is a table. Nested namespaces add another table level.                       |
| `syscall monotonic` in `clock` | `ashet.clock.monotonic()` returns an `ashet.Absolute` timestamp in nanoseconds since boot. |
| `async_call Timer` in `clock`  | `ashet.clock.Timer` is a callable table. Calling it waits for completion.                  |
| `enum IP_Type` in `network`    | `ashet.network.IP_Type` holds the named values `ipv4` and `ipv6`.                          |
| `struct Point`                 | `ashet.Point` constructs a typed value from a table with `x` and `y` fields.                |

Pass `in` fields as positional arguments in declaration order or use a table
keyed by their ABI names. Both forms work for syscalls, direct ARC calls, and
ARC `.schedule` calls. Named tables must include every non-nullable input.
Each `out` field becomes a Lua return value in declaration order. Entries with no
outputs return no values. Type declarations determine how values are
encoded and decoded. Wrap a call in `pcall` to catch argument, kernel, or
transport errors. Calls that accept callbacks report `unsupported`.

```lua
local system = ashet.fs.find_filesystem { name = "SYS" }
local directory = ashet.fs.OpenDrive { fs_id = system, path = "apps/desktop" }
local desktop = ashet.process.Spawn { dir = directory, path = "classic.ashex", argv = {} }
```

When a call has one argument that can itself be a table, the named form wraps
it under its ABI argument name as the table's sole key. For example,
`ashet.draw.create_memory_framebuffer { size = { width = 8, height = 8 } }`
passes a named argument. The positional table has `width` and `height` at the
outer level, and the typed form takes `ashet.Size { width = 8, height = 8 }`.

#### Value representation

- Addresses and handles are integers. Nullable addresses accept `nil`.
- Lua 5.4 integers are signed 64-bit values. Use `math.type(value)` to
  distinguish `"integer"` from `"float"`. Unsigned 64-bit ABI values use
  the full bit pattern of the Lua integer.
- Input `str` and `bytestr` parameters accept Lua strings directly. For example,
  `ashet.fs.find_filesystem("SYS")` sends the name inline.
- A top-level immutable slice passed to a syscall also accepts a Lua array.
  Each element uses its guest ABI layout. Any addresses inside an element
  still refer to guest memory.
- Slice arguments and results use `{ptr = p, len = n}`. The length is in elements.
  Pass `{}` for a slice argument with zero elements. Nullable slice arguments
  also accept `nil`. Pass `nil` positionally when omitting a call's sole slice
  argument. Pointer arguments refer to guest memory, which must stay valid
  until an ARC completes.
- Byte arrays are binary strings, and other arrays use 1-based tables.

#### Structs, unions, and bitstructs

ABI aggregate types are callable at their declared paths. They accept a
field table and return typed userdata. Struct fields are writable and
assignments are checked against the declared field types. Assigning to an
undeclared field raises an error. Union and bitstruct values are immutable.
A union initializer supplies exactly one field. Reading an inactive union
field returns `nil`.

```lua
local point = ashet.Point { x = 10, y = 20 }
point.x = 30
print(point.x, point.y)
print(rpc.sizeOf(ashet.Point), rpc.alignOf(ashet.Point))  -- 4  2

local flags = ashet.WindowFlags { popup = true, resizable = false }
local bits = bitstruct.to_int(ashet.WindowFlags, flags)
assert(bitstruct.from_int(ashet.WindowFlags, bits).popup)
```

`rpc.sizeOf(Type)` and `rpc.alignOf(Type)` report the type's guest ABI
layout in bytes. `bitstruct.from_int(Type, integer)` and
`bitstruct.to_int(Type, value)` preserve the packed representation,
including reserved bits.

RPC arguments accept matching typed values and plain field tables. An
untagged union argument supplied as a table has exactly one field. Struct
and bitstruct RPC results are field tables, and untagged union results are
binary strings.

#### Enumerations

ABI enum values are immutable Lua userdata. Each value carries the identity
of its enum type, so an argument expecting `network.IP_Type` accepts a value
of that type. Guest addresses and resource handles use integers.

```lua
local network = ashet.network
local v4 = network.IP_Type.ipv4
print(v4, v4.name, v4.value)
assert(enum.from_name(network.IP_Type, "ipv4") == v4)
assert(enum.from_value(network.IP_Type, 2) == network.IP_Type.ipv6)
```

`enum.from_name(Type, name)` returns `nil` for an unknown name.
`enum.from_value(Type, number)` also accepts unnamed backing values for
non-exhaustive enums. Their `.name` is `nil`. Invalid backing values return
`nil`. For unsigned 64-bit enums, `.value` uses the full bit pattern of the
Lua integer. Repeated lookups of the same type and number share an identity
while the value is live.

#### Inline slices on the wire

Each top-level immutable syscall slice and each existing ARC byte string has
a one-byte wire tag. Tag `0` is followed by a target address and element count
as two little-endian `u32` values. Tag `1` is followed by a little-endian `u32`
element count, zero padding up to the slice's ABI alignment measured from the
start of the frame, and the inline elements. Byte strings have alignment one.
Padding and inline data count toward the 8 KiB request payload limit. Rebuild
the host client and guest app together when changing the wire format.

### RPC memory helpers

The `rpc` table contains the transport's guest memory helpers.

| Function                     | Behavior                                                                      |
| ---------------------------- | ----------------------------------------------------------------------------- |
| `rpc.alloc(size, alignment)` | Allocates `size` bytes in the guest and returns the pointer.                  |
| `rpc.free(ptr)`              | Frees an allocation made by `rpc.alloc`.                                      |
| `rpc.write(ptr, bytes)`      | Writes a Lua string as bytes to guest memory.                                 |
| `rpc.read(ptr, size)`        | Reads `size` bytes from guest memory and returns them as a binary Lua string. |

```lua
local bytes = "a\0b"
local p = rpc.alloc(#bytes, 1)
rpc.write(p, bytes)
assert(rpc.read(p, #bytes) == bytes)
rpc.free(p)
```

### Managed guest buffers

`rpc.Buffer(ashet.Point)` allocates one zero-initialized object in guest memory.
Reading or assigning a named field transfers that field over RPC. Unknown
fields raise a Lua error. `rpc.Buffer(T, count)` allocates an array of `count`
elements, including when `count` is `1`. Arrays use 1-based indices. Indexing
an array of scalars returns a Lua value. Indexing an array of aggregates
returns a live object view. An enum whose backing value zero is invalid
requires initialization before it can be read.

Use the existing ABI type tables for aggregates, enumerations, and resource
handles. Lua scalar descriptors live under `rpc`, including `rpc.bool`,
`rpc.u8` through `rpc.u64`, `rpc.i8` through `rpc.i64`, `rpc.usize`,
`rpc.isize`, `rpc.f32`, and `rpc.f64`. Scalar allocations use the array form.

```lua
local points = rpc.Buffer(ashet.Point, 2)
rpc.memset(points, {
    { x = 10, y = 20 },
    { x = 30, y = 40 },
})

local first = points[1]
rpc.memset(first, { x = 50, y = 60 })
assert(points[1].x == 50 and points[2].x == 30)

local tail = rpc.slice(points, 2, 2)
tail[1].y = 80
assert(points[2].y == 80)
rpc.free(points)

local name = rpc.Buffer(rpc.u8, 3)
rpc.memset(name, "SYS")
local filesystem = ashet.fs.find_filesystem(name)
```

`rpc.slice(array, first, last)` creates a view with inclusive bounds.
`rpc.memset(buffer, source)` assigns a complete value. For an array, supply
one value per element in a dense table or a binary string of the same length
for `rpc.u8`. Lua validates and encodes the assignment before sending any
writes. If the transport fails during a multi-frame write, earlier writes
may already have reached the guest. `rpc.read` and `rpc.write` also accept
buffers and views, with the amount checked against their byte extent.

Object views can be passed as `*T`, and array views as `[]T` or `[*]T`.
An array can also satisfy `*[N]T` when its type and length match. The bindings
check the pointee type, shape, and guest address alignment. Byte buffers can
satisfy `str`, `bytestr`, and `bytebuf` parameters.

Every view keeps its allocation alive. `rpc.free(root)` releases an
allocation and invalidates its views. Garbage collection also queues unused
allocations for release. Managed buffers passed to an ARC stay allocated
until it completes or cancellation is confirmed. Keep the buffer alive if
guest code retains the address beyond that point or beyond a synchronous
call. Use unmanaged allocations for APIs that take ownership of memory.

### ARCs and futures

Calling an ARC directly waits for it. Calling its `.schedule(...)` method
returns a future, which owns `.await()` and `.cancel()`. The Lua registry
skips the raw `overlapped.schedule` and `overlapped.cancel` syscalls.

`ashet.select(f1, f2, ...)` waits for one of the supplied futures and returns
it. If several are ready, the first supplied future wins. Other schedules
continue independently.

```lua
local function absolute(nanoseconds)
    return enum.from_value(ashet.Absolute, nanoseconds)
end

local now = ashet.clock.monotonic().value
ashet.clock.Timer(absolute(now + 100000000))

now = ashet.clock.monotonic().value
local slow = ashet.clock.Timer.schedule(absolute(now + 200000000))
local fast = ashet.clock.Timer.schedule(absolute(now + 100000000))
local ready = ashet.select(slow, fast)
ready.await()
slow.await()
```

A future's `.await()` returns its outputs in ABI order. Subsequent waits reuse
the same completion. `.cancel()` returns true for a cancelled future and false
if completion won the race. Awaiting a cancelled future raises a Lua error.
The connection's `--timeout-ms` option also applies while waiting for ARC traffic.
