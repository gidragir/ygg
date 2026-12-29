# tests/test_change_plan.nu — one change plan for links, templates and private files
use std/assert
use ../src/mod.nu *
use helpers.nu *

def manifest [name: string, body: string]: nothing -> string {
    $"name = \"($name)\"\nos = [\"linux\", \"windows\", \"macos\"]\n($body)"
}

def use-modules [home: string, names: list<string>]: nothing -> nothing {
    write-host $home { modules: ($names | each { |n| { name: $n } }) }
}

def sb-path [home: string, rel: string]: nothing -> string {
    expand-target-path $"~/($rel)"
}

# The whole read -> write path of a deploy, built from the real producers
def deploy [home: string, --force]: nothing -> record {
    let plan = (resolve-effective-plan $home)
    let change = (build-change-plan $home $plan --force=$force)
    assert equal (preflight-change-plan $home $plan $change --force=$force --quiet) []
    let artifacts = (write-artifacts $home $change.artifacts)
    assert equal $artifacts.failed []
    let links = (apply-links $home $plan --force=$force --resolved $change.resolved --ops $change.ops --skip-preflight)
    assert equal $links.failed []
    let private = (apply-private-files $home $change.resolved.private_targets $change.private_ops $plan.secrets_config)
    assert equal $private.failed []
    { change: $change, links: $links, private: $private }
}

def change-of [home: string, --force]: nothing -> record {
    build-change-plan $home (resolve-effective-plan $home) --force=$force
}

def artifact-of [home: string, module: string, key: string]: nothing -> string {
    [$home ".state" "rendered" $module $key] | path join
}

def backup-contents [home: string]: nothing -> list<string> {
    let root = ($home | path join ".state" "backups")
    if ($root | path type) == null {
        return []
    }
    safe-glob ($root | path join "**" "*")
    | where { |f| ($f | path type) == "file" and not ($f | str ends-with ".json") }
    | each { |f| open --raw $f }
}

# Module "app" with one link-mode and one copy-mode template using vars.accent
def two-mode-module [home: string, accent: string = "blue"]: nothing -> record {
    let body = $"[vars]\naccent = \"($accent)\"\n[templates]\n\"l.tmpl\" = \"~/l.conf\"\n\"c.tmpl\" = { target = \"~/c.conf\", mode = \"copy\" }\n"
    make-module $home "app" {
        "ygg.toml": (manifest "app" $body),
        "l.tmpl": "{{ accent }}\n",
        "c.tmpl": "{{ accent }}\n"
    } | ignore
    use-modules $home ["app"]
    { l: (sb-path $home "l.conf"), c: (sb-path $home "c.conf") }
}

# regression: #84
export def test_template_link_and_copy_deploy [] {
    with-temp-ygg { |home|
        let d = (two-mode-module $home)
        deploy $home | ignore

        assert equal (open --raw $d.l) "blue\n"
        assert equal (open --raw $d.c) "blue\n"
        if (fs-windows) { assert equal ($d.l | path type) "file" } else { assert equal ($d.l | path type) "symlink" }
        assert equal ($d.c | path type) "file"
        assert equal ((load-state $home).templates | columns | sort) ([$d.l, $d.c] | sort)
        let record = ((load-state $home).templates | get $d.c)
        assert equal ($record | reject input_hash) {
            module: "app", key: "c.tmpl", mode: "copy", private: false,
            artifact: (artifact-of $home "app" "c.tmpl"), output_hash: ("blue\n" | hash sha256)
        }

        let again = (change-of $home)
        assert equal ($again.ops | get op | uniq) ["OK"]
        assert equal ($again.artifacts | get action | uniq) ["ok"]
        assert (links-state-current (load-state $home) $again.resolved $again.ops)
    }
}

# regression: #84
export def test_template_change_produces_op [] {
    with-temp-ygg { |home|
        let d = (two-mode-module $home)
        deploy $home | ignore
        two-mode-module $home "red" | ignore

        let change = (change-of $home)
        let expected = if (fs-windows) { ["COPY"] } else { ["RENDER"] }
        assert equal ($change.ops | where key == "l.tmpl" | get op) $expected
        assert equal ($change.ops | where key == "c.tmpl" | get op) ["COPY"]
        assert (not (links-state-current (load-state $home) $change.resolved $change.ops))

        deploy $home | ignore
        assert equal (open --raw $d.l) "red\n"
        assert equal (open --raw $d.c) "red\n"
        assert equal ((change-of $home).ops | get op | uniq) ["OK"]
    }
}

