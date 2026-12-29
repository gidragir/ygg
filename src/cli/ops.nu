# src/cli/ops.nu
# CLI handlers for operational commands: apply, upgrade, diff, save, clean, self-update

use ../state.nu [get-ygg-home, assert-sandbox-home, ensure-ygg-dirs, acquire-host-lock, release-host-lock, rotate-backups, collect-active-hash-keys, gc-state-hashes]
use ../manifest.nu [load-host-config, resolve-effective-plan, set-modules-containers]
use ../link.nu [format-preflight-errors, save-copied-files]
use ../apply.nu [apply-plan]
use ../container.nu [resolve-container-targets, apply-container-overrides, check-container-stacks, upgrade-containers]
use ../engine.nu [engine-check-update, engine-self-update]
use ../progress.nu [progress-step, progress-clear-line]

export def cmd-apply [
    modules: list<string>,
    --dry-run,
    --force,
    --all,
    --skip-packages,
    --pkg: string = "",
    --pkg-timeout: int = -1,
    --refresh-packages,
    --sandbox: string = "",
    --no-lock,
    --locked,
    --prune-packages,
    --force-system-prune,
    --containers,
    --no-containers,
    --timing,
    --refresh-secrets
]: nothing -> nothing {
    if $containers and $no_containers {
        error make { msg: "--containers and --no-containers are mutually exclusive" }
    }
    if ($modules | is-not-empty) and (not $containers) and (not $no_containers) {
        error make { msg: "module names require --containers or --no-containers" }
    }
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox

    let ygg_home = (get-ygg-home)
    if not $dry_run {
        ensure-ygg-dirs $ygg_home
    }

    let lock_file = (acquire-host-lock $ygg_home "apply" --no-lock=($no_lock or $dry_run))
    try {
        mut ctr_enable: list<string> = []
        mut ctr_disable: list<string> = []
        if $containers or $no_containers {
            let mode = if $containers { "enable" } else { "disable" }
            let base_plan = (resolve-effective-plan $ygg_home)
            let targets = (resolve-container-targets $base_plan $modules $mode)
            if $containers { $ctr_enable = $targets } else { $ctr_disable = $targets }
            if (not $dry_run) and ($targets | is-not-empty) {
                # validate before touching host.toml
                let checked = (apply-container-overrides $base_plan $ctr_enable $ctr_disable)
                let issues = (check-container-stacks $checked)
                if ($issues | is-not-empty) {
                    error make { msg: (format-preflight-errors $issues) }
                }
                set-modules-containers $ygg_home $targets $containers
            }
        }
        apply-plan --dry-run=$dry_run --force=$force --all=$all --skip-packages=$skip_packages --pkg=$pkg --pkg-timeout=$pkg_timeout --refresh-packages=$refresh_packages --sandbox=$sandbox --locked=$locked --prune-packages=$prune_packages --force-system-prune=$force_system_prune --containers-enable=$ctr_enable --containers-disable=$ctr_disable --timing=$timing --refresh-secrets=$refresh_secrets
        release-host-lock $lock_file
    } catch { |e|
        release-host-lock $lock_file
        error make $e
    }
}

export def cmd-upgrade [
    modules: list<string>,
    --containers,
    --dry-run,
    --no-lock,
    --sandbox: string = ""
]: nothing -> nothing {
    if not $containers {
        error make { msg: "upgrade requires a target: --containers" }
    }
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox
    let ygg_home = (get-ygg-home)
    if $dry_run {
        upgrade-containers $ygg_home (resolve-effective-plan $ygg_home) $modules --dry-run --sandbox $sandbox | ignore
        return
    }
    ensure-ygg-dirs $ygg_home
    let lock_file = (acquire-host-lock $ygg_home "upgrade" --no-lock=$no_lock)
    let results = (try {
        progress-step "containers" "upgrading stacks"
        let r = (upgrade-containers $ygg_home (resolve-effective-plan $ygg_home) $modules --sandbox $sandbox)
        release-host-lock $lock_file
        $r
    } catch { |e|
        progress-clear-line
        release-host-lock $lock_file
        error make $e
    })
    for r in $results {
        if $r.status == "ok" {
            print $"Upgraded containers: ($r.module)/($r.project)"
        } else {
            print -e $"[ygg] Container upgrade of '($r.project)' \(($r.module)\): ($r.status) ($r.stderr)"
        }
    }
    if ($results | where status != "ok" | is-not-empty) {
        exit 1
    }
}

