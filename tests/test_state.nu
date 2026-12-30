# tests/test_state.nu
use std/assert
use ../src/state.nu *
use ../src/doctor.nu [read-windows-acl, is-windows-acl-insecure]
use ../src/link.nu [backup-with-notice]
use helpers.nu [with-temp-ygg, test-link-dir, stat-mode, write-mock-cli, prepend-path-env]

export def test_state_roundtrip_and_dirs [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        assert (($home | path join "modules" | path exists))
        assert (($home | path join ".state" | path exists))
        assert (($home | path join ".state" "backups" | path exists))
        assert (($home | path join ".state" "env" | path exists))

        let st = (load-state $home | upsert hashes { test_key: "abc" })
        save-state $home $st
        assert equal ((load-state $home).hashes.test_key) "abc"

        # Check default state structure
        let loaded = (load-state $home)
        assert ("links" in $loaded)
        assert ("copies" in $loaded)
        assert ("hashes" in $loaded)

        # Check detect-host-os
        let host_info = (detect-host-os)
        assert ($host_info.os in ["linux", "windows", "macos", "unix"])
        assert (($host_info.auto_scopes | length) > 0)

        # Check get-ygg-home under YGG_HOME
        assert equal (get-ygg-home) ($home | path expand)
    }
}

export def test_expand_target_path_with_sandbox_and_tokens [] {
    let sb = ($env.PWD | path join "fake-sb-check")
    let p = (expand-target-path "~/.config/niri" --sandbox $sb)
    assert equal $p ($sb | path join ".config" "niri")

    # Also verify token expansions with sandbox
    let p_appdata = (expand-target-path "$APPDATA/test" --sandbox $sb)
    assert equal $p_appdata ($sb | path join "AppData" "Roaming" "test")

    let p_local = (expand-target-path "$LOCALAPPDATA/test" --sandbox $sb)
    assert equal $p_local ($sb | path join "AppData" "Local" "test")

    let p_docs = (expand-target-path "$DOCUMENTS/test" --sandbox $sb)
    assert equal $p_docs ($sb | path join "Documents" "test")

    # Verify detect-host-os override
    with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
        let win_os = (detect-host-os)
        assert equal $win_os.os "windows"
        assert equal $win_os.distro "windows"
        assert ($win_os.auto_scopes | any { |s| $s == "windows" })
    }
}

export def test_backup_moves_regular_file_outside_config [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let victim = ($home | path join "fake-config.toml")
        "hello" | save -f $victim
        let bak = (backup-existing $home $victim)
        assert (not ($victim | path exists))
        assert ($bak | path exists)
        assert ($bak | str starts-with ($home | path join ".state" "backups"))
    }
}

export def test_assert_sandbox_home [] {
    let fake_home = ($env.PWD | path join "fake-ygg-home")
    let fake_sb = ($env.PWD | path join "fake-preview")

    # 1. No sandbox -> success
    with-env { YGG_SANDBOX: "", YGG_HOME: "" } {
        assert-sandbox-home ""
    }

    # 2. Sandbox provided, YGG_HOME set -> success
    with-env { YGG_SANDBOX: "", YGG_HOME: $fake_home } {
        assert-sandbox-home $fake_sb
    }

    # 3. YGG_SANDBOX in env, YGG_HOME set -> success
    with-env { YGG_SANDBOX: $fake_sb, YGG_HOME: $fake_home } {
        assert-sandbox-home ""
    }

    # 4. Sandbox provided, YGG_HOME empty -> error
    let err_arg = (try {
        with-env { YGG_SANDBOX: "", YGG_HOME: "" } {
            assert-sandbox-home $fake_sb
        }
        ""
    } catch { |e| $e.msg })
    assert ($err_arg | str contains "YGG_HOME")

    # 5. YGG_SANDBOX in env, YGG_HOME empty -> error
    let err_env = (try {
        with-env { YGG_SANDBOX: $fake_sb, YGG_HOME: "" } {
            assert-sandbox-home ""
        }
        ""
    } catch { |e| $e.msg })
    assert ($err_env | str contains "YGG_HOME")
}


export def test_to_win32_path_preserves_symlink_and_replaces_slashes [] {
    with-temp-ygg { |home|
        let real_dir = ($home | path join "real_dir")
        let link_dir = ($home | path join "lnk")
        mkdir $real_dir
        test-link-dir $real_dir $link_dir

        let win_p = (to-win32-path $link_dir)
        assert (not ($win_p | str contains "/"))
        assert ($win_p | str ends-with "\\lnk")
        assert (not ($win_p | str ends-with "\\real_dir"))
    }
}

