# src/link/copy.nu
# 3-way hash copy sync, pruning, and reverse save capture ([save] & Windows single-file links)

use ../state.nu [load-state, save-state]
use primitives.nu [is-link-or-junction, normalize-case]
use backup.nu [backup-with-notice]
use resolve.nu [resolve-link-targets]

def file-hash [p: string]: nothing -> string {
    if ($p | path exists) and (($p | path type) != "dir") {
        open --raw $p | hash sha256
    } else {
        ""
    }
}

# Read-only 3-way classification of a tracked copy ([save] and Windows single-file links).
# op: OK | COPY | CONFLICT; detail: seeded_host | seeded_module | pulled_to_module | pushed_to_host |
# force_to_host | force_to_module (COPY), already_synced | converged | none (OK), conflict (CONFLICT).
# copy_record.last_synced_hash is the hash both sides will have after run-copy-sync.
export def plan-copy-sync [
    state: record,
    module_name: string,
    src: string,
    dest: string,
    force: bool,
    --src-hash: any = null,
    --dest-hash: any = null,
    --one-way
]: nothing -> record<op: string, detail: string, src_hash: string, dest_hash: string, copy_record: record> {
    let last = (($state.copies | get -o $dest).last_synced_hash? | default "")
    let src_hash = if ($src_hash != null) { $src_hash } else { file-hash $src }
    let dest_hash = if ($dest_hash != null) { $dest_hash } else { file-hash $dest }
    let src_exists = ($src_hash != "")
    let dest_exists = ($dest_hash != "")
    let res = { |op: string, detail: string, h: string|
        {
            op: $op, detail: $detail,
            src_hash: $src_hash, dest_hash: $dest_hash,
            copy_record: { module: $module_name, src: $src, dest: $dest, last_synced_hash: $h }
        }
    }

    # Templates: the source is rendered output, so nothing is ever copied from the host into it
    if $one_way {
        if not $src_exists {
            return (do $res "OK" "none" $last)
        }
        if not $dest_exists {
            return (do $res "COPY" "seeded_host" $src_hash)
        }
        if $src_hash == $dest_hash {
            return (do $res "OK" (if $last == $src_hash { "none" } else { "already_synced" }) $src_hash)
        }
        if $force {
            return (do $res "COPY" "force_to_host" $src_hash)
        }
        if $last == "" {
            return (do $res "CONFLICT" "conflict" "")
        }
        if $dest_hash == $last {
            return (do $res "COPY" "pushed_to_host" $src_hash)
        }
        return (do $res "CONFLICT" "target_modified" $last)
    }

    if $force and ($src_exists or $dest_exists) {
        if $src_exists and $dest_exists and ($src_hash == $dest_hash) {
            return (do $res "OK" "already_synced" $src_hash)
        }
        if $src_exists {
            return (do $res "COPY" "force_to_host" $src_hash)
        }
        return (do $res "COPY" "force_to_module" $dest_hash)
    }

    if not ($src_exists or $dest_exists) {
        return (do $res "OK" "none" $last)
    }
    if $src_exists and not $dest_exists {
        return (do $res "COPY" "seeded_host" $src_hash)
    }
    if $dest_exists and not $src_exists {
        return (do $res "COPY" "seeded_module" $dest_hash)
    }

    # Both sides exist
    if ($last == "") {
        if ($src_hash == $dest_hash) {
            return (do $res "OK" "already_synced" $src_hash)
        }
        return (do $res "CONFLICT" "conflict" "")
    }
    if ($dest_hash != $last) and ($src_hash == $last) {
        # Changed ONLY on host (e.g. GUI edit) -> pull into module repo
        return (do $res "COPY" "pulled_to_module" $dest_hash)
    }
    if ($dest_hash == $last) and ($src_hash != $last) {
        # Changed ONLY in module repo -> push to host
        return (do $res "COPY" "pushed_to_host" $src_hash)
    }
    if ($dest_hash != $last) and ($src_hash != $last) {
        if ($dest_hash == $src_hash) {
            return (do $res "OK" "converged" $dest_hash)
        }
        return (do $res "CONFLICT" "conflict" $last)
    }
    do $res "OK" "none" $last
}

# Execute the file transfer planned by plan-copy-sync
export def run-copy-sync [p: record]: nothing -> nothing {
    let { src: $src, dest: $dest } = $p.copy_record
    match $p.detail {
        "seeded_host" | "pushed_to_host" | "force_to_host" => {
            mkdir ($dest | path dirname)
            open --raw $src | save -f $dest
        }
        "seeded_module" | "pulled_to_module" | "force_to_module" => {
            mkdir ($src | path dirname)
            open --raw $dest | save -f $src
        }
        _ => { }
    }
}

export def warn-copy-conflict [dest: string]: nothing -> nothing {
    print -e $"[ygg] Warning: 3-way sync conflict on '($dest)' \(both host and module modified\). Preserving host version. Run 'ygg apply --force' to take the module version or 'ygg save --force' to keep the host version."
}

# Read-only classification of a stale tracked copy: rm_unchanged_copy | backup_edited_copy | forget
export def copy-prune-detail [dest: string, last_synced_hash: string]: nothing -> string {
    if (is-link-or-junction $dest) or (($dest | path type) != "file") {
        return "forget"
    }
    if ($last_synced_hash != "") and ((open --raw $dest | hash sha256) == $last_synced_hash) {
        "rm_unchanged_copy"
    } else {
        "backup_edited_copy"
    }
}

