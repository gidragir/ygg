# src/apply.nu
# Yggdrasil configuration manager — apply pipeline orchestration (RFC-011/012/020/043/059)

use types.nu [ApplyPlanStatus, APPLY_STEPS]
use state.nu *
use manifest.nu *
use link.nu *
use sdk.nu *
use env.nu *
use pkg.nu *
use git.nu *
use container.nu *
use progress.nu *
use change_plan.nu [build-change-plan, preflight-change-plan, write-artifacts]
use private.nu [apply-private-files]
use step_work.nu [compute-step-work, hook-rows, lock-current]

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

# Public artifacts and private targets that could not be written; the messages never carry file content
def print-file-failures [failed: list]: nothing -> nothing {
    for f in $failed {
        print -e $"[ygg] Error: failed to write '($f.dest)' \(($f.module)\): ($f.stderr)"
    }
}

# Host edits that apply keeps (design 5.2); apply-private-files does not report them itself
def warn-kept-targets [ops: list<any>]: nothing -> nothing {
    for o in ($ops | where op == "CONFLICT") {
        print -e $"[ygg] Warning: '($o.dest)' was modified on the host; keeping it \(module '($o.module)', key '($o.key)'\). Move the change into the module, or run 'ygg apply --force' to replace it \(the host version is backed up\)."
    }
}

export def format-apply-failures [prune_failed: list, pkg_failed: list, link_failed: list, svc_failed: list = [], ctr_failed: list = [], private_failed: list = []]: nothing -> list<string> {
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
    if ($private_failed | is-not-empty) {
        $errors = ($errors | append $"($private_failed | length) file\(s\) failed: ($private_failed | get dest | str join ', ')")
    }
    $errors
}

def plan-error-status [msg: string]: nothing -> ApplyPlanStatus {
    { exit_code: 3, changes: 0, unchanged: 0, error: $msg }
}

def elapsed-ms [start: datetime]: nothing -> int {
    (((date now) - $start) / 1ms | math round | into int)
}