export def cmd-diff [
    modules: list<string>,
    --force,
    --all,
    --skip-packages,
    --pkg: string = "",
    --refresh-packages,
    --sandbox: string = "",
    --locked,
    --prune-packages,
    --force-system-prune,
    --containers,
    --no-containers
]: nothing -> int {
    if $containers and $no_containers {
        error make { msg: "--containers and --no-containers are mutually exclusive" }
    }
    if ($modules | is-not-empty) and (not $containers) and (not $no_containers) {
        error make { msg: "module names require --containers or --no-containers" }
    }
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox
    let ygg_home = (get-ygg-home)
    mut ctr_enable: list<string> = []
    mut ctr_disable: list<string> = []
    if $containers or $no_containers {
        let mode = if $containers { "enable" } else { "disable" }
        let base_res = (try {
            { ok: true, plan: (resolve-effective-plan $ygg_home), err: "" }
        } catch { |e|
            { ok: false, plan: null, err: ($e.msg? | default ($e | to text)) }
        })
        if not $base_res.ok {
            print -e $"Error: ($base_res.err)"
            return 3
        }
        let targets = (resolve-container-targets $base_res.plan $modules $mode)
        if $containers { $ctr_enable = $targets } else { $ctr_disable = $targets }
    }
    let res = (apply-plan --dry-run --force=$force --all=$all --skip-packages=$skip_packages --pkg=$pkg --refresh-packages=$refresh_packages --sandbox=$sandbox --locked=$locked --prune-packages=$prune_packages --force-system-prune=$force_system_prune --containers-enable=$ctr_enable --containers-disable=$ctr_disable --return-status)
    if ($res.error? | default "") != "" {
        print -e $"Error: ($res.error)"
    }
    $res.exit_code? | default 0
}

export def cmd-self-update [
    engine_dir: string,
    --channel: string = "stable",
    --check,
    --no-lock
]: nothing -> nothing {
    if $check {
        let r = (engine-check-update $engine_dir)
        if $r.latest == "" {
            print $"ygg ($r.current): no stable releases published yet"
        } else if $r.update_available {
            print $"ygg ($r.current): release ($r.latest) is available, run `ygg self-update`"
        } else {
            print $"ygg ($r.current): up to date"
        }
        return
    }

    let ygg_home = (get-ygg-home)
    let lock_file = (acquire-host-lock $ygg_home "self-update" --no-lock=$no_lock)
    try {
        let r = (engine-self-update $engine_dir --channel $channel)
        release-host-lock $lock_file
        if $r.status == "up_to_date" {
            print $"ygg ($r.to) is already at ($r.ref)"
        } else {
            print $"ygg updated: ($r.from) -> ($r.to) \(($r.ref)\)"
        }
    } catch { |e|
        progress-clear-line
        release-host-lock $lock_file
        error make $e
    }
}

export def cmd-save [
    --sandbox: string = "",
    --force,
    --no-lock
]: nothing -> list {
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox

    let ygg_home = (get-ygg-home)
    ensure-ygg-dirs $ygg_home

    let lock_file = (acquire-host-lock $ygg_home "save" --no-lock=$no_lock)
    try {
        let plan = (resolve-effective-plan $ygg_home)
        let saved = (save-copied-files $ygg_home $plan --sandbox=$effective_sandbox --force=$force)
        print $"Saved ($saved | length) file\(s\)."
        release-host-lock $lock_file
        $saved
    } catch { |e|
        release-host-lock $lock_file
        error make $e
    }
}

export def cmd-clean [
    --backups,
    --hashes,
    --dry-run,
    --no-lock
]: nothing -> nothing {
    let ygg_home = (get-ygg-home)
    if not $dry_run {
        ensure-ygg-dirs $ygg_home
    }

    let do_backups = $backups or (not $hashes)
    let do_hashes = $hashes or (not $backups)

    let lock_file = (acquire-host-lock $ygg_home "clean" --no-lock=($no_lock or $dry_run))
    try {
        let host_cfg = (try { load-host-config $ygg_home } catch { {} })
        let max_count = ($host_cfg | get -o ygg.backups.max_count | default 20)
        let max_age_days = ($host_cfg | get -o ygg.backups.max_age_days | default 30)

        if $do_backups {
            let removed = (rotate-backups $ygg_home --max-count=$max_count --max-age-days=$max_age_days --dry-run=$dry_run)
            if $dry_run {
                print $"Would remove ($removed | length) old backup\(s\)."
            } else {
                print $"Cleaned ($removed | length) old backup\(s\)."
            }
        }

        if $do_hashes {
            let plan = (resolve-effective-plan $ygg_home)
            let active_keys = (collect-active-hash-keys $plan)
            let active_modules = ($plan.modules? | default [] | each { |m| $m.name })
            let purged = (gc-state-hashes $ygg_home $active_keys $active_modules --dry-run=$dry_run)
            if $dry_run {
                print $"Would purge ($purged) orphan hash\(es\)."
            } else {
                print $"Purged ($purged) orphan hash\(es\)."
            }
        }

        release-host-lock $lock_file
    } catch { |e|
        release-host-lock $lock_file
        error make $e
    }
}
