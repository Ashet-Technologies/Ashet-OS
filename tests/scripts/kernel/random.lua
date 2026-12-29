-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local function check_random_buffer()
    local random = ashet.random.get_soft_random
    local guard = 8
    local length = 256
    local initial = ("Z"):rep(length + 2 * guard)
    local buffer = rpc.Buffer(rpc.u8, #initial)
    rpc.write(buffer, initial)

    local address = rpc.alloc(guard, 1)
    rpc.write(address, ("Z"):rep(guard))
    random { ptr = address, len = 0 }
    assert(rpc.read(address, guard) == ("Z"):rep(guard), "empty random request wrote to memory")
    rpc.free(address)

    local payload = rpc.slice(buffer, guard + 1, guard + length)
    random(payload)
    local first = rpc.read(buffer, #initial)
    assert(first:sub(1, guard) == initial:sub(1, guard), "random request wrote before its buffer")
    assert(first:sub(guard + length + 1) == initial:sub(guard + length + 1),
        "random request wrote past its buffer")
    assert(first:sub(guard + 1, guard + length) ~= initial:sub(guard + 1, guard + length),
        "random request left the payload unchanged")

    random(payload)
    assert(rpc.read(payload, length) ~= first:sub(guard + 1, guard + length),
        "two random requests produced the same payload")
    rpc.free(buffer)
end

check_random_buffer()
