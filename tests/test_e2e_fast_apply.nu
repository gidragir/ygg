# tests/test_e2e_fast_apply.nu — apply without changes runs and writes nothing (design 5.3, 5.4)
use std/assert
use ../src/types.nu [APPLY_STEPS]
use ../src/state.nu [load-state]
use ../src/manifest.nu [resolve-effective-plan]
use ../src/change_plan.nu [build-change-plan]
use ../src/step_work.nu [compute-step-work]
use helpers.nu *

def manifest [watch: string]: nothing -> string {
    let setup = if $watch == "" { "" } else { $"[setup]\nwatch = ($watch)\n" }
    $'name = "app"
os = ["linux", "windows", "macos", "cachyos"]
[vars]
accent = "blue"
[links]
"plain.conf" = { target = "~/plain.conf", on_change = "hook-link" }
[templates]
"pub.tmpl" = "~/pub.conf"
"priv.tmpl" = { target = "~/priv.conf", private = true, on_change = "hook-priv" }
[secret_files]
"cipher.age" = "~/cipher.txt"
[env]
APP_MODE = "on"
[aliases]
ll = "ls -l"
($setup)'
}

# age mock prints the plaintext file; every variable the children need
def test-env [home: string]: nothing -> record {
    let root = ($home | path dirname)
    let bin = ($root | path join "bin")
    (write-mock-cli $bin "age"
        'cat "$YGG_T_PLAIN"'
        'type "%YGG_T_PLAIN%"')
    "PLAIN\n" | save -f ($root | path join "plain.txt")
    "AGE-SECRET-KEY" | save -f ($root | path join "identity.txt")
    prepend-path-env $bin | merge {
        YGG_T_PLAIN: ($root | path join "plain.txt"),
        YGG_MOCK_PKG_LOG: ($root | path join "pkg.log"),
        YGG_NONINTERACTIVE: "1"
    }
}

def git-commit [dir: string]: nothing -> nothing {
    ^git -C $dir add -A
    ^git -C $dir -c user.email=t@example.com -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m "change"
}

# Git module "app" with every kind of resource, host.toml and secrets.toml
def setup-home [home: string, watch: string = "[]"]: nothing -> string {
    let root = ($home | path dirname)
    let mod_dir = (make-module $home "app" {
        "ygg.toml": (manifest $watch),
        "plain.conf": "plain\n",
        "pub.tmpl": "{{ accent }}\n",
        "priv.tmpl": "{{ secret.API }}\n",
        "cipher.age": "cipher-1",
        "watched.txt": "w1",
        "setup.nu": "\"x\\n\" | save --append ($env.YGG_HOME | path join \"..\" \"setup.log\" | path expand -n)\n"
    })
    write-host $home {
        modules: [{ name: "app" }],
        ygg: { secrets: { age_identity: ($root | path join "identity.txt") } }
    }
    "API = \"literal-value\"\n" | save -f ($home | path join "secrets.toml")
    ^git -C $mod_dir init -q -b main
    git-commit $mod_dir
    $mod_dir
}

def work-of [home: string, opts: record = {}]: nothing -> record {
    let plan = (resolve-effective-plan $home)
    let change = (build-change-plan $home $plan)
    compute-step-work $home $plan $change (load-state $home) ({
        force: false, refresh_secrets: false, refresh_packages: false, skip_packages: true,
        prune_packages: false, pkg: "", sandbox: $env.YGG_SANDBOX, containers_enable: [],
        containers_disable: [], pending_journal: false, state_outdated: false
    } | merge $opts)
}

def apply-ok [...args: string]: nothing -> record {
    let r = (run-ygg "apply" "--skip-packages" ...$args)
    assert equal $r.exit_code 0 $"apply failed: ($r.stdout)\n($r.stderr)"
    $r
}

