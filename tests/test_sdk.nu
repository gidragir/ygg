use std/assert
use ../src/state.nu *
use ../src/manifest.nu *
use ../src/link.nu *
use ../src/sdk.nu *
use ../src/doctor.nu [read-windows-acl, is-windows-acl-insecure]
use helpers.nu [with-temp-ygg, test-link-dir, test-dangling-link, write-mock-cli, assert-restricted, prepend-path-env, make-module, write-host]

export def test_onchange_skips_recovers_missing_target_and_rolls_back_on_error [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "m")
        mkdir $mod_dir
        let src = ($mod_dir | path join "cfg.yaml")
        let out = ($home | path join "built.yaml")
        "v1" | save -f $src

        with-env { YGG_HOME: $home, YGG_MODULE_DIR: $mod_dir, YGG_FORCE: "false" } {
            # 1. First run executes
            let r1 = (onchange "build" ["cfg.yaml"] --target $out { cp $src $out })
            assert equal $r1 true
            assert ($out | path exists)

            # 2. Second run skips
            let r2 = (onchange "build" ["cfg.yaml"] --target $out { cp $src $out })
            assert equal $r2 false

            # 3. Deleted target triggers self-healing re-run
            rm $out
            let r3 = (onchange "build" ["cfg.yaml"] --target $out { cp $src $out })
            assert equal $r3 true
            assert ($out | path exists)

            # 4. Failing block does NOT record new hash
            "v2" | save -f $src
            let failed = (try { onchange "build" ["cfg.yaml"] { error make { msg: "boom" } }; false } catch { true })
            assert $failed
            let r4 = (onchange "build" ["cfg.yaml"] { cp $src $out })
            assert equal $r4 true
        }
    }
}

export def test_onchange_force_flag_triggers_execution [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "m")
        mkdir $mod_dir
        let src = ($mod_dir | path join "cfg.yaml")
        let out = ($home | path join "built.yaml")
        "hello" | save -f $src

        with-env { YGG_HOME: $home, YGG_MODULE_DIR: $mod_dir, YGG_FORCE: "false" } {
            let r1 = (onchange "forced_task" ["cfg.yaml"] --target $out { cp $src $out })
            assert equal $r1 true

            # Second call without force skips
            let r2 = (onchange "forced_task" ["cfg.yaml"] --target $out { cp $src $out })
            assert equal $r2 false
        }

        # Second call with YGG_FORCE=true forces re-run even with same hash and target existing
        with-env { YGG_HOME: $home, YGG_MODULE_DIR: $mod_dir, YGG_FORCE: "true" } {
            let r3 = (onchange "forced_task" ["cfg.yaml"] --target $out { cp $src $out })
            assert equal $r3 true
        }
    }
}

export def test_onchange_external_failure_does_not_record_hash [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "m")
        mkdir $mod_dir
        let src = ($mod_dir | path join "cfg.yaml")
        "v1" | save -f $src

        with-env { YGG_HOME: $home, YGG_MODULE_DIR: $mod_dir, YGG_FORCE: "false" } {
            let failed = (try { onchange "k" ["cfg.yaml"] { ^false }; false } catch { true })
            assert $failed
            let r = (onchange "k" ["cfg.yaml"] { })
            assert equal $r true
        }
    }
}

export def test_merge_json_missing_and_symlink_target [] {
    with-temp-ygg { |home|
        let frag = ($home | path join "plugins.json")
        let dummy = ($home | path join "dummy.json")
        let live = ($home | path join "gemini/config.json")
        '{"plugins":{"a":true},"ui":{"font":14}}' | save -f $frag
        '{"session":"secret-token","ui":{"theme":"dark"}}' | save -f $dummy
        mkdir ($live | path dirname)
        if ($nu.os-info.family == "windows") {
            let win_live = ($live | path expand -n | str replace --all "/" "\\")
            let win_dummy = ($dummy | path expand -n | str replace --all "/" "\\")
            let res = (^cmd /c mklink $win_live $win_dummy | complete)
            if $res.exit_code != 0 {
                # Non-Admin Windows without Developer Mode cannot create file symlinks
                return
            }
        } else {
            ^ln -s $dummy $live
        }

        merge-json $frag $live --mode "0600"
        assert equal (($live | path type)) "file"
        assert-restricted $live
        let res = (open $live)
        assert equal $res.plugins.a true
        assert equal $res.ui.font 14
        assert equal $res.session "secret-token"
        assert equal $res.ui.theme "dark"
    }
}

export def test_merge_json_missing_and_empty_target [] {
    with-temp-ygg { |home|
        let frag = ($home | path join "fragment.json")
        let missing_dest = ($home | path join "deep/nested/config.json")
        let empty_dest = ($home | path join "deep/nested/empty.json")
        '{"feature":{"enabled":true}}' | save -f $frag

        # 1. Target is completely missing (should create parent directories and write file)
        merge-json $frag $missing_dest --mode "0600"
        assert equal (($missing_dest | path type)) "file"
        let res1 = (open $missing_dest)
        assert equal $res1.feature.enabled true

        # 2. Target is an empty (0-byte) file
        "" | save -f $empty_dest
        assert equal (ls -D $empty_dest | get 0.size) 0b
        merge-json $frag $empty_dest --mode "0600"
        assert equal (($empty_dest | path type)) "file"
        let res2 = (open $empty_dest)
        assert equal $res2.feature.enabled true
    }
}

export def test_merge_json_invalid_host_json_is_preserved [] {
    with-temp-ygg { |home|
        let frag = ($home | path join "frag.json")
        let dest = ($home | path join "dest.json")
        '{"foo":"bar"}' | save -f $frag
        "{broken" | save -f $dest
        let failed = (try { merge-json $frag $dest; false } catch { true })
        assert $failed
        assert equal (open --raw $dest) "{broken"
    }
}

export def test_merge_json_non_record_host_json_is_preserved [] {
    with-temp-ygg { |home|
        let frag = ($home | path join "frag.json")
        let dest = ($home | path join "dest.json")
        '{"foo":"bar"}' | save -f $frag
        "[1,2]" | save -f $dest
        let failed = (try { merge-json $frag $dest; false } catch { true })
        assert $failed
        assert equal (open --raw $dest) "[1,2]"
    }
}

export def test_merge_json_dangling_symlink_becomes_file [] {
    with-temp-ygg { |home|
        let frag = ($home | path join "frag.json")
        let dest = ($home | path join "dest.json")
        '{"feature":{"enabled":true}}' | save -f $frag
        test-dangling-link ($home | path join "nonexistent-ygg-x") $dest
        merge-json $frag $dest
        assert equal ($dest | path type) "file"
        let res = (open $dest)
        assert equal $res.feature.enabled true
    }
}

export def test_merge_json_leaves_no_temp_files [] {
    with-temp-ygg { |home|
        let frag = ($home | path join "frag.json")
        let dest = ($home | path join "dest.json")
        '{"ui":{"theme":"dark"}}' | save -f $frag
        merge-json $frag $dest --mode "0600"
        assert equal (ls -a ($dest | path dirname) | where { |it| ($it.name | path basename) =~ 'tmp' } | length) 0
        assert-restricted $dest
    }
}

export def test_export_secrets_soft_skip_and_filtering [] {
    with-temp-ygg { |home|
        let dest = ($home | path join ".hermes" ".env")

        # 1. secrets.toml does not exist -> soft skip without error
        export-secrets $dest --keys ["TOKEN"]
        assert not ($dest | path exists)

        # 2. secrets.toml exists with special characters
        let secrets_file = ($home | path join "secrets.toml")
        "[env]\nAPI_KEY = \"sk-12345\"\nTOKEN = \"pa$$w0rd=\\\"x\\\"&y=1\"\nK = \"it's\"\nP = \"a\\\\b\"\nUNUSED = \"skip-me\"\n" | save -f $secrets_file

        # Filter by keys
        export-secrets $dest --keys ["API_KEY", "TOKEN", "K", "P"]
        assert ($dest | path exists)
        assert-restricted $dest
        let content = (open --raw $dest)
        assert ($content | str contains "API_KEY='sk-12345'")
        assert ($content | str contains "TOKEN='pa$$w0rd=\"x\"&y=1'")
        assert ($content | str contains "K='it\\'s'")
        assert ($content | str contains "P='a\\\\b'")
        assert not ($content | str contains "UNUSED")
    }
}

export def test_run_module_setup_subprocess_and_env [] {
    with-temp-ygg { |home|
        let mod_dir = ($home | path join "modules" "demo")
        mkdir $mod_dir
        let marker = ($home | path join "setup_done.json")

        let script = ('use sdk.nu *
let mod_cfg = ($env.YGG_MOD_CONFIG | from json)
let scopes = ($env.YGG_SCOPES | from json)
{
    home: $env.YGG_HOME,
    mod_dir: $env.YGG_MODULE_DIR,
    theme: $mod_cfg.theme,
    scopes: $scopes,
    dry_run: $env.YGG_DRY_RUN
} | to json | save -f ' + "'" + $marker + "'" + "\n")
        $script | save -f ($mod_dir | path join "setup.nu")

        let mod_plan = {
            name: "demo",
            dir: $mod_dir,
            config: { theme: "catppuccin" },
            scopes: ["linux", "pc"],
            has_setup: true,
            setup: { dry_run_safe: true }
        }

        run-module-setup $home $mod_plan --dry-run
        assert ($marker | path exists)
        let res = (open $marker)
        assert equal $res.home $home
        assert equal $res.mod_dir $mod_dir
        assert equal $res.theme "catppuccin"
        assert equal $res.scopes ["linux", "pc"]
        assert equal $res.dry_run "true"

        # Failing setup.nu raises error
        let fail_script = "error make { msg: 'setup fatal error' }"
        $fail_script | save -f ($mod_dir | path join "setup.nu")
        let failed = (try { run-module-setup $home $mod_plan; false } catch { true })
        assert $failed
    }
}

export def test_sdk_functions_respect_ygg_dry_run [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "m")
        mkdir $mod_dir
        let src = ($mod_dir | path join "cfg.yaml")
        let out = ($home | path join "built.yaml")
        let frag = ($mod_dir | path join "frag.json")
        let dest_json = ($home | path join "target.json")
        let dest_env = ($home | path join ".env")
        "v1" | save -f $src
        '{"a": 1}' | save -f $frag
        "[env]\nAPI_KEY = \"sec\"\n" | save -f ($home | path join "secrets.toml")

        with-env { YGG_HOME: $home, YGG_MODULE_DIR: $mod_dir, YGG_DRY_RUN: "true", YGG_FORCE: "false" } {
            let r_dry = (onchange "build_dry" ["cfg.yaml"] { cp $src $out } --target $out)
            assert equal $r_dry false
            assert (not ($out | path exists))
            assert equal ((load-state $home).hashes | get -o "build_dry" | default "") ""

            merge-json $frag $dest_json
            assert (not ($dest_json | path exists))

            export-secrets $dest_env --keys ["API_KEY"]
            assert (not ($dest_env | path exists))
        }

        # Последующий реальный запуск выполняет onchange
        with-env { YGG_HOME: $home, YGG_MODULE_DIR: $mod_dir, YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            let r_real = (onchange "build_dry" ["cfg.yaml"] { cp $src $out } --target $out)
            assert equal $r_real true
            assert ($out | path exists)
        }
    }
}

