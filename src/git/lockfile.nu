# src/git/lockfile.nu
# Yggdrasil configuration manager — ygg.lock generation, verification, snapshots, and rollback

use ../manifest.nu [load-host-config]
use ../link.nu [is-link-or-junction]
use ../state.nu [atomic-save, new-backup-id]
use repo.nu [resolve-default-branch]

# Strip embedded HTTP/HTTPS credentials (user:pass@ or token@) before persisting remote URLs in lockfiles.
def sanitize-remote-url [url: string]: nothing -> string {
    if ($url | str starts-with "https://") or ($url | str starts-with "http://") {
        $url | str replace --regex '^(https?://)[^/@]+@' '$1'
    } else {
        $url
    }
}

# Resolve HEAD commit SHA in pure Nu for normal branches and detached HEAD.
# Reads loose refs, then packed-refs; falls back to `git -C $mod_dir rev-parse HEAD`
# for worktrees/submodules (.git file) and anything the files do not answer.
def read-git-head [mod_dir: string]: nothing -> string {
    let git_entry = ($mod_dir | path join ".git")
    if (($git_entry | path type) == "dir") {
        let head_file = ($git_entry | path join "HEAD")
        if (($head_file | path type) == "file") {
            let head_raw = (try { open --raw $head_file | str trim } catch { "" })
            if ($head_raw | str starts-with "ref: ") {
                let ref_rel = ($head_raw | str substring 5.. | str trim)
                let loose_ref = ($ref_rel | split row "/" | reduce -f $git_entry { |seg, acc| $acc | path join $seg })
                if (($loose_ref | path type) == "file") {
                    let sha = (try { open --raw $loose_ref | str trim } catch { "" })
                    if ($sha =~ '^[0-9a-fA-F]{40,64}$') {
                        return $sha
                    }
                } else {
                    let packed = ($git_entry | path join "packed-refs")
                    if (($packed | path type) == "file") {
                        let hit = (try {
                            open --raw $packed | lines | parse "{sha} {ref}" | where ref == $ref_rel | get -o 0.sha
                        } catch { null })
                        if ($hit != null) and ($hit =~ '^[0-9a-fA-F]{40,64}$') {
                            return $hit
                        }
                    }
                }
            } else if ($head_raw =~ '^[0-9a-fA-F]{40,64}$') {
                return $head_raw
            }
        }
    }

    let commit_res = (^git -C $mod_dir rev-parse HEAD | complete)
    if $commit_res.exit_code != 0 {
        return ""
    }
    $commit_res.stdout | str trim
}

# Git modules of a plan with their HEAD commits (the set recorded in ygg.lock)
def git-module-heads [ygg_home: string, modules: list<record>]: nothing -> list<record> {
    mut heads = []
    for mod in $modules {
        let mod_name = ($mod.name? | default "")
        if $mod_name == "" {
            continue
        }
        let custom_dir = ($mod.dir? | default ($mod.path? | default ""))
        let mod_dir = if ($custom_dir != "") {
            $custom_dir
        } else {
            ($ygg_home | path join "modules" $mod_name)
        }

        if not ($mod_dir | path join ".git" | path exists) {
            continue
        }

        let commit = (read-git-head $mod_dir)
        if ($commit == "") {
            continue
        }
        $heads = ($heads | append { name: $mod_name, dir: $mod_dir, commit: $commit })
    }
    $heads
}

# Build lock data record ({ version: 1, modules: [...] }) from plan or host.toml module entries
def build-ygg-lock-data [
    ygg_home: string,
    modules: list<record>,
    --existing: list<record> = []
]: nothing -> record {
    mut locked_mods = []

    for head in (git-module-heads $ygg_home $modules) {
        let mod_name = $head.name
        let mod_dir = $head.dir
        let commit = $head.commit

        let remote_res = (^git -C $mod_dir remote get-url origin | complete)
        let source = if $remote_res.exit_code == 0 {
            sanitize-remote-url ($remote_res.stdout | str trim)
        } else {
            ""
        }

        # Reuse cached commit timestamp when commit SHA is unchanged (commit date is immutable)
        let prev = ($existing | where name == $mod_name | get -o 0)
        let cached_ts = if ($prev != null) and (($prev.commit? | default "") == $commit) {
            $prev.timestamp? | default ""
        } else {
            ""
        }
        let timestamp = if ($cached_ts != "") {
            $cached_ts
        } else {
            # Commit date keeps the lock byte-stable across applies (RFC-050)
            let ts_res = (^git -C $mod_dir show -s --format=%cI HEAD | complete)
            if $ts_res.exit_code == 0 { $ts_res.stdout | str trim } else { "" }
        }

        $locked_mods = ($locked_mods | append {
            name: $mod_name,
            source: $source,
            commit: $commit,
            timestamp: $timestamp
        })
    }

    {
        version: 1,
        modules: ($locked_mods | sort-by name)
    }
}

