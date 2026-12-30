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
use plan.nu [resolve-link-targets, report-collisions, compute-link-ops, preflight-check, format-preflight-errors, private-key]
use ../private.nu [plan-private-ops, apply-private-files]

def warn-template-conflict [row: record]: nothing -> nothing {
    print -e $"[ygg] Warning: '($row.dest)' was modified on the host; keeping it. Move the change into template '($row.key)' of module '($row.module)', or run 'ygg apply --force' to replace it \(the host version is backed up\)."
}

# state.templates with the record of a delivered public template; a conflict keeps the hashes of the last write
def record-template [templates: record, row: record, mode: string, output_hash: string, conflict: bool]: nothing -> record {
    let owner = { module: $row.module, key: $row.key, mode: $mode, private: false, artifact: $row.src }
    let old = ($templates | get -o $row.dest)
    let hashes = if not $conflict {
        { input_hash: $row.input_hash, output_hash: $output_hash }
    } else if ($old != null) {
        { input_hash: ($old.input_hash? | default ""), output_hash: ($old.output_hash? | default "") }
    } else {
        { input_hash: "", output_hash: $output_hash }
    }
    $templates | upsert $row.dest ($owner | merge $hashes)
}

# True when the artifact does not hold the planned render (a host edit or a failed write)
def artifact-changed [artifact: string, output_hash: string]: nothing -> bool {
    (open --raw $artifact | into binary | hash sha256) != $output_hash
}

