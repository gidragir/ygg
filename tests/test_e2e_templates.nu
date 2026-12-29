# tests/test_e2e_templates.nu — templates and secret files through the real CLI (#84, #85)
use std/assert
use ../src/state.nu [restrict-file-access]
use helpers.nu *

const MARKER = "SECRET-MARKER"

# age mock fails for a source named fail*.age; op mock prints value.txt and counts its calls
def test-env [home: string]: nothing -> record {
    let root = ($home | path dirname)
    let bin = ($root | path join "bin")
    (write-mock-cli $bin "age"
        "printf 'age\\n' >> \"$YGG_T_LOG\"\ncase \"${4##*/}\" in fail*) echo LEAK; echo 'bad key' >&2; exit 1;; esac\ncat \"$YGG_T_PLAIN\""
        ">>\"%YGG_T_LOG%\" echo age\r\necho %~nx4| findstr /b fail >nul && (>&2 echo bad key) && exit /b 1\r\ntype \"%YGG_T_PLAIN%\"")
    (write-mock-cli $bin "op"
        "printf 'op\\n' >> \"$YGG_T_LOG\"\ncat \"$YGG_T_VALUE\""
        ">>\"%YGG_T_LOG%\" echo op\r\ntype \"%YGG_T_VALUE%\"")
    "PLAIN\n" | save -f ($root | path join "plain.txt")
    "old\n" | save -f ($root | path join "value.txt")
    "AGE-SECRET-KEY" | save -f ($root | path join "identity.txt")
    prepend-path-env $bin | merge {
        YGG_T_LOG: ($root | path join "provider.log"),
        YGG_T_PLAIN: ($root | path join "plain.txt"),
        YGG_T_VALUE: ($root | path join "value.txt"),
        YGG_MOCK_PKG_LOG: ($root | path join "pkg.log"),
        YGG_NONINTERACTIVE: "1"
    }
}

def manifest [body: string]: nothing -> string {
    $"name = \"app\"\nos = [\"linux\", \"windows\", \"macos\", \"cachyos\"]\n($body)"
}

def setup-home [home: string, body: string, files: record = {}, secret: string = "literal-value"]: nothing -> string {
    let mod_dir = (make-module $home "app" ({ "ygg.toml": (manifest $body) } | merge $files))
    write-host $home {
        modules: [{ name: "app" }],
        ygg: { secrets: { age_identity: ($home | path dirname | path join "identity.txt") } }
    }
    $"API = \"($secret)\"\n" | save -f ($home | path join "secrets.toml")
    $mod_dir
}

def set-manifest [mod_dir: string, body: string]: nothing -> nothing {
    manifest $body | save -f ($mod_dir | path join "ygg.toml")
}

def apply-ok [...args: string]: nothing -> record {
    let r = (run-ygg "apply" "--skip-packages" ...$args)
    assert equal $r.exit_code 0 $"apply failed: ($r.stdout)\n($r.stderr)"
    $r
}

def log-lines [p: string]: nothing -> list<string> {
    if ($p | path exists) { open --raw $p | lines } else { [] }
}

def files-with [dir: string, marker: string]: nothing -> list<string> {
    safe-glob ($dir | path join "**" "*")
    | where { |f| ($f | path type) == "file" and ((open --raw $f | into binary | bytes index-of ($marker | into binary)) >= 0) }
}

# regression: #84
export def test_dir_link_to_private_template_never_leaks_into_module [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        with-env (test-env $home) {
            let mod_dir = (setup-home $home "[links]\n\"app\" = \"~/.config/app\"\n" {
                "app/main.conf": "main", "token.tmpl": "{{ secret.API }}"
            } $MARKER)
            apply-ok | ignore

            set-manifest $mod_dir "[links]\n\"app/*\" = \"~/.config/app/*\"\n[templates]\n\"token.tmpl\" = { target = \"~/.config/app/token\", private = true }\n"
            let r = (run-ygg "apply" "--skip-packages")
            let dest = ($sb | path join ".config" "app" "token")

            assert equal $r.exit_code 0 $r.stderr
            assert equal (open --raw $dest) $MARKER
            assert equal ($mod_dir | path join "app" "token" | path type) null
            assert equal (files-with $mod_dir $MARKER) []
        }
    }
}

