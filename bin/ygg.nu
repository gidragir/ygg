#!/usr/bin/env nu
# bin/ygg.nu — Yggdrasil CLI Router (thin routing to src/cli/)

use ../src/cli/mod.nu *

const YGG_VERSION = "0.4.0"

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
    print "      [--pkg <m1,m2>] [--pkg-timeout <sec>] [--refresh-packages] [--skip-packages] [--prune-packages] [--force-system-prune] [--no-lock] [--locked] [--timing] [--refresh-secrets]"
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
    print "  ygg fetch-github-release <repo>          Download one release asset (--asset-pattern, --dest, --tag; archive replaces --dest, old content backed up)"
    print "  ygg ensure-file-lines <path>             Add missing lines to a config section (--header, --lines JSON)"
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
    cmd-init $env.PWD ($name | default "") --os $os --in-modules=$in_modules --git=$git --register=$register --templates=$templates --ai-skills=$ai_skills --dry-run=$dry_run --no-lock=$no_lock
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
    cmd-add $source --scope $scope --dry-run=$dry_run --force=$force --skip-packages=$skip_packages --pkg $pkg --pkg-timeout $pkg_timeout --refresh-packages=$refresh_packages --containers=$containers --no-containers=$no_containers --sandbox $sandbox --no-lock=$no_lock
}

# Remove a module and unlink its managed files
def "main remove" [
    name: string, # Module name
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --no-lock # Do not take the host lock
] {
    cmd-remove $name --sandbox $sandbox --no-lock=$no_lock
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
    --timing, # Print per-phase timing breakdown to stderr (also enabled by YGG_TIMING=1)
    --refresh-secrets, # Re-read external secrets and re-decrypt files
    ...modules: string # Modules for --containers / --no-containers
] {
    cmd-apply $modules --dry-run=$dry_run --force=$force --all=$all --skip-packages=$skip_packages --pkg $pkg --pkg-timeout $pkg_timeout --refresh-packages=$refresh_packages --sandbox $sandbox --no-lock=$no_lock --locked=$locked --prune-packages=$prune_packages --force-system-prune=$force_system_prune --containers=$containers --no-containers=$no_containers --timing=$timing --refresh-secrets=$refresh_secrets
}

# Upgrade container stacks: pull -> build -> down -> up
def "main upgrade" [
    ...modules: string, # Modules (default: all with enabled containers)
    --containers, # Upgrade compose stacks
    --dry-run (-n), # Show the commands without running them
    --no-lock, # Do not take the host lock
    --sandbox: string = "" # Use this directory as HOME instead of the real one
] {
    cmd-upgrade $modules --containers=$containers --dry-run=$dry_run --no-lock=$no_lock --sandbox $sandbox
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
    let code = (cmd-diff $modules --force=$force --all=$all --skip-packages=$skip_packages --pkg $pkg --refresh-packages=$refresh_packages --sandbox $sandbox --locked=$locked --prune-packages=$prune_packages --force-system-prune=$force_system_prune --containers=$containers --no-containers=$no_containers)
    if $code != 0 {
        exit $code
    }
}

# Update git modules via rebase and apply if clean
def "main update" [
    --no-lock # Do not take the host lock
] {
    cmd-update --no-lock=$no_lock
}

# Pin a module to a tag, branch, or commit SHA in host.toml and apply
def "main pin" [
    module: string, # Module name from host.toml
    target: string, # Tag, branch name, or commit SHA to pin
    --dry-run (-n), # Show what would change without modifying anything
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --no-lock # Do not take the host lock
] {
    cmd-pin $module $target --dry-run=$dry_run --sandbox $sandbox --no-lock=$no_lock
}

# Clear a module pin/ref/rev in host.toml and apply
def "main unpin" [
    module: string, # Module name from host.toml
    --dry-run (-n), # Show what would change without modifying anything
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --no-lock # Do not take the host lock
] {
    cmd-unpin $module --dry-run=$dry_run --sandbox $sandbox --no-lock=$no_lock
}

# List release tags of a module (local tags after fetch)
def "main versions" [
    module: string, # Module name from host.toml
    --json # Print result as JSON
] {
    cmd-versions $module --json=$json
}

