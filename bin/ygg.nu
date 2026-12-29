#!/usr/bin/env nu
# bin/ygg.nu — Yggdrasil CLI Router

use ../src *
use ../src/lint.nu [run-lint]

const YGG_VERSION = "0.4.0"

# Compute CLI exit code for structured report commands (doctor, lint)
def report-exit-code [report: list, manifest_checks: list<string>]: nothing -> int {
    if ($report | any { |r| ($r.severity == "error") and ($r.check in $manifest_checks) }) {
        3
    } else if ($report | any { |r| $r.severity in ["error", "warn"] }) {
        2
    } else {
        0
    }
}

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

# Yggdrasil (ygg) — Minimalist cross-platform modular configuration manager
#
# Exit codes (diff, doctor, lint):
#   0  Clean (no drift, errors, or warnings; info findings allowed)
#   1  Runtime / internal error
#   2  Drift detected (diff) or warnings/findings reported (doctor, lint)
#   3  Manifest parse/schema error or preflight failure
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
    print "  ygg init [name] [--os <os_list>] [--in-modules] [--git] [--register] [--templates] [--ai-skills] [--dry-run] [--no-lock]  Initialize a new module"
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
    print "  ygg doctor [--json] [--fix] [-y] [--ack-shadow]  Host audit & self-healing"
    print "  ygg lint [path] [--packages] [--os <os>] [--json]  Validate module manifest, links, scopes and setup"
    print "  ygg self-update [--channel <c>] [--check] [--no-lock]  Update the ygg engine to the latest release (or main)"
    print "  ygg completions <shell>                  Generate shell completions (nu, zsh, bash, fish, ps1, carapace)"
    print "  ygg version                              Print version (also --version / -v)"
    print ""
    print "Exit codes (diff, doctor, lint):"
    print "  0  Clean (no drift, errors, or warnings; info findings allowed)"
    print "  1  Runtime / internal error"
    print "  2  Drift detected (diff) or warnings/findings reported (doctor, lint)"
    print "  3  Manifest parse/schema error or preflight failure"
    print ""
    print "SDK Subcommands (for setup.nu scripts):"
    print "  ygg onchange <key> <watch> <cmd>         Conditionally run command if watched files change"
    print "  ygg merge-json <fragment> <target>       Deep-merge JSON fragment into target file"
    print "  ygg export-secrets <dotenv>              Export selected secrets to environment dotenv"
    print "  ygg safe-link <src> <dest>               Link dest to src, backing up a real file/dir at dest"
    print "  ygg fetch-archive <url> <dest>           Download and extract archive with version/sha256/subpath"
}

# Initialize a new module (in the current directory or under YGG_HOME/modules with --in-modules)
def "main init" [
    name?: string,
    --os: string = "linux", # Comma-separated target OS list for the new module (default: linux)
    --in-modules, # Create module directory under YGG_HOME/modules/<name>
    --git, # Initialize a git repository in the module directory
    --register, # Register the module in host.toml
    --templates, # Scaffold stub links.toml, packages.toml, and AGENTS.md
    --ai-skills, # Create .agents/skills/ygg-module/SKILL.md and links for AI agents
    --dry-run (-n), # Show planned actions without creating files, dirs, git repo, or editing host.toml
    --no-lock # Do not take the host lock when registering in host.toml
] {
    if ($in_modules or $register) {
        assert-sandbox-home ""
    }
    let ygg_home = (get-ygg-home)
    init-module $ygg_home $env.PWD ($name | default "") --os $os --in-modules=$in_modules --git=$git --register=$register --templates=$templates --ai-skills=$ai_skills --dry-run=$dry_run --no-lock=$no_lock | ignore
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

# Show planned changes across all modules without modifying the filesystem
# Exit codes: 0 clean, 1 runtime error, 2 drift detected, 3 manifest/preflight error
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
            exit 3
        }
        let targets = (resolve-container-targets $base_res.plan $modules $mode)
        if $containers { $ctr_enable = $targets } else { $ctr_disable = $targets }
    }
    let res = (apply-plan --dry-run --force=$force --all=$all --skip-packages=$skip_packages --pkg=$pkg --refresh-packages=$refresh_packages --sandbox=$sandbox --locked=$locked --prune-packages=$prune_packages --force-system-prune=$force_system_prune --containers-enable=$ctr_enable --containers-disable=$ctr_disable --return-status)
    if ($res.error? | default "") != "" {
        print -e $"Error: ($res.error)"
    }
    if ($res.exit_code? | default 0) != 0 {
        exit $res.exit_code
    }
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

# Host audit (RFC-017) & self-healing (RFC-038): prints findings and a summary
# Exit codes: 0 clean, 1 runtime error, 2 findings/warnings, 3 manifest/preflight error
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
    let code = (report-exit-code $report ["plan"])
    if $code != 0 {
        exit $code
    }
}

# Validate a module directory (manifest, links, scopes, setup, compose, optional packages) without mutating host state
# Exit codes: 0 clean, 1 runtime error, 2 findings/warnings, 3 manifest/preflight error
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
    let code = (report-exit-code $report ["schema", "plan"])
    if $code != 0 {
        exit $code
    }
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

# Download and extract an archive with optional version marker, sha256 check, and subpath (SDK helper)
def "main fetch-archive" [
    url: string,
    dest: string,
    --version: string = "",
    --sha256: string = "",
    --subpath: string = "",
    --force,
    --dry-run
] {
    fetch-archive $url $dest --version=$version --sha256=$sha256 --subpath=$subpath --force=$force --dry-run=$dry_run
}
