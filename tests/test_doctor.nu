# tests/test_doctor.nu
# Tests for `ygg doctor` (src/doctor.nu, RFC-017): one scenario per check, read-only guarantee,
# CLI exit codes and JSON output, core purity.

use std/assert
use ../src/state.nu *
use ../src/manifest.nu *
use ../src/link.nu *
use ../src/doctor.nu *
use ../src/change_plan.nu [build-change-plan, preflight-change-plan, write-artifacts]
use ../src/private.nu [apply-private-files]
use ../src/git.nu [copy-sync-status, modules-status]
use helpers.nu [with-temp-ygg, test-link-dir, test-dangling-link, write-mock-cli, prepend-path-env, run-ygg]

# Module source directory outside YGG_HOME, linked into modules/<name>
def make-module [home: string, name: string, toml: string]: nothing -> string {
    let src = ($home | path dirname | path join ("src-" + $name))
    mkdir $src
    $toml | save -f ($src | path join "ygg.toml")
    mkdir ($home | path join "modules")
    test-link-dir $src ($home | path join "modules" $name)
    $src
}

def write-host [home: string, mods: list<string>] {
    $mods | each { |m| "[[modules]]\nname = \"" + $m + "\"\n" } | str join "\n" | save -f ($home | path join "host.toml")
}

def apply-all [home: string] {
    ensure-ygg-dirs $home
    let plan = (resolve-effective-plan $home)
    apply-links $home $plan --sandbox $env.YGG_SANDBOX | ignore
}

def rows-of [report: table, check: string]: nothing -> table {
    $report | where { |r| $r.check == $check }
}

# Recursive snapshot (type, mode, content hash, link target) of a whole directory tree
def snapshot-tree [root: string]: nothing -> list<string> {
    if not ($root | path exists) {
        return []
    }
    mut out = []
    for it in (ls -la $root | sort-by name) {
        let rel = ($it.name | path relative-to $root)
        if ($it.type == "symlink") {
            $out = ($out | append $"L ($rel) -> ($it.target)")
        } else if ($it.type == "dir") {
            $out = ($out | append $"D ($rel) ($it.mode? | default '')")
            $out = ($out | append (snapshot-tree $it.name | each { |l| $l | str replace --regex '^(\w) ' ('$1 ' + $rel + '/') }))
        } else {
            $out = ($out | append $"F ($rel) ($it.mode? | default '') (open --raw $it.name | hash sha256)")
        }
    }
    $out
}

const LINKS_TOML = 'name = "m"
os = ["linux", "windows", "macos"]
[links]
"a.conf" = "~/.config/a.conf"
"b.conf" = "~/.config/b.conf"
"c.conf" = "~/.config/c.conf"
'

def setup-links-module [home: string]: nothing -> string {
    let src = (make-module $home "m" $LINKS_TOML)
    for f in ["a.conf", "b.conf", "c.conf", "d.conf"] {
        $"($f)\n" | save -f ($src | path join $f)
    }
    write-host $home ["m"]
    apply-all $home
    $src
}

export def test_doctor_link_and_link_pending [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let src = (setup-links-module $home)
            let cfg = ($sb | path join ".config")
            assert equal (rows-of (run-doctor $home --sandbox $sb) "link" | length) 0

            if $nu.os-info.family != "windows" {
                # Broken managed link (points to a missing path) and a real file in place of a link
                rm ($cfg | path join "a.conf")
                test-dangling-link ($home | path join "nowhere") ($cfg | path join "a.conf")
                rm ($cfg | path join "b.conf")
                "host\n" | save -f ($cfg | path join "b.conf")
                # A link added to the manifest but not applied yet
                ($LINKS_TOML + "\"d.conf\" = \"~/.config/d.conf\"\n") | save -f ($src | path join "ygg.toml")

                let rep = (run-doctor $home --sandbox $sb)
                let link_rows = (rows-of $rep "link")
                assert equal ($link_rows | length) 2
                assert ($link_rows | all { |r| $r.severity == "error" })
                assert equal ($link_rows | get target | sort) [($cfg | path join "a.conf"), ($cfg | path join "b.conf")]
                assert ($link_rows | all { |r| ($r.fix | str contains "ygg apply") })

                let pending = (rows-of $rep "link_pending")
                assert equal ($pending | length) 1
                assert equal ($pending | first | get severity) "warn"
                assert equal ($pending | first | get target) ($cfg | path join "d.conf")
                # The healthy link is not reported anywhere
                assert (not ($rep | any { |r| $r.target == ($cfg | path join "c.conf") }))
                # The dangling managed link is a `link` error, not an orphan
                assert equal (rows-of $rep "orphan_link" | length) 0
            }
        }
    }
}

export def test_doctor_orphan_link_and_state_orphan [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            setup-links-module $home | ignore
            let cfg = ($sb | path join ".config")
            mkdir ($sb | path join ".local" "bin")
            test-dangling-link ($home | path join "gone-1") ($cfg | path join "stale.conf")
            test-dangling-link ($home | path join "gone-2") ($sb | path join ".local" "bin" "old-tool")
            test-dangling-link ($home | path join "gone-3") ($sb | path join ".stale-rc")
            # A valid unmanaged symlink/junction is not an orphan
            mkdir ($cfg | path join "real-dir")
            test-link-dir ($cfg | path join "real-dir") ($cfg | path join "alias-dir")
            # Depth 1 only: a dangling link two levels below ~/.config is not scanned
            mkdir ($cfg | path join "deep" "er")
            test-dangling-link ($home | path join "gone-4") ($cfg | path join "deep" "er" "x")

            # State records of a module that is not in host.toml
            mut st = (load-state $home)
            let ghost_dest = ($cfg | path join "ghost.conf")
            $st.links = ($st.links | upsert $ghost_dest { module: "ghost", src: "/x", type: "symlink", cmd_shim: "" })
            let ghost_copy = ($cfg | path join "ghost.json")
            $st.copies = ($st.copies | upsert $ghost_copy { module: "ghost", src: "/y", dest: $ghost_copy, last_synced_hash: "" })
            save-state $home $st

            let rep = (run-doctor $home --sandbox $sb)
            let orphans = (rows-of $rep "orphan_link")
            assert equal ($orphans | get target | each { |p| normalize-case $p } | sort) ([
                ($cfg | path join "stale.conf"),
                ($sb | path join ".local" "bin" "old-tool"),
                ($sb | path join ".stale-rc")
            ] | each { |p| normalize-case $p } | sort)
            assert ($orphans | all { |r| $r.severity == "warn" })

            let st_orphans = (rows-of $rep "state_orphan")
            assert equal ($st_orphans | get target | sort) ([$ghost_dest, $ghost_copy] | sort)
            assert ($st_orphans | all { |r| ($r.severity == "warn") and ($r.detail | str contains "ghost") })
        }
    }
}

export def test_doctor_sync_conflict_and_pending_save [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let src = (make-module $home "m" 'name = "m"
os = ["linux", "windows", "macos"]
[save]
"s1.json" = "~/.config/s1.json"
"s2.json" = "~/.config/s2.json"
"s3.json" = "~/.config/s3.json"
')
            for f in ["s1.json", "s2.json", "s3.json"] {
                "{}\n" | save -f ($src | path join $f)
            }
            write-host $home ["m"]
            apply-all $home
            let cfg = ($sb | path join ".config")
            assert equal (rows-of (run-doctor $home --sandbox $sb) "sync" | length) 0

            '{"host": 1}' | save -f ($cfg | path join "s1.json")
            '{"host": 2}' | save -f ($cfg | path join "s2.json")
            '{"mod": 2}' | save -f ($src | path join "s2.json")

            let sync = (rows-of (run-doctor $home --sandbox $sb) "sync")
            assert equal ($sync | length) 2
            assert ($sync | all { |r| $r.severity == "warn" })
            let s1 = ($sync | where target == ($cfg | path join "s1.json") | first)
            assert ($s1.detail | str contains "pending_save")
            assert ($s1.fix | str contains "ygg save")
            let s2 = ($sync | where target == ($cfg | path join "s2.json") | first)
            assert ($s2.detail | str contains "conflict")
        }
    }
}

export def test_doctor_perm_on_private_files [] {
    if $nu.os-info.family == "windows" { return }
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            make-module $home "m" 'name = "m"
os = ["linux", "windows", "macos"]
[doctor]
private_files = ["~/.config/keys/key.txt"]
' | ignore
            write-host $home ["m"]
            ensure-ygg-dirs $home
            let secrets = ($home | path join "secrets.toml")
            let env_file = ($home | path join ".state" "env" "env.nu")
            let conf = ($sb | path join ".config" "environment.d" "99-ygg.conf")
            let key = ($sb | path join ".config" "keys" "key.txt")
            mkdir ($conf | path dirname) ($key | path dirname)
            for f in [$secrets, $env_file, $conf, $key] {
                "x = 1\n" | save -f $f
                ^chmod 0644 $f
            }

            let perm = (rows-of (run-doctor $home --sandbox $sb) "perm")
            assert equal ($perm | get target | sort) ([$secrets, $env_file, $conf, $key] | sort)
            assert ($perm | all { |r| ($r.severity == "error") and ($r.fix | str contains "chmod 600") })

            for f in [$secrets, $env_file, $conf, $key] {
                ^chmod 0600 $f
            }
            assert equal (rows-of (run-doctor $home --sandbox $sb) "perm" | length) 0
            # Group-readable private file is an error as well
            ^chmod 0640 $key
            assert equal (rows-of (run-doctor $home --sandbox $sb) "perm" | get target) [$key]
        }
    }
}

