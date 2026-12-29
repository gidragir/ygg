# src/link/ops.nu
# Link application (PRUNE-first, atomic symlinks, Windows fallback, 3-way sync) & module unlinking

use ../state.nu [load-state, save-state, fs-windows]
export use primitives.nu [
    is-link-or-junction
    remove-link-only
    normalize-case
    link-literal-target
    link-target-matches
    swap-symlink-atomic
    classify-fs-error
]
use primitives.nu [ensure-executable, append-lock-hint]
use backup.nu [backup-with-notice]
use windows.nu [create-windows-dir-link, write-cmd-shim]
use copy.nu [plan-copy-sync, run-copy-sync, warn-copy-conflict, prune-copy]
use plan.nu [resolve-link-targets, report-collisions, compute-link-ops, preflight-check, format-preflight-errors]

# Apply resolved links (RFC-010 priorities) from the operation plan (RFC-011): pre-flight barrier,
# PRUNE first, idempotent/atomic symlinks (RFC-009), Windows junction fallback (RFC-006), .cmd shims,
# 3-way copy sync. Per-link failures are collected in `failed` instead of aborting.
export def apply-links [
    ygg_home: string,
    plan: record,
    --dry-run,
    --force,
    --sandbox: string = "",
    --resolved: record = {},
    --ops: table = [],
    --skip-preflight
]: nothing -> record<applied: list<string>, pruned: list<string>, copies: list<string>, failed: list<record<dest: string, src: string, module: string, stderr: string>>> {
    mut state = (load-state $ygg_home)
    let is_windows = (fs-windows)
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    let has_resolved = ($resolved | columns | is-not-empty)
    let resolved = if $has_resolved {
        $resolved
    } else {
        resolve-link-targets $plan --sandbox $effective_sandbox
    }
    let ops = if $has_resolved and (($ops | is-not-empty) or $skip_preflight) {
        $ops
    } else {
        compute-link-ops $ygg_home $resolved --force=$force --sandbox $effective_sandbox
    }

    # 0. Barrier before any host mutation (also in dry-run)
    if not $skip_preflight {
        let problems = (preflight-check $ygg_home $plan $resolved $ops --force=$force --sandbox $effective_sandbox)
        if ($problems | is-not-empty) {
            error make { msg: (format-preflight-errors $problems) }
        }
    }
    report-collisions $resolved

    let prune_ops = ($ops | where op == "PRUNE")
    if $dry_run {
        return { applied: [], pruned: ($prune_ops | get -o dest | default []), copies: [], failed: [] }
    }

    mut applied_links = []
    mut synced_copies = []
    mut pruned_links = []
    mut failed = []

    # 1. PRUNE first, so a dir link -> glob transition does not trip over its own old link
    for o in $prune_ops {
        let dest = $o.dest
        let dir_target = $is_windows and (($dest | path type) == "dir") and not (is-link-or-junction $dest)
        let link_entry = ($state.links | get -o $dest)
        let err = (try {
            match $o.detail {
                "unlink" => { remove-link-only $dest }
                "rm_unchanged_copy" => { rm -f $dest }
                "backup_edited_copy" | "backup_dir_copy" => { backup-with-notice $ygg_home $dest | ignore }
                _ => { }
            }
            let shim = ($link_entry.cmd_shim? | default "")
            if ($shim != "") and ($shim | path exists) {
                try { remove-link-only $shim }
            }
            ""
        } catch { |e| $e.msg })
        if ($err != "") {
            $failed = ($failed | append { dest: $dest, src: $o.src, module: $o.module, stderr: (append-lock-hint $dest $err $dir_target) })
            continue
        }
        if ($link_entry != null) {
            $state.links = ($state.links | reject $dest)
            $pruned_links = ($pruned_links | append $dest)
        }
        if ($dest in ($state.copies | columns)) {
            $state.copies = ($state.copies | reject $dest)
        }
    }

    # 2. Glob destination directories are real directories
    for d in ($resolved.targets | where { |t| $t.glob_dest_dir != "" } | get -o glob_dest_dir | default [] | uniq) {
        if (($d | path type) == null) {
            mkdir $d
        }
    }

    # 3. Link targets (rows follow the PRUNE rows in resolved.targets order)
    let target_ops = ($ops | where op != "PRUNE" | first ($resolved.targets | length))
    mut active_copies = []
    for pair in ($resolved.targets | zip $target_ops) {
        let [$tgt, $row] = $pair
        let { dest: $dest, src: $src_path, module: $mod_name } = $tgt
        let op = $row.op

        if $is_windows and not $tgt.is_dir {
            # Single file on Windows: 3-way copy sync (a link or directory in the way is replaced first)
            $active_copies = ($active_copies | append $dest)
            let dir_target = $is_windows and (($dest | path type) == "dir") and not (is-link-or-junction $dest)
            let res = (try {
                if ($op in ["BACKUP_REPLACE", "RETARGET"]) {
                    if (is-link-or-junction $dest) {
                        remove-link-only $dest
                    } else {
                        backup-with-notice $ygg_home $dest | ignore
                    }
                }
                mkdir ($dest | path dirname)
                let cmd_shim = (write-cmd-shim $dest --if-missing=($op == "OK"))
                let pre_src = if (($row.src_hash? | default "") != "") { $row.src_hash } else { null }
                let pre_dest = if ($op in ["BACKUP_REPLACE", "RETARGET"]) {
                    ""
                } else if (($row.dest_hash? | default "") != "") {
                    $row.dest_hash
                } else {
                    null
                }
                let p = (plan-copy-sync $state $mod_name $src_path $dest $force --src-hash $pre_src --dest-hash $pre_dest)
                run-copy-sync $p
                if ($p.op == "CONFLICT") {
                    warn-copy-conflict $dest
                }
                { err: "", shim: $cmd_shim, copy_record: $p.copy_record }
            } catch { |e| { err: $e.msg, shim: "", copy_record: {} } })
            if ($res.err != "") {
                $failed = ($failed | append { dest: $dest, src: $src_path, module: $mod_name, stderr: (append-lock-hint $dest $res.err $dir_target) })
                continue
            }
            $state.copies = ($state.copies | upsert $dest $res.copy_record)
            $state.links = ($state.links | upsert $dest { module: $mod_name, src: $src_path, type: "copy", cmd_shim: $res.shim })
            if ($op != "OK") {
                $applied_links = ($applied_links | append $dest)
            }
            continue
        }

        if ($op == "OK") {
            let existing_type = (($state.links | get -o $dest).type? | default "")
            let keep_type = if ($row.detail == "dir_copy preserved") {
                print -e $"[ygg] Warning: '($dest)' is a directory copy \(dir_copy\) and is not synchronized automatically."
                "dir_copy"
            } else if $is_windows and ($existing_type in ["junction", "symlink"]) {
                $existing_type
            } else if $is_windows {
                "junction"
            } else {
                "symlink"
            }
            $state.links = ($state.links | upsert $dest { module: $mod_name, src: $src_path, type: $keep_type, cmd_shim: "" })
        } else {
            let dir_target = $is_windows and (($dest | path type) == "dir") and not (is-link-or-junction $dest)
            let res = (try {
                if ($op == "BACKUP_REPLACE") {
                    if (is-link-or-junction $dest) {
                        remove-link-only $dest
                    } else {
                        backup-with-notice $ygg_home $dest | ignore
                    }
                }
                if $is_windows {
                    if ($op in ["RELINK", "RETARGET"]) {
                        remove-link-only $dest
                    }
                    mkdir ($dest | path dirname)
                    create-windows-dir-link $src_path $dest
                } else if ($op in ["RELINK", "RETARGET"]) {
                    swap-symlink-atomic $src_path $dest
                    { ok: true, type: "symlink", stderr: "" }
                } else {
                    mkdir ($dest | path dirname)
                    if (($dest | path type) != null) {
                        # Defensive: never let `ln -s` drop a link INSIDE an existing directory
                        { ok: false, type: "", stderr: $"destination '($dest)' exists; refusing to link into it" }
                    } else {
                        let r = (^ln -s $src_path $dest | complete)
                        { ok: ($r.exit_code == 0), type: "symlink", stderr: ($r.stderr | str trim) }
                    }
                }
            } catch { |e| { ok: false, type: "", stderr: $e.msg } })
            if not $res.ok {
                $failed = ($failed | append { dest: $dest, src: $src_path, module: $mod_name, stderr: (append-lock-hint $dest $res.stderr $dir_target) })
                continue
            }
            $state.links = ($state.links | upsert $dest { module: $mod_name, src: $src_path, type: $res.type, cmd_shim: "" })
            $applied_links = ($applied_links | append $dest)
        }

        if not $is_windows and not $tgt.is_dir and (($dest | path dirname | path basename) == "bin") {
            ensure-executable $src_path
        }
    }

    # 4. [save] targets (3-way sync copy)
    let save_ops = ($ops | where op != "PRUNE" | skip ($resolved.targets | length))
    for row in $save_ops {
        let dest_file = $row.dest
        $active_copies = ($active_copies | append $dest_file)
        let dir_target = $is_windows and (($dest_file | path type) == "dir") and not (is-link-or-junction $dest_file)
        let res = (try {
            let pre_src = if (($row.src_hash? | default "") != "") { $row.src_hash } else { null }
            let pre_dest = if (($row.dest_hash? | default "") != "") { $row.dest_hash } else { null }
            let p = (plan-copy-sync $state $row.module $row.src $dest_file $force --src-hash $pre_src --dest-hash $pre_dest)
            run-copy-sync $p
            if ($p.op == "CONFLICT") {
                warn-copy-conflict $dest_file
            }
            { err: "", copy_record: $p.copy_record }
        } catch { |e| { err: $e.msg, copy_record: {} } })
        if ($res.err != "") {
            $failed = ($failed | append { dest: $dest_file, src: $row.src, module: $row.module, stderr: (append-lock-hint $dest_file $res.err $dir_target) })
            continue
        }
        $state.copies = ($state.copies | upsert $dest_file $res.copy_record)
        $synced_copies = ($synced_copies | append $dest_file)
    }

    # 5. Forget copy records that are no longer copies (e.g. a Windows file turned into a directory link)
    let failed_dests = ($failed | each { |f| $f.dest })
    for d in ($state.copies | columns) {
        if ($d not-in $active_copies) and ($d not-in $failed_dests) {
            $state.copies = ($state.copies | reject $d)
        }
    }

    save-state $ygg_home $state

    {
        applied: $applied_links,
        pruned: $pruned_links,
        copies: $synced_copies,
        failed: $failed
    }
}

