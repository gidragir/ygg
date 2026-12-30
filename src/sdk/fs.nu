# src/sdk/fs.nu
# Filesystem watch hashing, onchange reactive helper, and idempotent safe-link.

use ../state.nu [get-ygg-home, load-state, save-state, expand-target-path, fs-windows]
use ../link.nu [is-link-or-junction, remove-link-only, link-target-matches, swap-symlink-atomic, create-windows-dir-link, backup-with-notice]

# Check if a path string is absolute or home-relative
export def is-path-absolute [p: string]: nothing -> bool {
    ($p | str starts-with "/") or ($p | str starts-with "\\") or ($p | str starts-with "~") or ($p =~ '^[A-Za-z]:')
}

# A literal path as a glob pattern: forward slashes, with glob syntax characters escaped
def escape-glob [p: string]: nothing -> string {
    $p | str replace --all "\\" "/" | str replace --all --regex '([?*\[\](){}<>$,:])' '\$1'
}

# Type of what a path leads to; a broken or cyclic link stays "symlink"
def target-type [p: string]: nothing -> any {
    $p | path expand | path type
}

# All files and directories under a literal directory path
def glob-tree [dir: string]: nothing -> list<string> {
    try { glob $"(escape-glob $dir | str trim --right --char '/')/**/*" } catch { [] }
}

