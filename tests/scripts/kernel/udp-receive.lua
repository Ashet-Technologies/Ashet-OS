-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local assert_syscall_error = require("support.assert-syscall-error")

local function check_udp_receive_queue()
    local udp = ashet.network.udp
    local socket = udp.create_socket()
    local first = rpc.Buffer(rpc.u8, 32)
    local second = rpc.Buffer(rpc.u8, 32)

    local pending = udp.ReceiveFrom.schedule(socket, first)
    assert_syscall_error("network.udp.ReceiveFrom", "InProgress", udp.ReceiveFrom, socket, second)
    assert(pending.cancel(), "pending UDP receive could not be cancelled")

    local next_receive = udp.ReceiveFrom.schedule(socket, second)
    assert_syscall_error("network.udp.ReceiveFrom", "InProgress", udp.ReceiveFrom, socket, first)
    assert(next_receive.cancel(), "UDP socket did not accept a new receive after cancellation")

    rpc.free(second)
    rpc.free(first)
    ashet.resources.release(socket)
end

check_udp_receive_queue()