export def test_onchange_wildcard_pattern_does_not_call_path_exists_on_glob [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "m")
        mkdir ($mod_dir | path join "cfg")
        "a: 1\n" | save -f ($mod_dir | path join "cfg" "one.yaml")
        with-env { YGG_HOME: $home, YGG_MODULE_DIR: $mod_dir, YGG_FORCE: "false" } {
            let r1 = (onchange "globs" ["cfg/*.yaml", "nonexistent/*.yaml"] { })
            assert equal $r1 true
            let r2 = (onchange "globs" ["cfg/*.yaml", "nonexistent/*.yaml"] { })
            assert equal $r2 false
        }
    }
}

export def test_export_secrets_warns_on_missing_requested_keys [] {
    with-temp-ygg { |home|
        let dest = ($home | path join ".env")
        "[env]\nPRESENT_KEY = \"val123\"\nEMPTY_KEY = \"\"\n" | save -f ($home | path join "secrets.toml")
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let res = (with-env { YGG_HOME: $home } {
            ^nu $ygg_bin export-secrets $dest --keys "PRESENT_KEY,EMPTY_KEY,MISSING_KEY" | complete
        })
        assert equal $res.exit_code 0
        assert ($res.stderr | str contains "EMPTY_KEY")
        assert ($res.stderr | str contains "MISSING_KEY")
        assert (not ($res.stderr | str contains "val123"))
        let written = (open --raw $dest)
        assert ($written | str contains "PRESENT_KEY='val123'")
    }
}

export def test_safe_link_backs_up_real_dir_and_preserves_relative_src [] {
    if $nu.os-info.family == "windows" { return }
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let plugins = ($sb | path join ".hermes" "plugins")
        let plugins2 = ($sb | path join ".hermes" "plugins2")
        mkdir $plugins $plugins2
        "p\n" | save -f ($plugins | path join "p.py")
        let dest = ($sb | path join ".hermes" "profiles" "coder" "plugins")
        mkdir $dest
        "host data\n" | save -f ($dest | path join "local.txt")
        let backups = ($home | path join ".state" "backups")

        with-env { YGG_HOME: $home } {
            # 1. Dry-run: nothing on disk changes
            with-env { YGG_DRY_RUN: "true" } {
                safe-link "../../plugins" "~/.hermes/profiles/coder/plugins"
            }
            assert equal ($dest | path type) "dir"
            assert equal (open --raw ($dest | path join "local.txt")) "host data\n"
            assert (ls $backups | is-empty)

            # 2. Real directory: moved to backups, replaced by a link with the literal relative target
            safe-link "../../plugins" "~/.hermes/profiles/coder/plugins"
            assert equal ($dest | path type) "symlink"
            assert equal (ls -lD $dest | get 0.target) "../../plugins"
            assert (not ($plugins | path join "plugins" | path exists))
            assert ($dest | path join "p.py" | path exists)
            let saved = (glob (($backups | path join "**" "local.txt") | str replace --all '\' '/'))
            assert equal ($saved | length) 1
            assert equal (open --raw ($saved | first)) "host data\n"

            # 3. Repeated call is a no-op (same inode)
            let inode1 = (ls -lD $dest | get 0.inode)
            safe-link "../../plugins" "~/.hermes/profiles/coder/plugins"
            assert equal (ls -lD $dest | get 0.inode) $inode1
            assert equal (glob (($backups | path join "**" "local.txt") | str replace --all '\' '/') | length) 1

            # 4. A different target replaces the link (no nested link inside the old target)
            safe-link "../../plugins2" "~/.hermes/profiles/coder/plugins"
            assert equal (ls -lD $dest | get 0.target) "../../plugins2"
            assert (not ($plugins2 | path join "plugins2" | path exists))
            assert ($plugins | path join "p.py" | path exists)

            # 5. Missing source is an error and creates nothing
            let other = ($sb | path join ".hermes" "profiles" "gemini" "plugins")
            let err = (try { safe-link "../../nope" "~/.hermes/profiles/gemini/plugins"; "ok" } catch { |e| $e.msg })
            assert ($err | str contains "does not exist")
            assert (($other | path type) == null)

            # 6. Dry-run over an existing different link changes nothing
            with-env { YGG_DRY_RUN: "true" } {
                safe-link "../../plugins" "~/.hermes/profiles/coder/plugins"
            }
            assert equal (ls -lD $dest | get 0.target) "../../plugins2"
        }

        # 7. Static check: no recursive deletion in the SDK
        assert (not (open --raw ($env.FILE_PWD | path join "../src/sdk.nu") | str contains "rm -rf"))
    }
}

# Plan -> ops -> apply-links -> run-link-hooks, like `ygg apply` does (no package / setup steps)
def apply-with-hooks [home: string, sb: string, --force, --dry-run]: nothing -> list {
    let plan = (resolve-effective-plan $home)
    let resolved = (resolve-link-targets $plan --sandbox $sb)
    let ops = (compute-link-ops $home $resolved --force=$force --sandbox $sb)
    if not $dry_run {
        apply-links $home $plan --force=$force --sandbox $sb | ignore
    }
    run-link-hooks $home $resolved.targets $ops --dry-run=$dry_run --force=$force --sandbox $sb --modules=$plan.modules
}

def hook-log [log: string]: nothing -> list<string> {
    if ($log | path exists) { open --raw $log | lines | where { |l| $l | str starts-with "hook: " } } else { [] }
}

export def test_run_link_hooks_lifecycle_dedup_and_failure_recovery [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let log = ($home | path join "pkg.log")
        let mod_src = ($home | path dirname | path join "hook-mod")
        mkdir ($mod_src | path join "cfg" "dir")
        for f in ["a.conf", "b.conf", "c.conf", "x.conf"] {
            $"($f)\n" | save -f ($mod_src | path join "cfg" $f)
        }
        "d1\n" | save -f ($mod_src | path join "cfg" "dir" "inner.conf")
        'name = "hm"
os = ["linux", "windows", "macos"]
[links."cfg/a.conf"]
target = "~/.config/hm/a.conf"
on_change = "reload-a"
[links."cfg/b.conf"]
target = "~/.config/hm/b.conf"
on_change = "reload-shared"
[links."cfg/c.conf"]
target = "~/.config/hm/c.conf"
on_change = "reload-shared"
[links."cfg/x.conf"]
target = "~/.config/hm/x.conf"
on_change = "reload-excluded"
[links."cfg/dir"]
target = "~/.config/hm/dir"
on_change = "reload-dir"
' | save -f ($mod_src | path join "ygg.toml")
        test-link-dir $mod_src ($home | path join "modules" "hm")
        "[[modules]]\nname = \"hm\"\nexclude = [\"cfg/x.conf\"]\n" | save -f ($home | path join "host.toml")
        let hkey = { |k| "on_change:hm:" + $k }
        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }

        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr, YGG_MOCK_PKG_LOG: $log } {
            # 1. First run: every hook fires once, the shared command once for two keys
            let r1 = (apply-with-hooks $home $sb)
            assert equal (hook-log $log | sort) ["hook: reload-a", "hook: reload-dir", "hook: reload-shared"]
            assert ($r1 | all { |r| $r.status == "ok" })
            let shared = ($r1 | where cmd == "reload-shared" | first)
            assert equal ($shared.keys | sort) ["cfg/b.conf", "cfg/c.conf"]
            let h1 = (load-state $home).hashes
            for k in ["cfg/a.conf", "cfg/b.conf", "cfg/c.conf", "cfg/dir"] {
                assert ((($h1 | get -o (do $hkey $k) | default "")) != "")
            }
            # Excluded link: no hook, no hash
            assert equal ($h1 | get -o (do $hkey "cfg/x.conf")) null
            assert (not ($sb | path join ".config" "hm" "x.conf" | path exists))

            # 2. No change -> nothing runs
            let r2 = (apply-with-hooks $home $sb)
            assert equal $r2 []
            assert equal (hook-log $log | length) 3

            # 3. One of two keys of the shared command changes -> runs once, both hashes recorded
            "b2\n" | save -f ($mod_src | path join "cfg" "b.conf")
            let r3 = (apply-with-hooks $home $sb)
            assert equal ($r3 | get cmd) ["reload-shared"]
            assert equal (hook-log $log | last) "hook: reload-shared"
            assert equal (hook-log $log | length) 4
            let h3 = (load-state $home).hashes
            assert ((($h3 | get (do $hkey "cfg/b.conf"))) != ($h1 | get (do $hkey "cfg/b.conf")))

            # 4. A file deep inside a directory link changes -> its hook runs
            "d2\n" | save -f ($mod_src | path join "cfg" "dir" "inner.conf")
            assert equal (apply-with-hooks $home $sb | get cmd) ["reload-dir"]

            # 5. A LINK op on the key fires the hook even without content changes
            rm ($sb | path join ".config" "hm" "a.conf")
            assert equal (apply-with-hooks $home $sb | get cmd) ["reload-a"]

            # 6. Failing hook: no exception, status failed, hash kept, retried next run
            "a2\n" | save -f ($mod_src | path join "cfg" "a.conf")
            let h_before = ((load-state $home).hashes | get (do $hkey "cfg/a.conf"))
            let r6 = (with-env { YGG_MOCK_HOOK_FAIL: "reload-a" } { apply-with-hooks $home $sb })
            assert equal ($r6 | length) 1
            assert equal ($r6 | first | get status) "failed"
            assert (($r6 | first | get stderr) != "")
            assert equal ((load-state $home).hashes | get (do $hkey "cfg/a.conf")) $h_before
            let r7 = (apply-with-hooks $home $sb)
            assert equal ($r7 | get cmd) ["reload-a"]
            assert equal ($r7 | first | get status) "ok"
            assert (((load-state $home).hashes | get (do $hkey "cfg/a.conf")) != $h_before)

            # 7. Dry-run: HOOK planned, nothing executed, state.hashes untouched
            "c2\n" | save -f ($mod_src | path join "cfg" "c.conf")
            let log_len = (hook-log $log | length)
            let state_before = (open --raw ($home | path join ".state" "state.json"))
            let r8 = (apply-with-hooks $home $sb --dry-run)
            assert equal ($r8 | get cmd) ["reload-shared"]
            assert equal ($r8 | first | get status) "dry_run"
            assert equal (hook-log $log | length) $log_len
            assert equal (open --raw ($home | path join ".state" "state.json")) $state_before
            assert equal (apply-with-hooks $home $sb | get cmd) ["reload-shared"]

            # 8. --force runs every (non-excluded) hook once
            let r9 = (apply-with-hooks $home $sb --force)
            assert equal ($r9 | get cmd | sort) ["reload-a", "reload-dir", "reload-shared"]
        }

        # 9. Sandbox without the mock log: never executed, hash not recorded
        "a3\n" | save -f ($mod_src | path join "cfg" "a.conf")
        let h_a = ((load-state $home).hashes | get (do $hkey "cfg/a.conf"))
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr, YGG_MOCK_PKG_LOG: "" } {
            let r10 = (apply-with-hooks $home $sb)
            assert equal ($r10 | get status) ["skipped_sandbox"]
            assert equal ((load-state $home).hashes | get (do $hkey "cfg/a.conf")) $h_a
        }
    }
}