# Safely unlink all links, .cmd shims and copy tracking for a given module
export def unlink-module [ygg_home: string, module_name: string]: nothing -> int {
    mut state = (load-state $ygg_home)
    mut count = 0

    let link_keys = ($state.links | columns)
    for dest in $link_keys {
        let entry = ($state.links | get $dest)
        if ($entry.module? | default "") == $module_name {
            if (is-link-or-junction $dest) {
                remove-link-only $dest
            } else if ($entry.type? == "dir_copy") {
                # RFC-006: a directory copy is never deleted, only moved to backups
                if (($dest | path type) == "dir") {
                    backup-with-notice $ygg_home $dest | ignore
                }
            } else {
                let copy_entry = ($state.copies | get -o $dest)
                let last_hash = ($copy_entry.last_synced_hash? | default "")
                prune-copy $ygg_home $dest $last_hash
            }

            let shim = ($entry.cmd_shim? | default "")
            if ($shim != "") and ($shim | path exists) {
                try { remove-link-only $shim }
            }

            $state.links = ($state.links | reject $dest)
            $count = $count + 1
        }
    }

    let copy_keys = ($state.copies | columns)
    for dest in $copy_keys {
        let entry = ($state.copies | get $dest)
        if ($entry.module? | default "") == $module_name {
            $state.copies = ($state.copies | reject $dest)
        }
    }

    save-state $ygg_home $state
    $count
}
