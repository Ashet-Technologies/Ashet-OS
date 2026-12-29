-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local assert_syscall_error = require("support.assert-syscall-error")

local function check_file_reads()
    local fs = ashet.fs
    local directory = fs.OpenDrive(ashet.FileSystemId.system, "system/fonts")
    local access = ashet.FileAccess.read_only
    local mode = ashet.FileMode.open_existing
    assert_syscall_error("fs.OpenFile", "FileNotFound", fs.OpenFile, directory, "missing-test-file", access, mode)

    local file = fs.OpenFile(directory, "mono-6.font", access, mode)
    local info = fs.StatFile(file)
    local offset = info.size - 13
    assert(offset > 0 and not info.attributes.directory, "expected a regular file with at least 14 bytes")

    local full = rpc.Buffer(rpc.u8, info.size)
    assert(fs.Read(file, 0, full) == info.size, "full read did not return the stat size")
    local contents = rpc.read(full, info.size)
    rpc.free(full)

    local guard = ("\165"):rep(32)
    local tail = rpc.Buffer(rpc.u8, #guard)
    rpc.write(tail, guard)
    local count = fs.Read(file, offset, tail)
    assert(count == 13, "read crossing EOF returned the wrong byte count")
    assert(rpc.read(tail, #guard) == contents:sub(offset + 1) .. guard:sub(count + 1),
        "offset read returned the wrong bytes or modified the buffer past EOF")

    rpc.write(tail, guard)
    assert(fs.Read(file, info.size, tail) == 0, "read at EOF returned bytes")
    assert(rpc.read(tail, #guard) == guard, "read at EOF modified the buffer")

    fs.CloseFile(file)
    assert_syscall_error("fs.Read", "InvalidHandle", fs.Read, file, 0, tail)
    rpc.free(tail)
    fs.CloseDir(directory)
end

check_file_reads()
