# src/link/windows.nu
# Windows Non-Admin directory links (RFC-006), .cmd shims, and BACKUP_REPLACE lock probing (ADR-02)

use ../types.nu [LinkCreateResult]
use ../state.nu [fs-windows, to-win32-path]
use primitives.nu [is-link-or-junction, normalize-case]

# Create a directory link on Windows without admin rights (RFC-006):
# mklink /J (junction) -> mklink /D (dir symlink) -> cp -r (type "dir_copy", not auto-synced).
# On a non-Windows host (YGG_HOST_OS_OVERRIDE=windows in tests) a symlink emulates the junction.
export def create-windows-dir-link [src: string, dest: string]: nothing -> LinkCreateResult {
    if ($nu.os-info.family != "windows") {
        let r = (^ln -sfn $src $dest | complete)
        return { ok: ($r.exit_code == 0), type: "junction", stderr: $r.stderr }
    }
    let win_dest = (to-win32-path $dest)
    let win_src = (to-win32-path $src)
    let res_j = (try { ^cmd /c mklink /J $win_dest $win_src | complete } catch { |e| { exit_code: 1, stdout: "", stderr: $e.msg } })
    if $res_j.exit_code == 0 {
        return { ok: true, type: "junction", stderr: "" }
    }
    let res_d = (try { ^cmd /c mklink /D $win_dest $win_src | complete } catch { |e| { exit_code: 1, stdout: "", stderr: $e.msg } })
    if $res_d.exit_code == 0 {
        return { ok: true, type: "symlink", stderr: "" }
    }
    try {
        cp -r $src $dest
        print -e $"[ygg] Warning: cannot create junction or symlink for '($dest)'; fell back to a directory copy \(dir_copy, not synchronized automatically\)."
        { ok: true, type: "dir_copy", stderr: "" }
    } catch { |e|
        { ok: false, type: "", stderr: ([$res_j.stderr, $res_d.stderr, $e.msg] | str join " | ") }
    }
}

# Generate a .cmd shim for .nu / .ps1 executable scripts in bin/ on Windows
export def write-cmd-shim [dest: string, --if-missing]: nothing -> string {
    let ext = ($dest | path parse | get extension)
    let parent_name = ($dest | path dirname | path basename)
    if ($parent_name == "bin") and ($ext in ["nu", "ps1"]) {
        let stem = ($dest | path parse | get stem)
        let cmd_shim = (($dest | path dirname) | path join $"($stem).cmd")
        if $if_missing and (($cmd_shim | path type) == "file") and (try { open --raw $cmd_shim | str contains "setlocal" } catch { false }) {
            return $cmd_shim
        }
        let shim_content = if ($ext == "nu") {
            $"@echo off\r\nsetlocal\r\nnu \"%~dp0($dest | path basename)\" %*\r\n"
        } else {
            $"@echo off\r\nsetlocal\r\npwsh -NoProfile -ExecutionPolicy Bypass -File \"%~dp0($dest | path basename)\" %*\r\n"
        }
        $shim_content | save -f $cmd_shim
        return $cmd_shim
    }
    ""
}

# Recover an orphaned `<dest>.ygg-probe` left behind if a previous run was killed between the two moves
def recover-orphaned-probe [dest: string, module_name: string, key: string]: nothing -> record<module: string, key: string, reason: string, detail: string> {
    let clean_dest = ($dest | str replace --regex '(?<=[^:/\\])[/\\]+$' '')
    if ($clean_dest == "") or ($clean_dest | str contains "*") or ($clean_dest | str contains "?") {
        return { module: "", key: "", reason: "", detail: "" }
    }
    let probe = ($clean_dest + ".ygg-probe")
    let probe_pt = (try { $probe | path type } catch { null })
    if ($probe_pt not-in ["file", "dir"]) {
        return { module: "", key: "", reason: "", detail: "" }
    }
    let dest_pt = (try { $clean_dest | path type } catch { null })
    if ($dest_pt != null) {
        return {
            module: $module_name
            key: $key
            reason: "target_locked"
            detail: ("orphaned lock probe '" + $probe + "' exists alongside '" + $clean_dest + "' — inspect both and remove the stale one before re-running ygg apply")
        }
    }
    let rec_err = (try {
        mv $probe $clean_dest
        ""
    } catch { |e|
        $e.msg | lines | where { |l| ($l | str trim) != "" } | get -o 0 | default "locked" | str trim
    })
    if $rec_err != "" {
        return {
            module: $module_name
            key: $key
            reason: "target_locked"
            detail: ("could not recover orphaned lock probe '" + $probe + "' -> '" + $clean_dest + "' (" + $rec_err + ") — restore it manually and re-run ygg apply")
        }
    }
    print -e $"[ygg] Recovered orphaned lock probe '($probe)' -> '($clean_dest)'"
    { module: "", key: "", reason: "", detail: "" }
}

