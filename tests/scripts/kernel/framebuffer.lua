-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local assert_syscall_error = require("support.assert-syscall-error")

local function check_memory_framebuffer()
    local draw = ashet.draw
    local width, height = 13, 5
    local framebuffer = draw.create_memory_framebuffer { width = width, height = height }
    assert(draw.get_framebuffer_type(framebuffer) == ashet.FramebufferType.memory, "expected a memory framebuffer")

    local size = draw.get_framebuffer_size(framebuffer)
    assert(size.width == width and size.height == height, "framebuffer size differs from the requested size")
    local memory = draw.get_framebuffer_memory(framebuffer)
    assert(memory.width == width and memory.height == height and memory.stride >= width and memory.base > 0,
        "framebuffer memory descriptor has invalid dimensions, stride, or address")

    local color_size = rpc.sizeOf(ashet.Color)
    local top = ("\17"):rep(width * color_size)
    local bottom = ("\34"):rep(width * color_size)
    local bottom_address = memory.base + (height - 1) * memory.stride * color_size
    rpc.write(memory.base, top)
    rpc.write(bottom_address, bottom)
    assert(rpc.read(memory.base, #top) == top, "bottom scanline overwrote the first scanline")
    assert(rpc.read(bottom_address, #bottom) == bottom, "bottom scanline cannot be read back")

    ashet.resources.release(framebuffer)
    assert_syscall_error("draw.get_framebuffer_memory", "InvalidHandle", draw.get_framebuffer_memory, framebuffer)
end

check_memory_framebuffer()