export def test_doctor_tool_missing_package_manager [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        make-module $home "m" 'name = "m"
os = ["linux", "windows", "macos"]
[packages]
cargo = ["ripgrep"]
' | ignore
        write-host $home ["m"]
        let log = ($home | path join "pkg.log")
        with-env { YGG_HOST_OS_OVERRIDE: "cachyos", YGG_MOCK_PKG_LOG: $log, YGG_MOCK_PKG_MISSING: "cargo" } {
            let tool = (rows-of (run-doctor $home --sandbox $sb) "tool")
            assert equal ($tool | length) 1
            assert equal ($tool | first | get severity) "error"
            assert equal ($tool | first | get target) "cargo"
        }
        with-env { YGG_HOST_OS_OVERRIDE: "cachyos", YGG_MOCK_PKG_LOG: $log, YGG_MOCK_PKG_MISSING: "" } {
            # nu >= 0.118 and git are present on the test host; the manager is available
            assert equal (rows-of (run-doctor $home --sandbox $sb) "tool" | length) 0
        }
        assert (not ($log | path exists))
    }
}

export def test_doctor_collision_and_shadow [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let a = (make-module $home "a" 'name = "a"
os = ["linux", "windows", "macos"]
[links]
"same.conf" = "~/.config/same.conf"
')
            let b = (make-module $home "b" 'name = "b"
os = ["linux", "windows", "macos"]
[links]
"same.conf" = "~/.config/same.conf"
[links.app]
target = "~/.config/app"
mode = "dir"
')
            "a\n" | save -f ($a | path join "same.conf")
            "b\n" | save -f ($b | path join "same.conf")
            mkdir ($b | path join "app")
            "common\n" | save -f ($b | path join "app" "common.txt")
            # Host directory with runtime state that the module does not ship
            let app = ($sb | path join ".config" "app")
            mkdir ($app | path join "sub")
            "host\n" | save -f ($app | path join "common.txt")
            "state\n" | save -f ($app | path join "sub" "runtime.db")
            write-host $home ["a", "b"]
            apply-all $home
            assert (is-link-or-junction $app)

            let rep = (run-doctor $home --sandbox $sb)
            let col = (rows-of $rep "collision")
            assert equal ($col | length) 1
            assert equal ($col | first | get severity) "warn"
            assert equal ($col | first | get target) ($sb | path join ".config" "same.conf")
            assert ($col | first | get detail | str contains "'a'")

            let shadow = (rows-of $rep "shadow")
            assert equal ($shadow | length) 1
            let row = ($shadow | first)
            assert equal $row.severity "warn"
            assert equal $row.target $app
            assert ($row.detail | str contains "sub/runtime.db")
            assert (not ($row.detail | str contains "common.txt"))
            let bkp_root = ($home | path join ".state" "backups")
            assert ($row.fix | str contains $bkp_root)
        }
    }
}

export def test_doctor_secrets_template [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let src = (make-module $home "m" 'name = "m"
os = ["linux", "windows", "macos"]
')
            "[env]\nAPI_KEY = \"\"\nOTHER_TOKEN = \"\"\n" | save -f ($src | path join "secrets.example.toml")
            write-host $home ["m"]
            let secrets = ($home | path join "secrets.toml")
            "[env]\nAPI_KEY = \"value\"\n" | save -f $secrets
            ^chmod 0600 $secrets

            let sec = (rows-of (run-doctor $home --sandbox $sb) "secrets")
            assert equal ($sec | length) 1
            assert equal ($sec | first | get severity) "warn"
            assert ($sec | first | get detail | str contains "OTHER_TOKEN")
            assert (not ($sec | first | get detail | str contains "value"))

            "[env]\nAPI_KEY = \"value\"\nOTHER_TOKEN = \"t\"\n" | save -f $secrets
            assert equal (rows-of (run-doctor $home --sandbox $sb) "secrets" | length) 0
        }
    }
}

export def test_doctor_canonical_warns_and_cli_exits_0 [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            setup-links-module $home | ignore
            assert equal (rows-of (run-doctor $home --sandbox $sb) "canonical" | length) 0
        }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr, YGG_MOCK_NO_CANONICALIZE: "1" } {
            let rep = (run-doctor $home --sandbox $sb)
            let can = (rows-of $rep "canonical")
            assert ($can | all { |r| $r.severity == "warn" })
            assert ($can | any { |r| $r.target == ($home | path join "modules" "m") })
            if $nu.os-info.family != "windows" {
                assert ($can | any { |r| $r.target == ($sb | path join ".config" "a.conf") })
            }
            assert (not ($rep | any { |r| $r.severity == "error" }))

            let res = (^nu $ygg_bin doctor --sandbox $sb | complete)
            assert equal $res.exit_code 2 $res.stderr
            assert ($res.stdout | str contains "canonical")
            assert ($res.stdout | str contains "0 error(s)")
            let js = (^nu $ygg_bin doctor --json --sandbox $sb | complete)
            assert equal $js.exit_code 2 $js.stderr
            let parsed = ($js.stdout | from json)
            assert (($parsed | length) > 0)
            assert equal ($parsed | first | columns | sort) ["check", "detail", "fix", "severity", "target"]
            assert ($parsed | any { |r| $r.check == "canonical" })
        }
    }
}

export def test_doctor_is_read_only_and_cli_exits_1_on_error [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let root = ($home | path dirname)
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        with-env { YGG_HOST_OS_OVERRIDE: "cachyos" } {
            setup-links-module $home | ignore
            let cfg = ($sb | path join ".config")
            rm ($cfg | path join "a.conf")
            test-dangling-link ($home | path join "nowhere") ($cfg | path join "a.conf")
            test-dangling-link ($home | path join "gone") ($cfg | path join "stale.conf")
            "[env]\nK = \"v\"\n" | save -f ($home | path join "secrets.toml")
            if $nu.os-info.family != "windows" {
                ^chmod 0644 ($home | path join "secrets.toml")
            }

            let before = (snapshot-tree $root)
            let state_before = (open --raw ($home | path join ".state" "state.json"))
            let rep = (run-doctor $home --sandbox $sb)
            assert ($rep | any { |r| $r.severity == "error" })
            let res = (^nu $ygg_bin doctor --sandbox $sb | complete)
            assert equal $res.exit_code 2
            assert ($res.stdout | str contains "error(s)")
            let js = (^nu $ygg_bin doctor --json --sandbox $sb | complete)
            assert equal $js.exit_code 2
            let parsed = ($js.stdout | from json)
            assert ($parsed | any { |r| ($r.check == "link") and ($r.severity == "error") })
            if $nu.os-info.family != "windows" {
                assert ($parsed | any { |r| ($r.check == "perm") and ($r.severity == "error") })
            }
            assert equal (snapshot-tree $root) $before
            assert equal (open --raw ($home | path join ".state" "state.json")) $state_before
        }
    }
}

export def test_doctor_does_not_create_ygg_dirs [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let fresh = ($home | path join "fresh-home")
        mkdir $fresh
        let before = (snapshot-tree ($home | path dirname))
        with-env {
            YGG_HOME: $fresh,
            HOME: $sb,
            GIT_CONFIG_COUNT: "2",
            GIT_CONFIG_KEY_0: "user.name",
            GIT_CONFIG_VALUE_0: "Test",
            GIT_CONFIG_KEY_1: "user.email",
            GIT_CONFIG_VALUE_1: "test@example.com"
        } {
            assert equal (run-doctor $fresh --sandbox $sb | where severity == "error" | length) 0
            let res = (^nu $ygg_bin doctor --json --sandbox $sb | complete)
            assert equal $res.exit_code 0 $res.stderr
            assert equal ($res.stdout | from json | length) 0
        }
        assert equal (snapshot-tree ($home | path dirname)) $before
        assert (not ($fresh | path join ".state" | path exists))
        assert (not ($fresh | path join "modules" | path exists))
    }
}

export def test_doctor_core_has_no_user_specific_names [] {
    let doctor_files = (
        [($env.FILE_PWD | path join "../src/doctor.nu" | path expand)]
        | append (ls ($env.FILE_PWD | path join "../src/doctor" | path expand) | where type == "file" | get name)
    )
    for f in $doctor_files {
        let text = (open --raw $f | str lowercase)
        for word in ["chezmoi", "omni-dotfiles", "ai-dotfiles", "win-dotfiles", "hermes"] {
            assert (not ($text | str contains $word)) $"($f) must not mention '($word)'"
        }
    }
}

export def test_doctor_dual_import_facade [] {
    let src_dir = ($env.FILE_PWD | path join ".." "src" | path expand)
    let r1 = (^($nu.current-exe) -I $src_dir -c "use doctor.nu [nu-version-ok, ack-shadow, doctor-fix, run-doctor, check-perms, secrets-status, is-windows-acl-insecure, select-powershell, read-windows-acl]; nu-version-ok '0.118.0'" | complete)
    assert equal $r1.exit_code 0 $"use doctor.nu failed: ($r1.stderr)"
    assert equal ($r1.stdout | str trim) "true"

    let r2 = (^($nu.current-exe) -I $src_dir -c "use doctor [nu-version-ok, ack-shadow, doctor-fix, run-doctor, check-perms, secrets-status, is-windows-acl-insecure, select-powershell, read-windows-acl]; nu-version-ok '0.117.9'" | complete)
    assert equal $r2.exit_code 0 $"use doctor failed: ($r2.stderr)"
    assert equal ($r2.stdout | str trim) "false"
}