export def test_template_host_edit_conflicts_then_force_backs_up [] {
    for key in ["l", "c"] {
        with-temp-ygg { |home|
            let dest = (two-mode-module $home | get $key)
            deploy $home | ignore
            "mine" | save -f $dest

            let change = (change-of $home)
            assert equal ($change.ops | where dest == $dest | get op | uniq) ["CONFLICT"]
            deploy $home | ignore
            assert equal (open --raw $dest) "mine"
            two-mode-module $home "red" | ignore
            deploy $home | ignore
            assert equal (open --raw $dest) "mine"
            deploy $home | ignore
            assert equal (open --raw $dest) "mine"

            deploy $home --force | ignore
            assert equal (open --raw $dest) "red\n"
            assert ("mine" in (backup-contents $home))
            assert equal ((change-of $home).ops | get op | uniq) ["OK"]
        }
    }
}

export def test_multi_target_conflict_is_isolated [] {
    with-temp-ygg { |home|
        let write = { |accent: string|
            let body = $"[vars]\naccent = \"($accent)\"\n[templates]\n\"c.tmpl\" = { target = [\"~/1\", \"~/2\"], mode = \"copy\" }\n"
            make-module $home "app" { "ygg.toml": (manifest "app" $body), "c.tmpl": "{{ accent }}\n" } | ignore
        }
        do $write "blue"
        use-modules $home ["app"]
        let d1 = (sb-path $home "1")
        let d2 = (sb-path $home "2")
        deploy $home | ignore
        "mine" | save -f $d1
        do $write "red"

        deploy $home | ignore
        assert equal (open --raw $d1) "mine"
        assert equal (open --raw $d2) "red\n"
        # the artifact is ygg's own in copy mode: a second change is not blocked by the conflict
        do $write "green"
        deploy $home | ignore
        assert equal (open --raw $d1) "mine"
        assert equal (open --raw $d2) "green\n"
    }
}

export def test_ygg_save_ignores_templates [] {
    with-temp-ygg { |home|
        let body = "[vars]\naccent = \"blue\"\n[templates]\n\"l.tmpl\" = \"~/l.conf\"\n\"c.tmpl\" = { target = \"~/c.conf\", mode = \"copy\" }\n\"p.tmpl\" = { target = \"~/p.conf\", private = true }\n[save]\n\"p.saved\" = \"~/p.conf\"\n"
        let mod_dir = (make-module $home "app" {
            "ygg.toml": (manifest "app" ""),
            "l.tmpl": "{{ accent }}\n",
            "c.tmpl": "{{ accent }}\n",
            "p.tmpl": "{{ accent }} private\n"
        })
        manifest "app" $body | save -f ($mod_dir | path join "ygg.toml")
        use-modules $home ["app"]
        let plan = (resolve-effective-plan $home)
        # p.tmpl and [save] share a target: deploy only, the conflict is preflight's business
        let change = (build-change-plan $home $plan)
        write-artifacts $home $change.artifacts | ignore
        apply-links $home $plan --resolved $change.resolved --ops $change.ops --skip-preflight | ignore
        apply-private-files $home $change.resolved.private_targets $change.private_ops $plan.secrets_config | ignore

        for f in ["l.conf", "c.conf", "p.conf"] {
            "mine" | save -f (sb-path $home $f)
        }
        let saved = (save-copied-files $home $plan)
        let forced = (save-copied-files $home $plan --force)

        assert equal $saved []
        assert equal $forced []
        assert equal (open --raw (artifact-of $home "app" "c.tmpl")) "blue\n"
        assert equal ($mod_dir | path join "p.saved" | path type) null
        assert equal (open --raw ($mod_dir | path join "c.tmpl")) "{{ accent }}\n"
    }
}

