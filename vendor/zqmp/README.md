# zqmp

A QEMU Machine Protocol library for Zig 0.17.1.

## Example

The caller brings up the transport. Initialize the client, read the greeting,
then send `qmp_capabilities` and check its reply before sending ordinary
commands.

```zig
const zqmp = @import("zqmp");

var client = zqmp.Client.init(reader, writer);
{
    var message = try client.read(allocator);
    defer message.deinit();
    const version = message.value.greeting.version;
    // Inspect the QEMU version if the application needs it.
    _ = version;
}

_ = try client.send(.qmp_capabilities, .{});
{
    var message = try client.read(allocator);
    defer message.deinit();
    if (message.value.reply.result != .success) return error.NegotiationFailed;
}

_ = try client.send(.@"query-status", .{});
while (true) {
    var message = try client.read(allocator);
    defer message.deinit();
    switch (message.value) {
        .event => |event| handleEvent(event),
        .reply => |reply| {
            switch (reply.result) {
                .success => |payload| handleStatus(payload.@"query-status"),
                .failure => |failure| handleQmpError(failure),
                .untyped => unreachable,
            }
            break;
        },
        .greeting => unreachable,
    }
}
```
