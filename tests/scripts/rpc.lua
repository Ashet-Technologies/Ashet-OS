local expected = { "hello from Lua", "42" }
local calls = 0
local last_time

function check_rpc(message)
    calls = calls + 1
    assert(type(message) == "string" and message == expected[calls])
    local now = ashet.clock.monotonic().value
    assert(math.type(now) == "integer")
    assert(last_time == nil or now >= last_time)
    last_time = now
end