export def test_links_to_template_migration_keeps_module_file [] {
    for mode in ["link", "copy"] {
        with-temp-ygg { |home|
            let mod_dir = (make-module $home "app" {
                "ygg.toml": (manifest "app" "[links]\n\"app.conf\" = \"~/app.conf\"\n"),
                "app.conf": "module original",
                "app.conf.tmpl": "{{ accent }}\n"
            })
            use-modules $home ["app"]
            let dest = (sb-path $home "app.conf")
            deploy $home | ignore
            assert equal (open --raw $dest) "module original"

            manifest "app" $"[vars]\naccent = \"blue\"\n[templates]\n\"app.conf.tmpl\" = { target = \"~/app.conf\", mode = \"($mode)\" }\n"
            | save -f ($mod_dir | path join "ygg.toml")
            deploy $home | ignore

            assert equal (open --raw ($mod_dir | path join "app.conf")) "module original"
            assert equal (open --raw $dest) "blue\n"
            assert equal ((change-of $home).ops | get op | uniq) ["OK"]
        }
    }
}

export def test_resource_conflict_and_nesting [] {
    with-temp-ygg { |home|
        let mod_dir = (make-module $home "app" {
            "ygg.toml": (manifest "app" "[links]\n\"x\" = \"~/x\"\n[templates]\n\"x.tmpl\" = \"~/x\"\n"),
            "x": "x",
            "x.tmpl": "t",
            "dir/a": "a",
            "s.tmpl": "s"
        })
        use-modules $home ["app"]
        let problems = { ||
            let plan = (resolve-effective-plan $home)
            preflight-change-plan $home $plan (build-change-plan $home $plan) --quiet
        }
        let p1 = (do $problems)
        assert equal ($p1 | get reason) ["target_conflict"]
        assert ($p1.0.key | str contains "x.tmpl")

        manifest "app" "[links]\n\"dir\" = \"~/.config/app\"\n[templates]\n\"s.tmpl\" = { target = \"~/.config/app/s\", private = true }\n"
        | save -f ($mod_dir | path join "ygg.toml")
        let p2 = (do $problems)
        assert equal ($p2 | get reason) ["nesting_conflict"]

        manifest "app" "[links]\n\"x\" = \"~/x\"\n[save]\n\"x\" = \"~/x\"\n" | save -f ($mod_dir | path join "ygg.toml")
        let p3 = (do $problems)
        assert equal $p3 []
        let resolved = (change-of $home).resolved
        assert equal ($resolved.targets | length) 1
        assert equal ($resolved.save_targets | length) 1
        assert equal $resolved.save_targets.0.origin ""
    }
}

export def test_cross_module_winner_is_the_only_one_rendered [] {
    with-temp-ygg { |home|
        make-module $home "a" { "ygg.toml": (manifest "a" "[templates]\n\"x.tmpl\" = \"~/x\"\n"), "x.tmpl": "from a" } | ignore
        make-module $home "b" { "ygg.toml": (manifest "b" "depends_on = [\"a\"]\n[templates]\n\"x.tmpl\" = \"~/x\"\n"), "x.tmpl": "from b" } | ignore
        use-modules $home ["b", "a"]

        let change = (change-of $home)
        assert equal ($change.artifacts | get module) ["b"]
        assert equal ($change.templates | get module) ["b"]
        assert equal ($change.resolved.collisions | select winner_module loser_module) [{ winner_module: "b", loser_module: "a" }]

        # a broken template that loses by rank is not analysed at all
        "{{ nope }}" | save -f ($home | path join "modules" "a" "x.tmpl")
        assert equal (change-of $home).problems []
    }
}