export def test_journal_transaction_lifecycle_and_doctor_detection [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        ensure-ygg-dirs $home
        write-host $home []
        assert equal (rows-of (run-doctor $home --sandbox $sb) "journal_interrupted" | length) 0
        assert equal (rows-of (run-doctor $home --sandbox $sb) "journal_failed" | length) 0

        # Active transaction produces no doctor findings
        begin-journal-transaction $home { modules: ["m1"] }
        record-journal-step $home "links" "IN_PROGRESS"
        let active_st = (check-pending-journal $home)
        assert equal $active_st.state "active"
        assert equal (rows-of (run-doctor $home --sandbox $sb) "journal_interrupted" | length) 0
        assert equal (rows-of (run-doctor $home --sandbox $sb) "journal_failed" | length) 0

        # Interrupted transaction (dead pid) produces error finding
        let jfile = ($home | path join ".state" "journal.json")
        open $jfile | upsert pid 2147483646 | to json | save -f $jfile
        let int_st = (check-pending-journal $home)
        assert equal $int_st.state "interrupted"
        let rep_int = (run-doctor $home --sandbox $sb)
        let rows_int = (rows-of $rep_int "journal_interrupted")
        assert equal ($rows_int | length) 1
        assert equal ($rows_int | first | get severity) "error"

        # Failed transaction produces warn finding
        fail-journal-transaction $home "mock link failure"
        let fail_st = (check-pending-journal $home)
        assert equal $fail_st.state "failed"
        let rep_fail = (run-doctor $home --sandbox $sb)
        let rows_fail = (rows-of $rep_fail "journal_failed")
        assert equal ($rows_fail | length) 1
        assert equal ($rows_fail | first | get severity) "warn"
        assert ($rows_fail | first | get detail | str contains "mock link failure")

        # Commit removes journal and findings
        commit-journal-transaction $home
        assert (not ($home | path join ".state" "journal.json" | path exists)) "Journal must be deleted on commit"
        assert equal (rows-of (run-doctor $home --sandbox $sb) "journal_interrupted" | length) 0
        assert equal (rows-of (run-doctor $home --sandbox $sb) "journal_failed" | length) 0
    }
}

export def test_windows_acl_sid_parser [] {
    assert (is-windows-acl-insecure "S-1-5-32-545|ReadAndExecute, Synchronize|Allow")
    assert (is-windows-acl-insecure "S-1-5-21-1-2-3-1001|FullControl|Allow\r\nS-1-1-0|Read|Allow")
    assert (is-windows-acl-insecure "S-1-5-11|Modify|Allow")
    assert (not (is-windows-acl-insecure "S-1-5-21-1-2-3-1001|FullControl|Allow\nS-1-5-18|FullControl|Allow"))
    assert (not (is-windows-acl-insecure "S-1-1-0|FullControl|Deny"))
    assert (not (is-windows-acl-insecure ""))
}

export def test_doctor_windows_acl_audit_generates_perm_error [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        "" | save -f ($home | path join "secrets.toml")
        with-env { YGG_MOCK_WINDOWS_INSECURE_ACL: "1", YGG_HOST_OS_OVERRIDE: "windows" } {
            let res = (check-perms $home { modules: [] } "")
            assert ($res | any { |f| ($f.check == "perm") and ($f.severity == "error") and ($f.detail | str contains "insecure Windows ACL") }) "Expected Windows ACL perm finding"
        }
    }
}

export def test_doctor_windows_acl_parser_detects_everyone [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        "" | save -f ($home | path join "secrets.toml")
        with-env {
            YGG_HOST_OS_OVERRIDE: "windows",
            YGG_MOCK_WINDOWS_ICACLS_OUTPUT: "S-1-1-0|Read|Allow\nS-1-5-32-544|FullControl|Allow"
        } {
            let res = (check-perms $home { modules: [] } "")
            assert ($res | any { |f| ($f.check == "perm") and ($f.severity == "error") and ($f.detail | str contains "insecure Windows ACL") }) "Expected Windows ACL error from Everyone SID"
        }
    }
}

export def test_doctor_windows_acl_parser_passes_secure_acl [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        "" | save -f ($home | path join "secrets.toml")
        with-env {
            YGG_HOST_OS_OVERRIDE: "windows",
            YGG_MOCK_WINDOWS_ICACLS_OUTPUT: "S-1-5-18|FullControl|Allow\nS-1-5-21-1-2-3-1001|FullControl|Allow"
        } {
            let res = (check-perms $home { modules: [] } "")
            assert ($res | is-empty) "Expected secure Windows ACL to produce no findings"
        }
    }
}

export def test_doctor_windows_acl_checks_env_ps1_and_private_files [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        ensure-ygg-dirs $home
        let env_ps1 = ($home | path join ".state" "env" "env.ps1")
        mkdir ($env_ps1 | path dirname)
        "$env:YGG = '1'\n" | save -f $env_ps1
        let priv = ($sb | path join ".config" "my_token.txt")
        mkdir ($priv | path dirname)
        "secret" | save -f $priv
        let plan = {
            modules: [
                {
                    manifest: {
                        doctor: {
                            private_files: ["~/.config/my_token.txt"]
                        }
                    }
                }
            ]
        }
        with-env { YGG_MOCK_WINDOWS_INSECURE_ACL: "1", YGG_HOST_OS_OVERRIDE: "windows" } {
            let res = (check-perms $home $plan $sb)
            let targets = ($res | get target)
            assert ($targets | any { |t| $t == $env_ps1 }) "Expected env.ps1 in targets"
            assert ($targets | any { |t| $t == $priv }) "Expected private file in targets"
            assert ($res | all { |f| ($f.check == "perm") and ($f.severity == "error") and ($f.fix | str contains "icacls") and ($f.fix | str contains "${env:USERNAME}:F") and (not ($f.fix | str contains "%USERNAME%")) }) "All must have PowerShell icacls fix"
        }
    }
}

export def test_doctor_fix_resolves_perms_and_orphan_links [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        ensure-ygg-dirs $home
        with-env { YGG_HOST_OS_OVERRIDE: "cachyos" } {
            let sec = ($home | path join "secrets.toml")
            "secret = true" | save -f $sec
            ^chmod 644 $sec | complete | ignore

            let cfg = ($sb | path join ".config")
            mkdir $cfg
            let dead_link = ($cfg | path join "dead.conf")
            test-dangling-link ($home | path join "nonexistent") $dead_link

            mut st = (load-state $home)
            let ghost_dest = ($cfg | path join "ghost.conf")
            $st.links = ($st.links | upsert $ghost_dest { module: "ghost", src: "/x", type: "symlink", cmd_shim: "" })
            let ghost_copy = ($cfg | path join "ghost.json")
            $st.copies = ($st.copies | upsert $ghost_copy { module: "ghost", src: "/y", dest: $ghost_copy, last_synced_hash: "" })
            save-state $home $st

            let findings = [
                { check: "perm", severity: "error", target: $sec, detail: "mode rw-r--r--, expected rw-------", fix: $"chmod 600 '($sec)'" }
                { check: "orphan_link", severity: "warn", target: $dead_link, detail: "dangling symlink", fix: "remove the link", owned: true }
                { check: "state_orphan", severity: "warn", target: $ghost_dest, detail: "state.links ghost", fix: "ygg apply" }
                { check: "state_orphan", severity: "warn", target: $ghost_copy, detail: "state.copies ghost", fix: "ygg apply" }
                { check: "sync", severity: "warn", target: "/dummy/sync", detail: "conflict", fix: "ygg apply --force" }
            ]

            let fixed = (doctor-fix $home $findings)
            assert equal ($fixed | length) 4 "Expected 4 fixed findings (perm, orphan_link, 2 state_orphans; sync skipped)"

            # Verify perm fixed to 0600 (Unix only; Windows uses NTFS ACLs tested separately)
            if $nu.os-info.family != "windows" {
                let mode = (ls -lD $sec | get -o 0.mode | default "")
                assert ($mode =~ 'rw-------') "Expected 0600 mode after fix"
            }

            # Verify orphan_link removed
            assert (not ($dead_link | path exists)) "Expected dead symlink to be removed"
            assert (try { ($dead_link | path type) != "symlink" } catch { true }) "Expected dead symlink does not exist as symlink"

            # Verify state_orphan cleaned from state
            let new_st = (load-state $home)
            assert ($ghost_dest not-in ($new_st.links | columns)) "ghost link should be removed from state.links"
            assert ($ghost_copy not-in ($new_st.copies | columns)) "ghost copy should be removed from state.copies"
        }
    }
}

export def test_doctor_secrets_materialized_warning [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = ($home | path join "sb"); mkdir $sb
        let m = ($home | path join "modules" "m"); mkdir $m
        "name = \"m\"\nos = [\"linux\", \"windows\", \"macos\"]\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"m\"\n\n[ygg.secrets]\nmaterialize = true\n" | save -f ($home | path join "host.toml")
        "K = \"op://v/i/f\"\n" | save -f ($home | path join "secrets.toml")
        let findings = (run-doctor $home --sandbox $sb)
        let mat = ($findings | where check == "secrets_materialized")
        assert equal ($mat | length) 1
        assert equal ($mat.0.severity) "warn"

        # When materialize is false or default, no secrets_materialized finding
        "[[modules]]\nname = \"m\"\n\n[ygg.secrets]\nmaterialize = false\n" | save -f ($home | path join "host.toml")
        let findings2 = (run-doctor $home --sandbox $sb)
        assert equal ($findings2 | where check == "secrets_materialized" | length) 0
    }
}






export def test_doctor_windows_acl_unreadable_warns [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        "" | save -f ($home | path join "secrets.toml")
        with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_WINDOWS_ACL_FAIL: "1" } {
            let res = (check-perms $home { modules: [] } "")
            assert ($res | any { |f| ($f.check == "acl_unreadable") and ($f.severity == "warn") }) "Expected acl_unreadable warn"
        }
    }
}

