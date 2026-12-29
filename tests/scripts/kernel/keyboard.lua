-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local assert_syscall_error = require("support.assert-syscall-error")

local pending

local function start_keyboard_read()
    pending = ashet.input.GetEvent.schedule()
    assert_syscall_error("input.GetEvent", "InProgress", ashet.input.GetEvent)
end

local function check_keyboard_events()
    local event = rpc.Buffer(ashet.InputEvent)
    local function check(raw, kind, pressed)
        rpc.write(event, raw)
        assert(event.event_type == kind, "unexpected keyboard event type")
        local keyboard = event.keyboard
        assert(keyboard.usage == ashet.KeyUsageCode.f8, "wrong keyboard usage code for F8")
        assert(keyboard.pressed == pressed, "wrong pressed state for F8")
    end

    check(pending.await(), ashet.InputEvent.Type.key_press, true)
    check(ashet.input.GetEvent(), ashet.InputEvent.Type.key_release, false)
    rpc.free(event)
end

start_keyboard_read()
test.input.type(ashet.KeyUsageCode.f8)
check_keyboard_events()
