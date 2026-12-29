local video = ashet.video
local primary = video.VideoOutputID.primary
local invalid_id = enum.from_value(video.VideoOutputID, 0xffff)
local BufferKind = video.BufferKind
local BufferMappingSupport = video.OutputProperties.BufferMappingSupport
local PresentMode = video.PresentMode
local properties, output, released_output, back_buffer

local expected_resolutions = {
    ["arm-ashet-vhc"] = { width = 640, height = 400 },
    ["arm-qemu-virt"] = { width = 640, height = 400 },
    ["rv32-qemu-virt"] = { width = 640, height = 400 },
    ["x86-hosted-linux"] = { width = 640, height = 400 },
    ["x86-hosted-windows"] = { width = 640, height = 400 },
    ["x86-pc-generic"] = { width = 800, height = 600 },
}

local function fails_with(operation, expected, action, ...)
    local ok, message = pcall(action, ...)
    local prefix = "ashet.video." .. operation .. ": " .. expected .. " ("
    assert(
        not ok and tostring(message):sub(1, #prefix) == prefix,
        operation .. " expected " .. expected .. ", got " .. (ok and "success" or tostring(message))
    )
end

local function check_outputs()
    assert(video.enumerate(nil) == 1, "expected one video output")
    local ids = rpc.Buffer(video.VideoOutputID, 1)
    ids[1] = invalid_id
    assert(video.enumerate(ids) == 1, "enumerate returned the wrong count")
    assert(ids[1] == primary, "enumerate returned the wrong output ID")
    rpc.free(ids)

    properties = video.query_output(primary)
    local size = properties.current_resolution
    local expected = expected_resolutions[rpc.target]
    if expected then
        assert(size.width == expected.width and size.height == expected.height,
            ("%s expected %dx%d, got %dx%d"):format(rpc.target, expected.width, expected.height, size.width, size.height))
    end
    assert(size.width >= 3 and size.height >= 3, "video output is too small for the test rectangle")
    assert(properties.flags.allows_partial_update, "video output should support partial updates")
    assert(properties.flags.allows_unsynchronized_present or properties.flags.allows_synchronized_present,
        "expected at least one supported presentation mode")
    if rpc.target == "x86-hosted-linux" or rpc.target == "x86-hosted-windows" then
        assert(properties.front_buffer_mapping == BufferMappingSupport.none, "unexpected hosted front buffer support")
    end
    assert(properties.back_buffer_mapping ~= BufferMappingSupport.none, "expected back buffer support")
    fails_with("query_output", "InvalidId", video.query_output, invalid_id)
end

local function check_enumeration_bounds()
    local id_size = rpc.sizeOf(video.VideoOutputID)
    local sentinel = string.pack("<I2", invalid_id.value)
    local storage = rpc.alloc(id_size, rpc.alignOf(video.VideoOutputID))
    rpc.write(storage, sentinel)
    assert(video.enumerate({ ptr = storage, len = 0 }) == 1, "zero capacity changed the output count")
    assert(rpc.read(storage, id_size) == sentinel, "enumerate wrote past zero capacity")
    rpc.free(storage)

    local ids = rpc.Buffer(video.VideoOutputID, 2)
    rpc.memset(ids, { invalid_id, invalid_id })
    assert(video.enumerate(ids) == 1, "extra capacity changed the output count")
    assert(ids[1] == primary and ids[2] == invalid_id, "enumerate changed the unused output slot")
    rpc.free(ids)
end

local function check_acquisition()
    fails_with("acquire", "InvalidId", video.acquire, invalid_id)
    released_output = video.acquire(primary)
    fails_with("acquire", "OutputInUse", video.acquire, primary)
    ashet.resources.release(released_output)
    fails_with("get_resolution", "InvalidHandle", video.get_resolution, released_output)

    output = video.acquire(primary)
    local size = video.get_resolution(output)
    assert(size.width == properties.current_resolution.width and size.height == properties.current_resolution.height,
        "get_resolution disagrees with query_output")
end

local function check_vblank()
    fails_with("WaitForVBlank", "InvalidHandle", video.WaitForVBlank, released_output)
    video.WaitForVBlank(output)
    video.WaitForVBlank(output)
end

local function check_writes()
    local destination = ashet.Rectangle { x = 1, y = 1, width = 2, height = 2 }
    local pixels = rpc.Buffer(ashet.Color, 5)
    local red = ashet.Color { hue = 0, value = 7, saturation = 3 }
    local blue = ashet.Color { hue = 5, value = 7, saturation = 3 }
    rpc.memset(pixels, { red, blue, red, blue, red })

    -- With stride 3, the last row only needs its two visible pixels.
    video.WritePixels(output, destination, pixels, 3, PresentMode.immediate)
    local empty = ashet.Rectangle { x = 1, y = 1, width = 0, height = 0 }
    video.WritePixels(output, empty, { ptr = 0, len = 0 }, 0, PresentMode.immediate)

    local outside = ashet.Rectangle { x = properties.current_resolution.width, y = 1, width = 2, height = 2 }
    fails_with("WritePixels", "InvalidRegion", video.WritePixels, output, outside, pixels, 3, PresentMode.immediate)
    fails_with("WritePixels", "InvalidStride", video.WritePixels, output, destination, pixels, 1, PresentMode.immediate)
    fails_with("WritePixels", "BufferSize", video.WritePixels, output, destination, rpc.slice(pixels, 1, 4), 3,
        PresentMode.immediate)
    fails_with("WritePixels", "InvalidHandle", video.WritePixels, released_output, destination, pixels, 3,
        PresentMode.immediate)
    rpc.free(pixels)
end

local function check_mappings()
    fails_with("create_buffer_mapping", "InvalidHandle", video.create_buffer_mapping, released_output,
        BufferKind.back_buffer)
    back_buffer = video.create_buffer_mapping(output, BufferKind.back_buffer)
    fails_with("get_video_memory", "InvalidHandle", video.get_video_memory, output)

    local memory = video.get_video_memory(back_buffer)
    local size = properties.current_resolution
    assert(memory.width == size.width and memory.height == size.height, "invalid mapped dimensions")
    assert(memory.base ~= 0 and memory.stride >= memory.width, "invalid mapped address or stride")

    local red = ashet.Color { hue = 0, value = 7, saturation = 3 }
    local pixel = string.char(bitstruct.to_int(ashet.Color, red))
    local second_row = memory.base + memory.stride * rpc.sizeOf(ashet.Color)
    rpc.write(second_row, pixel)
    assert(rpc.read(second_row, #pixel) == pixel, "mapped pixel could not be read back")

    fails_with("create_buffer_mapping", "AlreadyExists", video.create_buffer_mapping, output, BufferKind.back_buffer)
    if properties.front_buffer_mapping == BufferMappingSupport.none then
        fails_with("create_buffer_mapping", "Unsupported", video.create_buffer_mapping, output, BufferKind.front_buffer)
    else
        local front_buffer = video.create_buffer_mapping(output, BufferKind.front_buffer)
        local front_memory = video.get_video_memory(front_buffer)
        assert(front_memory.width == size.width and front_memory.height == size.height, "invalid front buffer dimensions")
        ashet.resources.release(front_buffer)
    end
end

local function check_present()
    video.Present(back_buffer, PresentMode.immediate)
end

local function check_implicit_delete()
    ashet.process.debug.write_log(ashet.LogLevel.err, "before release")
    ashet.resources.release(output)
    ashet.process.debug.write_log(ashet.LogLevel.err, "after release")
    fails_with("get_video_memory", "InvalidHandle", video.get_video_memory, back_buffer)
    fails_with("Present", "InvalidHandle", video.Present, back_buffer, PresentMode.immediate)
end

local function check_buffer_mapping_liveness()
    local output = video.acquire(primary)
    local expected_size = video.query_output(primary).current_resolution


    local mapping, framebuf = nil, nil

    local function create_mapping()
        assert(mapping == nil)
        mapping = video.create_buffer_mapping(output, video.BufferKind.back_buffer)
    end

    local function create_framebuf()
        assert(framebuf == nil)
        framebuf = ashet.draw.create_video_framebuffer(output)
    end

    local function access_framebuf()
        assert(framebuf ~= nil)
        local size = ashet.draw.get_framebuffer_size(framebuf)
        assert(size.width == expected_size.width)
        assert(size.height == expected_size.height)
    end

    local function access_mapping()
        assert(mapping ~= nil)
        local size = ashet.video.get_video_memory(mapping)
    end

    local function destroy_mapping()
        assert(mapping ~= nil)
        ashet.resources.release(mapping)
        mapping = nil
    end


    local function destroy_framebuf()
        assert(framebuf ~= nil)
        ashet.resources.release(framebuf)
        framebuf = nil
    end

    sequences = {
        -- destroy mapping before framebuf
        {
            create_mapping,
            access_mapping,  -- mapping must be active here
            create_framebuf,
            access_mapping,  -- both resources must be active here
            access_framebuf, -- both resources must be active here
            destroy_mapping,
            access_framebuf, -- internal back buffer must still be kept alive
            destroy_framebuf,
        },

        -- destroy framebuf before mapping
        {
            create_mapping,
            access_mapping,  -- mapping must be active here
            create_framebuf,
            access_mapping,  -- both resources must be active here
            access_framebuf, -- both resources must be active here
            destroy_framebuf,
            access_mapping,  -- internal back buffer must still be kept alive
            destroy_mapping,
        },
    }

    for _, sequence in ipairs(sequences) do
        assert(mapping == nil)
        assert(framebuf == nil)

        for _, step in ipairs(sequence) do
            step()
        end

        assert(mapping == nil)
        assert(framebuf == nil)
    end

    ashet.resources.release(output)
end

check_outputs()
check_enumeration_bounds()
check_acquisition()
check_vblank()
check_writes()
check_mappings()
check_present()
check_implicit_delete()
check_buffer_mapping_liveness()
