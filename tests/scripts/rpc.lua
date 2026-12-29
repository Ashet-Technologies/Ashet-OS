test.wait "remote-rpc listening on COM2"

local expected = { "hello from Lua", "42" }
local calls = 0
local last_time

local function check_rpc(message)
    calls = calls + 1
    assert(type(message) == "string" and message == expected[calls])
    local now = ashet.clock.monotonic().value
    assert(math.type(now) == "integer")
    assert(last_time == nil or now >= last_time)
    last_time = now
end

local function fails_with(expected, action)
    local ok, message = pcall(action)
    assert(not ok and message:find(expected, 1, true), tostring(message))
end

local function check_arguments()
    local fs = ashet.fs
    assert(fs.find_filesystem { name = "SYS" } == fs.find_filesystem("SYS"))
    assert(fs.find_filesystem({}) == fs.find_filesystem(""))

    local video = ashet.video
    local outputs = video.enumerate(nil)
    assert(video.enumerate({}) == outputs)
    assert(video.enumerate { ids = {} } == outputs)
    assert(video.enumerate { ptr = 0, len = 0 } == outputs)
    fails_with("ExpectedInteger", function() video.enumerate { ids = { true } } end)
    ashet.random.get_soft_random({})

    local size = { width = 8, height = 8 }
    local create_framebuffer = ashet.draw.create_memory_framebuffer
    ashet.resources.release(create_framebuffer(size))
    ashet.resources.release(create_framebuffer(ashet.Size(size)))
    ashet.resources.release(create_framebuffer { size = size })

    local system = ashet.FileSystemId.system
    local directory = fs.OpenDrive.schedule { path = "apps", fs_id = system }.await()
    ashet.resources.release(directory)
    fails_with("missing named argument 'path'", function() fs.OpenDrive { fs_id = system } end)
    fails_with("unknown named argument 'extra'", function() fs.OpenDrive { fs_id = system, path = "apps", extra = true } end)
    fails_with("argument 'path': ExpectedTable", function() fs.OpenDrive { fs_id = system, path = 3 } end)
end