# regression: #19
export def test_select_powershell_prefers_pwsh_and_hides_module_path_for_winps [] {
    assert equal (select-powershell true true) { bin: "pwsh", hide_module_path: false }
    assert equal (select-powershell true false) { bin: "pwsh", hide_module_path: false }
    assert equal (select-powershell false true) { bin: "powershell.exe", hide_module_path: true }
    assert equal (select-powershell false false) { bin: "", hide_module_path: false }
}

export def test_windows_acl_sid_parser_case_and_bom [] {
    assert (is-windows-acl-insecure "\u{feff}s-1-1-0|Read|allow")
}

export def test_doctor_fix_leaves_foreign_dangling_links [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = ($home | path join "sb"); mkdir ($sb | path join ".config")
        let m = ($home | path join "modules" "m"); mkdir $m
        "name = \"m\"\nos = [\"linux\", \"windows\", \"macos\"]\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"m\"\n" | save -f ($home | path join "host.toml")
        let foreign = ($sb | path join ".config" "foreign")
        let owned = ($sb | path join ".config" "owned")
        test-dangling-link ($home | path dirname | path join "unmounted" "x") $foreign
        test-dangling-link ($m | path join "gone.conf") $owned
        let host_os_ovr = if ($nu.os-info.family == "windows") { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let findings = (run-doctor $home --sandbox $sb)
            let f = ($findings | where check == "orphan_link")
            let foreign_row = ($f | where { |r| (normalize-case $r.target) == (normalize-case $foreign) } | first)
            let owned_row = ($f | where { |r| (normalize-case $r.target) == (normalize-case $owned) } | first)
            assert equal $foreign_row.owned false
            assert equal $foreign_row.severity "info"
            assert equal $owned_row.owned true
            doctor-fix $home $findings --sandbox $sb | ignore
        }
        assert (is-link-or-junction $foreign)
        assert equal ($owned | path type) null
    }
}

export def test_doctor_fix_state_orphan_removes_link_too [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = ($home | path join "sb"); mkdir $sb
        let target_dir = ($home | path join "old-target")
        mkdir $target_dir
        let dest = ($sb | path join "old-link")
        test-link-dir $target_dir $dest
        "modules = []\n" | save -f ($home | path join "host.toml")
        save-state $home { links: { ($dest): { module: "removed-mod", src: "x" } }, copies: {}, hashes: {}, packages: {} }
        let findings = [{ check: "state_orphan", severity: "warn", target: $dest, detail: "", fix: "" }]
        let res = (doctor-fix $home $findings --sandbox $sb)
        assert equal ($res | get 0.action) "link and record removed"
        assert equal ($dest | path type) null
        assert (($target_dir | path type) == "dir")
        assert equal ((load-state $home).links | columns) []
    }
}

export def test_doctor_fix_state_orphan_keeps_regular_file [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = ($home | path join "sb"); mkdir $sb
        let dest = ($sb | path join "user-file")
        "precious" | save -f $dest
        "modules = []\n" | save -f ($home | path join "host.toml")
        save-state $home { links: { ($dest): { module: "removed-mod", src: "x" } }, copies: {}, hashes: {}, packages: {} }
        let findings = [{ check: "state_orphan", severity: "warn", target: $dest, detail: "", fix: "" }]
        let res = (doctor-fix $home $findings --sandbox $sb)
        assert (($dest | path type) == "file")
        assert equal (open --raw $dest) "precious"
        assert equal ((load-state $home).links | columns) []
        assert equal ($res | get 0.action) "record removed, file left in place"
    }
}

export def test_nu_version_ok [] {
    assert (nu-version-ok "1.0.0")
    assert (nu-version-ok "0.118.0")
    assert (nu-version-ok "0.119.0")
    assert (not (nu-version-ok "0.117.9"))
    assert (not (nu-version-ok "0.116.1"))
    assert (not (nu-version-ok "0.115.0"))
    assert (not (nu-version-ok "0.99.9"))
}

# On a real Windows host the ACL audit runs even with a logical non-Windows override
export def test_doctor_real_windows_acl_audit_ignores_unix_override [] {
    if $nu.os-info.family != "windows" { return }
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        "" | save -f ($home | path join "secrets.toml")
        with-env { YGG_MOCK_WINDOWS_INSECURE_ACL: "1", YGG_HOST_OS_OVERRIDE: "cachyos" } {
            let res = (check-perms $home { modules: [] } "")
            assert ($res | any { |f| ($f.check == "perm") and ($f.detail | str contains "insecure Windows ACL") }) "Expected Windows ACL perm finding"
        }
    }
}

# Module `s` with a `mode = "dir"` link over a host dir that was a git checkout with runtime state
def setup-shadowed-git-dir [home: string]: nothing -> string {
    let sb = $env.YGG_SANDBOX
    let s = (make-module $home "s" 'name = "s"
os = ["linux", "windows", "macos"]
[links.app]
target = "~/.config/app"
mode = "dir"
')
    mkdir ($s | path join "app")
    "common\n" | save -f ($s | path join "app" "common.txt")
    let app = ($sb | path join ".config" "app")
    mkdir ($app | path join ".git" "objects" "ab")
    mkdir ($app | path join "sub")
    "common\n" | save -f ($app | path join "common.txt")
    "ref: refs/heads/main\n" | save -f ($app | path join ".git" "HEAD")
    "[core]\n" | save -f ($app | path join ".git" "config")
    "obj\n" | save -f ($app | path join ".git" "objects" "ab" "cdef")
    "state\n" | save -f ($app | path join "sub" "runtime.db")
    write-host $home ["s"]
    apply-all $home
    assert (is-link-or-junction $app)
    $app
}

export def test_doctor_shadow_collapses_git_metadata [] {
    with-temp-ygg { |home|
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let app = (setup-shadowed-git-dir $home)
            let shadow = (rows-of (run-doctor $home --sandbox $env.YGG_SANDBOX) "shadow")
            assert equal ($shadow | length) 1
            let row = ($shadow | first)
            assert equal $row.severity "warn"
            assert equal $row.target $app
            # .git internals are one entry with a file count, real files stay listed one by one
            assert ($row.detail | str contains ".git/ (3 files)") $row.detail
            assert ($row.detail | str contains "sub/runtime.db") $row.detail
            assert (not ($row.detail | str contains ".git/HEAD")) $row.detail
            assert ($row.detail | str contains "4 file(s)") $row.detail
        }
    }
}

export def test_doctor_ack_shadow_downgrades_until_new_backup [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let app = (setup-shadowed-git-dir $home)
            let state_file = ($home | path join ".state" "state.json")
            let state_before = (open --raw $state_file)

            # A plain audit stays read-only
            let rep = (run-doctor $home --sandbox $sb)
            assert equal (open --raw $state_file) $state_before

            # 1. Acknowledged: the finding stays visible as info and no longer counts as a warning
            let acked = (ack-shadow $home $rep)
            assert equal ($acked | get target) [$app]
            let row = (rows-of (run-doctor $home --sandbox $sb) "shadow" | first)
            assert equal $row.severity "info"
            assert ($row.detail | str contains "acknowledged") $row.detail

            # 2. The acknowledgement survives unrelated state rewrites
            save-state $home (load-state $home)
            assert equal (rows-of (run-doctor $home --sandbox $sb) "shadow" | first | get severity) "info"

            # 3. A newer backup of the same destination raises the warning again
            let rel = ($app | str replace --regex '^[A-Za-z]:' '' | str replace --regex '^[\\/]+' '')
            let newer = ($home | path join ".state" "backups" "99991231_235959_000000" $rel)
            mkdir $newer
            "new\n" | save -f ($newer | path join "lost.txt")
            let row3 = (rows-of (run-doctor $home --sandbox $sb) "shadow" | first)
            assert equal $row3.severity "warn"
            assert ($row3.detail | str contains "lost.txt") $row3.detail
        }
    }
}

export def test_doctor_cli_ack_shadow_flag [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env {
            YGG_HOST_OS_OVERRIDE: $host_os_ovr,
            HOME: $sb,
            GIT_CONFIG_COUNT: "2",
            GIT_CONFIG_KEY_0: "user.name",
            GIT_CONFIG_VALUE_0: "Test",
            GIT_CONFIG_KEY_1: "user.email",
            GIT_CONFIG_VALUE_1: "test@example.com"
        } {
            setup-shadowed-git-dir $home | ignore
            let before = (^nu $ygg_bin doctor --json --sandbox $sb | complete)
            assert equal (($before.stdout | from json) | where check == "shadow" | get severity) ["warn"]

            let res = (^nu $ygg_bin doctor --ack-shadow --json --sandbox $sb | complete)
            assert equal $res.exit_code 0 $res.stderr
            let out = ($res.stdout | from json)
            assert equal ($out.acknowledged | length) 1
            assert equal ($out.findings | where check == "shadow" | get severity) ["info"]

            let text = (^nu $ygg_bin doctor --sandbox $sb | complete)
            assert ($text.stdout | str contains "0 warning(s)") $text.stdout
        }
    }
}