export def test_private_to_public_switch_keeps_new_target [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        with-env (test-env $home) {
            let before = "[templates]\n\"a.tmpl\" = { target = \"~/a\", private = true }\n\"c.tmpl\" = \"~/c\"\n[secret_files]\n\"b.age\" = \"~/b\"\n"
            let after = "[templates]\n\"a.tmpl\" = \"~/a\"\n\"c.tmpl\" = \"~/c\"\n[links]\n\"b.txt\" = \"~/b\"\n"
            let mod_dir = (setup-home $home $before {
                "a.tmpl": "public", "b.age": "cipher", "b.txt": "plain file", "c.tmpl": "public"
            } $MARKER)
            apply-ok | ignore

            set-manifest $mod_dir $after
            "{{ secret.API }}" | save -f ($mod_dir | path join "c.tmpl")
            apply-ok | ignore

            assert equal (open --raw ($sb | path join "a")) "public"
            assert equal (open --raw ($sb | path join "b")) "plain file"
            assert equal (open --raw ($sb | path join "c")) $MARKER
            assert equal ($home | path join ".state" "rendered" "app" "c.tmpl" | path type) null
            assert equal (open --raw ($mod_dir | path join "b.txt")) "plain file"

            let again = (apply-ok)
            assert ($again.stdout | str contains "no changes") $again.stdout
        }
    }
}

# regression: #85
export def test_zero_leak_everywhere [] {
    with-temp-ygg { |home|
        let root = ($home | path dirname)
        let tmp = ($root | path join "tmp")
        mkdir $tmp
        with-env (test-env $home | merge { TMPDIR: $tmp, TEMP: $tmp, TMP: $tmp }) {
            let body = "[templates]\n\"p.tmpl\" = { target = \"~/p.conf\", private = true, on_change = \"hook-p\" }\n[secret_files]\n\"s.age\" = \"~/s.txt\"\n"
            let mod_dir = (setup-home $home $body { "p.tmpl": "v={{ secret.API }}\n", "s.age": "cipher-1" } "op://vault/item/field")
            $"($MARKER)\n" | save -f $env.YGG_T_VALUE
            $"($MARKER)\n" | save -f $env.YGG_T_PLAIN

            mut runs = []
            $runs = ($runs | append (apply-ok))

            "cipher-2" | save -f ($mod_dir | path join "s.age")
            mv ($mod_dir | path join "s.age") ($mod_dir | path join "fail.age")
            set-manifest $mod_dir ($body | str replace '"s.age"' '"fail.age"' | str replace '"~/s.txt"' '"~/s2.txt"')
            let failed = (run-ygg "apply" "--skip-packages")
            assert ($failed.exit_code != 0) $failed.stdout
            $runs = ($runs | append $failed)

            $runs = ($runs | append (run-ygg "apply" "--skip-packages" "--dry-run"))
            $runs = ($runs | append (run-ygg "diff"))
            $runs = ($runs | append (run-ygg "apply" "--skip-packages" "--timing"))
            $runs = ($runs | append (run-ygg "doctor" "--json"))
            $runs = ($runs | append (run-ygg "lint" $mod_dir "--json"))

            for r in $runs {
                assert (not ($"($r.stdout)($r.stderr)" | str contains $MARKER)) $"($r.stdout)\n($r.stderr)"
            }
            let secrets = ($home | path join "secrets.toml")
            let backups = ($home | path join ".state" "backups")
            let leaked = (files-with $home $MARKER | where { |f| $f != $secrets and not ($f | str starts-with $backups) })
            assert equal $leaked []
            assert equal (files-with $tmp $MARKER) []
            assert equal (open --raw ($env.YGG_SANDBOX | path join "p.conf")) $"v=($MARKER)\n"
        }
    }
}

