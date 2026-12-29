# tests/test_cli.nu
# CLI tests for bin/ygg.nu thin routing, src/cli/* handlers, and apply --timing / YGG_TIMING=1

use std/assert
use helpers.nu [with-temp-ygg]

const YGG_CLI_BIN = (path self "../bin/ygg.nu")

def setup-demo-module [home: string]: nothing -> record<sb: string, dest: string, host_os: string> {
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
    let host_os = if ($nu.os-info.family == "windows") { "windows" } else { "cachyos" }
    { sb: $sb, dest: ($sb | path join ".config" "hello.conf"), host_os: $host_os }
}

export def test_cli_apply_dry_run_timing_flag [] {
    with-temp-ygg { |home|
        let { sb: $sb, dest: $dest, host_os: $host_os } = (setup-demo-module $home)
        let res = (with-env {
            YGG_HOME: $home,
            YGG_SANDBOX: $sb,
            YGG_HOST_OS_OVERRIDE: $host_os,
            YGG_MOCK_PKG_LOG: ($home | path join "pkg.log"),
            YGG_TIMING: ""
        } {
            ^nu $YGG_CLI_BIN apply --dry-run --timing --sandbox $sb | complete
        })
        assert equal $res.exit_code 0 $"expected exit 0, got ($res.exit_code): ($res.stderr)"
        assert ($res.stderr | str contains "[timing]") $"expected [timing] in stderr, got: ($res.stderr)"
        for phase in ["plan=", "preflight=", "packages=", "links=", "env=", "setup=", "services=", "containers=", "finalize=", "total="] {
            assert ($res.stderr | str contains $phase) $"expected ($phase) in stderr, got: ($res.stderr)"
        }
        assert (not ($res.stdout | str contains "[timing]")) $"stdout must not contain [timing], got: ($res.stdout)"
        assert equal ($dest | path type) null "dry-run --timing must not create target file"
        assert equal ($home | path join ".state" | path type) null "dry-run --timing must not create .state dir"
    }
}

export def test_cli_apply_dry_run_timing_env [] {
    with-temp-ygg { |home|
        let { sb: $sb, dest: $dest, host_os: $host_os } = (setup-demo-module $home)
        let res = (with-env {
            YGG_HOME: $home,
            YGG_SANDBOX: $sb,
            YGG_HOST_OS_OVERRIDE: $host_os,
            YGG_MOCK_PKG_LOG: ($home | path join "pkg.log"),
            YGG_TIMING: "1"
        } {
            ^nu $YGG_CLI_BIN apply --dry-run --sandbox $sb | complete
        })
        assert equal $res.exit_code 0 $"expected exit 0, got ($res.exit_code): ($res.stderr)"
        assert ($res.stderr | str contains "[timing]") $"expected [timing] in stderr with YGG_TIMING=1, got: ($res.stderr)"
        assert ($res.stderr | str contains "plan=") $"expected plan= in stderr, got: ($res.stderr)"
        assert ($res.stderr | str contains "preflight=") $"expected preflight= in stderr, got: ($res.stderr)"
        assert (not ($res.stdout | str contains "[timing]")) $"stdout must not contain [timing], got: ($res.stdout)"
        assert equal ($dest | path type) null "dry-run with YGG_TIMING=1 must not create target file"
    }
}

export def test_cli_apply_dry_run_no_timing_by_default [] {
    with-temp-ygg { |home|
        let { sb: $sb, dest: $dest, host_os: $host_os } = (setup-demo-module $home)
        let res = (with-env {
            YGG_HOME: $home,
            YGG_SANDBOX: $sb,
            YGG_HOST_OS_OVERRIDE: $host_os,
            YGG_MOCK_PKG_LOG: ($home | path join "pkg.log"),
            YGG_TIMING: ""
        } {
            ^nu $YGG_CLI_BIN apply --dry-run --sandbox $sb | complete
        })
        assert equal $res.exit_code 0 $"expected exit 0, got ($res.exit_code): ($res.stderr)"
        assert (not ($res.stderr | str contains "[timing]")) $"stderr must not contain [timing] by default, got: ($res.stderr)"
        assert (not ($res.stderr | str contains "plan=")) $"stderr must not contain plan= by default, got: ($res.stderr)"
        assert (not ($res.stdout | str contains "[timing]")) $"stdout must not contain [timing], got: ($res.stdout)"
        assert equal ($dest | path type) null "dry-run must not create target file"
    }
}

export def test_cli_version_and_completions_include_timing [] {
    let ver = (^nu $YGG_CLI_BIN --version | complete)
    assert equal $ver.exit_code 0 $"--version failed: ($ver.stderr)"
    assert ($ver.stdout | str contains "ygg 0.4.0") $"expected ygg 0.4.0, got: ($ver.stdout)"

    let comp = (^nu $YGG_CLI_BIN completions nu | complete)
    assert equal $comp.exit_code 0 $"completions nu failed: ($comp.stderr)"
    assert ($comp.stdout | str contains "--timing") "generated nu completions should include --timing"
}
