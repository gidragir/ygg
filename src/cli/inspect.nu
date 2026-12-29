# src/cli/inspect.nu
# CLI handlers for inspection & diagnostics: status, secrets, doctor, lint, __complete, completions

use ../state.nu [get-ygg-home, assert-sandbox-home, acquire-host-lock, release-host-lock, list-recent-backups]
use ../git.nu [modules-status, status-table-rows]
use ../doctor.nu [secrets-status, run-doctor, doctor-fix, ack-shadow]
use ../lint.nu [run-lint]
use ../completions.nu [COMPLETION_SHELLS, complete-entries, generate-completions-nu, generate-completions-zsh, generate-completions-bash, generate-completions-fish, generate-completions-ps1, generate-completions-carapace]

# Compute CLI exit code for structured report commands (doctor, lint)
export def report-exit-code [report: list, manifest_checks: list<string>]: nothing -> int {
    if ($report | any { |r| ($r.severity == "error") and ($r.check in $manifest_checks) }) {
        3
    } else if ($report | any { |r| $r.severity in ["error", "warn"] }) {
        2
    } else {
        0
    }
}

export def cmd-status [
    --all,
    --json
]: nothing -> nothing {
    let ygg_home = (get-ygg-home)
    let rows = if $all { modules-status $ygg_home --all } else { modules-status $ygg_home }
    if $json {
        print ($rows | to json --raw)
    } else {
        print (status-table-rows $rows $ygg_home | table)
        let recent = (list-recent-backups $ygg_home --limit 5)
        if ($recent | is-not-empty) {
            print "Recent backups (5 max):"
            for b in $recent {
                if $b.legacy {
                    print $"  ($b.id)  \(legacy\)"
                } else {
                    let count = ($b.targets | length)
                    let shown = ($b.targets | first 3 | str join ", ")
                    let tail = if $count > 3 { $" +($count - 3) more" } else { "" }
                    print $"  ($b.id)  \(($count) path\(s\)\): ($shown)($tail)"
                }
            }
        }
    }
}

export def cmd-secrets [
    --json
]: nothing -> nothing {
    let ygg_home = (get-ygg-home)
    let st = (secrets-status $ygg_home)
    if $json {
        print ($st | to json --raw)
        return
    }
    if ($st.error != "") {
        print -e $"[ygg] Warning: ($st.error)"
    }
    let file_state = if $st.is_file {
        if $st.permissions_ok {
            $"present, ($st.permissions)"
        } else if ($st.permissions_status == "unreadable") {
            $"present, UNREADABLE: ($st.permissions)"
        } else {
            $"present, INSECURE: ($st.permissions)"
        }
    } else {
        $st.permissions
    }
    print $"Secrets file: ($st.path) \(($file_state)\)"
    if $st.materialize {
        print "Materialize external secrets: enabled (plaintext files on disk)"
    }
    mut expected_all = []
    if ($st.modules | is-empty) {
        print "No enabled modules declare secrets.example.toml."
    } else {
        for m in $st.modules {
            $expected_all = ($expected_all | append ($m.variables | get key))
            print ""
            print $"Module '($m.module)':"
            if ($m.variables | is-empty) {
                print "  (no keys declared)"
            } else {
                let rows = ($m.variables | each { |v|
                    { key: $v.key, status: $v.status, provider: (if $v.provider == "" { "-" } else { $v.provider }) }
                })
                print ($rows | table)
            }
        }
    }
    let extra = ($st.defined_keys | where { |k| $k.key not-in $expected_all })
    if ($extra | is-not-empty) {
        print ""
        print "Extra keys in secrets.toml (not in module templates):"
        let rows = ($extra | each { |v|
            { key: $v.key, status: $v.status, provider: (if $v.provider == "" { "-" } else { $v.provider }) }
        })
        print ($rows | table)
    }
}