# Aggregate SHA-256 of all files matched by watch_globs (directories recursively).
# Relative globs are resolved against base_dir; entries are "<path relative to base_dir>:<sha256>".
# Links to files count as their target. A link to a directory is entered only when a literal pattern
# names it: links met by a glob or inside a directory are not followed, so loops cannot recurse.
export def hash-watch-set [watch_globs: list<string>, base_dir: string]: nothing -> string {
    mut files: list<string> = []
    for pattern in $watch_globs {
        let is_absolute = (is-path-absolute $pattern)
        let resolved_pattern = if $is_absolute {
            $pattern
        } else {
            ($base_dir | path join $pattern)
        }
        # base_dir is literal: its (), [] and the like must not act as glob syntax
        let glob_pattern = if $is_absolute {
            $pattern | str replace --all '\' '/'
        } else {
            (escape-glob $base_dir | str trim --right --char '/') + "/" + ($pattern | str replace --all '\' '/')
        }

        # RFC-001: never call `path exists` / `path type` on a glob pattern (Win32 File API)
        let has_wildcard = ($resolved_pattern | str contains "*") or ($resolved_pattern | str contains "?")
        let is_exact = if not $has_wildcard {
            try { ($resolved_pattern | path exists) or (($resolved_pattern | path type) != null) } catch { false }
        } else {
            false
        }

        if $is_exact {
            let ptype = (target-type $resolved_pattern)
            if ($ptype == "dir") {
                let dir_files = (glob-tree $resolved_pattern)
                for df in $dir_files {
                    if (target-type $df) == "file" {
                        $files = ($files | append ($df | path expand))
                    }
                }
            } else if ($ptype == "file") {
                $files = ($files | append ($resolved_pattern | path expand))
            }
        } else {
            let matched = (try { glob $glob_pattern } catch { [] })
            for m in $matched {
                let ptype = ($m | path type)
                if ($ptype == "dir") {
                    let dir_files = (glob-tree $m)
                    for df in $dir_files {
                        if (target-type $df) == "file" {
                            $files = ($files | append ($df | path expand))
                        }
                    }
                } else if (target-type $m) == "file" {
                    $files = ($files | append ($m | path expand))
                }
            }
        }
    }
    let unique_files = ($files | uniq | sort)

    mut hash_entries = []
    for f in $unique_files {
        let rel = (try { $f | path relative-to $base_dir } catch { $f })
        let content_hash = (try { open --raw $f | hash sha256 } catch { "" })
        $hash_entries = ($hash_entries | append $"($rel):($content_hash)")
    }
    $hash_entries | str join "\n" | hash sha256
}

# Calculate hash of watch_globs and conditionally execute block.
# Returns true if executed, false if skipped.
export def onchange [
    key: string,
    watch_globs: list<string>,
    block: closure,
    --target: string = ""
]: nothing -> bool {
    let ygg_home = (get-ygg-home)
    let mod_dir = ($env.YGG_MODULE_DIR? | default ".")

    # 1-2. Aggregate hash of the watched files
    let current_hash = (hash-watch-set $watch_globs $mod_dir)

    # 3. Check current state and target
    let state = (load-state $ygg_home)
    let mod_name = ($env.YGG_MODULE_NAME? | default ($mod_dir | path expand | path basename))
    let state_key = $"setup:($mod_name):($key)"
    let hashes_now = ($state.hashes? | default {})
    let new_hash = ($hashes_now | get -o $state_key)
    let legacy_hash = ($hashes_now | get -o $key)
    let prev_hash = ($new_hash | default ($legacy_hash | default ""))
    # Migrate legacy bare key to the namespaced key, preserving the cache (RFC-053)
    if ($new_hash == null) and ($legacy_hash != null) and ((($env.YGG_DRY_RUN? | default "false") != "true")) {
        let migrated = ($hashes_now | reject -o $key | upsert $state_key $legacy_hash)
        save-state $ygg_home ($state | upsert hashes $migrated)
    }

    let is_force = (($env.YGG_FORCE? | default "false") == "true")
    let target_exists = if ($target != "") {
        let expanded_target = (expand-target-path $target)
        ($expanded_target | path exists)
    } else {
        true
    }

    if (not $is_force) and $target_exists and ($prev_hash != "") and ($prev_hash == $current_hash) {
        return false
    }

    let is_dry = (($env.YGG_DRY_RUN? | default "false") == "true")
    if $is_dry {
        print $"[ygg] dry-run: onchange '($key)' would run"
        return false
    }

    # 4. Execute block
    do $block

    # 5. On success: update hash in state.json
    let st = (load-state $ygg_home)
    let updated_hashes = ($st.hashes? | default {} | reject -o $key | upsert $state_key $current_hash)
    let updated_st = ($st | upsert hashes $updated_hashes)
    save-state $ygg_home $updated_st

    true
}

# Idempotent link for setup.nu scripts (RFC-023), same state table as apply (RFC-009):
# matching link -> no-op; other/dangling link -> atomic swap; real file/dir -> backup-with-notice, then link.
# A relative `src` is written literally and checked against dest's parent directory.
# Not recorded in state.links and never PRUNEd: setup.nu owns these links.
export def safe-link [src: string, dest: string]: nothing -> nothing {
    let ygg_home = (get-ygg-home)
    let is_dry = (($env.YGG_DRY_RUN? | default "false") == "true")
    let is_windows = (fs-windows)
    let target_dest = (expand-target-path $dest)
    let dest_parent = ($target_dest | path dirname)
    let is_abs = (is-path-absolute $src) or ($src | str starts-with "$")
    let check_src = if $is_abs {
        expand-target-path $src
    } else {
        $dest_parent | path join $src
    }
    # Literal link value: relative stays as is; ~ / tokens / absolute are written expanded
    let link_src = if $is_abs { $check_src } else { $src }

    if not ($check_src | path exists) {
        error make { msg: $"safe-link: source '($src)' \(resolved to '($check_src)'\) does not exist" }
    }
    if $is_windows and (($check_src | path type) != "dir") {
        error make { msg: $"safe-link: '($src)' is a file; on Windows only directories can be linked, use [save] for files" }
    }
    if (link-target-matches $target_dest $check_src) and ($target_dest | path exists) {
        return
    }
    if $is_dry {
        print $"[ygg] dry-run: safe-link '($target_dest)' -> '($link_src)'"
        return
    }

    mkdir $dest_parent
    if (is-link-or-junction $target_dest) {
        if $is_windows {
            remove-link-only $target_dest
            make-safe-dir-link $check_src $target_dest
        } else {
            swap-symlink-atomic $link_src $target_dest
        }
    } else {
        if (($target_dest | path type) != null) {
            backup-with-notice $ygg_home $target_dest | ignore
        }
        if $is_windows {
            make-safe-dir-link $check_src $target_dest
        } else {
            let res = (^ln -s $link_src $target_dest | complete)
            if $res.exit_code != 0 {
                error make { msg: $"safe-link: failed to link '($target_dest)' -> '($link_src)': ($res.stderr)" }
            }
        }
    }
}

# Windows: a junction needs an absolute target (to-win32-path inside create-windows-dir-link)
def make-safe-dir-link [src: string, dest: string]: nothing -> nothing {
    let res = (create-windows-dir-link ($src | path expand -n) $dest)
    if not $res.ok {
        error make { msg: $"safe-link: failed to link '($dest)' -> '($src)': ($res.stderr)" }
    }
}
