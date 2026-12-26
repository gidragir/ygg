# src/sdk.nu
# Yggdrasil configuration manager — Reactive SDK & setup.nu runner

use state.nu [get-ygg-home, load-state, save-state, expand-target-path, fs-windows, atomic-save, stage-atomic-file]
use pkg.nu [run-with-timeout, sudo-available, prepare-sudo-for-progress]
use progress.nu [progress-clear-line]
use link.nu [parse-services-tree, is-link-or-junction, remove-link-only, link-target-matches, swap-symlink-atomic, create-windows-dir-link, backup-with-notice]
use env.nu [resolve-secret-value]

const YGG_SRC_DIR = (path self | path dirname)

# Check if a path string is absolute or home-relative
def is-path-absolute [p: string]: nothing -> bool {
    ($p | str starts-with "/") or ($p | str starts-with "\\") or ($p | str starts-with "~") or ($p =~ '^[A-Za-z]:')
}

# Aggregate SHA-256 of all files matched by watch_globs (directories recursively).
# Relative globs are resolved against base_dir; entries are "<path relative to base_dir>:<sha256>".
export def hash-watch-set [watch_globs: list<string>, base_dir: string]: nothing -> string {
    mut files: list<string> = []
    for pattern in $watch_globs {
        let resolved_pattern = if (is-path-absolute $pattern) {
            $pattern
        } else {
            ($base_dir | path join $pattern)
        }

        # RFC-001: never call `path exists` / `path type` on a glob pattern (Win32 File API)
        let has_wildcard = ($resolved_pattern | str contains "*") or ($resolved_pattern | str contains "?")
        let is_exact = if not $has_wildcard {
            try { ($resolved_pattern | path exists) or (($resolved_pattern | path type) != null) } catch { false }
        } else {
            false
        }

        if $is_exact {
            let ptype = ($resolved_pattern | path type)
            if ($ptype == "dir") {
                let dir_files = (try { glob (($resolved_pattern | path join "**" "*") | str replace --all '\' '/') } catch { [] })
                for df in $dir_files {
                    if (($df | path type) == "file") {
                        $files = ($files | append ($df | path expand))
                    }
                }
            } else if ($ptype == "file") {
                $files = ($files | append ($resolved_pattern | path expand))
            }
        } else {
            let matched = (try { glob ($resolved_pattern | str replace --all '\' '/') } catch { [] })
            for m in $matched {
                let ptype = ($m | path type)
                if ($ptype == "dir") {
                    let dir_files = (try { glob (($m | path join "**" "*") | str replace --all '\' '/') } catch { [] })
                    for df in $dir_files {
                        if (($df | path type) == "file") {
                            $files = ($files | append ($df | path expand))
                        }
                    }
                } else if ($ptype == "file") {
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

# Merge a JSON fragment into destination JSON file, preserving existing host keys and removing old symlinks.
export def merge-json [
    src_fragment: string,
    dest_json: string,
    --mode: string = "0600"
]: nothing -> nothing {
    # 1. Resolve source fragment
    let src_path = if (is-path-absolute $src_fragment) {
        $src_fragment
    } else {
        let mod_dir = ($env.YGG_MODULE_DIR? | default ".")
        ($mod_dir | path join $src_fragment)
    }

    let fragment = if ($src_path | path exists) {
        open $src_path
    } else {
        try {
            $src_fragment | from json
        } catch {
            error make { msg: $"Fragment file '($src_path)' does not exist and argument is not valid JSON" }
        }
    }

    if not (($fragment | describe) starts-with "record") {
        error make { msg: $"Source fragment '($src_fragment)' is not a JSON object/record" }
    }

    # 2. Resolve destination path with sandbox / token expansion
    let dest = (expand-target-path $dest_json)
    let dest_dir = ($dest | path dirname)

    # 3. Read existing JSON before making any changes
    mut existing_record = {}
    let is_link = (is-link-or-junction $dest)

    if ($dest | path exists) {
        let raw = (open --raw $dest)
        let trimmed = ($raw | str trim)
        if ($trimmed != "") {
            let parsed = (try {
                $raw | from json
            } catch {
                error make { msg: $"Destination file '($dest)' contains invalid JSON" }
            })
            if not (($parsed | describe) starts-with "record") {
                error make { msg: $"Destination file '($dest)' JSON is not an object/record" }
            }
            $existing_record = $parsed
        }
    } else if $is_link {
        # Dangling symlink produces empty record {}
        $existing_record = {}
    } else {
        # Missing destination produces empty record {}
        $existing_record = {}
    }

    let is_dry = (($env.YGG_DRY_RUN? | default "false") == "true")
    if $is_dry {
        print $"[ygg] dry-run: merge-json would write '($dest)'"
        return
    }

    if not ($dest_dir | path exists) {
        mkdir $dest_dir
    }

    # 4. Merge deep: existing host data + declarative module fragment
    let merged = ($existing_record | merge deep $fragment)

    # 5. Atomic write: create & restrict tmp file in same directory before writing content, then mv -f
    let tmp_file = (stage-atomic-file $dest ($merged | to json --indent 2) --private=($mode == "0600") --mode=$mode)
    try {
        if $is_link {
            remove-link-only $dest
        }
        mv -f $tmp_file $dest
    } catch { |err|
        if (($tmp_file | path type) != null) {
            try { rm -f $tmp_file } catch { }
        }
        error make { msg: $err.msg }
    }
}

# Export secrets from $YGG_HOME/secrets.toml to a destination .env file with 0600 permissions.
# NOTE: Uses single quotes (KEY='value') with '\' -> '\\' and '\'' -> '\''.
# Limitation: python-dotenv interpolates ${VAR} even within single quotes; avoid ${...} in secrets or escape if needed.
export def export-secrets [
    dest_dotenv: string,
    --keys: list<string> = []
]: nothing -> nothing {
    let ygg_home = (get-ygg-home)
    let sec_file = ($ygg_home | path join "secrets.toml")

    if not ($sec_file | path exists) {
        if ($keys | is-not-empty) {
            print -e $"[ygg] Warning: export-secrets: secrets.toml not found, missing requested keys: ($keys | str join ', ')"
        }
        return
    }

    let sec_data = (try { open $sec_file } catch { {} })
    let sec_env = if "env" in $sec_data {
        $sec_data.env
    } else {
        $sec_data
    }

    if (not (($sec_env | describe) starts-with "record")) or ($sec_env | is-empty) {
        if ($keys | is-not-empty) {
            print -e $"[ygg] Warning: export-secrets: no secrets available, missing requested keys: ($keys | str join ', ')"
        }
        return
    }

    let available_keys = ($sec_env | columns)
    let target_keys = if ($keys | is-empty) {
        $available_keys
    } else {
        let missing_keys = ($keys | where { |k| (($sec_env | get -o $k | default "") | into string) == "" })
        if ($missing_keys | is-not-empty) {
            print -e $"[ygg] Warning: export-secrets: missing or empty requested keys: ($missing_keys | str join ', ')"
        }
        $keys | where { |k| not ($k in $missing_keys) }
    }

    mut lines: list<string> = []
    for k in $target_keys {
        let raw_val = ($sec_env | get $k | into string)
        let resolved_val = (resolve-secret-value $raw_val)
        let escaped_val = ($resolved_val
            | str replace --all '\' '\\'
            | str replace --all "'" "\\'")
        $lines = ($lines | append $"($k)='($escaped_val)'")
    }

    let dest = (expand-target-path $dest_dotenv)
    let dest_dir = ($dest | path dirname)

    let is_dry = (($env.YGG_DRY_RUN? | default "false") == "true")
    if $is_dry {
        print $"[ygg] dry-run: export-secrets would write '($dest)'"
        return
    }

    if not ($dest_dir | path exists) {
        mkdir $dest_dir
    }

    let content = if ($lines | is-empty) { "" } else { ($lines | str join "\n") + "\n" }
    atomic-save $dest $content --private
}

# Run a module's setup.nu procedural script in an isolated subshell with standard YGG environment variables.
export def run-module-setup [
    ygg_home: string,
    mod_plan: record,
    --dry-run,
    --force,
    --sandbox: string = ""
]: nothing -> nothing {
    let mod_dir = ($mod_plan.dir? | default ($ygg_home | path join "modules" ($mod_plan.name? | default "")))
    let setup_script = ($mod_dir | path join "setup.nu")

    if not ($setup_script | path exists) {
        return
    }

    let is_dry = if $dry_run { "true" } else { ($env.YGG_DRY_RUN? | default "false") }
    let is_safe = ($mod_plan.manifest?.setup?.dry_run_safe?
        | default ($mod_plan.setup?.dry_run_safe?
        | default ($mod_plan.dry_run_safe?
        | default (try {
            let ygg_toml = ($mod_dir | path join "ygg.toml")
            if ($ygg_toml | path exists) {
                (open $ygg_toml).setup?.dry_run_safe? | default false
            } else {
                false
            }
        } catch { false }))))

    if ($is_dry == "true") and (not $is_safe) {
        let mod_name = ($mod_plan.name? | default ($mod_dir | path basename))
        print $"[ygg] \(dry-run\) SETUP ($mod_name) \(skipped\)"
        return
    }

    let ygg_src_dir = ($YGG_SRC_DIR | path expand)
    let is_forced = if $force { "true" } else { ($env.YGG_FORCE? | default "false") }
    let sb = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }

    let scopes_json = (($mod_plan.scopes? | default []) | to json -r)
    let config_json = (($mod_plan.config? | default {}) | to json -r)

    let env_vars = {
        YGG_HOME: $ygg_home,
        YGG_MODULE_DIR: $mod_dir,
        YGG_MODULE_NAME: ($mod_plan.name? | default ($mod_dir | path basename)),
        YGG_SCOPES: $scopes_json,
        YGG_MOD_CONFIG: $config_json,
        YGG_DRY_RUN: $is_dry,
        YGG_FORCE: $is_forced,
        YGG_SANDBOX: $sb,
        YGG_BACKUP_ID: ($env.YGG_BACKUP_ID? | default "")
    }

    with-env $env_vars {
        let mod_name = ($mod_plan.name? | default ($mod_dir | path basename))
        let res = if ($is_dry == "true") {
            let r = (^nu -I $ygg_src_dir $setup_script | complete)
            if ($r.stdout | str trim) != "" {
                print -n $r.stdout
            }
            $r
        } else {
            run-with-timeout ["nu", "-I", $ygg_src_dir, $setup_script] 0 --label $"[hooks] ($mod_name) setup.nu"
        }
        if $res.exit_code != 0 {
            let err_out = if ($res.stderr | str trim) != "" { $res.stderr } else { $res.stdout }
            if ($err_out | str trim) != "" {
                progress-clear-line
                print -e $err_out
            }
            error make {
                msg: $"setup.nu for module '($mod_name)' failed with exit code ($res.exit_code): ($err_out)"
            }
        }
    }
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

# Validate that a subpath is relative and contains no '..' traversal segments.
def validate-relative-subpath [subpath: string, context: string]: nothing -> list<string> {
    if (is-path-absolute $subpath) {
        error make { msg: $"($context): path must be relative, got '($subpath)'" }
    }
    let parts = ($subpath | str replace --all '\' '/' | split row "/" | where { |seg| ($seg != "") and ($seg != ".") })
    if ($parts | any { |seg| $seg == ".." }) {
        error make { msg: $"($context): path traversal '..' is not allowed in '($subpath)'" }
    }
    $parts
}

# Detect archive format from URL or local path (ignoring query string and fragment).
def detect-archive-format [raw_url: string]: nothing -> string {
    let clean = ($raw_url | split row "?" | first | split row "#" | first | str lowercase)
    if ($clean | str ends-with ".tar.gz") or ($clean | str ends-with ".tgz") {
        "tar.gz"
    } else if ($clean | str ends-with ".tar.xz") or ($clean | str ends-with ".txz") {
        "tar.xz"
    } else if ($clean | str ends-with ".tar.bz2") or ($clean | str ends-with ".tbz2") {
        "tar.bz2"
    } else if ($clean | str ends-with ".tar") {
        "tar"
    } else if ($clean | str ends-with ".zip") {
        "zip"
    } else {
        error make { msg: $"fetch-archive: unsupported archive format for '($raw_url)' \(expected .tar.gz, .tgz, .tar.xz, .txz, .tar.bz2, .tbz2, .tar, or .zip\)" }
    }
}

# Parse archive source as either remote (http/https) or local file path (file:// or filesystem path).
def parse-archive-source [raw_url: string]: nothing -> record<is_local: bool, path: string> {
    let lower = ($raw_url | str lowercase)
    if ($lower | str starts-with "https://") or ($lower | str starts-with "http://") {
        { is_local: false, path: "" }
    } else if ($lower | str starts-with "file://") {
        let rest = ($raw_url | str substring 7.. | split row "?" | first | split row "#" | first)
        let without_host = if ($rest | str starts-with "/") {
            $rest
        } else if ($rest | str lowercase | str starts-with "localhost/") {
            $rest | str substring 9..
        } else {
            error make { msg: $"fetch-archive: unsupported non-local file:// host in '($raw_url)'" }
        }
        let decoded = ($without_host | str replace --all "+" "%2B" | url decode)
        let norm = if ($decoded =~ '^/[A-Za-z]:') {
            $decoded | str substring 1..
        } else {
            $decoded
        }
        { is_local: true, path: $norm }
    } else if ($raw_url =~ '^[A-Za-z][A-Za-z0-9+.-]*://') {
        error make { msg: $"fetch-archive: unsupported URL scheme in '($raw_url)' \(expected http://, https://, file://, or local path\)" }
    } else {
        { is_local: true, path: (expand-target-path $raw_url) }
    }
}

# Normalize destination path: expand tokens/sandbox, make absolute without dereferencing symlinks,
# and strip trailing separators unless it is a filesystem root.
def normalize-archive-dest [raw_dest: string]: nothing -> string {
    let expanded = (expand-target-path $raw_dest | path expand -n)
    if ($expanded in ["/", "\\"]) or ($expanded =~ '^[A-Za-z]:[/\\]?$') {
        error make { msg: $"fetch-archive: refusing to target filesystem root '($raw_dest)'" }
    }
    $expanded | str trim --right --char '/' | str trim --right --char '\'
}

# Reject archive members with absolute paths, drive letters, or '..' traversal segments.
def validate-archive-members [members: list<string>, raw_url: string]: nothing -> nothing {
    for raw_member in $members {
        let member = ($raw_member | str trim)
        if $member == "" { continue }
        if ($member | str starts-with "/") or ($member | str starts-with "\\") or ($member =~ '^[A-Za-z]:') {
            error make { msg: $"fetch-archive: unsafe absolute path in archive '($raw_url)': '($member)'" }
        }
        let parts = ($member | str replace --all '\' '/' | split row "/")
        if ($parts | any { |seg| $seg == ".." }) {
            error make { msg: $"fetch-archive: unsafe path traversal in archive '($raw_url)': '($member)'" }
        }
    }
}

# Reject symlinks, hardlinks, and special entries (devices/FIFOs/sockets) from verbose archive listings.
# Both GNU `tar -tvf` and `bsdtar -tvf` start each entry line with the POSIX type char;
# `unzip -Z -s` starts each entry line with a 10-char mode field (using `?` for unknown type).
def validate-archive-entries-verbose [lines: list<string>, kind: string, raw_url: string]: nothing -> nothing {
    for raw_line in $lines {
        let line = ($raw_line | str trim)
        if $line == "" { continue }
        if $kind == "unzip" {
            if not ($line =~ '^[?ldhbcps-][rwxstST-]{9}\s') { continue }
        }
        let entry_type = ($line | str substring 0..0)
        if $entry_type == "l" {
            error make { msg: $"fetch-archive: unsafe symlink in archive '($raw_url)': '($line)'" }
        } else if $entry_type == "h" {
            error make { msg: $"fetch-archive: unsafe hardlink in archive '($raw_url)': '($line)'" }
        } else if ($entry_type not-in ["-", "d", "?"]) or (($kind != "unzip") and ($entry_type == "?")) {
            error make { msg: $"fetch-archive: unsafe special entry in archive '($raw_url)': '($line)'" }
        }
    }
}

# Defense-in-depth post-extract scan: refuse any symlink/junction inside the extracted tree.
def reject-extracted-symlinks [root: string, raw_url: string]: nothing -> nothing {
    mut stack: list<string> = [$root]
    while ($stack | is-not-empty) {
        let cur = ($stack | last)
        $stack = ($stack | drop 1)
        let entries = (try { ls -a $cur } catch { [] })
        for entry in $entries {
            let p = $entry.name
            let ptype = (try { $p | path type } catch { null })
            if ($ptype == "symlink") or (is-link-or-junction $p) {
                error make { msg: $"fetch-archive: extracted archive '($raw_url)' contains disallowed symlink '($p)'" }
            }
            if $ptype == "dir" {
                $stack = ($stack | append $p)
            }
        }
    }
}

# Return path to a libarchive tar/bsdtar binary ("" if none found).
# Checks --version to avoid treating GNU tar as zip-capable or picking Git Bash GNU tar on Windows.
def resolve-libarchive-tar []: nothing -> string {
    let candidates = if (fs-windows) {
        ["tar", "bsdtar", "C:\\Windows\\System32\\tar.exe"]
    } else {
        ["tar", "bsdtar"]
    }
    for bin in $candidates {
        let available = if ($bin | str contains "\\") or ($bin | str contains "/") {
            (($bin | path type) == "file")
        } else {
            (which $bin | is-not-empty)
        }
        if $available {
            let ver = (run-with-timeout [$bin, "--version"] 10)
            let ver_text = ($ver.stdout + $ver.stderr | str lowercase)
            if ($ver_text | str contains "bsdtar") or ($ver_text | str contains "libarchive") {
                return $bin
            }
        }
    }
    ""
}

# Pick a tar binary for .tar* archives. On Windows, prefer libarchive tar / System32\tar.exe
# so Git Bash GNU tar never misinterprets C:\... paths as remote hostspecs.
def resolve-tar-bin []: nothing -> string {
    if (fs-windows) {
        let bsdtar = (resolve-libarchive-tar)
        if $bsdtar != "" {
            $bsdtar
        } else if (which "tar" | is-not-empty) {
            "tar"
        } else {
            error make { msg: "fetch-archive: 'tar' command not found on PATH" }
        }
    } else {
        if (which "tar" | is-not-empty) {
            "tar"
        } else if (which "bsdtar" | is-not-empty) {
            "bsdtar"
        } else {
            error make { msg: "fetch-archive: 'tar' command not found on PATH" }
        }
    }
}

# Pick a cross-platform .zip extractor without PowerShell Expand-Archive.
def resolve-zip-extractor []: nothing -> record<kind: string, bin: string> {
    let bsdtar = (resolve-libarchive-tar)
    if $bsdtar != "" {
        { kind: "bsdtar", bin: $bsdtar }
    } else if (which "unzip" | is-not-empty) {
        { kind: "unzip", bin: "unzip" }
    } else {
        error make { msg: "fetch-archive: no zip extractor found (need bsdtar/libarchive tar or unzip)" }
    }
}

# Safely remove a staging directory, file, or link without following symlinks/junctions.
def cleanup-staging-path [p: string, --warn]: nothing -> nothing {
    if $p == "" { return }
    let ptype = (try { $p | path type } catch { null })
    if $ptype == null { return }
    let ok = (try {
        if (is-link-or-junction $p) {
            remove-link-only $p
        } else if $ptype == "dir" {
            rm --recursive --force $p
        } else {
            rm -f $p
        }
        true
    } catch { false })
    if (not $ok) and $warn {
        print -e $"[ygg] Warning: fetch-archive: failed to remove staging path '($p)'"
    }
}

# List and validate archive member paths and entry types (rejecting symlinks/hardlinks),
# then extract into extract_dir.
def extract-archive-to-dir [archive_path: string, format: string, extract_dir: string, raw_url: string]: nothing -> nothing {
    let spec = if $format == "zip" {
        let ex = (resolve-zip-extractor)
        if $ex.kind == "bsdtar" {
            {
                kind: "tar",
                list_cmd: [$ex.bin, "-tf", $archive_path],
                verbose_cmd: [$ex.bin, "-tvf", $archive_path],
                extract_cmd: [$ex.bin, "-xf", $archive_path, "-C", $extract_dir]
            }
        } else {
            {
                kind: "unzip",
                list_cmd: [$ex.bin, "-Z1", $archive_path],
                verbose_cmd: [$ex.bin, "-Z", "-s", $archive_path],
                extract_cmd: [$ex.bin, "-q", $archive_path, "-d", $extract_dir]
            }
        }
    } else {
        let tar_bin = (resolve-tar-bin)
        {
            kind: "tar",
            list_cmd: [$tar_bin, "-tf", $archive_path],
            verbose_cmd: [$tar_bin, "-tvf", $archive_path],
            extract_cmd: [$tar_bin, "-xf", $archive_path, "-C", $extract_dir]
        }
    }

    let list_res = (run-with-timeout $spec.list_cmd 60)
    if $list_res.exit_code != 0 {
        let err = if ($list_res.stderr | str trim) != "" { $list_res.stderr | str trim } else { $"exit code ($list_res.exit_code)" }
        error make { msg: $"fetch-archive: failed to inspect archive '($raw_url)': ($err)" }
    }
    validate-archive-members ($list_res.stdout | lines) $raw_url

    let verbose_res = (run-with-timeout $spec.verbose_cmd 60)
    if $verbose_res.exit_code != 0 {
        let err = if ($verbose_res.stderr | str trim) != "" { $verbose_res.stderr | str trim } else { $"exit code ($verbose_res.exit_code)" }
        error make { msg: $"fetch-archive: failed to inspect archive entries '($raw_url)': ($err)" }
    }
    validate-archive-entries-verbose ($verbose_res.stdout | lines) $spec.kind $raw_url

    let ext_res = (run-with-timeout $spec.extract_cmd 120)
    if $ext_res.exit_code != 0 {
        let err = if ($ext_res.stderr | str trim) != "" { $ext_res.stderr | str trim } else { $"exit code ($ext_res.exit_code)" }
        error make { msg: $"fetch-archive: failed to extract archive '($raw_url)': ($err)" }
    }
    reject-extracted-symlinks $extract_dir $raw_url
}

# Cross-platform archive fetcher for setup.nu scripts (RFC/Issue #24).
# Supports http://, https://, file://, and local paths for .tar.gz/.tgz, .tar.xz/.txz,
# .tar.bz2/.tbz2, .tar, and .zip using tar/bsdtar (or unzip fallback on Unix).
# Rejects path traversal, symlinks, hardlinks, and special archive entries before replacing dest.
export def fetch-archive [
    url: string,
    dest: string,
    --version: string = "",
    --sha256: string = "",
    --subpath: string = "",
    --force,
    --dry-run
]: nothing -> nothing {
    let raw_dry = ($env.YGG_DRY_RUN? | default "false" | str lowercase)
    let is_dry = $dry_run or ($raw_dry in ["true", "1"])
    let raw_force = ($env.YGG_FORCE? | default "false" | str lowercase)
    let is_force = $force or ($raw_force in ["true", "1"])

    let format = (detect-archive-format $url)
    let source = (parse-archive-source $url)
    let subpath_parts = if ($subpath != "") {
        validate-relative-subpath $subpath "fetch-archive --subpath"
    } else {
        []
    }
    let expected_sha = ($sha256 | str trim | str lowercase)
    if ($expected_sha != "") and (not ($expected_sha =~ '^[0-9a-f]{64}$')) {
        error make { msg: $"fetch-archive: invalid --sha256 digest '($sha256)' \(expected 64 hex chars\)" }
    }

    let target_dest = (normalize-archive-dest $dest)
    let want_version = ($version | str trim)

    # Idempotency check via <dest>/.version marker (requires at least one entry besides .version)
    if (not $is_force) and ($want_version != "") {
        let version_file = ($target_dest | path join ".version")
        if (($version_file | path type) == "file") {
            let installed_version = (try { open --raw $version_file | str trim } catch { "" })
            if $installed_version == $want_version {
                let entries = (try { ls -a $target_dest } catch { [] })
                let has_content = ($entries | any { |e| ($e.name | path basename) != ".version" })
                if $has_content {
                    return
                }
            }
        }
    }

    if $is_dry {
        print $"[ygg] dry-run: fetch-archive would extract '($url)' to '($target_dest)'"
        return
    }

    let tmp_root = (mktemp --directory --tmpdir ygg-fetch-XXXXXXXX)
    try {
        let archive_path = if $source.is_local {
            if (($source.path | path type) != "file") {
                error make { msg: $"fetch-archive: archive file '($source.path)' does not exist" }
            }
            $source.path
        } else {
            let dl_path = ($tmp_root | path join $"archive.($format)")
            # --raw prevents Nushell from auto-parsing mislabeled Content-Type (e.g. application/json)
            let resp = (http get --raw --full --allow-errors --max-time 120sec $url)
            if $resp.status == null {
                let err = ($resp.error? | default "request failed")
                error make { msg: $"fetch-archive: failed to download '($url)': ($err)" }
            }
            if ($resp.status | into int) != 200 {
                error make { msg: $"fetch-archive: failed to download '($url)': HTTP ($resp.status)" }
            }
            if (($resp.body | describe) not-in ["binary", "string"]) {
                error make { msg: $"fetch-archive: unexpected response body type '($resp.body | describe)' for '($url)'" }
            }
            $resp.body | save --raw -f $dl_path
            $dl_path
        }

        if $expected_sha != "" {
            let actual_sha = (open --raw $archive_path | hash sha256 | str lowercase)
            if $actual_sha != $expected_sha {
                error make { msg: $"fetch-archive: sha256 mismatch for '($url)': expected ($expected_sha), got ($actual_sha)" }
            }
        }

        let dest_parent = ($target_dest | path dirname)
        mkdir $dest_parent
        let nonce = (random chars --length 8)
        let extract_dir = $"($target_dest).extract.($nonce)"
        let staged_next = $"($target_dest).tmp.($nonce)"
        let old_backup = $"($target_dest).old.($nonce)"

        try {
            mkdir $extract_dir
            extract-archive-to-dir $archive_path $format $extract_dir $url

            let source_root = if ($subpath_parts | is-empty) {
                $extract_dir
            } else {
                let candidate = ($subpath_parts | reduce --fold $extract_dir { |seg, acc| $acc | path join $seg })
                if (($candidate | path type) == null) {
                    error make { msg: $"fetch-archive: subpath '($subpath)' not found in archive '($url)'" }
                }
                let base_expanded = ($extract_dir | path expand)
                let cand_expanded = ($candidate | path expand)
                let base_cmp = if (fs-windows) { $base_expanded | str lowercase } else { $base_expanded }
                let cand_cmp = if (fs-windows) { $cand_expanded | str lowercase } else { $cand_expanded }
                let base_prefix = ($base_cmp | str trim --right --char '/' | str trim --right --char '\') + (char path_sep)
                if ($cand_cmp != $base_cmp) and (not ($cand_cmp | str starts-with $base_prefix)) {
                    error make { msg: $"fetch-archive: subpath '($subpath)' escapes extraction directory" }
                }
                $candidate
            }

            let src_type = ($source_root | path type)
            if $src_type == "dir" {
                # mv avoids dereferencing symlinks and redundant copies
                mv $source_root $staged_next
            } else if $src_type == "file" {
                mkdir $staged_next
                mv $source_root ($staged_next | path join ($source_root | path basename))
            } else {
                error make { msg: $"fetch-archive: subpath '($subpath)' is not a file or directory" }
            }
            cleanup-staging-path $extract_dir

            if $want_version != "" {
                $want_version | save -f ($staged_next | path join ".version")
            }

            let had_old = (($target_dest | path type) != null)
            if $had_old {
                mv $target_dest $old_backup
            }
            try {
                mv $staged_next $target_dest
            } catch { |swap_err|
                if $had_old and (($old_backup | path type) != null) {
                    try { mv $old_backup $target_dest } catch { }
                }
                error make { msg: $swap_err.msg }
            }
            if $had_old {
                cleanup-staging-path $old_backup --warn
            }
        } catch { |stage_err|
            cleanup-staging-path $extract_dir
            cleanup-staging-path $staged_next
            error make { msg: $stage_err.msg }
        }

        cleanup-staging-path $tmp_root
    } catch { |err|
        cleanup-staging-path $tmp_root
        error make { msg: $err.msg }
    }
}

def module-dir-map [modules: list<record>]: nothing -> record {
    mut mod_dirs = {}
    for m in $modules {
        let mn = ($m.name? | default "")
        let md = ($m.dir? | default ($m.path? | default ""))
        if ($mn != "") and ($md != "") {
            $mod_dirs = ($mod_dirs | upsert $mn $md)
        }
    }
    $mod_dirs
}

# RFC-015: run `on_change` hooks of resolved link targets as the last step of `apply`.
# A hook fires when the hash of its sources changed, when its key got a LINK / RELINK /
# RETARGET / BACKUP_REPLACE / COPY op, or with --force. An identical command runs once per call; the hashes of all
# its keys (state.hashes."on_change:<module>:<key>") are recorded only on success.
# --dry-run: nothing runs or is recorded (status "dry_run"). YGG_MOCK_PKG_LOG: "hook: <cmd>" is
# logged instead of running (YGG_MOCK_HOOK_FAIL: comma-separated commands that fail in the mock).
# Sandbox without the mock log: nothing runs (status "skipped_sandbox").
export def run-link-hooks [
    ygg_home: string,
    targets: table,
    ops: table,
    --dry-run,
    --force,
    --sandbox: string = "",
    --modules: list<record> = []
]: nothing -> list<record<module: string, keys: list<string>, cmd: string, status: string, stderr: string>> {
    let hook_rows = ($targets | default [] | where { |t| ($t.on_change? | default "") != "" })
    if ($hook_rows | is-empty) {
        return []
    }
    let sb = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    let mock_log = ($env.YGG_MOCK_PKG_LOG? | default "")
    let mock_fail = ($env.YGG_MOCK_HOOK_FAIL? | default "" | split row "," | each { |c| $c | str trim } | where { |c| $c != "" })
    let hashes = ((load-state $ygg_home).hashes? | default {})
    let mod_dirs = (module-dir-map $modules)
    let changed_ops = ["LINK", "RELINK", "RETARGET", "BACKUP_REPLACE", "COPY"]

    # 1-3. One group per (module, key, command); keep the groups that have to fire
    mut fired = []
    for g in ($hook_rows | group-by --to-table module key on_change) {
        let rows = $g.items
        let first_row = ($rows | first)
        let module = $first_row.module
        let key = $first_row.key
        let cmd = $first_row.on_change
        let raw_base = ($mod_dirs | get -o $module | default ($ygg_home | path join "modules" $module))
        let base_dir = (try { $raw_base | path expand } catch { $raw_base })
        let current = (hash-watch-set ($rows | get src | uniq) $base_dir)
        let hkey = ("on_change:" + $module + ":" + $key)
        let prev = ($hashes | get -o $hkey | default "")
        let op_hit = ($ops | default [] | any { |o| ($o.module == $module) and ($o.key == $key) and ($o.op in $changed_ops) })
        if $force or ($current != $prev) or $op_hit {
            $fired = ($fired | append { module: $module, key: $key, cmd: $cmd, hkey: $hkey, hash: $current })
        }
    }

    # 4-5. Deduplicate by command, run once, record the hashes of all keys on success
    mut results = []
    mut new_hashes = {}
    for c in ($fired | group-by --to-table cmd) {
        let items = $c.items
        let cmd = $c.cmd
        let modules = ($items | get module | uniq | str join ",")
        let keys = ($items | get key)
        let outcome = if $dry_run {
            { status: "dry_run", stderr: "" }
        } else if ($mock_log != "") {
            $"hook: ($cmd)\n" | save --append $mock_log
            if ($cmd in $mock_fail) {
                { status: "failed", stderr: "mock hook failure" }
            } else {
                { status: "ok", stderr: "" }
            }
        } else if ($sb != "") {
            { status: "skipped_sandbox", stderr: "" }
        } else {
            let res = (run-with-timeout ["nu", "-c", $cmd] 30 --label $"[hooks] ($modules): ($keys | str join ', ')" --soft-fail)
            if $res.exit_code == 0 {
                { status: "ok", stderr: "" }
            } else {
                let err = ($res.stderr | str trim)
                { status: "failed", stderr: (if ($err != "") { $err } else { $"exit code ($res.exit_code)" }) }
            }
        }
        if ($outcome.status == "failed") {
            progress-clear-line
            for k in $keys {
                print -e $"[ygg] Warning: on_change for '($k)' failed: ($outcome.stderr)"
            }
        }
        if ($outcome.status == "ok") {
            for it in $items {
                $new_hashes = ($new_hashes | upsert $it.hkey $it.hash)
            }
        }
        $results = ($results | append { module: $modules, keys: $keys, cmd: $cmd, status: $outcome.status, stderr: $outcome.stderr })
    }

    if ($new_hashes | columns | is-not-empty) {
        let st = (load-state $ygg_home)
        save-state $ygg_home ($st | upsert hashes (($st.hashes? | default {}) | merge $new_hashes))
    }
    $results
}

def to-str-list [value: any]: nothing -> list<string> {
    if $value == null {
        []
    } else if (($value | describe) starts-with "list") {
        $value
    } else {
        [$value]
    }
}

# RFC-055 p.1/p.2 + RFC-057 p.4: managers are whitelisted (SERVICE_MANAGERS); the service name is
# validated in preflight-check, on Windows it is passed as an argument (never interpolated).
def build-service-cmd [manager: string, action: string, service: string]: nothing -> list<string> {
    if $manager == "systemd-user" {
        ["systemctl", "--user", $action, $service]
    } else if $manager == "systemd-system" {
        ["sudo", "systemctl", $action, $service]
    } else if $manager == "windows" {
        if $action == "enable" {
            ["powershell", "-NoProfile", "-Command", "Set-Service -Name $args[0] -StartupType Automatic", $service]
        } else {
            ["powershell", "-NoProfile", "-Command", "Restart-Service -Name $args[0]", $service]
        }
    } else if $manager == "launchd" {
        # RFC-055 p.7: the manifest names only the label; the plist path and the gui/<uid> domain
        # target are derived here (argv runs without a shell, so `~` would never expand).
        # `load -w` is kept over `bootstrap`: it is idempotent for an already loaded agent.
        if $action == "enable" {
            ["launchctl", "load", "-w", ($nu.home-dir | path join "Library" "LaunchAgents" $"($service).plist")]
        } else {
            ["launchctl", "kickstart", "-k", $"gui/(^id -u | str trim)/($service)"]
        }
    } else {
        error make { msg: $"unsupported service manager '($manager)'" }
    }
}

# Return ops whose link key, raw destination or expanded destination equals a trigger (no basename/suffix matching).
def matching-service-ops [ops_list: any, triggers: any, raw_by_link: record = {}]: nothing -> list<record> {
    let trig_list = (to-str-list $triggers | each { |t| $t | into string })
    let all = ($ops_list | default [])
    if ($trig_list | is-empty) or ($all | is-empty) {
        return []
    }

    $all | where { |op|
        let key = ($op.key? | default "")
        let dest = ($op.dest? | default "")
        let raws = ([($op.dest_raw? | default "")] | append ($raw_by_link | get -o $"($op.module? | default "")\u{1f}($key)" | default []) | where { |r| $r != "" })
        $trig_list | any { |trig|
            ($key == $trig) or ($dest == $trig) or ($trig in $raws)
        }
    }
}

# Aggregate hash of existing source paths for matched service trigger ops (excludes PRUNE, CONFLICT, dir_copy preserved).
def hash-service-ops [ygg_home: string, matched_ops: list<record>, mod_dirs: record]: nothing -> string {
    let src_ops = ($matched_ops
        | where { |o|
            (($o.op? | default "") not-in ["PRUNE", "CONFLICT"]) and (($o.detail? | default "") != "dir_copy preserved") and (($o.src? | default "") != "")
        }
        | each { |o| { mod_key: ($o.module? | default ""), src: $o.src } })
    if ($src_ops | is-empty) {
        return ""
    }
    mut entries = []
    for g in ($src_ops | group-by --to-table mod_key) {
        let mod_name = $g.mod_key
        let raw_base = if ($mod_name != "") {
            $mod_dirs | get -o $mod_name | default ($ygg_home | path join "modules" $mod_name)
        } else {
            $ygg_home
        }
        let base_dir = (try { $raw_base | path expand } catch { $raw_base })
        let existing_srcs = ($g.items | get src | uniq | where { |s|
            let has_wc = ($s | str contains "*") or ($s | str contains "?")
            if $has_wc { false } else { (($s | path type) in ["file", "dir"]) }
        })
        if ($existing_srcs | is-not-empty) {
            let h = (hash-watch-set $existing_srcs $base_dir)
            $entries = ($entries | append $"($mod_name):($h)")
        }
    }
    if ($entries | is-empty) {
        return ""
    }
    $entries | sort | str join "\n" | hash sha256
}

# RFC-037: Declarative management of system daemons and services
export def run-service-actions [
    ygg_home: string,
    plan: record,
    ops: any,
    --dry-run,
    --force,
    --sandbox: string = ""
]: nothing -> list<record> {
    let services = ($plan.services? | default {})
    if not (($services | describe) starts-with "record") or ($services | columns | is-empty) {
        return []
    }

    let changed_ops_names = ["LINK", "RELINK", "RETARGET", "BACKUP_REPLACE", "COPY"]
    let all_ops = ($ops | default [])

    let configs = (parse-services-tree $services)
    if ($configs | is-empty) {
        return []
    }

    let mock_log = ($env.YGG_MOCK_PKG_LOG? | default "")
    let mock_fail = ($env.YGG_MOCK_SERVICE_FAIL? | default "" | split row "," | each { |c| $c | str trim } | where { |c| $c != "" })
    let sb = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }

    let hashes = ((load-state $ygg_home).hashes? | default {})
    let mod_dirs = (module-dir-map ($plan.modules? | default []))
    mut raw_by_link = {}
    for l in ($plan.links? | default []) {
        let k = $"($l.module? | default "")\u{1f}($l.key? | default "")"
        $raw_by_link = ($raw_by_link | upsert $k (($raw_by_link | get -o $k | default []) | append ($l.dest_raw? | default "")))
    }

    mut scheduled = []

    for cfg in $configs {
        let data = $cfg.data
        let mgr = $cfg.manager

        # 1. enable
        let enable_list = (to-str-list ($data.enable? | default []))
        for svc in $enable_list {
            # RFC-055 p.3: enable runs once (svc:<mgr>:<svc> in state.hashes); --force resets the cache
            let hkey = $"svc:($mgr):($svc)"
            if (not $force) and (($hashes | get -o $hkey) != null) { continue }
            $scheduled = ($scheduled | append { service: $svc, action: "enable", manager: $mgr, hkey: $hkey, hash: "enabled" })
        }

        # 2-3. reload_on_change / restart_on_change (with target hashes for roll-forward recovery)
        for pair in [
            { key: "reload_on_change", action: "reload" },
            { key: "restart_on_change", action: "restart" }
        ] {
            let act_map = ($data | get -o $pair.key | default {})
            if not (($act_map | describe) starts-with "record") { continue }
            for svc in ($act_map | columns) {
                let triggers = ($act_map | get $svc)
                let matched_all = (matching-service-ops $all_ops $triggers $raw_by_link)
                if ($matched_all | is-empty) { continue }
                let hkey = $"svc:($mgr):($svc):($pair.action)"
                let prev_hash = ($hashes | get -o $hkey | default "")
                let cur_hash = (hash-service-ops $ygg_home $matched_all $mod_dirs)
                let op_hit = ($matched_all | any { |o| ($o.op? | default "") in $changed_ops_names })
                let hash_changed = ($cur_hash != "") and ($cur_hash != $prev_hash)
                if $op_hit or $hash_changed {
                    $scheduled = ($scheduled | append { service: $svc, action: $pair.action, manager: $mgr, hkey: $hkey, hash: $cur_hash })
                }
            }
        }
    }

    if ($scheduled | is-empty) {
        return []
    }

    # Deduplicate scheduled actions by (service, action, manager)
    let deduped = ($scheduled | uniq-by service action manager)

    mut results = []
    mut new_hashes = {}
    for item in $deduped {
        let svc = $item.service
        let action = $item.action
        let mgr = $item.manager
        let cmd_argv = (build-service-cmd $mgr $action $svc)
        let cmd_str = ($cmd_argv | str join " ")

        let outcome = if $dry_run {
            print $"[ygg] \(dry-run\) SERVICE ($svc) \(($action) ($mgr)\)"
            { status: "dry_run", stderr: "" }
        } else if ($mock_log == "") and ($sb != "") {
            { status: "skipped_sandbox", stderr: "" }
        } else if ($mgr == "systemd-system") and not (sudo-available) {
            { status: "failed", stderr: "sudo is not available without a password (non-interactive)" }
        } else if ($mock_log != "") {
            $"service: ($cmd_str)\n" | save --append $mock_log
            if ($svc in $mock_fail) or ($cmd_str in $mock_fail) {
                { status: "failed", stderr: "mock service failure" }
            } else {
                { status: "ok", stderr: "" }
            }
        } else {
            try {
                let no_tty = (prepare-sudo-for-progress ($mgr == "systemd-system") false)
                let res = (run-with-timeout $cmd_argv 30 --label $"[services] ($action) ($svc) \(($mgr)\)" --no-tty-progress=$no_tty)
                if $res.exit_code == 0 {
                    { status: "ok", stderr: "" }
                } else {
                    let err = ($res.stderr | str trim)
                    { status: "failed", stderr: (if ($err != "") { $err } else { $"exit code ($res.exit_code)" }) }
                }
            } catch { |e|
                { status: "failed", stderr: $e.msg }
            }
        }

        if ($outcome.status == "ok") and ($item.hash != "") {
            $new_hashes = ($new_hashes | upsert $item.hkey $item.hash)
        }

        if ($outcome.status == "failed") {
            progress-clear-line
            print -e $"[ygg] Warning: service action failed for '($svc)': ($outcome.stderr)"
        }

        $results = ($results | append {
            service: $svc,
            action: $action,
            manager: $mgr,
            cmd: $cmd_str,
            status: $outcome.status,
            stderr: $outcome.stderr
        })
    }

    if ($new_hashes | columns | is-not-empty) {
        let st = (load-state $ygg_home)
        save-state $ygg_home ($st | upsert hashes (($st.hashes? | default {}) | merge $new_hashes))
    }

    $results
}

