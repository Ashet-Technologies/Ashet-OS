local desktop_apps_dir = ashet.fs.OpenDrive(
    ashet.FileSystemId.system,
    "apps/desktop"
)

local desktop_process = ashet.process.Spawn {
    dir = desktop_apps_dir,
    path = "classic.ashex",
    argv = {},
}
