#!/usr/bin/env nu
# bin/ygg.nu — Yggdrasil CLI Router

use ../src *
use ../src/lint.nu [run-lint]

const YGG_VERSION = "0.3.0"

# Print ygg version (with short git commit when run from a git checkout)
def "main version" [] {
    let root = ($env.FILE_PWD? | default "." | path dirname)
    let commit = (try {
        (^git -C $root rev-parse --short HEAD | complete).stdout | str trim
    } catch { "" })

    if ($commit != "") {
        print $"ygg ($YGG_VERSION) \(commit ($commit)\)"
    } else {
        print $"ygg ($YGG_VERSION)"
    }
}

def main [
    --version (-v) # Print version
] {
    if $version {
        main version
        return
    }
    print "Yggdrasil (ygg) — Minimalist cross-platform modular configuration manager"
    print ""
    print "Usage:"
    print "  ygg init [name] [--os <os_list>] [--ai-skills]  Initialize a new module with ygg.toml and .gitignore"
    print "  ygg add <source> [--scope <scopes>] [--dry-run] [--force]  Add local directory or git repo and apply"
    print "      [--no-lock]"
    print "  ygg remove <name> [--no-lock]            Remove a module and unlink its files"
    print "  ygg apply [--dry-run] [--force] [--all]  Apply configurations, links, packages and setup"
    print "      [--pkg <m1,m2>] [--pkg-timeout <sec>] [--refresh-packages] [--skip-packages] [--prune-packages] [--force-system-prune] [--no-lock] [--locked]"
    print "  ygg diff [--all] [--pkg <m1,m2>]         Show planned changes without modifying anything"
    print "  ygg update [--no-lock]                   Update git modules via rebase and apply"
    print "  ygg pin <module> <target> [--dry-run] [--no-lock]  Pin a module to a tag, branch, or commit and apply"
    print "  ygg unpin <module> [--dry-run] [--no-lock]  Clear a module pin in host.toml and apply"
    print "  ygg versions <module> [--json]           List release tags of a module (local tags after fetch)"
    print "  ygg rollback [module] [--dry-run] [--no-lock]  Roll back module(s) to commits from before the last update"
    print "  ygg save [--no-lock]                     Save reverse-copied GUI/app edits back to modules"
    print "  ygg clean [--backups] [--hashes] [--dry-run] [--no-lock]  Clean old backups and orphaned state hashes"
    print "  ygg status [--all] [--json]              Display module sync and git status table"
    print "  ygg secrets [--json]                     Show secrets.toml status and expected module variables"
    print "  ygg doctor [--json] [--fix] [-y] [--ack-shadow]  Host audit & self-healing (exit code 1 on errors)"
    print "  ygg lint [path] [--packages] [--os <os>] [--json]  Validate module manifest, links, scopes and setup"
    print "  ygg self-update [--channel <c>] [--check] [--no-lock]  Update the ygg engine to the latest release (or main)"
    print "  ygg completions <shell>                  Generate shell completions (nu, zsh, bash, fish, ps1, carapace)"
    print "  ygg version                              Print version (also --version / -v)"
    print ""
    print "SDK Subcommands (for setup.nu scripts):"
    print "  ygg onchange <key> <watch> <cmd>         Conditionally run command if watched files change"
    print "  ygg merge-json <fragment> <target>       Deep-merge JSON fragment into target file"
    print "  ygg export-secrets <dotenv>              Export selected secrets to environment dotenv"
    print "  ygg safe-link <src> <dest>               Link dest to src, backing up a real file/dir at dest"
}

# Initialize a new module in the current directory
def "main init" [
    name?: string,
    --os: string = "linux", # Comma-separated target OS list for the new module (default: linux)
    --ai-skills # Create .agents/skills/ygg-module/SKILL.md and links for AI agents
] {
    let mod_name = if ($name != null) and ($name != "") {
        $name
    } else {
        ($env.PWD | path basename)
    }

    let os_list = ($os | split row "," | each { |s| $s | str trim } | where { |s| $s != "" })
    let os_json = ($os_list | to json -r)

    let manifest_file = ($env.PWD | path join "ygg.toml")
    if not ($manifest_file | path exists) {
        let manifest_content = $"name = \"($mod_name)\"\nos = ($os_json)\ndescription = \"\"\n"
        $manifest_content | save -f $manifest_file
        print $"Created ($manifest_file)"
    } else {
        print $"Manifest already exists at ($manifest_file)"
    }

    let gitignore_file = ($env.PWD | path join ".gitignore")
    let default_ignore = "*local*\n*.db*\n*.sqlite*\n__pycache__/\nlogs/\n"
    if not ($gitignore_file | path exists) {
        $default_ignore | save -f $gitignore_file
        print $"Created ($gitignore_file)"
    } else {
        let existing = (open --raw $gitignore_file)
        mut to_append = []
        for pattern in ["*local*", "*.db*", "*.sqlite*", "__pycache__/", "logs/"] {
            if not ($existing | str contains $pattern) {
                $to_append = ($to_append | append $pattern)
            }
        }
        if ($to_append | is-not-empty) {
            $"\n($to_append | str join "\n")\n" | save --append $gitignore_file
        }
    }

    if $ai_skills {
        scaffold-ai-skills $env.PWD | ignore
    }
}