export def test_host_lock_prevents_concurrent_runs_and_cleans_stale [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home

        # 1. Acquire lock creates file with expected metadata
        let lock_file = (acquire-host-lock $home "apply")
        assert ($lock_file | path exists) "Lock file must be created"
        let lock_content = (open $lock_file | from json)
        assert equal $lock_content.command "apply"
        assert equal $lock_content.pid $nu.pid

        # 2. Prevent concurrent runs: attempt to acquire by active process fails
        let res = (try { acquire-host-lock $home "add" } catch { |e| { err: ($e.msg? | default ($e | to nuon)) } })
        assert ($res.err? != null) "Expected lock conflict error"
        assert ($res.err | str contains "Host is locked by another ygg instance")

        # 3. Release lock removes lock file
        release-host-lock $lock_file
        assert (not ($lock_file | path exists)) "Lock file must be removed after release"

        # 4. Stale lock recovery: non-existent PID allows new acquire
        let stale_file = ($home | path join ".state" "host.lock")
        {
            pid: 99999999,
            timestamp: "2026-11-08T00:00:00Z",
            command: "stale_cmd"
        } | to json | save -f $stale_file
        assert ($stale_file | path exists)

        let new_lock = (acquire-host-lock $home "update")
        assert ($new_lock | path exists)
        let new_content = (open $new_lock | from json)
        assert equal $new_content.command "update"
        assert equal $new_content.pid $nu.pid
        release-host-lock $new_lock
        assert (not ($new_lock | path exists))

        # 5. --no-lock and YGG_NO_LOCK=1 bypass lock creation
        let no_lock_res = (acquire-host-lock $home "apply" --no-lock)
        assert equal $no_lock_res ""
        assert (not ($home | path join ".state" "host.lock" | path exists))

        with-env { YGG_NO_LOCK: "1" } {
            let env_no_lock = (acquire-host-lock $home "apply")
            assert equal $env_no_lock ""
            assert (not ($home | path join ".state" "host.lock" | path exists))
        }
    }
}

export def test_host_lock_is_exclusive_under_race [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let tests_dir = if ($env.FILE_PWD? != null) { $env.FILE_PWD } else if (($env.PWD | path join "tests") | path exists) { $env.PWD | path join "tests" } else { $env.PWD }
        let src = ($tests_dir | path join "../src" | path expand)
        let script = $"use state.nu *; try { acquire-host-lock '($home)' 'apply' | ignore; sleep 2sec; print WON } catch { print LOST }"
        let outs = (1..8 | par-each { |_| ^nu -I $src -c $script | complete | get stdout | str trim })
        assert equal ($outs | where { |o| $o == "WON" } | length) 1
    }
}

export def test_host_lock_foreign_live_pid_and_foreign_host [] {
    if $nu.os-info.family == "windows" { return }
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let lf = ($home | path join ".state" "host.lock")
        let me = (sys host | get hostname)
        { pid: 1, timestamp: "x", command: "apply", user: "root", host: $me } | to json | save -f $lf
        let r1 = (try { acquire-host-lock $home "apply"; "taken" } catch { "refused" })
        assert equal $r1 "refused"
        { pid: 2147483646, timestamp: "x", command: "apply", user: "u", host: "other-host" } | to json | save -f $lf
        let r2 = (try { acquire-host-lock $home "apply"; "taken" } catch { |e| $e.msg })
        assert ($r2 | str contains "other-host")
        { pid: 2147483646, timestamp: "x", command: "apply", user: "u", host: $me } | to json | save -f $lf
        let l3 = (acquire-host-lock $home "apply")
        assert equal (open $lf | from json | get pid) $nu.pid
        release-host-lock $l3
        assert (not ($lf | path exists))
    }
}

export def test_release_host_lock_ignores_foreign_owner [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let lf = ($home | path join ".state" "host.lock")
        { pid: 1, host: (sys host | get hostname) } | to json | save -f $lf
        release-host-lock $lf
        assert ($lf | path exists)
    }
}

export def test_journal_v2_states [] {
    with-temp-ygg { |home|
        assert equal (check-pending-journal $home).state "none"
        begin-journal-transaction $home { modules: [], env: { A: "secret-ish" } }
        let j = (open ($home | path join ".state" "journal.json"))
        assert equal $j.version 2
        assert ("plan" not-in ($j | columns))
        assert equal $j.pid $nu.pid
        assert equal (check-pending-journal $home).state "active"

        record-journal-step $home "packages" "COMMITTED"
        record-journal-step $home "links" "IN_PROGRESS"
        fail-journal-transaction $home "boom"
        let st = (check-pending-journal $home)
        assert equal $st.state "failed"
        assert equal $st.failed_step "links"
        assert equal $st.error "boom"

        commit-journal-transaction $home
        assert equal (check-pending-journal $home).state "none"
    }
}