export def test_dry_run_is_offline_and_reports_status [] {
    with-temp-ygg { |home|
        with-env (test-env $home) {
            let body = "[templates]\n\"p.tmpl\" = { target = \"~/p.conf\", private = true }\n\"l.tmpl\" = \"~/l.conf\"\n[secret_files]\n\"s.age\" = \"~/s.txt\"\n"
            let mod_dir = (setup-home $home $body { "p.tmpl": "{{ secret.API }}", "l.tmpl": "plain", "s.age": "cipher-1" } "op://vault/item/field")

            let r = (run-ygg "apply" "--skip-packages" "--dry-run")
            assert equal $r.exit_code 0 $r.stderr
            assert equal ($env.YGG_T_LOG | path exists) false
            assert equal ($home | path join ".state" "rendered" | path type) null
            assert ($r.stdout | str contains "target_missing") $r.stdout

            apply-ok | ignore
            "cipher-2" | save -f ($mod_dir | path join "s.age")
            rm -f $env.YGG_T_LOG
            let r2 = (run-ygg "apply" "--skip-packages" "--dry-run")
            assert ($r2.stdout | str contains "source_changed") $r2.stdout
            assert equal ($env.YGG_T_LOG | path exists) false
        }
    }
}

export def test_failed_target_filters_on_change_and_exits_nonzero [] {
    with-temp-ygg { |home|
        with-env (test-env $home) {
            let body = "[secret_files]\n\"fail.age\" = { target = \"~/a.txt\", on_change = \"hook-a\" }\n\"b.age\" = { target = \"~/b.txt\", on_change = \"hook-b\" }\n"
            setup-home $home $body { "fail.age": "cipher-a", "b.age": "cipher-b" } | ignore

            let r = (run-ygg "apply" "--skip-packages")
            let pkg_log = $env.YGG_MOCK_PKG_LOG

            assert ($r.exit_code != 0)
            assert ((open --raw $pkg_log) | str contains "hook: hook-b")
            assert (not ((open --raw $pkg_log) | str contains "hook: hook-a"))
            assert equal (open ($home | path join ".state" "journal.json")).failed_step "secret_files"
            assert ($r.stderr | str contains "bad key") $r.stderr
            assert (not ($r.stderr | str contains "LEAK"))
        }
    }
}

export def test_refresh_secrets [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        with-env (test-env $home) {
            let body = "[templates]\n\"p.tmpl\" = { target = \"~/p.conf\", private = true, on_change = \"hook-r\" }\n[setup]\nwatch = []\n"
            setup-home $home $body {
                "p.tmpl": "{{ secret.API }}",
                "setup.nu": "\"x\\n\" | save --append ($env.YGG_HOME | path join \"..\" \"setup.log\" | path expand -n)\n"
            } "op://vault/item/field" | ignore
            let dest = ($sb | path join "p.conf")
            let calls = { log-lines $env.YGG_T_LOG | where $it == "op" | length }

            mut op_calls_after = []
            mut dest_after = []
            apply-ok | ignore
            $op_calls_after = ($op_calls_after | append (do $calls))
            $dest_after = ($dest_after | append (open --raw $dest))
            apply-ok "--refresh-secrets" | ignore
            $op_calls_after = ($op_calls_after | append (do $calls))
            $dest_after = ($dest_after | append (open --raw $dest))
            "new\n" | save -f $env.YGG_T_VALUE
            apply-ok | ignore
            $op_calls_after = ($op_calls_after | append (do $calls))
            $dest_after = ($dest_after | append (open --raw $dest))
            apply-ok "--refresh-secrets" | ignore
            $op_calls_after = ($op_calls_after | append (do $calls))
            $dest_after = ($dest_after | append (open --raw $dest))

            assert equal $op_calls_after [1, 2, 2, 3]
            assert equal $dest_after ["old", "old", "old", "new"]
            assert equal (log-lines $env.YGG_MOCK_PKG_LOG | where $it == "hook: hook-r" | length) 2
            assert equal (log-lines ($home | path dirname | path join "setup.log") | length) 1
            assert ((run-ygg "apply" "--skip-packages" "--refresh-secrets" "--dry-run").stdout | str contains "REFRESH")
            assert equal (do $calls) 3
            assert ((run-ygg "completions" "zsh").stdout | str contains "refresh-secrets")
        }
    }
}

# one source in [links] and in [templates] shares the mark on_change:<module>:<key>
export def test_shared_on_change_key_of_link_and_template_settles [] {
    with-temp-ygg { |home|
        with-env (test-env $home) {
            let body = "[links]\n\"x.conf\" = { target = \"~/x.link\", on_change = \"hook-link\" }\n[templates]\n\"x.conf\" = { target = \"~/x.rendered\", on_change = \"hook-tpl\" }\n"
            setup-home $home $body { "x.conf": "{{ os }}\n" } | ignore
            apply-ok | ignore
            let again = (apply-ok)

            assert ($again.stdout | str contains "no changes") $again.stdout
            let hooks = (log-lines $env.YGG_MOCK_PKG_LOG | where { |l| $l | str starts-with "hook: " } | sort)
            assert equal $hooks ["hook: hook-link", "hook: hook-tpl"]
        }
    }
}