export def test_template_prune_and_unlink_module [] {
    for mode in ["link", "copy"] {
        for how in ["prune", "unlink"] {
            with-temp-ygg { |home|
                let mod_dir = (make-module $home "app" {
                    "ygg.toml": (manifest "app" $"[templates]\n\"t.tmpl\" = { target = \"~/t\", mode = \"($mode)\" }\n\"p.tmpl\" = { target = \"~/p\", private = true }\n"),
                    "t.tmpl": "blue\n",
                    "p.tmpl": "private\n"
                })
                use-modules $home ["app"]
                let dest = (sb-path $home "t")
                let private = (sb-path $home "p")
                let artifact = (artifact-of $home "app" "t.tmpl")
                deploy $home | ignore

                if $how == "prune" {
                    manifest "app" "" | save -f ($mod_dir | path join "ygg.toml")
                    deploy $home | ignore
                } else {
                    unlink-module $home "app" | ignore
                    assert equal ($home | path join ".state" "rendered" "app" | path type) null
                }

                assert equal ($dest | path type) null
                assert equal ($artifact | path type) null
                assert equal ($private | path type) null
                assert ("private\n" in (backup-contents $home))
                assert equal (load-state $home).templates {}
                assert equal (load-state $home).links {}
                assert equal (load-state $home).copies {}
            }
        }
    }
}

export def test_template_removal_keeps_host_edit_in_backups [] {
    for mode in ["link", "copy"] {
        for how in ["prune", "unlink"] {
            with-temp-ygg { |home|
                let mod_dir = (make-module $home "app" {
                    "ygg.toml": (manifest "app" $"[templates]\n\"t.tmpl\" = { target = \"~/t\", mode = \"($mode)\" }\n"),
                    "t.tmpl": "blue\n"
                })
                use-modules $home ["app"]
                deploy $home | ignore
                "mine" | save -f (sb-path $home "t")

                if $how == "prune" {
                    manifest "app" "" | save -f ($mod_dir | path join "ygg.toml")
                    deploy $home | ignore
                } else {
                    unlink-module $home "app" | ignore
                }

                assert equal (sb-path $home "t" | path type) null
                assert ("mine" in (backup-contents $home))
            }
        }
    }
}

export def test_template_host_edit_survives_key_rename_and_mode_switch [] {
    with-temp-ygg { |home|
        let mod_dir = (make-module $home "app" {
            "ygg.toml": (manifest "app" "[templates]\n\"old.tmpl\" = \"~/t\"\n"),
            "old.tmpl": "blue\n",
            "new.tmpl": "blue\n"
        })
        use-modules $home ["app"]
        let dest = (sb-path $home "t")
        deploy $home | ignore
        "mine" | save -f $dest

        manifest "app" "[templates]\n\"new.tmpl\" = \"~/t\"\n" | save -f ($mod_dir | path join "ygg.toml")
        deploy $home | ignore
        assert equal (open --raw $dest) "mine"

        manifest "app" "[templates]\n\"new.tmpl\" = { target = \"~/t\", mode = \"copy\" }\n" | save -f ($mod_dir | path join "ygg.toml")
        deploy $home | ignore
        assert (("mine" == (open --raw $dest)) or ("mine" in (backup-contents $home)))
        deploy $home --force | ignore
        assert equal (open --raw $dest) "blue\n"
        assert ("mine" in (backup-contents $home))
    }
}

# Copy path of link-mode templates on Windows, emulated: one-way, the artifact is never pulled back
export def test_template_windows_copy_path_is_one_way [] {
    with-temp-ygg { |home|
        with-env { YGG_HOST_OS_OVERRIDE: "windows" } {
            let d = (two-mode-module $home)
            deploy $home | ignore
            assert equal ($d.l | path type) "file"
            assert equal ((change-of $home).ops | get op | uniq) ["OK"]

            "mine" | save -f $d.l
            let change = (change-of $home)
            assert equal ($change.ops | where dest == $d.l | select op detail) [{ op: "CONFLICT", detail: "target_modified" }]
            deploy $home | ignore
            assert equal (open --raw $d.l) "mine"
            assert equal (open --raw (artifact-of $home "app" "l.tmpl")) "blue\n"

            two-mode-module $home "red" | ignore
            assert equal ((change-of $home).ops | where key == "c.tmpl" | get op) ["COPY"]
            deploy $home --force | ignore
            assert equal (open --raw $d.l) "red\n"
            assert ("mine" in (backup-contents $home))
        }
    }
}