# Add a module from local directory or git repo, and immediately apply
def "main add" [
    source: string, # Local directory or git URL of the module (optionally with @scope1,scope2 suffix)
    --scope (-s): string = "", # Comma-separated scopes to activate for the module
    --dry-run (-n), # Show the plan without modifying anything
    --force (-f), # Overwrite conflicting files and links (with backup)
    --skip-packages (-S), # Skip package installation
    --pkg: string = "", # Comma-separated package managers to run
    --pkg-timeout: int = -1, # Package manager timeout in seconds
    --refresh-packages, # Reinstall packages even if their hash is unchanged
    --containers, # Start the module's compose stacks without asking
    --no-containers, # Do not start the module's compose stacks
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --no-lock # Do not take the host lock
] {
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
            let resolved = (resolve-link-targets $plan --sandbox=$effective_sandbox)
            let ops = (compute-link-ops $ygg_home $resolved --force=$force --sandbox=$effective_sandbox)
            let problems = (preflight-check $ygg_home $plan $resolved $ops --force=$force --quiet --sandbox=$effective_sandbox)
            if ($problems | is-not-empty) {
                error make { msg: (format-preflight-errors $problems) }
            }
            let locked = (probe-locked-targets $ops)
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

def print-backup-summary [ygg_home: string, backup_id: string] {
    let bkp_summary = (format-backup-summary (read-backup-run $ygg_home $backup_id))
    if ($bkp_summary != "") {
        print -e $bkp_summary
    }
}

# RFC-013: manager selection and --skip-packages are mutually exclusive
def assert-pkg-flags [pkg: string, skip_packages: bool] {
    if ($pkg | str trim | is-not-empty) and $skip_packages {
        error make { msg: "--pkg cannot be combined with --skip-packages" }
    }
}

# Remove a module and unlink its managed files
def "main remove" [
    name: string, # Module name
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --no-lock # Do not take the host lock
] {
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

# Print one planned operation line: "  <OP>  <dest>  (<module>: <key>) <detail>"
def print-op-line [o: record] {
    let owner = if ($o.key != "") { $o.module + ": " + $o.key } else { $o.module }
    let detail = if ($o.detail != "") { " " + $o.detail } else { "" }
    print ("  " + ($o.op | fill --alignment left --width 15) + " " + $o.dest + "  (" + $owner + ")" + $detail)
}

# Apply configurations, links, packages and setup across all modules
def "main apply" [
    --dry-run (-n), # Show the plan without modifying anything
    --force (-f), # Overwrite conflicting files and links (with backup)
    --all (-a), # List unchanged operations too in the dry-run output
    --skip-packages (-S), # Skip package installation
    --pkg: string = "", # Comma-separated package managers to run
    --pkg-timeout: int = -1, # Package manager timeout in seconds
    --refresh-packages, # Reinstall packages even if their hash is unchanged
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --no-lock, # Do not take the host lock
    --locked, # Fail if modules do not match the lock file
    --prune-packages, # Remove packages no longer declared by any module
    --force-system-prune, # Allow pruning of system-level packages
    --containers, # Start compose stacks (of the given modules, or of all modules)
    --no-containers, # Stop compose stacks (of the given modules, or of all modules)
    ...modules: string # Modules for --containers / --no-containers
] {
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
        apply-plan --dry-run=$dry_run --force=$force --all=$all --skip-packages=$skip_packages --pkg=$pkg --pkg-timeout=$pkg_timeout --refresh-packages=$refresh_packages --sandbox=$sandbox --locked=$locked --prune-packages=$prune_packages --force-system-prune=$force_system_prune --containers-enable=$ctr_enable --containers-disable=$ctr_disable
        release-host-lock $lock_file
    } catch { |e|
        release-host-lock $lock_file
        error make $e
    }
}

# Upgrade container stacks: pull -> build -> down -> up
def "main upgrade" [
    ...modules: string, # Modules (default: all with enabled containers)
    --containers, # Upgrade compose stacks
    --dry-run (-n), # Show the commands without running them
    --no-lock, # Do not take the host lock
    --sandbox: string = "" # Use this directory as HOME instead of the real one
] {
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

def print-link-failures [link_failed: list]: nothing -> nothing {
    for f in $link_failed {
        print -e $"[ygg] Error: failed to link '($f.dest)' -> '($f.src)' \(($f.module)\): ($f.stderr)"
    }
}

def format-apply-failures [prune_failed: list, pkg_failed: list, link_failed: list, svc_failed: list = [], ctr_failed: list = []]: nothing -> list<string> {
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

# Apply pipeline shared by `apply`, `diff` and `add` (--extra-modules: virtual modules, RFC-012)
def apply-plan [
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
    --added-module: string = ""
] {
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

    let plan = (apply-container-overrides (resolve-effective-plan $ygg_home --extra-modules $extra_modules) $containers_enable $containers_disable)
    let docs_env = if ($nu.os-info.family == "windows") and ($effective_sandbox == "") and (($env.YGG_DOCUMENTS_DIR? | default "") == "") and (($plan | to json --raw) | str contains "$DOCUMENTS") {
        { YGG_DOCUMENTS_DIR: (resolve-documents-dir) }
    } else {
        {}
    }

    with-env $docs_env {
    if $locked {
        let lock_errors = (verify-ygg-lock $ygg_home $plan)
        if ($lock_errors | is-not-empty) {
            error make { msg: ($lock_errors | str join "; ") }
        }
    }

    let state = (load-state $ygg_home)
    let plan_mods = ($plan.modules? | default [])
    let state_links = ($state.links? | default {})
    if ($plan_mods | is-empty) and ($state_links | columns | is-not-empty) and (not $force) {
        error make { msg: "Plan contains 0 modules but active links exist. Refusing to prune all links without --force." }
    }

    # 0. Pre-flight barrier (RFC-020): before package managers and before any link change.
    # Result is reused by apply-links (--resolved/--ops/--skip-preflight) so planning and hashing run once (ADR-04);
    # assumes package installation does not mutate existing link targets.
    let resolved = (resolve-link-targets $plan --sandbox=$effective_sandbox)
    let initial_ops = (compute-link-ops $ygg_home $resolved --force=$force --sandbox=$effective_sandbox)
    if not $dry_run { progress-step "preflight" "checking plan" }
    let problems = (preflight-check $ygg_home $plan $resolved $initial_ops --force=$force --sandbox=$effective_sandbox)
    if ($problems | is-not-empty) {
        error make { msg: (format-preflight-errors $problems) }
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
        mut pruned_cmds: list<string> = []
        if $prune_packages {
            let res = (prune-unused-packages $ygg_home $plan --dry-run --force-system-prune=$force_system_prune --pkg=$pkg --sandbox=$effective_sandbox)
            $pruned_cmds = $res.executed
        }
        let pkg_res = (install-packages $ygg_home $plan --dry-run --skip-packages=$skip_packages --pkg=$pkg --pkg-timeout=$pkg_timeout --refresh-packages=$effective_refresh_packages --sandbox=$effective_sandbox)
        for o in $ops {
            if $all or ($o.op != "OK") {
                print-op-line $o
            }
        }
        for cmd in $pruned_cmds {
            print ("  " + ("PRUNE" | fill --alignment left --width 15) + " " + $cmd)
        }
        for cmd in $pkg_res.executed {
            print ("  " + ("PKG" | fill --alignment left --width 15) + " " + $cmd)
        }
        for mgr in $pkg_res.skipped {
            print ("  " + ("PKG" | fill --alignment left --width 15) + " " + $mgr + " SKIP (cached)")
        }
        compile-environment $ygg_home $plan --dry-run --force=$force --sandbox=$effective_sandbox | ignore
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
        let svc_res = (run-service-actions $ygg_home $plan $ops --dry-run --force=$force --sandbox=$effective_sandbox)
        let ctr_res = (run-container-step $ygg_home $plan --dry-run --force-up $containers_enable --sandbox=$effective_sandbox)
        for r in $ctr_res.results {
            let tail = $"  \(($r.module): ($r.reason)\)"
            print ("  " + ("CONTAINER" | fill --alignment left --width 15) + " " + $r.action + " " + $r.project + $tail)
        }
        let changes = (($ops | where op != "OK" | length) + ($pkg_res.executed | length) + ($pruned_cmds | length) + $setup_count + ($hooks | length) + ($svc_res | length) + ($ctr_res.results | length))
        let unchanged = ($ops | where op == "OK" | length)
        print $"Plan: ($changes) change\(s\), ($unchanged) unchanged across ($mod_count) module\(s\). No changes made."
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

        # 3. Deploy links and file copies (PRUNE first; per-link failures are collected)
        record-journal-step $ygg_home "links" "IN_PROGRESS"
        progress-step "links" "applying symlinks and copies"
        let link_res = (apply-links $ygg_home $plan --force=$force --sandbox=$effective_sandbox --resolved $resolved --ops $ops --skip-preflight)
        if ($link_res.failed | is-not-empty) {
            record-journal-step $ygg_home "links" "FAILED"
        } else {
            record-journal-step $ygg_home "links" "COMMITTED"
        }

        # 4. Compile shell environments and aliases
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

        # 5. Run module procedural setup scripts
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

        # 6. Declarative services management (RFC-037 / RFC-043)
        record-journal-step $ygg_home "services" "IN_PROGRESS"
        let svc_res = (run-service-actions $ygg_home $plan $ok_ops --force=$force --sandbox=$effective_sandbox)
        let svc_failed = ($svc_res | where status == "failed")
        if ($svc_failed | is-not-empty) {
            record-journal-step $ygg_home "services" "FAILED"
        } else {
            record-journal-step $ygg_home "services" "COMMITTED"
        }

        # 6b. Module containers (RFC-059)
        record-journal-step $ygg_home "containers" "IN_PROGRESS"
        let ctr_strict = (($containers_enable | is-not-empty) or ($containers_disable | is-not-empty))
        let ctr_res = (run-container-step $ygg_home $plan --force-up $containers_enable --strict=$ctr_strict --sandbox=$effective_sandbox)
        let ctr_failed = ($ctr_res.results | where status == "failed")
        if $ctr_res.status == "failed" {
            record-journal-step $ygg_home "containers" "FAILED"
        } else {
            record-journal-step $ygg_home "containers" "COMMITTED"
        }

        print-link-failures $link_res.failed

        let errors = (format-apply-failures $prune_res.failed $pkg_res.failed $link_res.failed $svc_failed $ctr_failed)
        if ($errors | is-not-empty) {
            error make { msg: ($errors | str join "; ") }
        }

        # 7. Finalize (RFC-043)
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

        progress-clear-line
        let all_warnings = ((hook-warnings $hooks) | append ($pkg_res.warnings? | default []))
        let summary = (format-apply-summary $mod_count $all_warnings --added-module=$added_module)
        print $summary.stdout
        if ($summary.stderr != "") {
            print -e $summary.stderr
        }
        print-backup-summary $ygg_home $run_backup_id
    } catch { |e|
        progress-clear-line
        fail-journal-transaction $ygg_home ($e.msg? | default ($e | to text))
        print-backup-summary $ygg_home $run_backup_id
        error make $e
    }
    }
    }
}

# Show planned changes across all modules without modifying the filesystem
def "main diff" [
    --force (-f), # Preview overwriting conflicting files and links (with backup)
    --all (-a), # List unchanged operations too in the dry-run output
    --skip-packages (-S), # Skip package installation
    --pkg: string = "", # Comma-separated package managers to inspect
    --refresh-packages, # Ignore cached package hashes
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --locked, # Fail if modules do not match the lock file
    --prune-packages, # Preview removing packages no longer declared by any module
    --force-system-prune, # Allow previewing pruning of system-level packages
    --containers, # Preview starting compose stacks (of the given modules, or of all modules)
    --no-containers, # Preview stopping compose stacks (of the given modules, or of all modules)
    ...modules: string # Modules for --containers / --no-containers
] {
    main apply --dry-run --force=$force --all=$all --skip-packages=$skip_packages --pkg=$pkg --refresh-packages=$refresh_packages --sandbox=$sandbox --locked=$locked --prune-packages=$prune_packages --force-system-prune=$force_system_prune --containers=$containers --no-containers=$no_containers ...$modules
}

# Update git modules via rebase and apply if clean
def "main update" [
    --no-lock # Do not take the host lock
] {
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

# Pin a module to a tag, branch, or commit SHA in host.toml and apply
def "main pin" [
    module: string, # Module name from host.toml
    target: string, # Tag, branch name, or commit SHA to pin
    --dry-run (-n), # Show what would change without modifying anything
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --no-lock # Do not take the host lock
] {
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

# Clear a module pin/ref/rev in host.toml and apply
def "main unpin" [
    module: string, # Module name from host.toml
    --dry-run (-n), # Show what would change without modifying anything
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --no-lock # Do not take the host lock
] {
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

# List release tags of a module (local tags after fetch)
def "main versions" [
    module: string, # Module name from host.toml
    --json # Print result as JSON
] {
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

# Roll back module(s) to commits recorded before the last ygg update
def "main rollback" [
    module?: string, # Optional module name (default: all modules in snapshot)
    --dry-run (-n), # Show planned commit rollbacks without modifying anything
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --no-lock # Do not take the host lock
] {
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    assert-sandbox-home $effective_sandbox
    let ygg_home = (get-ygg-home)
    let target_mod = ($module | default "")
    let rollback_note = "Note: rollback restores module files and links only; installed packages and setup.nu side effects are not reverted."

    if $dry_run {
        let r = (rollback-modules $ygg_home --module=$target_mod --dry-run)
        print-rollback-report $r --dry-run
        print $rollback_note
        return
    }

    ensure-ygg-dirs $ygg_home
    let lock_file = (acquire-host-lock $ygg_home "rollback" --no-lock=$no_lock)
    try {
        progress-step "git" "rolling back modules"
        let r = (rollback-modules $ygg_home --module=$target_mod)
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

# Update the ygg engine checkout to the latest stable release or the tip of main
def "main self-update" [
    --channel: string = "stable", # Release channel: stable (latest v<semver> tag) or main (tip of main)
    --check, # Only report whether a newer stable release exists; change nothing
    --no-lock # Do not take the host lock
] {
    let engine_dir = ($env.FILE_PWD? | default "." | path dirname)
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

# Save reverse-copied files back to their source modules
def "main save" [
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --force, # Overwrite the module copy with the host version on conflict
    --no-lock # Do not take the host lock
] {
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

# Clean old backups and orphaned state hashes (RFC-028)
def "main clean" [
    --backups, # Clean only old backups
    --hashes, # Clean only orphaned state hashes
    --dry-run, # Show what would be removed without deleting
    --no-lock # Do not take the host lock
] {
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

# Display module sync and git status table (--all: include unlisted folders in ~/.ygg/modules; --json: all columns with full paths)
def "main status" [
    --all # Include folders in ~/.ygg/modules not listed in host.toml (marked as disabled)
    --json # Print the table as JSON
] {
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

# Display secrets.toml status and variables expected by enabled modules (read-only; never prints secret values)
def "main secrets" [
    --json # Print secrets status as JSON
] {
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

# Host audit (RFC-017) & self-healing (RFC-038): prints findings and a summary; exit code 1 when any error remains
def "main doctor" [
    --json, # Print findings as JSON
    --fix, # Repair fixable findings
    --yes (-y), # Confirm fixes without prompting
    --ack-shadow, # Acknowledge current shadow findings (they stay as info until a newer backup appears)
    --sandbox: string = "" # Use this directory as HOME instead of the real one
] {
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
    if $errors > 0 {
        exit 1
    }
}

# Validate a module directory (manifest, links, scopes, setup, compose, optional packages) without mutating host state
def "main lint" [
    path: string = ".", # Module directory to validate
    --packages, # Probe whether declared packages exist
    --os: string = "", # Comma-separated OS list to filter L5 targets
    --json # Print findings as JSON
] {
    let os_list = ($os | split row "," | each { |s| $s | str trim | str lowercase } | where { |s| $s != "" })
    let src_dir = if ($env.FILE_PWD? != null) {
        let candidate = ($env.FILE_PWD | path dirname | path join "src")
        if ($candidate | path type) == "dir" { $candidate } else { "" }
    } else {
        ""
    }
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
    if $errors > 0 {
        exit 1
    }
}

# SDK helper subcommands for setup.nu scripts: not part of the public CLI (absent from `ygg --help`)
const SDK_SUBCOMMANDS = ["onchange", "merge-json", "export-secrets", "safe-link"]
# Internal hidden subcommands (not part of `ygg --help` or shell completions)
const HIDDEN_SUBCOMMANDS = ["__complete"]
const COMPLETE_KINDS = ["modules", "scopes", "commands"]
const DQ = '"'
const COMPLETION_SHELLS = ["nu", "zsh", "bash", "fish", "ps1", "powershell", "carapace"]

# Flags of one `scope commands` signature: table<long, short, takes_value, description>
def signature-flags [signatures: record]: nothing -> table {
    $signatures
    | values
    | first
    | where { |p| $p.parameter_type in ["switch", "named"] }
    | each { |p|
        {
            long: $p.parameter_name
            short: ($p.short_flag? | default "")
            takes_value: ($p.parameter_type == "named")
            description: ($p.description? | default "" | lines | first | default "" | str trim)
        }
    }
}

# Positional names of one signature; optional ones carry a trailing "?"
def signature-positionals [signatures: record]: nothing -> list<string> {
    $signatures
    | values
    | first
    | where { |p| $p.parameter_type == "positional" }
    | each { |p| if $p.is_optional { $p.parameter_name + "?" } else { $p.parameter_name } }
}

# One-line command description without internal RFC references
def clean-description [text: string]: nothing -> string {
    $text | lines | first | default "" | str replace --all --regex ' ?\(RFC-[0-9]+\)' '' | str trim
}

# RFC-052: the single source for all shell completions, built from the real `main *` signatures
def cli-signature-table []: nothing -> table {
    scope commands
    | where { |c| $c.name | str starts-with "main " }
    | each { |c|
        {
            command: ($c.name | str substring 5..)
            description: (clean-description $c.description)
            flags: (signature-flags $c.signatures)
            positionals: (signature-positionals $c.signatures)
        }
    }
    | where { |r| ($r.command not-in $SDK_SUBCOMMANDS) and ($r.command not-in $HIDDEN_SUBCOMMANDS) }
}

# Flags of the bare `ygg` command (--version)
def cli-root-flags []: nothing -> table {
    let root = (scope commands | where name == "main" | first)
    signature-flags $root.signatures
}

# Completion source for a positional: modules (host.toml), shells (completions), path (add, lint)
def completion-kind [command: string, positional: string]: nothing -> string {
    match ($command + " " + ($positional | str replace '?' '')) {
        "remove name" => "modules"
        "pin module" => "modules"
        "unpin module" => "modules"
        "versions module" => "modules"
        "rollback module" => "modules"
        "completions shell" => "shells"
        "add source" => "path"
        "lint path" => "path"
        _ => ""
    }
}

# Completion source for a named flag value
def flag-completion-kind [command: string, flag_name: string]: nothing -> string {
    match ($command + " --" + $flag_name) {
        "add --scope" => "scopes"
        "add --pkg" | "apply --pkg" | "diff --pkg" => "pkg-managers"
        _ => ""
    }
}

# Read [[modules]] entries from host.toml safely (returns [] if missing, unreadable, or non-list)
def read-host-module-entries [ygg_home: string]: nothing -> list<record> {
    let host_file = ($ygg_home | path join "host.toml")
    if (has-wildcard $host_file) or (($host_file | path type) != "file") {
        return []
    }
    let raw_mods = (try {
        open $host_file | get -o modules | default []
    } catch {
        return []
    })
    let desc = ($raw_mods | describe)
    if ($desc starts-with "record") or (not (($desc starts-with "table") or ($desc starts-with "list"))) {
        return []
    }
    $raw_mods | where { |m| (($m | describe) starts-with "record") and (($m.name? | default "" | str trim) != "") }
}

# Resolve a module directory path from its host.toml entry
def resolve-host-module-dir [ygg_home: string, mod_entry: record]: nothing -> string {
    let raw_path = ($mod_entry.path? | default "")
    if ($raw_path != "") {
        $raw_path
    } else {
        $ygg_home | path join "modules" ($mod_entry.name? | default "")
    }
}

# Safely load a module manifest for completion metadata (returns null if missing/invalid)
def try-load-manifest-for-complete [mod_dir: string]: nothing -> any {
    if (has-wildcard $mod_dir) {
        return null
    }
    let real_type = (try { $mod_dir | path expand | path type } catch { null })
    if $real_type != "dir" {
        return null
    }
    try { load-module-manifest $mod_dir } catch { null }
}

# Collect module completion items: { value, description }
def complete-modules [ygg_home: string]: nothing -> list<record<value: string, description: string>> {
    let entries = (read-host-module-entries $ygg_home)
    mut seen = []
    mut items = []
    for entry in $entries {
        let name = ($entry.name | str trim)
        if $name in $seen { continue }
        $seen = ($seen | append $name)
        let mod_dir = (resolve-host-module-dir $ygg_home $entry)
        let manifest = (try-load-manifest-for-complete $mod_dir)
        let desc = if $manifest != null {
            clean-description ($manifest.description? | default "")
        } else {
            ""
        }
        $items = ($items | append { value: $name, description: $desc })
    }
    $items | sort-by value
}

# Collect scope completion items from host.toml and module manifests: { value, description }
def complete-scopes [ygg_home: string]: nothing -> list<record<value: string, description: string>> {
    let entries = (read-host-module-entries $ygg_home)
    mut pairs = []
    for entry in $entries {
        let mod_name = ($entry.name | str trim)
        let host_scopes = ($entry.scopes? | default [])
        if (($host_scopes | describe) starts-with "list") {
            for s in $host_scopes {
                let norm = ($s | into string | str trim | str lowercase)
                if $norm != "" {
                    $pairs = ($pairs | append { scope: $norm, module: $mod_name })
                }
            }
        }
        let mod_dir = (resolve-host-module-dir $ygg_home $entry)
        let manifest = (try-load-manifest-for-complete $mod_dir)
        if $manifest != null {
            for expr in (list-module-scopes $manifest) {
                for tok in (extract-scope-tokens $expr) {
                    $pairs = ($pairs | append { scope: $tok, module: $mod_name })
                }
            }
        }
    }
    if ($pairs | is-empty) {
        return []
    }
    $pairs
    | group-by scope
    | transpose scope rows
    | each { |g|
        let mods = ($g.rows | get module | uniq | sort | str join ", ")
        { value: $g.scope, description: $mods }
    }
    | sort-by value
}

# Collect completion entries for a given kind (modules, scopes, commands)
def complete-entries [kind: string, ygg_home: string]: nothing -> list<record<value: string, description: string>> {
    match $kind {
        "modules" => (complete-modules $ygg_home)
        "scopes" => (complete-scopes $ygg_home)
        "commands" => {
            cli-signature-table
            | each { |c| { value: $c.command, description: $c.description } }
            | sort-by value
        }
        _ => {
            let valid = ($COMPLETE_KINDS | str join ", ")
            error make { msg: $"Unknown completion kind: '($kind)'. Supported kinds: ($valid)" }
        }
    }
}

# Every spelling of a flag: [-s, --long] (short first when present)
def flag-spellings [f: record]: nothing -> list<string> {
    let long = ("--" + $f.long)
    if ($f.short != "") { [("-" + $f.short), $long] } else { [$long] }
}

def generate-completions-nu []: nothing -> string {
    let header = r#'
# Nushell completions for ygg (generated from the CLI signatures)
def "nu-complete ygg-modules" [] {
    let ygg_home = ($env.YGG_HOME? | default ($env.HOME? | default "~" | path join ".ygg"))
    let host_file = ($ygg_home | path join "host.toml")
    if ($host_file | path exists) {
        try {
            open $host_file | get -o modules | default [] | get -o name | default []
        } catch { [] }
    } else { [] }
}

def "nu-complete ygg-scopes" [] {
    try {
        let res = (^ygg __complete scopes | complete)
        if $res.exit_code == 0 {
            $res.stdout | lines | where { |l| $l != "" }
        } else { [] }
    } catch { [] }
}

def "nu-complete ygg-shells" [] {
    __YGG_SHELLS__
}
'# | str trim --left | str replace "__YGG_SHELLS__" ("[" + ($COMPLETION_SHELLS | each { |s| $DQ + $s + $DQ } | str join ", ") + "]")
    let flag_line = { |cmd, f|
        let short = if ($f.short != "") { "(-" + $f.short + ")" } else { "" }
        let comp = match (flag-completion-kind $cmd $f.long) {
            "modules" => ("@" + $DQ + "nu-complete ygg-modules" + $DQ)
            "scopes" => ("@" + $DQ + "nu-complete ygg-scopes" + $DQ)
            _ => ""
        }
        let typ = if $f.takes_value { ": string" + $comp } else { "" }
        "    --" + $f.long + $short + $typ + " # " + $f.description
    }
    let root = ("export extern ygg [\n" + (cli-root-flags | each { |f| do $flag_line "" $f } | str join "\n") + "\n]")
    let blocks = (cli-signature-table | each { |c|
        let pos = ($c.positionals | each { |p|
            let comp = match (completion-kind $c.command $p) {
                "modules" => ("@" + $DQ + "nu-complete ygg-modules" + $DQ)
                "shells" => ("@" + $DQ + "nu-complete ygg-shells" + $DQ)
                _ => ""
            }
            "    " + $p + ": string" + $comp
        })
        let lines = ($pos | append ($c.flags | each { |f| do $flag_line $c.command $f }))
        "# " + $c.description + "\nexport extern " + $DQ + "ygg " + $c.command  + $DQ + " [\n" + ($lines | str join "\n") + (if ($lines | is-empty) { "" } else { "\n" }) + "]"
    })
    $header + "\n" + $root + "\n\n" + ($blocks | str join "\n\n")
}

# Zsh: escape text for use inside "..." and [...] of an _arguments spec
def zsh-escape [text: string]: nothing -> string {
    $text
    | str replace --all '\' '\\'
    | str replace --all $DQ ("\\" + $DQ)
    | str replace --all '$' '\$'
    | str replace --all (char -u '60') ('\' + (char -u '60'))
    | str replace --all '[' '\['
    | str replace --all ']' '\]'
}

def generate-completions-zsh []: nothing -> string {
    let table = (cli-signature-table)
    let commands = ($table | each { |c| "        " + $DQ  + $c.command + ":" + (zsh-escape $c.description)  + $DQ } | str join "\n")
    let root_spec = (cli-root-flags | each { |f|
        let d = (zsh-escape $f.description)
        if ($f.short != "") {
            "        " + $DQ + "(-" + $f.short + " --" + $f.long + ")" + $DQ + "{-" + $f.short + ",--" + $f.long + "}" + $DQ + "[" + $d + "]" + $DQ + " \\"
        } else {
            "        " + $DQ + "--" + $f.long + "[" + $d + "]" + $DQ + " \\"
        }
    } | str join "\n")
    let branches = ($table | each { |c|
        let flag_specs = ($c.flags | each { |f|
            let d = (zsh-escape $f.description)
            let val = if $f.takes_value {
                match (flag-completion-kind $c.command $f.long) {
                    "modules" => (":" + $f.long + ":_ygg_modules")
                    "scopes" => (":" + $f.long + ":_ygg_scopes")
                    _ => (":" + $f.long + ":")
                }
            } else { "" }
            if ($f.short != "") {
                $DQ + "(-" + $f.short + " --" + $f.long + ")" + $DQ + "{-" + $f.short + ",--" + $f.long + "}" + $DQ + "[" + $d + "]" + $val  + $DQ
            } else {
                $DQ + "--" + $f.long + "[" + $d + "]" + $val  + $DQ
            }
        })
        let pos_specs = ($c.positionals | each { |p|
            let name = ($p | str replace '?' '')
            let prefix = if ($p | str ends-with "?") { "::" } else { "1:" }
            let action = match (completion-kind $c.command $p) {
                "modules" => "_ygg_modules"
                "shells" => ("(" + ($COMPLETION_SHELLS | str join " ") + ")")
                "path" => "_files"
                _ => ""
            }
            $DQ  + $prefix + $name + ":" + $action  + $DQ
        })
        let specs = ($flag_specs | append $pos_specs)
        let body = if ($specs | is-empty) {
            "                    true"
        } else {
            "                    _arguments \\\n" + ($specs | each { |s| "                        " + $s } | str join " \\\n")
        }
        "                " + $c.command + ")\n" + $body + "\n                    ;;"
    } | str join "\n")
    let helpers = r#'
_ygg_modules() {
    local -a modules
    modules=(${(f)"$(ygg __complete modules 2>/dev/null)"})
    (( ${#modules} )) && _describe -t modules 'module' modules
}

_ygg_scopes() {
    local -a scopes
    scopes=(${(f)"$(ygg __complete scopes 2>/dev/null)"})
    (( ${#scopes} )) && _describe -t scopes 'scope' scopes
}
'# | str trim --left
    let head = "#compdef ygg\n\n# Zsh completion for ygg (generated from the CLI signatures)\n" + $helpers + "\n_ygg() {\n    local -a commands\n    commands=(\n"
    let mid = "\n    )\n\n    _arguments -C \\\n"
    let after_root = "\n        " + $DQ + "1: :->command" + $DQ + " \\\n        " + $DQ + "*:: :->args" + $DQ + "\n\n    case $state in\n        command)\n            _describe -t commands " + $DQ + "ygg command" + $DQ + " commands\n            ;;\n        args)\n            case $words[1] in\n"
    let tail = "\n            esac\n            ;;\n    esac\n}\n\n_ygg " + $DQ + "$@" + $DQ
    $head + $commands + $mid + $root_spec + $after_root + $branches + $tail
}

def generate-completions-bash []: nothing -> string {
    let table = (cli-signature-table)
    let names = ($table | get command | str join " ")
    let root_opts = (cli-root-flags | each { |f| flag-spellings $f } | flatten | str join " ")
    let branches = ($table | each { |c|
        let opts = ($c.flags | each { |f| flag-spellings $f } | flatten | str join " ")
        let kinds = ($c.positionals | each { |p| completion-kind $c.command $p })
        let shells = ($COMPLETION_SHELLS | str join " ")
        let scope_flags = ($c.flags | where { |f| (flag-completion-kind $c.command $f.long) == "scopes" } | each { |f| flag-spellings $f } | flatten)
        let scope_guard = if ($scope_flags | is-not-empty) {
            let cond = ($scope_flags | each { |sp| $DQ + "$prev" + $DQ + " == " + $DQ + $sp + $DQ } | str join " || ")
            "            if [[ " + $cond + " ]]; then\n                COMPREPLY=($(compgen -W " + $DQ + "$(ygg __complete scopes 2>/dev/null)" + $DQ + " -- " + $DQ + "$cur" + $DQ + "))\n                return 0\n            fi\n"
        } else { "" }
        let body = if ("shells" in $kinds) {
            "            COMPREPLY=($(compgen -W " + $DQ  + $shells  + $DQ + " -- " + $DQ + "$cur" + $DQ + "))"
        } else if ("path" in $kinds) {
            $scope_guard + "            if [[ " + $DQ + "$cur" + $DQ + " == -* ]]; then\n                COMPREPLY=($(compgen -W " + $DQ  + $opts  + $DQ + " -- " + $DQ + "$cur" + $DQ + "))\n            else\n                _filedir\n            fi"
        } else if ("modules" in $kinds) {
            $scope_guard + "            if [[ " + $DQ + "$cur" + $DQ + " == -* ]]; then\n                COMPREPLY=($(compgen -W " + $DQ  + $opts  + $DQ + " -- " + $DQ + "$cur" + $DQ + "))\n            else\n                COMPREPLY=($(compgen -W " + $DQ + "$(ygg __complete modules 2>/dev/null)" + $DQ + " -- " + $DQ + "$cur" + $DQ + "))\n            fi"
        } else {
            $scope_guard + "            local opts=" + $DQ  + $opts  + $DQ + "\n            COMPREPLY=($(compgen -W " + $DQ + "$opts" + $DQ + " -- " + $DQ + "$cur" + $DQ + "))"
        }
        "        " + $c.command + ")\n" + $body + "\n            ;;"
    } | str join "\n")
    let head = "# Bash completion for ygg (generated from the CLI signatures)\n\n_ygg() {\n    local cur prev words cword\n    _init_completion -s || return\n\n    local commands=" + $DQ  + $names  + $DQ + "\n\n    if [[ $cword -eq 1 ]]; then\n        COMPREPLY=($(compgen -W " + $DQ + "$commands " + $root_opts  + $DQ + " -- " + $DQ + "$cur" + $DQ + "))\n        return 0\n    fi\n\n    case " + $DQ + "${words[1]}" + $DQ + " in\n"
    let tail = "\n        *)\n            ;;\n    esac\n}\n\ncomplete -F _ygg ygg"
    $head + $branches + $tail
}

# Fish: escape text for use inside '...'
def fish-escape [text: string]: nothing -> string {
    $text | str replace --all '\' '\\' | str replace --all "'" "\\'"
}

def generate-completions-fish []: nothing -> string {
    let table = (cli-signature-table)
    let header = r#'
# Fish completion for ygg (generated from the CLI signatures)

function __fish_ygg_needs_command
    set -l cmd (commandline -opc)
    if test (count $cmd) -eq 1
        return 0
    end
    return 1
end

function __fish_ygg_using_subcommand -a sub
    set -l cmd (commandline -opc)
    if test (count $cmd) -gt 1
        if test $cmd[2] = $sub
            return 0
        end
    end
    return 1
end

complete -c ygg -f
'# | str trim --left
    let flag_args = { |cmd, f|
        let s = if ($f.short != "") { " -s " + $f.short } else { "" }
        let r = if $f.takes_value { " -r" } else { "" }
        let a = match (flag-completion-kind $cmd $f.long) {
            "modules" => (" -a " + $DQ + "(ygg __complete modules 2>/dev/null)" + $DQ)
            "scopes" => (" -a " + $DQ + "(ygg __complete scopes 2>/dev/null)" + $DQ)
            _ => ""
        }
        " -l " + $f.long + $s + $r + $a + " -d '" + (fish-escape $f.description) + "'"
    }
    let root = (cli-root-flags | each { |f| "complete -c ygg" + (do $flag_args "" $f) } | str join "\n")
    let subs = ($table | each { |c| "complete -c ygg -n " + $DQ + "__fish_ygg_needs_command" + $DQ + " -a " + $c.command + " -d '" + (fish-escape $c.description) + "'" } | str join "\n")
    let per_cmd = ($table | each { |c|
        let cond = " -n " + $DQ + "__fish_ygg_using_subcommand " + $c.command  + $DQ
        let flags = ($c.flags | each { |f| "complete -c ygg" + $cond + (do $flag_args $c.command $f) })
        let pos = ($c.positionals | each { |p|
            match (completion-kind $c.command $p) {
                "shells" => [("complete -c ygg" + $cond + " -a " + $DQ  + ($COMPLETION_SHELLS | str join " ")  + $DQ + " -d " + $DQ + "Shell" + $DQ)]
                "modules" => [("complete -c ygg" + $cond + " -a " + $DQ + "(ygg __complete modules 2>/dev/null)" + $DQ + " -d " + $DQ + "Module" + $DQ)]
                _ => []
            }
        } | flatten)
        $flags | append $pos | str join "\n"
    } | where { |b| $b != "" } | str join "\n\n")
    $header + "\n# General options\n" + $root + "\n\n# Subcommands\n" + $subs + "\n\n# Subcommand flags and arguments\n" + $per_cmd
}

# PowerShell: escape text for use inside '...'
def ps1-escape [text: string]: nothing -> string {
    $text | str replace --all "'" "''"
}

def generate-completions-ps1 []: nothing -> string {
    let table = (cli-signature-table)
    let subs = ($table | each { |c| "        '" + $c.command + "' = '" + (ps1-escape $c.description) + "'" } | str join "\n")
    # Flags are pair arrays, not hashtable keys: PowerShell hashtable keys are case-insensitive and
    # `-s` / `-S` (add: --scope / --skip-packages) would collide.
    let flags = ($table | each { |c|
        let entries = ($c.flags | each { |f|
            let d = (ps1-escape $f.description)
            flag-spellings $f | each { |sp| "            [pscustomobject]@{ N = '" + $sp + "'; D = '" + $d + "' }" }
        } | flatten)
        if ($entries | is-empty) {
            "        '" + $c.command + "' = @()"
        } else {
            "        '" + $c.command + "' = @(\n" + ($entries | str join ",\n") + "\n        )"
        }
    } | str join "\n")
    let values = ($table | each { |c|
        if ($c.positionals | any { |p| (completion-kind $c.command $p) == "shells" }) {
            [("        '" + $c.command + "' = @(" + ($COMPLETION_SHELLS | each { |s| "'" + $s + "'" } | str join ", ") + ")")]
        } else { [] }
    } | flatten | str join "\n")
    let dynamic_pos = ($table | each { |c|
        let kind = ($c.positionals | each { |p| completion-kind $c.command $p } | where { |k| $k in ["modules", "scopes"] } | get -o 0 | default "")
        if ($kind != "") {
            [("        '" + $c.command + "' = '" + $kind + "'")]
        } else { [] }
    } | flatten | str join "\n")
    let dynamic_flags = ($table | each { |c|
        $c.flags | each { |f|
            let kind = (flag-completion-kind $c.command $f.long)
            if ($kind in ["modules", "scopes"]) {
                flag-spellings $f | each { |sp| "        [pscustomobject]@{ Cmd = '" + $c.command + "'; Flag = '" + $sp + "'; Kind = '" + $kind + "' }" }
            } else { [] }
        } | flatten
    } | flatten | str join ",\n")
    let head = "# PowerShell completion for ygg (generated from the CLI signatures)\n\nRegister-ArgumentCompleter -Native -CommandName 'ygg' -ScriptBlock {\n    param($wordToComplete, $commandAst, $cursorPosition)\n\n    $subcommands = [ordered]@{\n"
    let mid1 = "\n    }\n\n    $flags = @{\n"
    let mid2 = "\n    }\n\n    $values = @{\n"
    let mid3 = "\n    }\n\n    $dynamic = @{\n"
    let mid4 = "\n    }\n\n    $flagDynamic = @(\n"
    let tail = r#'
    )

    $elements = $commandAst.CommandElements
    if ($elements.Count -le 2) {
        $subcommands.GetEnumerator() | Where-Object { $_.Key -like "$wordToComplete*" } | ForEach-Object {
            [System.Management.Automation.CompletionResult]::new($_.Key, $_.Key, 'Command', $_.Value)
        }
        return
    }

    $subcmd = $elements[1].Value
    $prev = if ($wordToComplete -ne '' -and $elements.Count -ge 2) {
        $elements[$elements.Count - 2].Value
    } elseif ($wordToComplete -eq '' -and $elements.Count -ge 1) {
        $elements[$elements.Count - 1].Value
    } else {
        ''
    }

    $flagMatch = $flagDynamic | Where-Object { $_.Cmd -eq $subcmd -and $_.Flag -ceq $prev } | Select-Object -First 1
    if ($null -ne $flagMatch) {
        try {
            @(& ygg __complete $flagMatch.Kind 2>$null) | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
                [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
            }
        } catch {}
        return
    }

    $candidates = @()
    if ($flags.ContainsKey($subcmd)) {
        $candidates += $flags[$subcmd]
    }
    if ($values.ContainsKey($subcmd)) {
        foreach ($v in $values[$subcmd]) { $candidates += [pscustomobject]@{ N = $v; D = $v } }
    }

    $candidates | Where-Object { $_.N -like "$wordToComplete*" } | ForEach-Object {
        [System.Management.Automation.CompletionResult]::new($_.N, $_.N, 'ParameterName', $_.D)
    }

    if (-not $wordToComplete.StartsWith('-') -and $dynamic.ContainsKey($subcmd)) {
        try {
            @(& ygg __complete $dynamic[$subcmd] 2>$null) | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
                [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
            }
        } catch {}
    }
}'#
    $head + $subs + $mid1 + $flags + $mid2 + $values + $mid3 + $dynamic_pos + $mid4 + $dynamic_flags + $tail
}

# Emit machine-readable completion candidates (hidden read-only subcommand)
def "main __complete" [
    kind: string,
    --json, # Output JSON array of { value, description } records
    --sandbox: string = "" # Use this directory as HOME instead of the real one
] {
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

# Build a carapace-spec YAML completion file from the RFC-052 CLI signature table
def generate-completions-carapace []: nothing -> string {
    let format_flags = { |rows|
        $rows | sort-by long | reduce --fold {} { |f, acc|
            let eq = if $f.takes_value { "=" } else { "" }
            let key = if ($f.short != "") {
                "-" + $f.short + ", --" + $f.long + $eq
            } else {
                "--" + $f.long + $eq
            }
            $acc | insert $key $f.description
        }
    }
    let root_flags = (do $format_flags (cli-root-flags))
    let commands = (cli-signature-table | sort-by command | each { |c|
        let flags = (do $format_flags $c.flags)
        let flag_comp = ($c.flags | sort-by long | reduce --fold {} { |f, acc|
            if not $f.takes_value {
                $acc
            } else {
                let actions = match (flag-completion-kind $c.command $f.long) {
                    "modules" => ["$(ygg __complete modules)"]
                    "scopes" => ["$uniquelist(,)", "$(ygg __complete scopes)"]
                    "pkg-managers" => (["$uniquelist(,)"] | append $KNOWN_PKG_MANAGERS)
                    _ => []
                }
                if ($actions | is-empty) {
                    $acc
                } else {
                    $acc | insert $f.long $actions
                }
            }
        })
        let pos_comp = ($c.positionals | each { |p|
            match (completion-kind $c.command $p) {
                "modules" => ["$(ygg __complete modules)"]
                "shells" => $COMPLETION_SHELLS
                "path" => ["$files"]
                _ => []
            }
        })
        let has_pos_comp = ($pos_comp | any { |items| $items | is-not-empty })
        let comp = (
            {}
            | if ($flag_comp | is-not-empty) { insert flag $flag_comp } else { $in }
            | if $has_pos_comp { insert positional $pos_comp } else { $in }
        )
        { name: $c.command, description: $c.description }
        | if ($flags | is-not-empty) { insert flags $flags } else { $in }
        | if ($comp | is-not-empty) { insert completion $comp } else { $in }
    })
    let spec = {
        name: "ygg"
        description: "Minimalist cross-platform modular configuration manager"
        flags: $root_flags
        commands: $commands
    }
    "# yaml-language-server: $schema=https://carapace.sh/schemas/command.json\n" + ($spec | to yaml | str trim --right)
}

# Generate shell completions (RFC-039)
def "main completions" [
    shell: string
] {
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

# Conditionally execute command if watched files change (SDK helper)
def "main onchange" [
    key: string,
    watch: string,
    cmd: string,
    --target: string = ""
] {
    let globs = ($watch | split row "," | each { |g| $g | str trim } | where { |g| $g != "" })
    onchange $key $globs { ^nu -c $cmd } --target=$target
}

# Deep-merge JSON fragment into destination JSON file (SDK helper)
def "main merge-json" [
    src_fragment: string,
    dest_json: string,
    --mode: string = "0600"
] {
    merge-json $src_fragment $dest_json --mode=$mode
}

# Export selected secrets to destination dotenv file (SDK helper)
def "main export-secrets" [
    dest_dotenv: string,
    --keys: string = ""
] {
    let key_list = if ($keys != "") {
        ($keys | split row "," | each { |k| $k | str trim } | where { |k| $k != "" })
    } else {
        []
    }
    export-secrets $dest_dotenv --keys=$key_list
}

# Idempotent link with backup of a real file/directory at dest (SDK helper, RFC-023)
def "main safe-link" [src: string, dest: string] {
    safe-link $src $dest
}