# Safely prune a tracked file copy: delete cleanly if unedited on host, otherwise backup
export def prune-copy [ygg_home: string, dest: string, last_synced_hash: string]: nothing -> nothing {
    match (copy-prune-detail $dest $last_synced_hash) {
        "rm_unchanged_copy" => { rm -f $dest }
        "backup_edited_copy" => { backup-with-notice $ygg_home $dest | ignore }
        _ => { }
    }
}

# Reverse capture from host to module repository for all tracked copies and [save] entries
export def save-copied-files [
    ygg_home: string,
    plan: record,
    --sandbox: string = "",
    --force
]: nothing -> list<string> {
    let effective_sandbox = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    mut state = (load-state $ygg_home)
    mut saved = []

    # Templates and private files are written from the module only: capturing one would put rendered
    # or decrypted content into the module repository
    let templates = ($state.templates? | default {})
    let managed = ($templates | columns | append ($state.secret_files? | default {} | columns)
        | each { |d| normalize-case $d })
    for dest in ($templates | columns) {
        if ($dest | path type) != "file" {
            continue
        }
        let rec = ($templates | get $dest)
        if (open --raw $dest | into binary | hash sha256) != ($rec.output_hash? | default "") {
            print -e $"[ygg] Warning: Skipping '($dest)': it is rendered from template '($rec.key? | default '')' of module '($rec.module? | default '')'. Move the change into the template."
        }
    }

    # 1. Update from state.copies
    let tracked_copies = ($state.copies | columns)
    for dest in $tracked_copies {
        if (normalize-case $dest) in $managed {
            continue
        }
        let entry = ($state.copies | get $dest)
        let src = $entry.src
        let pt: any = ($dest | path type)
        if $pt == null {
            continue
        }
        if $pt != "file" {
            print -e $"[ygg] Warning: Skipping non-file target '($dest)' \(type: ($pt)\)."
            continue
        }
        let last_hash = ($entry.last_synced_hash? | default "")
        if ($last_hash == "") and (not $force) {
            print -e $"[ygg] Warning: Skipping conflict on '($dest)' \(no baseline\). Use 'ygg save --force' to overwrite module with host version."
            continue
        }
        let host_content = (open --raw $dest)
        let host_hash = ($host_content | hash sha256)
        let src_hash = if (($src | path type) == "file") { open --raw $src | hash sha256 } else { "" }

        if ($host_hash == $src_hash) {
            continue
        }
        if (not $force) and (not (($host_hash != $last_hash) and ($src_hash == $last_hash))) {
            let reason = if ($host_hash == $last_hash) {
                "module changed since last sync"
            } else {
                "both host and module changed"
            }
            print -e $"[ygg] Warning: Skipping conflict on '($dest)' \(($reason)\). Use 'ygg save --force' to overwrite module with host version."
            continue
        }
        mkdir ($src | path dirname)
        $host_content | save -f $src
        $state.copies = ($state.copies | upsert $dest {
            module: $entry.module,
            src: $src,
            dest: $dest,
            last_synced_hash: $host_hash
        })
        $saved = ($saved | append $src)
    }

    # 2. Check any remaining matching [save] entries from the resolved plan (RFC-010 winners only)
    let save_list = (resolve-link-targets $plan --sandbox $effective_sandbox).save_targets
    for save_item in $save_list {
        let src = $save_item.src
        let expanded_dest = $save_item.dest

        let has_wildcard = ($expanded_dest | str contains "*") or ($expanded_dest | str contains "?")
        let matches = if $has_wildcard {
            glob ($expanded_dest | str replace --all '\' '/')
        } else if (($expanded_dest | path type) == "file") {
            [$expanded_dest]
        } else {
            let pt: any = ($expanded_dest | path type)
            if ($pt != null) {
                print -e $"[ygg] Warning: Skipping non-file target '($expanded_dest)' \(type: ($pt)\)."
            }
            []
        }

        for dest in $matches {
            if ($dest in $tracked_copies) or ((normalize-case $dest) in $managed) {
                continue
            }
            let pt: any = ($dest | path type)
            if $pt != "file" {
                if ($pt != null) {
                    print -e $"[ygg] Warning: Skipping non-file target '($dest)' \(type: ($pt)\)."
                }
                continue
            }
            let host_content = (open --raw $dest)
            let host_hash = ($host_content | hash sha256)
            let src_hash = if (($src | path type) == "file") { open --raw $src | hash sha256 } else { "" }

            if ($host_hash == $src_hash) {
                continue
            }
            if (not $force) and ($src_hash != "") {
                print -e $"[ygg] Warning: Skipping conflict on '($dest)' \(no baseline\). Use 'ygg save --force' to overwrite module with host version."
                continue
            }
            mkdir ($src | path dirname)
            $host_content | save -f $src
            $state.copies = ($state.copies | upsert $dest {
                module: $save_item.module,
                src: $src,
                dest: $dest,
                last_synced_hash: $host_hash
            })
            $saved = ($saved | append $src)
        }
    }

    save-state $ygg_home $state
    $saved | uniq
}