local function check_buffers()
    local point = rpc.Buffer(ashet.Point)
    assert(point.x == 0 and point.y == 0)
    point.x = -123
    assert(point.x == -123 and point.y == 0)
    assert(rpc.read(point, 4) == string.pack("<i2i2", -123, 0))
    fails_with("UnknownField", function() point.z = 1 end)
    fails_with("ExpectedString", function() return point[1] end)
    fails_with("ScalarBufferRequiresCount", function() rpc.Buffer(rpc.u8) end)
    fails_with("ExpectedNonemptyBuffer", function() rpc.Buffer(rpc.u8, 0) end)
    fails_with("BufferTooLarge", function() rpc.Buffer(ashet.Point, 0x40000000) end)

    local points = rpc.Buffer(ashet.Point, 4)
    rpc.memset(points, {
        { x = 1, y = 2 },
        { x = 3, y = 4 },
        { x = 5, y = 6 },
        { x = 7, y = 8 },
    })
    local middle = rpc.slice(points, 2, 3)
    local item = middle[1]
    rpc.memset(item, { x = -10, y = -20 })
    assert(points[2].x == -10 and points[2].y == -20)
    middle[2] = ashet.Point { x = 9, y = 10 }
    assert(points[3].x == 9 and points[3].y == 10)
    fails_with("BufferOutOfBounds", function() return middle[3] end)
    fails_with("ExpectedInteger", function() return middle.x end)
    fails_with("BufferOutOfBounds", function() rpc.slice(middle, 2, 1) end)
    fails_with("InvalidArrayLength", function() rpc.memset(middle, {{ x = 1, y = 1 }}) end)
    fails_with("ExpectedArray", function()
        rpc.memset(middle, {{ x = 2, y = 2 }, { x = 3, y = 3 }, extra = true})
    end)
    fails_with("IntegerOutOfRange", function()
        rpc.memset(middle, {{ x = 100, y = 1 }, { x = 40000, y = 1 }})
    end)
    assert(middle[1].x == -10 and middle[2].x == 9)
    fails_with("ExpectedRootBuffer", function() rpc.free(item) end)
    middle = nil
    points = nil
    collectgarbage("collect")
    assert(item.x == -10)

    local single = rpc.Buffer(ashet.Point, 1)
    fails_with("ExpectedInteger", function() single.x = 5 end)
    local view = single[1]
    view.x = 55
    assert(rpc.slice(single, 1, 1)[1].x == 55)
    rpc.free(single)
    fails_with("BufferReleased", function() return view.x end)
    fails_with("BufferReleased", function() rpc.free(single) end)

    local color = rpc.Buffer(ashet.Color)
    rpc.memset(color, { hue = 4, value = 5, saturation = 3 })
    color.value = 2
    assert(color.hue == 4 and color.value == 2 and color.saturation == 3)

    local bytes = rpc.Buffer(rpc.u8, 5)
    rpc.memset(bytes, { 11, 22, 33, 44, 55 })
    rpc.memset(rpc.slice(bytes, 2, 4), "S\0S")
    assert(bytes[1] == 11 and bytes[2] == 83 and bytes[3] == 0 and bytes[5] == 55)
    fails_with("BufferOutOfBounds", function() rpc.read(bytes, 6) end)
    fails_with("BufferOutOfBounds", function() rpc.write(rpc.slice(bytes, 1, 2), "123") end)
    rpc.write(rpc.slice(bytes, 2, 4), "SYS")
    assert(ashet.fs.find_filesystem(rpc.slice(bytes, 2, 4)) == ashet.fs.find_filesystem("SYS"))
    fails_with("WrongBufferType", function() ashet.fs.find_filesystem(rpc.Buffer(rpc.i8, 3)) end)

    local ids = rpc.Buffer(ashet.video.VideoOutputID, 1)
    ids[1] = enum.from_value(ashet.video.VideoOutputID, 255)
    assert(ashet.video.enumerate(ids) == 1)
    assert(ids[1] == ashet.video.VideoOutputID.primary)

    local notify = enum.from_value(ashet.gui.WidgetNotifyID, 0)
    local params = rpc.Buffer(rpc.usize, 5)
    fails_with("WrongBufferLength", function() ashet.gui.notify_owner(1, notify, params) end)
    fails_with("WrongBufferType", function() ashet.gui.notify_owner(1, notify, rpc.Buffer(rpc.i32, 4)) end)
    fails_with("InvalidHandle", function() ashet.gui.notify_owner(1, notify, rpc.slice(params, 2, 5)) end)
    fails_with("WrongBufferShape", function() ashet.gui.create_widget(1, rpc.Buffer(ashet.UUID, 1)) end)
    fails_with("InvalidHandle", function() ashet.gui.create_widget(1, rpc.Buffer(ashet.UUID)) end)

    local pattern = string.rep("AB\0Z", 18 * 1024)
    local large = rpc.Buffer(rpc.u8, #pattern)
    rpc.memset(large, pattern)
    assert(rpc.read(large, #pattern) == pattern)
end

local function check_buffer_arcs()
    local serial = ashet.io.serial
    local port = serial.open(enum.from_value(serial.SerialPortID, 0))
    local buffer = rpc.Buffer(rpc.u8, 8)
    local pending = serial.Read.schedule(port, rpc.slice(buffer, 2, 7))
    fails_with("BufferInUse", function() rpc.free(buffer) end)
    assert(pending.cancel())
    rpc.free(buffer)

    local dropped = serial.Read.schedule(port, rpc.Buffer(rpc.u8, 16))
    collectgarbage("collect")
    assert(dropped.cancel())
    local bytes = rpc.Buffer(rpc.u8, 4)
    rpc.memset(bytes, "A\0BC")
    local done = serial.Write.schedule(port, bytes)
    assert(done.await() == 4)
    rpc.free(bytes)
end

check_rpc("hello from Lua")
check_rpc("42")
check_arguments()
check_buffers()
check_buffer_arcs()
