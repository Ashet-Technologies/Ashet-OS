-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local function check_overlapped_cancellation()
    local clock = ashet.clock
    local now = clock.monotonic().value
    local ns_per_ms = 1000 * 1000
    local function schedule_timer(milliseconds)
        return clock.Timer.schedule(enum.from_value(ashet.Absolute, now + milliseconds * ns_per_ms))
    end

    -- Cancel a pending operation between two live ones in the timer queue.
    local later = schedule_timer(1000)
    local cancelled = schedule_timer(800)
    local sooner = schedule_timer(200)
    assert(cancelled.cancel(), "pending timer could not be cancelled")
    sooner.await()
    assert(clock.monotonic().value >= now + 200 * ns_per_ms, "earlier timer completed too soon")
    later.await()
    assert(clock.monotonic().value >= now + 1000 * ns_per_ms, "later timer completed too soon")
end

check_overlapped_cancellation()