export def test_doctor_container_findings_read_only [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let log = ($home | path join "mock.log")
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr, YGG_MOCK_PKG_LOG: $log, YGG_MOCK_CONTAINER_RUNNING: "" } {
            let src = (make-module $home "ds" "name = \"ds\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n")
            "services: {}\n" | save -f ($src | path join "compose.yml")
            "[[modules]]\nname = \"ds\"\ncontainers = true\n" | save -f ($home | path join "host.toml")
            ensure-ygg-dirs $home
            let state_file = ($home | path join ".state" "state.json")
            save-state $home ((load-state $home) | upsert containers [{ module: "ghost", project: "ghost", file: "", override: "", runtime: "docker" }])
            let state_hash = (open --raw $state_file | hash sha256)

            let rep = (run-doctor $home --sandbox $sb)
            let cf = (rows-of $rep "containers")
            assert (($cf | length) == 2) $"expected 2 container findings, got: ($cf)"
            assert ($cf | all { |r| $r.severity == "warn" })
            assert ("ds" in ($cf | get target))
            assert ("ghost" in ($cf | get target))
            assert equal (open --raw $state_file | hash sha256) $state_hash

            let log_lines = (open --raw $log | lines | where { |l| ($l | str trim) != "" })
            assert ($log_lines | is-not-empty)
            assert ($log_lines | all { |l| $l | str starts-with "container-probe:" })

            # doctor-fix skips containers findings
            let fixed = (doctor-fix $home $cf --sandbox $sb)
            assert equal $fixed []
            assert equal (open --raw $state_file | hash sha256) $state_hash
        }
    }
}

# regression: #55
export def test_doctor_perm_checks_journal_json_on_unix [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let jfile = ($home | path join ".state" "journal.json")
        '{"version":2}' | save -f $jfile

        # Windows branch (mocked insecure ACL) checks journal.json
        with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_WINDOWS_INSECURE_ACL: "1" } {
            let win_res = (check-perms $home { modules: [] } "")
            assert ($win_res | any { |f| ($f.check == "perm") and ($f.target == $jfile) }) "Expected journal.json perm finding on Windows"
        }

        if ($nu.os-info.family == "windows") { return }
        ^chmod 0644 $jfile
        let res = (check-perms $home { modules: [] } "")
        assert ($res | any { |f| ($f.check == "perm") and ($f.target == $jfile) }) "Expected journal.json perm finding on Unix"
        ^chmod 0600 $jfile
        assert equal (check-perms $home { modules: [] } "" | where target == $jfile | length) 0
    }
}

# regression: #56
export def test_doctor_check_perms_batches_windows_acl_into_one_call [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        ensure-ygg-dirs $home
        let secrets = ($home | path join "secrets.toml")
        let env_ps1 = ($home | path join ".state" "env" "env.ps1")
        let priv = ($sb | path join ".config" "token.txt")
        mkdir ($env_ps1 | path dirname) ($priv | path dirname)
        "k = 'v'\n" | save -f $secrets
        "$env:X = '1'\n" | save -f $env_ps1
        "tok\n" | save -f $priv

        let bin_dir = ($home | path join "mock-bin")
        let log_file = ($home | path join "pwsh.log")
        let reply_file = ($home | path join "acl-reply.json")
        let s_win = (to-win32-path ($secrets | path expand))
        let e_win = (to-win32-path ($env_ps1 | path expand))
        let p_win = (to-win32-path ($priv | path expand))
        ({}
            | upsert $s_win { ok: true, out: "S-1-1-0|Read|Allow", err: "" }
            | upsert $e_win { ok: true, out: "S-1-5-18|FullControl|Allow", err: "" }
            | upsert $p_win { ok: true, out: "S-1-5-18|FullControl|Allow", err: "" }
            | to json --raw
            | save -f $reply_file)
        let sh_body = "echo call >> \"$YGG_MOCK_PWSH_LOG\"\ncat \"$YGG_MOCK_ACL_REPLY\""
        let cmd_body = "echo call>>\"%YGG_MOCK_PWSH_LOG%\"\r\ntype \"%YGG_MOCK_ACL_REPLY%\""
        write-mock-cli $bin_dir "pwsh" $sh_body $cmd_body

        let src_dir = ($env.FILE_PWD | path join ".." "src" | path expand)
        let path_key = ($env | columns | where { |c| ($c | str lowercase) == "path" } | first)
        let sub_path = ($env | get $path_key | prepend $bin_dir | str join (char esep))
        let script = (
            "use doctor.nu [check-perms]; "
            + "let plan = { modules: [{ manifest: { doctor: { private_files: ['~/.config/token.txt'] } } }] }; "
            + "check-perms $env.YGG_HOME $plan $env.YGG_SANDBOX | to json --raw"
        )
        let env_map = ({
            YGG_HOST_OS_OVERRIDE: "windows",
            YGG_MOCK_PWSH_LOG: $log_file,
            YGG_MOCK_ACL_REPLY: $reply_file
        } | insert $path_key $sub_path)
        let r = (with-env $env_map { ^($nu.current-exe) -I $src_dir -c $script | complete })
        assert equal $r.exit_code 0 $"child failed: ($r.stderr)"
        let findings = ($r.stdout | from json)
        assert equal ($findings | length) 1 $"expected 1 perm finding, got: ($findings)"
        assert equal ($findings.0.check) "perm"
        assert equal ($findings.0.target) $secrets
        let calls = (open --raw $log_file | lines | where { |l| ($l | str trim) != "" } | length)
        assert equal $calls 1 $"expected exactly 1 batched pwsh call, got ($calls)"
    }
}

# regression: #13
export def test_doctor_windows_env_home_check [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        ensure-ygg-dirs $home
        write-host $home []

        # Missing HOME on Windows reports warn with USERPROFILE fix hint
        with-env { YGG_HOST_OS_OVERRIDE: "windows", HOME: null } {
            let rows = (rows-of (run-doctor $home --sandbox $sb) "env_home")
            assert equal ($rows | length) 1
            assert equal ($rows.0.severity) "warn"
            assert equal ($rows.0.target) "HOME"
            assert ($rows.0.fix | str contains "USERPROFILE")
        }

        # Whitespace-only HOME on Windows also reports warn
        with-env { YGG_HOST_OS_OVERRIDE: "windows", HOME: "   " } {
            assert equal (rows-of (run-doctor $home --sandbox $sb) "env_home" | length) 1
        }

        # Set HOME on Windows passes cleanly
        with-env { YGG_HOST_OS_OVERRIDE: "windows", HOME: $sb } {
            assert equal (rows-of (run-doctor $home --sandbox $sb) "env_home" | length) 0
        }

        # Non-Windows host does not report missing HOME
        if $nu.os-info.family != "windows" {
            with-env { YGG_HOST_OS_OVERRIDE: "cachyos", HOME: null } {
                assert equal (rows-of (run-doctor $home --sandbox $sb) "env_home" | length) 0
            }
        }
    }
}

# regression: #11
export def test_doctor_local_example_dir_and_git_skip [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let src = (make-module $home "m" 'name = "m"
os = ["linux", "windows", "macos"]
[links.git]
target = "~/.config/git"
mode = "dir"
')
            mkdir ($src | path join "git" ".git")
            "[user]\n" | save -f ($src | path join "git" "config")
            "email = you@example.com\n" | save -f ($src | path join "git" "config-github.local.example")
            "skip = true\n" | save -f ($src | path join "git" ".git" "internal.local.example")
            write-host $home ["m"]
            apply-all $home

            let state_file = ($home | path join ".state" "state.json")
            let state_before = (open --raw $state_file)
            let rep = (run-doctor $home --sandbox $sb)
            let locals = (rows-of $rep "local_example")
            let expected = ($sb | path join ".config" "git" "config-github.local")
            assert equal ($locals | length) 1 $"expected 1 local_example finding, got: ($locals)"
            assert equal $locals.0.severity "warn"
            assert equal $locals.0.target $expected
            assert ($locals.0.detail | str contains "config-github.local.example")
            assert ($locals.0.fix | str contains $expected)
            assert equal (open --raw $state_file) $state_before

            # doctor-fix must leave local_example findings untouched
            let fixed = (doctor-fix $home $locals --sandbox $sb)
            assert equal $fixed []

            # Creating the counterpart clears the finding
            "email = real@example.com\n" | save -f $expected
            assert equal (rows-of (run-doctor $home --sandbox $sb) "local_example" | length) 0
        }
    }
}

# regression: #13
export def test_doctor_git_identity_check [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        ensure-ygg-dirs $home
        write-host $home []

        let src_dir = ($env.FILE_PWD | path join ".." "src" | path expand)
        let path_key = ($env | columns | where { |c| ($c | str lowercase) == "path" } | first)
        let run_with_git_mock = { |sh_body: string, cmd_body: string, tag: string|
            let bin_dir = ($home | path join $"mock-git-($tag)")
            write-mock-cli $bin_dir "git" $sh_body $cmd_body
            let sub_path = ($env | get $path_key | prepend $bin_dir | str join (char esep))
            let env_map = ({ YGG_HOST_OS_OVERRIDE: "cachyos" } | insert $path_key $sub_path)
            let script = "use doctor.nu [run-doctor]; run-doctor $env.YGG_HOME --sandbox $env.YGG_SANDBOX | where check == 'git_identity' | to json --raw"
            let r = (with-env $env_map { ^($nu.current-exe) -I $src_dir -c $script | complete })
            assert equal $r.exit_code 0 $"child failed: ($r.stderr)"
            $r.stdout | from json
        }

        # Both unset
        let both_missing = (do $run_with_git_mock "exit 1" "exit /b 1" "none")
        assert equal ($both_missing | get target | sort) ["git user.email", "git user.name"]
        assert ($both_missing | all { |r| ($r.severity == "warn") and ($r.fix | str contains "git config --global") })

        # Only name set
        let email_missing = (do $run_with_git_mock "printf '%s\\n' 'user.name Alice'" "echo user.name Alice" "partial")
        assert equal ($email_missing | length) 1
        assert equal ($email_missing.0.target) "git user.email"
        assert equal ($email_missing.0.severity) "warn"
        assert ($email_missing.0.fix | str contains "user.email")

        # Both set
        let ok = (do $run_with_git_mock "printf '%s\\n' 'user.name Alice'\nprintf '%s\\n' 'user.email alice@example.com'" "echo user.name Alice\r\necho user.email alice@example.com" "both")
        assert equal ($ok | length) 0
    }
}

