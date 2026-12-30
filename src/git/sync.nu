# src/git/sync.nu
# Yggdrasil configuration manager — Module updates, copy sync status, and status table

use ../manifest.nu [load-container-settings, load-host-config, load-module-manifest, collect-scope-container-files, resolve-effective-plan]
use ../link.nu [link-target-matches, normalize-case]
use ../state.nu [detect-host-os, load-state]
use ../container.nu [discover-stacks, detect-container-runtime, list-running-projects, container-status-label]
use ../pkg.nu [run-with-timeout]
use ../change_plan.nu [build-change-plan]
use repo.nu [checkout-module-ref]

const GIT_NET_TIMEOUT_SEC = 120

# Update a single Git-managed module (RFC-050): honors pin = true (skip) and ref/rev pins from
# host.toml (checkout-module-ref); otherwise `pull --rebase`.
export def update-module [ygg_home: string, name: string]: nothing -> record {
    let host_cfg = (try { load-host-config $ygg_home } catch { {} })
    let host_mods = ($host_cfg.modules? | default [])
    let mod_cfg = ($host_mods | where name == $name | get -o 0)
    let custom = ($mod_cfg.path? | default "")
    let mod_path = if $custom != "" { $custom } else { ($ygg_home | path join "modules" $name) }
    if not ($mod_path | path exists) {
        return { name: $name, status: "skipped", message: "module directory not found" }
    }

    if (($mod_cfg.pin? | default false) == true) {
        return { name: $name, status: "skipped", message: "module pinned" }
    }
    let pin_ref = ($mod_cfg.ref? | default "")
    let pin_rev = ($mod_cfg.rev? | default "")

    let git_dir = ($mod_path | path join ".git")
    if not ($git_dir | path exists) {
        return { name: $name, status: "skipped", message: "not a git repository" }
    }

    let remotes = (^git -C $mod_path remote | complete).stdout | str trim
    if ($remotes == "") {
        return { name: $name, status: "skipped", message: "no remotes configured" }
    }

    let head_res = (^git -C $mod_path rev-parse HEAD | complete)
    let head_before = ($head_res.stdout | str trim)
    if ($head_res.exit_code != 0) or ($head_before == "") {
        return { name: $name, status: "error", message: $"cannot resolve HEAD \(($head_res.stderr | str trim)\); update skipped" }
    }
    let branch_before = (^git -C $mod_path branch --show-current | complete).stdout | str trim
    # An unreadable status is never "clean": the recovery path below runs reset --hard
    let status_res = (^git -C $mod_path status --porcelain | complete)
    if $status_res.exit_code != 0 {
        return { name: $name, status: "error", message: $"cannot read git status \(($status_res.stderr | str trim)\); update skipped" }
    }
    let is_dirty = (($status_res.stdout | str trim) != "")

    mut stashed = false
    if $is_dirty {
        let stash_res = (^git -C $mod_path stash push -u -m "ygg-update-stash" | complete)
        if $stash_res.exit_code == 0 {
            $stashed = true
        } else {
            # Never touch a dirty tree whose changes could not be stashed (no reset --hard below)
            let reason = ($stash_res.stderr | str trim | lines | first | default "unknown error")
            return { name: $name, status: "error", message: $"cannot stash local changes \(($reason)\); update skipped" }
        }
    }

    let pinned = ($pin_ref != "") or ($pin_rev != "")
    let upd = if $pinned {
        let r = (checkout-module-ref $mod_path $pin_ref $pin_rev)
        { ok: ($r.status == "ok"), stderr: $r.message }
    } else {
        let r = (run-with-timeout ["git" "-C" $mod_path "pull" "--progress" "--rebase"] $GIT_NET_TIMEOUT_SEC --label $"[git] pull ($mod_path | path basename)")
        { ok: ($r.exit_code == 0), stderr: $r.stderr }
    }
    if not $upd.ok {
        # Pull / rebase / checkout failure: restore the previous state
        ^git -C $mod_path rebase --abort | complete | ignore
        if $branch_before != "" {
            ^git -C $mod_path checkout $branch_before | complete | ignore
        } else {
            ^git -C $mod_path checkout --detach $head_before | complete | ignore
        }
        ^git -C $mod_path reset --hard $head_before | complete | ignore
        if $stashed {
            ^git -C $mod_path stash pop | complete | ignore
        }
        return { name: $name, status: (if $pinned { "error" } else { "conflict" }), message: $upd.stderr }
    }

    if $stashed {
        let pop_res = (^git -C $mod_path stash pop | complete)
        if ($pop_res.exit_code != 0) or ($pop_res.stdout | str contains "CONFLICT") {
            # Stash pop conflicted with updated remote commits
            # Reset working directory to head_before (no conflict markers in working tree)
            ^git -C $mod_path reset --hard $head_before | complete | ignore
            # Pop the stash cleanly onto original HEAD
            ^git -C $mod_path stash pop | complete | ignore
            return { name: $name, status: "conflict", message: "Stash pop conflicted with upstream changes" }
        }
    }

    let head_after = (^git -C $mod_path rev-parse HEAD | complete).stdout | str trim
    {
        name: $name,
        status: "ok",
        updated: ($head_before != $head_after),
        head: $head_after
    }
}