export def test_hash_watch_set_matches_onchange_semantics [] {
    with-temp-ygg { |home|
        let mod_dir = ($home | path join "modules" "m")
        mkdir ($mod_dir | path join "cfg")
        "a: 1\n" | save -f ($mod_dir | path join "cfg" "one.yaml")
        let h1 = (hash-watch-set ["cfg", "missing/*.yaml"] $mod_dir)
        assert equal (hash-watch-set ["cfg/*.yaml"] $mod_dir) $h1
        "a: 2\n" | save -f ($mod_dir | path join "cfg" "one.yaml")
        assert ((hash-watch-set ["cfg"] $mod_dir) != $h1)
    }
}

# links to files are part of the set; broken links and links to directories never fail or recurse
export def test_hash_watch_set_follows_file_links [] {
    with-temp-ygg { |home|
        let mod_dir = ($home | path join "modules" "m")
        let outside = ($home | path dirname | path join "shared")
        mkdir ($mod_dir | path join "cfg") $outside
        "v1" | save -f ($outside | path join "real.json")
        "plain" | save -f ($mod_dir | path join "cfg" "plain.json")
        let without_links = (hash-watch-set ["cfg"] $mod_dir)

        # Windows has no unprivileged file links
        if $nu.os-info.family != "windows" {
            let link = ($mod_dir | path join "cfg" "linked.json")
            ^ln -s ($outside | path join "real.json") $link
            let patterns = ["cfg/linked.json", "cfg", "cfg/*.json"]
            let before = ($patterns | each { |p| hash-watch-set [$p] $mod_dir })
            assert ($before.0 != ("" | hash sha256)) "a linked file is not watched"
            "v2" | save -f ($outside | path join "real.json")
            let after = ($patterns | each { |p| hash-watch-set [$p] $mod_dir })
            for i in 0..2 {
                assert (($after | get $i) != ($before | get $i)) $"change behind the link is not seen by ($patterns | get $i)"
            }
            rm $link
        }
        assert equal (hash-watch-set ["cfg"] $mod_dir) $without_links

        test-dangling-link ($home | path dirname | path join "gone") ($mod_dir | path join "cfg" "broken")
        test-link-dir $mod_dir ($mod_dir | path join "cfg" "loop")
        assert equal (hash-watch-set ["cfg"] $mod_dir) $without_links
        assert equal (hash-watch-set ["cfg/*"] $mod_dir) $without_links
        assert equal (hash-watch-set ["cfg/broken"] $mod_dir) ("" | hash sha256)

        # a watched path that is itself a link to a directory
        "v3" | save -f ($outside | path join "real.json")
        test-link-dir $outside ($mod_dir | path join "shared")
        let through = (hash-watch-set ["shared"] $mod_dir)
        assert ($through != ("" | hash sha256)) "a linked directory named in watch is not watched"
        "v4" | save -f ($outside | path join "real.json")
        assert ((hash-watch-set ["shared"] $mod_dir) != $through)
    }
}

export def test_declarative_services_reload_on_change [] {
    let plan = {
        services: {
            systemd: {
                user: {
                    reload_on_change: { "waybar.service": ["config.jsonc"] },
                    restart_on_change: { "ollama.service": ["config.json"] },
                    enable: ["syncthing.service"]
                }
            }
        }
    }
    let ops = [
        { op: "LINK", dest: "~/.config/waybar/config.jsonc", key: "config.jsonc" },
        { op: "BACKUP_REPLACE", dest: "~/.config/ollama/config.json", key: "config.json" }
    ]
    let actions = (run-service-actions "/tmp" $plan $ops --dry-run)
    assert (($actions | length) == 3) $"Expected 3 service actions, got ($actions | length)"

    let waybar = ($actions | where service == "waybar.service" | first)
    assert equal $waybar.service "waybar.service"
    assert equal $waybar.action "reload"

    let ollama = ($actions | where service == "ollama.service" | first)
    assert equal $ollama.service "ollama.service"
    assert equal $ollama.action "restart"

    let syncthing = ($actions | where service == "syncthing.service" | first)
    assert equal $syncthing.service "syncthing.service"
    assert equal $syncthing.action "enable"

    # If ops do not affect service triggers, service is not reloaded or restarted
    let unmatching_ops = [
        { op: "LINK", dest: "~/.config/kitty/kitty.conf", key: "kitty.conf" },
        { op: "OK", dest: "~/.config/waybar/config.jsonc", key: "config.jsonc" }
    ]
    let no_reload_actions = (run-service-actions "/tmp" $plan $unmatching_ops --dry-run)
    assert equal ($no_reload_actions | where service == "waybar.service" | length) 0
    assert equal ($no_reload_actions | where service == "ollama.service" | length) 0
    assert equal ($no_reload_actions | where service == "syncthing.service" | length) 1
}

export def test_declarative_services_mock_execution_and_failure [] {
    with-temp-ygg { |home|
        let mock_log = ($home | path join "mock.log")
        let plan = {
            services: {
                systemd: {
                    user: {
                        reload_on_change: { "waybar.service": ["config.jsonc"] },
                        restart_on_change: { "failing.service": ["fail.conf"] }
                    }
                },
                windows: {
                    restart_on_change: { "glazewm": ["config.yaml"] }
                }
            }
        }
        let ops = [
            { op: "LINK", dest: "~/.config/waybar/config.jsonc", key: "config.jsonc" },
            { op: "RELINK", dest: "~/.config/fail.conf", key: "fail.conf" },
            { op: "COPY", dest: "C:/config.yaml", key: "config.yaml" }
        ]

        with-env {
            YGG_MOCK_PKG_LOG: $mock_log,
            YGG_MOCK_SERVICE_FAIL: "failing.service"
        } {
            let actions = (run-service-actions $home $plan $ops)
            assert equal ($actions | length) 3

            let waybar = ($actions | where service == "waybar.service" | first)
            assert equal $waybar.status "ok"
            assert equal $waybar.cmd "systemctl --user reload waybar.service"

            let failing = ($actions | where service == "failing.service" | first)
            assert equal $failing.status "failed"
            assert ($failing.stderr | str contains "mock service failure")

            let glazewm = ($actions | where service == "glazewm" | first)
            assert equal $glazewm.status "ok"
            assert ($glazewm.cmd | str contains "Restart-Service -Name $args[0] glazewm")

            let log_content = (open --raw $mock_log)
            assert ($log_content | str contains "service: systemctl --user reload waybar.service")
            assert ($log_content | str contains "service: systemctl --user restart failing.service")
        }
    }
}

export def test_onchange_namespaces_and_migrates_key [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "m")
        mkdir $mod_dir
        "v1" | save -f ($mod_dir | path join "cfg.yaml")
        with-env { YGG_HOME: $home, YGG_MODULE_DIR: $mod_dir, YGG_MODULE_NAME: "m", YGG_FORCE: "false" } {
            let h = (hash-watch-set ["cfg.yaml"] $mod_dir)
            save-state $home { links: {}, copies: {}, packages: {}, hashes: { build: $h } }
            let ran = (onchange "build" ["cfg.yaml"] { error make { msg: "must not run" } })
            assert equal $ran false
            let hashes = (load-state $home).hashes
            assert equal ($hashes | get -o "setup:m:build") $h
        }
    }
}


export def test_service_enable_runs_once_and_triggers_are_exact [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let log = ($home | path join "svc.log")
        let plan = { services: { systemd: { user: {
            enable: ["a.service"], restart_on_change: { "b.service": ["waybar/config"] } } } } }
        with-env { YGG_MOCK_PKG_LOG: $log } {
            run-service-actions $home $plan [] | ignore
            run-service-actions $home $plan [] | ignore
            assert equal (open --raw $log | lines | where { |l| $l | str contains "enable a.service" } | length) 1
            let other = [{ op: "LINK", key: "foot/config", dest: ($home | path join "sb/.config/foot/config"), src: "x" }]
            assert equal (run-service-actions $home $plan $other | where action == "restart") []
            let hit = [{ op: "RELINK", key: "waybar/config", dest: "d", src: "s" }]
            assert equal (run-service-actions $home $plan $hit | where action == "restart" | length) 1
            assert equal (run-service-actions $home $plan [] --force | where action == "enable" | length) 1
            # basename / suffix matching is gone
            let base = [{ op: "LINK", key: "x/y", dest: "/h/.config/waybar/config", src: "s" }]
            assert equal (run-service-actions $home $plan $base | where action == "restart") []
            # raw destination of the plan link matches
            let plan2 = ($plan | merge { links: [{ module: "m", key: "wb", dest_raw: "~/.config/waybar/config" }], services: { systemd: { user: { restart_on_change: { "w.service": ["~/.config/waybar/config"] } } } } })
            let rawop = [{ op: "LINK", module: "m", key: "wb", dest: "/h/.config/waybar/config", src: "s" }]
            assert equal (run-service-actions $home $plan2 $rawop | where action == "restart" | length) 1
        }
    }
}

export def test_service_enable_cache_key_survives_gc [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let plan = { services: { systemd: { system: { enable: ["a.service"] } }, launchd: { enable: ["l"] } } }
        with-env { YGG_MOCK_PKG_LOG: ($home | path join "svc.log") } {
            run-service-actions $home $plan [] | ignore
            let keys = ((load-state $home).hashes | columns)
            assert ("svc:systemd-system:a.service" in $keys)
            assert ("svc:launchd:l" in $keys)
            gc-state-hashes $home (collect-active-hash-keys $plan) [] | ignore
            let after = ((load-state $home).hashes | columns)
            assert ("svc:systemd-system:a.service" in $after)
            assert ("svc:launchd:l" in $after)
            assert (open --raw ($home | path join "svc.log") | str contains "service: sudo systemctl enable a.service")
        }
    }
}

export def test_service_systemd_system_requires_sudo [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let log = ($home | path join "svc.log")
        let plan = { services: { systemd: { system: { enable: ["a.service"] } } } }
        with-env { YGG_MOCK_PKG_LOG: $log, YGG_MOCK_SUDO_DENIED: "1" } {
            let res = (run-service-actions $home $plan [])
            assert equal ($res | first | get status) "failed"
            assert (not ($log | path exists)) "no service command may run without sudo"
            assert equal ((load-state $home).hashes | columns | where { |k| $k starts-with "svc:" }) []
        }
    }
}

