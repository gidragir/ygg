# src/step_work.nu
# Yggdrasil configuration manager — which APPLY_STEPS have something to do (design 5.3)
#
# Read-only. Every answer comes from the function the step itself uses (dry run or cache status).

use types.nu [APPLY_STEPS]
use change_plan.nu [links-state-current]
use link/plan.nu [private-key]
use env.nu [environment-status]
use sdk.nu [setup-watch-status, run-link-hooks, run-service-actions]
use container.nu [run-container-step]
use pkg.nu [install-packages]
use git.nu [ygg-lock-current]

# Rows of every resource kind that run-link-hooks judges: links, rendered templates and private files
export def hook-rows [resolved: record]: nothing -> list<any> {
    $resolved.targets? | default []
    | append ($resolved.save_targets? | default [] | where { |s| ($s.origin? | default "") == "template" })
    | append ($resolved.private_targets? | default [])
    | each { |r| { module: $r.module, key: $r.key, on_change: ($r.on_change? | default ""), src: $r.src, dest: $r.dest } }
}

# An artifact to write, or one that no template refers to any more (apply-links removes it)
def templates-work [state: record, change: record]: nothing -> bool {
    if ($change.artifacts | any { |a| $a.action in ["write", "backup_write"] }) {
        return true
    }
    let used = ($change.resolved.targets | append $change.resolved.save_targets
        | where { |r| ($r.origin? | default "") == "template" }
        | get -o src
        | default [])
    # a record kept by a host edit (CONFLICT) keeps its artifact too
    let kept = ($change.ops | where op == "CONFLICT" | get -o dest | default [])
    $state.templates? | default {}
    | items { |dest, rec| $rec | upsert dest $dest }
    | any { |r|
        let artifact = ($r.artifact? | default "")
        (not ($r.private? | default false)) and ($artifact != "") and ($artifact not-in $used) and ($r.dest not-in $kept) and (($artifact | path type) != null)
    }
}

# apply-private-files also moves the record of an untouched file to its new module or key
def private-owner-changed [state: record, private_ops: list<any>]: nothing -> bool {
    let records = ($state.templates? | default {}
        | items { |dest, rec| $rec | upsert dest $dest }
        | where { |r| $r.private? | default false }
        | append ($state.secret_files? | default {} | items { |dest, rec| $rec | upsert dest $dest }))
    $private_ops
    | where { |o| $o.op in ["OK", "CONFLICT"] }
    | any { |o|
        let norm = (private-key $o.dest)
        $records | any { |r| ((private-key $r.dest) == $norm) and (($r.module? != $o.module) or ($r.key? != $o.key)) }
    }
}

# origin url as written in .git/config: "" without one, null when there is no such file to read
def configured-origin [mod_dir: string]: nothing -> any {
    let config = ($mod_dir | path join ".git" "config")
    if (($config | path type) != "file") {
        return null
    }
    mut section = ""
    for line in (open --raw $config | lines | each { str trim }) {
        if ($line | str starts-with "[") {
            $section = $line
        } else if ($section == '[remote "origin"]') and ($line =~ '^url\s*=') {
            return ($line | str replace --regex '^url\s*=\s*' '')
        }
    }
    ""
}

# ygg.lock also records where each module comes from (RFC-032), which ygg-lock-current does not compare.
# .git/config answers for free; git decides when the files are missing or disagree (url.insteadOf).
def lock-sources-current [ygg_home: string, plan: record]: nothing -> bool {
    let locked = (try {
        open --raw ($ygg_home | path join "ygg.lock") | str replace --all "\r\n" "\n" | from toml | get -o modules | default []
    } catch { [] })
    # the same credential stripping as in the lock
    let clean = { |url: string| $url | str replace --regex '^(https?://)[^/@]+@' '$1' }
    $locked | all { |entry|
        let module = ($plan.modules? | default [] | where name == $entry.name | get -o 0)
        let dir = ($module.dir? | default ($module.path? | default ($ygg_home | path join "modules" $entry.name)))
        let written = (configured-origin $dir)
        if ($written != null) and ((do $clean $written) == $entry.source) {
            true
        } else {
            let res = (^git -C $dir remote get-url origin | complete)
            let url = if $res.exit_code == 0 { do $clean ($res.stdout | str trim) } else { "" }
            $url == $entry.source
        }
    }
}