# Update all Git modules listed in host.toml (including those with a custom `path`), aborting
# cleanly on conflict (RFC-050)
export def update-modules [ygg_home: string]: nothing -> list<record> {
    let host_cfg = (try { load-host-config $ygg_home } catch { {} })
    mut results = []

    for mod in ($host_cfg.modules? | default []) {
        let mod_name = ($mod.name? | default "")
        if $mod_name == "" {
            continue
        }
        let mod_path = if (($mod.path? | default "") != "") { $mod.path } else { ($ygg_home | path join "modules" $mod_name) }
        if not ($mod_path | path join ".git" | path exists) {
            continue
        }
        let res = (update-module $ygg_home $mod_name)
        $results = ($results | append $res)
    }

    $results
}

# Read-only 3-way status of every tracked copy (RFC-004):
# conflict = both sides differ from each other and from the baseline (or no baseline yet);
# pending_save = changed only on the host; template_modified = a rendered template was edited on the
# host (it never travels back into a module). Rows: { dest, module, status } for those cases.
export def copy-sync-status [state: record]: nothing -> table<dest: string, module: string, status: string> {
    mut rows = []
    for dest in ($state.copies | columns) {
        let entry = ($state.copies | get $dest)
        let src = ($entry.src? | default "")
        let baseline = ($entry.last_synced_hash? | default "")
        if ($src == "") or (($src | path type) != "file") or (($dest | path type) != "file") {
            continue
        }
        let host_hash = (open --raw $dest | hash sha256)
        let mod_hash = (open --raw $src | hash sha256)
        if $host_hash == $mod_hash {
            continue
        }
        let rendered = ($state.templates? | default {} | get -o $dest)
        let is_template = ($rendered != null) and ($rendered.artifact? == $src)
        let status = if $is_template {
            if $host_hash != $baseline { "template_modified" } else { "" }
        } else if ($baseline == "") or (($host_hash != $baseline) and ($mod_hash != $baseline)) {
            "conflict"
        } else if ($host_hash != $baseline) and ($mod_hash == $baseline) {
            "pending_save"
        } else {
            ""
        }
        if $status != "" {
            $rows = ($rows | append { dest: $dest, module: ($entry.module? | default ""), status: $status })
        }
    }
    $rows
}

# True when a state.links entry is really in place (RFC-004): a link/junction must point at its
# source and resolve (a dangling link matches literally); copies only need to exist.
export def link-entry-ok [dest: string, entry: record]: nothing -> bool {
    let t = ($entry.type? | default "symlink")
    if ($t in ["copy", "dir_copy"]) {
        $dest | path exists
    } else {
        (link-target-matches $dest ($entry.src? | default "")) and ($dest | path exists)
    }
}