# Capture current HEAD commits of all registered Git modules (for pre-update lock snapshots)
export def capture-lock-snapshot-data [ygg_home: string]: nothing -> record {
    let host_cfg = (try { load-host-config $ygg_home } catch { { modules: [] } })
    build-ygg-lock-data $ygg_home ($host_cfg.modules? | default [])
}

# Return lockfile snapshot entries under .state/lock-history/, newest first
def lock-history-files [ygg_home: string]: nothing -> list<record> {
    let hist_dir = ($ygg_home | path join ".state" "lock-history")
    if (($hist_dir | path type) != "dir") {
        return []
    }
    try {
        ls $hist_dir | where { |f| ($f.type == "file") and ($f.name | str ends-with ".toml") } | sort-by name --reverse
    } catch { [] }
}

# Persist a lock snapshot under .state/lock-history/ and prune snapshots older than max_count
export def save-lock-snapshot [
    ygg_home: string,
    lock_data: record,
    --max-count: int = 20
]: nothing -> string {
    if (($lock_data.modules? | default []) | is-empty) {
        return ""
    }
    let hist_dir = ($ygg_home | path join ".state" "lock-history")
    if not ($hist_dir | path exists) {
        mkdir $hist_dir
    }
    let base_id = (new-backup-id)
    mut snap_path = ($hist_dir | path join $"($base_id).toml")
    mut suffix = 1
    while (($snap_path | path type) != null) {
        $snap_path = ($hist_dir | path join $"($base_id)_($suffix).toml")
        $suffix += 1
    }
    let content = $"# ygg.lock snapshot — generated automatically before ygg update\n\n($lock_data | to toml)"
    atomic-save $snap_path $content

    if $max_count > 0 {
        let files = (lock-history-files $ygg_home)
        if ($files | length) > $max_count {
            for old in ($files | skip $max_count) {
                rm -f $old.name
            }
        }
    }
    $snap_path
}

# List saved lockfile snapshots newest-first ({ id, path, modules })
export def list-lock-snapshots [ygg_home: string]: nothing -> list<record> {
    lock-history-files $ygg_home | each { |f|
        let id = ($f.name | path basename | str replace --regex '\.toml$' '')
        let parsed = (try { open --raw $f.name | from toml } catch { { modules: [] } })
        {
            id: $id,
            path: $f.name,
            modules: ($parsed.modules? | default ($parsed.module? | default []))
        }
    }
}