export def test_service_sandbox_skips_before_sudo_check [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let bin = ($home | path join "shim")
        let rec = ($home | path join "sudo.rec")
        write-mock-cli $bin "sudo" $"echo called >> '($rec)'\nexit 1" $"echo called >> \"($rec)\"\r\nexit /b 1"
        let plan = { services: { systemd: { system: { enable: ["a.service"] } } } }
        with-env ({ YGG_NONINTERACTIVE: "1", YGG_MOCK_PKG_LOG: "" } | merge (prepend-path-env $bin)) {
            let res = (run-service-actions $home $plan [] --sandbox ($home | path join "sb"))
            assert equal ($res | first | get status) "skipped_sandbox"
            assert (not ($rec | path exists)) "sudo must not be invoked in sandbox"
            assert equal ((load-state $home).hashes | columns | where { |k| $k starts-with "svc:" }) []
        }
    }
}

# BUG-2 / RFC-055 p.7: the manifest names a launchd label; ygg derives the plist path and the gui/<uid> target
export def test_service_launchd_label_builds_plist_and_domain_target [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let log = ($home | path join "svc.log")
        let bin = ($home | path join "mock-bin")
        let env_extra = if ($nu.os-info.family == "windows") {
            write-mock-cli $bin "id" "echo 501" "echo 501"
            prepend-path-env $bin
        } else {
            {}
        }
        let expected_uid = if ($nu.os-info.family == "windows") { "501" } else { (^id -u | str trim) }
        let plan = { services: { launchd: { enable: ["com.example.agent"], restart_on_change: { "com.example.agent": ["k"] } } } }
        with-env ({ YGG_MOCK_PKG_LOG: $log } | merge $env_extra) {
            let res = (run-service-actions $home $plan [{ op: "LINK", key: "k", dest: "d", src: "s" }])
            assert equal ($res | where status != "ok") []
        }
        let plist = ($nu.home-dir | path join "Library" "LaunchAgents" "com.example.agent.plist")
        let text = (open --raw $log)
        assert ($text | str contains $"service: launchctl load -w ($plist)") $text
        assert ($text | str contains $"service: launchctl kickstart -k gui/($expected_uid)/com.example.agent") $text
    }
}

# Physical FS strategy follows YGG_HOST_OS_OVERRIDE=windows like apply-links does (Windows emulation)
export def test_safe_link_windows_override_rejects_file_source [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        "x\n" | save -f ($sb | path join "cfg.txt")
        let err = (with-env { YGG_HOME: $home, YGG_HOST_OS_OVERRIDE: "windows" } {
            try { safe-link "~/cfg.txt" "~/.app/cfg.txt"; "" } catch { |e| $e.msg }
        })
        assert ($err | str contains "only directories can be linked") $"expected Windows file-source refusal, got: '($err)'"
        assert (not ($sb | path join ".app" "cfg.txt" | path exists))
    }
}

export def test_run_module_setup_no_stdout_leak_and_error_fallback [] {
    with-temp-ygg { |home|
        let mod_dir = ($home | path join "modules" "demo")
        mkdir $mod_dir
        "print 'noisy-setup-stdout'\n" | save -f ($mod_dir | path join "setup.nu")
        let mod_plan = {
            name: "demo",
            dir: $mod_dir,
            config: {},
            scopes: ["linux"],
            has_setup: true,
            setup: { dry_run_safe: false }
        }
        let src_dir = if ("src/mod.nu" | path exists) { "src" } else { "../src" }
        let plan_json = ($mod_plan | to json -r)
        let cmd = $"use mod.nu *; with-env { NO_COLOR: '1' } { run-module-setup '($home)' \('($plan_json)' | from json\) }"
        let sub = (^nu -I $src_dir -c $cmd | complete)
        assert equal $sub.exit_code 0
        assert not ($sub.stdout | str contains "noisy-setup-stdout")
        assert ($sub.stderr | str contains "[ok] [hooks] demo setup.nu")

        # Ошибка с пустым stderr должна пробросить stdout
        "print 'stdout-err-fallback'; exit 2\n" | save -f ($mod_dir | path join "setup.nu")
        let err_msg = (try { run-module-setup $home $mod_plan; "" } catch { |e| $e.msg })
        assert ($err_msg != "")
        assert ($err_msg | str contains "stdout-err-fallback")
    }
}

# regression: #54
export def test_service_actions_real_copy_ops_and_roll_forward_recovery [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let log = ($home | path join "svc.log")
        let mod_src = ($home | path join "custom-svc-mod")
        mkdir $mod_src
        "v1\n" | save -f ($mod_src | path join "app.conf")
        'name = "svcmod"
os = ["linux", "windows", "macos", "cachyos"]
[links]
"app.conf" = "~/.config/app/app.conf"
[services.systemd.user.restart_on_change]
"app.service" = ["app.conf"]' | save -f ($mod_src | path join "ygg.toml")
        $"[[modules]]\nname = \"svcmod\"\npath = \"($mod_src | str replace --all '\' '/')\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_PKG_LOG: $log } {
            let plan = (resolve-effective-plan $home)
            let resolved = (resolve-link-targets $plan --sandbox $sb)
            # Producer -> consumer: compute-link-ops emits op: "COPY" for single-file links on Windows
            let ops = (compute-link-ops $home $resolved --sandbox $sb)
            assert equal ($ops | where key == "app.conf" | first | get op) "COPY"
            apply-links $home $plan --sandbox $sb | ignore

            let r1 = (run-service-actions $home $plan $ops --sandbox $sb)
            assert equal ($r1 | length) 1
            assert equal ($r1 | first | get action) "restart"
            assert equal ($r1 | first | get status) "ok"

            # Subsequent clean run sees op: "OK" and matching hash -> does not re-restart
            let ops_ok = (compute-link-ops $home $resolved --sandbox $sb)
            assert equal ($ops_ok | where key == "app.conf" | first | get op) "OK"
            let r2 = (run-service-actions $home $plan $ops_ok --sandbox $sb)
            assert equal $r2 []

            # Simulate interrupted apply: file updated & links applied, but service hash NOT updated yet
            "v2\n" | save -f ($mod_src | path join "app.conf")
            apply-links $home $plan --sandbox $sb | ignore
            let ops_after = (compute-link-ops $home $resolved --sandbox $sb)
            assert equal ($ops_after | where key == "app.conf" | first | get op) "OK"
            let r3 = (run-service-actions $home $plan $ops_after --sandbox $sb)
            assert equal ($r3 | length) 1
            assert equal ($r3 | first | get action) "restart"
            assert equal ($r3 | first | get status) "ok"

            # After recovery, next run is idle again
            let r4 = (run-service-actions $home $plan $ops_after --sandbox $sb)
            assert equal $r4 []

            # gc-state-hashes preserves trigger hash key
            let active = (collect-active-hash-keys $plan)
            assert ("svc:systemd-user:app.service:restart" in $active)
            gc-state-hashes $home $active ["svcmod"] | ignore
            assert (((load-state $home).hashes | get -o "svc:systemd-user:app.service:restart" | default "") != "")
        }
    }
}

# regression: #54
export def test_service_actions_skip_conflict_and_dir_copy_preserved_hashes [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let log = ($home | path join "svc.log")
        let mod_src = ($home | path join "mod-skip")
        mkdir ($mod_src | path join "d") ($sb | path join "d") ($sb | path join "cfg")
        "mod-ver\n" | save -f ($mod_src | path join "save.conf")
        "host-ver\n" | save -f ($sb | path join "cfg" "save.conf")
        "mod-d\n" | save -f ($mod_src | path join "d" "f.txt")
        "host-d\n" | save -f ($sb | path join "d" "f.txt")
        'name = "skipmod"
os = ["linux", "windows", "macos", "cachyos"]
[save]
"save.conf" = "~/cfg/save.conf"
[links]
"d" = "~/d"
[services.systemd.user.restart_on_change]
"save.service" = ["save.conf"]
"dir.service" = ["d"]' | save -f ($mod_src | path join "ygg.toml")
        $"[[modules]]\nname = \"skipmod\"\npath = \"($mod_src | str replace --all '\' '/')\"\n" | save -f ($home | path join "host.toml")

        let dir_dest = ($sb | path join "d")
        save-state $home {
            links: ({} | upsert $dir_dest { module: "skipmod", src: ($mod_src | path join "d"), type: "dir_copy", cmd_shim: "" })
            copies: {}
            hashes: {}
            packages: {}
            acks: {}
            containers: []
        }

        with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_PKG_LOG: $log } {
            let plan = (resolve-effective-plan $home)
            let resolved = (resolve-link-targets $plan --sandbox $sb)
            let ops = (compute-link-ops $home $resolved --sandbox $sb)
            assert equal ($ops | where key == "save.conf" | first | get op) "CONFLICT"
            assert equal ($ops | where key == "d" | first | get op) "OK"
            assert equal ($ops | where key == "d" | first | get detail) "dir_copy preserved"

            let res = (run-service-actions $home $plan $ops --sandbox $sb)
            assert equal $res []
            let hashes = (load-state $home).hashes
            assert equal ($hashes | get -o "svc:systemd-user:save.service:restart") null
            assert equal ($hashes | get -o "svc:systemd-user:dir.service:restart") null
        }
    }
}

# regression: #54
export def test_run_link_hooks_resolves_custom_module_path [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let log = ($home | path join "hook.log")
        let custom_dir = ($home | path join "external" "custom-mod")
        mkdir $custom_dir
        "a=1\n" | save -f ($custom_dir | path join "a.conf")
        'name = "extmod"
os = ["linux", "windows", "macos", "cachyos"]
[links."a.conf"]
target = "~/.config/ext/a.conf"
on_change = "reload-ext"' | save -f ($custom_dir | path join "ygg.toml")
        $"[[modules]]\nname = \"extmod\"\npath = \"($custom_dir | str replace --all '\' '/')\"\n" | save -f ($home | path join "host.toml")

        let host_os_ovr = if $nu.os-info.family == "windows" { "windows" } else { "cachyos" }
        with-env { YGG_HOST_OS_OVERRIDE: $host_os_ovr, YGG_MOCK_PKG_LOG: $log } {
            let plan = (resolve-effective-plan $home)
            let resolved = (resolve-link-targets $plan --sandbox $sb)
            let ops = (compute-link-ops $home $resolved --sandbox $sb)
            apply-links $home $plan --sandbox $sb | ignore
            let r1 = (run-link-hooks $home $resolved.targets $ops --sandbox $sb --modules=$plan.modules)
            assert equal ($r1 | get status) ["ok"]

            let h1 = ((load-state $home).hashes | get "on_change:extmod:a.conf")
            "a=2\n" | save -f ($custom_dir | path join "a.conf")
            let ops2 = (compute-link-ops $home $resolved --sandbox $sb)
            let r2 = (run-link-hooks $home $resolved.targets $ops2 --sandbox $sb --modules=$plan.modules)
            assert equal ($r2 | get cmd) ["reload-ext"]
            let h2 = ((load-state $home).hashes | get "on_change:extmod:a.conf")
            assert ($h1 != $h2)
        }
    }
}

