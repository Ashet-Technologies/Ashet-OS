-- This file was generated with AI

test.wait "remote-rpc listening on COM2"

local volume_names = {
    ["arm-ashet-vhc"] = "VIRTIO0",
    ["arm-qemu-virt"] = "PF0",
    ["rv32-qemu-virt"] = "PF0",
    ["x86-hosted-linux"] = "HDI",
    ["x86-hosted-windows"] = "HDI",
    ["x86-pc-generic"] = "AT0.2",
}

local function check_filesystem_lookup()
    local find = ashet.fs.find_filesystem
    local ids = ashet.FileSystemId
    assert(find("SYS") == ids.system, "SYS did not resolve to the boot filesystem")
    assert(find("sYs") == ids.system, "SYS lookup is not case insensitive")
    assert(find("") == ids.invalid, "empty filesystem name unexpectedly resolved")
    assert(find("NOFS999") == ids.invalid, "unknown filesystem name unexpectedly resolved")

    local name = volume_names[rpc.target]
    if name then
        local volume = find(name)
        assert(volume ~= ids.invalid, ("%s volume %s was not found"):format(rpc.target, name))
        assert(find(name:lower()) == volume, ("volume %s lookup is not case insensitive"):format(name))
    end
end

check_filesystem_lookup()