export def test_fast_apply_spawns_and_writes_nothing [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        with-env (test-env $home) {
            setup-home $home | ignore
            apply-ok | ignore

            let root = ($home | path dirname)
            let spawn_log = ($root | path join "spawn.log")
            let icacls_log = ($root | path join "icacls.log")
            let trap = ($root | path join "trap")
            for name in ["git", "nu", "powershell", "pwsh", "op", "age", "sops"] {
                write-mock-cli $trap $name $"echo ($name) >> \"($spawn_log)\"\nexit 9" $"echo ($name)>>\"($spawn_log)\"\r\nexit /b 9"
            }
            let state_file = ($home | path join ".state" "state.json")
            with-env (prepend-path-env $trap | merge { YGG_MOCK_ICACLS_LOG: $icacls_log }) {
                let before = { tree: (snapshot-tree $home), sb: (snapshot-tree $sb), mtime: (ls -l $state_file | first | get modified) }
                let r = (run-ygg "apply" "--skip-packages")
                assert equal $r.exit_code 0 $r.stderr
                assert equal ($spawn_log | path exists) false (if ($spawn_log | path exists) { open --raw $spawn_log } else { "" })
                assert equal ($icacls_log | path exists) false
                assert equal { tree: (snapshot-tree $home), sb: (snapshot-tree $sb), mtime: (ls -l $state_file | first | get modified) } $before
                assert ($r.stdout | str contains "no changes") $r.stdout
                let diff = (run-ygg "diff" "--skip-packages")
                assert equal $diff.exit_code 0 $diff.stdout
            }
        }
    }
}

export def test_fast_apply_keeps_and_reports_host_edit [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        with-env (test-env $home) {
            setup-home $home | ignore
            apply-ok | ignore
            let dest = ($sb | path join "priv.conf")
            "mine" | save -f $dest

            let r = (apply-ok)
            assert ($r.stdout | str contains "no changes") $r.stdout
            assert ($r.stderr | str contains "modified on the host") $r.stderr
            assert equal (open --raw $dest) "mine"
        }
    }
}

export def test_fast_apply_each_input_triggers_its_work [] {
    for c in [
        { change: "template source", steps: ["templates", "links"] }
        { change: "module var", steps: ["templates", "links"] }
        { change: "private template source", steps: ["secret_files"] }
        { change: "secret reference", steps: ["env", "secret_files"] }
        { change: "ciphertext", steps: ["secret_files"] }
        { change: "watched file", steps: ["setup"] }
        { change: "alias", steps: ["env"] }
        { change: "removed env.nu", steps: ["env"] }
        { change: "deleted link", steps: ["links"] }
        { change: "new commit in module", steps: [] }
    ] {
        with-temp-ygg { |home|
            let sb = $env.YGG_SANDBOX
            with-env (test-env $home) {
                let mod_dir = (setup-home $home "[\"watched.txt\"]")
                apply-ok | ignore
                let clean = (work-of $home)
                assert equal ($APPLY_STEPS | where { |s| $clean | get $s }) [] $"($c.change): not clean after apply"

                let toml = ($mod_dir | path join "ygg.toml")
                match $c.change {
                    "template source" => { "{{ accent }}!\n" | save -f ($mod_dir | path join "pub.tmpl") }
                    "module var" => { open --raw $toml | str replace 'accent = "blue"' 'accent = "red"' | save -f $toml }
                    "private template source" => { "v2 {{ secret.API }}\n" | save -f ($mod_dir | path join "priv.tmpl") }
                    "secret reference" => { "API = \"other-value\"\n" | save -f ($home | path join "secrets.toml") }
                    "ciphertext" => { "cipher-2" | save -f ($mod_dir | path join "cipher.age") }
                    "watched file" => { "w2" | save -f ($mod_dir | path join "watched.txt") }
                    "alias" => { open --raw $toml | str replace 'll = "ls -l"' 'll = "ls -la"' | save -f $toml }
                    "removed env.nu" => { rm ($home | path join ".state" "env" "env.nu") }
                    "deleted link" => { rm ($sb | path join "plain.conf") }
                    "new commit in module" => { git-commit $mod_dir }
                }

                let work = (work-of $home)
                let actual = ($APPLY_STEPS | where { |s| $work | get $s })
                let core = ($c.steps | any { |s| $s in ["packages", "templates", "links", "env", "secret_files"] })
                let expected = ($c.steps | append (if $core { ["setup", "services", "containers"] } else { [] }) | append "finalize")
                assert equal ($actual | sort) ($expected | sort) $c.change
            }
        }
    }
}