# regression: #55
export def test_sdk_atomic_private_writes_abort_on_acl_failure [] {
    with-temp-ygg { |home|
        let bin = ($home | path join "mock-bin")
        let sec = ($home | path join "secrets.toml")
        "[env]\nTOKEN = \"s3cr3t\"\n" | save -f $sec
        let env_out = ($home | path join "out.env")
        let frag = ($home | path join "frag.json")
        '{"k":"v"}' | save -f $frag
        let json_out = ($home | path join "cfg.json")

        # export-secrets leaves no temp files on normal write
        export-secrets $env_out --keys ["TOKEN"]
        assert ($env_out | path exists)
        if ($nu.os-info.family != "windows") {
            assert equal (ls -l $env_out | get 0.mode) "rw-------"
        }
        assert equal (ls -a $home | where { |f| ($f.name | path basename) | str contains ".tmp." } | length) 0

        if ($nu.os-info.family == "windows") {
            let acl = (read-windows-acl $env_out)
            assert $acl.ok $acl.err
            assert (not (is-windows-acl-insecure $acl.out)) $acl.out
            return
        }

        # Simulate failing icacls under Windows FS override
        rm -f $env_out
        write-mock-cli $bin "icacls" "exit 1" "exit /b 1"
        let path_key = ($env | columns | where { |c| ($c | str lowercase) == "path" } | first)
        let sub_path = (($env | get $path_key) | prepend $bin | str join (char esep))
        with-env ({ YGG_HOST_OS_OVERRIDE: "windows", USERNAME: "alice" } | insert $path_key $sub_path) {
            let e1 = (try { export-secrets $env_out --keys ["TOKEN"]; false } catch { true })
            assert $e1 "export-secrets must fail if ACL restriction fails"
            assert (not ($env_out | path exists))

            let e2 = (try { merge-json $frag $json_out --mode "0600"; false } catch { true })
            assert $e2 "merge-json --mode 0600 must fail if ACL restriction fails"
            assert (not ($json_out | path exists))

            # Existing symlink target must remain intact when merge-json fails before rename
            let link_dest = ($home | path join "link.json")
            test-dangling-link ($home | path join "nonexistent") $link_dest
            let e3 = (try { merge-json $frag $link_dest --mode "0600"; false } catch { true })
            assert $e3 "merge-json on symlink must fail if ACL restriction fails"
            assert equal ($link_dest | path type) "symlink"
        }
        assert equal (ls -a $home | where { |f| ($f.name | path basename) | str contains ".tmp." } | length) 0
    }
}

# regression: #18
export def test_retarget_op_triggers_hooks_and_services [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let log = ($home | path join "events.log")
        let mod_a = ($home | path join "modules" "mod_a")
        let mod_b = ($home | path join "modules" "mod_b")
        let dest = ($sb | path join ".config" "scripts")
        mkdir ($mod_a | path join "scripts") ($mod_b | path join "scripts") ($sb | path join ".config")
        "echo same\n" | save -f ($mod_a | path join "scripts" "run.sh")
        "echo same\n" | save -f ($mod_b | path join "scripts" "run.sh")
        "name = \"mod_a\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n" | save -f ($mod_a | path join "ygg.toml")
        'name = "mod_b"
os = ["linux", "windows", "macos", "cachyos"]
[links.scripts]
target = "~/.config/scripts"
on_change = "echo retargeted"
[services.systemd.user.restart_on_change]
"scripts.service" = ["scripts"]' | save -f ($mod_b | path join "ygg.toml")
        "[[modules]]\nname = \"mod_a\"\n[[modules]]\nname = \"mod_b\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        let resolved = (resolve-link-targets $plan --sandbox $sb)

        with-env { YGG_MOCK_PKG_LOG: $log } {
            # Prime state hashes by applying mod_b once
            apply-links $home $plan --sandbox $sb | ignore
            let ops_ok = (compute-link-ops $home $resolved --sandbox $sb)
            run-link-hooks $home $resolved.targets $ops_ok --sandbox $sb --modules $plan.modules | ignore
            run-service-actions $home $plan $ops_ok --sandbox $sb | ignore
            # Verify idle when OK
            assert equal (run-link-hooks $home $resolved.targets $ops_ok --sandbox $sb --modules $plan.modules) []
            assert equal (run-service-actions $home $plan $ops_ok --sandbox $sb) []

            # Now replace link so it points into mod_a/scripts while mod_b/scripts content is unchanged
            remove-link-only $dest
            test-link-dir ($mod_a | path join "scripts") $dest
            let ops_retarget = (compute-link-ops $home $resolved --sandbox $sb)
            assert equal ($ops_retarget | get op) ["RETARGET"]

            let h = (run-link-hooks $home $resolved.targets $ops_retarget --sandbox $sb --modules $plan.modules)
            assert equal ($h | length) 1
            assert equal ($h | first | get status) "ok"
            let s = (run-service-actions $home $plan $ops_retarget --sandbox $sb)
            assert equal ($s | length) 1
            assert equal ($s | first | get action) "restart"
            assert equal ($s | first | get status) "ok"
        }
    }
}

def make-file-url [p: string]: nothing -> string {
    let norm = ($p | path expand | str replace --all '\' '/' | str replace --all ' ' '%20')
    if ($norm | str starts-with "/") {
        $"file://($norm)"
    } else {
        $"file:///($norm)"
    }
}

def make-test-zip [src_dir: string, out_zip: string]: nothing -> bool {
    if (which "bsdtar" | is-not-empty) {
        let r = (^bsdtar --format=zip -cf $out_zip -C $src_dir "." | complete)
        if $r.exit_code == 0 { return true }
    }
    if (which "tar" | is-not-empty) {
        let ver = (try { ^tar --version | complete } catch { { stdout: "", stderr: "" } })
        let vt = ($ver.stdout + $ver.stderr | str lowercase)
        if ($vt | str contains "bsdtar") or ($vt | str contains "libarchive") {
            let r = (^tar --format=zip -cf $out_zip -C $src_dir "." | complete)
            if $r.exit_code == 0 { return true }
        }
    }
    if (which "python3" | is-not-empty) {
        let py = "import os, sys, zipfile
src, out = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, 'w', zipfile.ZIP_DEFLATED) as zf:
    for root, _, files in os.walk(src):
        for name in files:
            full = os.path.join(root, name)
            zf.write(full, os.path.relpath(full, src))
"
        let r = (^python3 -c $py $src_dir $out_zip | complete)
        if $r.exit_code == 0 { return true }
    }
    false
}

# regression: #24
export def test_fetch_archive_tar_gz_version_idempotency_and_force [] {
    with-temp-ygg { |home|
        let src_dir = ($home | path join "src-pkg")
        mkdir ($src_dir | path join "bin")
        "v1-data\n" | save -f ($src_dir | path join "bin" "hello.txt")
        "secret-dot\n" | save -f ($src_dir | path join ".hidden")
        let archive = ($home | path join "pkg v1.tar.gz")
        let tr = (^tar -czf $archive -C $src_dir "." | complete)
        assert equal $tr.exit_code 0 $tr.stderr

        let dest = ($home | path join "installed")
        let url = (make-file-url $archive)

        # 1. Initial extract via file:// URL (with %20 space encoding)
        fetch-archive $url $dest --version "1.0.0"
        assert equal (open --raw ($dest | path join "bin" "hello.txt")) "v1-data\n"
        assert equal (open --raw ($dest | path join ".hidden")) "secret-dot\n"
        assert equal (open --raw ($dest | path join ".version") | str trim) "1.0.0"

        # 2. Second call with matching version skips re-extraction
        "keep-me\n" | save -f ($dest | path join "sentinel.txt")
        fetch-archive $url $dest --version "1.0.0"
        assert (($dest | path join "sentinel.txt") | path exists)

        # 3. --force re-extracts even with matching version
        fetch-archive $url $dest --version "1.0.0" --force
        assert (not (($dest | path join "sentinel.txt") | path exists))
        assert equal (open --raw ($dest | path join "bin" "hello.txt")) "v1-data\n"

        # 4. Bumped --version re-extracts from local filesystem path
        "v2-data\n" | save -f ($src_dir | path join "bin" "hello.txt")
        let archive_v2 = ($home | path join "pkg-v2.tar.gz")
        let tr2 = (^tar -czf $archive_v2 -C $src_dir "." | complete)
        assert equal $tr2.exit_code 0 $tr2.stderr
        "stale\n" | save -f ($dest | path join "stale.txt")
        fetch-archive $archive_v2 $dest --version "2.0.0"
        assert equal (open --raw ($dest | path join "bin" "hello.txt")) "v2-data\n"
        assert equal (open --raw ($dest | path join ".version") | str trim) "2.0.0"
        assert (not (($dest | path join "stale.txt") | path exists))

        # 5. Trailing slash on dest and leftover staging files check
        fetch-archive $archive_v2 $"($dest)/" --version "2.0.0" --force
        let leftover = (ls -a $home | where { |f| let b = ($f.name | path basename); ($b | str contains ".tmp.") or ($b | str contains ".old.") })
        assert equal ($leftover | length) 0
    }
}

# regression: #24
export def test_fetch_archive_zip_extraction [] {
    with-temp-ygg { |home|
        let src_dir = ($home | path join "zip-src")
        mkdir ($src_dir | path join "app-1.0" "assets")
        "zip-content\n" | save -f ($src_dir | path join "app-1.0" "assets" "widget.txt")
        let zip_path = ($home | path join "widget.zip")
        assert (make-test-zip $src_dir $zip_path) "no tool available to build test .zip archive"

        let dest = ($home | path join "zip-dest")
        fetch-archive (make-file-url $zip_path) $dest --version "1.0" --subpath "app-1.0/assets"
        assert equal (open --raw ($dest | path join "widget.txt")) "zip-content\n"
        assert equal (open --raw ($dest | path join ".version") | str trim) "1.0"
    }
}