export def test_journal_dead_pid_is_interrupted [] {
    with-temp-ygg { |home|
        begin-journal-transaction $home { modules: [] }
        let jf = ($home | path join ".state" "journal.json")
        open $jf | upsert pid 2147483646 | to json | save -f $jf
        assert equal (check-pending-journal $home).state "interrupted"
        "{\"timestamp\":\"x\",\"steps\":{}}" | save -f $jf     # v1
        assert equal (check-pending-journal $home).state "interrupted"
    }
}

export def test_rotate_backups_and_gc_state_hashes [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        # Создаем 25 фиктивных каталогов бэкапов
        # Даты относительно текущего момента: фиксированные устаревают по --max-age-days
        let now = (date now | date to-timezone "UTC")
        for i in 1..25 {
            let bid = (($now - ($i * 1min)) | format date "%Y%m%d_%H%M%S_%f")
            mkdir ($home | path join ".state" "backups" $bid)
        }
        let removed = (rotate-backups $home --max-count 20)
        assert (($removed | length) == 5) "Expected 5 old backups rotated"
        
        # Проверяем GC хэшей
        save-state $home { links: {}, copies: {}, hashes: { "pkg:keep": "hash1", "pkg:orphan": "hash2" } }
        let purged = (gc-state-hashes $home ["pkg:keep"] [])
        assert ($purged == 1) "Expected 1 orphan hash removed"
        let st = (load-state $home)
        assert ("pkg:orphan" not-in ($st.hashes | columns)) "Orphan hash must be purged"
    }
}

export def test_tests_have_no_literal_tmp_paths [] {
    let tests_dir = if ($env.FILE_PWD? != null) { $env.FILE_PWD } else if (($env.PWD | path join "tests") | path exists) { $env.PWD | path join "tests" } else { $env.PWD }
    let hits = (glob (($tests_dir | path join "*.nu") | str replace --all '\' '/') | each { |f|
        open --raw $f | lines | enumerate
        | where { |l| ($l.item | str contains '"/tmp/') and not ($l.item | str contains "str contains") }
        | each { |l| $"($f | path basename):($l.index + 1)" }
    } | flatten)
    assert equal $hits []
}

export def test_load_state_refuses_corrupted_file [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sf = ($home | path join ".state" "state.json")
        "{broken" | save -f $sf
        let r = (try { load-state $home; "loaded" } catch { |e| $e.msg })
        assert ($r | str contains "Cannot parse")
        assert equal (open --raw $sf) "{broken"
    }
}

export def test_save_state_keeps_bak [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        save-state $home { links: {}, copies: {}, hashes: { a: "1" }, packages: {} }
        save-state $home { links: {}, copies: {}, hashes: { a: "2" }, packages: {} }
        assert equal (open --raw ($home | path join ".state" "state.json.bak") | from json).hashes.a "1"
    }
}

export def test_gc_hashes_by_prefix [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        save-state $home { links: {}, copies: {}, packages: {}, hashes: {
            "pkg:cargo": "h", "pkg:pnpm": "h", "on_change:m:k": "h", "svc:systemd-user:x": "enabled",
            "setup:m:build.v2:x": "h", "setup:gone:k": "h", "legacy-key": "h" } }
        let n = (gc-state-hashes $home ["pkg:cargo"] ["m"])
        assert equal $n 4
        assert equal ((load-state $home).hashes | columns | sort) ["legacy-key", "pkg:cargo", "setup:m:build.v2:x"]
    }
}

export def test_non_integer_pid_in_journal_and_lock_does_not_throw [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let jfile = ($home | path join ".state" "journal.json")
        {
            version: 2, status: "in_progress", pid: "abc", started: "2026-11-08T00:00:00Z",
            plan_hash: "h", steps: { links: "IN_PROGRESS" }
        } | to json | save -f $jfile
        assert equal (check-pending-journal $home).state "interrupted"

        let lock = ($home | path join ".state" "host.lock")
        { pid: "not-a-pid", timestamp: "2026-11-08T00:00:00Z", command: "x" } | to json | save -f $lock
        let got = (acquire-host-lock $home "update")
        assert equal (open $got | from json | get pid) $nu.pid
        release-host-lock $got
    }
}