# Nothing for generate-ygg-lock to rewrite
export def lock-current [ygg_home: string, plan: record]: nothing -> bool {
    (ygg-lock-current $ygg_home $plan) and (lock-sources-current $ygg_home $plan)
}

# One bool per APPLY_STEPS key. `change` comes from build-change-plan. `opts`: { force, refresh_secrets,
# refresh_packages, skip_packages, prune_packages, pkg, sandbox, containers_enable, containers_disable,
# pending_journal, state_outdated }. Cheap checks first, packages (pacman -T) last.
export def compute-step-work [
    ygg_home: string,
    plan: record,
    change: record,
    state: record,
    opts: record
]: nothing -> record<prune_packages: bool, packages: bool, templates: bool, links: bool, env: bool, secret_files: bool, setup: bool, services: bool, containers: bool, finalize: bool> {
    if $opts.force or $opts.pending_journal or $opts.state_outdated {
        return ($APPLY_STEPS | reduce -f {} { |step, acc| $acc | insert $step true })
    }
    let sb = $opts.sandbox
    let all_ops = ($change.ops | append $change.private_ops)

    let templates = (templates-work $state $change)
    let links = ($templates
        or ($change.ops | any { |o| $o.op not-in ["OK", "CONFLICT"] })
        or not (links-state-current $state $change.resolved $change.ops))
    let environment = (environment-status $ygg_home $plan --sandbox $sb)
    let env_work = (not $environment.current) or ($opts.refresh_secrets and $environment.external)
    let secret_files = (($change.private_ops | any { |o| $o.op not-in ["OK", "CONFLICT"] })
        or (private-owner-changed $state $change.private_ops))
    let deploys = $templates or $links or $env_work or $secret_files

    # after a deployment the steps below always run: their own caches look at the fresh host
    let modules = ($plan.modules? | default [])
    let setup = ($deploys
        or ($modules | any { |m|
            let watch = (setup-watch-status $ygg_home $m)
            $watch.has_setup and not ($watch.watched and $watch.current)
        })
        or (run-link-hooks $ygg_home (hook-rows $change.resolved) $all_ops --dry-run --sandbox=$sb --modules=$modules | is-not-empty))
    let services = ($deploys
        or (run-service-actions $ygg_home $plan $all_ops --dry-run --quiet --sandbox=$sb | is-not-empty))
    let containers = ($deploys
        or ($opts.containers_enable | is-not-empty)
        or ($opts.containers_disable | is-not-empty)
        or (run-container-step $ygg_home $plan --dry-run --force-up $opts.containers_enable --sandbox=$sb | get results | is-not-empty))

    # packages is probed only when nothing else has work: otherwise it runs and checks for itself
    let others = $opts.prune_packages or $deploys or $setup or $services or $containers
    let installs = if $opts.skip_packages or $others {
        false
    } else if $opts.refresh_packages {
        true
    } else {
        # an already installed set runs nothing but still has to be recorded (--prune-packages reads it)
        let probe = (install-packages $ygg_home $plan --dry-run --pkg=$opts.pkg --sandbox=$sb)
        ($probe.executed | is-not-empty) or ($probe.failed | is-not-empty) or $probe.unrecorded
    }
    let packages = (not $opts.skip_packages) and ($others or $installs)
    let finalize = $others or $packages or not (lock-current $ygg_home $plan)

    {
        prune_packages: $opts.prune_packages,
        packages: $packages,
        templates: $templates,
        links: $links,
        env: $env_work,
        secret_files: $secret_files,
        setup: ($setup or $installs),
        services: ($services or $installs),
        containers: ($containers or $installs),
        finalize: $finalize
    }
}