# regression: #24
export def test_fetch_archive_sha256_match_and_mismatch [] {
    with-temp-ygg { |home|
        let src_dir = ($home | path join "sha-src")
        mkdir $src_dir
        "payload\n" | save -f ($src_dir | path join "data.txt")
        let archive = ($home | path join "sha.tar.gz")
        let tr = (^tar -czf $archive -C $src_dir "." | complete)
        assert equal $tr.exit_code 0 $tr.stderr
        let good_sha = (open --raw $archive | hash sha256 | str uppercase)
        let bad_sha = ("0" | fill --width 64 --character "0")

        let dest = ($home | path join "sha-dest")
        mkdir $dest
        "existing\n" | save -f ($dest | path join "keep.txt")

        # 1. Invalid sha256 format rejected early
        let e_fmt = (try { fetch-archive $archive $dest --sha256 "not-hex"; "" } catch { |e| $e.msg })
        assert ($e_fmt | str contains "invalid --sha256")
        assert equal (open --raw ($dest | path join "keep.txt")) "existing\n"

        # 2. Mismatched sha256 fails without modifying dest or writing .version
        let e_mis = (try { fetch-archive $archive $dest --version "9.9" --sha256 $bad_sha; "" } catch { |e| $e.msg })
        assert ($e_mis | str contains "sha256 mismatch")
        assert equal (open --raw ($dest | path join "keep.txt")) "existing\n"
        assert (not (($dest | path join ".version") | path exists))

        # 3. Matching sha256 (uppercase with surrounding whitespace) succeeds
        fetch-archive $archive $dest --version "1.0" --sha256 $"  ($good_sha)  "
        assert equal (open --raw ($dest | path join "data.txt")) "payload\n"
        assert equal (open --raw ($dest | path join ".version") | str trim) "1.0"
        assert (not (($dest | path join "keep.txt") | path exists))
    }
}

# regression: #24
export def test_fetch_archive_subpath_and_traversal_rejection [] {
    with-temp-ygg { |home|
        let src_dir = ($home | path join "sub-src")
        mkdir ($src_dir | path join "pkg-1.0" "bin") ($src_dir | path join "pkg-1.0" "docs")
        "tool-bin\n" | save -f ($src_dir | path join "pkg-1.0" "bin" "mytool")
        "readme\n" | save -f ($src_dir | path join "pkg-1.0" "docs" "README.md")
        let archive = ($home | path join "sub.tar.gz")
        let tr = (^tar -czf $archive -C $src_dir "." | complete)
        assert equal $tr.exit_code 0 $tr.stderr

        # 1. Directory subpath
        let dest_dir = ($home | path join "sub-dir-dest")
        fetch-archive $archive $dest_dir --subpath "pkg-1.0/bin"
        assert equal (open --raw ($dest_dir | path join "mytool")) "tool-bin\n"
        assert (not (($dest_dir | path join "docs") | path exists))

        # 2. Single-file subpath
        let dest_file = ($home | path join "sub-file-dest")
        fetch-archive $archive $dest_file --subpath "pkg-1.0/bin/mytool" --version "1.0"
        assert equal (open --raw ($dest_file | path join "mytool")) "tool-bin\n"
        assert equal (open --raw ($dest_file | path join ".version") | str trim) "1.0"

        # 3. Path traversal in --subpath rejected
        for bad in ["../escape", "pkg-1.0/../../escape", 'pkg-1.0\..\..\escape', "/etc/passwd", "C:/Windows"] {
            let e = (try { fetch-archive $archive ($home | path join "bad-dest") --subpath $bad; "" } catch { |e| $e.msg })
            assert ($e != "") $"expected error for --subpath '($bad)'"
        }

        # 4. Missing subpath fails cleanly without creating dest
        let dest_missing = ($home | path join "missing-sub")
        let e_miss = (try { fetch-archive $archive $dest_missing --subpath "pkg-1.0/nope"; "" } catch { |e| $e.msg })
        assert ($e_miss | str contains "not found in archive")
        assert (not ($dest_missing | path exists))

        # 5. Malicious archive members (traversal, backslash, absolute, drive, symlink, hardlink) rejected before extraction
        if (which "python3" | is-not-empty) {
            let cases = [
                { name: "rel_traversal", kind: "file", member: "../evil.txt", target: "", expected: "unsafe path traversal" },
                { name: "backslash_traversal", kind: "file", member: 'foo\..\evil.txt', target: "", expected: "unsafe path traversal" },
                { name: "abs_unix", kind: "file", member: "/evil.txt", target: "", expected: "unsafe absolute path" },
                { name: "abs_win", kind: "file", member: "C:/evil.txt", target: "", expected: "unsafe absolute path" },
                { name: "symlink_escape", kind: "sym", member: "pkg/escape", target: "/etc/passwd", expected: "unsafe symlink" },
                { name: "hardlink_entry", kind: "lnk", member: "pkg/hl", target: "pkg/file.txt", expected: "unsafe hardlink" }
            ]
            let py = "import io, sys, tarfile
out, kind, member, target = sys.argv[1:5]
with tarfile.open(out, 'w:gz') as tf:
    base = tarfile.TarInfo('pkg/file.txt')
    base.size = 2
    tf.addfile(base, io.BytesIO(b'ok'))
    info = tarfile.TarInfo(member)
    if kind == 'sym':
        info.type = tarfile.SYMTYPE
        info.linkname = target
        tf.addfile(info)
    elif kind == 'lnk':
        info.type = tarfile.LNKTYPE
        info.linkname = target
        tf.addfile(info)
    else:
        data = b'pwned'
        info.size = len(data)
        tf.addfile(info, io.BytesIO(data))
"
            for c in $cases {
                let evil_tar = ($home | path join $"evil_($c.name).tar.gz")
                let pr = (^python3 -c $py $evil_tar $c.kind $c.member $c.target | complete)
                assert equal $pr.exit_code 0 $pr.stderr
                let evil_dest = ($home | path join $"evil_dest_($c.name)")
                let e_evil = (try { fetch-archive $evil_tar $evil_dest; "" } catch { |e| $e.msg })
                assert ($e_evil | str contains $c.expected) $"case ($c.name): expected '($c.expected)', got '($e_evil)'"
                assert (not (($home | path join "evil.txt") | path exists))
                assert (not ($evil_dest | path exists))
            }

            let evil_zip = ($home | path join "evil_sym.zip")
            let py_zip = "import sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'w') as zf:
    zf.writestr('ok.txt', b'hi')
    si = zipfile.ZipInfo('escape')
    # create_system=3 (UNIX) is required so libarchive/bsdtar honors S_IFLNK on Windows too
    si.create_system = 3
    si.external_attr = (0o120777 << 16)
    zf.writestr(si, '/etc/passwd')
"
            let pzr = (^python3 -c $py_zip $evil_zip | complete)
            assert equal $pzr.exit_code 0 $pzr.stderr
            let evil_zip_dest = ($home | path join "evil_zip_dest")
            let e_zip = (try { fetch-archive $evil_zip $evil_zip_dest; "" } catch { |e| $e.msg })
            assert ($e_zip | str contains "unsafe symlink") $"expected 'unsafe symlink' for zip, got '($e_zip)'"
            assert (not ($evil_zip_dest | path exists))
        }
    }
}

# regression: #24
export def test_fetch_archive_file_url_query_and_host_validation [] {
    with-temp-ygg { |home|
        let src_dir = ($home | path join "q-src")
        mkdir $src_dir
        "query-ok\n" | save -f ($src_dir | path join "f.txt")
        let archive = ($home | path join "q.tar.gz")
        let tr = (^tar -czf $archive -C $src_dir "." | complete)
        assert equal $tr.exit_code 0 $tr.stderr

        # 1. file:// with ?query and #fragment resolves local file properly
        let dest = ($home | path join "q-dest")
        fetch-archive $"(make-file-url $archive)?download=1#frag" $dest --version "1.0"
        assert equal (open --raw ($dest | path join "f.txt")) "query-ok\n"

        # 2. file:// with non-localhost host is rejected
        let e_host = (try { fetch-archive "file://remotehost/share/pkg.tar.gz" ($home | path join "bad-host"); "" } catch { |e| $e.msg })
        assert ($e_host | str contains "non-local file:// host")
    }
}

# regression: #24
export def test_fetch_archive_dry_run_makes_no_changes [] {
    with-temp-ygg { |home|
        let src_dir = ($home | path join "dry-src")
        mkdir $src_dir
        "new\n" | save -f ($src_dir | path join "f.txt")
        let archive = ($home | path join "dry.tar.gz")
        let tr = (^tar -czf $archive -C $src_dir "." | complete)
        assert equal $tr.exit_code 0 $tr.stderr

        let dest = ($home | path join "dry-dest")
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)

        # 1. --dry-run flag
        let r1 = (^nu $ygg_bin fetch-archive $archive $dest --version "1.0" --dry-run | complete)
        assert equal $r1.exit_code 0 $r1.stderr
        assert equal ($r1.stderr | str trim) ""
        assert (not ($dest | path exists))

        # 2. YGG_DRY_RUN=1
        let r2 = (with-env { YGG_DRY_RUN: "1" } { ^nu $ygg_bin fetch-archive $archive $dest --version "1.0" | complete })
        assert equal $r2.exit_code 0 $r2.stderr
        assert equal ($r2.stderr | str trim) ""
        assert (not ($dest | path exists))

        # 3. YGG_DRY_RUN=true
        with-env { YGG_DRY_RUN: "true" } {
            fetch-archive $archive $dest --version "1.0"
        }
        assert (not ($dest | path exists))

        # 4. Invalid --subpath still fails in dry-run
        let e = (try { fetch-archive $archive $dest --subpath "../escape" --dry-run; "" } catch { |e| $e.msg })
        assert ($e | str contains "path traversal")
    }
}

# regression: #24
export def test_fetch_archive_cli_and_temp_cleanup [] {
    with-temp-ygg { |home|
        let tmp_dir = ($home | path join "tmp-iso")
        let src_dir = ($home | path join "cli-src")
        mkdir $tmp_dir $src_dir
        "cli-ok\n" | save -f ($src_dir | path join "item.txt")
        let archive = ($home | path join "cli.tar.gz")
        let tr = (^tar -czf $archive -C $src_dir "." | complete)
        assert equal $tr.exit_code 0 $tr.stderr
        let sha = (open --raw $archive | hash sha256)
        let dest = ($home | path join "cli-dest")
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)

        let res = (with-env { TMPDIR: $tmp_dir, TEMP: $tmp_dir, TMP: $tmp_dir } {
            ^nu $ygg_bin fetch-archive (make-file-url $archive) $dest --version "3.2.1" --sha256 $sha | complete
        })
        assert equal $res.exit_code 0 $res.stderr
        assert equal (open --raw ($dest | path join "item.txt")) "cli-ok\n"
        assert equal (open --raw ($dest | path join ".version") | str trim) "3.2.1"
        assert equal (ls -a $tmp_dir | where { |f| ($f.name | path basename) | str starts-with "ygg-fetch-" } | length) 0
    }
}