# Probe BACKUP_REPLACE targets for active file/directory locks on Windows before mutating the host (#22, ADR-02)
export def probe-locked-targets [ops: table]: nothing -> list<record<module: string, key: string, reason: string, detail: string>> {
    let mock_raw = ($env.YGG_MOCK_LOCKED_PATHS? | default "")
    let has_mock = (($mock_raw | str trim) != "")
    if (not $has_mock) and (not (fs-windows)) {
        return []
    }
    let mock_list = if $has_mock {
        $mock_raw | split row "," | each { |p| $p | str trim } | where { |p| $p != "" } | each { |p| normalize-case $p }
    } else {
        []
    }
    mut problems = []
    mut blocked_dests = []
    if not $has_mock {
        # Auto-recover orphaned `.ygg-probe` entries before checking BACKUP_REPLACE
        # (a target renamed to `.ygg-probe` looks missing to compute-link-ops and shows up as LINK/COPY)
        mut seen_dests = []
        for row in $ops {
            let dest = ($row.dest? | default "")
            if $dest == "" { continue }
            let clean_dest = ($dest | str replace --regex '(?<=[^:/\\])[/\\]+$' '')
            let norm = (normalize-case $clean_dest)
            if $norm in $seen_dests { continue }
            $seen_dests = ($seen_dests | append $norm)
            let rec_prob = (recover-orphaned-probe $clean_dest ($row.module? | default "") ($row.key? | default ""))
            if $rec_prob.reason != "" {
                $problems = ($problems | append $rec_prob)
                $blocked_dests = ($blocked_dests | append $norm)
            }
        }
    }
    for row in ($ops | where { |o| $o.op == "BACKUP_REPLACE" }) {
        let dest = $row.dest
        let clean_dest = ($dest | str replace --regex '(?<=[^:/\\])[/\\]+$' '')
        if (normalize-case $clean_dest) in $blocked_dests {
            continue
        }
        let pt = (try { $dest | path type } catch { null })
        if ($pt not-in ["file", "dir"]) or (is-link-or-junction $dest) {
            continue
        }
        if $has_mock {
            if ((normalize-case $dest) in $mock_list) {
                $problems = ($problems | append {
                    module: $row.module
                    key: $row.key
                    reason: "target_locked"
                    detail: ("'" + $dest + "' is in use by another process (mock) — close the program using it and re-run ygg apply")
                })
            }
            continue
        }
        let probe = ($clean_dest + ".ygg-probe")
        let mv_err = (try {
            mv $clean_dest $probe
            ""
        } catch { |e|
            $e.msg | lines | where { |l| ($l | str trim) != "" } | get -o 0 | default "locked" | str trim
        })
        if $mv_err != "" {
            $problems = ($problems | append {
                module: $row.module
                key: $row.key
                reason: "target_locked"
                detail: ("'" + $dest + "' is in use by another process (" + $mv_err + ") — close the program using it and re-run ygg apply")
            })
            continue
        }
        try {
            mv $probe $clean_dest
        } catch { |e|
            let back_err = ($e.msg | lines | where { |l| ($l | str trim) != "" } | get -o 0 | default $e.msg | str trim)
            error make { msg: ("lock probe: '" + $clean_dest + "' is now at '" + $probe + "' and could not be moved back (" + $back_err + "); restore it manually: move \"" + $probe + "\" \"" + $clean_dest + "\"") }
        }
    }
    $problems
}