export def test_fast_apply_disabled_by_journal_force_and_v0_state [] {
    with-temp-ygg { |home|
        with-env (test-env $home) {
            setup-home $home | ignore
            apply-ok | ignore

            for opts in [{ pending_journal: true }, { force: true }, { state_outdated: true }] {
                let work = (work-of $home $opts)
                assert equal ($work | columns | sort) ($APPLY_STEPS | sort)
                assert equal ($work | values | all { |v| $v }) true ($opts | to nuon)
            }

            let state_file = ($home | path join ".state" "state.json")
            let state_bak = ($home | path join ".state" "state.json.bak")
            open $state_file | reject schema_version | to json --indent 2 | save -f $state_file
            rm -f $state_bak
            let r = (apply-ok)
            assert (not ($r.stdout | str contains "no changes")) $r.stdout
            assert equal (open $state_file).schema_version 1
            assert ($state_bak | path exists)
            assert equal ((open --raw $state_bak | from json).schema_version?) null
        }
    }
}

export def test_setup_without_watch_keeps_other_steps_idle [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        with-env (test-env $home) {
            setup-home $home "" | ignore
            apply-ok | ignore

            let root = ($home | path dirname)
            let git_log = ($root | path join "git.log")
            let trap = ($root | path join "trap")
            write-mock-cli $trap "git" $"echo git >> \"($git_log)\"\nexit 9" $"echo git>>\"($git_log)\"\r\nexit /b 9"
            let outputs = [($home | path join ".state" "env" "env.nu"), ($home | path join ".state" "rendered" "app" "pub.tmpl"), ($sb | path join "priv.conf")]
            let before = ($outputs | each { |p| ls -l $p | first | get modified })
            with-env (prepend-path-env $trap) {
                let r = (apply-ok)
                assert (not ($r.stdout | str contains "no changes")) $r.stdout
            }
            let setup_runs = (open --raw ($root | path join "setup.log") | lines | length)
            assert equal $setup_runs 2
            assert equal ($git_log | path exists) false
            assert equal ($outputs | each { |p| ls -l $p | first | get modified }) $before
        }
    }
}

# a declared set that is already installed still has to be recorded, or prune never sees it
export def test_fast_apply_records_already_installed_packages_once [] {
    with-temp-ygg { |home|
        with-env (test-env $home) {
            let mod_dir = (setup-home $home)
            apply-ok | ignore
            $"(open --raw ($mod_dir | path join "ygg.toml"))\n[packages]\ncargo = [\"bat\"]\n" | save -f ($mod_dir | path join "ygg.toml")
            git-commit $mod_dir
            apply-ok | ignore

            with-env { YGG_MOCK_PKG_INSTALLED: "bat" } {
                let second = (run-ygg "apply")
                assert equal $second.exit_code 0 $second.stderr
                let state = (load-state $home)
                assert (($state.hashes | get -o "pkg:cargo") != null) "the package set hash is not recorded"
                assert equal ($state.packages | get -o cargo) ["bat"]
            }

            # without the mock list a new query would report bat as missing and install it
            let third = (run-ygg "apply")
            assert equal $third.exit_code 0 $third.stderr
            assert ($third.stdout | str contains "no changes") $third.stdout
            let log = if ($env.YGG_MOCK_PKG_LOG | path exists) { open --raw $env.YGG_MOCK_PKG_LOG | lines } else { [] }
            assert equal ($log | where { |l| $l | str starts-with "cargo" }) []
        }
    }
}