# regression: #24
export def test_fetch_archive_staging_extract_cleaned_next_to_dest [] {
    with-temp-ygg { |home|
        let src_dir = ($home | path join "stage-src")
        let sub_dir = ($src_dir | path join "pkg")
        mkdir $sub_dir
        "ok\n" | save -f ($sub_dir | path join "hello.txt")
        "sibling\n" | save -f ($src_dir | path join "extra.txt")
        let archive = ($home | path join "stage.tar.gz")
        let tr = (^tar -czf $archive -C $src_dir "." | complete)
        assert equal $tr.exit_code 0 $tr.stderr

        let parent = ($home | path join "out")
        mkdir $parent
        let dest = ($parent | path join "tool")

        # 1. Success with --subpath leaves no *.extract.* or *.tmp.* next to dest
        fetch-archive (make-file-url $archive) $dest --subpath "pkg" --version "1.0"
        assert equal (open --raw ($dest | path join "hello.txt")) "ok\n"
        let leftovers_ok = (ls -a $parent | where { |f|
            let b = ($f.name | path basename)
            ($b | str contains ".extract.") or ($b | str contains ".tmp.")
        })
        assert equal ($leftovers_ok | length) 0 $"leftover staging dirs after success: ($leftovers_ok)"

        # 2. Failure on missing --subpath leaves no *.extract.* or *.tmp.* next to dest
        let dest_fail = ($parent | path join "missing-sub")
        let err = (try { fetch-archive (make-file-url $archive) $dest_fail --subpath "no-such-dir"; "" } catch { |e| $e.msg })
        assert ($err | str contains "not found")
        let leftovers_err = (ls -a $parent | where { |f|
            let b = ($f.name | path basename)
            ($b | str contains ".extract.") or ($b | str contains ".tmp.")
        })
        assert equal ($leftovers_err | length) 0 $"leftover staging dirs after failure: ($leftovers_err)"
    }
}

export def test_run_module_setup_dual_sdk_imports [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "dual-import")
        mkdir $mod_dir
        "v1\n" | save -f ($mod_dir | path join "watched.txt")
        let marker_file_import = ($home | path join "marker_sdk_nu.txt")
        let marker_dir_import = ($home | path join "marker_sdk_dir.txt")

        let mod_plan = {
            name: "dual-import",
            dir: $mod_dir,
            config: {},
            scopes: ["linux"],
            has_setup: true,
            setup: { dry_run_safe: true }
        }

        # 1. `use sdk.nu [onchange safe-link]` resolves via src/sdk.nu facade
        let script_file_import = ("use sdk.nu [onchange safe-link]\n"
            + "let ran = (onchange 'k1' ['watched.txt'] { 'ok-file' | save -f '"
            + ($marker_file_import | str replace --all '\' '/')
            + "' })\n"
            + "if (not $ran) { error make { msg: 'onchange did not run for sdk.nu' } }\n")
        $script_file_import | save -f ($mod_dir | path join "setup.nu")
        run-module-setup $home $mod_plan
        assert ($marker_file_import | path exists)
        assert equal (open --raw $marker_file_import) "ok-file"

        # 2. `use sdk [onchange safe-link]` resolves via src/sdk/mod.nu directory module
        let script_dir_import = ("use sdk [onchange safe-link]\n"
            + "let ran = (onchange 'k2' ['watched.txt'] { 'ok-dir' | save -f '"
            + ($marker_dir_import | str replace --all '\' '/')
            + "' })\n"
            + "if (not $ran) { error make { msg: 'onchange did not run for sdk' } }\n")
        $script_dir_import | save -f ($mod_dir | path join "setup.nu")
        run-module-setup $home $mod_plan
        assert ($marker_dir_import | path exists)
        assert equal (open --raw $marker_dir_import) "ok-dir"
    }
}

export def test_service_actions_quiet_dry_run [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let tests_dir = if ($env.FILE_PWD? != null) { $env.FILE_PWD } else if (($env.PWD | path join "tests") | path exists) { $env.PWD | path join "tests" } else { $env.PWD }
        let src_dir = ($tests_dir | path join "../src" | path expand)
        let script = $"use sdk.nu [run-service-actions]; let res = \(run-service-actions r#'($home)'# { services: { systemd-user: { enable: ['demo'] } } } [] --dry-run --quiet\); print \($res | get status | str join ','\)"
        let res = (^$nu.current-exe -I $src_dir -c $script | complete)
        assert equal $res.exit_code 0 $res.stderr
        assert equal ($res.stdout | str trim) "dry_run"
        assert equal ($res.stdout | str contains "SERVICE") false
    }
}

export def test_ygg_context_types [] {
    with-env { YGG_DRY_RUN: "true", YGG_FORCE: "false", YGG_SANDBOX: "", YGG_SCOPES: '["a","b"]', YGG_MODULE_DIR: "m", YGG_HOME: "h" } {
        assert equal (ygg-context) { dry_run: true, sandbox: "", force: false, scopes: ["a", "b"], module_dir: "m", ygg_home: "h" }
    }
}

# Write a GitHub release API mock with a zip and a text asset; returns its path.
def write-release-mock [home: string]: nothing -> string {
    let assets_dir = ($home | path join "release assets")
    mkdir $assets_dir
    "zip-bytes" | save -f ($assets_dir | path join "app-linux.zip")
    "hello" | save -f ($assets_dir | path join "app.txt")
    let mock = ($home | path join "release.json")
    {
        tag_name: "v1",
        assets: (["app-linux.zip", "app.txt"] | each { |n| { name: $n, browser_download_url: (make-file-url ($assets_dir | path join $n)) } })
    } | to json | save -f $mock
    $mock
}

export def test_fetch_github_release_selects_one_asset [] {
    with-temp-ygg { |home|
        let dest = ($home | path join "dest")
        with-env { YGG_MOCK_GITHUB_RELEASE: (write-release-mock $home), YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            assert equal (fetch-github-release "o/r" --asset-pattern '\.txt$' --dest $dest) { tag: "v1", asset: "app.txt", changed: true }
            assert equal (open --raw ($dest | path join "app.txt")) "hello"
            let none = (try { fetch-github-release "o/r" --asset-pattern 'nope' --dest $dest; "" } catch { |e| $e.msg })
            assert ($none | str contains "app-linux.zip")
            let many = (try { fetch-github-release "o/r" --asset-pattern 'app' --dest $dest; "" } catch { |e| $e.msg })
            assert ($many | str contains "2 assets")
        }
    }
}

export def test_fetch_github_release_pinned_tag_is_offline [] {
    with-temp-ygg { |home|
        let dest = ($home | path join "dest")
        with-env { YGG_MOCK_GITHUB_RELEASE: (write-release-mock $home), YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            assert equal (fetch-github-release "o/r" --asset-pattern '\.txt$' --dest $dest --tag "v1").changed true
        }
        with-env { YGG_MOCK_GITHUB_RELEASE: ($home | path join "missing.json"), YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            assert equal (fetch-github-release "o/r" --asset-pattern '\.txt$' --dest $dest --tag "v1").changed false
        }
    }
}

export def test_fetch_github_release_dry_run_no_network [] {
    with-temp-ygg { |home|
        let dest = ($home | path join "dest")
        with-env { YGG_MOCK_GITHUB_RELEASE: ($home | path join "missing.json"), YGG_DRY_RUN: "true" } {
            fetch-github-release "o/r" --asset-pattern '\.txt$' --dest $dest | ignore
        }
        assert equal ($dest | path type) null
    }
}

export def test_fetch_github_release_extracts_archive_asset [] {
    with-temp-ygg { |home|
        let src_dir = ($home | path join "arc-src")
        mkdir $src_dir
        "tool-v1\n" | save -f ($src_dir | path join "tool.txt")
        let archive = ($home | path join "tool.tar.gz")
        assert equal (^tar -czf $archive -C $src_dir "." | complete).exit_code 0
        let mock = ($home | path join "release.json")
        { tag_name: "v2", assets: [{ name: "tool.tar.gz", browser_download_url: (make-file-url $archive) }] } | to json | save -f $mock
        let dest = ($home | path join "dest")
        with-env { YGG_MOCK_GITHUB_RELEASE: $mock, YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            assert equal (fetch-github-release "o/r" --asset-pattern 'tool' --dest $dest) { tag: "v2", asset: "tool.tar.gz", changed: true }
            assert equal (open --raw ($dest | path join "tool.txt")) "tool-v1\n"
            assert equal (open --raw ($dest | path join ".version") | str trim) "v2"
            assert equal (fetch-github-release "o/r" --asset-pattern 'tool' --dest $dest) { tag: "v2", asset: "tool.tar.gz", changed: false }
        }
    }
}

export def test_ensure_file_lines [] {
    with-temp-ygg { |home|
        let f = ($home | path join "conf.ini")
        "[A]\r\nx=1\r\n\r\n[B]\r\ny=2\r\n" | save -f $f
        assert (ensure-file-lines $f --header "[A]" --lines ["x=1", "z=3"])
        assert equal (open --raw $f) "[A]\r\nx=1\r\nz=3\r\n\r\n[B]\r\ny=2\r\n"
        assert (not (ensure-file-lines $f --header "[A]" --lines ["x=1", "z=3"]))
        assert (ensure-file-lines $f --header "[C]" --lines ["q=1"])
        assert (open --raw $f | str ends-with "[C]\r\nq=1\r\n")
    }
}

export def test_ensure_file_lines_follows_link_and_respects_dry_run [] {
    with-temp-ygg { |home|
        let real_dir = ($home | path join "real")
        mkdir $real_dir
        let real = ($real_dir | path join "conf.ini")
        "[A]\n" | save -f $real
        # Windows: a file inside a junction directory; Unix: a file symlink
        let lnk = if $nu.os-info.family == "windows" {
            let lnk_dir = ($home | path join "lnk")
            test-link-dir $real_dir $lnk_dir
            $lnk_dir | path join "conf.ini"
        } else {
            let l = ($home | path join "lnk.ini")
            ^ln -s $real $l
            $l
        }
        with-env { YGG_DRY_RUN: "false" } { ensure-file-lines $lnk --header "[A]" --lines ["n=1"] | ignore }
        assert ((open --raw $real) | str contains "n=1")
        if $nu.os-info.family != "windows" { assert equal ($lnk | path type) "symlink" }
        with-env { YGG_DRY_RUN: "true" } { ensure-file-lines $real --header "[A]" --lines ["m=1"] | ignore }
        assert (not ((open --raw $real) | str contains "m=1"))
    }
}

export def test_ensure_file_lines_cli_accepts_json_lines [] {
    with-temp-ygg { |home|
        let ygg_bin = ($env.FILE_PWD | path join "../bin/ygg.nu" | path expand)
        let f = ($home | path join "new dir" "conf.ini")
        let r = (^nu $ygg_bin ensure-file-lines $f --header "[A]" --lines '["x=1","y=2"]' | complete)
        assert equal $r.exit_code 0 $r.stderr
        assert equal (open --raw $f) "[A]\nx=1\ny=2\n"
    }
}

