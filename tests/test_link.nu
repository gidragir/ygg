# tests/test_link.nu
# Test suite for link.nu (file linker, unfolding, 3-way sync, pruning)

use std/assert
use ../src/state.nu *
use ../src/manifest.nu *
use ../src/link.nu *
use ../src/link/copy.nu [plan-copy-sync]
use helpers.nu [with-temp-ygg, stat-inode, safe-glob, test-link-dir, test-dangling-link, write-mock-cli]

export def test_glob_shared_dir_and_ownership_conflict [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "m1")
        let m2 = ($home | path join "modules" "m2")
        mkdir ($m1 | path join "scripts") ($m2 | path join "scripts")
        "#!/bin/sh\necho 1\n" | save -f ($m1 | path join "scripts" "a.sh")
        "#!/bin/sh\necho 2\n" | save -f ($m2 | path join "scripts" "b.sh")
        "name = \"m1\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"scripts/*\" = \"~/.zsh/scripts/\"\n" | save -f ($m1 | path join "ygg.toml")
        "name = \"m2\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"scripts/*\" = \"~/.zsh/scripts/\"\n" | save -f ($m2 | path join "ygg.toml")
        "[[modules]]\nname = \"m1\"\n[[modules]]\nname = \"m2\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        apply-links $home $plan --sandbox $sb
        assert (($sb | path join ".zsh/scripts/a.sh" | path exists))
        assert (($sb | path join ".zsh/scripts/b.sh" | path exists))
        assert (not (is-link-or-junction ($sb | path join ".zsh/scripts")))
    }
}

export def test_glob_shared_dir_ownership_conflict_error [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        mkdir ($sb | path join "target_dir")
        let link_dest = ($sb | path join ".zsh/scripts")
        mkdir ($link_dest | path dirname)
        test-link-dir ($sb | path join "target_dir") $link_dest

        let m = ($home | path join "modules" "m1")
        mkdir ($m | path join "scripts")
        "#!/bin/sh\necho 1\n" | save -f ($m | path join "scripts" "a.sh")
        "name = \"m1\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"scripts/*\" = \"~/.zsh/scripts/\"\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"m1\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        let failed = (try {
            apply-links $home $plan --sandbox $sb
            false
        } catch { |e|
            $e.msg | str contains "ownership conflict"
        })
        assert $failed
    }
}

export def test_replaces_dangling_symlink_without_backup [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        mkdir ($sb | path join ".config")
        let dest = ($sb | path join ".config" "starship.toml")
        test-dangling-link ($home | path join "nonexistent-dead-target") $dest

        let m1 = ($home | path join "modules" "core")
        mkdir $m1
        "add_newline = false\n" | save -f ($m1 | path join "starship.toml")
        "name = \"core\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"starship.toml\" = \"~/.config/starship.toml\"\n" | save -f ($m1 | path join "ygg.toml")
        "[[modules]]\nname = \"core\"\n" | save -f ($home | path join "host.toml")

        apply-links $home (resolve-effective-plan $home) --sandbox $sb
        assert (($dest | path exists))
        let backups = (safe-glob ($home | path join ".state/backups/**/*"))
        assert ($backups | is-empty)
    }
}

export def test_scope_switch_prunes_old_links_safely [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "dotfiles")
        mkdir ($m1 | path join "openrgb") ($m1 | path join "rog")
        "preset\n" | save -f ($m1 | path join "openrgb" "off.orp")
        "fan\n" | save -f ($m1 | path join "rog" "rog.cfg")
        'name = "dotfiles"
os = ["linux", "windows", "macos"]
[scope.pc.links]
openrgb = "~/.config/OpenRGB"
[scope.asus.links]
rog = "~/.config/rog"' | save -f ($m1 | path join "ygg.toml")

        '[[modules]]
name = "dotfiles"
scopes = ["pc"]' | save -f ($home | path join "host.toml")
        apply-links $home (resolve-effective-plan $home) --sandbox $sb
        assert (($sb | path join ".config/OpenRGB/off.orp" | path exists))

        '[[modules]]
name = "dotfiles"
scopes = ["asus"]' | save -f ($home | path join "host.toml")
        apply-links $home (resolve-effective-plan $home) --sandbox $sb
        assert (not ($sb | path join ".config/OpenRGB" | path exists))
        assert (($m1 | path join "openrgb/off.orp" | path exists))
        assert (($sb | path join ".config/rog/rog.cfg" | path exists))
    }
}

export def test_three_way_copy_sync_preserves_host_gui_edits [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "win")
        mkdir ($m1 | path join "terminal") ($sb | path join "AppData/Local/Packages/Microsoft.WindowsTerminal_123/LocalState")
        let repo_file = ($m1 | path join "terminal/settings.json")
        let host_file = ($sb | path join "AppData/Local/Packages/Microsoft.WindowsTerminal_123/LocalState/settings.json")
        '{"theme":"dark"}' | save -f $repo_file
        '{"theme":"default"}' | save -f $host_file

        'name = "win"
os = ["windows"]
[save]
"terminal/settings.json" = "~/AppData/Local/Packages/Microsoft.WindowsTerminal_*/LocalState/settings.json"' | save -f ($m1 | path join "ygg.toml")
        "[[modules]]\nname = \"win\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            # 1. Initial apply (--force seeds host from module)
            apply-links $home (resolve-effective-plan $home) --sandbox $sb --force
            assert equal (open --raw $host_file) '{"theme":"dark"}'

            # 2. User edits file on host via GUI; next apply pulls change back into module
            '{"theme":"catppuccin"}' | save -f $host_file
            apply-links $home (resolve-effective-plan $home) --sandbox $sb
            assert equal (open --raw $repo_file) '{"theme":"catppuccin"}'
        }
    }
}

export def test_is_link_or_junction [] {
    with-temp-ygg { |home|
        let real_file = ($home | path join "file.txt")
        let real_dir = ($home | path join "dir")
        "test\n" | save -f $real_file
        mkdir $real_dir

        let valid_link = ($home | path join "valid_link")
        let dead_link = ($home | path join "dead_link")
        if $nu.os-info.family == "windows" {
            test-link-dir $real_dir $valid_link
        } else {
            ^ln -s $real_file $valid_link
        }
        test-dangling-link ($home | path join "nonexistent") $dead_link

        assert (is-link-or-junction $valid_link)
        assert (is-link-or-junction $dead_link)
        assert (not (is-link-or-junction $real_file))
        assert (not (is-link-or-junction $real_dir))
        assert (not (is-link-or-junction ($home | path join "nonexistent_file")))
        if $nu.os-info.family == "windows" {
            # nu `path type` uses symlink_metadata; Rust reports name-surrogate reparse points
            # (junctions, symlinks) as symlinks, so no extra cmd/PowerShell probe is needed
            assert equal ($valid_link | path type) "symlink"
            assert equal ($dead_link | path type) "symlink"
        }
    }
}

export def test_remove_link_only_safety [] {
    with-temp-ygg { |home|
        let real_dir = ($home | path join "real_dir")
        mkdir $real_dir
        "content\n" | save -f ($real_dir | path join "file.txt")

        let dir_link = ($home | path join "dir_link")
        test-link-dir $real_dir $dir_link

        # Removing link removes ONLY the link
        remove-link-only $dir_link
        assert (not ($dir_link | path exists))
        assert (($real_dir | path join "file.txt" | path exists))

        # Attempting to call remove-link-only on a real directory raises error
        let failed = (try {
            remove-link-only $real_dir
            false
        } catch { true })
        assert $failed
    }
}

# A junction that `rmdir` cannot remove must raise; `del` on it would delete the files of its target
export def test_remove_link_only_never_deletes_through_junction [] {
    if $nu.os-info.family != "windows" { return }
    with-temp-ygg { |home|
        let target = ($home | path join "target")
        mkdir $target
        "keep\n" | save -f ($target | path join "file.txt")

        # Precondition: rmdir fails on a read-only junction (attrib /L marks the link itself)
        let probe = ($home | path join "probe")
        test-link-dir $target $probe
        ^cmd /c attrib +R (to-win32-path $probe) /L | complete | ignore
        let probe_rm = (^cmd /c rmdir (to-win32-path $probe) | complete)
        assert ($probe_rm.exit_code != 0) "precondition: rmdir must fail on a read-only junction"
        ^cmd /c attrib -R (to-win32-path $probe) /L | complete | ignore
        ^cmd /c rmdir (to-win32-path $probe) | complete | ignore

        let link = ($home | path join "link")
        test-link-dir $target $link
        ^cmd /c attrib +R (to-win32-path $link) /L | complete | ignore
        let raised = (try { remove-link-only $link; false } catch { true })
        let target_kept = ($target | path join "file.txt" | path exists)
        ^cmd /c attrib -R (to-win32-path $link) /L | complete | ignore
        ^cmd /c rmdir (to-win32-path $link) | complete | ignore

        assert $target_kept "files of the junction target must survive"
        assert $raised "remove-link-only must raise when the junction is still in place"
    }
}

export def test_unlink_module [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "m1")
        mkdir $m1
        "test content\n" | save -f ($m1 | path join "file.txt")
        "name = \"m1\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"file.txt\" = \"~/.config/file.txt\"\n" | save -f ($m1 | path join "ygg.toml")
        "[[modules]]\nname = \"m1\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        apply-links $home $plan --sandbox $sb
        assert (($sb | path join ".config/file.txt" | path exists))

        let count = (unlink-module $home "m1")
        assert equal $count 1
        assert (not ($sb | path join ".config/file.txt" | path exists))
        assert (($m1 | path join "file.txt" | path exists))
    }
}

export def test_save_copied_files [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "win")
        mkdir ($m1 | path join "terminal") ($sb | path join "terminal")
        let repo_file = ($m1 | path join "terminal" "settings.json")
        let host_file = ($sb | path join "terminal" "settings.json")
        '{"theme":"dark"}' | save -f $repo_file
        '{"theme":"light"}' | save -f $host_file

        'name = "win"
