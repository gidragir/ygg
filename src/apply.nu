# src/apply.nu
# Yggdrasil configuration manager — apply pipeline orchestration (RFC-011/012/020/043/059)

use types.nu [ApplyPlanStatus]
use state.nu *
use manifest.nu *
use link.nu *
use sdk.nu *
use env.nu *
use pkg.nu *
use git.nu *
use container.nu *
use progress.nu *

# Print backup summary for the current run to stderr when backups were recorded
export def print-backup-summary [ygg_home: string, backup_id: string]: nothing -> nothing {
    let bkp_summary = (format-backup-summary (read-backup-run $ygg_home $backup_id))
    if ($bkp_summary != "") {
        print -e $bkp_summary
    }
}

# RFC-013: manager selection and --skip-packages are mutually exclusive
export def assert-pkg-flags [pkg: string, skip_packages: bool]: nothing -> nothing {
    if ($pkg | str trim | is-not-empty) and $skip_packages {
        error make { msg: "--pkg cannot be combined with --skip-packages" }
    }
}

# Print one planned operation line: "  <OP>  <dest>  (<module>: <key>) <detail>"
export def print-op-line [o: record]: nothing -> nothing {
    let owner = if ($o.key != "") { $o.module + ": " + $o.key } else { $o.module }
    let detail = if ($o.detail != "") { " " + $o.detail } else { "" }
    print ("  " + ($o.op | fill --alignment left --width 15) + " " + $o.dest + "  (" + $owner + ")" + $detail)
}

export def print-link-failures [link_failed: list]: nothing -> nothing {
    for f in $link_failed {
        print -e $"[ygg] Error: failed to link '($f.dest)' -> '($f.src)' \(($f.module)\): ($f.stderr)"
    }
}

export def format-apply-failures [prune_failed: list, pkg_failed: list, link_failed: list, svc_failed: list = [], ctr_failed: list = []]: nothing -> list<string> {
    mut errors = []
    if ($prune_failed | is-not-empty) {
        $errors = ($errors | append ("Package pruning failed for: " + ($prune_failed | str join ", ")))
    }
    if ($pkg_failed | is-not-empty) {
        let failed_pkgs = ($pkg_failed | each { |f|
            let meta = $"($f.reason), exit ($f.exit_code? | default 1)"
            let snippet = if (($f.tail? | default "") != "") { $f.tail | lines | last | str trim } else { "" }
            if $snippet != "" { $"($f.mgr): ($f.pkg) \(($meta): ($snippet)\)" } else { $"($f.mgr): ($f.pkg) \(($meta)\)" }
        } | str join ", ")
        $errors = ($errors | append ("Package installation failed for: " + $failed_pkgs))
    }
    if ($link_failed | is-not-empty) {
        $errors = ($errors | append $"($link_failed | length) link\(s\) failed: ($link_failed | get dest | str join ', ')")
    }
    if ($svc_failed | is-not-empty) {
        $errors = ($errors | append ("Service actions failed: " + ($svc_failed | each { |f| $f.manager + ": " + $f.action + " " + $f.service + " (" + $f.stderr + ")" } | str join ", ")))
    }
    if ($ctr_failed | is-not-empty) {
        $errors = ($errors | append ("Container actions failed: " + ($ctr_failed | each { |f| $f.module + ": " + $f.action + " " + $f.project + " (" + $f.stderr + ")" } | str join ", ")))
    }
    $errors
}

def plan-error-status [msg: string]: nothing -> ApplyPlanStatus {
    { exit_code: 3, changes: 0, unchanged: 0, error: $msg }
}

def elapsed-ms [start: datetime]: nothing -> int {
    (((date now) - $start) / 1ms | math round | into int)
}

def print-timing-report [phases: list<record<phase: string, ms: int>>, total_ms: int]: nothing -> nothing {
    let parts = ($phases | each { |p| $"($p.phase)=($p.ms)ms" } | str join " ")
    print -e $"[timing] ($parts) total=($total_ms)ms"
}

