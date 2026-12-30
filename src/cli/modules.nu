# src/cli/modules.nu
# CLI handlers for module lifecycle commands: init, add, remove, update, pin, unpin, versions, rollback

use ../state.nu [get-ygg-home, assert-sandbox-home, ensure-ygg-dirs, acquire-host-lock, release-host-lock, new-backup-id]
use ../manifest.nu [load-host-config, resolve-effective-plan]
use ../link.nu [format-preflight-errors, probe-locked-targets]
use ../change_plan.nu [build-change-plan, preflight-change-plan]
use ../git.nu [add-module, discard-staged-module, register-staged-module, remove-module, capture-lock-snapshot-data, update-modules, save-lock-snapshot, pin-module, unpin-module, list-module-versions, rollback-modules]
use ../apply.nu [assert-pkg-flags, apply-plan, print-backup-summary]
use ../container.nu [ask-containers]
use ../init.nu [init-module]
use ../progress.nu [progress-step, progress-clear-line]

export def cmd-init [
    cwd: string,
    name: string = "",
    --os: string = "linux",
    --in-modules,
    --git,
    --register,
    --templates,
    --ai-skills,
    --dry-run,
    --no-lock
]: nothing -> nothing {
    if ($in_modules or $register) {
        assert-sandbox-home ""
    }
    let ygg_home = (get-ygg-home)
    init-module $ygg_home $cwd $name --os $os --in-modules=$in_modules --git=$git --register=$register --templates=$templates --ai-skills=$ai_skills --dry-run=$dry_run --no-lock=$no_lock | ignore
}

export def cmd-add [
    source: string,
    --scope: string = "",
    --dry-run,
    --force,
    --skip-packages,
    --pkg: string = "",
    --pkg-timeout: int = -1,
    --refresh-packages,
    --containers,
    --no-containers,
    --sandbox: string = "",
    --no-lock
]: nothing -> nothing {
    assert-pkg-flags $pkg $skip_packages
    if $containers and $no_containers {
        error make { msg: "--containers and --no-containers are mutually exclusive" }
    }
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox

    let ygg_home = (get-ygg-home)
    if not $dry_run {
        ensure-ygg-dirs $ygg_home
    }

    let lock_file = (acquire-host-lock $ygg_home "add" --no-lock=($no_lock or $dry_run))
    try {
        # Parse inline scope suffix, e.g. "repo@s1,s2"
        let parts = ($source | split row "@")
        let clean_source = ($parts | first)
        let inline_scopes = if ($parts | length) > 1 {
            ($parts | skip 1 | str join "@" | split row "," | each { |s| $s | str trim } | where { |s| $s != "" })
        } else {
            []
        }

        let flag_scopes = if ($scope != "") {
            ($scope | split row "," | each { |s| $s | str trim } | where { |s| $s != "" })
        } else {
            []
        }

        let all_scopes = ($inline_scopes | append $flag_scopes | uniq)

        # RFC-012: stage first (no change to modules/ or host.toml), check the plan with the module
        # as a virtual entry, and register only after pre-flight passed (RFC-020).
        if not $dry_run { progress-step "ygg" $"adding ($clean_source)" }
        let prep0 = (add-module $ygg_home $clean_source --scopes $all_scopes --dry-run --read-only=$dry_run --force=$force)
        let extra0 = [{ name: $prep0.name, path: $prep0.path, scopes: $all_scopes }]

        # RFC-059: stacks are looked up through the effective plan (active scopes are honored)
        let stacks = try {
            (resolve-effective-plan $ygg_home --extra-modules $extra0).containers? | default [] | where module == $prep0.name
        } catch { |e|
            discard-staged-module $prep0
            error make { msg: $e.msg }
        }
        let has_stacks = ($stacks | is-not-empty)
        let existing_ctr = (try {
            let m = ((load-host-config $ygg_home).modules? | default [] | where name == $prep0.name)
            if ($m | is-empty) { null } else { $m.0.containers? }
        } catch { null })
        let ctr_value = if not $has_stacks {
            false
        } else if $containers {
            true
        } else if $no_containers {
            false
        } else if $existing_ctr != null {
            $existing_ctr
        } else if $dry_run {
            false
        } else {
            ask-containers $prep0.name ($stacks | get rel)
        }
        let prep = if $has_stacks { $prep0 | insert containers $ctr_value } else { $prep0 }
        let extra = if $has_stacks { [($extra0.0 | insert containers $ctr_value)] } else { $extra0 }

        if $dry_run {
            try {
                apply-plan --dry-run --force=$force --skip-packages=$skip_packages --pkg=$pkg --pkg-timeout=$pkg_timeout --refresh-packages=$refresh_packages --sandbox=$effective_sandbox --extra-modules $extra
            } catch { |e|
                discard-staged-module $prep
                error make { msg: $e.msg }
            }
            discard-staged-module $prep
            release-host-lock $lock_file
            return
        }

        # Pre-validate against staged clone before registration because register-staged-module moves
        # `.state/tmp/clone-XXXX` to `modules/<name>` and may check out a pinned ref/rev.
        try {
            let plan = (resolve-effective-plan $ygg_home --extra-modules $extra)
            let change = (build-change-plan $ygg_home $plan --force=$force --sandbox=$effective_sandbox)
            # host.toml variables of the new module can only be set once it is registered
            let problems = (preflight-change-plan $ygg_home $plan $change --force=$force --quiet --sandbox=$effective_sandbox
                | where { |p| not (($p.reason == "missing_required_var") and ($p.module == $prep.name)) })
            if ($problems | is-not-empty) {
                error make { msg: (format-preflight-errors $problems) }
            }
            let locked = (probe-locked-targets ($change.ops | append $change.private_ops))
            if ($locked | is-not-empty) {
                error make { msg: (format-preflight-errors $locked) }
            }
        } catch { |e|
            discard-staged-module $prep
            error make { msg: $e.msg }
        }

        let run_backup_id = (new-backup-id)
        with-env { YGG_BACKUP_ID: $run_backup_id } {
            let add_res = try {
                register-staged-module $ygg_home $prep --force=$force
            } catch { |e|
                print-backup-summary $ygg_home $run_backup_id
                error make $e
            }
            progress-clear-line
            print $"Added module ($add_res.name)"

            apply-plan --force=$force --skip-packages=$skip_packages --pkg=$pkg --pkg-timeout=$pkg_timeout --refresh-packages=$refresh_packages --sandbox=$effective_sandbox --added-module=$add_res.name
        }
        release-host-lock $lock_file
    } catch { |e|
        progress-clear-line
        release-host-lock $lock_file
        error make $e
    }
}

