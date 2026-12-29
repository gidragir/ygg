# tests/test_apply.nu
# In-process unit tests for src/apply.nu (extracted from bin/ygg.nu)

use std/assert
use ../src/apply.nu *
use ../src/state.nu [ensure-ygg-dirs]
use helpers.nu [with-temp-ygg]

export def test_assert_pkg_flags_rejects_conflict [] {
    assert-pkg-flags "" false
    assert-pkg-flags "pacman" false
    assert-pkg-flags "" true
    let failed = (try { assert-pkg-flags "pacman" true; false } catch { true })
    assert $failed "expected error when both --pkg and --skip-packages are set"
}

export def test_format_apply_failures_collects_all_phases [] {
    assert equal (format-apply-failures [] [] []) []
    let errs = (format-apply-failures
        ["foo"]
        [{ mgr: "pacman", pkg: "bat", reason: "exit", exit_code: 1, tail: "line1\nmissing pkg" }]
        [{ dest: "a.conf" }]
        [{ manager: "systemd-user", action: "restart", service: "bar", stderr: "boom" }]
        [{ module: "web", action: "up", project: "p", stderr: "down" }])
    assert equal ($errs | length) 5
    assert ($errs.0 | str contains "foo")
    assert ($errs.1 | str contains "pacman: bat")
    assert ($errs.1 | str contains "missing pkg")
    assert ($errs.2 | str contains "a.conf")
    assert ($errs.3 | str contains "systemd-user: restart bar")
    assert ($errs.4 | str contains "web: up p")
    let private = (format-apply-failures [] [] [] [] [] [{ dest: "p.conf" }])
    assert equal $private ["1 file(s) failed: p.conf"]
}

export def test_apply_plan_in_process_dry_run_and_apply [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let mod_dir = ($home | path join "modules" "demo")
        mkdir $mod_dir $sb
        'name = "demo"
os = ["linux", "windows", "macos", "cachyos"]
[links]
"hello.conf" = "~/.config/hello.conf"
' | save -f ($mod_dir | path join "ygg.toml")
        "hello = 1\n" | save -f ($mod_dir | path join "hello.conf")
        "[[modules]]\nname = \"demo\"\n" | save -f ($home | path join "host.toml")

        let dest = ($sb | path join ".config" "hello.conf")
        let host_os_ovr = if ($nu.os-info.family == "windows") { "windows" } else { "cachyos" }
        with-env { YGG_HOME: $home, YGG_SANDBOX: $sb, YGG_HOST_OS_OVERRIDE: $host_os_ovr, YGG_MOCK_PKG_LOG: ($home | path join "pkg.log") } {
            apply-plan --dry-run --sandbox $sb
            assert equal ($dest | path type) null "dry-run must not create link"

            apply-plan --sandbox $sb
            assert ($dest | path exists) "apply-plan must deploy link"
            assert equal ($home | path join ".state" "host.lock" | path type) null "host.lock must be cleaned up"
            assert equal ($home | path join ".state" "journal.json" | path type) null "journal must be cleaned up"

            # Re-run is idempotent
            apply-plan --sandbox $sb
            assert ($dest | path exists)
        }
    }
}

export def test_apply_plan_accepts_timing_flag [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let mod_dir = ($home | path join "modules" "demo")
        mkdir $mod_dir $sb
        'name = "demo"
os = ["linux", "windows", "macos", "cachyos"]
[links]
"hello.conf" = "~/.config/hello.conf"
' | save -f ($mod_dir | path join "ygg.toml")
        "hello = 1\n" | save -f ($mod_dir | path join "hello.conf")
        "[[modules]]\nname = \"demo\"\n" | save -f ($home | path join "host.toml")

        let dest = ($sb | path join ".config" "hello.conf")
        let host_os_ovr = if ($nu.os-info.family == "windows") { "windows" } else { "cachyos" }
        with-env { YGG_HOME: $home, YGG_SANDBOX: $sb, YGG_HOST_OS_OVERRIDE: $host_os_ovr, YGG_MOCK_PKG_LOG: ($home | path join "pkg.log") } {
            apply-plan --dry-run --timing --sandbox $sb
            assert equal ($dest | path type) null "dry-run --timing must not create link"
            assert equal ($home | path join ".state" | path type) null "dry-run --timing must not create .state"
        }
    }
}