# Apply pipeline shared by `apply`, `diff` and `add` (--extra-modules: virtual modules, RFC-012)
export def apply-plan [
    --dry-run,
    --force,
    --all,
    --skip-packages,
    --pkg: string = "",
    --pkg-timeout: int = -1,
    --refresh-packages,
    --sandbox: string = "",
    --extra-modules: list<record> = [],
    --locked,
    --prune-packages,
    --force-system-prune,
    --containers-enable: list<string> = [],
    --containers-disable: list<string> = [],
    --added-module: string = "",
    --return-status,
    --timing
]: nothing -> any {
    let t_total = (date now)
    let timing_enabled = ($timing or (($env.YGG_TIMING? | default "") == "1"))
    assert-pkg-flags $pkg $skip_packages
    let effective_sandbox = if ($sandbox != "") {
        $sandbox
    } else {
        ($env.YGG_SANDBOX? | default "")
    }
    assert-sandbox-home $effective_sandbox

    let ygg_home = (get-ygg-home)
    if not $dry_run {
        ensure-ygg-dirs $ygg_home
    }

    let t_plan = (date now)
    let load_plan = { ||
        apply-container-overrides (resolve-effective-plan $ygg_home --extra-modules $extra_modules) $containers_enable $containers_disable
    }
    let plan_load = if $return_status {
        try {
            { ok: true, plan: (do $load_plan), err: "" }
        } catch { |e|
            { ok: false, plan: null, err: ($e.msg? | default ($e | to text)) }
        }
    } else {
        { ok: true, plan: (do $load_plan), err: "" }
    }
    if not $plan_load.ok {
        return (plan-error-status $plan_load.err)
    }
    let plan = $plan_load.plan
    let plan_ms = (elapsed-ms $t_plan)
    let docs_env = if ($nu.os-info.family == "windows") and ($effective_sandbox == "") and (($env.YGG_DOCUMENTS_DIR? | default "") == "") and (($plan | to json --raw) | str contains "$DOCUMENTS") {
        { YGG_DOCUMENTS_DIR: (resolve-documents-dir) }
    } else {
        {}
    }

    with-env $docs_env {
    if $locked {
        let lock_errors = (verify-ygg-lock $ygg_home $plan)
        if ($lock_errors | is-not-empty) {
            let msg = ($lock_errors | str join "; ")
            if $return_status {
                return (plan-error-status $msg)
            }
            error make { msg: $msg }
        }
    }

    let state = (load-state $ygg_home)
    let plan_mods = ($plan.modules? | default [])
    let state_links = ($state.links? | default {})
    if ($plan_mods | is-empty) and ($state_links | columns | is-not-empty) and (not $force) {
        let msg = "Plan contains 0 modules but active links exist. Refusing to prune all links without --force."
        if $return_status {
            return (plan-error-status $msg)
        }
        error make { msg: $msg }
    }

    # 0. Pre-flight barrier (RFC-020): before package managers and before any link change.
    # Result is reused by apply-links (--resolved/--ops/--skip-preflight) so planning and hashing run once (ADR-04);
    # assumes package installation does not mutate existing link targets.
    let t_preflight = (date now)
    let resolved = (resolve-link-targets $plan --sandbox=$effective_sandbox)
    let initial_ops = (compute-link-ops $ygg_home $resolved --force=$force --sandbox=$effective_sandbox)
    if not $dry_run { progress-step "preflight" "checking plan" }
    let problems = (preflight-check $ygg_home $plan $resolved $initial_ops --force=$force --sandbox=$effective_sandbox)
    if ($problems | is-not-empty) {
        let msg = (format-preflight-errors $problems)
        if $return_status {
            return (plan-error-status $msg)
        }
        error make { msg: $msg }
    }
    let ops = if not $dry_run {
        let had_orphan_probes = ($initial_ops | any { |o|
            let clean = (($o.dest? | default "") | str replace --regex '(?<=[^:/\\])[/\\]+$' '')
            ($clean != "") and (not ($clean | str contains "*")) and (not ($clean | str contains "?")) and (($clean + ".ygg-probe" | path type) != null)
        })
        let locked = (probe-locked-targets $initial_ops)
        if ($locked | is-not-empty) {
            error make { msg: (format-preflight-errors $locked) }
        }
        if $had_orphan_probes {
            compute-link-ops $ygg_home $resolved --force=$force --sandbox=$effective_sandbox
        } else {
            $initial_ops
        }
    } else {
        $initial_ops
    }
    let preflight_ms = (elapsed-ms $t_preflight)

    let mod_count = ($plan_mods | length)

    mut effective_refresh_packages = $refresh_packages
    # Check pending journal before starting mutations (RFC-043)
    let pending_journal = (check-pending-journal $ygg_home)
    if $pending_journal.state in ["interrupted", "failed"] {
        let rec_step = (if ($pending_journal.failed_step | is-empty) { "unknown" } else { $pending_journal.failed_step })
        if $dry_run {
            print -e $"[ygg] Would recover: previous apply ($pending_journal.state) at step '($rec_step)'; would re-run the full pipeline."
        } else {
            print -e $"[ygg] Recovering: previous apply ($pending_journal.state) at step '($rec_step)'; re-running full pipeline."
        }
        let packages_committed = (($pending_journal.steps?.packages? | default "") == "COMMITTED")
        if not $packages_committed {
            $effective_refresh_packages = true
        }
    }

    if $dry_run {
        # RFC-011: plan only, nothing on the host changes
        report-collisions $resolved
        let t_pkg = (date now)
        mut pruned_cmds: list<string> = []
        if $prune_packages {
            let res = (prune-unused-packages $ygg_home $plan --dry-run --force-system-prune=$force_system_prune --pkg=$pkg --sandbox=$effective_sandbox)
            $pruned_cmds = $res.executed
        }
        let pkg_res = (install-packages $ygg_home $plan --dry-run --skip-packages=$skip_packages --pkg=$pkg --pkg-timeout=$pkg_timeout --refresh-packages=$effective_refresh_packages --sandbox=$effective_sandbox)
        let packages_ms = (elapsed-ms $t_pkg)

        let t_links = (date now)
        for o in $ops {
            if $all or ($o.op != "OK") {
                print-op-line $o
            }
        }
        let links_ms = (elapsed-ms $t_links)
        for cmd in $pruned_cmds {
            print ("  " + ("PRUNE" | fill --alignment left --width 15) + " " + $cmd)
        }
        for cmd in $pkg_res.executed {
            print ("  " + ("PKG" | fill --alignment left --width 15) + " " + $cmd)
        }
        for mgr in $pkg_res.skipped {
            print ("  " + ("PKG" | fill --alignment left --width 15) + " " + $mgr + " SKIP (cached)")
        }
        let t_env = (date now)
        compile-environment $ygg_home $plan --dry-run --force=$force --sandbox=$effective_sandbox | ignore
        let env_ms = (elapsed-ms $t_env)

        let t_setup = (date now)
        mut setup_count = 0
        for mod_entry in $plan_mods {
            let mod_dir = ($mod_entry.dir? | default ($ygg_home | path join "modules" ($mod_entry.name? | default "")))
            let has_setup = ($mod_dir | path join "setup.nu" | path exists)
            let is_safe = ($mod_entry.manifest?.setup?.dry_run_safe?
                | default ($mod_entry.setup?.dry_run_safe?
                | default ($mod_entry.dry_run_safe? | default false)))
            if $has_setup {
                $setup_count = $setup_count + 1
            }
            if $has_setup and $is_safe {
                print ("  " + ("SETUP" | fill --alignment left --width 15) + " " + ($mod_entry.name? | default "") + "  (YGG_DRY_RUN=true)")
            }
            run-module-setup $ygg_home $mod_entry --dry-run --force=$force --sandbox=$effective_sandbox
        }
        let hooks = (run-link-hooks $ygg_home $resolved.targets $ops --dry-run --force=$force --sandbox=$effective_sandbox --modules=$plan_mods)
        for h in $hooks {
            print ("  " + ("HOOK" | fill --alignment left --width 15) + " " + $h.cmd + "  (" + $h.module + ": " + ($h.keys | str join ", ") + ")")
        }
        let setup_ms = (elapsed-ms $t_setup)

        let t_svc = (date now)
        let svc_res = (run-service-actions $ygg_home $plan $ops --dry-run --force=$force --sandbox=$effective_sandbox)
        let services_ms = (elapsed-ms $t_svc)

        let t_ctr = (date now)
        let ctr_res = (run-container-step $ygg_home $plan --dry-run --force-up $containers_enable --sandbox=$effective_sandbox)
        for r in $ctr_res.results {
            let tail = $"  \(($r.module): ($r.reason)\)"
            print ("  " + ("CONTAINER" | fill --alignment left --width 15) + " " + $r.action + " " + $r.project + $tail)
        }
        let containers_ms = (elapsed-ms $t_ctr)

        let t_fin = (date now)
        let changes = (($ops | where op != "OK" | length) + ($pkg_res.executed | length) + ($pruned_cmds | length) + $setup_count + ($hooks | length) + ($svc_res | length) + ($ctr_res.results | length))
        let unchanged = ($ops | where op == "OK" | length)
        print $"Plan: ($changes) change\(s\), ($unchanged) unchanged across ($mod_count) module\(s\). No changes made."
        let finalize_ms = (elapsed-ms $t_fin)
        if $timing_enabled {
            print-timing-report [
                { phase: "plan", ms: $plan_ms }
                { phase: "preflight", ms: $preflight_ms }
                { phase: "packages", ms: $packages_ms }
                { phase: "links", ms: $links_ms }
                { phase: "env", ms: $env_ms }
                { phase: "setup", ms: $setup_ms }
                { phase: "services", ms: $services_ms }
                { phase: "containers", ms: $containers_ms }
                { phase: "finalize", ms: $finalize_ms }
            ] (elapsed-ms $t_total)
        }
        if $return_status {
            return { exit_code: (if $changes > 0 { 2 } else { 0 }), changes: $changes, unchanged: $unchanged, error: "" }
        }
        return
    }

    let effective_refresh_packages = $effective_refresh_packages
    let run_backup_id = if (($env.YGG_BACKUP_ID? | default "") != "") {
        $env.YGG_BACKUP_ID
    } else {
        new-backup-id
    }

    with-env { YGG_BACKUP_ID: $run_backup_id } {
        # Begin WAL transaction (RFC-043)
        begin-journal-transaction $ygg_home $plan

        try {
        # 1. Prune unused packages if requested (RFC-030 / RFC-043)
        let t_pkg = (date now)
        record-journal-step $ygg_home "prune_packages" "IN_PROGRESS"
        let prune_res = if $prune_packages {
            prune-unused-packages $ygg_home $plan --force-system-prune=$force_system_prune --pkg=$pkg --sandbox=$effective_sandbox
        } else {
            { executed: [], failed: [], skipped: [] }
        }
        if ($prune_res.failed | is-not-empty) {
            record-journal-step $ygg_home "prune_packages" "FAILED"
        } else {
            record-journal-step $ygg_home "prune_packages" "COMMITTED"
        }

        # 2. Install packages
        record-journal-step $ygg_home "packages" "IN_PROGRESS"
        let pkg_res = (install-packages $ygg_home $plan --skip-packages=$skip_packages --pkg=$pkg --pkg-timeout=$pkg_timeout --refresh-packages=$effective_refresh_packages --sandbox=$effective_sandbox)
        if ($pkg_res.failed | is-not-empty) {
            record-journal-step $ygg_home "packages" "FAILED"
        } else {
            record-journal-step $ygg_home "packages" "COMMITTED"
        }
        let packages_ms = (elapsed-ms $t_pkg)

        # 3. Deploy links and file copies (PRUNE first; per-link failures are collected)
        let t_links = (date now)
        record-journal-step $ygg_home "links" "IN_PROGRESS"
        progress-step "links" "applying symlinks and copies"
        let link_res = (apply-links $ygg_home $plan --force=$force --sandbox=$effective_sandbox --resolved $resolved --ops $ops --skip-preflight)
        if ($link_res.failed | is-not-empty) {
            record-journal-step $ygg_home "links" "FAILED"
        } else {
            record-journal-step $ygg_home "links" "COMMITTED"
        }
        let links_ms = (elapsed-ms $t_links)

        # 4. Compile shell environments and aliases
        let t_env = (date now)
        record-journal-step $ygg_home "env" "IN_PROGRESS"
        let env_res = (try {
            compile-environment $ygg_home $plan --force=$force --sandbox=$effective_sandbox | ignore
            { failed: false, msg: "" }
        } catch { |e| { failed: true, msg: ($e.msg? | default ($e | to text)) } })
        if $env_res.failed {
            record-journal-step $ygg_home "env" "FAILED"
            print-link-failures $link_res.failed
            let prior = (format-apply-failures $prune_res.failed $pkg_res.failed $link_res.failed)
            let err_msg = if $env_res.msg != "" { $env_res.msg } else { "environment compilation failed" }
            error make { msg: ([$err_msg] | append $prior | str join "; ") }
        }
        record-journal-step $ygg_home "env" "COMMITTED"
        let env_ms = (elapsed-ms $t_env)

        # 5. Run module procedural setup scripts
        let t_setup = (date now)
        record-journal-step $ygg_home "setup" "IN_PROGRESS"
        let setup_res = (try {
            for mod_entry in $plan_mods {
                run-module-setup $ygg_home $mod_entry --force=$force --sandbox=$effective_sandbox
            }
            { failed: false, msg: "" }
        } catch { |e| { failed: true, msg: ($e.msg? | default ($e | to text)) } })
        if $setup_res.failed {
            record-journal-step $ygg_home "setup" "FAILED"
            print-link-failures $link_res.failed
            let prior = (format-apply-failures $prune_res.failed $pkg_res.failed $link_res.failed)
            let err_msg = if $setup_res.msg != "" { $setup_res.msg } else { "module setup failed" }
            error make { msg: ([$err_msg] | append $prior | str join "; ") }
        }
        record-journal-step $ygg_home "setup" "COMMITTED"

        # Filter out failed link targets and their (module, key) groups before hooks/services (ADR-01, #54)
        let failed_dests = ($link_res.failed | each { |f| normalize-case $f.dest })
        let failed_keys = ($ops
            | where { |o| ((normalize-case ($o.dest? | default "")) in $failed_dests) and (($o.key? | default "") != "") }
            | each { |o| $"($o.module? | default '')\u{1f}($o.key)" }
            | uniq)
        let ok_ops = if ($failed_dests | is-empty) {
            $ops
        } else {
            $ops | where { |o|
                ((normalize-case ($o.dest? | default "")) not-in $failed_dests) and ($"($o.module? | default '')\u{1f}($o.key? | default '')" not-in $failed_keys)
            }
        }
        let ok_targets = if ($failed_dests | is-empty) {
            $resolved.targets
        } else {
            $resolved.targets | where { |t|
                ((normalize-case ($t.dest? | default "")) not-in $failed_dests) and ($"($t.module? | default '')\u{1f}($t.key? | default '')" not-in $failed_keys)
            }
        }

        # on_change hooks of links (RFC-015): last step; a failing hook only warns
        let hooks = (run-link-hooks $ygg_home $ok_targets $ok_ops --force=$force --sandbox=$effective_sandbox --modules=$plan_mods)
        let setup_ms = (elapsed-ms $t_setup)

        # 6. Declarative services management (RFC-037 / RFC-043)
        let t_svc = (date now)
        record-journal-step $ygg_home "services" "IN_PROGRESS"
        let svc_res = (run-service-actions $ygg_home $plan $ok_ops --force=$force --sandbox=$effective_sandbox)
        let svc_failed = ($svc_res | where status == "failed")
        if ($svc_failed | is-not-empty) {
            record-journal-step $ygg_home "services" "FAILED"
        } else {
            record-journal-step $ygg_home "services" "COMMITTED"
        }
        let services_ms = (elapsed-ms $t_svc)

        # 6b. Module containers (RFC-059)
        let t_ctr = (date now)
        record-journal-step $ygg_home "containers" "IN_PROGRESS"
        let ctr_strict = (($containers_enable | is-not-empty) or ($containers_disable | is-not-empty))
        let ctr_res = (run-container-step $ygg_home $plan --force-up $containers_enable --strict=$ctr_strict --sandbox=$effective_sandbox)
        let ctr_failed = ($ctr_res.results | where status == "failed")
        if $ctr_res.status == "failed" {
            record-journal-step $ygg_home "containers" "FAILED"
        } else {
            record-journal-step $ygg_home "containers" "COMMITTED"
        }
        let containers_ms = (elapsed-ms $t_ctr)

        print-link-failures $link_res.failed

        let errors = (format-apply-failures $prune_res.failed $pkg_res.failed $link_res.failed $svc_failed $ctr_failed)
        if ($errors | is-not-empty) {
            error make { msg: ($errors | str join "; ") }
        }

        # 7. Finalize (RFC-043)
        let t_fin = (date now)
        progress-step "finalize" "finalizing state"
        record-journal-step $ygg_home "finalize" "IN_PROGRESS"
        # Rotate old backups and garbage collect orphaned hashes (RFC-028)
        let host_cfg = (try { load-host-config $ygg_home } catch { {} })
        let max_count = ($host_cfg | get -o ygg.backups.max_count | default 20)
        let max_age_days = ($host_cfg | get -o ygg.backups.max_age_days | default 30)
        rotate-backups $ygg_home --max-count=$max_count --max-age-days=$max_age_days | ignore

        let active_keys = (collect-active-hash-keys $plan)
        let active_modules = ($plan.modules? | default [] | each { |m| $m.name })
        gc-state-hashes $ygg_home $active_keys $active_modules | ignore

        # Generate or update ygg.lock (RFC-032)
        generate-ygg-lock $ygg_home $plan | ignore
        record-journal-step $ygg_home "finalize" "COMMITTED"

        # Commit WAL transaction on clean completion (RFC-043)
        commit-journal-transaction $ygg_home
        let finalize_ms = (elapsed-ms $t_fin)

        progress-clear-line
        let all_warnings = ((hook-warnings $hooks) | append ($pkg_res.warnings? | default []))
        let summary = (format-apply-summary $mod_count $all_warnings --added-module=$added_module)
        print $summary.stdout
        if ($summary.stderr != "") {
            print -e $summary.stderr
        }
        print-backup-summary $ygg_home $run_backup_id
        if $timing_enabled {
            print-timing-report [
                { phase: "plan", ms: $plan_ms }
                { phase: "preflight", ms: $preflight_ms }
                { phase: "packages", ms: $packages_ms }
                { phase: "links", ms: $links_ms }
                { phase: "env", ms: $env_ms }
                { phase: "setup", ms: $setup_ms }
                { phase: "services", ms: $services_ms }
                { phase: "containers", ms: $containers_ms }
                { phase: "finalize", ms: $finalize_ms }
            ] (elapsed-ms $t_total)
        }
    } catch { |e|
        progress-clear-line
        fail-journal-transaction $ygg_home ($e.msg? | default ($e | to text))
        print-backup-summary $ygg_home $run_backup_id
        error make $e
    }
    }
    }
}