# Remove an artifact; one edited through its link (differs from what ygg wrote) goes to backups
def drop-artifact [ygg_home: string, artifact: string, records: list<any>]: nothing -> nothing {
    if ($artifact | path type) != "file" {
        return
    }
    let own = ($records | where { |r| ($r.artifact? | default "") == $artifact })
    let linked = ($own | any { |r| ($r.mode? | default "") == "link" })
    if $linked and ((open --raw $artifact | into binary | hash sha256) not-in ($own | get -o output_hash | default [])) {
        backup-with-notice $ygg_home $artifact | ignore
    } else {
        rm -f $artifact
    }
}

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

    # Public templates of this run; private targets are written by private.nu
    let tpl_targets = ($resolved.targets | where { |t| ($t.origin? | default "") == "template" })
    let tpl_saves = ($resolved.save_targets? | default [] | where { |s| ($s.origin? | default "") == "template" })
    let old_templates = ($state.templates? | default {})
    let old_public = ($old_templates | values | where { |r| not ($r.private? | default false) })
    # a private file that is replaced keeps restricted permissions in its backup
    let private_dests = ($old_templates | items { |d, r| if ($r.private? | default false) { $d } } | compact
        | append ($state.secret_files? | default {} | columns))
    $state = ($state | upsert templates $old_templates)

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
        let is_template = (($tgt.origin? | default "") == "template")

        if $is_windows and not $tgt.is_dir {
            # Single file on Windows: 3-way copy sync (a link or directory in the way is replaced first)
            $active_copies = ($active_copies | append $dest)
            let dir_target = $is_windows and (($dest | path type) == "dir") and not (is-link-or-junction $dest)
            let res = (try {
                if $is_template and (($src_path | path type) != "file") {
                    error make { msg: $"rendered file '($src_path)' is missing" }
                }
                if $is_template and (artifact-changed $src_path $tgt.output_hash) {
                    error make { msg: $"rendered file '($src_path)' changed after planning; re-run ygg apply" }
                }
                if ($op in ["BACKUP_REPLACE", "RETARGET"]) {
                    if (is-link-or-junction $dest) {
                        remove-link-only $dest
                    } else {
                        backup-with-notice $ygg_home $dest --private=($dest in $private_dests) | ignore
                    }
                }
                mkdir ($dest | path dirname)
                let cmd_shim = (write-cmd-shim $dest --if-missing=($op == "OK"))
                let pre_src = if (not $is_template) and (($row.src_hash? | default "") != "") { $row.src_hash } else { null }
                let pre_dest = if ($op in ["BACKUP_REPLACE", "RETARGET"]) {
                    ""
                } else if (not $is_template) and (($row.dest_hash? | default "") != "") {
                    $row.dest_hash
                } else {
                    null
                }
                let p = (plan-copy-sync $state $mod_name $src_path $dest $force --src-hash $pre_src --dest-hash $pre_dest --one-way=$is_template)
                run-copy-sync $p
                if ($p.op == "CONFLICT") {
                    if $is_template { warn-template-conflict $tgt } else { warn-copy-conflict $dest }
                }
                { err: "", shim: $cmd_shim, copy_record: $p.copy_record, conflict: ($p.op == "CONFLICT") }
            } catch { |e| { err: $e.msg, shim: "", copy_record: {}, conflict: false } })
            if ($res.err != "") {
                $failed = ($failed | append { dest: $dest, src: $src_path, module: $mod_name, stderr: (append-lock-hint $dest $res.err $dir_target) })
                continue
            }
            $state.copies = ($state.copies | upsert $dest $res.copy_record)
            $state.links = ($state.links | upsert $dest { module: $mod_name, src: $src_path, type: "copy", cmd_shim: $res.shim })
            if $is_template {
                $state.templates = (record-template $state.templates $tgt "link" $tgt.output_hash $res.conflict)
            }
            if ($op != "OK") {
                $applied_links = ($applied_links | append $dest)
            }
            continue
        }

        if ($op == "CONFLICT") {
            # template edited on the host: link, artifact and records stay
            warn-template-conflict $tgt
            continue
        }
        if $is_template and (($src_path | path type) != "file") {
            $failed = ($failed | append { dest: $dest, src: $src_path, module: $mod_name, stderr: $"rendered file '($src_path)' is missing" })
            continue
        }

        if ($op in ["OK", "RENDER"]) {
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
                        backup-with-notice $ygg_home $dest --private=($dest in $private_dests) | ignore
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
        # an artifact that differs from the planned render holds something ygg did not write: keep old hashes
        if $is_template {
            $state.templates = (record-template $state.templates $tgt "link" $tgt.output_hash (artifact-changed $src_path $tgt.output_hash))
        }
    }

    # 4. [save] targets (3-way sync copy)
    let save_ops = ($ops | where op != "PRUNE" | skip ($resolved.targets | length))
    mut released = []
    for row in $save_ops {
        let dest_file = $row.dest
        $active_copies = ($active_copies | append $dest_file)
        let dir_target = $is_windows and (($dest_file | path type) == "dir") and not (is-link-or-junction $dest_file)
        let tpl = ($tpl_saves | where dest == $dest_file | get -o 0)
        if $tpl != null {
            let res = (try {
                if ($row.src | path type) != "file" {
                    error make { msg: $"rendered file '($row.src)' is missing" }
                }
                if (artifact-changed $row.src $tpl.output_hash) {
                    error make { msg: $"rendered file '($row.src)' changed after planning; re-run ygg apply" }
                }
                # a link in the way is removed: writing through it would change the module
                if (is-link-or-junction $dest_file) {
                    remove-link-only $dest_file
                } else if ($row.op == "BACKUP_REPLACE") and (($dest_file | path type) != null) {
                    backup-with-notice $ygg_home $dest_file --private=($dest_file in $private_dests) | ignore
                }
                mkdir ($dest_file | path dirname)
                let p = (plan-copy-sync $state $row.module $row.src $dest_file $force --one-way)
                run-copy-sync $p
                if ($p.op == "CONFLICT") {
                    warn-template-conflict $tpl
                }
                { err: "", copy_record: $p.copy_record, conflict: ($p.op == "CONFLICT") }
            } catch { |e| { err: $e.msg, copy_record: {}, conflict: false } })
            if ($res.err != "") {
                $failed = ($failed | append { dest: $dest_file, src: $row.src, module: $row.module, stderr: (append-lock-hint $dest_file $res.err $dir_target) })
                continue
            }
            $state.copies = ($state.copies | upsert $dest_file $res.copy_record)
            $state.templates = (record-template $state.templates $tpl "copy" $tpl.output_hash $res.conflict)
            $synced_copies = ($synced_copies | append $dest_file)
            continue
        }
        let res = (try {
            # the private plaintext is moved away before [save] looks at the destination
            if $row.detail == "private_target" {
                if (is-link-or-junction $dest_file) {
                    remove-link-only $dest_file
                } else if ($dest_file | path type) == "file" {
                    backup-with-notice $ygg_home $dest_file --private | ignore
                }
            }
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
        if $row.detail == "private_target" {
            $released = ($released | append (private-key $dest_file))
        }
    }

    # 5. Forget copy records that are no longer copies (e.g. a Windows file turned into a directory link)
    let failed_dests = ($failed | each { |f| $f.dest })
    for d in ($state.copies | columns) {
        if ($d not-in $active_copies) and ($d not-in $failed_dests) {
            $state.copies = ($state.copies | reject $d)
        }
    }

    # 6. Forget public templates that lost their target and remove artifacts nothing refers to
    let tpl_rows = ($tpl_targets | append $tpl_saves)
    let tpl_dests = ($tpl_rows | get -o dest | default [])
    for d in ($state.templates | columns) {
        if (not (($state.templates | get $d).private? | default false)) and ($d not-in $tpl_dests) and ($d not-in $failed_dests) {
            $state.templates = ($state.templates | reject $d)
        }
    }

    # private records of the files [save] took over
    for section in ["templates", "secret_files"] {
        for d in ($state | get -o $section | default {} | columns) {
            let private = ($section == "secret_files") or (($state | get $section | get $d).private? | default false)
            if $private and ((private-key $d) in $released) {
                $state = ($state | upsert $section ($state | get $section | reject $d))
            }
        }
    }

    save-state $ygg_home $state

    let referenced = ($state.templates | values | get -o artifact | default []
        | append ($tpl_rows | get -o src | default []))
    for a in ($old_public | get -o artifact | default [] | uniq) {
        if $a not-in $referenced {
            drop-artifact $ygg_home $a $old_public
        }
    }

    {
        applied: $applied_links,
        pruned: $pruned_links,
        copies: $synced_copies,
        failed: $failed
    }
}

# Safely unlink all links, .cmd shims and copy tracking for a given module; rendered and private
# targets of its templates and secret files are removed too (design 5.6)
export def unlink-module [ygg_home: string, module_name: string]: nothing -> int {
    mut count = 0

    # Private targets first: private.nu owns their backups and state records
    let initial = (load-state $ygg_home)
    let own_private = ($initial.templates? | default {} | items { |d, r| { dest: $d, rec: $r } }
        | where { |x| ($x.rec.module? == $module_name) and ($x.rec.private? | default false) }
        | reduce -f {} { |x, acc| $acc | insert $x.dest $x.rec })
    let own_files = ($initial.secret_files? | default {} | items { |d, r| { dest: $d, rec: $r } }
        | where { |x| $x.rec.module? == $module_name }
        | reduce -f {} { |x, acc| $acc | insert $x.dest $x.rec })
    if ($own_private | is-not-empty) or ($own_files | is-not-empty) {
        let ops = (plan-private-ops { templates: $own_private, secret_files: $own_files } [] [])
        let res = (apply-private-files $ygg_home [] $ops {})
        $count = $count + ($res.pruned | length)
        for f in $res.failed {
            print -e $"[ygg] Warning: could not remove '($f.dest)': ($f.stderr)"
        }
    }

    mut state = (load-state $ygg_home)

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

    # Copy-mode templates have no link record: an unedited copy is deleted, an edited one backed up
    let public = ($state.templates? | default {} | items { |d, r| $r | upsert dest $d }
        | where { |r| ($r.module? == $module_name) and not ($r.private? | default false) })
    for r in $public {
        if $r.dest not-in $link_keys {
            if ($r.dest | path type) != null {
                $count = $count + 1
            }
            prune-copy $ygg_home $r.dest ($r.output_hash? | default "")
        }
        $state.templates = ($state.templates | reject $r.dest)
    }
    for a in ($public | get -o artifact | default [] | uniq) {
        drop-artifact $ygg_home $a $public
    }
    if ($module_name =~ '^[^/\\]+$') and ($module_name not-in [".", ".."]) {
        let rendered = ($ygg_home | path join ".state" "rendered" $module_name)
        if ($rendered | path type) == "dir" {
            rm -rf $rendered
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