os = ["windows"]
[save]
"terminal/settings.json" = "~/terminal/settings.json"' | save -f ($m1 | path join "ygg.toml")
        "[[modules]]\nname = \"win\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            apply-links $home (resolve-effective-plan $home) --sandbox $sb --force
            assert equal (open --raw $host_file) '{"theme":"dark"}'

            '{"theme":"dracula"}' | save -f $host_file
            let saved = (save-copied-files $home (resolve-effective-plan $home))
            assert (($saved | length) > 0)
            assert equal (open --raw $repo_file) '{"theme":"dracula"}'
        }
    }
}

export def test_save_skips_conflict_without_baseline [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "win")
        mkdir ($m1 | path join "terminal") ($sb | path join "terminal")
        let repo_file = ($m1 | path join "terminal" "settings.json")
        let host_file = ($sb | path join "terminal" "settings.json")
        let module_content = '{"theme":"dark"}'
        let host_content = '{"theme":"light"}'
        $module_content | save -f $repo_file
        $host_content | save -f $host_file

        'name = "win"
os = ["windows"]
[save]
"terminal/settings.json" = "~/terminal/settings.json"' | save -f ($m1 | path join "ygg.toml")
        "[[modules]]\nname = \"win\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            apply-links $home $plan --sandbox $sb
            let st = (load-state $home)
            let copy_record = ($st.copies | get $host_file)
            assert equal $copy_record.last_synced_hash ""

            let saved = (save-copied-files $home $plan --sandbox $sb)
            assert equal $saved []
            assert equal (open --raw $repo_file) $module_content

            let forced = (save-copied-files $home $plan --sandbox $sb --force)
            assert equal ($forced | length) 1
            assert equal (open --raw $repo_file) $host_content
        }
    }
}

export def test_apply_links_dry_run [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "m1")
        mkdir $m1
        "test content\n" | save -f ($m1 | path join "file.txt")
        "name = \"m1\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"file.txt\" = \"~/.config/file.txt\"\n" | save -f ($m1 | path join "ygg.toml")
        "[[modules]]\nname = \"m1\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        apply-links $home $plan --sandbox $sb --dry-run
        assert (not ($sb | path join ".config/file.txt" | path exists))
        let st = (load-state $home)
        assert ($st.links | columns | is-empty)
    }
}

export def test_windows_cmd_shim_generation_and_cleanup [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "scripts")
        mkdir ($m1 | path join "bin") ($sb | path join ".local" "bin")
        "print 'hello from nu'" | save -f ($m1 | path join "bin" "hello.nu")

        'name = "scripts"
os = ["windows"]
[links]
"bin/hello.nu" = "~/.local/bin/hello.nu"' | save -f ($m1 | path join "ygg.toml")
        "[[modules]]\nname = \"scripts\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            apply-links $home $plan --sandbox $sb
            let target_nu = ($sb | path join ".local" "bin" "hello.nu")
            let target_cmd = ($sb | path join ".local" "bin" "hello.cmd")
            assert ($target_nu | path exists)
            assert ($target_cmd | path exists)
            let cmd_content = (open --raw $target_cmd)
            # regression: #55
            assert ($cmd_content | str contains "setlocal")
            assert ($cmd_content | str contains "nu \"%~dp0hello.nu\" %*")

            # Unlink removes both target script and .cmd shim
            unlink-module $home "scripts"
            assert (not ($target_nu | path exists))
            assert (not ($target_cmd | path exists))
        }
    }
}

export def test_unix_chmod_execution_in_bin [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "sh_mod")
        mkdir ($m1 | path join "bin")
        let script_file = ($m1 | path join "bin" "my_script.sh")
        "#!/bin/sh\necho test\n" | save -f $script_file
        # Remove execute permission initially
        ^chmod 644 $script_file

        'name = "sh_mod"
os = ["linux", "windows", "macos"]
[links]
"bin/my_script.sh" = "~/.local/bin/my_script.sh"' | save -f ($m1 | path join "ygg.toml")
        "[[modules]]\nname = \"sh_mod\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        apply-links $home $plan --sandbox $sb
        # Verify script file is now executable on Unix
        let ls_res = (^ls -l $script_file | str trim)
        assert ($ls_res | str starts-with "-rwx")
    }
}

