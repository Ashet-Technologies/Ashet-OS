-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local function check_shared_memory()
    local first = ashet.shm.create(33)
    local second = ashet.shm.create(80)
    assert(ashet.shm.get_length(first) == 33, "first shared memory length differs from its requested size")
    assert(ashet.shm.get_length(second) == 80, "second shared memory length differs from its requested size")

    local first_address = ashet.shm.get_pointer(first)
    local second_address = ashet.shm.get_pointer(second)
    assert(first_address > 0 and first_address % 16 == 0, "first shared buffer is not 16-byte aligned")
    assert(second_address > 0 and second_address % 16 == 0, "second shared buffer is not 16-byte aligned")

    local first_data = "\0" .. ("a"):rep(32)
    local second_data = ("b"):rep(79) .. "\255"
    rpc.write(first_address, first_data)
    rpc.write(second_address, second_data)
    assert(rpc.read(ashet.shm.get_pointer(first), #first_data) == first_data, "first shared buffer changed")
    ashet.resources.release(first)
    assert(rpc.read(ashet.shm.get_pointer(second), #second_data) == second_data,
        "releasing the first shared buffer changed the second")
    ashet.resources.release(second)
end

check_shared_memory()