# regression: #10
export def test_backup_existing_groups_by_env_and_resolves_collisions [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let cfg = ($home | path join "cfg")
        mkdir $cfg
        let a = ($cfg | path join "a.conf")
        let b = ($cfg | path join "b.conf")
        "first-a" | save -f $a
        "first-b" | save -f $b

        let bid = "20261117_120000_000001"
        let bkp_a1 = (with-env { YGG_BACKUP_ID: $bid } { backup-existing $home $a })
        let bkp_b1 = (with-env { YGG_BACKUP_ID: $bid } { backup-existing $home $b })

        let run_dir = ($home | path join ".state" "backups" $bid)
        assert ($bkp_a1 | str starts-with $run_dir)
        assert ($bkp_b1 | str starts-with $run_dir)
        assert equal (open --raw $bkp_a1) "first-a"
        assert equal (open --raw $bkp_b1) "first-b"

        # Recreate a.conf and backup again into the same run id -> collision suffix .1
        "second-a" | save -f $a
        let bkp_a2 = (with-env { YGG_BACKUP_ID: $bid } { backup-existing $home $a })
        assert ($bkp_a2 != $bkp_a1)
        assert ($bkp_a2 | str ends-with ".1")
        assert equal (open --raw $bkp_a1) "first-a"
        assert equal (open --raw $bkp_a2) "second-a"

        let run = (read-backup-run $home $bid)
        assert equal $run.id $bid
        assert equal ($run.entries | length) 3
        assert equal ($run.entries | get target) [$a, $b, $a]

        # Explicit --backup-id overrides YGG_BACKUP_ID
        "third-a" | save -f $a
        let custom_bid = "20261117_120001_000002"
        let bkp_a3 = (with-env { YGG_BACKUP_ID: $bid } { backup-existing $home $a --backup-id $custom_bid })
        assert ($bkp_a3 | str starts-with ($home | path join ".state" "backups" $custom_bid))
    }
}

# regression: #10
export def test_rotate_backups_removes_json_index_and_orphans [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let bkp_root = ($home | path join ".state" "backups")
        for id in ["20261101_000000_000001", "20261102_000000_000001", "20261103_000000_000001"] {
            mkdir ($bkp_root | path join $id)
            { id: $id, created_at: "2026-11-01T00:00:00Z", entries: [] } | to json | save -f ($bkp_root | path join $"($id).json")
        }
        { id: "orphan", created_at: "2026-11-01T00:00:00Z", entries: [] } | to json | save -f ($bkp_root | path join "orphan.json")

        let removed = (rotate-backups $home --max-count=1 --max-age-days=0)
        assert equal ($removed | length) 2
        assert not (($bkp_root | path join "20261101_000000_000001.json") | path exists)
        assert not (($bkp_root | path join "20261102_000000_000001.json") | path exists)
        assert (($bkp_root | path join "20261103_000000_000001.json") | path exists)
        assert not (($bkp_root | path join "orphan.json") | path exists)
    }
}

# regression: #10
export def test_list_recent_backups_handles_indexed_legacy_and_orphan [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let bkp_root = ($home | path join ".state" "backups")
        mkdir ($bkp_root | path join "20261101_000000_000001")
        mkdir ($bkp_root | path join "20261102_000000_000001")
        let target_a = ($home | path join "a")
        let backup_b = ($home | path join "b")
        {
            id: "20261102_000000_000001"
            created_at: "2026-11-02T00:00:00Z"
            entries: [{ target: $target_a, backup: $backup_b, type: "file" }]
        } | to json | save -f ($bkp_root | path join "20261102_000000_000001.json")
        { id: "orphan", created_at: "2026-11-03T00:00:00Z", entries: [] } | to json | save -f ($bkp_root | path join "orphan.json")

        let recent = (list-recent-backups $home --limit 5)
        assert equal ($recent | length) 2
        assert equal $recent.0.id "20261102_000000_000001"
        assert equal $recent.0.legacy false
        assert equal $recent.0.targets [$target_a]
        assert equal $recent.1.id "20261101_000000_000001"
        assert equal $recent.1.legacy true
        assert equal $recent.1.targets []
    }
}

# regression: #10
export def test_rotate_backups_removes_orphans_when_no_dirs_exist [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let bkp_root = ($home | path join ".state" "backups")
        let orphan = ($bkp_root | path join "orphan.json")
        { id: "orphan", created_at: "2026-11-01T00:00:00Z", entries: [] } | to json | save -f $orphan

        let dry = (rotate-backups $home --dry-run)
        assert equal $dry []
        assert ($orphan | path exists)

        let removed = (rotate-backups $home)
        assert equal $removed []
        assert not ($orphan | path exists)
    }
}