# Roll back all registered modules (or a single module) to commits recorded in the newest
# .state/lock-history/ snapshot. Validates clean trees and commit existence before mutating.
export def rollback-modules [
    ygg_home: string,
    --module: string = "",
    --dry-run
]: nothing -> record<snapshot_id: string, rolled_back: list<record>, skipped: list<string>, warnings: list<string>> {
    let snapshots = (list-lock-snapshots $ygg_home)
    if ($snapshots | is-empty) {
        error make { msg: "No lockfile snapshot history found in '.state/lock-history'. Run 'ygg update' first." }
    }
    let snap = ($snapshots | first)
    let snap_mods = $snap.modules
    let host_cfg = (load-host-config $ygg_home)
    let host_mods = ($host_cfg.modules? | default [])

    let targets = if ($module != "") {
        let entry = ($snap_mods | where name == $module | get -o 0)
        if ($entry == null) {
            error make { msg: $"Module '($module)' not found in latest lock snapshot '($snap.id)'" }
        }
        [$entry]
    } else {
        $snap_mods
    }

    mut warnings = []
    mut skipped = []
    mut plan_ops = []

    for entry in $targets {
        let name = ($entry.name? | default "")
        let target_commit = ($entry.commit? | default "" | str trim)
        if ($name == "") {
            continue
        }
        let mod_cfg = ($host_mods | where name == $name | get -o 0)
        if ($mod_cfg == null) {
            if ($module != "") {
                error make { msg: $"Module '($name)' is not registered in host.toml" }
            }
            $warnings = ($warnings | append $"skipping '($name)' from snapshot \(not registered in host.toml\)")
            continue
        }
        let custom = ($mod_cfg.path? | default "")
        let mod_path = if ($custom != "") { $custom } else { ($ygg_home | path join "modules" $name) }
        if (is-link-or-junction $mod_path) {
            if ($module == "") {
                $warnings = ($warnings | append $"skipping '($name)' \(local link/junction dev module\)")
                continue
            }
            $warnings = ($warnings | append $"module '($name)' is a local link/junction dev module")
        }
        if not ($mod_path | path join ".git" | path exists) {
            if ($module != "") {
                error make { msg: $"Module '($name)' is not a git repository at '($mod_path)'" }
            }
            $warnings = ($warnings | append $"skipping '($name)' \(not a git repository at '($mod_path)'\)")
            continue
        }
        if ($target_commit == "") or ($target_commit | str starts-with "-") {
            error make { msg: $"Invalid commit '($target_commit)' for module '($name)' in snapshot '($snap.id)'" }
        }
        let dirty = (^git -C $mod_path status --porcelain | complete)
        if ($dirty.exit_code != 0) or ($dirty.stdout | str trim | is-not-empty) {
            error make { msg: $"Cannot rollback module '($name)': directory has uncommitted changes in '($mod_path)'" }
        }
        let exists_res = (^git -C $mod_path cat-file -e $"($target_commit)^{commit}" | complete)
        if $exists_res.exit_code != 0 {
            error make { msg: $"Cannot rollback module '($name)': commit '($target_commit)' not found in '($mod_path)'" }
        }
        let head = (read-git-head $mod_path)
        if $head == $target_commit {
            $skipped = ($skipped | append $name)
            continue
        }
        let has_pin = (
            (($mod_cfg.pin? | default false) == true)
            or (($mod_cfg.ref? | default "") != "")
            or (($mod_cfg.rev? | default "") != "")
        )
        if $has_pin {
            $warnings = ($warnings | append $"module '($name)' still has a pin in host.toml; the next 'ygg update' will move HEAD back to it")
        }
        let branch_before = (^git -C $mod_path branch --show-current | complete).stdout | str trim
        let default_branch = (resolve-default-branch $mod_path)
        let matches_origin_tip = (
            (not $has_pin)
            and ($default_branch != "")
            and (((^git -C $mod_path rev-parse --verify --quiet $"refs/remotes/origin/($default_branch)" | complete).stdout | str trim) == $target_commit)
        )
        let checkout_branch = if $matches_origin_tip { $default_branch } else { "" }
        $plan_ops = ($plan_ops | append {
            name: $name,
            mod_path: $mod_path,
            from: $head,
            to: $target_commit,
            branch_before: $branch_before,
            checkout_branch: $checkout_branch
        })
    }

    if $dry_run {
        return {
            snapshot_id: $snap.id,
            rolled_back: ($plan_ops | select name from to),
            skipped: $skipped,
            warnings: $warnings
        }
    }

    mut done = []
    for op in $plan_ops {
        let res = if ($op.checkout_branch != "") {
            ^git -C $op.mod_path checkout $op.checkout_branch | complete
        } else {
            ^git -C $op.mod_path checkout --detach $op.to | complete
        }
        if $res.exit_code != 0 {
            # Best-effort restore previously moved modules so rollback stays consistent
            for prev in $done {
                if ($prev.branch_before != "") {
                    ^git -C $prev.mod_path checkout $prev.branch_before | complete | ignore
                } else {
                    ^git -C $prev.mod_path checkout --detach $prev.from | complete | ignore
                }
            }
            error make { msg: $"Failed to rollback module '($op.name)' to '($op.to)': ($res.stderr | str trim)" }
        }
        if ($op.checkout_branch == "") {
            $warnings = ($warnings | append $"module '($op.name)' rolled back to detached HEAD; run 'ygg unpin ($op.name)' or switch to a branch before 'ygg update'")
        }
        $done = ($done | append $op)
    }

    {
        snapshot_id: $snap.id,
        rolled_back: ($done | select name from to),
        skipped: $skipped,
        warnings: $warnings
    }
}

