-- This file was generated with AI

test.wait "userland: init: info: remote-rpc listening on COM2"

local desktop_apps_dir = ashet.fs.OpenDrive(
    ashet.FileSystemId.system,
    "apps/desktop"
)

ashet.process.Spawn {
    dir = desktop_apps_dir,
    path = "classic.ashex",
    argv = {},
}

test.wait "classic desktop ready!"
test.assert.console "classic desktop ready!"
test.barrier()

for _ = 1, 2 do
    test.input.mouse.move(17, -11, "80ms")
    test.input.mouse.left("down")
    test.input.mouse.move(-17, 11, "80ms")
    test.input.mouse.lmb("up")
end

test.input.mouse.scroll(1)
test.input.mouse.scroll(1, -1)

test.keymap "de"
test.input.type("Hello, World", ashet.KeyUsageCode.enter)

test.wait "100ms"
test.screen.capture "desktop.abm"