# regression: #54
export def test_apply_steps_order_and_collect_service_trigger_keys [] {
    with-temp-ygg { |home|
        assert equal $APPLY_STEPS ["prune_packages", "packages", "templates", "links", "env", "secret_files", "setup", "services", "containers", "finalize"]
        begin-journal-transaction $home { modules: [] }
        let j = (open ($home | path join ".state" "journal.json"))
        assert equal ($j.steps | columns) $APPLY_STEPS

        # When both env and setup are PENDING and links is COMMITTED, fail-journal-transaction blames env first
        record-journal-step $home "prune_packages" "COMMITTED"
        record-journal-step $home "packages" "COMMITTED"
        record-journal-step $home "templates" "COMMITTED"
        record-journal-step $home "links" "COMMITTED"
        fail-journal-transaction $home "env exploded"
        assert equal (check-pending-journal $home).failed_step "env"

        let plan = {
            services: {
                systemd: {
                    user: {
                        reload_on_change: { "wb.service": ["config.jsonc"] },
                        restart_on_change: { "app.service": ["app.conf"] }
                    }
                }
            }
        }
        let active = (collect-active-hash-keys $plan)
        assert ("svc:systemd-user:wb.service:reload" in $active)
        assert ("svc:systemd-user:app.service:restart" in $active)
    }
}

# regression: #55
export def test_atomic_save_private_permissions_and_cleanup [] {
    with-temp-ygg { |home|
        let dest = ($home | path join "nested" "secret.txt")
        atomic-save $dest "top-secret" --private
        assert equal (open --raw $dest) "top-secret"
        assert equal (ls -a ($dest | path dirname) | where { |f| ($f.name | path basename) | str contains ".tmp." } | length) 0
        if ($nu.os-info.family != "windows") {
            assert equal (stat-mode $dest) "600"
        }

        # Non-private atomic-save creates file and leaves no temp files
        let plain = ($home | path join "plain.json")
        atomic-save $plain '{"ok":true}'
        assert equal (open --raw $plain) '{"ok":true}'
        assert equal (ls -a $home | where { |f| ($f.name | path basename) | str contains ".tmp." } | length) 0
    }
}

# regression: #55
export def test_restrict_file_access_whoami_fallback_and_empty_user [] {
    with-temp-ygg { |home|
        let bin = ($home | path join "mock-bin")
        let log = ($home | path join "icacls.log")
        let target = ($home | path join "priv.txt")
        "secret" | save -f $target

        # On real Windows System32/icacls.exe takes precedence over PATH .cmd mocks; run mock test on Unix with Windows FS override
        if ($nu.os-info.family == "windows") {
            assert (restrict-file-access $target)
            let acl = (read-windows-acl $target)
            assert $acl.ok $acl.err
            assert (not (is-windows-acl-insecure $acl.out)) $acl.out
            return
        }

        write-mock-cli $bin "icacls" $"printf '%s\\n' \"$*\" >> '($log)'" "exit /b 0"
        write-mock-cli $bin "whoami" "printf '%s\\n' 'DOMAIN\\alice'" "echo DOMAIN\\alice"
        let path_key = ($env | columns | where { |c| ($c | str lowercase) == "path" } | first)
        let sub_path = (($env | get $path_key) | prepend $bin | str join (char esep))

        # 1. Empty USERNAME/USER falls back to whoami and passes /grant:r DOMAIN\alice:F
        with-env ({ YGG_HOST_OS_OVERRIDE: "windows", USERNAME: "", USER: "" } | insert $path_key $sub_path) {
            assert (restrict-file-access $target)
        }
        let calls = (open --raw $log | lines)
        assert equal ($calls | length) 1
        assert ($calls.0 | str contains "/inheritance:r")
        assert ($calls.0 | str contains "/grant:r")
        assert ($calls.0 | str contains "DOMAIN\\alice:F")

        # 2. Empty whoami output must return false and NEVER invoke icacls /inheritance:r alone
        "" | save -f $log
        write-mock-cli $bin "whoami" "exit 0" "exit /b 0"
        with-env ({ YGG_HOST_OS_OVERRIDE: "windows", USERNAME: "", USER: "" } | insert $path_key $sub_path) {
            assert (not (restrict-file-access $target))
        }
        assert equal (open --raw $log | str trim) ""

        # 3. Failing icacls causes atomic-save --private to abort without creating dest or leaving .tmp.*
        let priv_dest = ($home | path join "never-written.env")
        write-mock-cli $bin "icacls" "exit 1" "exit /b 1"
        with-env ({ YGG_HOST_OS_OVERRIDE: "windows", USERNAME: "alice" } | insert $path_key $sub_path) {
            let failed = (try { atomic-save $priv_dest "SECRET=1" --private; false } catch { true })
            assert $failed "atomic-save --private must fail when restrict-file-access fails"
        }
        assert (not ($priv_dest | path exists))
        assert equal (ls -a $home | where { |f| ($f.name | path basename) | str contains ".tmp." } | length) 0
    }
}

