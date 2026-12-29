-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local assert_syscall_error = require("support.assert-syscall-error")

local function check_resource_lifetime()
    local resources = ashet.resources
    local kinds = ashet.SystemResource.Type
    local memory = ashet.shm.create(4)
    local framebuffer = ashet.draw.create_memory_framebuffer { width = 8, height = 8 }

    assert(resources.get_type(memory) == kinds.shared_memory, "incorrect shared-memory resource type")
    assert(resources.get_type(framebuffer) == kinds.framebuffer, "incorrect framebuffer resource type")
    assert(resources.get_owners(memory, nil) == 1, "new resource should have one owner")

    resources.release(memory)
    assert_syscall_error("resources.get_type", "InvalidHandle", resources.get_type, memory)
    assert(resources.get_type(framebuffer) == kinds.framebuffer, "releasing one resource invalidated another")

    resources.destroy(framebuffer)
    assert_syscall_error("resources.get_type", "InvalidHandle", resources.get_type, framebuffer)
end

check_resource_lifetime()
