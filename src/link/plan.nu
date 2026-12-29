# src/link/plan.nu
# Operation planning (RFC-011), directory shadowing (RFC-021), service tree parsing (RFC-055), and preflight checks (RFC-020)

use ../state.nu [load-state, fs-windows, has-wildcard]
use ../env.nu [validate-secret-providers, load-secrets-env]
use ../container.nu [check-container-stacks]
use ../engine.nu [check-min-ygg]
use primitives.nu [is-link-or-junction, normalize-case, link-literal-target, link-target-matches]
use copy.nu [plan-copy-sync, copy-prune-detail]
export use resolve.nu [resolve-link-targets, report-collisions, winning-templates]

# Read-only classification of a stale state.links entry: unlink | backup_dir_copy | rm_unchanged_copy |
# backup_edited_copy | forget (record only, nothing on disk is touched)
def link-prune-detail [state: record, dest: string, entry: record]: nothing -> string {
    if (is-link-or-junction $dest) {
        return "unlink"
    }
    let t = ($entry.type? | default "")
    if ($t == "dir_copy") and (($dest | path type) == "dir") {
        return "backup_dir_copy"
    }
    if ($t == "copy") {
        let last = (($state.copies | get -o $dest).last_synced_hash? | default "")
        return (copy-prune-detail $dest $last)
    }
    "forget"
}