export def test_build_change_plan_is_read_only [] {
    with-temp-ygg { |home|
        let bin = ($home | path dirname | path join "bin")
        let log = ($home | path dirname | path join "provider.log")
        for name in ["age", "sops", "op"] {
            write-mock-cli $bin $name $"echo called >> '($log)'\nexit 9" $">>\"($log)\" echo called\r\nexit /b 9"
        }
        make-module $home "app" {
            "ygg.toml": (manifest "app" "[templates]\n\"t.tmpl\" = \"~/t\"\n\"p.tmpl\" = \"~/p\"\n[secret_files]\n\"s.age\" = \"~/s\"\n"),
            "t.tmpl": "plain\n",
            "p.tmpl": "{{ secret.K }}\n",
            "s.age": "cipher"
        } | ignore
        use-modules $home ["app"]
        "K = \"op://vault/item/field\"\n" | save -f ($home | path join "secrets.toml")

        with-env (prepend-path-env $bin) {
            let before = (snapshot-tree $home)
            let sb_before = (snapshot-tree $env.YGG_SANDBOX)
            let change = (build-change-plan $home (resolve-effective-plan $home))
            assert equal (snapshot-tree $home) $before
            assert equal (snapshot-tree $env.YGG_SANDBOX) $sb_before
            assert equal ($log | path exists) false
            assert equal ($change.resolved.private_targets | get kind | sort) ["secret_file", "template"]
            assert equal ($change.private_ops | get op | uniq) ["COPY"]
            assert equal $change.problems []
        }
    }
}

export def test_change_plan_problems_never_prune_and_stop_apply [] {
    with-temp-ygg { |home|
        let mod_dir = (make-module $home "app" {
            "ygg.toml": (manifest "app" "[templates]\n\"t.tmpl\" = \"~/t\"\n\"p.tmpl\" = { target = \"~/p\", private = true }\n"),
            "t.tmpl": "t",
            "p.tmpl": "p"
        })
        use-modules $home ["app"]
        deploy $home | ignore

        "{{ nope }}" | save -f ($mod_dir | path join "t.tmpl")
        "{{ nope }}" | save -f ($mod_dir | path join "p.tmpl")
        let change = (change-of $home)
        assert equal ($change.problems | get reason | uniq) ["undeclared_var"]
        assert equal ($change.ops | where op == "PRUNE") []
        assert equal ($change.private_ops | where op == "PRUNE") []

        manifest "app" "[secret_files]\n\"gone.age\" = \"~/g\"\n\"raw.bin\" = \"~/r\"\n" | save -f ($mod_dir | path join "ygg.toml")
        "x" | save -f ($mod_dir | path join "raw.bin")
        let problems = (change-of $home).problems
        assert equal ($problems | select key reason) [{ key: "gone.age", reason: "missing_source" }, { key: "raw.bin", reason: "unknown_provider" }]
    }
}

# The steps of an apply that follow planning; failures are returned, not asserted
def apply-planned [home: string, plan: record, change: record]: nothing -> record {
    let artifacts = (write-artifacts $home $change.artifacts)
    let links = (apply-links $home $plan --resolved $change.resolved --ops $change.ops --skip-preflight)
    { artifacts: $artifacts, links: $links }
}

# regression: #84
export def test_template_edit_after_planning_is_never_recorded_as_ygg_output [] {
    for accent in ["blue", "green"] {
        with-temp-ygg { |home|
            let dest = (two-mode-module $home | get l)
            deploy $home | ignore
            two-mode-module $home $accent | ignore
            let plan = (resolve-effective-plan $home)
            let change = (build-change-plan $home $plan)
            "mine" | save -f $dest

            let done = (apply-planned $home $plan $change)
            # a pending write of the artifact is refused once the artifact holds something new
            if (not (fs-windows)) and ($accent == "green") {
                assert equal ($done.artifacts.failed | get stderr | where { |e| $e =~ "changed after planning" } | length) 1
            }
            assert equal (open --raw $dest) "mine"

            two-mode-module $home "red" | ignore
            let next = (change-of $home)
            assert equal ($next.ops | where dest == $dest | get op) ["CONFLICT"]
            if not (fs-windows) {
                assert equal ($next.artifacts | where key == "l.tmpl" | get action) ["conflict"]
            }
            deploy $home | ignore
            assert equal (open --raw $dest) "mine"
        }
    }
}

