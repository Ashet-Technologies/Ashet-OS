-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local clock = ashet.clock

local function check_monotonic_clock()
    local previous = clock.monotonic().value
    for _ = 1, 4 do
        local now = clock.monotonic().value
        assert(now >= previous, "monotonic clock moved backwards")
        previous = now
    end

    local deadline = enum.from_value(ashet.Absolute, previous + 40 * 1000 * 1000)
    clock.Timer(deadline)
    assert(clock.monotonic().value >= deadline.value, "timer fired before its deadline")

    clock.Timer(ashet.Absolute.system_start)
    assert(clock.monotonic().value >= deadline.value, "clock moved backwards after an expired timer")
end

check_monotonic_clock()
