# tests/test_types.nu
use std/assert
use ../src/types.nu *

def sample-host-os []: nothing -> HostOs {
    { os: "linux", distro: "arch", auto_scopes: ["unix", "linux", "arch"] }
}

export def test_types_constants [] {
    assert equal $YGG_MIN_NU "0.118.0"
    assert equal $YGG_MIN_NU_MINOR 118
    assert equal $STATE_SCHEMA_VERSION 1
}

export def test_types_src_dir [] {
    assert equal ($YGG_SRC_DIR | path type) "dir"
    assert equal (($YGG_SRC_DIR | path join "types.nu") | path type) "file"
    assert equal (($YGG_SRC_DIR | path join "mod.nu") | path type) "file"
}

export def test_types_apply_steps [] {
    assert equal $APPLY_STEPS [
        "prune_packages"
        "packages"
        "templates"
        "links"
        "env"
        "secret_files"
        "setup"
        "services"
        "containers"
        "finalize"
    ]
    assert equal ($APPLY_STEPS | length) 10
}

export def test_types_host_os_runtime_check [] {
    let info: HostOs = (sample-host-os)
    assert equal $info.os "linux"
    assert equal $info.distro "arch"
    assert equal $info.auto_scopes ["unix", "linux", "arch"]
}

export def test_types_mod_reexport [] {
    use ../src/mod.nu [YGG_SRC_DIR, YGG_MIN_NU]
    assert equal $YGG_MIN_NU "0.118.0"
    assert equal ($YGG_SRC_DIR | path type) "dir"
    assert equal (($YGG_SRC_DIR | path join "types.nu") | path type) "file"
}
