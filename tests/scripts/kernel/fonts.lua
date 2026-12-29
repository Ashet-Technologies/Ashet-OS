-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local assert_syscall_error = require("support.assert-syscall-error")

local function check_system_font()
    local draw = ashet.draw
    assert_syscall_error("draw.get_system_font", "FileNotFound", draw.get_system_font, "missing-test-font")
    assert_syscall_error("draw.create_font", "InvalidData", draw.create_font, "invalid font bytes")

    local font = draw.get_system_font("mono-6")
    assert(draw.is_system_font(font), "loaded system font was not marked as a system font")
    local short = draw.measure_text_size(font, "A")
    local long = draw.measure_text_size(font, "AAAA")
    local multiline = draw.measure_text_size(font, "A\nAAAA")
    assert(short.width > 0 and short.height > 0, "single glyph has an empty size")
    assert(long.width == 4 * short.width and long.height == short.height,
        "monospace text did not have a constant advance")
    assert(multiline.width == long.width and multiline.height == 2 * short.height,
        "multiline size did not use the longest line and the total line height")

    ashet.resources.release(font)
    assert_syscall_error("draw.measure_text_size", "InvalidHandle", draw.measure_text_size, font, "A")
end

check_system_font()