# Expand [save] targets with wildcard destinations into concrete files (template targets are literal)
def expand-save-targets [save_targets: list]: nothing -> list {
    $save_targets | each { |s|
        let matches = if (($s.origin? | default "") != "template") and (has-wildcard $s.dest) { glob ($s.dest | str replace --all '\' '/') } else { [$s.dest] }
        $matches | each { |d| $s | merge { dest: $d } }
    } | flatten
}

# Extract the module name (preserving original casing) when `target_path` lies strictly inside `modules_dir/*`; "" otherwise.
def module-owner-from-target [target_path: string, modules_dir: string, sep: string]: nothing -> string {
    if ($target_path == "") or (has-wildcard $target_path) {
        return ""
    }
    let clean_path = { |p: string|
        if ($nu.os-info.family == "windows") {
            $p | str replace --regex '^\\\\\?\\(UNC\\)?' '' | str replace -a "/" "\\" | str trim -r -c "\\"
        } else {
            $p | str trim -r -c "/"
        }
    }
    let mod_root_raw = (do $clean_path ($modules_dir | path expand -n))
    let target_raw = (do $clean_path ($target_path | path expand -n))
    let prefix = ((normalize-case $mod_root_raw) + $sep)
    let tn = (normalize-case $target_raw)
    if not ($tn | str starts-with $prefix) {
        return ""
    }
    let root_segs = ($mod_root_raw | split row $sep | length)
    let target_segs = ($target_raw | split row $sep)
    if ($target_segs | length) <= $root_segs {
        return ""
    }
    $target_segs | get -o $root_segs | default ""
}

# Module name owning the symlink/junction `dest` when it points inside `$ygg_home/modules/*`; "" otherwise.
# Uses `is-link-or-junction` so NTFS junctions on Windows non-admin are recognized, and tries builtin
# `path expand` before `link-literal-target` (ADR-04: avoid spawning PowerShell on live junctions).
def link-module-owner [ygg_home: string, dest: string]: nothing -> string {
    if not (is-link-or-junction $dest) {
        return ""
    }
    let modules_dir = ($ygg_home | path join "modules")
    let sep = if ($nu.os-info.family == "windows") { "\\" } else { "/" }
    if ($dest | path exists) and ($modules_dir | path exists) {
        let resolved_target = (try { $dest | path expand } catch { "" })
        let resolved_root = (try { $modules_dir | path expand } catch { "" })
        if ($resolved_target != "") and ($resolved_root != "") {
            let owner = (module-owner-from-target $resolved_target $resolved_root $sep)
            if ($owner != "") {
                return $owner
            }
        }
    }
    let literal = (link-literal-target $dest)
    module-owner-from-target $literal $modules_dir $sep
}

# Return `{ op: "RETARGET", detail: "from <prev_mod>" }` when `dest` is a link into another module, else `fallback`.
def retarget-or [ygg_home: string, dest: string, module_name: string, fallback: record]: nothing -> record<op: string, detail: string> {
    let prev_mod = (link-module-owner $ygg_home $dest)
    if ($prev_mod != "") and ((normalize-case $prev_mod) != (normalize-case $module_name)) {
        { op: "RETARGET", detail: $"from ($prev_mod)" }
    } else {
        $fallback
    }
}

# 3-way plan of a single file delivered by copy; a differing file ygg did not manage (or --force) is
# backed up instead of overwritten
def plan-file-copy [
    state: record,
    module_name: string,
    src: string,
    dest: string,
    force: bool,
    src_hash: any,
    one_way: bool
]: nothing -> record<op: string, detail: string, src_hash: string, dest_hash: string> {
    let p = (plan-copy-sync $state $module_name $src $dest $force --src-hash $src_hash --one-way=$one_way)
    let tracked = ($dest in ($state.copies | columns))
    let differs = ($p.dest_hash != $p.src_hash)
    if (($dest | path type) == "file") and $differs and ((not $tracked) or $force) {
        { op: "BACKUP_REPLACE", detail: "copy", src_hash: $p.src_hash, dest_hash: $p.dest_hash }
    } else {
        { op: $p.op, detail: $p.detail, src_hash: $p.src_hash, dest_hash: $p.dest_hash }
    }
}

# True when the template link at dest was moved to another artifact while the old one holds a host edit
def edited-old-artifact [state: record, dest: string, src: string, new_hash: string]: nothing -> bool {
    let rec = ($state.templates? | default {} | get -o $dest)
    if ($rec == null) or (($rec.mode? | default "") != "link") {
        return false
    }
    let old = ($rec.artifact? | default "")
    if ($old == "") or ($old == $src) or (($old | path type) != "file") or (not (link-target-matches $dest $old)) {
        return false
    }
    let current = (open --raw $old | into binary | hash sha256)
    ($current != ($rec.output_hash? | default "")) and ($current != $new_hash)
}

# Comparison key of a private target path (macOS volumes are case-insensitive by default)
export def private-key [p: string]: nothing -> string {
    let n = (normalize-case $p)
    if $nu.os-info.name == "macos" { $n | str lowercase } else { $n }
}

# Build the operation plan (RFC-011). Only reads the filesystem and state.
# Rows: PRUNE first (stale state.links / state.copies), then one row per resolved.targets entry
# (same order), then one row per expanded [save] destination.
export def compute-link-ops [
    ygg_home: string,
    resolved: record,
    --force,
    --sandbox: string = "",
    --state: record = {},
    --artifacts: list<any> = []
]: nothing -> table<op: string, dest: string, src: string, module: string, key: string, detail: string, src_hash: string, dest_hash: string> {
    let state = if ($state | columns | is-empty) { load-state $ygg_home } else { $state }
    let is_windows = (fs-windows)
    let sep = if ($nu.os-info.family == "windows") { "\\" } else { "/" }
    let targets = ($resolved.targets? | default [])
    let target_dests = ($targets | each { |t| $t.dest })
    let save_rows = (expand-save-targets ($resolved.save_targets? | default []))
    let copy_dests = ($targets | where { |t| $is_windows and not $t.is_dir } | each { |t| $t.dest }
        | append ($save_rows | each { |r| $r.dest }))
    let link_keys = ($state.links | columns)

    mut ops = []
    # 1. PRUNE rows (executed first)
    for d in $link_keys {
        if $d not-in $target_dests {
            let entry = ($state.links | get $d)
            $ops = ($ops | append {
                op: "PRUNE", dest: $d, src: ($entry.src? | default ""), module: ($entry.module? | default ""),
                key: "", detail: (link-prune-detail $state $d $entry), src_hash: "", dest_hash: ""
            })
        }
    }
    for d in ($state.copies | columns) {
        # A copy record whose dest is still a link target is only forgotten (the link op handles the disk)
        if ($d not-in $copy_dests) and ($d not-in $target_dests) and ($d not-in $link_keys) {
            let entry = ($state.copies | get $d)
            $ops = ($ops | append {
                op: "PRUNE", dest: $d, src: ($entry.src? | default ""), module: ($entry.module? | default ""),
                key: "", detail: (copy-prune-detail $d ($entry.last_synced_hash? | default "")), src_hash: "", dest_hash: ""
            })
        }
    }
    # Only PRUNE rows that actually remove the path from disk free its subtree; a "forget" row (e.g. the
    # app replaced a managed link with a real directory) leaves it, so children use the normal table
    let prune_prefixes = ($ops
        | where { |o| $o.detail in ["unlink", "backup_dir_copy", "rm_unchanged_copy", "backup_edited_copy"] }
        | each { |o| (normalize-case $o.dest) + $sep })

    let removed_dests = ($ops
        | where { |o| $o.detail in ["unlink", "backup_dir_copy", "rm_unchanged_copy", "backup_edited_copy"] }
        | each { |o| normalize-case $o.dest })

    # 2. Link targets
    for t in $targets {
        let dest = $t.dest
        let existing_type = (($state.links | get -o $dest).type? | default "")
        let ptype: any = ($dest | path type)
        let under_prune = ($prune_prefixes | any { |p| (normalize-case $dest) | str starts-with $p })
        let is_template = (($t.origin? | default "") == "template")
        # Templates: the source hash is the rendered output in memory, the file on disk may be stale
        let art = if $is_template { $artifacts | where { |a| $a.artifact == $t.src } | get -o 0 } else { null }
        let edited = (($art.action? | default "") == "conflict")
        let r = if $under_prune {
            # Parent link is pruned first: the path will not exist when this target is created
            if $is_windows and not $t.is_dir { { op: "COPY", detail: "seeded_host" } } else { { op: "LINK", detail: "" } }
        } else if ($existing_type == "dir_copy") and ($ptype == "dir") and not (is-link-or-junction $dest) and not (link-target-matches $dest $t.src) {
            { op: "OK", detail: "dir_copy preserved" }
        } else if $is_windows and not $t.is_dir {
            if (is-link-or-junction $dest) {
                retarget-or $ygg_home $dest $t.module { op: "BACKUP_REPLACE", detail: "copy" }
            } else if ($ptype == "dir") {
                { op: "BACKUP_REPLACE", detail: "copy" }
            } else {
                plan-file-copy $state $t.module $t.src $dest $force $art.output_hash? $is_template
            }
        } else if $is_template and (link-target-matches $dest $t.src) {
            match ($art.action? | default "ok") {
                "conflict" => { { op: "CONFLICT", detail: "target_modified" } }
                "write" | "backup_write" => { { op: "RENDER", detail: "" } }
                _ => { { op: "OK", detail: "" } }
            }
        } else if (link-target-matches $dest $t.src) and ($dest | path exists) {
            { op: "OK", detail: "" }
        } else if $is_template and (not $force) and (edited-old-artifact $state $dest $t.src ($art.output_hash? | default "")) {
            { op: "CONFLICT", detail: "target_modified" }
        } else if (is-link-or-junction $dest) {
            retarget-or $ygg_home $dest $t.module { op: "RELINK", detail: "" }
        } else if ($ptype != null) {
            { op: "BACKUP_REPLACE", detail: "" }
        } else {
            { op: "LINK", detail: "" }
        }
        # A new link to an artifact holding a host edit: apply keeps the old state record
        let detail = if $edited { "target_modified" } else { $r.detail }
        $ops = ($ops | append {
            op: $r.op, dest: $dest, src: $t.src, module: $t.module, key: $t.key, detail: $detail,
            src_hash: ($r.src_hash? | default ""), dest_hash: ($r.dest_hash? | default "")
        })
    }

    # 3. [save] targets and copy-mode templates
    # Decrypted and secret-rendered files never travel from the host into a module: [save] leaves active
    # private targets alone, and a former one is backed up before [save] takes the destination over
    let active_private = ($resolved.private_targets? | default [] | each { |t| private-key $t.dest })
    let former_private = ($state.templates? | default {} | items { |d, r| if ($r.private? | default false) { $d } } | compact
        | append ($state.secret_files? | default {} | columns)
        | each { |d| private-key $d })
    for s in $save_rows {
        if (($s.origin? | default "") == "template") {
            let art = ($artifacts | where { |a| $a.artifact == $s.src } | get -o 0)
            let norm = (normalize-case $s.dest)
            # a link or directory in the way is never written through
            let gone = (($norm in $removed_dests) or ($prune_prefixes | any { |p| $norm | str starts-with $p }))
            let r = if $gone {
                { op: "COPY", detail: "seeded_host", src_hash: ($art.output_hash? | default ""), dest_hash: "" }
            } else if (is-link-or-junction $s.dest) or (($s.dest | path type) == "dir") {
                { op: "BACKUP_REPLACE", detail: "copy", src_hash: ($art.output_hash? | default ""), dest_hash: "" }
            } else {
                plan-file-copy $state $s.module $s.src $s.dest $force $art.output_hash? true
            }
            $ops = ($ops | append { op: $r.op, dest: $s.dest, src: $s.src, module: $s.module, key: $s.key, detail: $r.detail, src_hash: $r.src_hash, dest_hash: $r.dest_hash })
            continue
        }
        let key = (private-key $s.dest)
        if $key in $active_private {
            continue
        }
        if ($key in $former_private) and (($s.dest | path type) in ["file", "symlink"]) {
            $ops = ($ops | append { op: "BACKUP_REPLACE", dest: $s.dest, src: $s.src, module: $s.module, key: $s.key, detail: "private_target", src_hash: "", dest_hash: "" })
            continue
        }
        let p = (plan-copy-sync $state $s.module $s.src $s.dest $force)
        $ops = ($ops | append { op: $p.op, dest: $s.dest, src: $s.src, module: $s.module, key: $s.key, detail: $p.detail, src_hash: $p.src_hash, dest_hash: $p.dest_hash })
    }
    $ops
}

# Relative paths of all files (hidden included, symlinks excluded) below `dir`, sorted (RFC-021)
def relative-files [dir: string]: nothing -> list<string> {
    if not ($dir | path exists) {
        return []
    }
    glob --no-dir --no-symlink (($dir | path join "**" "*") | str replace --all '\' '/')
    | each { |f| $f | path relative-to $dir }
    | sort
}

# Files of host directory `dest` that a directory link to `src` would hide (only relative paths compared)
export def shadowed-files [dest: string, src: string]: nothing -> list<string> {
    let tracked = (relative-files $src)
    relative-files $dest | where { |f| $f not-in $tracked }
}

# RFC-055: whitelist of service managers
export const SERVICE_MANAGERS = ["systemd-user", "systemd-system", "launchd", "windows"]

# Flatten `[services]` into [{manager, data}] (`systemd` with action keys = systemd-user; `<top>.<sub>` = `<top>-<sub>`)
export def parse-services-tree [services: record]: nothing -> list<record> {
    mut configs = []
    for top_key in ($services | columns) {
        let top_val = ($services | get $top_key)
        if not (($top_val | describe) starts-with "record") {
            continue
        }
        let sub_cols = ($top_val | columns)
        let has_action_keys = ($sub_cols | any { |c| $c in ["enable", "reload_on_change", "restart_on_change"] })
        if $has_action_keys {
            let mgr = if $top_key == "systemd" { "systemd-user" } else { $top_key }
            $configs = ($configs | append { manager: $mgr, data: $top_val })
        } else {
            for sub_key in $sub_cols {
                let sub_val = ($top_val | get $sub_key)
                if (($sub_val | describe) starts-with "record") {
                    $configs = ($configs | append { manager: $"($top_key)-($sub_key)", data: $sub_val })
                }
            }
        }
    }
    $configs
}

# Pre-flight validation of the plan before any host mutation (RFC-020). Read-only.
# Reasons: missing_dependency, invalid_min_ygg, incompatible_ygg_version, missing_source, invalid_mode_source, nesting_conflict, ownership_conflict, shadowed_files.
# --force only lifts shadowed_files (RFC-021, with a warning); --quiet suppresses that warning.
export def preflight-check [
    ygg_home: string,
    plan: record,
    resolved: record = {},
    ops: table = [],
    --force,
    --quiet,
    --sandbox: string = ""
]: nothing -> list<record<module: string, key: string, reason: string, detail: string>> {
    mut problems = []

    # 0. Module dependencies (RFC-031) & min_ygg engine compatibility
    let active_mods = ($plan | get -o modules | default [])
    let active_names = ($active_mods | each { |m| $m.name })
    for m in $active_mods {
        let manifest = ($m | get -o manifest)
        let deps = ($m | get -o depends_on | default (if $manifest != null { $manifest | get -o depends_on | default [] } else { [] }))
        for dep in $deps {
            if ($dep not-in $active_names) {
                $problems = ($problems | append {
                    module: $m.name,
                    key: "depends_on",
                    reason: "missing_dependency",
                    detail: $"Module '($m.name)' depends on '($dep)', but '($dep)' is not in active modules"
                })
            }
        }
        let direct_min = ($m | get -o min_ygg)
        let min_ygg = if ($direct_min != null) and ((($direct_min | describe) != "string") or (($direct_min | str trim) != "")) {
            $direct_min
        } else {
            $m.manifest?.min_ygg? | default ""
        }
        if ($min_ygg | describe) != "string" {
            $problems = ($problems | append {
                module: $m.name,
                key: "min_ygg",
                reason: "invalid_min_ygg",
                detail: $"Module '($m.name)' has invalid min_ygg: expected SemVer string"
            })
        } else if ($min_ygg | str trim) != "" {
            let chk = (check-min-ygg $min_ygg)
            if not $chk.ok {
                let detail = if $chk.reason == "incompatible_ygg_version" {
                    $"Module '($m.name)' requires ygg >= ($chk.required), but running ygg is ($chk.current). Run 'ygg self-update'."
                } else {
                    $"Module '($m.name)': ($chk.detail)"
                }
                $problems = ($problems | append {
                    module: $m.name,
                    key: "min_ygg",
                    reason: $chk.reason,
                    detail: $detail
                })
            }
        }
    }

    # 0b. Secret providers (RFC-041): CLI required for secret schemes in secrets.toml must exist in PATH
    let sec_errs = (validate-secret-providers $ygg_home)
    for err in $sec_errs {
        $problems = ($problems | append {
            module: "secrets",
            key: "secrets.toml",
            reason: "missing_secret_provider",
            detail: $err
        })
    }

    # 1. Every link candidate of the effective plan (losing candidates too: RFC-020 p.2 "all links")
    let mod_dirs = ($plan.modules? | default [] | reduce -f {} { |m, acc| $acc | upsert $m.name ($m.dir? | default "") })
    for link in ($plan.links? | default []) {
        let src = $link.src_path
        let base_rel = (($link.src_rel? | default $link.key) | str replace --regex '/\*$' '')
        let mod_dir = ($mod_dirs | get -o $link.module | default "")
        let is_git = ($mod_dir != "") and (($mod_dir | path join ".git" | path exists))
        let exists = if (has-wildcard $src) {
            false
        } else {
            try { ($src | path exists) } catch { false }
        }
        if not $exists {
            let git_hint = if $is_git { "; check that it is committed and pushed to the module's git repo" } else { "" }
            $problems = ($problems | append {
                module: $link.module,
                key: $link.key,
                reason: "missing_source",
                detail: ("source '" + $base_rel + "' not found in module (links: '" + $link.key + "' -> '" + ($link.dest_raw? | default "") + "')" + $git_hint)
            })
        } else if (($link.mode? | default "") == "dir") and (($src | path type) != "dir") {
            $problems = ($problems | append {
                module: $link.module,
                key: $link.key,
                reason: "invalid_mode_source",
                detail: ("mode = \"dir\" requires a directory source, but '" + $base_rel + "' in module is a " + ($src | path type))
            })
        }
    }

    # 2. Nested link targets (RFC-010 p.4)
    for n in ($resolved.nesting_conflicts? | default []) {
        $problems = ($problems | append {
            module: $n.module,
            key: $n.key,
            reason: "nesting_conflict",
            detail: $"Shared directory ownership conflict: '($n.child_dest)' is inside directory link '($n.parent_dest)' \(($n.parent_module? | default ''): ($n.parent_key? | default '')\)"
        })
    }

    # 2b. Two kinds of resources of one module on one target
    for c in ($resolved.resource_conflicts? | default []) {
        $problems = ($problems | append {
            module: $c.module,
            key: ($c.keys | str join ", "),
            reason: "target_conflict",
            detail: $"'($c.dest)' is claimed by several resources of module '($c.module)' \(($c.keys | str join ', ')\); keep only one of them"
        })
    }

    let targets = ($resolved.targets? | default [])
    let prune_norms = ($ops | where { |o| $o.op == "PRUNE" } | each { |o| normalize-case $o.dest })

    # 3. Glob destination directory must not be a foreign link/junction (own stale link is PRUNEd first)
    for g in ($targets | where { |t| $t.glob_dest_dir != "" } | group-by glob_dest_dir | values) {
        let first_t = ($g | first)
        let dir = $first_t.glob_dest_dir
        if (is-link-or-junction $dir) and ((normalize-case $dir) not-in $prune_norms) {
            $problems = ($problems | append {
                module: $first_t.module,
                key: $first_t.key,
                reason: "ownership_conflict",
                detail: $"Shared directory ownership conflict: target '($dir)' is a link/junction not managed by this run"
            })
        }
    }

    # 4. Directory shadowing (RFC-021): a directory link replacing a real host directory
    let replace_dests = ($ops | where { |o| $o.op == "BACKUP_REPLACE" } | each { |o| $o.dest })
    for t in ($targets | where { |t| $t.is_dir and ($t.dest in $replace_dests) }) {
        let dest = $t.dest
        if (($dest | path type) != "dir") or (is-link-or-junction $dest) {
            continue
        }
        let extra = (shadowed-files $dest $t.src)
        if ($extra | is-empty) {
            continue
        }
        let shown = ($extra | first 20 | each { |f| "      " + $f } | str join "\n")
        let more = if (($extra | length) > 20) { "\n      ... and " + ((($extra | length) - 20) | into string) + " more" } else { "" }
        let confirmed = ((($t.mode? | default "") == "dir") or $force)
        if not $confirmed {
            let glob_key = (($t.key | str trim -r -c "/") + "/*")
            let mod_dir = ($mod_dirs | get -o $t.module | default "")
            let rel = if ($mod_dir != "") { try { $t.src | path relative-to $mod_dir } catch { null } } else { null }
            let src_label = if ($rel != null) { ($t.module + "/" + ($rel | str replace -a "\\" "/")) } else { $t.src }
            $problems = ($problems | append {
                module: $t.module,
                key: $t.key,
                reason: "shadowed_files",
                detail: ($"directory '($dest)' has ($extra | length) file\(s\) not present in '($src_label)' that the link would hide:\n" + $shown + $more
                    + "\n    Resolve with one of:\n"
                    + $"      1. link entries individually: \"($glob_key)\" = \"<target>/*\" \(or per-file links\)\n"
                    + "      2. confirm the replacement in the manifest: mode = \"dir\"\n"
                    + "      3. run with --force (the directory is moved to .state/backups/)")
            })
        } else if not $quiet {
            print -e ($"[ygg] Warning: directory '($dest)' will be replaced by a link; ($extra | length) host file\(s\) not in the module move to .state/backups/:\n" + $shown + $more)
        }
    }

    # 5. [services] (RFC-055): manager whitelist and service-name charset
    let svc_tree = ($plan.services? | default {})
    if (($svc_tree | describe) starts-with "record") {
        for cfg in (parse-services-tree $svc_tree) {
            if $cfg.manager not-in $SERVICE_MANAGERS {
                $problems = ($problems | append {
                    module: "services", key: "services", reason: "invalid_service_manager",
                    detail: $"Unsupported service manager '($cfg.manager)' \(allowed: ($SERVICE_MANAGERS | str join ', ')\)"
                })
                continue
            }
            let en = ($cfg.data.enable? | default [])
            let en_list = if (($en | describe) starts-with "list") { $en } else { [$en] }
            mut names = $en_list
            for a in ["reload_on_change", "restart_on_change"] {
                let m = ($cfg.data | get -o $a | default {})
                if (($m | describe) starts-with "record") {
                    $names = ($names | append ($m | columns))
                }
            }
            for n in $names {
                if not (($n | into string) =~ '^[A-Za-z0-9@._:][A-Za-z0-9@._:-]*$') {
                    $problems = ($problems | append {
                        module: "services", key: "services", reason: "invalid_service_name",
                        detail: $"Invalid service name '($n)' for manager '($cfg.manager)'"
                    })
                }
            }
        }
    }

    # 6. Environment variable and alias names (RFC-056)
    let env_tree = ($plan.env? | default {})
    if (($env_tree | describe) starts-with "record") {
        for k in ($env_tree | columns) {
            if not ($k =~ '^[A-Za-z_][A-Za-z0-9_]*$') {
                $problems = ($problems | append {
                    module: "env", key: "env", reason: "invalid_env_name",
                    detail: $"Invalid environment variable name '($k)'"
                })
            }
        }
    }
    for k in (load-secrets-env $ygg_home | columns) {
        if not ($k =~ '^[A-Za-z_][A-Za-z0-9_]*$') {
            $problems = ($problems | append {
                module: "secrets", key: "env", reason: "invalid_env_name",
                detail: $"Invalid environment variable name '($k)' in secrets.toml"
            })
        }
    }
    let alias_tree = ($plan.aliases? | default {})
    if (($alias_tree | describe) starts-with "record") {
        for k in ($alias_tree | columns) {
            if not ($k =~ '^[A-Za-z_][A-Za-z0-9_.-]*$') {
                $problems = ($problems | append {
                    module: "aliases", key: "aliases", reason: "invalid_alias_name",
                    detail: $"Invalid alias name '($k)'"
                })
            }
        }
    }

    # 7. Container stacks (RFC-059)
    $problems = ($problems | append (check-container-stacks $plan))

    $problems
}

export def format-preflight-errors [problems: list<record>]: nothing -> string {
    let lines = ($problems | each { |p| $"  - [($p.module)] '($p.key)' \(($p.reason)\): ($p.detail)" })
    "Pre-flight check failed:\n" + ($lines | str join "\n")
}