# Generate or update ygg.lock fixing exact commits of all Git modules in plan (RFC-032)
export def generate-ygg-lock [ygg_home: string, plan: record]: nothing -> record {
    let lock_file = ($ygg_home | path join "ygg.lock")
    let existing_raw = if (($lock_file | path type) == "file") {
        try { open --raw $lock_file } catch { "" }
    } else {
        ""
    }
    let existing_mods = if ($existing_raw != "") {
        try {
            let parsed = ($existing_raw | str replace --all "\r\n" "\n" | from toml)
            $parsed.modules? | default ($parsed.module? | default [])
        } catch { [] }
    } else {
        []
    }

    let lock_data = (build-ygg-lock-data $ygg_home ($plan.modules? | default []) --existing $existing_mods)
    let content = $"# ygg.lock — generated automatically, do not edit\n\n($lock_data | to toml)"
    let unchanged = (($lock_file | path type) == "file") and ($existing_raw == $content)
    if not $unchanged {
        let tmp_file = $"($lock_file).tmp"
        $content | save -f $tmp_file
        mv -f $tmp_file $lock_file
    }

    $lock_data
}

# True when ygg.lock records exactly the plan's Git modules at their current HEADs.
# Read-only; spawns git only where the .git files are not enough.
export def ygg-lock-current [ygg_home: string, plan: record]: nothing -> bool {
    let lock_file = ($ygg_home | path join "ygg.lock")
    if (($lock_file | path type) != "file") {
        return false
    }
    let locked = (try {
        let parsed = (open --raw $lock_file | str replace --all "\r\n" "\n" | from toml)
        $parsed.modules? | default ($parsed.module? | default [])
        | each { |m| $"($m.name)@($m.commit)" }
        | sort
    } catch { null })
    if $locked == null {
        return false
    }
    let current = (git-module-heads $ygg_home ($plan.modules? | default []) | each { |m| $"($m.name)@($m.commit)" } | sort)
    $current == $locked
}

# Verify that all Git modules in plan match commits recorded in ygg.lock (RFC-032)
export def verify-ygg-lock [ygg_home: string, plan: record]: nothing -> list<string> {
    let lock_file = ($ygg_home | path join "ygg.lock")
    if not ($lock_file | path exists) {
        return [$"Lockfile not found at '($lock_file)'. Run 'ygg apply' first to generate ygg.lock."]
    }

    let lock = (try { open --raw $lock_file | from toml } catch { |e| return [$"Failed to parse '($lock_file)': ($e.msg)"] })
    let locked_mods = ($lock.modules? | default ($lock.module? | default []))

    let plan_mods = ($plan.modules? | default [])
    mut errors = []

    for mod in $plan_mods {
        let mod_name = $mod.name
        let mod_dir = if ($mod.dir? != null) and ($mod.dir != "") {
            $mod.dir
        } else {
            ($ygg_home | path join "modules" $mod_name)
        }

        let git_dir = ($mod_dir | path join ".git")
        if not ($git_dir | path exists) {
            continue
        }

        let current_commit = (read-git-head $mod_dir)
        if ($current_commit == "") {
            $errors = ($errors | append $"Failed to get HEAD commit for module '($mod_name)'")
            continue
        }
        let locked = ($locked_mods | where name == $mod_name | get -o 0)

        if ($locked == null) {
            $errors = ($errors | append $"Module '($mod_name)' is not locked in '($lock_file)'")
        } else if ($locked.commit? | default "") != $current_commit {
            $errors = ($errors | append $"Module '($mod_name)' commit mismatch: expected ($locked.commit? | default ''), found ($current_commit)")
        }

        let dirty_res = (^git -C $mod_dir status --porcelain | complete)
        if $dirty_res.exit_code != 0 {
            $errors = ($errors | append $"Module '($mod_name)' git status failed: ($dirty_res.stderr | str trim)")
        } else if ($dirty_res.stdout | str trim | is-not-empty) {
            $errors = ($errors | append $"Module '($mod_name)' has uncommitted changes")
        }
    }

    $errors
}