# Roll back module(s) to commits recorded before the last ygg update
def "main rollback" [
    module?: string, # Optional module name (default: all modules in snapshot)
    --dry-run (-n), # Show planned commit rollbacks without modifying anything
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --no-lock # Do not take the host lock
] {
    cmd-rollback ($module | default "") --dry-run=$dry_run --sandbox $sandbox --no-lock=$no_lock
}

# Update the ygg engine checkout to the latest stable release or the tip of main
def "main self-update" [
    --channel: string = "stable", # Release channel: stable (latest v<semver> tag) or main (tip of main)
    --check, # Only report whether a newer stable release exists; change nothing
    --no-lock # Do not take the host lock
] {
    let engine_dir = ($env.FILE_PWD? | default "." | path dirname)
    cmd-self-update $engine_dir --channel $channel --check=$check --no-lock=$no_lock
}

# Save reverse-copied files back to their source modules
def "main save" [
    --sandbox: string = "", # Use this directory as HOME instead of the real one
    --force, # Overwrite the module copy with the host version on conflict
    --no-lock # Do not take the host lock
] {
    cmd-save --sandbox $sandbox --force=$force --no-lock=$no_lock
}

# Clean old backups and orphaned state hashes (RFC-028)
def "main clean" [
    --backups, # Clean only old backups
    --hashes, # Clean only orphaned state hashes
    --dry-run, # Show what would be removed without deleting
    --no-lock # Do not take the host lock
] {
    cmd-clean --backups=$backups --hashes=$hashes --dry-run=$dry_run --no-lock=$no_lock
}

# Display module sync and git status table (--all: include unlisted folders in ~/.ygg/modules; --json: all columns with full paths)
def "main status" [
    --all # Include folders in ~/.ygg/modules not listed in host.toml (marked as disabled)
    --json # Print the table as JSON
] {
    cmd-status --all=$all --json=$json
}

# Display secrets.toml status and variables expected by enabled modules (read-only; never prints secret values)
def "main secrets" [
    --json # Print secrets status as JSON
] {
    cmd-secrets --json=$json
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
    let code = (cmd-doctor --json=$json --fix=$fix --yes=$yes --ack-shadow=$ack_shadow --sandbox $sandbox)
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
    let src_dir = if ($env.FILE_PWD? != null) {
        let candidate = ($env.FILE_PWD | path dirname | path join "src")
        if ($candidate | path type) == "dir" { $candidate } else { "" }
    } else {
        ""
    }
    let code = (cmd-lint $path $src_dir --packages=$packages --os $os --json=$json)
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
    cmd-complete $kind --json=$json --sandbox $sandbox
}

# Generate shell completions (RFC-039)
def "main completions" [
    shell: string
] {
    cmd-completions $shell
}

# Conditionally execute command if watched files change (SDK helper)
def "main onchange" [
    key: string,
    watch: string,
    cmd: string,
    --target: string = ""
] {
    cmd-onchange $key $watch $cmd --target $target
}

# Deep-merge JSON fragment into destination JSON file (SDK helper)
def "main merge-json" [
    src_fragment: string,
    dest_json: string,
    --mode: string = "0600"
] {
    cmd-merge-json $src_fragment $dest_json --mode $mode
}

# Export selected secrets to destination dotenv file (SDK helper)
def "main export-secrets" [
    dest_dotenv: string,
    --keys: string = ""
] {
    cmd-export-secrets $dest_dotenv --keys $keys
}

# Idempotent link with backup of a real file/directory at dest (SDK helper, RFC-023)
def "main safe-link" [src: string, dest: string] {
    cmd-safe-link $src $dest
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
    cmd-fetch-archive $url $dest --version $version --sha256 $sha256 --subpath $subpath --force=$force --dry-run=$dry_run
}

# Download one GitHub release asset into a directory, backing up a dest an archive replaces (SDK helper)
def "main fetch-github-release" [
    repo: string,
    --asset-pattern: string = "",
    --dest: string = "",
    --tag: string = ""
] {
    cmd-fetch-github-release $repo --asset-pattern $asset_pattern --dest $dest --tag $tag
}

# Add missing lines to a section of a config file (SDK helper)
def "main ensure-file-lines" [
    path: string,
    --header: string = "",
    --lines: string = "[]" # JSON array of strings
] {
    cmd-ensure-file-lines $path --header $header --lines $lines
}