export def test_timing_has_new_phases_and_module_setup [] {
    with-temp-ygg { |home|
        with-env (test-env $home) {
            setup-home $home "[links]\n\"a\" = \"~/a\"\n" { "a": "a", "setup.nu": "print -n \"\"\n" } | ignore
            let r = (apply-ok "--timing")
            let t = ($r.stderr | lines | where { |l| $l | str starts-with "[timing]" })

            assert ($t.0 | str contains "templates=")
            assert ($t.0 | str contains "secret_files=")
            assert ($t | any { |l| $l =~ '^\[timing\] setup: app=\d+ms' }) $r.stderr
        }
    }
}

# variables of a new module can only be set after registration: `add` must not fail half way
export def test_add_with_unset_required_var_registers_and_explains [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        with-env (test-env $home) {
            let source = ($home | path dirname | path join "src" "app")
            mkdir $source
            manifest "required_vars = [\"email\"]\n[templates]\n\"m.tmpl\" = \"~/m.conf\"\n" | save -f ($source | path join "ygg.toml")
            "{{ email }}" | save -f ($source | path join "m.tmpl")

            let dry = (run-ygg "add" $source "--dry-run" "--skip-packages")
            assert equal $dry.exit_code 0 $"($dry.stdout)\n($dry.stderr)"
            assert ($dry.stderr | str contains "email") $dry.stderr

            let r = (run-ygg "add" $source "--skip-packages")
            assert equal $r.exit_code 0 $"($r.stdout)\n($r.stderr)"
            assert ($r.stderr | str contains "[[modules]].vars") $r.stderr
            assert equal ((open ($home | path join "host.toml")).modules | get name) ["app"]
            assert equal ($sb | path join "m.conf" | path type) null
            assert equal ($home | path join ".state" "journal.json" | path type) null
            assert ((run-ygg "apply" "--skip-packages").exit_code != 0) "a plain apply still requires the variable"

            write-host $home { modules: [{ name: "app", vars: { email: "a@example.com" } }] }
            apply-ok | ignore
            assert equal (open --raw ($sb | path join "m.conf")) "a@example.com"
        }
    }
}

# the sources of a private target do not change with its secret: the on_change mark has to follow the content
const WATCHED_PRIVATE = "[templates]\n\"p.tmpl\" = { target = \"~/p.conf\", private = true, on_change = \"hook-p\" }\n[secret_files]\n\"c.age\" = { target = \"~/c.txt\", on_change = \"hook-c\" }\n[services.systemd.user.restart_on_change]\n\"p.service\" = [\"p.tmpl\"]\n\"c.service\" = [\"c.age\"]\n"

def rotate-private [home: string]: nothing -> nothing {
    "API = \"v2\"\n" | save -f ($home | path join "secrets.toml")
    "PLAIN-2" | save -f $env.YGG_T_PLAIN
}

def assert-private-actions [] {
    let log = (log-lines $env.YGG_MOCK_PKG_LOG)
    for want in ["hook: hook-p" "hook: hook-c" "restart p.service" "restart c.service"] {
        assert ($log | any { |l| $l | str contains $want }) $"($want) is missing in ($log | to nuon)"
    }
}

export def test_private_on_change_survives_failed_hook_and_restart [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        with-env (test-env $home) {
            setup-home $home $WATCHED_PRIVATE { "p.tmpl": "{{ secret.API }}", "c.age": "cipher" } "v1" | ignore
            apply-ok | ignore
            assert-private-actions

            rotate-private $home
            let failed = (with-env { YGG_MOCK_HOOK_FAIL: "hook-p,hook-c", YGG_MOCK_SERVICE_FAIL: "p.service,c.service" } {
                run-ygg "apply" "--skip-packages" "--refresh-secrets"
            })
            assert ($failed.exit_code != 0) $failed.stderr
            assert equal (open --raw ($sb | path join "p.conf")) "v2"

            rm -f $env.YGG_MOCK_PKG_LOG
            apply-ok | ignore
            assert-private-actions

            rm -f $env.YGG_MOCK_PKG_LOG
            let settled = (apply-ok)
            assert ($settled.stdout | str contains "no changes") $settled.stdout
            assert equal (log-lines $env.YGG_MOCK_PKG_LOG) []
        }
    }
}