# regression: #13
export def test_doctor_shim_path_check [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        ensure-ygg-dirs $home
        write-host $home []

        let custom_bin = ($sb | path join "tools" "bin")
        let std_bin = ($sb | path join ".local" "bin")
        let gone_bin = ($sb | path join "deleted" "bin")
        mkdir $custom_bin $std_bin
        let shim1 = ($custom_bin | path join "a.cmd")
        let shim2 = ($custom_bin | path join "b.cmd")
        let gone_shim = ($gone_bin | path join "gone.cmd")
        "@echo off\r\n" | save -f $shim1
        "@echo off\r\n" | save -f $shim2
        let path_key = ($env | columns | where { |c| ($c | str lowercase) == "path" } | first)

        let st = (load-state $home | upsert links {
            ($custom_bin | path join "a.nu"): { module: "m", src: "a.nu", type: "copy", cmd_shim: $shim1 },
            ($custom_bin | path join "b.nu"): { module: "m", src: "b.nu", type: "copy", cmd_shim: $shim2 },
            ($std_bin | path join "tool"): { module: "m", src: "tool", type: "symlink", cmd_shim: "" },
            ($gone_bin | path join "gone.nu"): { module: "m", src: "gone.nu", type: "copy", cmd_shim: $gone_shim }
        })
        save-state $home $st

        # Neither directory on PATH: one deduplicated finding per existing bin dir (missing dir ignored)
        let missing = (with-env { YGG_HOST_OS_OVERRIDE: "windows", HOME: $sb } {
            rows-of (run-doctor $home --sandbox $sb) "shim_path"
        })
        assert equal ($missing | get target | sort) ([$std_bin, $custom_bin] | sort)
        assert ($missing | all { |r| ($r.severity == "warn") and ($r.fix | str contains "SetEnvironmentVariable") })

        # Non-Windows hint mentions export PATH / $env.PATH
        if $nu.os-info.family != "windows" {
            let unix_rows = (with-env { YGG_HOST_OS_OVERRIDE: "cachyos" } {
                rows-of (run-doctor $home --sandbox $sb) "shim_path"
            })
            assert ($unix_rows | all { |r| ($r.fix | str contains "export PATH=") and ($r.fix | str contains "$env.PATH") })
        }

        # Adding both directories (with trailing slash) clears findings
        let patched_path = ($env | get $path_key | append $"($custom_bin)/" | append $std_bin)
        with-env ({ YGG_HOST_OS_OVERRIDE: "windows", HOME: $sb } | insert $path_key $patched_path) {
            assert equal (rows-of (run-doctor $home --sandbox $sb) "shim_path" | length) 0
        }

        # doctor-fix leaves env_home, git_identity, and shim_path untouched (read-only)
        let env_findings = [
            { check: "env_home", severity: "warn", target: "HOME", detail: "", fix: "" },
            { check: "git_identity", severity: "warn", target: "git user.name", detail: "", fix: "" },
            { check: "shim_path", severity: "warn", target: $custom_bin, detail: "", fix: "" }
        ]
        assert equal (doctor-fix $home $env_findings --sandbox $sb | length) 0
    }
}

# regression: #11
export def test_doctor_local_example_siblings_glob_root_and_rename [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let src = (make-module $home "m" 'name = "m"
os = ["linux", "windows", "macos"]
[links]
"git/*" = "~/.config/git"
"app/settings.conf" = "~/.config/app/settings.conf"
"sub/config" = "~/.subconfig"
"gitconfig" = "~/.gitconfig"
"zshrc" = "~/.zshrc"
"foo.local.example" = "~/.config/bar.local.example"
')
            mkdir ($src | path join "git") ($src | path join "app") ($src | path join "sub")
            "a\n" | save -f ($src | path join "git" "config")
            "ex\n" | save -f ($src | path join "git" "config-github.local.example")
            "s\n" | save -f ($src | path join "app" "settings.conf")
            "ex\n" | save -f ($src | path join "app" "extra.local.example")
            "sc\n" | save -f ($src | path join "sub" "config")
            "ex\n" | save -f ($src | path join "sub" "config.local.example")
            "g\n" | save -f ($src | path join "gitconfig")
            "ex\n" | save -f ($src | path join "gitconfig.local.example")
            "z\n" | save -f ($src | path join "zshrc")
            "f\n" | save -f ($src | path join "foo.local.example")
            write-host $home ["m"]
            apply-all $home

            let locals = (rows-of (run-doctor $home --sandbox $sb) "local_example")
            let targets = ($locals | get target | each { |p| normalize-case $p } | sort)
            let expected = ([
                ($sb | path join ".config" "git" "config-github.local")
                ($sb | path join ".config" "app" "extra.local")
                ($sb | path join ".subconfig.local")
                ($sb | path join ".gitconfig.local")
                ($sb | path join ".config" "bar.local")
            ] | each { |p| normalize-case $p } | sort)
            assert equal $targets $expected $"unexpected local_example targets: ($locals)"
            assert (not ($targets | any { |t| $t | str contains "zshrc" }))
            assert ($locals | all { |r| $r.severity == "warn" })

            # Fill one and verify only the remaining 4 are reported
            "ok\n" | save -f ($sb | path join ".config" "app" "extra.local")
            let remaining = (rows-of (run-doctor $home --sandbox $sb) "local_example")
            assert equal ($remaining | length) 4
        }
    }
}

# regression: #11
export def test_doctor_secrets_missing_file_is_read_only [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let src = (make-module $home "m" 'name = "m"
os = ["linux", "windows", "macos"]
')
            "[env]\nGITHUB_TOKEN = \"\"\nOPENAI_API_KEY = \"\"\n" | save -f ($src | path join "secrets.example.toml")
            write-host $home ["m"]
            let secrets = ($home | path join "secrets.toml")
            assert (not ($secrets | path exists))

            let sec = (rows-of (run-doctor $home --sandbox $sb) "secrets")
            assert equal ($sec | length) 1
            assert equal $sec.0.severity "warn"
            assert equal $sec.0.target $secrets
            assert ($sec.0.detail | str contains "GITHUB_TOKEN")
            assert ($sec.0.detail | str contains "OPENAI_API_KEY")
            assert ($sec.0.fix | str contains "create")
            assert ($sec.0.fix | str contains $secrets)
            # Read-only invariant: secrets.toml and .state must not be created
            assert (not ($secrets | path exists))
            assert (not ($home | path join ".state" | path exists))
        }
    }
}

# regression: #11
export def test_doctor_secrets_handles_directory_named_secrets_toml [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let m1 = (make-module $home "m1" 'name = "m1"
os = ["linux", "windows", "macos"]
')
            let m2 = (make-module $home "m2" 'name = "m2"
os = ["linux", "windows", "macos"]
')
            # Valid template + directory secrets.toml exercises secret-keys on a dir and clear fix guidance
            "[env]\nAPI_KEY = \"\"\n" | save -f ($m1 | path join "secrets.example.toml")
            # Directory template is safely ignored
            mkdir ($m2 | path join "secrets.example.toml")
            let secrets = ($home | path join "secrets.toml")
            mkdir $secrets
            write-host $home ["m1", "m2"]
            let sec = (rows-of (run-doctor $home --sandbox $sb) "secrets")
            assert equal ($sec | length) 1 $"expected 1 secrets finding, got: ($sec)"
            assert equal $sec.0.severity "warn"
            assert equal $sec.0.target $secrets
            assert ($sec.0.detail | str contains "m1")
            assert ($sec.0.detail | str contains "API_KEY")
            assert ($sec.0.fix | str contains "replace")
            assert ($sec.0.fix | str contains $secrets)
        }
    }
}

# regression: #18
export def test_doctor_retarget_is_pending_not_error [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let mod_a = ($home | path join "modules" "mod_a")
        let mod_b = ($home | path join "modules" "mod_b")
        let cfg = ($sb | path join ".config")
        let scripts = ($cfg | path join "scripts")
        let real_dir = ($cfg | path join "real")
        let same_mod = ($cfg | path join "same")
        mkdir ($mod_a | path join "scripts") ($mod_b | path join "scripts") ($mod_b | path join "real") ($mod_b | path join "same") $real_dir
        "echo b\n" | save -f ($mod_b | path join "scripts" "run.sh")
        "host\n" | save -f ($real_dir | path join "keep.txt")

        # Live link/junction pointing into mod_a, real dir in place of link, and dangling link into same mod_b
        test-link-dir ($mod_a | path join "scripts") $scripts
        test-dangling-link ($mod_b | path join "old-same") $same_mod
        "name = \"mod_a\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n" | save -f ($mod_a | path join "ygg.toml")
        "name = \"mod_b\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n[links]\nscripts = \"~/.config/scripts\"\nreal = \"~/.config/real\"\nsame = \"~/.config/same\"\n" | save -f ($mod_b | path join "ygg.toml")
        "[[modules]]\nname = \"mod_a\"\n[[modules]]\nname = \"mod_b\"\n" | save -f ($home | path join "host.toml")

        let rep = (run-doctor $home --sandbox $sb)
        let pending = (rows-of $rep "link_pending" | where target == $scripts)
        assert equal ($pending | length) 1
        assert equal ($pending | first | get severity) "warn"
        assert (($pending | first | get detail) | str contains "pending retarget")
        assert (($pending | first | get detail) | str contains "mod_a")
        assert equal ($pending | first | get fix) "ygg apply"

        let errors = (rows-of $rep "link")
        assert equal ($errors | where target == $scripts | length) 0
        assert equal ($errors | where target == $real_dir | length) 1
        assert equal ($errors | where target == $same_mod | length) 1

        # After applying the retarget, doctor reports neither error nor pending for scripts
        apply-links $home (resolve-effective-plan $home) --sandbox $sb --force | ignore
        let rep_after = (run-doctor $home --sandbox $sb)
        assert equal ($rep_after | where { |r| ($r.check in ["link", "link_pending"]) and ($r.target == $scripts) } | length) 0
    }
}