export def cmd-remove [
    name: string,
    --sandbox: string = "",
    --no-lock
]: nothing -> nothing {
    assert-sandbox-home (if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") })
    let ygg_home = (get-ygg-home)
    ensure-ygg-dirs $ygg_home
    let lock_file = (acquire-host-lock $ygg_home "remove" --no-lock=$no_lock)
    let run_backup_id = (new-backup-id)
    try {
        progress-step "ygg" $"removing ($name)"
        with-env { YGG_BACKUP_ID: $run_backup_id } {
            remove-module $ygg_home $name --sandbox $sandbox
        }
        progress-clear-line
        print $"Removed module ($name)"
        print-backup-summary $ygg_home $run_backup_id
        release-host-lock $lock_file
    } catch { |e|
        progress-clear-line
        print-backup-summary $ygg_home $run_backup_id
        release-host-lock $lock_file
        error make $e
    }
}

export def cmd-update [
    --no-lock
]: nothing -> nothing {
    let ygg_home = (get-ygg-home)
    ensure-ygg-dirs $ygg_home

    let lock_file = (acquire-host-lock $ygg_home "update" --no-lock=$no_lock)
    try {
        let pre_update_lock = (capture-lock-snapshot-data $ygg_home)
        progress-step "git" "updating modules"
        let results = (update-modules $ygg_home)
        let any_updated = ($results | any { |r| ($r.updated? | default false) })
        if $any_updated {
            let max_count = (try { (load-host-config $ygg_home) | get -o ygg.backups.max_count | default 20 } catch { 20 })
            save-lock-snapshot $ygg_home $pre_update_lock --max-count $max_count | ignore
        }
        let failed = ($results | where { |r| $r.status in ["conflict", "error"] })
        if ($failed | is-not-empty) {
            let names = ($failed | get name | str join ", ")
            print -e $"Update failed in: ($names). Skipping apply."
            print ($results | select name status message? | table)
            release-host-lock $lock_file
            exit 1
        }

        apply-plan
        release-host-lock $lock_file
    } catch { |e|
        progress-clear-line
        release-host-lock $lock_file
        error make $e
    }
}

export def cmd-pin [
    module: string,
    target: string,
    --dry-run,
    --sandbox: string = "",
    --no-lock
]: nothing -> nothing {
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox
    let ygg_home = (get-ygg-home)
    if $dry_run {
        let clean = ($target | str trim)
        if ($clean == "") or ($clean | str starts-with "-") {
            error make { msg: $"Invalid ref '($clean)': must be non-empty and must not start with '-'" }
        }
        let mod_entry = (load-host-config $ygg_home | get -o modules | default [] | where name == $module | get -o 0)
        if ($mod_entry == null) {
            error make { msg: $"Module '($module)' is not registered in host.toml" }
        }
        print $"Would pin '($module)' to '($clean)' and run apply."
        return
    }
    ensure-ygg-dirs $ygg_home
    let lock_file = (acquire-host-lock $ygg_home "pin" --no-lock=$no_lock)
    try {
        progress-step "git" $"pinning ($module)"
        let r = (pin-module $ygg_home $module $target)
        let short_head = ($r.head | str substring 0..7)
        print $"Pinned '($r.name)' to ($r.kind) = '($r.value)' \(HEAD ($short_head)\)."
        apply-plan --sandbox=$effective_sandbox
        release-host-lock $lock_file
    } catch { |e|
        progress-clear-line
        release-host-lock $lock_file
        error make $e
    }
}

export def cmd-unpin [
    module: string,
    --dry-run,
    --sandbox: string = "",
    --no-lock
]: nothing -> nothing {
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox
    let ygg_home = (get-ygg-home)
    if $dry_run {
        let r = (unpin-module $ygg_home $module --dry-run)
        if ($r.cleared | is-empty) {
            print $"Module '($module)' is not pinned."
        } else {
            print $"Would clear ($r.cleared | str join ', ') on '($module)' and run apply."
        }
        return
    }
    ensure-ygg-dirs $ygg_home
    let lock_file = (acquire-host-lock $ygg_home "unpin" --no-lock=$no_lock)
    try {
        let r = (unpin-module $ygg_home $module)
        if ($r.warning != "") {
            print -e $"[ygg] Warning: ($r.warning)"
        }
        if ($r.cleared | is-empty) {
            print $"Module '($module)' is not pinned."
        } else {
            let br_note = if ($r.branch != "") { $" \(switched to '($r.branch)'\)" } else { "" }
            print $"Unpinned '($module)' \(cleared: ($r.cleared | str join ', ')\)($br_note)."
            apply-plan --sandbox=$effective_sandbox
        }
        release-host-lock $lock_file
    } catch { |e|
        progress-clear-line
        release-host-lock $lock_file
        error make $e
    }
}

export def cmd-versions [
    module: string,
    --json
]: nothing -> nothing {
    let ygg_home = (get-ygg-home)
    let res = (list-module-versions $ygg_home $module)
    if ($res.warning != "") {
        print -e $"[ygg] Warning: ($res.warning) \(showing local tags\)."
    }
    if $json {
        print ($res | to json --raw)
    } else if ($res.versions | is-empty) {
        print $"No tags found for module '($module)'."
    } else {
        print ($res.versions | select tag commit date current pinned | table)
    }
}

def print-rollback-report [r: record, --dry-run]: nothing -> nothing {
    for w in $r.warnings {
        print -e $"[ygg] Warning: ($w)"
    }
    if ($r.rolled_back | is-empty) {
        print $"Already at snapshot '($r.snapshot_id)'."
    } else {
        let heading = if $dry_run { "Would roll back" } else { "Rolled back" }
        print $"($heading) to snapshot '($r.snapshot_id)':"
        for op in $r.rolled_back {
            print $"  ($op.name): ($op.from | str substring 0..7) -> ($op.to | str substring 0..7)"
        }
    }
}

export def cmd-rollback [
    module: string = "",
    --dry-run,
    --sandbox: string = "",
    --no-lock
]: nothing -> nothing {
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox
    let ygg_home = (get-ygg-home)
    let rollback_note = "Note: rollback restores module files and links only; installed packages and setup.nu side effects are not reverted."

    if $dry_run {
        let r = (rollback-modules $ygg_home --module=$module --dry-run)
        print-rollback-report $r --dry-run
        print $rollback_note
        return
    }

    ensure-ygg-dirs $ygg_home
    let lock_file = (acquire-host-lock $ygg_home "rollback" --no-lock=$no_lock)
    try {
        progress-step "git" "rolling back modules"
        let r = (rollback-modules $ygg_home --module=$module)
        print-rollback-report $r
        if ($r.rolled_back | is-not-empty) {
            apply-plan --sandbox=$effective_sandbox
        }
        print $rollback_note
        release-host-lock $lock_file
    } catch { |e|
        progress-clear-line
        release-host-lock $lock_file
        error make $e
    }
}