export def test_private_on_change_survives_setup_failure [] {
    with-temp-ygg { |home|
        with-env (test-env $home) {
            setup-home $home $WATCHED_PRIVATE {
                "p.tmpl": "{{ secret.API }}",
                "c.age": "cipher",
                "setup.nu": "if ($env.YGG_HOME | path join \"fail-setup\" | path exists) { error make { msg: \"boom\" } }\n"
            } "v1" | ignore
            apply-ok | ignore

            rotate-private $home
            "" | save ($home | path join "fail-setup")
            let failed = (run-ygg "apply" "--skip-packages" "--refresh-secrets")
            assert ($failed.exit_code != 0) $failed.stderr

            rm ($home | path join "fail-setup")
            rm -f $env.YGG_MOCK_PKG_LOG
            apply-ok | ignore
            assert-private-actions
        }
    }
}

# gate D: every Wave 2 manifest section through apply, the invariant gate and remove
export def test_wave2_full_cycle_invariants [] {
    with-temp-ygg { |home|
        let sb = $env.YGG_SANDBOX
        with-env (test-env $home) {
            let body = 'required_vars = ["email"]
[vars]
accent = "blue"
shell.path = "/bin/sh"
[scope.pc.vars]
accent = "green"
[links]
"plain.conf" = "~/.config/app/plain.conf"
[templates]
"link.tmpl" = { target = "~/.config/app/link.conf", on_change = "hook-link" }
"copy.tmpl" = { target = "~/.config/app/copy.conf", mode = "copy" }
"private.tmpl" = { target = "~/.config/app/private.conf", private = true, on_change = "hook-private" }
[secret_files."key.age"]
target = "~/.config/app/key"
[setup]
watch = ["watched.json"]
'
            setup-home $home $body {
                "plain.conf": "plain",
                "link.tmpl": "{{ accent }} {{ shell.path }} {{ email }} \\{{ raw }}",
                "copy.tmpl": "{{ os }}",
                "private.tmpl": "token={{ secret.API }}",
                "key.age": "cipher",
                "watched.json": "{}",
                "setup.nu": "print -n \"\"\n"
            } $MARKER | ignore
            write-host $home {
                modules: [{ name: "app", scopes: ["pc"], vars: { email: "a@example.com" } }],
                ygg: { secrets: { age_identity: ($home | path dirname | path join "identity.txt") } }
            }
            let app = ($sb | path join ".config" "app")
            let private = ($app | path join "private.conf")
            let key = ($app | path join "key")
            assert (restrict-file-access ($home | path join "secrets.toml"))

            apply-ok | ignore

            assert equal (open --raw ($app | path join "link.conf")) "green /bin/sh a@example.com {{ raw }}"
            assert equal (open --raw $private) $"token=($MARKER)"
            assert equal (open --raw $key) "PLAIN\n"
            assert-restricted $private
            assert-restricted $key
            assert-post-apply-invariants $home $sb
            assert ((apply-ok).stdout | str contains "no changes")

            let r = (run-ygg "remove" "app")
            assert equal $r.exit_code 0 $"($r.stdout)\n($r.stderr)"

            for target in [$private, $key, ($app | path join "link.conf"), ($app | path join "copy.conf"), ($app | path join "plain.conf")] {
                assert equal ($target | path type) null $target
            }
            let backups = (safe-glob ($home | path join ".state" "backups" "**" "*") | where { |f| ($f | path type) == "file" })
            for content in [$"token=($MARKER)", "PLAIN\n"] {
                let saved = ($backups | where { |f| (open --raw $f | into binary) == ($content | into binary) })
                assert equal ($saved | length) 1 $"no single backup of ($content): ($backups | to nuon)"
                assert-restricted $saved.0
            }
            assert equal ($home | path join ".state" "rendered" "app" | path type) null
            let state = (open ($home | path join ".state" "state.json"))
            assert equal ($state.templates? | default {}) {}
            assert equal ($state.secret_files? | default {}) {}
        }
    }
}