# regression: #84
export def test_template_edit_after_planning_survives_switch_to_copy_mode [] {
    with-temp-ygg { |home|
        let write = { |mode: string|
            let body = $"[templates]\n\"t.tmpl\" = { target = \"~/t\", mode = \"($mode)\" }\n"
            make-module $home "app" { "ygg.toml": (manifest "app" $body), "t.tmpl": "blue\n" } | ignore
        }
        do $write "link"
        use-modules $home ["app"]
        let dest = (sb-path $home "t")
        deploy $home | ignore
        do $write "copy"
        let plan = (resolve-effective-plan $home)
        let change = (build-change-plan $home $plan)
        "mine" | save -f (artifact-of $home "app" "t.tmpl")

        apply-planned $home $plan $change | ignore
        deploy $home | ignore
        assert equal (open --raw $dest) "blue\n"
        assert ("mine" in (backup-contents $home))
    }
}

# Module "app" with an age mock; returns the environment that makes [secret_files] deployable
def age-env [home: string]: nothing -> record {
    let root = ($home | path dirname)
    let bin = ($root | path join "bin")
    write-mock-cli $bin "age" 'cat "$YGG_T_PLAIN"' 'type "%YGG_T_PLAIN%"'
    "SECRET-PLAIN\n" | save -f ($root | path join "plain.txt")
    "AGE-SECRET-KEY" | save -f ($root | path join "identity.txt")
    prepend-path-env $bin | merge {
        YGG_T_PLAIN: ($root | path join "plain.txt"),
        YGG_AGE_IDENTITY: ($root | path join "identity.txt")
    }
}

def private-section [kind: string, dest: string]: nothing -> string {
    if $kind == "template" {
        $"[templates]\n\"p.tmpl\" = { target = \"($dest)\", private = true }\n"
    } else {
        $"[secret_files]\n\"s.age\" = \"($dest)\"\n"
    }
}

# regression: #84
export def test_save_never_captures_a_former_private_target [] {
    for kind in ["template", "secret_file"] {
        for has_source in [false, true] {
            with-temp-ygg { |home|
                with-env (age-env $home) {
                    let mod_dir = (make-module $home "app" {
                        "ygg.toml": (manifest "app" (private-section $kind "~/s")),
                        "p.tmpl": "SECRET-PLAIN\n",
                        "s.age": "ciphertext"
                    })
                    use-modules $home ["app"]
                    let dest = (sb-path $home "s")
                    let source = ($mod_dir | path join "kept")
                    deploy $home | ignore
                    assert equal (open --raw $dest) "SECRET-PLAIN\n"

                    manifest "app" "[save]\n\"kept\" = \"~/s\"\n" | save -f ($mod_dir | path join "ygg.toml")
                    if $has_source { "public\n" | save -f $source }
                    for _ in 1..2 {
                        deploy $home | ignore
                        save-copied-files $home (resolve-effective-plan $home) | ignore
                    }

                    if $has_source {
                        assert equal (open --raw $source) "public\n"
                        assert equal (open --raw $dest) "public\n"
                    } else {
                        assert equal ($source | path type) null
                        assert equal ($dest | path type) null
                    }
                    assert ("SECRET-PLAIN\n" in (backup-contents $home))
                    let state = (load-state $home)
                    assert equal ($state.templates? | default {}) {}
                    assert equal ($state.secret_files? | default {}) {}
                }
            }
        }
    }
}

# regression: #84
export def test_save_glob_leaves_private_targets_alone [] {
    for kind in ["template", "secret_file"] {
        with-temp-ygg { |home|
            with-env (age-env $home) {
                let body = (private-section $kind "~/d/s") + "[save]\n\"kept\" = \"~/d/*\"\n"
                let mod_dir = (make-module $home "app" {
                    "ygg.toml": (manifest "app" $body),
                    "p.tmpl": "SECRET-PLAIN\n",
                    "s.age": "ciphertext"
                })
                use-modules $home ["app"]
                for _ in 1..3 {
                    deploy $home | ignore
                    save-copied-files $home (resolve-effective-plan $home) | ignore
                }
                assert equal ($mod_dir | path join "kept" | path type) null
                assert equal (open --raw (sb-path $home "d/s")) "SECRET-PLAIN\n"
            }
        }
    }
}