export def cmd-doctor [
    --json,
    --fix,
    --yes,
    --ack-shadow,
    --sandbox: string = ""
]: nothing -> int {
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox
    let ygg_home = (get-ygg-home)
    let is_fixable = { |r| ($r.check in ["perm", "state_orphan"]) or (($r.check == "orphan_link") and ($r.owned? | default false)) }
    mut report = []
    mut fixed_findings = []
    mut acknowledged = []

    if ($fix and $yes) or ($ack_shadow and (not $fix)) {
        # Non-interactive mutating path: acquire lock up front so run-doctor executes once under the lock.
        let lock_cmd = if $fix { "doctor-fix" } else { "doctor-ack" }
        let lock_file = (acquire-host-lock $ygg_home $lock_cmd)
        try {
            $report = (run-doctor $ygg_home --sandbox=$effective_sandbox)
            if $fix {
                let fixable = ($report | where $is_fixable)
                if ($fixable | is-not-empty) {
                    $fixed_findings = (doctor-fix $ygg_home $fixable --sandbox=$effective_sandbox)
                    if ($fixed_findings | where status == "fixed" | is-not-empty) {
                        $report = (run-doctor $ygg_home --sandbox=$effective_sandbox)
                    }
                }
            }
            if $ack_shadow {
                $acknowledged = (ack-shadow $ygg_home $report)
                if ($acknowledged | is-not-empty) {
                    $report = (run-doctor $ygg_home --sandbox=$effective_sandbox)
                }
            }
        } catch { |e|
            release-host-lock $lock_file
            error make { msg: $e.msg }
        }
        release-host-lock $lock_file
    } else {
        $report = (run-doctor $ygg_home --sandbox=$effective_sandbox)
        mut confirmed_fix = false
        if $fix {
            let fixable = ($report | where $is_fixable)
            if ($fixable | is-not-empty) {
                if not $json {
                    print $"Doctor --fix: found (($fixable | length)) fixable finding\(s\)."
                }
                let answer = (try { input "Apply automatic fixes? [y/N]: " } catch { "n" })
                $confirmed_fix = (($answer | str trim | str lowercase) in ["y", "yes"])
                if (not $confirmed_fix) and (not $json) {
                    print "Doctor --fix aborted by user."
                }
            }
        }
        if $confirmed_fix or $ack_shadow {
            let lock_cmd = if $confirmed_fix { "doctor-fix" } else { "doctor-ack" }
            let lock_file = (acquire-host-lock $ygg_home $lock_cmd)
            try {
                let fresh = (run-doctor $ygg_home --sandbox=$effective_sandbox)
                $report = $fresh
                if $confirmed_fix {
                    $fixed_findings = (doctor-fix $ygg_home ($fresh | where $is_fixable) --sandbox=$effective_sandbox)
                    if ($fixed_findings | where status == "fixed" | is-not-empty) {
                        $report = (run-doctor $ygg_home --sandbox=$effective_sandbox)
                    }
                }
                if $ack_shadow {
                    $acknowledged = (ack-shadow $ygg_home $report)
                    if ($acknowledged | is-not-empty) {
                        $report = (run-doctor $ygg_home --sandbox=$effective_sandbox)
                    }
                }
            } catch { |e|
                release-host-lock $lock_file
                error make { msg: $e.msg }
            }
            release-host-lock $lock_file
        }
    }

    let errors = ($report | where { |r| $r.severity == "error" } | length)
    if $json {
        let out = if $fix or $ack_shadow {
            { findings: $report }
            | merge (if $fix { { fixed: $fixed_findings } } else { {} })
            | merge (if $ack_shadow { { acknowledged: $acknowledged } } else { {} })
        } else {
            $report
        }
        print ($out | to json --raw)
    } else {
        if ($fixed_findings | is-not-empty) {
            print "Fixed findings:"
            print ($fixed_findings | select check target action status | table --expand)
            print ""
        }
        if $ack_shadow {
            print $"Acknowledged ($acknowledged | length) shadow finding\(s\)."
        }
        if ($report | is-not-empty) {
            print ($report | table --expand)
        }
        let warns = ($report | where { |r| $r.severity == "warn" } | length)
        print $"Doctor: ($errors) error\(s\), ($warns) warning\(s\)."
    }
    report-exit-code $report ["plan"]
}

export def cmd-lint [
    path: string = ".",
    src_dir: string = "",
    --packages,
    --os: string = "",
    --json
]: nothing -> int {
    let os_list = ($os | split row "," | each { |s| $s | str trim | str lowercase } | where { |s| $s != "" })
    let report = (run-lint $path --packages=$packages --os=$os_list --src-dir=$src_dir)
    let errors = ($report | where { |r| $r.severity == "error" } | length)
    if $json {
        print ($report | to json --raw)
    } else {
        if ($report | is-not-empty) {
            print ($report | table --expand)
        }
        let warns = ($report | where { |r| $r.severity == "warn" } | length)
        print $"Lint: ($errors) error\(s\), ($warns) warning\(s\)."
    }
    report-exit-code $report ["schema", "plan"]
}

export def cmd-complete [
    kind: string,
    --json,
    --sandbox: string = ""
]: nothing -> nothing {
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox
    let ygg_home = (get-ygg-home)
    let items = (complete-entries ($kind | str lowercase) $ygg_home)
    if $json {
        print ($items | to json)
    } else if ($items | is-not-empty) {
        print ($items | get value | str join "\n")
    }
}

export def cmd-completions [shell: string]: nothing -> nothing {
    let s = ($shell | str lowercase)
    match $s {
        "nu" | "nushell" => {
            print (generate-completions-nu)
        }
        "zsh" => {
            print (generate-completions-zsh)
        }
        "bash" => {
            print (generate-completions-bash)
        }
        "fish" => {
            print (generate-completions-fish)
        }
        "ps1" | "powershell" => {
            print (generate-completions-ps1)
        }
        "carapace" => {
            print (generate-completions-carapace)
        }
        _ => {
            let valid = ($COMPLETION_SHELLS | str join ", ")
            error make { msg: $"Unsupported shell: '($shell)'. Supported shells: ($valid)" }
        }
    }
}
