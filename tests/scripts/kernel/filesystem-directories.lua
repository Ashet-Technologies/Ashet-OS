-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local assert_syscall_error = require("support.assert-syscall-error")

local fs = ashet.fs

local function collect_entries(directory)
    local entries = {}
    while true do
        local eof, info = fs.EnumerateDir(directory)
        if eof then
            return entries
        end

        local name = info.name:match("^[^\0]+")
        assert(name, "directory enumeration returned an empty name")
        assert(entries[name] == nil, "duplicate directory entry " .. name)
        entries[name] = info
    end
end

local function check_directory_iteration()
    local system = fs.OpenDrive(ashet.FileSystemId.system, "system")
    assert_syscall_error("fs.OpenDir", "InvalidPath", fs.OpenDir, system, "/fonts")
    assert_syscall_error("fs.OpenDir", "FileNotFound", fs.OpenDir, system, "missing-test-directory")

    local fonts = fs.OpenDir(system, "fonts")
    local first = collect_entries(fonts)
    local font = first["mono-6.font"]
    assert(font and not font.attributes.directory and font.size > 0, "expected a regular mono-6 font file")
    assert(fs.EnumerateDir(fonts), "enumeration did not stay at EOF")

    fs.ResetDirEnumeration(fonts)
    local second = collect_entries(fonts)
    for name, info in pairs(first) do
        local reset_info = second[name]
        assert(reset_info and reset_info.size == info.size and
            reset_info.attributes.directory == info.attributes.directory,
            "directory reset changed the entry for " .. name)
    end
    for name in pairs(second) do
        assert(first[name], "directory reset introduced an entry for " .. name)
    end

    fs.CloseDir(fonts)
    assert_syscall_error("fs.CloseDir", "InvalidHandle", fs.CloseDir, fonts)
    fs.CloseDir(system)
end

check_directory_iteration()