export def test_glob_dest_with_trailing_star [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "m")
        mkdir ($m | path join "bin")
        "#!/bin/sh\necho hi\n" | save -f ($m | path join "bin" "mytool")
        "name = \"m\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"bin/*\" = \"~/.local/bin/*\"\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"m\"\n" | save -f ($home | path join "host.toml")

        apply-links $home (resolve-effective-plan $home) --sandbox $sb
        assert (($sb | path join ".local/bin/mytool" | path exists))
        assert (not ($sb | path join ".local/bin/*" | path exists))
    }
}

export def test_windows_glob_file_copies_survive_repeated_apply [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "app_cfg")
        mkdir ($m | path join "cfg")
        "v1\n" | save -f ($m | path join "cfg" "a.yaml")

        'name = "app_cfg"
os = ["windows"]
[links]
"cfg/*" = "~/.config/app/*"' | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"app_cfg\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            apply-links $home $plan --sandbox $sb
            apply-links $home $plan --sandbox $sb

            let target = ($sb | path join ".config" "app" "a.yaml")
            let state_json = ($home | path join ".state" "state.json")
            assert equal ($target | path type) "file"
            assert equal (open --raw $target) "v1\n"
            assert ($target in ((open $state_json).copies | columns))
            let backups = (safe-glob ($home | path join ".state" "backups" "**" "a.yaml"))
            assert ($backups | is-empty)
        }
    }
}

export def test_windows_single_file_link_survives_repeated_apply [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "app_cfg")
        mkdir $m
        "v1\n" | save -f ($m | path join "app.toml")

        'name = "app_cfg"
os = ["windows"]
[links]
"app.toml" = "~/.config/app.toml"' | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"app_cfg\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            apply-links $home $plan --sandbox $sb
            apply-links $home $plan --sandbox $sb
            apply-links $home $plan --sandbox $sb

            let target = ($sb | path join ".config" "app.toml")
            assert equal (open --raw $target) "v1\n"
            let backups = (safe-glob ($home | path join ".state" "backups" "**" "app.toml"))
            assert ($backups | is-empty)
        }
    }
}

export def test_windows_copy_three_way_for_link_and_glob [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "mod1")
        mkdir ($m | path join "cfg")
        "init-single\n" | save -f ($m | path join "single.toml")
        "init-glob\n" | save -f ($m | path join "cfg" "file.txt")

        'name = "mod1"
os = ["windows"]
[links]
"single.toml" = "~/.config/single.toml"
"cfg/*" = "~/.config/cfg/*"' | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"mod1\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            apply-links $home $plan --sandbox $sb

            let target_single = ($sb | path join ".config" "single.toml")
            let target_glob = ($sb | path join ".config" "cfg" "file.txt")
            let repo_single = ($m | path join "single.toml")
            let repo_glob = ($m | path join "cfg" "file.txt")

            assert equal (open --raw $target_single) "init-single\n"
            assert equal (open --raw $target_glob) "init-glob\n"

            # 1. Host edit -> apply -> module updated
            "host-edit-single\n" | save -f $target_single
            "host-edit-glob\n" | save -f $target_glob
            apply-links $home $plan --sandbox $sb
            assert equal (open --raw $repo_single) "host-edit-single\n"
            assert equal (open --raw $repo_glob) "host-edit-glob\n"

            # 2. Module edit -> apply -> host updated
            "mod-edit-single\n" | save -f $repo_single
            "mod-edit-glob\n" | save -f $repo_glob
            apply-links $home $plan --sandbox $sb
            assert equal (open --raw $target_single) "mod-edit-single\n"
            assert equal (open --raw $target_glob) "mod-edit-glob\n"

            # 3. Both sides different -> apply -> neither modified (conflict)
            "both-host-single\n" | save -f $target_single
            "both-mod-single\n" | save -f $repo_single
            "both-host-glob\n" | save -f $target_glob
            "both-mod-glob\n" | save -f $repo_glob
            apply-links $home $plan --sandbox $sb
            assert equal (open --raw $target_single) "both-host-single\n"
            assert equal (open --raw $repo_single) "both-mod-single\n"
            assert equal (open --raw $target_glob) "both-host-glob\n"
            assert equal (open --raw $repo_glob) "both-mod-glob\n"

            # 4. Apply with --force -> host = module, previous host version in backups
            apply-links $home $plan --sandbox $sb --force
            assert equal (open --raw $target_single) "both-mod-single\n"
            assert equal (open --raw $target_glob) "both-mod-glob\n"

            let b_single = (safe-glob ($home | path join ".state" "backups" "**" "single.toml"))
            assert equal ($b_single | length) 1
            assert equal (open --raw ($b_single | first)) "both-host-single\n"

            let b_glob = (safe-glob ($home | path join ".state" "backups" "**" "file.txt"))
            assert equal ($b_glob | length) 1
            assert equal (open --raw ($b_glob | first)) "both-host-glob\n"
        }
    }
}

export def test_windows_stale_copy_with_host_edit_goes_to_backups [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "app_cfg")
        mkdir ($m | path join "cfg")
        "v1\n" | save -f ($m | path join "cfg" "a.yaml")

        'name = "app_cfg"
os = ["windows"]
[links]
"cfg/*" = "~/.config/app/*"' | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"app_cfg\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            apply-links $home $plan --sandbox $sb

            let target = ($sb | path join ".config" "app" "a.yaml")
            assert ($target | path exists)

            # Host edit
            "edited-on-host\n" | save -f $target

            # Remove file from module
            rm ($m | path join "cfg" "a.yaml")

            # Apply again to prune stale links/copies
            let new_plan = (resolve-effective-plan $home)
            apply-links $home $new_plan --sandbox $sb

            assert (not ($target | path exists))
            let backups = (safe-glob ($home | path join ".state" "backups" "**" "a.yaml"))
            assert equal ($backups | length) 1
            assert equal (open --raw ($backups | first)) "edited-on-host\n"
        }
    }
}

export def test_windows_stale_unedited_copy_is_removed_without_backup [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "app_cfg")
        mkdir ($m | path join "cfg")
        "v1\n" | save -f ($m | path join "cfg" "a.yaml")

        'name = "app_cfg"
os = ["windows"]
[links]
"cfg/*" = "~/.config/app/*"' | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"app_cfg\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            apply-links $home $plan --sandbox $sb

            let target = ($sb | path join ".config" "app" "a.yaml")
            assert ($target | path exists)

            # Remove file from module
            rm ($m | path join "cfg" "a.yaml")

            # Apply again to prune stale links/copies
            let new_plan = (resolve-effective-plan $home)
            apply-links $home $new_plan --sandbox $sb

            assert (not ($target | path exists))
            let backups = (safe-glob ($home | path join ".state" "backups" "**" "a.yaml"))
            assert ($backups | is-empty)
        }
    }
}

export def test_windows_copy_turned_directory_is_backed_up [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "mod1")
        mkdir $m
        "file-content\n" | save -f ($m | path join "item")

        'name = "mod1"
os = ["windows"]
[links]
"item" = "~/.config/item"' | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"mod1\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            # 1. First apply: "item" is a single file copy
            let plan1 = (resolve-effective-plan $home)
            apply-links $home $plan1 --sandbox $sb
            let target = ($sb | path join ".config" "item")
            assert equal ($target | path type) "file"
            assert equal (open --raw $target) "file-content\n"

            # 2. In module, replace file "item" with a directory "item" containing "sub.txt"
            rm ($m | path join "item")
            mkdir ($m | path join "item")
            "sub-content\n" | save -f ($m | path join "item" "sub.txt")

            # 3. Second apply: file should be backed up and junction (symlink) created without error
            let plan2 = (resolve-effective-plan $home)
            apply-links $home $plan2 --sandbox $sb
            assert equal ($target | path type) "symlink"
            assert equal (open --raw ($target | path join "sub.txt")) "sub-content\n"

            let backups = (safe-glob ($home | path join ".state" "backups" "**" "item"))
            assert equal ($backups | length) 1
            assert equal (open --raw ($backups | first)) "file-content\n"
        }
    }
}

export def test_ensure_executable_sets_mode_and_suppresses_stderr [] {
    if $nu.os-info.family == "windows" { return }
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "m")
        mkdir ($m | path join "bin")
        let s = ($m | path join "bin" "tool.sh")
        "#!/bin/sh\necho ok\n" | save -f $s
        ^chmod 0644 $s
        'name = "m"
os = ["linux", "windows", "macos"]
[links]
"bin/tool.sh" = "~/.local/bin/tool.sh"
' | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"m\"\n" | save -f ($home | path join "host.toml")

        apply-links $home (resolve-effective-plan $home) --sandbox $sb
        let mode = (ls -lD $s | get 0.mode)
        let m9 = ($mode | str substring (($mode | str length) - 9)..)
        assert ($m9 =~ '^..x')
    }
}

export def test_resolve_link_targets_priority_rules_and_collisions [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let early = ($home | path join "modules" "early")
        let late = ($home | path join "modules" "late")
        mkdir ($early | path join "pc") ($early | path join "zz") ($late | path join "cfg")
        "early-pc-a\n" | save -f ($early | path join "pc" "a.kdl")
        "early-scoped\n" | save -f ($early | path join "a.kdl")
        "early-base-other\n" | save -f ($early | path join "other.kdl")
        "early-zz-a\n" | save -f ($early | path join "zz" "a.kdl")
        "early-zz-b\n" | save -f ($early | path join "zz" "b.kdl")
        "early-same\n" | save -f ($early | path join "same.txt")
        "late-cfg-a\n" | save -f ($late | path join "cfg" "a.kdl")
        "late-cfg-b\n" | save -f ($late | path join "cfg" "b.kdl")
        "late-same\n" | save -f ($late | path join "same.txt")

        # Early module: explicit scope link into a dir that a LATER module globs into;
        # base key "a.kdl" retargeted by the scope must beat base glob "zz/*".
        'name = "early"
os = ["linux", "windows", "macos"]
[links]
"a.kdl" = "~/.config/y/other.kdl"
"zz/*" = "~/.config/y/*"
"same.txt" = "~/.config/same.txt"
[scope.pc.links]
"pc/a.kdl" = "~/.config/app/a.kdl"
"a.kdl" = "~/.config/y/a.kdl"
' | save -f ($early | path join "ygg.toml")

        # Late module: glob over ~/.config/app and an ABSOLUTE path equal to early's "~/.config/same.txt"
        let abs_same = ($sb | path join ".config" "same.txt" | str replace --all '\' '/')
        ('name = "late"
os = ["linux", "windows", "macos"]
[links]
"cfg/*" = "~/.config/app/*"
"same.txt" = "' + $abs_same + '"
') | save -f ($late | path join "ygg.toml")

        '[[modules]]
name = "early"
scopes = ["pc"]
[[modules]]
name = "late"
' | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        let resolved = (resolve-link-targets $plan --sandbox $sb)
        let t = $resolved.targets
        let app_a = ($sb | path join ".config" "app" "a.kdl")
        let app_b = ($sb | path join ".config" "app" "b.kdl")
        let y_a = ($sb | path join ".config" "y" "a.kdl")
        let y_b = ($sb | path join ".config" "y" "b.kdl")
        let y_other = ($sb | path join ".config" "y" "other.kdl")

        # Rule 1: explicit scope link of EARLY module beats glob of LATE module
        let w_app_a = ($t | where dest == $app_a)
        assert equal ($w_app_a | length) 1
        assert equal ($w_app_a | first | get module) "early"
        assert equal ($w_app_a | first | get src | str replace --all '\' '/') ($early | path join "pc" "a.kdl" | str replace --all '\' '/')
        assert equal ($w_app_a | first | get is_glob_child) false
        # Glob file not claimed by anyone else is still produced
        let w_app_b = ($t | where dest == $app_b | first)
        assert equal $w_app_b.module "late"
        assert equal $w_app_b.is_glob_child true
        assert equal $w_app_b.glob_dest_dir ($sb | path join ".config" "app")

        # Rule 3 inside one module: scope-retargeted key beats base glob zz/*
        let w_y_a = ($t | where dest == $y_a | first)
        assert equal $w_y_a.src ($early | path join "a.kdl")
        assert equal ($t | where dest == $y_other | length) 0
        assert equal ($t | where dest == $y_b | first | get src) ($early | path join "zz" "b.kdl")

        # "~/x" and absolute path are one target; later module wins (rule 2)
        let w_same = ($t | where { |r| (normalize-case $r.dest) == (normalize-case $abs_same) })
        assert equal ($w_same | length) 1
        assert equal ($w_same | first | get module) "late"

        # Collisions: cross-module recorded, intra-module NOT recorded
        let c = $resolved.collisions
        let c_app_a = ($c | where dest == $app_a)
        assert equal ($c_app_a | length) 1
        assert equal ($c_app_a | first | get winner_module) "early"
        assert equal ($c_app_a | first | get loser_module) "late"
        assert equal ($c | where dest == $y_a | length) 0
        assert equal ($c | where { |r| ($r.dest | path basename) == "same.txt" } | length) 1
        assert ($resolved.nesting_conflicts | is-empty)

        # Unique destinations only
        assert equal ($t | get dest | uniq | length) ($t | length)

        # apply-links honours the resolution, and a second apply keeps glob/explicit overlap stable
        apply-links $home $plan --sandbox $sb | ignore
        assert equal (open --raw $app_a) "early-pc-a\n"
        assert equal (open --raw $app_b) "late-cfg-b\n"
        assert equal (open --raw $y_a) "early-scoped\n"
        assert equal (open --raw $abs_same) "late-same\n"
        let ino1 = (stat-inode $app_a)
        let res2 = (apply-links $home $plan --sandbox $sb)
        assert equal (stat-inode $app_a) $ino1
        assert ($res2.applied | is-empty)
    }

    # Nesting: an explicit directory link that is a parent of another target
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "m1")
        let m2 = ($home | path join "modules" "m2")
        mkdir ($m1 | path join "dirsrc") $m2
        "x\n" | save -f ($m1 | path join "dirsrc" "inner.txt")
        "f\n" | save -f ($m2 | path join "f.txt")
        "name = \"m1\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"dirsrc\" = \"~/.config/nest\"\n" | save -f ($m1 | path join "ygg.toml")
        "name = \"m2\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"f.txt\" = \"~/.config/nest/f.txt\"\n" | save -f ($m2 | path join "ygg.toml")
        "[[modules]]\nname = \"m1\"\n[[modules]]\nname = \"m2\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        let resolved = (resolve-link-targets $plan --sandbox $sb)
        let parent = ($resolved.targets | where key == "dirsrc" | first)
        assert equal $parent.is_dir true
        let n = $resolved.nesting_conflicts
        assert equal ($n | length) 1
        assert equal ($n | first | get parent_dest) ($sb | path join ".config" "nest")
        assert equal ($n | first | get child_dest) ($sb | path join ".config" "nest" "f.txt")
        assert equal ($n | first | get module) "m2"
        assert equal ($n | first | get key) "f.txt"

        # Nesting is reported by preflight-check (before package managers)
        let ops = (compute-link-ops $home $resolved --sandbox $sb)
        let problems = (preflight-check $home $plan $resolved $ops --sandbox $sb)
        assert equal ($problems | get reason) ["nesting_conflict"]
        assert ($problems | first | get detail | str contains "ownership conflict")

        # Nesting is an error even in dry-run, and nothing is created
        let err = (try { apply-links $home $plan --sandbox $sb --dry-run; "" } catch { |e| $e.msg })
        assert ($err | str contains "ownership conflict")
        assert (not ($sb | path join ".config" "nest" | path exists))
    }
}

export def test_link_target_matches_and_idempotent_inode [] {
    if $nu.os-info.family == "windows" { return }
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let wt1 = ($home | path join "wt1")
        let wt2 = ($home | path join "wt2")
        let manifest = "name = \"m\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"conf.toml\" = \"~/.config/conf.toml\"\n\"dirA\" = \"~/.config/thedir\"\n"
        for wt in [$wt1, $wt2] {
            mkdir ($wt | path join "dirA") ($wt | path join "dirB")
            "a\n" | save -f ($wt | path join "dirA" "x.txt")
            "b\n" | save -f ($wt | path join "dirB" "x.txt")
            $manifest | save -f ($wt | path join "ygg.toml")
        }
        "v1\n" | save -f ($wt1 | path join "conf.toml")
        "v2\n" | save -f ($wt2 | path join "conf.toml")
        mkdir ($home | path join "modules")
        let mod_link = ($home | path join "modules" "m")
        ^ln -s $wt1 $mod_link
        "[[modules]]\nname = \"m\"\n" | save -f ($home | path join "host.toml")

        let conf = ($sb | path join ".config" "conf.toml")
        let thedir = ($sb | path join ".config" "thedir")

        # 1. Repeated apply is a no-op: same inode, empty applied
        let r1 = (apply-links $home (resolve-effective-plan $home) --sandbox $sb)
        assert equal ($r1.applied | length) 2
        let ino_conf = (stat-inode $conf)
        let ino_dir = (stat-inode $thedir)
        let r2 = (apply-links $home (resolve-effective-plan $home) --sandbox $sb)
        assert ($r2.applied | is-empty)
        assert equal (stat-inode $conf) $ino_conf
        assert equal (stat-inode $thedir) $ino_dir

        # 2. Retarget module symlink to another worktree with the same files: still a match, inode kept
        ^ln -sfn $wt2 $mod_link
        assert (link-target-matches $conf ($mod_link | path join "conf.toml"))
        let r3 = (apply-links $home (resolve-effective-plan $home) --sandbox $sb)
        assert ($r3.applied | is-empty)
        assert equal (stat-inode $conf) $ino_conf
        assert equal (open --raw $conf) "v2\n"

        # 3. Source change -> atomic swap; no .ygg-tmp-* next to dest nor inside old dir
        "name = \"m\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"conf.toml\" = \"~/.config/conf.toml\"\n\"dirB\" = \"~/.config/thedir\"\n" | save -f ($wt2 | path join "ygg.toml")
        let r4 = (apply-links $home (resolve-effective-plan $home) --sandbox $sb)
        assert equal $r4.applied [$thedir]
        assert equal ($thedir | path type) "symlink"
        assert equal (link-literal-target $thedir) ($mod_link | path join "dirB")
        assert equal (open --raw ($thedir | path join "x.txt")) "b\n"
        let tmp_near = (ls -a ($sb | path join ".config") | where { |it| ($it.name | path basename) =~ 'ygg-tmp' })
        let tmp_inside = (ls -a ($wt2 | path join "dirA") | where { |it| ($it.name | path basename) =~ 'ygg-tmp' })
        assert ($tmp_near | is-empty)
        assert ($tmp_inside | is-empty)
        assert (($wt2 | path join "dirA" "x.txt") | path exists)

        # 4. link-target-matches unit cases
        let lt = ($home | path join "lt")
        mkdir ($lt | path join "real")
        let src = ($lt | path join "real" "file")
        "s\n" | save -f $src
        let other = ($lt | path join "real" "other")
        "o\n" | save -f $other
        let abs_link = ($lt | path join "abs_link")
        ^ln -s $src $abs_link
        let rel_link = ($lt | path join "rel_link")
        ^ln -s "real/file" $rel_link
        let chain = ($lt | path join "chain")
        ^ln -s $abs_link $chain
        let plain = ($lt | path join "plain")
        "p\n" | save -f $plain
        assert (link-target-matches $abs_link $src)
        assert (link-target-matches $rel_link $src)
        assert (link-target-matches $chain $src)
        assert (not (link-target-matches $abs_link $other))
        assert (not (link-target-matches $plain $src))
        assert (not (link-target-matches ($lt | path join "missing") $src))

        # 5. Two dangling links to one missing path with different literal spelling (via dir symlink) do not match
        let alias = ($lt | path join "alias")
        ^ln -s ($lt | path join "real") $alias
        let dead1 = ($lt | path join "dead1")
        ^ln -s ($lt | path join "real" "missing") $dead1
        assert (not (link-target-matches $dead1 ($alias | path join "missing")))
        assert equal (normalize-case "/a/b/") "/a/b"
    }
}

export def test_dir_copy_kept_on_apply_and_backed_up_on_prune_and_unlink [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "m")
        mkdir ($m | path join "cfgdir")
        "mod\n" | save -f ($m | path join "cfgdir" "a.txt")
        "name = \"m\"\nos = [\"windows\"]\n[links]\n\"cfgdir\" = \"~/.config/cfgdir\"\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"m\"\n" | save -f ($home | path join "host.toml")
        let dest = ($sb | path join ".config" "cfgdir")

        # Simulate an RFC-006 fallback result: a real directory copy recorded as dir_copy
        mkdir $dest
        "host-edit\n" | save -f ($dest | path join "a.txt")
        mut st = (load-state $home)
        $st.links = ($st.links | upsert $dest { module: "m", src: ($m | path join "cfgdir"), type: "dir_copy", cmd_shim: "" })
        save-state $home $st

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            # Re-apply keeps the copy (OK with warning), no re-creation, no backup
            let r = (apply-links $home (resolve-effective-plan $home) --sandbox $sb)
            assert ($r.applied | is-empty)
            assert equal ($dest | path type) "dir"
            assert equal (open --raw ($dest | path join "a.txt")) "host-edit\n"
            assert equal ((load-state $home).links | get $dest | get type) "dir_copy"
            assert (safe-glob ($home | path join ".state" "backups" "**" "a.txt") | is-empty)

            # unlink-module moves the copy to backups instead of leaving it untracked
            assert equal (unlink-module $home "m") 1
            assert (not ($dest | path exists))
            let b = (safe-glob ($home | path join ".state" "backups" "**" "cfgdir" "a.txt"))
            assert equal ($b | length) 1
            assert equal (open --raw ($b | first)) "host-edit\n"
            assert (($m | path join "cfgdir" "a.txt") | path exists)

            # prune (link removed from manifest) also goes through backup-existing
            mkdir $dest
            "host-edit-2\n" | save -f ($dest | path join "a.txt")
            mut st2 = (load-state $home)
            $st2.links = ($st2.links | upsert $dest { module: "m", src: ($m | path join "cfgdir"), type: "dir_copy", cmd_shim: "" })
            save-state $home $st2
            "name = \"m\"\nos = [\"windows\"]\n" | save -f ($m | path join "ygg.toml")
            let r2 = (apply-links $home (resolve-effective-plan $home) --sandbox $sb)
            assert equal $r2.pruned [$dest]
            assert (not ($dest | path exists))
            let b2 = (safe-glob ($home | path join ".state" "backups" "**" "cfgdir" "a.txt") | each { |f| open --raw $f })
            assert ("host-edit-2\n" in $b2)
        }
    }
}

# Run nushell code in a child process with src modules loaded; returns `complete` record (stdout/stderr capture)
def run-link-nu [code: string]: nothing -> record {
    let src = ($env.FILE_PWD | path join ".." "src" | path expand)
    let prelude = ("use " + ($src | path join "state.nu") + " *; use " + ($src | path join "manifest.nu") + " *; use " + ($src | path join "link.nu") + " *; ")
    ^nu -c ($prelude + $code) | complete
}

export def test_compute_link_ops_and_prune_first_on_dir_to_glob_transition [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "dotfiles")
        mkdir ($m | path join "OpenRGB")
        "preset\n" | save -f ($m | path join "OpenRGB" "off.orp")
        "name = \"dotfiles\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"OpenRGB\" = { target = \"~/.config/OpenRGB\", mode = \"dir\" }\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"dotfiles\"\n" | save -f ($home | path join "host.toml")
        let dest = ($sb | path join ".config" "OpenRGB")

        # Fresh plan: LINK
        let p0 = (resolve-effective-plan $home)
        let ops0 = (compute-link-ops $home (resolve-link-targets $p0 --sandbox $sb) --sandbox $sb)
        assert equal ($ops0 | get op) ["LINK"]
        assert equal ($ops0 | first | get dest) $dest
        assert equal ($ops0 | columns | sort) ([op dest src module key detail src_hash dest_hash] | sort)

        apply-links $home $p0 --sandbox $sb | ignore
        assert (is-link-or-junction $dest)
        # Repeated plan: OK only
        let ops1 = (compute-link-ops $home (resolve-link-targets $p0 --sandbox $sb) --sandbox $sb)
        assert equal ($ops1 | get op) ["OK"]

        # Switch to glob: PRUNE of the own old link comes first, then LINK of the child
        "name = \"dotfiles\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"OpenRGB/*\" = \"~/.config/OpenRGB/*\"\n" | save -f ($m | path join "ygg.toml")
        let p1 = (resolve-effective-plan $home)
        let r1 = (resolve-link-targets $p1 --sandbox $sb)
        let ops2 = (compute-link-ops $home $r1 --sandbox $sb)
        assert equal ($ops2 | first | get op) "PRUNE"
        assert equal ($ops2 | first | get dest) $dest
        assert equal ($ops2 | first | get detail) "unlink"
        let expected_child_op = if $nu.os-info.family == "windows" { "COPY" } else { "LINK" }
        assert equal ($ops2 | where op == $expected_child_op | get dest) [($dest | path join "off.orp")]
        assert ((preflight-check $home $p1 $r1 $ops2 --sandbox $sb) | is-empty)

        let res = (apply-links $home $p1 --sandbox $sb)
        assert equal $res.pruned [$dest]
        assert ($res.failed | is-empty)
        assert equal ($dest | path type) "dir"
        assert equal (($dest | path join "off.orp") | path type) (if $nu.os-info.family == "windows" { "file" } else { "symlink" })
        assert equal (open --raw ($m | path join "OpenRGB" "off.orp")) "preset\n"
    }

    # Unmanaged symlink at the glob root stays an ownership conflict (preflight and apply-links)
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "dotfiles")
        mkdir ($m | path join "OpenRGB") ($sb | path join "elsewhere") ($sb | path join ".config")
        "preset\n" | save -f ($m | path join "OpenRGB" "off.orp")
        "foreign\n" | save -f ($sb | path join "elsewhere" "keep.txt")
        let dest = ($sb | path join ".config" "OpenRGB")
        test-link-dir ($sb | path join "elsewhere") $dest
        "name = \"dotfiles\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"OpenRGB/*\" = \"~/.config/OpenRGB/*\"\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"dotfiles\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        let r = (resolve-link-targets $plan --sandbox $sb)
        let ops = (compute-link-ops $home $r --sandbox $sb)
        assert (($ops | where op == "PRUNE") | is-empty)
        let problems = (preflight-check $home $plan $r $ops --sandbox $sb)
        assert equal ($problems | get reason) ["ownership_conflict"]
        let err = (try { apply-links $home $plan --sandbox $sb; "" } catch { |e| $e.msg })
        assert ($err | str contains "ownership_conflict")
        assert (is-link-or-junction $dest)
        assert (not (($sb | path join "elsewhere" "off.orp") | path exists))
        assert equal (ls ($sb | path join "elsewhere") | length) 1
    }
}

export def test_shadowed_files_blocks_unconfirmed_dir_replacement [] {
    let setup = { |home: string, link_value: string|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "dotfiles")
        mkdir ($m | path join "OpenRGB") ($sb | path join ".config" "OpenRGB")
        "preset\n" | save -f ($m | path join "OpenRGB" "off.orp")
        "host-preset\n" | save -f ($sb | path join ".config" "OpenRGB" "off.orp")
        "runtime\n" | save -f ($sb | path join ".config" "OpenRGB" "profile.orp")
        "calib\n" | save -f ($sb | path join ".config" "OpenRGB" ".calib")
        ("name = \"dotfiles\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"OpenRGB\" = " + $link_value + "\n") | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"dotfiles\"\n" | save -f ($home | path join "host.toml")
    }

    # 1. Plain directory link over a real host dir with extra files -> shadowed_files, host untouched
    with-temp-ygg { |home|
        do $setup $home '"~/.config/OpenRGB"'
        let sb = ($home | path join "sb")
        let dest = ($sb | path join ".config" "OpenRGB")
        let src = ($home | path join "modules" "dotfiles" "OpenRGB")
        assert equal (shadowed-files $dest $src) [".calib", "profile.orp"]

        let plan = (resolve-effective-plan $home)
        let r = (resolve-link-targets $plan --sandbox $sb)
        let ops = (compute-link-ops $home $r --sandbox $sb)
        assert equal ($ops | get op) ["BACKUP_REPLACE"]
        let problems = (preflight-check $home $plan $r $ops --sandbox $sb)
        assert equal ($problems | get reason) ["shadowed_files"]
        let detail = ($problems | first | get detail)
        assert ($detail | str contains "profile.orp")
        assert ($detail | str contains ".calib")
        assert ($detail | str contains "mode = \"dir\"")
        assert ($detail | str contains "--force")
        assert ($detail | str contains "OpenRGB/*")

        let err = (try { apply-links $home $plan --sandbox $sb; "" } catch { |e| $e.msg })
        assert ($err | str contains "shadowed_files")
        assert equal ($dest | path type) "dir"
        assert equal (ls -a $dest | length) 3
        assert (safe-glob ($home | path join ".state" "backups" "**" "*") | is-empty)

        # --force: passes with a warning; old dir is moved into .state/backups with a notice
        let pf = (run-link-nu ("let p = (resolve-effective-plan '" + $home + "'); let r = (resolve-link-targets $p --sandbox '" + $sb + "'); let o = (compute-link-ops '" + $home + "' $r --force --sandbox '" + $sb + "'); preflight-check '" + $home + "' $p $r $o --force --sandbox '" + $sb + "' | length"))
        assert equal $pf.exit_code 0
        assert equal ($pf.stdout | str trim) "0"
        assert ($pf.stderr | str contains "profile.orp")
        let ap = (run-link-nu ("apply-links '" + $home + "' (resolve-effective-plan '" + $home + "') --force --sandbox '" + $sb + "' | to nuon"))
        assert equal $ap.exit_code 0
        assert ($ap.stderr | str contains ("[ygg] Backed up existing '" + $dest + "'"))
        assert equal ($dest | path type) "symlink"
        let bk = (safe-glob ($home | path join ".state" "backups" "**" "OpenRGB" "profile.orp"))
        assert equal ($bk | length) 1
        assert ((($bk | first | path dirname) | path join ".calib") | path exists)
    }

    # 2. mode = "dir" confirms the replacement: warning + backup
    with-temp-ygg { |home|
        do $setup $home '{ target = "~/.config/OpenRGB", mode = "dir" }'
        let sb = ($home | path join "sb")
        let dest = ($sb | path join ".config" "OpenRGB")
        let plan = (resolve-effective-plan $home)
        let r = (resolve-link-targets $plan --sandbox $sb)
        assert ((preflight-check $home $plan $r (compute-link-ops $home $r --sandbox $sb) --sandbox $sb) | is-empty)
        let ap = (run-link-nu ("apply-links '" + $home + "' (resolve-effective-plan '" + $home + "') --sandbox '" + $sb + "' | to nuon"))
        assert equal $ap.exit_code 0
        assert ($ap.stderr | str contains "profile.orp")
        assert ($ap.stderr | str contains "[ygg] Backed up existing")
        assert equal ($dest | path type) "symlink"
        assert equal (safe-glob ($home | path join ".state" "backups" "**" "OpenRGB" "profile.orp") | length) 1
    }

    # 3. Host dir whose files all exist in the source: no shadowing, preflight passes
    with-temp-ygg { |home|
        do $setup $home '"~/.config/OpenRGB"'
        let sb = ($home | path join "sb")
        rm ($sb | path join ".config" "OpenRGB" "profile.orp") ($sb | path join ".config" "OpenRGB" ".calib")
        let plan = (resolve-effective-plan $home)
        let r = (resolve-link-targets $plan --sandbox $sb)
        assert ((preflight-check $home $plan $r (compute-link-ops $home $r --sandbox $sb) --sandbox $sb) | is-empty)
    }

    # 4. mode = "dir" with a file source -> invalid_mode_source
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "dotfiles")
        mkdir $m
        "x\n" | save -f ($m | path join "OpenRGB")
        "name = \"dotfiles\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"OpenRGB\" = { target = \"~/.config/OpenRGB\", mode = \"dir\" }\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"dotfiles\"\n" | save -f ($home | path join "host.toml")
        let plan = (resolve-effective-plan $home)
        let r = (resolve-link-targets $plan --sandbox $sb)
        let problems = (preflight-check $home $plan $r (compute-link-ops $home $r --sandbox $sb) --sandbox $sb)
        assert equal ($problems | get reason) ["invalid_mode_source"]
    }
}

export def test_ensure_executable_follows_symlinked_source [] {
    if $nu.os-info.family == "windows" { return }
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "m")
        mkdir ($m | path join "bin") ($m | path join "real")
        let real = ($m | path join "real" "tool.sh")
        "#!/bin/sh\necho ok\n" | save -f $real
        ^chmod 0644 $real
        ^ln -s $real ($m | path join "bin" "tool.sh")
        "name = \"m\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"bin/tool.sh\" = \"~/.local/bin/tool.sh\"\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"m\"\n" | save -f ($home | path join "host.toml")

        apply-links $home (resolve-effective-plan $home) --sandbox $sb | ignore
        let mode = (ls -lD $real | get 0.mode)
        let m9 = ($mode | str substring (($mode | str length) - 9)..)
        assert ($m9 =~ '^..x')
    }
}

export def test_is_dir_consistent_for_symlinked_dir_sources [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "m")
        mkdir ($m | path join "realdir") ($m | path join "g")
        "x\n" | save -f ($m | path join "realdir" "x.txt")
        test-link-dir ($m | path join "realdir") ($m | path join "g" "linked")
        test-link-dir ($m | path join "realdir") ($m | path join "explicit")
        "name = \"m\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"g/*\" = \"~/.config/g/*\"\n\"explicit\" = \"~/.config/explicit\"\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"m\"\n" | save -f ($home | path join "host.toml")
        let t = (resolve-link-targets (resolve-effective-plan $home) --sandbox $sb).targets
        let glob_child = ($t | where key == "g/*" | first)
        let explicit = ($t | where key == "explicit" | first)
        assert equal $glob_child.is_dir $explicit.is_dir
    }
}

export def test_forget_prune_children_use_normal_link_table [] {
    # Managed dir link "X" was replaced by the app with a real directory; manifest switches to "X/*"
    let setup = { |home: string|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "d")
        mkdir ($m | path join "X" "sub")
        "mod-f\n" | save -f ($m | path join "X" "f.txt")
        "mod-a\n" | save -f ($m | path join "X" "sub" "a.txt")
        "name = \"d\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"X\" = { target = \"~/.config/X\", mode = \"dir\" }\n" | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"d\"\n" | save -f ($home | path join "host.toml")
        apply-links $home (resolve-effective-plan $home) --sandbox $sb | ignore
        let x = ($sb | path join ".config" "X")
        ^rm $x
        mkdir ($x | path join "sub")
        "host-f\n" | save -f ($x | path join "f.txt")
        "host-a\n" | save -f ($x | path join "sub" "a.txt")
        "name = \"d\"\nos = [\"linux\", \"windows\", \"macos\"]\n[links]\n\"X/*\" = \"~/.config/X/*\"\n" | save -f ($m | path join "ygg.toml")
        $x
    }

    # 1. Children over real host entries -> BACKUP_REPLACE (not LINK); shadowed dir blocks without --force
    with-temp-ygg { |home|
        let x = (do $setup $home)
        let sb = ($home | path join "sb")
        "host-only\n" | save -f ($x | path join "sub" "extra.txt")
        let plan = (resolve-effective-plan $home)
        let r = (resolve-link-targets $plan --sandbox $sb)
        let ops = (compute-link-ops $home $r --sandbox $sb)
        assert equal ($ops | where op == "PRUNE" | get detail) ["forget"]
        assert equal ($ops | where op == "BACKUP_REPLACE" | get dest | sort) ([($x | path join "f.txt"), ($x | path join "sub")] | sort)
        assert (($ops | where op == "LINK") | is-empty)
        assert equal ((preflight-check $home $plan $r $ops --sandbox $sb) | get reason) ["shadowed_files"]
        let err = (try { apply-links $home $plan --sandbox $sb; "" } catch { |e| $e.msg })
        assert ($err | str contains "shadowed_files")
        assert equal (($x | path join "sub") | path type) "dir"

        # --force: both replaced via backups, no stray link inside the host directory
        let res = (apply-links $home $plan --force --sandbox $sb)
        assert ($res.failed | is-empty)
        assert equal ($x | path type) "dir"
        assert (is-link-or-junction ($x | path join "sub"))
        let expected_file_type = if $nu.os-info.family == "windows" { "file" } else { "symlink" }
        assert equal (($x | path join "f.txt") | path type) $expected_file_type
        assert (not ((($home | path join "modules" "d" "X" "sub" "sub")) | path exists))
        assert equal (safe-glob ($home | path join ".state" "backups" "**" "sub" "extra.txt") | length) 1
        assert equal (safe-glob ($home | path join ".state" "backups" "**" "X" "f.txt") | each { |f| open --raw $f }) ["host-f\n"]
    }

    # 2. Without host-only files: BACKUP_REPLACE passes preflight and apply succeeds (no "File exists")
    with-temp-ygg { |home|
        let x = (do $setup $home)
        let sb = ($home | path join "sb")
        let res = (apply-links $home (resolve-effective-plan $home) --sandbox $sb)
        assert ($res.failed | is-empty)
        let expected_file_type = if $nu.os-info.family == "windows" { "file" } else { "symlink" }
        assert equal (($x | path join "f.txt") | path type) $expected_file_type
        assert (is-link-or-junction ($x | path join "sub"))
        assert equal (open --raw ($x | path join "sub" "a.txt")) "mod-a\n"
        let expected_link_type = if $nu.os-info.family == "windows" { "junction" } else { "symlink" }
        assert equal ((load-state $home).links | get ($x | path join "sub") | get type) $expected_link_type
    }
}

export def test_preflight_rejects_bad_service_manager_and_name [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let bad_mgr = (preflight-check $home { services: { rm: { enable: ["x"] } } } --quiet)
        assert equal ($bad_mgr | where key == "services" | length) 1
        let bad_name = (preflight-check $home { services: { systemd: { user: { enable: ["a; b"] } } } } --quiet)
        assert equal ($bad_name | where key == "services" | length) 1
        let ok = (preflight-check $home { services: { systemd: { user: { enable: ["a@b.service"], restart_on_change: { "c-d_e:f.service": ["k"] } } } } } --quiet)
        assert equal ($ok | where key == "services") []
    }
}

export def test_preflight_rejects_service_name_starting_with_dash [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let p = (preflight-check $home { services: { systemd: { user: { enable: ["--now"] } } } } --quiet)
        assert equal ($p | where key == "services" | length) 1
    }
}

export def test_preflight_launchd_accepts_label_rejects_path [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let ok = (preflight-check $home { services: { launchd: { enable: ["com.example.agent"] } } } --quiet)
        assert equal ($ok | where key == "services") []
        let bad = (preflight-check $home { services: { launchd: { enable: ["~/Library/LaunchAgents/x.plist"] } } } --quiet)
        assert equal ($bad | where key == "services" | length) 1
    }
}

export def test_preflight_rejects_invalid_env_and_alias_names [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let bad_env = (preflight-check $home { env: { "A; rm -rf ~": "x" } } --quiet)
        assert equal ($bad_env | where key == "env" | length) 1
        let bad_alias = (preflight-check $home { aliases: { "k x": "y" } } --quiet)
        assert equal ($bad_alias | where key == "aliases" | length) 1
        let ok = (preflight-check $home { env: { GOOD_1: "x" }, aliases: { "g.st-1": "y" } } --quiet)
        assert equal ($ok | where { |p| $p.key in ["env", "aliases"] }) []
    }
}

export def test_preflight_rejects_invalid_secrets_key [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        "[env]\n\"A; rm\" = \"x\"\nGOOD = \"y\"" | save -f ($home | path join "secrets.toml")
        let p = (preflight-check $home {} --quiet)
        assert equal ($p | where key == "env" | length) 1
        assert ((($p | where key == "env").0.detail) | str contains "secrets.toml")
    }
}

# A logical non-Windows override on a real Windows host must not switch the filesystem strategy:
# files are still 3-way copies and directories junctions (there is no native `ln -s`)
export def test_apply_links_real_windows_ignores_unix_override [] {
    if $nu.os-info.family != "windows" { return }
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m = ($home | path join "modules" "app")
        mkdir ($m | path join "cfgdir")
        "a\n" | save -f ($m | path join "app.conf")
        "b\n" | save -f ($m | path join "cfgdir" "b.conf")
        'name = "app"
os = ["linux"]
[links]
"app.conf" = "~/.config/app/app.conf"
"cfgdir" = "~/.config/app/cfgdir"' | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"app\"\n" | save -f ($home | path join "host.toml")

        let r = (with-env { YGG_HOST_OS_OVERRIDE: "cachyos" } {
            apply-links $home (resolve-effective-plan $home) --sandbox $sb
        })
        assert equal ($r.failed | length) 0 $"no failed links expected: ($r.failed | to json -r)"

        let links = ((load-state $home).links | transpose dest entry)
        let file_dest = ($sb | path join ".config" "app" "app.conf")
        let dir_dest = ($sb | path join ".config" "app" "cfgdir")
        let file_entry = ($links | where { |l| (normalize-case $l.dest) == (normalize-case $file_dest) } | get -o 0.entry)
        let dir_entry = ($links | where { |l| (normalize-case $l.dest) == (normalize-case $dir_dest) } | get -o 0.entry)
        assert equal ($file_entry.type? | default "") "copy"
        assert equal ($dir_entry.type? | default "") "junction"
        assert equal ($file_dest | path type) "file"
        assert equal (open --raw $file_dest) "a\n"
        assert (is-link-or-junction $dir_dest)
    }
}

# regression: #22
export def test_classify_fs_error_locked_samples [] {
    assert equal (classify-fs-error "The process cannot access the file because it is being used by another process. (os error 32)").kind "locked"
    assert equal (classify-fs-error "lock violation (os error 33)").kind "locked"
    assert equal (classify-fs-error "Access is denied. (os error 5)").kind "other"
    assert equal (classify-fs-error "Access is denied. (os error 5)" --dir-target).kind "locked"
    assert equal (classify-fs-error "No such file or directory (os error 2)") { kind: "other", hint: "" }
    assert ((classify-fs-error "(os error 32)").hint | str contains "re-run ygg apply")
}

# regression: #22
export def test_probe_locked_targets_mock [] {
    with-temp-ygg { |home|
        let a = ($home | path join "a"); mkdir $a
        let b = ($home | path join "b.txt"); "x" | save -f $b
        let c = ($home | path join "c"); mkdir $c
        let ops = [
            { op: "BACKUP_REPLACE", dest: $a, module: "m", key: "ka" }
            { op: "BACKUP_REPLACE", dest: $b, module: "m", key: "kb" }
            { op: "BACKUP_REPLACE", dest: $c, module: "m", key: "kc" }
            { op: "LINK", dest: ($home | path join "none"), module: "m", key: "kn" }
        ]
        let res = (with-env { YGG_MOCK_LOCKED_PATHS: $" ($a) ,,($b),($home | path join 'none')" } { probe-locked-targets $ops })
        assert equal ($res | get key | sort) ["ka", "kb"]
        assert ($res | all { |p| $p.reason == "target_locked" })
        assert (($a | path exists) and ($b | path exists))
        assert (ls $home | where name =~ 'ygg-probe' | is-empty)
    }
}

export def test_probe_locked_targets_real_rename_restores [] {
    with-temp-ygg { |home|
        let d = ($home | path join "d"); mkdir $d; "keep" | save -f ($d | path join "f.txt")
        let res = (with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_LOCKED_PATHS: "" } { probe-locked-targets [{ op: "BACKUP_REPLACE", dest: $d, module: "m", key: "k" }] })
        assert equal $res []
        assert equal (open --raw ($d | path join "f.txt")) "keep"
        assert (ls $home | where name =~ 'ygg-probe' | is-empty)
    }
}

# regression: #22
export def test_probe_locked_targets_trailing_slash [] {
    with-temp-ygg { |home|
        let d = ($home | path join "d_slash"); mkdir $d; "keep" | save -f ($d | path join "f.txt")
        let res = (with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_LOCKED_PATHS: "" } { probe-locked-targets [{ op: "BACKUP_REPLACE", dest: ($d + "/"), module: "m", key: "k" }] })
        assert equal $res []
        assert equal (open --raw ($d | path join "f.txt")) "keep"
        assert (ls $home | where name =~ 'ygg-probe' | is-empty)
    }
}

# regression: #54
export def test_save_3way_guards_and_skips_non_files [] {
    with-temp-ygg { |home|
        let sb = ($home | path join "sb")
        let m1 = ($home | path join "modules" "win")
        mkdir ($m1 | path join "cfg") ($sb | path join "cfg") ($sb | path join "glob_dir" "sub")
        let repo_file = ($m1 | path join "cfg" "app.conf")
        let host_file = ($sb | path join "cfg" "app.conf")
        "v1" | save -f $repo_file
        "v1" | save -f $host_file
        "g1" | save -f ($sb | path join "glob_dir" "a.conf")
        let dir_dest = ($sb | path join "cfg" "as_dir")
        mkdir $dir_dest

        let untracked_src = ($m1 | path join "cfg" "untracked.conf")
        let untracked_host = ($sb | path join "cfg" "untracked.conf")
        "mod-ver" | save -f $untracked_src
        "host-ver" | save -f $untracked_host

        'name = "win"
os = ["windows", "linux", "macos"]
[save]
"cfg/app.conf" = "~/cfg/app.conf"
"cfg/as_dir" = "~/cfg/as_dir"
"glob_out/picked.conf" = "~/glob_dir/*"
"cfg/untracked.conf" = "~/cfg/untracked.conf"' | save -f ($m1 | path join "ygg.toml")
        "[[modules]]\nname = \"win\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            # Seed baseline for cfg/app.conf via state.copies
            let h1 = ("v1" | hash sha256)
            save-state $home {
                links: {}
                copies: ({} | upsert $host_file { module: "win", src: $repo_file, dest: $host_file, last_synced_hash: $h1 })
                hashes: {}
                packages: {}
                acks: {}
                containers: []
            }

            # 1. Module-only update (src != last, host == last): must NOT be overwritten without --force
            "v2-mod" | save -f $repo_file
            let saved1 = (save-copied-files $home $plan --sandbox $sb)
            assert equal (open --raw $repo_file) "v2-mod"
            assert ($repo_file not-in $saved1)

            # 2. 3-way conflict (host != last, src != last): must NOT be overwritten without --force
            "v2-host" | save -f $host_file
            let saved2 = (save-copied-files $home $plan --sandbox $sb)
            assert equal (open --raw $repo_file) "v2-mod"
            assert ($repo_file not-in $saved2)

            # 3. Untracked [save] with differing existing module file: skipped without --force
            assert equal (open --raw $untracked_src) "mod-ver"
            assert ($untracked_src not-in $saved2)

            # 4. Non-file targets (directory at exact path and inside glob) do not crash; regular glob file saved
            assert (($m1 | path join "glob_out" "picked.conf" | path type) == "file")
            assert equal (open --raw ($m1 | path join "glob_out" "picked.conf")) "g1"

            # 5. --force overwrites module with host version
            let forced = (save-copied-files $home $plan --sandbox $sb --force)
            assert ($repo_file in $forced)
            assert equal (open --raw $repo_file) "v2-host"
            assert ($untracked_src in $forced)
            assert equal (open --raw $untracked_src) "host-ver"

            # 6. Host-only update (host != last, src == last): saved WITHOUT --force
            "v3-host" | save -f $host_file
            let saved3 = (save-copied-files $home $plan --sandbox $sb)
            assert ($repo_file in $saved3)
            assert equal (open --raw $repo_file) "v3-host"
        }
    }
}

# regression: #54
export def test_probe_locked_targets_recovers_orphaned_probe [] {
    with-temp-ygg { |home|
        # Target was renamed to `<dest>.ygg-probe` by a killed run, so compute-link-ops would emit LINK
        let d = ($home | path join "orphaned")
        let probe = ($d + ".ygg-probe")
        mkdir $probe
        "important" | save -f ($probe | path join "data.txt")
        with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_LOCKED_PATHS: "" } {
            let res = (probe-locked-targets [{ op: "LINK", dest: $d, module: "m", key: "k" }])
            assert equal $res []
            assert (($d | path type) == "dir")
            assert equal (open --raw ($d | path join "data.txt")) "important"
            assert (($probe | path type) == null)
        }

        # Both target and orphaned probe exist: must NOT overwrite either, report error
        mkdir $probe
        "stale" | save -f ($probe | path join "data.txt")
        with-env { YGG_HOST_OS_OVERRIDE: "windows", YGG_MOCK_LOCKED_PATHS: "" } {
            let res = (probe-locked-targets [{ op: "BACKUP_REPLACE", dest: $d, module: "m", key: "k" }])
            assert equal ($res | length) 1
            assert equal ($res | first | get reason) "target_locked"
            assert equal (open --raw ($d | path join "data.txt")) "important"
            assert equal (open --raw ($probe | path join "data.txt")) "stale"
        }
    }
}

# regression: #56
export def test_compute_link_ops_exposes_hashes_and_apply_links_reuses_precomputed [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let m = ($home | path join "modules" "app")
        mkdir $m
        "hello-content\n" | save -f ($m | path join "app.conf")
        "save-content\n" | save -f ($m | path join "prefs.json")
        'name = "app"
os = ["linux", "windows", "macos"]
[links]
"app.conf" = "~/.config/app/app.conf"
[save]
"prefs.json" = "~/.config/app/prefs.json"' | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"app\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            let resolved = (resolve-link-targets $plan --sandbox $sb)
            let ops = (compute-link-ops $home $resolved --sandbox $sb)
            let app_row = ($ops | where { |o| ($o.dest | path basename) == "app.conf" } | first)
            let save_row = ($ops | where { |o| ($o.dest | path basename) == "prefs.json" } | first)
            assert equal $app_row.src_hash ("hello-content\n" | hash sha256)
            assert equal $app_row.dest_hash ""
            assert equal $save_row.src_hash ("save-content\n" | hash sha256)
            assert equal $save_row.dest_hash ""

            let r = (apply-links $home $plan --sandbox $sb --resolved $resolved --ops $ops --skip-preflight)
            assert equal ($r.failed | length) 0
            let copies = (load-state $home).copies
            assert equal ($copies | get ($sb | path join ".config" "app" "app.conf")).last_synced_hash $app_row.src_hash
            assert equal ($copies | get ($sb | path join ".config" "app" "prefs.json")).last_synced_hash $save_row.src_hash

            # Second pass: both src_hash and dest_hash are populated and match
            let ops2 = (compute-link-ops $home $resolved --sandbox $sb)
            assert ($ops2 | all { |o| ($o.op == "OK") and ($o.src_hash != "") and ($o.src_hash == $o.dest_hash) })
        }
    }
}

# regression: #56
export def test_apply_links_noop_preserves_existing_cmd_shim [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        let m = ($home | path join "modules" "tools")
        mkdir ($m | path join "bin")
        "print 'hi'\n" | save -f ($m | path join "bin" "hello.nu")
        'name = "tools"
os = ["linux", "windows", "macos"]
[links]
"bin/hello.nu" = "~/.local/bin/hello.nu"' | save -f ($m | path join "ygg.toml")
        "[[modules]]\nname = \"tools\"\n" | save -f ($home | path join "host.toml")

        let shim = ($sb | path join ".local" "bin" "hello.cmd")
        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            apply-links $home $plan --sandbox $sb | ignore
            assert (($shim | path type) == "file")
            let marker = "@echo off\r\nsetlocal\r\nrem sentinel-no-rewrite\r\n"
            $marker | save -f $shim

            # No-op apply (op == "OK") must keep existing .cmd shim with setlocal untouched AND keep cmd_shim in state
            apply-links $home $plan --sandbox $sb | ignore
            assert equal (open --raw $shim) $marker
            let dest = ($sb | path join ".local" "bin" "hello.nu")
            assert equal ((load-state $home).links | get $dest).cmd_shim $shim

            # Legacy shim without setlocal must be migrated once even on op == "OK"
            "@echo off\r\nrem legacy\r\n" | save -f $shim
            apply-links $home $plan --sandbox $sb | ignore
            assert (open --raw $shim | str contains "setlocal")
        }
    }
}

# regression: #56
export def test_link_target_matches_fast_path_without_powershell [] {
    with-temp-ygg { |home|
        let src = ($home | path join "src_dir")
        let dest = ($home | path join "dest_link")
        mkdir $src
        test-link-dir $src $dest

        let bin_dir = ($home | path join "mock-bin")
        let log_file = ($home | path join "ps.log")
        let sh_body = "echo called >> \"$YGG_MOCK_PS_LOG\"\nexit 1"
        let cmd_body = "echo called>>\"%YGG_MOCK_PS_LOG%\"\r\nexit /b 1"
        write-mock-cli $bin_dir "powershell" $sh_body $cmd_body
        write-mock-cli $bin_dir "powershell.exe" $sh_body $cmd_body
        let src_dir = ($env.FILE_PWD | path join ".." "src" | path expand)
        let path_key = ($env | columns | where { |c| ($c | str lowercase) == "path" } | first)
        let sub_path = ($env | get $path_key | prepend $bin_dir | str join (char esep))
        let script = (
            "use link.nu [link-target-matches]; "
            + $"link-target-matches '($dest | str replace --all "'" "''")' '($src | str replace --all "'" "''")' | to json --raw"
        )
        let env_map = ({ YGG_MOCK_PS_LOG: $log_file } | insert $path_key $sub_path)
        let r = (with-env $env_map { ^($nu.current-exe) -I $src_dir -c $script | complete })
        assert equal $r.exit_code 0 $"child failed: ($r.stderr)"
        assert equal ($r.stdout | from json) true
        assert (not ($log_file | path exists)) "link-target-matches must not spawn powershell when path expand matches"
    }
}

# regression: batch-1-retro
export def test_apply_links_reports_copy_write_failure [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let mod_dir = ($home | path join "modules" "cpfail")
        mkdir $mod_dir
        "payload\n" | save -f ($mod_dir | path join "app.conf")
        'name = "cpfail"
os = ["linux", "windows", "macos", "cachyos"]
[save]
"app.conf" = "~/.config/cpfail/app.conf"
' | save -f ($mod_dir | path join "ygg.toml")
        "[[modules]]\nname = \"cpfail\"\n" | save -f ($home | path join "host.toml")

        let dest_dir = ($sb | path join ".config" "cpfail")
        let dest = ($dest_dir | path join "app.conf")
        mkdir $dest_dir
        let plan = (resolve-effective-plan $home)

        if $nu.os-info.family == "windows" {
            "existing\n" | save -f $dest
            ^attrib +R $dest | ignore
            let res = (try {
                apply-links $home $plan --sandbox $sb --force
            } catch { |e|
                ^attrib -R $dest | ignore
                error make { msg: $e.msg }
            })
            ^attrib -R $dest | ignore
            assert (($res.failed | length) == 1) $"expected 1 failed copy op, got ($res.failed | to json --raw)"
        } else {
            ^chmod 555 $dest_dir
            let res = (try {
                apply-links $home $plan --sandbox $sb
            } catch { |e|
                ^chmod 755 $dest_dir
                error make { msg: $e.msg }
            })
            ^chmod 755 $dest_dir
            assert (($res.failed | length) == 1) $"expected 1 failed copy op, got ($res.failed | to json --raw)"
        }
    }
}

# regression: #18
export def test_retarget_link_moved_between_modules [] {
    # 1. Live directory link moved from mod_a to mod_b (symlink on Unix, junction on Windows)
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let mod_a = ($home | path join "modules" "mod_a")
        let mod_b = ($home | path join "modules" "mod_b")
        let dest = ($sb | path join ".config" "scripts")
        mkdir ($mod_a | path join "scripts") $mod_b ($sb | path join ".config")
        "echo a\n" | save -f ($mod_a | path join "scripts" "run.sh")
        "name = \"mod_a\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n[links]\nscripts = \"~/.config/scripts\"\n" | save -f ($mod_a | path join "ygg.toml")
        "[[modules]]\nname = \"mod_a\"\n" | save -f ($home | path join "host.toml")

        let p0 = (resolve-effective-plan $home)
        apply-links $home $p0 --sandbox $sb | ignore
        assert (is-link-or-junction $dest)

        # Move scripts from mod_a to mod_b
        mkdir ($mod_b | path join "scripts")
        "echo b\n" | save -f ($mod_b | path join "scripts" "run.sh")
        "name = \"mod_a\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n" | save -f ($mod_a | path join "ygg.toml")
        "name = \"mod_b\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n[links]\nscripts = \"~/.config/scripts\"\n" | save -f ($mod_b | path join "ygg.toml")
        "[[modules]]\nname = \"mod_a\"\n[[modules]]\nname = \"mod_b\"\n" | save -f ($home | path join "host.toml")

        let p1 = (resolve-effective-plan $home)
        let r1 = (resolve-link-targets $p1 --sandbox $sb)
        let ops = (compute-link-ops $home $r1 --sandbox $sb)
        assert equal ($ops | get op) ["RETARGET"]
        assert equal ($ops | first | get detail) "from mod_a"
        assert equal ($ops | first | get module) "mod_b"
        assert ((preflight-check $home $p1 $r1 $ops --sandbox $sb) | is-empty)

        # Producer -> consumer: feed real compute-link-ops output into apply-links (no backup)
        let res = (apply-links $home $p1 --sandbox $sb --resolved $r1 --ops $ops --skip-preflight)
        assert ($res.failed | is-empty)
        assert equal $res.applied [$dest]
        assert (ls -a ($home | path join ".state" "backups") | is-empty)
        assert (link-target-matches $dest ($mod_b | path join "scripts"))
        assert equal ((load-state $home).links | get $dest | get module) "mod_b"

        let ops_after = (compute-link-ops $home $r1 --sandbox $sb)
        assert equal ($ops_after | get op) ["OK"]
    }

    # 2. Dangling link into removed mod_a/scripts still plans RETARGET (no backup)
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let mod_a = ($home | path join "modules" "mod_a")
        let mod_b = ($home | path join "modules" "mod_b")
        let dest = ($sb | path join ".config" "scripts")
        mkdir ($mod_b | path join "scripts") ($sb | path join ".config")
        "echo b\n" | save -f ($mod_b | path join "scripts" "run.sh")
        test-dangling-link ($mod_a | path join "scripts") $dest
        "name = \"mod_b\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n[links]\nscripts = \"~/.config/scripts\"\n" | save -f ($mod_b | path join "ygg.toml")
        "[[modules]]\nname = \"mod_b\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        let resolved = (resolve-link-targets $plan --sandbox $sb)
        let ops = (compute-link-ops $home $resolved --sandbox $sb)
        assert equal ($ops | get op) ["RETARGET"]
        assert equal ($ops | first | get detail) "from mod_a"
        assert ((preflight-check $home $plan $resolved $ops --sandbox $sb) | is-empty)

        let res = (apply-links $home $plan --sandbox $sb --resolved $resolved --ops $ops --skip-preflight)
        assert ($res.failed | is-empty)
        assert (ls -a ($home | path join ".state" "backups") | is-empty)
        assert (link-target-matches $dest ($mod_b | path join "scripts"))
    }

    # 3. Same-module rename and modules-other prefix stay RELINK (not RETARGET)
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let mod_b = ($home | path join "modules" "mod_b")
        let other = ($home | path join "modules-other" "mod_a" "scripts")
        let dest_same = ($sb | path join ".config" "same")
        let dest_prefix = ($sb | path join ".config" "prefix")
        mkdir ($mod_b | path join "old") ($mod_b | path join "new") $other ($sb | path join ".config")
        test-link-dir ($mod_b | path join "old") $dest_same
        test-link-dir $other $dest_prefix
        "name = \"mod_b\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n[links]\n\"new\" = \"~/.config/same\"\n\"old\" = \"~/.config/prefix\"\n" | save -f ($mod_b | path join "ygg.toml")
        "[[modules]]\nname = \"mod_b\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)
        let resolved = (resolve-link-targets $plan --sandbox $sb)
        let ops = (compute-link-ops $home $resolved --sandbox $sb)
        assert equal ($ops | where dest == $dest_same | first | get op) "RELINK"
        assert equal ($ops | where dest == $dest_prefix | first | get op) "RELINK"
    }

    # 4. Windows strategy: dir link retargets with no backup; single-file link replacing another module's link retargets cleanly
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let sb = $env.YGG_SANDBOX
        let mod_a = ($home | path join "modules" "mod_a")
        let mod_b = ($home | path join "modules" "mod_b")
        let dest_dir = ($sb | path join ".config" "scripts")
        let dest_file = ($sb | path join ".config" "tool.conf")
        mkdir ($mod_a | path join "scripts") ($mod_b | path join "scripts") ($sb | path join ".config")
        "old\n" | save -f ($mod_a | path join "scripts" "x.txt")
        "new\n" | save -f ($mod_b | path join "scripts" "x.txt")
        "cfg\n" | save -f ($mod_b | path join "tool.conf")
        test-link-dir ($mod_a | path join "scripts") $dest_dir
        test-dangling-link ($mod_a | path join "tool.conf") $dest_file
        "name = \"mod_b\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n[links]\nscripts = \"~/.config/scripts\"\n\"tool.conf\" = \"~/.config/tool.conf\"\n" | save -f ($mod_b | path join "ygg.toml")
        "[[modules]]\nname = \"mod_b\"\n" | save -f ($home | path join "host.toml")

        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let plan = (resolve-effective-plan $home)
            let resolved = (resolve-link-targets $plan --sandbox $sb)
            let ops = (compute-link-ops $home $resolved --sandbox $sb)
            assert equal ($ops | where dest == $dest_dir | first | get op) "RETARGET"
            assert equal ($ops | where dest == $dest_dir | first | get detail) "from mod_a"
            assert equal ($ops | where dest == $dest_file | first | get op) "RETARGET"
            assert equal ($ops | where dest == $dest_file | first | get detail) "from mod_a"

            let res = (apply-links $home $plan --sandbox $sb --resolved $resolved --ops $ops --skip-preflight)
            assert ($res.failed | is-empty)
            assert (ls -a ($home | path join ".state" "backups") | is-empty)
            assert (link-target-matches $dest_dir ($mod_b | path join "scripts"))
            assert equal ($dest_file | path type) "file"
            assert equal (open --raw $dest_file) "cfg\n"
        }
    }
}

export def test_preflight_min_ygg_gate [] {
    with-temp-ygg { |home|
        ensure-ygg-dirs $home
        let mod_dir = ($home | path join "modules" "compat-mod")
        mkdir $mod_dir
        "name = \"compat-mod\"\nversion = \"1.0.0\"\nmin_ygg = \"0.4.0\"\nos = [\"linux\", \"windows\", \"macos\"]\n" | save -f ($mod_dir | path join "ygg.toml")
        "[[modules]]\nname = \"compat-mod\"\n" | save -f ($home | path join "host.toml")

        let plan = (resolve-effective-plan $home)

        let p_old = (with-env { YGG_MOCK_ENGINE_VERSION: "0.3.0" } {
            preflight-check $home $plan --quiet
        })
        assert equal ($p_old | length) 1
        assert equal $p_old.0.module "compat-mod"
        assert equal $p_old.0.key "min_ygg"
        assert equal $p_old.0.reason "incompatible_ygg_version"
        assert ($p_old.0.detail | str contains "0.4.0")
        assert ($p_old.0.detail | str contains "0.3.0")
        assert ($p_old.0.detail | str contains "ygg self-update")

        let p_ok = (with-env { YGG_MOCK_ENGINE_VERSION: "0.4.0" } {
            preflight-check $home $plan --quiet
        })
        assert ($p_ok | is-empty)

        # Empty direct min_ygg still falls back to manifest.min_ygg
        let p_shadow = (with-env { YGG_MOCK_ENGINE_VERSION: "0.3.0" } {
            preflight-check $home { modules: [($plan.modules.0 | upsert min_ygg "")] } --quiet
        })
        assert equal ($p_shadow | length) 1
        assert equal $p_shadow.0.reason "incompatible_ygg_version"

        # Non-string direct min_ygg produces invalid_min_ygg instead of crashing
        let p_int = (with-env { YGG_MOCK_ENGINE_VERSION: "0.4.0" } {
            preflight-check $home { modules: [{ name: "compat-mod", min_ygg: 123 }] } --quiet
        })
        assert equal ($p_int | length) 1
        assert equal $p_int.0.reason "invalid_min_ygg"

        "name = \"compat-mod\"\nmin_ygg = \"bad\"\nos = [\"linux\", \"windows\", \"macos\"]\n" | save -f ($mod_dir | path join "ygg.toml")
        let plan_bad = (resolve-effective-plan $home)
        let p_bad = (with-env { YGG_MOCK_ENGINE_VERSION: "0.4.0" } {
            preflight-check $home $plan_bad --quiet
        })
        assert equal ($p_bad | length) 1
        assert equal $p_bad.0.reason "invalid_min_ygg"
    }
}

export def test_plan_copy_sync_one_way_never_pulls_into_source [] {
    let state = { copies: { "/d": { last_synced_hash: "old" } } }
    let plan = { |src: string, dest: string, force: bool|
        plan-copy-sync $state "m" "/s" "/d" $force --src-hash $src --dest-hash $dest --one-way | select op detail
    }
    assert equal (do $plan "old" "mine" false) { op: "CONFLICT", detail: "target_modified" }
    assert equal (do $plan "new" "mine" false) { op: "CONFLICT", detail: "target_modified" }
    assert equal (do $plan "new" "old" false) { op: "COPY", detail: "pushed_to_host" }
    assert equal (do $plan "new" "mine" true) { op: "COPY", detail: "force_to_host" }
    assert equal (do $plan "new" "" false) { op: "COPY", detail: "seeded_host" }
    assert equal (do $plan "new" "new" false) { op: "OK", detail: "already_synced" }
    assert equal (do $plan "" "mine" false) { op: "OK", detail: "none" }
    assert equal (do $plan "" "mine" true) { op: "OK", detail: "none" }
}
