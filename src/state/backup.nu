# src/state/backup.nu
# Yggdrasil configuration manager — centralized backups & retention rotation (RFC-028, RFC-063)

use io.nu [atomic-save, restrict-file-access]

# Generate a unique backup run identifier (RFC-063)
export def new-backup-id []: nothing -> string {
    date now | date to-timezone utc | format date "%Y%m%d_%H%M%S_%f"
}

# Move regular file or directory to centralized backup directory.
# With --private, a moved regular file is restricted to the current user.
export def backup-existing [
    ygg_home: string,
    target_path: string,
    --backup-id: string = "",
    --private
]: nothing -> string {
    let ptype = ($target_path | path type)
    if ($ptype == null) {
        return ""
    }

    let env_bid = ($env.YGG_BACKUP_ID? | default "")
    let bid = if ($backup_id != "") {
        $backup_id
    } else if ($env_bid != "") {
        $env_bid
    } else {
        new-backup-id
    }

    let bkp_root = ($ygg_home | path join ".state" "backups")
    let backup_dir = ($bkp_root | path join $bid)

    # Sanitize path to create relative subpath
    # Remove Windows drive letter prefix (e.g. C:) and leading slashes
    let sanitized = ($target_path | str replace --regex '^[A-Za-z]:' '' | str replace --regex '^[\\/]+' '')
    let base_dest = ($backup_dir | path join $sanitized)
    mut dest_path = $base_dest
    mut suffix = 1
    while (($dest_path | path type) != null) {
        $dest_path = $"($base_dest).($suffix)"
        $suffix += 1
    }

    mkdir ($dest_path | path dirname)
    mv $target_path $dest_path

    let index_file = ($bkp_root | path join $"($bid).json")
    let existing = if ($index_file | path exists) {
        try { open $index_file } catch { null }
    } else {
        null
    }
    let now_iso = (date now | date to-timezone utc | format date "%Y-%m-%dT%H:%M:%SZ")
    let is_rec = ($existing != null) and (($existing | describe) starts-with "record")
    let created_at = if $is_rec { ($existing.created_at? | default $now_iso) } else { $now_iso }
    let prev_entries = if $is_rec { ($existing.entries? | default []) } else { [] }
    let entry = {
        target: $target_path,
        backup: $dest_path,
        type: $ptype
    }
    let index_content = ({
        id: $bid,
        created_at: $created_at,
        entries: ($prev_entries | append $entry)
    } | to json -i 2)
    atomic-save $index_file $index_content

    # Restrict after indexing, so a failure never leaves an untracked backup. Links are skipped: chmod follows them.
    if $private and ($ptype == "file") and (not (restrict-file-access $dest_path)) {
        error make { msg: $"Failed to restrict permissions on backup '($dest_path)' of '($target_path)'; fix its permissions manually" }
    }

    $dest_path
}

# Read backup run metadata index for a given backup_id (RFC-063)
export def read-backup-run [ygg_home: string, backup_id: string]: nothing -> record {
    let bkp_root = ($ygg_home | path join ".state" "backups")
    let dir = ($bkp_root | path join $backup_id)
    let index_file = ($bkp_root | path join $"($backup_id).json")
    if not ($index_file | path exists) {
        return { id: $backup_id, dir: $dir, created_at: "", entries: [] }
    }
    let data = (try { open $index_file } catch { null })
    if ($data == null) or (not (($data | describe) starts-with "record")) {
        return { id: $backup_id, dir: $dir, created_at: "", entries: [] }
    }
    {
        id: ($data.id? | default $backup_id),
        dir: $dir,
        created_at: ($data.created_at? | default ""),
        entries: ($data.entries? | default [])
    }
}

# List recent backup runs, newest first (RFC-063)
export def list-recent-backups [ygg_home: string, --limit: int = 5]: nothing -> list<record> {
    let bkp_root = ($ygg_home | path join ".state" "backups")
    if not ($bkp_root | path exists) {
        return []
    }
    let dirs = (try {
        ls $bkp_root | where type == "dir" | sort-by name --reverse | first $limit
    } catch { [] })
    $dirs | each { |d|
        let bid = ($d.name | path basename)
        let index_file = ($bkp_root | path join $"($bid).json")
        if ($index_file | path exists) {
            let { created_at: $created_at, entries: $entries } = (read-backup-run $ygg_home $bid)
            {
                id: $bid,
                dir: $d.name,
                created_at: $created_at,
                targets: ($entries | get target),
                legacy: false
            }
        } else {
            {
                id: $bid,
                dir: $d.name,
                created_at: "",
                targets: [],
                legacy: true
            }
        }
    }
}

def cleanup-orphan-backup-indexes [bkp_root: string] {
    let json_files = (try {
        ls $bkp_root | where type == "file" | where { |f| ($f.name | str ends-with ".json") }
    } catch { [] })
    for jf in $json_files {
        let stem = ($jf.name | path basename | str replace --regex '\.json$' '')
        let paired_dir = ($bkp_root | path join $stem)
        if (($paired_dir | path type) != "dir") {
            try { rm -f $jf.name } catch { }
        }
    }
}

# Rotate old backups according to retention policy (RFC-028)
export def rotate-backups [
    ygg_home: string,
    --max-count: int = 20,
    --max-age-days: int = 30,
    --dry-run
]: nothing -> list<string> {
    let bkp_root = ($ygg_home | path join ".state" "backups")
    if not ($bkp_root | path exists) {
        return []
    }

    let entries = (try {
        ls $bkp_root | where type == "dir" | sort-by name --reverse
    } catch { [] })

    if ($entries | is-empty) {
        if not $dry_run {
            cleanup-orphan-backup-indexes $bkp_root
        }
        return []
    }

    let now = (date now)
    let has_age_limit = ($max_age_days > 0)
    let cutoff = if $has_age_limit {
        $now - ($max_age_days * 1day)
    } else {
        $now
    }

    let total = ($entries | length)
    mut to_remove = []

    for idx in 0..($total - 1) {
        let entry = ($entries | get $idx)
        let is_excess = if ($max_count > 0) { $idx >= $max_count } else { false }
        let is_expired = if $has_age_limit {
            let bname = ($entry.name | path basename)
            let parsed_date = (try {
                let m = ($bname | parse -r '^(?<y>\d{4})(?<m>\d{2})(?<d>\d{2})_(?<H>\d{2})(?<M>\d{2})(?<S>\d{2})')
                if ($m | is-not-empty) {
                    let { y: $y, m: $mo, d: $da, H: $h, M: $mi, S: $s } = ($m | first)
                    $"($y)-($mo)-($da)T($h):($mi):($s)Z" | into datetime
                } else {
                    $entry.modified
                }
            } catch {
                $entry.modified
            })
            $parsed_date < $cutoff
        } else {
            false
        }

        if $is_excess or $is_expired {
            $to_remove = ($to_remove | append $entry.name)
        }
    }

    let removed = ($to_remove | uniq)
    if not $dry_run {
        for p in $removed {
            try { rm -rf $p } catch { }
            let idx_file = $"($p).json"
            if ($idx_file | path exists) {
                try { rm -f $idx_file } catch { }
            }
        }
        cleanup-orphan-backup-indexes $bkp_root
    }

    $removed
}