# regression: #55
export def test_utc_timestamps_and_backup_id [] {
    with-temp-ygg { |home|
        let before = (date now | date to-timezone utc | format date "%Y%m%d_%H%M%S")
        let bid = (new-backup-id)
        let after = (date now | date to-timezone utc | format date "%Y%m%d_%H%M%S")
        let bid_sec = ($bid | str substring 0..14)
        assert (($bid_sec >= $before) and ($bid_sec <= $after)) $"Expected UTC backup id between ($before) and ($after), got ($bid)"

        let lock_file = (acquire-host-lock $home "apply")
        let lock_ts = ((open $lock_file | from json).timestamp | into datetime | date to-timezone utc)
        let lock_diff = (((date now | date to-timezone utc) - $lock_ts) | math abs)
        assert ($lock_diff < 30sec) $"Expected UTC lock timestamp within 30s, got ($lock_ts)"
        release-host-lock $lock_file

        begin-journal-transaction $home { modules: [] }
        let j_ts = ((open ($home | path join ".state" "journal.json")).started | into datetime | date to-timezone utc)
        let j_diff = (((date now | date to-timezone utc) - $j_ts) | math abs)
        assert ($j_diff < 30sec) $"Expected UTC journal timestamp within 30s, got ($j_ts)"
        commit-journal-transaction $home
    }
}

# regression: #55
export def test_acquire_host_lock_reports_hard_link_failure [] {
    if ($nu.os-info.family == "windows") { return }
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let bin = ($home | path join "mock-bin")
        write-mock-cli $bin "ln" "exit 1" "exit /b 1"
        let path_key = ($env | columns | where { |c| ($c | str lowercase) == "path" } | first)
        let sub_path = (($env | get $path_key) | prepend $bin | str join (char esep))
        let err = (with-env ({} | insert $path_key $sub_path) {
            try { acquire-host-lock $home "apply"; "" } catch { |e| $e.msg }
        })
        assert ($err | str contains "hard link creation failed") $"Unexpected error: ($err)"
        assert (not ($err | str contains "stale lock")) $"Should not blame stale lock: ($err)"
    }
}

# regression: #56
export def test_save_state_noop_and_journal_bak_snapshot [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let bak = ($home | path join ".state" "state.json.bak")
        let s1 = { links: {}, copies: {}, hashes: { a: "1" }, packages: {}, acks: {}, containers: [] }
        save-state $home $s1
        assert (not ($bak | path exists))
        # Saving identical state must be a no-op and must not create state.json.bak
        save-state $home $s1
        assert (not ($bak | path exists))

        # Starting a journal snapshots state.json.bak once before mutations
        begin-journal-transaction $home { modules: [] } | ignore
        assert ($bak | path exists)
        assert equal (open --raw $bak | from json).hashes.a "1"

        # Multiple phase saves during the active journal must NOT overwrite state.json.bak
        save-state $home ($s1 | upsert hashes { a: "2" })
        save-state $home ($s1 | upsert hashes { a: "3" })
        assert equal (open --raw $bak | from json).hashes.a "1"

        # After commit, standalone save-state resumes rotating state.json.bak
        commit-journal-transaction $home
        save-state $home ($s1 | upsert hashes { a: "4" })
        assert equal (open --raw $bak | from json).hashes.a "3"
    }
}

# regression: #56
export def test_journal_restricts_once_and_skips_record_step_icacls [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let log_file = ($home | path join "restrict.log")
        let count_calls = { ||
            if ($log_file | path exists) {
                open --raw $log_file | lines | where { |l| ($l | str trim) != "" } | length
            } else {
                0
            }
        }
        with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_ICACLS_LOG: $log_file } {
            begin-journal-transaction $home { modules: [] } | ignore
            assert equal (do $count_calls) 1 "expected 1 restrict-file-access call in begin-journal-transaction"
            record-journal-step $home "packages" "IN_PROGRESS"
            record-journal-step $home "packages" "COMMITTED"
            record-journal-step $home "links" "IN_PROGRESS"
            assert equal (do $count_calls) 1 "expected 0 restrict-file-access calls in record-journal-step"
            fail-journal-transaction $home "boom"
            assert equal (do $count_calls) 2 "expected 1 restrict-file-access call in fail-journal-transaction"
        }
    }
}

