# src/sdk/archive.nu
# Cross-platform archive fetcher and safe extractor for setup.nu scripts.

use ../state.nu [expand-target-path, fs-windows]
use ../link.nu [is-link-or-junction, remove-link-only]
use ../pkg.nu [run-with-timeout]
use fs.nu [is-path-absolute]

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

# Convert command stdout (string or non-UTF-8 binary, e.g. localized tar -tvf dates on Windows) to lines.
def stdout-to-lines [out: any]: nothing -> list<string> {
    let text = if (($out | describe) == "binary") {
        try { $out | decode utf-8 } catch { $out | decode iso-8859-1 }
    } else {
        $out | into string
    }
    $text | lines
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
    validate-archive-members (stdout-to-lines $list_res.stdout) $raw_url

    let verbose_res = (run-with-timeout $spec.verbose_cmd 60)
    if $verbose_res.exit_code != 0 {
        let err = if ($verbose_res.stderr | str trim) != "" { $verbose_res.stderr | str trim } else { $"exit code ($verbose_res.exit_code)" }
        error make { msg: $"fetch-archive: failed to inspect archive entries '($raw_url)': ($err)" }
    }
    validate-archive-entries-verbose (stdout-to-lines $verbose_res.stdout) $spec.kind $raw_url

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