# regression: #12
export def test_secrets_status_missing_is_read_only [] {
    with-temp-ygg { |home|
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let src = (make-module $home "m" 'name = "m"
os = ["linux", "windows", "macos"]
')
            "[env]\nGITHUB_TOKEN = \"\"\nOPENAI_API_KEY = \"\"\n" | save -f ($src | path join "secrets.example.toml")
            write-host $home ["m"]
            let secrets = ($home | path join "secrets.toml")
            assert (not ($secrets | path exists))

            let st = (secrets-status $home)
            assert equal $st.path $secrets
            assert equal $st.exists false
            assert equal $st.is_file false
            assert equal $st.permissions_ok false
            assert equal $st.permissions_status "missing"
            assert equal $st.error ""
            assert equal ($st.modules | length) 1
            assert equal $st.modules.0.module "m"
            assert equal ($st.modules.0.variables | length) 2
            assert ($st.modules.0.variables | all { |v| ($v.status == "missing") and ($v.provider == "") })
            assert (not ($secrets | path exists))
            assert (not ($home | path join ".state" | path exists))
        }
    }
}

# regression: #12
export def test_secrets_status_never_leaks_values_and_reports_providers [] {
    with-temp-ygg { |home|
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        let sec_env_ovr = if $nu.os-info.family == "windows" {
            { YGG_HOST_OS_OVERRIDE: $host_os_ovr, YGG_MOCK_WINDOWS_ICACLS_OUTPUT: "S-1-5-18|FullControl|Allow\nS-1-5-21-1-2-3-1001|FullControl|Allow" }
        } else {
            { YGG_HOST_OS_OVERRIDE: $host_os_ovr }
        }
        with-env $sec_env_ovr {
            let src = (make-module $home "app" 'name = "app"
os = ["linux", "windows", "macos"]
')
            "[env]\nLIT_KEY = \"\"\nOP_KEY = \"\"\nBW_KEY = \"\"\nPASS_KEY = \"\"\nEVAL_KEY = \"\"\nEMPTY_KEY = \"\"\nMISSING_KEY = \"\"\n" | save -f ($src | path join "secrets.example.toml")
            write-host $home ["app"]

            let secrets = ($home | path join "secrets.toml")
            let content = "[env]\nLIT_KEY = \"SUPER_SECRET_VALUE_999\"\nOP_KEY = \"op://vault/item/field\"\nBW_KEY = \"bw://my-item/password\"\nPASS_KEY = \"pass:service/tok\"\nEVAL_KEY = \"eval:echo secret_eval\"\nEMPTY_KEY = \"\"\nEXTRA_KEY = \"EXTRA_SECRET_888\"\n"
            $content | save -f $secrets
            if $nu.os-info.family != "windows" {
                ^chmod 600 $secrets | complete | ignore
            }

            let st = (secrets-status $home)
            assert equal $st.exists true
            assert equal $st.is_file true
            assert equal $st.permissions_ok true
            assert equal $st.permissions_status "ok"
            assert equal $st.error ""
            assert equal ($st.modules | length) 1

            let vars = ($st.modules.0.variables | reduce -f {} { |it, acc| $acc | upsert $it.key $it })
            assert equal $vars.LIT_KEY { key: "LIT_KEY", status: "set", provider: "literal" }
            assert equal $vars.OP_KEY { key: "OP_KEY", status: "set", provider: "op" }
            assert equal $vars.BW_KEY { key: "BW_KEY", status: "set", provider: "bw" }
            assert equal $vars.PASS_KEY { key: "PASS_KEY", status: "set", provider: "pass" }
            assert equal $vars.EVAL_KEY { key: "EVAL_KEY", status: "set", provider: "eval" }
            assert equal $vars.EMPTY_KEY { key: "EMPTY_KEY", status: "missing", provider: "" }
            assert equal $vars.MISSING_KEY { key: "MISSING_KEY", status: "missing", provider: "" }

            let extra = ($st.defined_keys | where key == "EXTRA_KEY")
            assert equal $extra [{ key: "EXTRA_KEY", status: "set", provider: "literal" }]

            let serialized = ($st | to json --raw)
            for forbidden in ["SUPER_SECRET_VALUE_999", "op://vault/item/field", "bw://my-item/password", "service/tok", "secret_eval", "EXTRA_SECRET_888"] {
                assert (not ($serialized | str contains $forbidden)) $"secret value leaked: ($forbidden)"
            }
        }
    }
}

# regression: #12
export def test_secrets_status_detects_insecure_perms_and_windows_acl [] {
    with-temp-ygg { |home|
        let secrets = ($home | path join "secrets.toml")
        "[env]\nK = \"val\"\n" | save -f $secrets
        write-host $home []

        if $nu.os-info.family != "windows" {
            ^chmod 644 $secrets | complete | ignore
            with-env { YGG_HOST_OS_OVERRIDE: "cachyos" } {
                let st_bad = (secrets-status $home)
                assert equal $st_bad.permissions_ok false
                assert equal $st_bad.permissions_status "insecure"
            }
            ^chmod 600 $secrets | complete | ignore
        }

        with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_WINDOWS_INSECURE_ACL: "1" } {
            let st_win_bad = (secrets-status $home)
            assert equal $st_win_bad.permissions_ok false
            assert equal $st_win_bad.permissions_status "insecure"
        }

        with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_WINDOWS_ICACLS_OUTPUT: "S-1-5-18|FullControl|Allow\nS-1-5-21-1-2-3-1001|FullControl|Allow" } {
            let st_win_ok = (secrets-status $home)
            assert equal $st_win_ok.permissions_ok true
            assert equal $st_win_ok.permissions_status "ok"
        }

        with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_WINDOWS_ACL_FAIL: "1" } {
            let st_win_fail = (secrets-status $home)
            assert equal $st_win_fail.permissions_ok false
            assert equal $st_win_fail.permissions_status "unreadable"
        }
    }
}

# regression: #12
export def test_secrets_status_non_file_and_broken_host_toml [] {
    with-temp-ygg { |home|
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let secrets = ($home | path join "secrets.toml")
            mkdir $secrets
            "[[modules\nbroken" | save -f ($home | path join "host.toml")

            let st = (secrets-status $home)
            assert equal $st.exists true
            assert equal $st.is_file false
            assert equal $st.permissions_ok false
            assert equal $st.permissions_status "not_a_file"
            assert ($st.error != "")
            assert equal $st.modules []
        }
    }
}

# regression: #12
export def test_secrets_status_malformed_toml_and_non_bool_materialize [] {
    with-temp-ygg { |home|
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr } {
            let secrets = ($home | path join "secrets.toml")
            "[env\nSECRET = \"LEAK_IN_BROKEN_TOML_999\"\n" | save -f $secrets
            if $nu.os-info.family != "windows" {
                ^chmod 600 $secrets | complete | ignore
            }
            "[ygg.secrets]\nmaterialize = \"true\"\n" | save -f ($home | path join "host.toml")

            let st = (secrets-status $home)
            assert equal $st.is_file true
            assert equal $st.materialize false
            assert equal $st.defined_keys []
            assert equal $st.error "Failed to parse secrets.toml"
            let serialized = ($st | to json --raw)
            assert (not ($serialized | str contains "LEAK_IN_BROKEN_TOML_999")) "malformed TOML error must not leak secret content"
        }
    }
}

# regression: #51
export def test_doctor_psgallery_missing_mentions_pwsh [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "psmod")
        mkdir $mod_dir
        'name = "psmod"
os = ["windows"]
[packages]
psgallery = ["PSReadLine"]' | save -f ($mod_dir | path join "ygg.toml")
        write-host $home ["psmod"]

        let log = ($home | path join "pkg.log")
        with-env {
            YGG_HOST_OS_OVERRIDE: "windows",
            YGG_MOCK_PKG_LOG: $log,
            YGG_MOCK_PKG_MISSING: "psgallery"
        } {
            let rows = (rows-of (run-doctor $home --sandbox $sb) "tool" | where target == "psgallery")
            assert equal ($rows | length) 1 $"expected 1 psgallery tool finding, got: ($rows)"
            assert equal ($rows.0.severity) "error"
            assert ($rows.0.detail | str contains "pwsh") $"expected 'pwsh' in detail: ($rows.0.detail)"
            assert ($rows.0.fix | str contains "pwsh") $"expected 'pwsh' in fix: ($rows.0.fix)"
        }
    }
}

# ---- Wave 2: state schema, secret providers, templates and private files ----

def state-file [home: string]: nothing -> string {
    $home | path join ".state" "state.json"
}

# Deploy templates, links and private files the way apply will
def deploy-all [home: string]: nothing -> nothing {
    ensure-ygg-dirs $home
    let plan = (resolve-effective-plan $home)
    let change = (build-change-plan $home $plan)
    assert equal (preflight-change-plan $home $plan $change --quiet) []
    assert equal (write-artifacts $home $change.artifacts).failed []
    assert equal (apply-links $home $plan --resolved $change.resolved --ops $change.ops --skip-preflight).failed []
    assert equal (apply-private-files $home $change.resolved.private_targets $change.private_ops $plan.secrets_config).failed []
}