# Read git branch (or short HEAD) and dirty flag for a module directory.
def module-git-info [mod_path: string, has_git: bool]: nothing -> record<branch: string, dirty: bool> {
    if not (($mod_path | path join ".git" | path exists) and $has_git) {
        return { branch: "", dirty: false }
    }
    let br = (^git -C $mod_path branch --show-current | complete).stdout | str trim
    let branch = if ($br != "") {
        $br
    } else {
        (^git -C $mod_path rev-parse --short HEAD | complete).stdout | str trim
    }
    # read-only report: an unreadable status is shown as dirty (never as a clean tree)
    let st = (^git -C $mod_path status --porcelain | complete)
    let dirty = ($st.exit_code != 0) or (($st.stdout | str trim) != "")
    { branch: $branch, dirty: $dirty }
}

# Return module status summary table:
# name, scopes, path, target, branch, dirty, links_ok, sync_conflicts, pending_save, containers
# With --all, also includes folders in <ygg_home>/modules not listed in host.toml and adds `status` ("enabled" | "disabled").
export def modules-status [ygg_home: string, --all]: nothing -> table {
    let host_cfg = (load-host-config $ygg_home)
    let state = (load-state $ygg_home)
    let sync = (copy-sync-status $state)
    let host_os = (detect-host-os)
    let has_git = (which git | is-not-empty)
    let state_containers = ($state.containers? | default [])
    let cfg_mods = ($host_cfg.modules? | default [])

    # Resolve the full plan once (same read-only pipeline as doctor) for both scoped container stacks
    # and planned link checks; fall back to per-module discovery when any manifest is broken ("?").
    let plan_ctx = (try {
        let plan = (resolve-effective-plan $ygg_home)
        let change = (build-change-plan $ygg_home $plan --state $state)
        let ops = $change.ops
        let target_keys = ($change.resolved.targets? | default [] | each { |t| $"($t.module)\u{0}(normalize-case $t.dest)" })
        let link_issue_mods = ($ops | where { |o|
            ($o.op not-in ["OK", "PRUNE"]) and ($"($o.module)\u{0}(normalize-case $o.dest)" in $target_keys)
        } | get -o module | default [] | uniq)
        { ok: true, containers: ($plan.containers? | default []), link_issue_mods: $link_issue_mods }
    } catch {
        { ok: false, containers: [], link_issue_mods: [] }
    })

    # Reuse plan.containers on the happy path; fall back per module so broken modules still show "?"
    let mod_stacks_list = if $plan_ctx.ok {
        $cfg_mods | each { |mod|
            { ok: true, stacks: ($plan_ctx.containers | where { |st| $st.module == $mod.name }) }
        }
    } else {
        $cfg_mods | each { |mod|
            let name = $mod.name
            let mod_path = if ($mod.path? != null) and ($mod.path != "") {
                $mod.path
            } else {
                ($ygg_home | path join "modules" $name)
            }
            let enabled_flag = (($mod.containers? | default null) == true)
            let active_scopes = ($host_os.auto_scopes | append ($mod.scopes? | default []) | uniq)
            try {
                let manifest = (load-module-manifest $mod_path)
                let scope_files = (collect-scope-container-files $manifest $active_scopes)
                let stacks = (discover-stacks $name $mod_path ($manifest.containers? | default {}) $scope_files
                    | each { |st| $st | upsert enabled $enabled_flag })
                { ok: true, stacks: $stacks }
            } catch {
                { ok: false, stacks: [] }
            }
        }
    }

    let has_enabled_stacks = ($mod_stacks_list | any { |e| $e.ok and ($e.stacks | any { |st| $st.enabled }) })
    let rt = if $has_enabled_stacks {
        detect-container-runtime (load-container-settings $ygg_home)
    } else {
        { runtime: "", status: "no_runtime", detail: "" }
    }
    let running = if ($has_enabled_stacks and $rt.status == "ok") {
        list-running-projects $rt.runtime
    } else {
        []
    }

    mut rows = []
    mut enabled_paths = []

    for it in ($cfg_mods | enumerate) {
        let mod = $it.item
        let mod_entry = ($mod_stacks_list | get $it.index)
        let name = $mod.name
        let scopes = ($mod.scopes? | default [])
        let mod_path = if ($mod.path? != null) and ($mod.path != "") {
            $mod.path
        } else {
            ($ygg_home | path join "modules" $name)
        }
        # Resolved location (worktree vs main checkout); the literal path when it does not resolve
        let target = (try { $mod_path | path expand } catch { $mod_path })
        $enabled_paths = ($enabled_paths | append (normalize-case $mod_path) | append (normalize-case $target))

        let git_info = (module-git-info $mod_path $has_git)

        let mod_links = ($state.links | columns | where { |k| (($state.links | get $k | get -o module) == $name) })
        let state_links_ok = ($mod_links | all { |dest| link-entry-ok $dest ($state.links | get $dest) })
        let links_ok = ($state_links_ok and ($name not-in $plan_ctx.link_issue_mods))
        let mod_sync = ($sync | where { |r| $r.module == $name })
        let containers_col = if (not $mod_entry.ok) {
            "?"
        } else {
            container-status-label $mod_entry.stacks $state_containers $rt $running
        }

        let base_row = {
            name: $name,
            scopes: $scopes,
            path: $mod_path,
            target: $target,
            branch: $git_info.branch,
            dirty: $git_info.dirty,
            links_ok: $links_ok,
            sync_conflicts: ($mod_sync | where { |r| $r.status in ["conflict", "template_modified"] } | length),
            pending_save: ($mod_sync | where { |r| $r.status == "pending_save" } | length),
            containers: $containers_col
        }
        $rows = ($rows | append (if $all { $base_row | insert status "enabled" } else { $base_row }))
    }

    if $all {
        let known_paths = ($enabled_paths | uniq)
        let modules_dir = ($ygg_home | path join "modules")
        let entries = (try { ls -a $modules_dir } catch { [] })
        let disabled_rows = ($entries
            | where { |it| (($it.name | path basename) not-in [".", "..", ".git"]) and ($it.type in ["dir", "symlink"]) }
            | each { |it|
                let target = (try { $it.name | path expand } catch { $it.name })
                { name: ($it.name | path basename), path: $it.name, target: $target, type: $it.type }
            }
            | where { |it|
                let is_dir = ($it.type == "dir") or (try { ($it.target | path type) == "dir" } catch { false })
                $is_dir and ((normalize-case $it.path) not-in $known_paths) and ((normalize-case $it.target) not-in $known_paths)
            }
            | sort-by { |it| $it.name | str lowercase }
            | each { |it|
                let git_info = (module-git-info $it.path $has_git)
                {
                    name: $it.name,
                    scopes: [],
                    path: $it.path,
                    target: $it.target,
                    branch: $git_info.branch,
                    dirty: $git_info.dirty,
                    links_ok: null,
                    sync_conflicts: 0,
                    pending_save: 0,
                    containers: "-",
                    status: "disabled"
                }
            })
        $rows = ($rows | append $disabled_rows)
    }

    $rows
}

# Display form of a module location: relative inside any of `modules_dirs`, "~/..." under the
# user home, otherwise unchanged
def short-module-path [p: string, modules_dirs: list<string>, user_home: string]: nothing -> string {
    for dir in $modules_dirs {
        let rel = (try { $p | path relative-to $dir } catch { "" })
        if $rel != "" { return $rel }
    }
    let rel = (try { $p | path relative-to $user_home } catch { "" })
    if $rel != "" { "~" | path join $rel } else { $p }
}

# Narrow modules-status rows for the terminal table (--json keeps full paths): short `path`,
# and `target` is "-" when it is the same location
export def status-table-rows [rows: table, ygg_home: string]: nothing -> table {
    let modules_dir = ($ygg_home | path join "modules")
    # targets are resolved paths, so a symlinked ygg home has to match in both forms
    let modules_dirs = ([$modules_dir, ($modules_dir | path expand)] | uniq)
    let user_home = ("~" | path expand)
    $rows | each { |row|
        let path = (short-module-path $row.path $modules_dirs $user_home)
        let target = (short-module-path $row.target $modules_dirs $user_home)
        $row | update path $path | update target (if $target == $path { "-" } else { $target })
    }
}
