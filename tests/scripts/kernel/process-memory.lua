-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local function check_process_memory()
    local memory = ashet.process.memory
    -- The ABI encodes pointer alignment as log2(bytes).
    local allocations = {
        { size = 1, alignment = 0, byte = "A" },
        { size = 17, alignment = 4, byte = "\0" },
        { size = 257, alignment = 6, byte = "\255" },
    }

    for _, allocation in ipairs(allocations) do
        allocation.address = memory.allocate(allocation.size, allocation.alignment)
        assert(allocation.address > 0 and allocation.address % (1 << allocation.alignment) == 0,
            "allocation has the wrong address or alignment")
        rpc.write(allocation.address, allocation.byte:rep(allocation.size))
    end

    for index = #allocations, 1, -1 do
        local allocation = allocations[index]
        assert(rpc.read(allocation.address, allocation.size) == allocation.byte:rep(allocation.size),
            "live allocation contents changed after using another block")
        memory.release({ ptr = allocation.address, len = allocation.size }, allocation.alignment)
    end
end

check_process_memory()