# regression: #56
export def test_resolve_documents_dir_uses_env_cache [] {
    with-temp-ygg { |home|
        let docs = ($home | path join "CustomDocs")
        let bin = ($home | path join "mock-bin")
        let log = ($home | path join "pwsh-called.log")
        write-mock-cli $bin "pwsh" $"echo called >> '($log)'; exit 1" $"echo called>>\"($log)\"\r\nexit /b 1"
        write-mock-cli $bin "powershell" $"echo called >> '($log)'; exit 1" $"echo called>>\"($log)\"\r\nexit /b 1"
        let path_key = ($env | columns | where { |c| ($c | str lowercase) == "path" } | first)
        let sub_path = (($env | get $path_key) | prepend $bin | str join (char esep))
        with-env ({ YGG_DOCUMENTS_DIR: $docs } | insert $path_key $sub_path) {
            assert equal (resolve-documents-dir) $docs
        }
        assert (not ($log | path exists)) "resolve-documents-dir must not spawn pwsh/powershell when YGG_DOCUMENTS_DIR is set"
    }
}

export def test_state_dual_import_facade_and_directory [] {
    with-temp-ygg { |home|
        let tests_dir = if ($env.FILE_PWD? != null) { $env.FILE_PWD } else if (($env.PWD | path join "tests") | path exists) { $env.PWD | path join "tests" } else { $env.PWD }
        let src_dir = ($tests_dir | path join "../src" | path expand)
        let expected_cmds = [
            "get-ygg-home" "assert-sandbox-home" "ensure-ygg-dirs" "fs-windows" "detect-host-os"
            "resolve-documents-dir" "expand-target-path" "has-wildcard" "resolve-dir-path" "to-win32-path"
            "load-state" "save-state" "restrict-file-access" "stage-atomic-file" "atomic-save"
            "gc-state-hashes" "collect-active-hash-keys"
            "default-state" "inspect-state-file" "normalize-state" "migrate-state-file"
            "check-process-alive" "acquire-host-lock" "release-host-lock"
            "begin-journal-transaction" "record-journal-step" "fail-journal-transaction"
            "commit-journal-transaction" "check-pending-journal"
            "new-backup-id" "backup-existing" "read-backup-run" "list-recent-backups" "rotate-backups"
        ]
        for import_spec in ["state.nu" "state"] {
            let script = $"use ($import_spec) *; let cmds = \(scope commands | where type == 'custom' | get name\); { home: \(get-ygg-home\), steps: $APPLY_STEPS, os: \(detect-host-os\).os, cmds: $cmds } | to json"
            let res = (^nu -I $src_dir -c $script | complete)
            assert equal $res.exit_code 0 $"Dual import '($import_spec)' failed: ($res.stderr)"
            let out = ($res.stdout | from json)
            assert equal $out.home ($home | path expand)
            assert equal $out.steps $APPLY_STEPS
            assert ($out.os in ["linux", "windows", "macos", "unix"])
            for cmd in $expected_cmds {
                assert ($cmd in $out.cmds) $"Missing export '($cmd)' via 'use ($import_spec) *'"
            }
        }
    }
}

export def test_state_and_expand_non_ascii_path_with_spaces [] {
    with-temp-ygg { |home|
        let nested_home = ($home | path join "папка тест" "ygg")
        let nested_sb = ($home | path join "папка тест" "дом")
        mkdir $nested_home $nested_sb
        ensure-ygg-dirs $nested_home

        let expanded = (expand-target-path "~/.config/приложение/cfg.toml" --sandbox $nested_sb)
        assert equal $expanded ($nested_sb | path join ".config" "приложение" "cfg.toml")

        let st = (load-state $nested_home | upsert hashes { "ключ пробел": "abc123" })
        save-state $nested_home $st
        assert equal ((load-state $nested_home).hashes | get "ключ пробел") "abc123"

        let target = ($nested_sb | path join "файл.txt")
        "содержимое" | save -f $target
        let bkp = (backup-existing $nested_home $target --backup-id "nonascii")
        assert ($bkp | path exists)
        assert equal (open --raw $bkp) "содержимое"
    }
}

# regression: #86
export def test_state_v0_read_is_pure [] {
    with-temp-ygg { |home|
        mkdir ($home | path join ".state")
        let f = ($home | path join ".state" "state.json")
        '{"links":{},"hashes":{"env":"h"}}' | save -f $f
        let before = (open --raw $f)
        let st = (load-state $home)
        assert equal $st.schema_version 1
        assert equal $st.templates {}
        assert equal $st.secret_files {}
        assert equal $st.hashes.env "h"
        assert equal (open --raw $f) $before
        assert equal (inspect-state-file $home).status "outdated"
    }
}