def setup-runs [home: string]: nothing -> int {
    let log = ($home | path dirname | path join "setup.log")
    if ($log | path type) == null { 0 } else { open --raw $log | lines | length }
}

# a watch mark taken after a run with failures would hide the script forever
export def test_setup_runs_again_after_a_failed_package [] {
    with-temp-ygg { |home|
        with-env (test-env $home) {
            let mod_dir = (setup-home $home)
            $"(open --raw ($mod_dir | path join "ygg.toml"))\n[packages]\ncargo = [\"bat\"]\n" | save -f ($mod_dir | path join "ygg.toml")
            git-commit $mod_dir

            with-env { YGG_MOCK_PKG_FAIL: "cargo" } {
                let first = (run-ygg "apply")
                assert ($first.exit_code != 0) $first.stdout
            }
            assert equal (setup-runs $home) 1

            let second = (run-ygg "apply")
            assert equal $second.exit_code 0 $"($second.stdout)\n($second.stderr)"
            assert equal (setup-runs $home) 2

            let third = (run-ygg "apply")
            assert equal $third.exit_code 0 $third.stderr
            assert ($third.stdout | str contains "no changes") $third.stdout
            assert equal (setup-runs $home) 2
        }
    }
}

export def test_setup_runs_again_after_a_failed_private_file [] {
    with-temp-ygg { |home|
        with-env (test-env $home) {
            setup-home $home | ignore
            "OTHER = \"x\"\n" | save -f ($home | path join "secrets.toml")

            let first = (run-ygg "apply" "--skip-packages")
            assert ($first.exit_code != 0) $first.stdout
            assert ($first.stderr | str contains "secret 'API' is not set") $first.stderr
            assert equal (setup-runs $home) 1

            "API = \"literal-value\"\n" | save -f ($home | path join "secrets.toml")
            apply-ok | ignore
            assert equal (setup-runs $home) 2

            let third = (apply-ok)
            assert ($third.stdout | str contains "no changes") $third.stdout
            assert equal (setup-runs $home) 2
        }
    }
}

# an empty plan must not prune anything it manages without --force, whatever its kind
export def test_empty_plan_keeps_managed_files_of_every_kind [] {
    let cases = [
        { section: "secret_files", body: "[secret_files]\n\"f\" = { target = \"~/out\", provider = \"age\" }\n" }
        { section: "templates", body: "[templates]\n\"f\" = { target = \"~/out\", private = true }\n" }
        { section: "copies", body: "[save]\n\"f\" = \"~/out\"\n" }
    ]
    for case in $cases {
        with-temp-ygg { |home|
            let sb = $env.YGG_SANDBOX
            with-env (test-env $home) {
                make-module $home "app" {
                    "ygg.toml": $"name = \"app\"\nos = [\"linux\", \"windows\", \"macos\"]\n($case.body)",
                    "f": "content\n"
                } | ignore
                let secrets = { age_identity: ($home | path dirname | path join "identity.txt") }
                write-host $home { modules: [{ name: "app" }], ygg: { secrets: $secrets } }
                apply-ok | ignore
                let state = (load-state $home)
                assert equal ($state.links? | default {} | columns) []
                assert equal ($state | get $case.section | columns | length) 1 ($state | to nuon)
                let dest = ($sb | path join "out")
                let before = (open --raw $dest)

                write-host $home { modules: [], ygg: { secrets: $secrets } }
                let r = (run-ygg "apply" "--skip-packages")
                assert ($r.exit_code != 0) $"($case.section): ($r.stdout)"
                assert ($r.stderr | str contains "Plan contains 0 modules") $r.stderr
                assert ($r.stderr | str contains "--force") $r.stderr
                assert equal (open --raw $dest) $before
                assert equal (load-state $home | get $case.section) ($state | get $case.section)
            }
        }
    }
}