def print-timing-report [phases: list<record<phase: string, ms: int>>, total_ms: int, setups: list<any> = []]: nothing -> nothing {
    let parts = ($phases | each { |p| $"($p.phase)=($p.ms)ms" } | str join " ")
    print -e $"[timing] ($parts) total=($total_ms)ms"
    for s in $setups {
        print -e $"[timing] setup: ($s.module)=($s.ms)ms"
    }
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
    --timing,
    --refresh-secrets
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
    let has_managed = (["links", "copies", "templates", "secret_files"]
        | any { |kind| $state | get -o $kind | default {} | columns | is-not-empty })
    if ($plan_mods | is-empty) and $has_managed and (not $force) {
        let msg = "Plan contains 0 modules but active links or files exist. Refusing to prune all of them without --force."
        if $return_status {
            return (plan-error-status $msg)
        }
        error make { msg: $msg }
    }

    # 0. Pre-flight barrier (RFC-020): before package managers and before any link change.
    # One change plan for links, copies, templates and private files; the steps reuse it, so planning
    # and hashing run once (ADR-04). Assumes package installation does not mutate existing targets.
    let t_preflight = (date now)
    let build_change = { || build-change-plan $ygg_home $plan --state $state --force=$force --refresh-secrets=$refresh_secrets --sandbox=$effective_sandbox }
    let initial = (do $build_change)
    if not $dry_run { progress-step "preflight" "checking plan" }
    let problems = (preflight-change-plan $ygg_home $plan $initial --force=$force --sandbox=$effective_sandbox)
    # `ygg add`: variables of a new module can be set in [[modules]].vars only once it is registered,
    # so their absence alone must not fail the command and leave the module half added
    let new_modules = if $added_module != "" { [$added_module] } else if $dry_run { $extra_modules | get -o name | default [] } else { [] }
    let vars_pending = ($problems | is-not-empty) and ($problems | all { |p| ($p.reason == "missing_required_var") and ($p.module in $new_modules) })
    if $vars_pending {
        progress-clear-line
        for module in ($problems | get module | uniq) {
            let names = ($problems | where module == $module | get key | uniq | str join ", ")
            print -e $"[ygg] Warning: module '($module)' needs variable\(s\) ($names): set them in [[modules]].vars of host.toml, then run 'ygg apply' \('ygg remove ($module)' rolls back\). Nothing is deployed until then."
        }
        if not $dry_run {
            return
        }
    }
    if ($problems | is-not-empty) and (not $vars_pending) {
        let msg = (format-preflight-errors $problems)
        if $return_status {
            return (plan-error-status $msg)
        }
        error make { msg: $msg }
    }
    let change = if not $dry_run {
        let probe_ops = ($initial.ops | append $initial.private_ops)
        let had_orphan_probes = ($probe_ops | any { |o|
            let clean = (($o.dest? | default "") | str replace --regex '(?<=[^:/\\])[/\\]+$' '')
            ($clean != "") and (not ($clean | str contains "*")) and (not ($clean | str contains "?")) and (($clean + ".ygg-probe" | path type) != null)
        })
        let locked = (probe-locked-targets $probe_ops)
        if ($locked | is-not-empty) {
            error make { msg: (format-preflight-errors $locked) }
        }
        if $had_orphan_probes {
            # the probe restored files: everything planned before it is stale
            let rebuilt = (do $build_change)
            let again = (preflight-change-plan $ygg_home $plan $rebuilt --force=$force --quiet --sandbox=$effective_sandbox)
            if ($again | is-not-empty) {
                error make { msg: (format-preflight-errors $again) }
            }
            $rebuilt
        } else {
            $initial
        }
    } else {
        $initial
    }
    let resolved = $change.resolved
    let ops = $change.ops
    let private_ops = $change.private_ops
    let planned_ops = ($ops | append $private_ops)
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
        for o in $planned_ops {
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
        # materialized external secrets would be re-read; providers are not called here
        mut env_refresh = 0
        if ($refresh_secrets or $force) and (environment-status $ygg_home $plan --sandbox=$effective_sandbox).external {
            print ("  " + ("REFRESH" | fill --alignment left --width 15) + " " + ($ygg_home | path join ".state" "env") + "  (materialized secrets)")
            $env_refresh = 1
        }
        let env_ms = (elapsed-ms $t_env)

        let t_setup = (date now)
        mut setup_count = 0
        for mod_entry in $plan_mods {
            let mod_dir = ($mod_entry.dir? | default ($ygg_home | path join "modules" ($mod_entry.name? | default "")))
            let has_setup = ($mod_dir | path join "setup.nu" | path exists)
            let is_safe = ($mod_entry.manifest?.setup?.dry_run_safe?
                | default ($mod_entry.setup?.dry_run_safe?
                | default ($mod_entry.dry_run_safe? | default false)))
            # a script whose [setup] watch is up to date does not run (design 5.4)
            let watch = (setup-watch-status $ygg_home $mod_entry)
            let will_run = $has_setup and ($force or not ($watch.watched and $watch.current))
            if $will_run {
                $setup_count = $setup_count + 1
            }
            if $will_run and $is_safe {
                print ("  " + ("SETUP" | fill --alignment left --width 15) + " " + ($mod_entry.name? | default "") + "  (YGG_DRY_RUN=true)")
            }
            run-module-setup $ygg_home $mod_entry --dry-run --force=$force --sandbox=$effective_sandbox
        }
        let hooks = (run-link-hooks $ygg_home (hook-rows $resolved) $planned_ops --dry-run --force=$force --sandbox=$effective_sandbox --modules=$plan_mods)
        for h in $hooks {
            print ("  " + ("HOOK" | fill --alignment left --width 15) + " " + $h.cmd + "  (" + $h.module + ": " + ($h.keys | str join ", ") + ")")
        }
        let setup_ms = (elapsed-ms $t_setup)

        let t_svc = (date now)
        let svc_res = (run-service-actions $ygg_home $plan $planned_ops --dry-run --force=$force --sandbox=$effective_sandbox)
        let services_ms = (elapsed-ms $t_svc)

        let t_ctr = (date now)
        let ctr_res = (run-container-step $ygg_home $plan --dry-run --force-up $containers_enable --sandbox=$effective_sandbox)
        for r in $ctr_res.results {
            let tail = $"  \(($r.module): ($r.reason)\)"
            print ("  " + ("CONTAINER" | fill --alignment left --width 15) + " " + $r.action + " " + $r.project + $tail)
        }
        let containers_ms = (elapsed-ms $t_ctr)

        let t_fin = (date now)
        let changes = (($planned_ops | where op != "OK" | length) + ($pkg_res.executed | length) + ($pruned_cmds | length) + $env_refresh + $setup_count + ($hooks | length) + ($svc_res | length) + ($ctr_res.results | length))
        let unchanged = ($planned_ops | where op == "OK" | length)
        print $"Plan: ($changes) change\(s\), ($unchanged) unchanged across ($mod_count) module\(s\). No changes made."
        let finalize_ms = (elapsed-ms $t_fin)
        if $timing_enabled {
            print-timing-report [
                { phase: "plan", ms: $plan_ms }
                { phase: "preflight", ms: $preflight_ms }
                { phase: "packages", ms: $packages_ms }
                { phase: "templates", ms: 0 }
                { phase: "links", ms: $links_ms }
                { phase: "env", ms: $env_ms }
                { phase: "secret_files", ms: 0 }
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

    # Which steps have work (design 5.3): nothing to do leaves the host and $YGG_HOME untouched
    let work = (compute-step-work $ygg_home $plan $change $state {
        force: $force,
        refresh_secrets: $refresh_secrets,
        refresh_packages: $effective_refresh_packages,
        skip_packages: $skip_packages,
        prune_packages: $prune_packages,
        pkg: $pkg,
        sandbox: $effective_sandbox,
        containers_enable: $containers_enable,
        containers_disable: $containers_disable,
        pending_journal: ($pending_journal.state != "none"),
        state_outdated: ((inspect-state-file $ygg_home).status == "outdated")
    })
    let idle_steps = ($APPLY_STEPS | where { |step| not ($work | get $step) })

    if ($idle_steps | length) == ($APPLY_STEPS | length) {
        report-collisions $resolved
        warn-kept-targets $planned_ops
        for o in ($ops | where detail == "dir_copy preserved") {
            print -e $"[ygg] Warning: '($o.dest)' is a directory copy \(dir_copy\) and is not synchronized automatically."
        }
        # dry run of the compiler: only the missing-secrets audit
        compile-environment $ygg_home $plan --dry-run --sandbox=$effective_sandbox | ignore
        progress-clear-line
        let summary = (format-apply-summary $mod_count [] --added-module=$added_module)
        print (($summary.stdout | str trim --right --char ".") + " (no changes).")
        if $timing_enabled {
            print-timing-report (["plan", "preflight", "packages", "templates", "links", "env", "secret_files", "setup", "services", "containers", "finalize"]
                | each { |phase| { phase: $phase, ms: (if $phase == "plan" { $plan_ms } else if $phase == "preflight" { $preflight_ms } else { 0 }) } }) (elapsed-ms $t_total)
        }
        return
    }

    let run_backup_id = if (($env.YGG_BACKUP_ID? | default "") != "") {
        $env.YGG_BACKUP_ID
    } else {
        new-backup-id
    }

    with-env { YGG_BACKUP_ID: $run_backup_id } {
        # Begin WAL transaction (RFC-043); steps without work are recorded as COMMITTED right away
        begin-journal-transaction $ygg_home $plan --idle-steps $idle_steps

        try {
        # An old state.json is rewritten in the current schema; state.json.bak already holds the original
        migrate-state-file $ygg_home | ignore

        # 1. Prune unused packages if requested (RFC-030 / RFC-043)
        let t_pkg = (date now)
        mut prune_res = { executed: [], failed: [], skipped: [] }
        if $work.prune_packages {
            record-journal-step $ygg_home "prune_packages" "IN_PROGRESS"
            if $prune_packages {
                $prune_res = (prune-unused-packages $ygg_home $plan --force-system-prune=$force_system_prune --pkg=$pkg --sandbox=$effective_sandbox)
            }
            record-journal-step $ygg_home "prune_packages" (if ($prune_res.failed | is-not-empty) { "FAILED" } else { "COMMITTED" })
        }

        # 2. Install packages
        mut pkg_res = { executed: [], skipped: [], failed: [], warnings: [], unrecorded: false }
        if $work.packages {
            record-journal-step $ygg_home "packages" "IN_PROGRESS"
            $pkg_res = (install-packages $ygg_home $plan --skip-packages=$skip_packages --pkg=$pkg --pkg-timeout=$pkg_timeout --refresh-packages=$effective_refresh_packages --sandbox=$effective_sandbox)
            record-journal-step $ygg_home "packages" (if ($pkg_res.failed | is-not-empty) { "FAILED" } else { "COMMITTED" })
        }
        let packages_ms = (elapsed-ms $t_pkg)

        # 3. Render public templates into .state/rendered/
        let t_tpl = (date now)
        mut artifact_failed = []
        if $work.templates {
            record-journal-step $ygg_home "templates" "IN_PROGRESS"
            progress-step "templates" "rendering"
            $artifact_failed = (write-artifacts $ygg_home $change.artifacts | get failed)
            record-journal-step $ygg_home "templates" (if ($artifact_failed | is-not-empty) { "FAILED" } else { "COMMITTED" })
        }
        let templates_ms = (elapsed-ms $t_tpl)

        # 4. Deploy links and file copies (PRUNE first; per-link failures are collected)
        let t_links = (date now)
        mut link_res = { applied: [], pruned: [], copies: [], failed: [] }
        if $work.links {
            record-journal-step $ygg_home "links" "IN_PROGRESS"
            progress-step "links" "applying symlinks and copies"
            $link_res = (apply-links $ygg_home $plan --force=$force --sandbox=$effective_sandbox --resolved $resolved --ops $ops --skip-preflight)
            record-journal-step $ygg_home "links" (if ($link_res.failed | is-not-empty) { "FAILED" } else { "COMMITTED" })
        } else {
            report-collisions $resolved
            warn-kept-targets $ops
        }
        let links_ms = (elapsed-ms $t_links)
        let link_failed = $link_res.failed
        let early_private_failed = $artifact_failed

        # 5. Compile shell environments and aliases
        let t_env = (date now)
        if $work.env {
            record-journal-step $ygg_home "env" "IN_PROGRESS"
            let env_res = (try {
                compile-environment $ygg_home $plan --force=$force --refresh-secrets=$refresh_secrets --sandbox=$effective_sandbox | ignore
                { failed: false, msg: "" }
            } catch { |e| { failed: true, msg: ($e.msg? | default ($e | to text)) } })
            if $env_res.failed {
                record-journal-step $ygg_home "env" "FAILED"
                print-link-failures $link_failed
                print-file-failures $early_private_failed
                let prior = (format-apply-failures $prune_res.failed $pkg_res.failed $link_failed [] [] $early_private_failed)
                let err_msg = if $env_res.msg != "" { $env_res.msg } else { "environment compilation failed" }
                error make { msg: ([$err_msg] | append $prior | str join "; ") }
            }
            record-journal-step $ygg_home "env" "COMMITTED"
        } else {
            compile-environment $ygg_home $plan --dry-run --sandbox=$effective_sandbox | ignore
        }
        let env_ms = (elapsed-ms $t_env)

        # 6. Private templates and encrypted files (#85): a failed target does not stop the others
        let t_secret = (date now)
        mut private_res = { ops: $private_ops, pruned: [], failed: [] }
        if $work.secret_files {
            record-journal-step $ygg_home "secret_files" "IN_PROGRESS"
            progress-step "secret_files" "writing private files"
            $private_res = (apply-private-files $ygg_home $resolved.private_targets $private_ops $plan.secrets_config)
            record-journal-step $ygg_home "secret_files" (if ($private_res.failed | is-not-empty) { "FAILED" } else { "COMMITTED" })
        }
        let secret_files_ms = (elapsed-ms $t_secret)
        warn-kept-targets $private_res.ops
        let private_failed = ($early_private_failed | append $private_res.failed)

        # 7. Run module procedural setup scripts
        let t_setup = (date now)
        mut setup_times = []
        if $work.setup {
            record-journal-step $ygg_home "setup" "IN_PROGRESS"
            # after a failed step the scripts ran against an incomplete host: no watch mark for them
            let incomplete = ([$prune_res.failed, $pkg_res.failed, $link_failed, $private_failed] | any { is-not-empty })
            let setup_res = (try {
                mut times = []
                for mod_entry in $plan_mods {
                    let t_mod = (date now)
                    run-module-setup $ygg_home $mod_entry --force=$force --sandbox=$effective_sandbox --no-watch-mark=$incomplete
                    let mod_dir = ($mod_entry.dir? | default ($ygg_home | path join "modules" ($mod_entry.name? | default "")))
                    if ($mod_dir | path join "setup.nu" | path exists) {
                        $times = ($times | append { module: ($mod_entry.name? | default ""), ms: (elapsed-ms $t_mod) })
                    }
                }
                { failed: false, msg: "", times: $times }
            } catch { |e| { failed: true, msg: ($e.msg? | default ($e | to text)), times: [] } })
            if $setup_res.failed {
                record-journal-step $ygg_home "setup" "FAILED"
                print-link-failures $link_failed
                print-file-failures $private_failed
                let prior = (format-apply-failures $prune_res.failed $pkg_res.failed $link_failed [] [] $private_failed)
                let err_msg = if $setup_res.msg != "" { $setup_res.msg } else { "module setup failed" }
                error make { msg: ([$err_msg] | append $prior | str join "; ") }
            }
            $setup_times = $setup_res.times
            record-journal-step $ygg_home "setup" "COMMITTED"
        }

        # Filter out failed targets and their (module, key) groups before hooks/services (ADR-01, #54)
        let all_ops = ($ops | append $private_res.ops)
        let rows = (hook-rows $resolved)
        # an artifact that was not written fails every target rendered from it
        let failed_artifacts = ($early_private_failed | get -o src | default [])
        let failed_dests = ($link_failed | get -o dest | default []
            | append ($private_res.failed | get -o dest | default [])
            | append ($rows | where { |r| $r.src in $failed_artifacts } | get -o dest | default [])
            | each { |d| normalize-case $d })
        let failed_keys = ($all_ops | append $rows
            | where { |o| ((normalize-case ($o.dest? | default "")) in $failed_dests) and (($o.key? | default "") != "") }
            | each { |o| $"($o.module? | default '')\u{1f}($o.key)" }
            | uniq)
        let succeeded = { |o|
            ((normalize-case ($o.dest? | default "")) not-in $failed_dests) and ($"($o.module? | default '')\u{1f}($o.key? | default '')" not-in $failed_keys)
        }
        let ok_ops = if ($failed_dests | is-empty) { $all_ops } else { $all_ops | where { |o| do $succeeded $o } }
        let ok_rows = if ($failed_dests | is-empty) { $rows } else { $rows | where { |r| do $succeeded $r } }

        # on_change hooks (RFC-015): a failing hook only warns
        mut hooks = []
        if $work.setup {
            $hooks = (run-link-hooks $ygg_home $ok_rows $ok_ops --force=$force --sandbox=$effective_sandbox --modules=$plan_mods)
        }
        let setup_ms = (elapsed-ms $t_setup)

        # 8. Declarative services management (RFC-037 / RFC-043)
        let t_svc = (date now)
        mut svc_failed = []
        if $work.services {
            record-journal-step $ygg_home "services" "IN_PROGRESS"
            $svc_failed = (run-service-actions $ygg_home $plan $ok_ops --force=$force --sandbox=$effective_sandbox | where status == "failed")
            record-journal-step $ygg_home "services" (if ($svc_failed | is-not-empty) { "FAILED" } else { "COMMITTED" })
        }
        let services_ms = (elapsed-ms $t_svc)

        # 8b. Module containers (RFC-059)
        let t_ctr = (date now)
        mut ctr_failed = []
        if $work.containers {
            record-journal-step $ygg_home "containers" "IN_PROGRESS"
            let ctr_strict = (($containers_enable | is-not-empty) or ($containers_disable | is-not-empty))
            let ctr_res = (run-container-step $ygg_home $plan --force-up $containers_enable --strict=$ctr_strict --sandbox=$effective_sandbox)
            $ctr_failed = ($ctr_res.results | where status == "failed")
            record-journal-step $ygg_home "containers" (if $ctr_res.status == "failed" { "FAILED" } else { "COMMITTED" })
        }
        let containers_ms = (elapsed-ms $t_ctr)

        print-link-failures $link_failed
        print-file-failures $private_failed

        let errors = (format-apply-failures $prune_res.failed $pkg_res.failed $link_failed $svc_failed $ctr_failed $private_failed)
        if ($errors | is-not-empty) {
            error make { msg: ($errors | str join "; ") }
        }

        # 9. Finalize (RFC-043)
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

        # Generate or update ygg.lock (RFC-032); git is spawned only when it is stale
        if not (lock-current $ygg_home $plan) {
            generate-ygg-lock $ygg_home $plan | ignore
        }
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
                { phase: "templates", ms: $templates_ms }
                { phase: "links", ms: $links_ms }
                { phase: "env", ms: $env_ms }
                { phase: "secret_files", ms: $secret_files_ms }
                { phase: "setup", ms: $setup_ms }
                { phase: "services", ms: $services_ms }
                { phase: "containers", ms: $containers_ms }
                { phase: "finalize", ms: $finalize_ms }
            ] (elapsed-ms $t_total) $setup_times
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