export def test_fetch_github_release_backs_up_foreign_dest_content [] {
    with-temp-ygg { |home|
        let src_dir = ($home | path join "arc-src")
        mkdir $src_dir
        "tool\n" | save -f ($src_dir | path join "tool.txt")
        let archive = ($home | path join "tool.tar.gz")
        assert equal (^tar -czf $archive -C $src_dir "." | complete).exit_code 0
        let mock = ($home | path join "release.json")
        { tag_name: "v1", assets: [{ name: "tool.tar.gz", browser_download_url: (make-file-url $archive) }] } | to json | save -f $mock
        let dest = ($home | path join "dest")
        mkdir $dest
        "mine" | save -f ($dest | path join "foreign.txt")
        let backups = ($home | path join ".state" "backups")
        with-env { YGG_MOCK_GITHUB_RELEASE: $mock, YGG_DRY_RUN: "true", YGG_FORCE: "false" } {
            fetch-github-release "o/r" --asset-pattern 'tool' --dest $dest | ignore
        }
        assert equal ($backups | path type) null
        assert equal (open --raw ($dest | path join "foreign.txt")) "mine"
        with-env { YGG_MOCK_GITHUB_RELEASE: $mock, YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            assert equal (fetch-github-release "o/r" --asset-pattern 'tool' --dest $dest).changed true
        }
        assert equal (open --raw ($dest | path join "tool.txt")) "tool\n"
        let saved = (glob $"($backups | str replace --all '\' '/')/**/foreign.txt")
        assert equal ($saved | length) 1
        assert equal (open --raw ($saved | first)) "mine"
    }
}

export def test_fetch_github_release_restores_dest_when_extract_fails [] {
    with-temp-ygg { |home|
        let archive = ($home | path join "broken.tar.gz")
        "not an archive" | save -f $archive
        let mock = ($home | path join "release.json")
        { tag_name: "v1", assets: [{ name: "broken.tar.gz", browser_download_url: (make-file-url $archive) }] } | to json | save -f $mock
        let dest = ($home | path join "dest")
        mkdir $dest
        "mine" | save -f ($dest | path join "foreign.txt")
        with-env { YGG_MOCK_GITHUB_RELEASE: $mock, YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            let err = (try { fetch-github-release "o/r" --asset-pattern 'broken' --dest $dest; "" } catch { |e| $e.msg })
            assert ($err | str contains "fetch-archive")
        }
        assert equal (open --raw ($dest | path join "foreign.txt")) "mine"
        assert equal (ls -a $dest | length) 1
    }
}

export def test_ensure_file_lines_header_with_trailing_comment [] {
    with-temp-ygg { |home|
        let f = ($home | path join "conf.ini")
        "[core] # note\nx=1\n" | save -f $f
        with-env { YGG_DRY_RUN: "false" } {
            assert (ensure-file-lines $f --header "[core]" --lines ["y=2"])
        }
        assert equal (open --raw $f) "[core] # note\nx=1\ny=2\n"
    }
}

export def test_fetch_github_release_backs_up_differing_plain_file [] {
    with-temp-ygg { |home|
        let mock = (write-release-mock $home)
        let dest = ($home | path join "dest")
        mkdir $dest
        "mine" | save -f ($dest | path join "app.txt")
        let backups = ($home | path join ".state" "backups")
        let pattern = $"($backups | str replace --all '\' '/')/**/app.txt"
        with-env { YGG_MOCK_GITHUB_RELEASE: $mock, YGG_DRY_RUN: "true", YGG_FORCE: "false" } {
            fetch-github-release "o/r" --asset-pattern '\.txt$' --dest $dest | ignore
        }
        assert equal ($backups | path type) null
        assert equal (open --raw ($dest | path join "app.txt")) "mine"
        with-env { YGG_MOCK_GITHUB_RELEASE: $mock, YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            assert equal (fetch-github-release "o/r" --asset-pattern '\.txt$' --dest $dest).changed true
        }
        assert equal (open --raw ($dest | path join "app.txt")) "hello"
        let saved = (glob $pattern)
        assert equal ($saved | length) 1
        assert equal (open --raw ($saved | first)) "mine"
        # An identical file is left alone: no new backup, not reported as changed
        with-env { YGG_MOCK_GITHUB_RELEASE: $mock, YGG_DRY_RUN: "false", YGG_FORCE: "true" } {
            assert equal (fetch-github-release "o/r" --asset-pattern '\.txt$' --dest $dest).changed false
        }
        assert equal (glob $pattern | length) 1
    }
}

# Module "app" whose setup.nu appends one line to runs.log next to the sandbox; returns its real plan entry
def make-watch-module [home: string, setup_table: string]: nothing -> record {
    let script = '"run\n" | save -a ($env.YGG_SANDBOX | path dirname | path join "runs.log")' + "\n"
    make-module $home "app" {
        "ygg.toml": ("name = \"app\"\nos = [\"linux\", \"windows\", \"macos\"]\n" + $setup_table),
        "setup.nu": $script,
        "conf/a.json": "{}"
    } | ignore
    write-host $home { modules: [{ name: "app" }] }
    (resolve-effective-plan $home).modules.0
}

def count-runs []: nothing -> int {
    let log = ($env.YGG_SANDBOX | path dirname | path join "runs.log")
    if ($log | path type) == "file" { open --raw $log | lines | length } else { 0 }
}

export def test_setup_watch_skips_until_input_changes [] {
    with-temp-ygg { |home|
        with-env { YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            let mp = (make-watch-module $home "[setup]\nwatch = [\"conf/*.json\"]\n")
            run-module-setup $home $mp
            run-module-setup $home $mp
            assert equal (count-runs) 1
            assert equal (setup-watch-status $home $mp | select has_setup watched current) { has_setup: true, watched: true, current: true }

            "{\"a\": 1}" | save -f ($mp.dir | path join "conf" "a.json")
            run-module-setup $home $mp
            assert equal (count-runs) 2
            "# edited\n" | save -a ($mp.dir | path join "setup.nu")
            run-module-setup $home $mp
            assert equal (count-runs) 3
            let scoped = ($mp | upsert scopes ($mp.scopes | append "extra"))
            run-module-setup $home $scoped
            assert equal (count-runs) 4
            let configured = ($scoped | upsert config { theme: "dark" })
            run-module-setup $home $configured
            assert equal (count-runs) 5

            run-module-setup $home $configured --force
            assert equal (count-runs) 6
            with-env { YGG_FORCE: "true" } { run-module-setup $home $configured }
            assert equal (count-runs) 7
            run-module-setup $home $configured
            assert equal (count-runs) 7
        }
    }
}

export def test_setup_watch_failure_is_not_cached [] {
    with-temp-ygg { |home|
        with-env { YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            let mp = (make-watch-module $home "[setup]\nwatch = [\"conf/*.json\"]\n")
            let script = ($mp.dir | path join "setup.nu")
            let passing = (open --raw $script)
            "exit 3\n" | save -f $script
            let failed = (try { run-module-setup $home $mp; false } catch { true })
            assert $failed
            assert equal ((load-state $home).hashes | get -o "setup:app:__watch") null
            $passing | save -f $script
            run-module-setup $home $mp
            assert equal (count-runs) 1

            # A failed forced run drops the mark left by the earlier success
            let flag = ($mp.dir | path join "fail.flag")
            ('if ("' + ($flag | str replace --all '\' '/') + '" | path exists) { exit 3 }' + "\n" + $passing) | save -f $script
            run-module-setup $home $mp
            assert equal (count-runs) 2
            "" | save -f $flag
            let forced_failed = (try { run-module-setup $home $mp --force; false } catch { true })
            assert $forced_failed
            rm $flag
            run-module-setup $home $mp
            assert equal (count-runs) 3
        }
    }
}

export def test_setup_without_watch_always_runs [] {
    with-temp-ygg { |home|
        with-env { YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            let mp = (make-watch-module $home "")
            run-module-setup $home $mp
            run-module-setup $home $mp
            assert equal (count-runs) 2
            assert equal (setup-watch-status $home $mp | select has_setup watched current) { has_setup: true, watched: false, current: false }
            assert equal ((load-state $home).hashes | get -o "setup:app:__watch") null
        }
    }
}

export def test_setup_watch_empty_list_tracks_script_only [] {
    with-temp-ygg { |home|
        with-env { YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            let mp = (make-watch-module $home "[setup]\nwatch = []\n")
            run-module-setup $home $mp
            "{\"a\": 1}" | save -f ($mp.dir | path join "conf" "a.json")
            run-module-setup $home $mp
            assert equal (count-runs) 1
            "# edited\n" | save -a ($mp.dir | path join "setup.nu")
            run-module-setup $home $mp
            assert equal (count-runs) 2
        }
    }
}

export def test_setup_watch_dry_run_keeps_state [] {
    with-temp-ygg { |home|
        with-env { YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            let mp = (make-watch-module $home "[setup]\ndry_run_safe = true\nwatch = [\"conf/*.json\"]\n")
            run-module-setup $home $mp --dry-run
            assert equal (count-runs) 1
            assert equal ($home | path join ".state" "state.json" | path type) null
            run-module-setup $home $mp
            run-module-setup $home $mp --dry-run
            assert equal (count-runs) 2
        }
    }
}

export def test_hash_watch_set_base_dir_with_glob_characters [] {
    with-temp-ygg { |home|
        let base = ($home | path join "br [1] (x) {a,b}")
        mkdir ($base | path join "conf" "sub [2]")
        "1" | save -f ($base | path join "conf" "a.json")
        "1" | save -f ($base | path join "conf" "sub [2]" "b.json")
        let empty = (hash-watch-set [] $base)
        for watch in [["conf/*.json"], ["conf"], ["con*"]] {
            let before = (hash-watch-set $watch $base)
            assert ($before != $empty) $"no files matched by ($watch)"
            (random uuid) | save -f ($base | path join "conf" "a.json")
            assert ((hash-watch-set $watch $base) != $before) $"change not seen by ($watch)"
        }
        # A directory with such characters inside the module is read too
        let nested = (hash-watch-set ["conf"] $base)
        "2" | save -f ($base | path join "conf" "sub [2]" "b.json")
        assert ((hash-watch-set ["conf"] $base) != $nested)
    }
}

export def test_setup_watch_module_path_with_glob_characters [] {
    with-temp-ygg { |home|
        let odd_home = ($home | path join "br [1] (x)")
        mkdir $odd_home
        with-env { YGG_HOME: $odd_home, YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            let mp = (make-watch-module $odd_home "[setup]\nwatch = [\"conf/*.json\"]\n")
            run-module-setup $odd_home $mp
            run-module-setup $odd_home $mp
            assert equal (count-runs) 1
            "{\"a\": 1}" | save -f ($mp.dir | path join "conf" "a.json")
            run-module-setup $odd_home $mp
            assert equal (count-runs) 2
        }
    }
}

export def test_setup_watch_keeps_onchange_hash_written_by_script [] {
    with-temp-ygg { |home|
        with-env { YGG_DRY_RUN: "false", YGG_FORCE: "false" } {
            let mp = (make-watch-module $home "[setup]\nwatch = [\"conf/*.json\"]\n")
            "use sdk.nu *\nonchange \"build\" [\"conf/*.json\"] { }\n" | save -f ($mp.dir | path join "setup.nu")
            run-module-setup $home $mp
            let hashes = (load-state $home).hashes
            assert (($hashes | get -o "setup:app:build") != null)
            assert (($hashes | get -o "setup:app:__watch") != null)
        }
    }
}
