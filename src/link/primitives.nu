# src/link/primitives.nu
# Low-level link/junction inspection, removal, normalization, atomic swap, and FS error classification

use ../types.nu [FsErrorInfo]
use ../state.nu [to-win32-path]

# Make a file executable (owner) if it is not already; chmod stderr is suppressed.
# `ls -lD` mode is a 9-char string ("rwxr-xr-x") without a type char;
# `ls -lD` is lstat, so stat the resolved path to inspect the real mode of a symlinked source.
export def ensure-executable [p: string]: nothing -> nothing {
    let mode = (try { ls -lD ($p | path expand) | get -o 0.mode | default "" } catch { "" })
    if ($mode | str length) >= 9 {
        let m9 = ($mode | str substring (($mode | str length) - 9)..)
        if not ($m9 =~ '^..x') {
            try { ^chmod +x $p | complete | ignore } catch { }
        }
    }
}

# Check if target path is a symlink or NTFS junction (including dangling ones).
# `path type` uses symlink_metadata: Rust reports name-surrogate reparse points (symlinks, junctions)
# as "symlink". Other reparse points (OneDrive/Cloud Files placeholders, WOF, AppExecLink) are real
# data and must NOT be treated as links, so no generic ReparsePoint attribute probe is done.
export def is-link-or-junction [path: string]: nothing -> bool {
    ($path | path type) == "symlink"
}

# Safely remove ONLY the symlink or junction without deleting target folder contents.
# Raises an error if called on a real directory.
export def remove-link-only [path: string]: nothing -> nothing {
    let is_link = (is-link-or-junction $path)
    let ptype: any = ($path | path type)

    if not $is_link {
        if ($ptype == "dir") {
            error make { msg: $"Cannot remove real directory '($path)' with remove-link-only" }
        }
    }

    if ($ptype == null) and not $is_link {
        return
    }

    if ($nu.os-info.family == "windows") {
        let win_path = (to-win32-path $path)
        if $is_link {
            # rmdir (strictly without /S!) removes a junction / directory symlink itself
            let rmdir_res = (try { ^cmd /c rmdir $win_path | complete } catch { { exit_code: 1, stderr: "" } })
            if $rmdir_res.exit_code != 0 {
                # `del` on a link to a directory deletes the files of its TARGET: only a file
                # symlink (or a dangling one) may fall back to del
                let points_to_dir = (try { ($path | path expand | path type) == "dir" } catch { false })
                if $points_to_dir {
                    error make { msg: $"Failed to remove directory link '($path)': ($rmdir_res.stderr | str trim)" }
                }
                try { ^cmd /c del /f /q $win_path | complete | ignore } catch { }
            }
        } else {
            try { ^cmd /c del /f /q $win_path | complete | ignore } catch { }
        }
        # cmd's del reports success even when nothing was removed
        if (($path | path type) != null) {
            error make { msg: $"Failed to remove link '($path)'" }
        }
    } else {
        # Unix: strictly rm without -r
        let rm_res = (^rm $path | complete)
        if $rm_res.exit_code != 0 {
            error make { msg: $"Failed to remove link '($path)': ($rm_res.stderr)" }
        }
    }
}

# Normalize a path for comparison/grouping (RFC-009): on Windows strip \\?\ and UNC\ prefixes,
# unify separators to "\" and compare case-insensitively; on Unix only trim a trailing "/".
export def normalize-case [p: string]: nothing -> string {
    if ($nu.os-info.family == "windows") {
        $p | str replace --regex '^\\\\\?\\(UNC\\)?' '' | str replace -a "/" "\\" | str trim -r -c "\\" | str lowercase
    } else {
        $p | str trim -r -c "/"
    }
}

# Literal (unresolved) target of a link as an absolute path; "" when it cannot be read.
# On Windows `ls -lD` may leave `target` empty for NTFS junctions -> ask PowerShell (no $"..." with "[").
export def link-literal-target [dest: string]: nothing -> string {
    let t = (try { ls -lD $dest | get -o 0.target | default "" } catch { "" })
    let raw = if ($t != "") or ($nu.os-info.family != "windows") {
        $t
    } else {
        let esc = ($dest | str replace --all "'" "''")
        let cmd = ("(Get-Item -LiteralPath '" + $esc + "' -Force).Target | Select-Object -First 1")
        try { (^powershell -NoProfile -Command $cmd | complete).stdout | str trim } catch { "" }
    }
    if ($raw == "") or ($raw =~ '^(/|[A-Za-z]:|\\\\)') {
        $raw
    } else {
        $dest | path dirname | path join $raw
    }
}

# True when `dest` is a link/junction that already resolves to `src` (RFC-009):
# 1) both resolved paths via built-in `path expand` (avoids spawning PowerShell for NTFS junctions);
# 2) literal target vs src without resolving symlinks (handles dangling links).
export def link-target-matches [dest: string, src: string]: nothing -> bool {
    if not (is-link-or-junction $dest) {
        return false
    }
    if (($dest | path exists) and ($src | path exists)) {
        if ((normalize-case ($dest | path expand)) == (normalize-case ($src | path expand))) {
            return true
        }
    }
    let literal = (link-literal-target $dest)
    let lexical_src = (normalize-case ($src | path expand -n))
    if ($literal != "") and ((normalize-case ($literal | path expand -n)) == $lexical_src) {
        return true
    }
    false
}

# Atomically replace an existing symlink on Unix: temp link in the same directory + rename(2).
# Nushell's builtin `mv` is forbidden here: with link -> dir it moves tmp INSIDE the directory.
export def swap-symlink-atomic [src: string, dest: string]: nothing -> nothing {
    let tmp = $"($dest).ygg-tmp-(random chars --length 8)"
    ^ln -s $src $tmp
    # GNU: -T; BSD/macOS: -h
    let no_follow = if ($nu.os-info.name == "macos") { "-hf" } else { "-Tf" }
    let res = (^mv $no_follow $tmp $dest | complete)
    if $res.exit_code != 0 {
        ^rm -f $tmp | complete | ignore
        ^ln -sfn $src $dest
    }
}

# Classify a filesystem error message to detect Windows file/directory locks (#22)
export def classify-fs-error [msg: string, --dir-target]: nothing -> FsErrorInfo {
    let low = ($msg | str lowercase)
    let is_locked = (
        ($low | str contains "os error 32")
        or ($low | str contains "os error 33")
        or ($low | str contains "being used by another process")
        or ($dir_target and ($low | str contains "os error 5"))
    )
    if $is_locked {
        { kind: "locked", hint: "is in use by another process — close it and re-run ygg apply" }
    } else {
        { kind: "other", hint: "" }
    }
}

export def append-lock-hint [dest: string, err: string, dir_target: bool]: nothing -> string {
    let { kind: $kind, hint: $hint } = (classify-fs-error $err --dir-target=$dir_target)
    if $kind == "locked" {
        $err + "\n    '" + $dest + "' " + $hint
    } else {
        $err
    }
}