# regression: #86
export def test_migrate_state_file_writes_v1_and_bak [] {
    with-temp-ygg { |home|
        mkdir ($home | path join ".state")
        let f = ($home | path join ".state" "state.json")
        '{"links":{}}' | save -f $f
        assert (migrate-state-file $home)
        assert equal (open $f).schema_version 1
        assert equal (open --raw ($home | path join ".state" "state.json.bak")) '{"links":{}}'
        assert (not (migrate-state-file $home)) "second call is a no-op"
    }
}

# regression: #86
export def test_inspect_state_file_statuses [] {
    with-temp-ygg { |home|
        assert equal (inspect-state-file $home).status "missing"
        mkdir ($home | path join ".state")
        let f = ($home | path join ".state" "state.json")
        for c in [
            { raw: '{broken', status: "corrupt" }
            { raw: '[1]', status: "corrupt" }
            { raw: '{"schema_version":"1"}', status: "corrupt" }
            { raw: '{"schema_version":1}', status: "ok" }
            { raw: '{"schema_version":2}', status: "newer" }
        ] {
            $c.raw | save -f $f
            assert equal (inspect-state-file $home).status $c.status $c.raw
        }
        let err = (try { load-state $home; "" } catch { |e| $e.msg })
        assert ($err | str contains "newer ygg")
        assert ($err | str contains "ygg self-update")
    }
}

export def test_atomic_save_binary_roundtrip [] {
    with-temp-ygg { |home|
        let f = ($home | path join "k.bin")
        atomic-save $f 0x[ff 00 0d 0a 41] --private
        assert equal (open --raw $f | into binary) 0x[ff 00 0d 0a 41]
    }
}

export def test_journal_idle_steps_are_committed [] {
    with-temp-ygg { |home|
        begin-journal-transaction $home {} --idle-steps ["links", "env"] | ignore
        let j = (open ($home | path join ".state" "journal.json"))
        assert equal $j.steps.links "COMMITTED"
        assert equal $j.steps.templates "PENDING"
    }
}

# regression: #86
export def test_default_and_normalized_state_shape [] {
    with-temp-ygg { |home|
        let d = (default-state)
        assert equal $d { schema_version: 1, links: {}, copies: {}, hashes: {}, packages: {}, acks: {}, containers: [], templates: {}, secret_files: {} }
        assert equal (load-state $home) $d
        assert equal (normalize-state {}) $d
    }
}

# regression: #86
export def test_non_integer_schema_version_is_corrupt_on_load [] {
    with-temp-ygg { |home|
        mkdir ($home | path join ".state")
        let f = ($home | path join ".state" "state.json")
        '{"schema_version":"1"}' | save -f $f
        let err = (try { load-state $home; "" } catch { |e| $e.msg })
        assert ($err | str contains "Cannot parse")
        assert (not (migrate-state-file $home))
        assert equal (open --raw $f) '{"schema_version":"1"}'
    }
}

export def test_private_backup_restricts_moved_file [] {
    with-temp-ygg { |home|
        let log = ($home | path join "icacls.log")
        let a = ($home | path join "a.txt")
        let b = ($home | path join "b.txt")
        let c = ($home | path join "c.txt")
        for f in [$a $b $c] { "x" | save -f $f }
        with-env { YGG_MOCK_ICACLS_LOG: $log } {
            let ba = (backup-existing $home $a --private)
            let bb = (backup-with-notice $home $b --private)
            backup-existing $home $c | ignore
            let restricted = (open --raw $log | lines | where { |l| $l starts-with "restrict:" and ($l | str ends-with ".txt") })
            assert equal $restricted [$"restrict:($ba)", $"restrict:($bb)"]
        }
    }
}

export def test_documents_dir_from_registry_without_powershell [] {
    with-temp-ygg { |home|
        let bin = ($home | path join "mock-bin")
        let ps_log = ($home | path join "ps-called.log")
        for name in ["pwsh" "powershell"] {
            write-mock-cli $bin $name $"echo called >> '($ps_log)'; exit 1" $"echo called>>\"($ps_log)\"\r\nexit /b 1"
        }
        with-env (prepend-path-env $bin | merge { YGG_MOCK_DOCUMENTS_REG: "%YGG_T_BASE%\\Docs", YGG_T_BASE: $home }) {
            assert equal (resolve-documents-dir) $"($home)\\Docs"
        }
        assert equal ($ps_log | path exists) false
    }
}