def age-env [home: string]: nothing -> record {
    let root = ($home | path dirname)
    let bin = ($root | path join "bin")
    write-mock-cli $bin "age" 'echo SECRET-PLAIN' 'echo SECRET-PLAIN'
    "AGE-SECRET-KEY" | save -f ($root | path join "identity.txt")
    prepend-path-env $bin | merge { YGG_AGE_IDENTITY: ($root | path join "identity.txt") }
}

const PRIVATE_TOML = 'name = "m"
os = ["linux", "windows", "macos"]
[templates]
"p.tmpl" = { target = "~/priv/p", private = true }
[secret_files]
"s.age" = "~/priv/s"
'

# Deployed private template and secret file; returns their destinations
def setup-private-module [home: string]: nothing -> list<string> {
    let src = (make-module $home "m" $PRIVATE_TOML)
    "token\n" | save -f ($src | path join "p.tmpl")
    "ciphertext" | save -f ($src | path join "s.age")
    write-host $home ["m"]
    deploy-all $home
    let dests = [(expand-target-path "~/priv/p"), (expand-target-path "~/priv/s")]
    assert ($dests | all { |d| ($d | path type) == "file" })
    $dests
}

# Link-mode and copy-mode public templates, deployed
def setup-template-module [home: string]: nothing -> record {
    let src = (make-module $home "m" 'name = "m"
os = ["linux", "windows", "macos"]
[vars]
accent = "blue"
[templates]
"l.tmpl" = "~/l.conf"
"c.tmpl" = { target = "~/c.conf", mode = "copy" }
')
    "{{ accent }}\n" | save -f ($src | path join "l.tmpl")
    "{{ accent }}\n" | save -f ($src | path join "c.tmpl")
    write-host $home ["m"]
    deploy-all $home
    { src: $src, l: (expand-target-path "~/l.conf"), c: (expand-target-path "~/c.conf") }
}

# regression: #86
export def test_doctor_state_findings [] {
    for c in [
        { raw: '{broken', check: "state_corrupt", severity: "error" }
        { raw: '{"schema_version":9}', check: "state_schema_newer", severity: "error" }
        { raw: '{"links":{}}', check: "state_schema_outdated", severity: "warn" }
    ] {
        with-temp-ygg { |home|
            ensure-ygg-dirs $home
            let file = (state-file $home)
            $c.raw | save -f $file
            let r = (run-ygg "doctor" "--json")
            assert equal $r.exit_code 2 $r.stderr
            assert equal $r.stderr ""
            let f = ($r.stdout | from json)
            assert equal ($f | where check == $c.check | get severity) [$c.severity]
            assert equal (open --raw $file) $c.raw "doctor must not write state.json"
            if $c.check == "state_corrupt" {
                assert (($f | where check == $c.check | first).fix | str contains "state.json.bak")
            }
        }
    }
}

# regression: #86
export def test_doctor_fix_refuses_broken_state [] {
    for raw in ['{broken', '{"schema_version":9}'] {
        with-temp-ygg { |home|
            ensure-ygg-dirs $home
            $raw | save -f (state-file $home)
            let secrets = ($home | path join "secrets.toml")
            "" | save -f $secrets
            if $nu.os-info.family != "windows" { ^chmod 644 $secrets }
            with-env { YGG_MOCK_WINDOWS_INSECURE_ACL: (if $nu.os-info.family == "windows" { "1" } else { "" }) } {
                let r = (run-ygg "doctor" "--fix" "--yes" "--json")
                let out = ($r.stdout | from json)
                assert ($out.findings | any { |f| $f.check == "perm" }) $r.stdout
                assert equal ($out.fixed | get status | uniq) ["skipped"]
            }
            assert equal (open --raw (state-file $home)) $raw
            if $nu.os-info.family != "windows" {
                assert equal (ls -l $secrets | get 0.mode) "rw-r--r--"
            }
        }
    }
}

# regression: #85
export def test_doctor_secret_file_tools_and_keys [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let src = (make-module $home "m" 'name = "m"
os = ["linux", "windows", "macos"]
[secret_files]
"s.age" = "~/priv/s"
')
        "ciphertext" | save -f ($src | path join "s.age")
        write-host $home ["m"]
        let empty = ($home | path dirname | path join "empty-bin")
        mkdir $empty
        let no_path = (prepend-path-env $empty | columns | reduce -f {} { |k, acc| $acc | upsert $k [$empty] })
        with-env ($no_path | merge { YGG_AGE_IDENTITY: ($home | path join "absent.txt") }) {
            let f = (rows-of (run-doctor $home --sandbox $env.YGG_SANDBOX) "secret_file")
            assert equal ($f | get severity) ["error", "error"]
        }
        'name = "m"
os = ["linux", "windows", "macos"]
' | save -f ($src | path join "ygg.toml")
        with-env $no_path {
            assert equal (rows-of (run-doctor $home --sandbox $env.YGG_SANDBOX) "secret_file") []
        }
    }
}

# regression: #85
export def test_doctor_private_targets_permissions [] {
    with-temp-ygg { |home|
        with-env (age-env $home) {
            let dests = (setup-private-module $home)
            if $nu.os-info.family != "windows" {
                for d in $dests { ^chmod 644 $d }
            }
            with-env { YGG_MOCK_WINDOWS_INSECURE_ACL: (if $nu.os-info.family == "windows" { "1" } else { "" }) } {
                let f = (run-doctor $home --sandbox $env.YGG_SANDBOX)
                assert equal ($f | where check == "perm" | get target | where { |t| $t in $dests } | sort) ($dests | sort)
                assert equal (rows-of $f "template") []
            }
        }
    }
}

# regression: #84
export def test_doctor_template_host_edit_advice [] {
    with-temp-ygg { |home|
        let d = (setup-template-module $home)
        for dest in [$d.c, $d.l] {
            "mine\n" | save -f $dest
            let report = (run-doctor $home --sandbox $env.YGG_SANDBOX)
            let row = ($report | where { |r| ($r.check == "sync") and ($r.target == $dest) } | first)
            assert ($row.fix | str contains "ygg apply --force")
            assert (not ($row.fix | str contains "ygg save"))
        }
        assert equal (copy-sync-status (load-state $home) | where dest == $d.c | get status) ["template_modified"]
        let row = (modules-status $home | first)
        assert equal $row.links_ok false
        assert equal $row.pending_save 0
    }
}

# regression: #84
export def test_doctor_orphans_cover_new_sections [] {
    with-temp-ygg { |home|
        with-env (age-env $home) {
            let dests = (setup-private-module $home)
            "modules = []\n" | save -f ($home | path join "host.toml")
            let f = (run-doctor $home --sandbox $env.YGG_SANDBOX)
            assert equal ($f | where check == "state_orphan" | get target | sort) ($dests | sort)
            let before = (open --raw (state-file $home))
            let res = (doctor-fix $home $f --sandbox $env.YGG_SANDBOX)
            assert equal ($res | where check == "state_orphan" | get status | uniq) ["skipped"]
            assert ($dests | all { |p| ($p | path type) == "file" })
            assert equal (open --raw (state-file $home)) $before
        }
    }
}

# regression: #84
export def test_doctor_fix_keeps_deployed_templates [] {
    with-temp-ygg { |home|
        let d = (setup-template-module $home)
        "modules = []\n" | save -f ($home | path join "host.toml")
        let before = (open --raw (state-file $home))
        let res = (doctor-fix $home (run-doctor $home --sandbox $env.YGG_SANDBOX) --sandbox $env.YGG_SANDBOX)
        assert equal ($res | where check == "state_orphan" | get status | uniq) ["skipped"]
        assert equal (open --raw $d.l) "blue\n"
        assert equal (open --raw $d.c) "blue\n"
        assert equal (open --raw (state-file $home)) $before
    }
}

# regression: #84
export def test_doctor_template_problems_and_read_only [] {
    with-temp-ygg { |home|
        let d = (setup-template-module $home)
        let clean = (run-doctor $home --sandbox $env.YGG_SANDBOX)
        assert equal ($clean | where check in ["template", "sync", "link", "link_pending", "orphan_link"]) []
        "{{ nope }}\n" | save -f ($d.src | path join "c.tmpl")
        let before = (snapshot-tree ($home | path dirname))
        let r = (run-ygg "doctor" "--json")
        assert equal $r.stderr ""
        let rows = ($r.stdout | from json | where check == "template")
        assert equal ($rows | get severity) ["error"]
        assert (($rows | first).detail | str contains "nope")
        assert equal (snapshot-tree ($home | path dirname)) $before
    }
}

# regression: #84
export def test_doctor_add_preflight_checks_templates [] {
    with-temp-ygg { |home|
        setup-template-module $home | ignore
        let root = ($home | path dirname)
        let bad = ($root | path join "bad")
        mkdir $bad
        "name = \"bad\"\nos = [\"linux\", \"windows\", \"macos\"]\n[templates]\n\"b.tmpl\" = \"~/b.conf\"\n" | save -f ($bad | path join "ygg.toml")
        "{{ nope }}\n" | save -f ($bad | path join "b.tmpl")
        let r = (run-ygg "add" $bad "--skip-packages")
        assert ($r.exit_code != 0)
        assert ($r.stderr | str contains "nope") $r.stderr
        assert equal (open ($home | path join "host.toml") | get modules.name) ["m"]
    }
}
