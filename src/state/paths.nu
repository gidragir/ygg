# src/state/paths.nu
# Yggdrasil configuration manager — path resolution & OS detection utilities

use ../types.nu HostOs

# Get YGG_HOME directory path (defaults to ~/.ygg)
export def get-ygg-home []: nothing -> string {
    let env_home = ($env.YGG_HOME? | default "")
    if ($env_home != "") {
        $env_home | path expand
    } else {
        "~/.ygg" | path expand
    }
}

# Ensure YGG_HOME is explicitly set when running in sandbox mode
export def assert-sandbox-home [sandbox: string]: nothing -> nothing {
    let effective = if ($sandbox != "") {
        $sandbox
    } else {
        ($env.YGG_SANDBOX? | default "")
    }

    if ($effective != "") {
        let env_home = ($env.YGG_HOME? | default "")
        if ($env_home == "") {
            error make { msg: "Running with --sandbox or YGG_SANDBOX requires explicit YGG_HOME to prevent mutating host ~/.ygg" }
        }
    }
}

# Ensure base directory structure in YGG_HOME
export def ensure-ygg-dirs [ygg_home: string]: nothing -> nothing {
    mkdir ($ygg_home | path join "modules")
    mkdir ($ygg_home | path join ".state" "backups")
    mkdir ($ygg_home | path join ".state" "env")
}

# Physical filesystem strategy (RFC-006): 3-way copies for files, junctions for directories, ACL
# instead of chmod. Always on a real Windows host, whatever YGG_HOST_OS_OVERRIDE says (there is no
# native `ln -s`); on Unix only with the override "windows" (tests emulate junctions with symlinks).
# Scopes and package managers keep following the logical OS from detect-host-os.
export def fs-windows []: nothing -> bool {
    ($nu.os-info.family == "windows") or (($env.YGG_HOST_OS_OVERRIDE? | default "" | str lowercase) == "windows")
}

# Detect host OS, distribution, and auto-discovered scopes
export def detect-host-os []: nothing -> HostOs {
    let override = ($env.YGG_HOST_OS_OVERRIDE? | default "")
    if ($override != "") {
        let o = ($override | str lowercase)
        if ($o == "windows") {
            return { os: "windows", distro: "windows", auto_scopes: ["windows"] }
        } else if ($o in ["macos", "darwin"]) {
            return { os: "macos", distro: "macos", auto_scopes: ["macos", "unix", "darwin"] }
        } else if ($o == "cachyos") {
            return { os: "linux", distro: "cachyos", auto_scopes: ["linux", "unix", "cachyos", "arch"] }
        } else if ($o == "arch") {
            return { os: "linux", distro: "arch", auto_scopes: ["linux", "unix", "arch"] }
        } else if ($o in ["ubuntu", "debian", "pop", "mint"]) {
            return { os: "linux", distro: $o, auto_scopes: (["linux", "unix", $o, "debian"] | uniq) }
        } else if ($o in ["fedora", "rhel", "centos"]) {
            return { os: "linux", distro: $o, auto_scopes: (["linux", "unix", $o, "fedora", "rhel"] | uniq) }
        } else if ($o in ["opensuse", "sles", "opensuse-tumbleweed", "opensuse-leap"]) {
            return { os: "linux", distro: $o, auto_scopes: (["linux", "unix", $o, "opensuse", "suse"] | uniq) }
        } else if ($o == "linux") {
            return { os: "linux", distro: "linux", auto_scopes: ["linux", "unix"] }
        } else {
            return { os: $o, distro: $o, auto_scopes: [$o] }
        }
    }

    if ($nu.os-info.family == "windows") {
        return { os: "windows", distro: "windows", auto_scopes: ["windows"] }
    }

    if ($nu.os-info.family == "macos") or ($nu.os-info.name == "darwin") {
        return { os: "macos", distro: "macos", auto_scopes: ["macos", "unix", "darwin"] }
    }

    # Linux / Unix
    mut distro = "linux"
    mut scopes = ["linux", "unix"]

    if ("/etc/os-release" | path exists) {
        let lines = (open --raw "/etc/os-release" | lines)
        mut id_val = ""
        mut id_like_val = ""

        for line in $lines {
            let trimmed = ($line | str trim)
            if ($trimmed | str starts-with "ID=") {
                $id_val = ($trimmed | str substring 3.. | str trim -c '"' | str trim -c "'" | str lowercase)
            } else if ($trimmed | str starts-with "ID_LIKE=") {
                $id_like_val = ($trimmed | str substring 8.. | str trim -c '"' | str trim -c "'" | str lowercase)
            }
        }

        if ($id_val != "") {
            $distro = $id_val
            $scopes = ($scopes | append $id_val)
        }

        if ($id_like_val != "") {
            for like_item in ($id_like_val | split row " ") {
                let clean_like = ($like_item | str trim)
                if ($clean_like != "") {
                    $scopes = ($scopes | append $clean_like)
                }
            }
        }
    }

    {
        os: "linux",
        distro: $distro,
        auto_scopes: ($scopes | uniq)
    }
}

def is-path-under [path: string, base: string]: nothing -> bool {
    if ($base == "") {
        return false
    }
    let sep = (char path_sep)
    let p_norm = if ($nu.os-info.family == "windows") { ($path | str lowercase) } else { $path }
    let b_raw = if ($nu.os-info.family == "windows") { ($base | str lowercase) } else { $base }
    let b_clean = ($b_raw | str trim -r -c "/" | str trim -r -c "\\")
    if ($b_clean == "") or ($b_clean =~ '^[a-z]:$') {
        return false
    }
    ($p_norm == $b_clean) or ($p_norm | str starts-with $"($b_clean)($sep)")
}

# Documents folder from the "User Shell Folders" registry value, without spawning a process.
# Returns "" when unavailable. YGG_MOCK_DOCUMENTS_REG replaces the registry read on any OS.
def documents-dir-from-registry []: nothing -> string {
    let mock = ($env.YGG_MOCK_DOCUMENTS_REG? | default "")
    let raw = if ($mock != "") {
        $mock
    } else if ($nu.os-info.family == "windows") {
        try { registry query --hkcu 'Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders' Personal | get value | into string } catch { "" }
    } else {
        ""
    }
    mut dir = $raw
    for m in ($raw | parse --regex '%(?<name>[^%]+)%') {
        let key = ($env | columns | where { |c| ($c | str lowercase) == ($m.name | str lowercase) } | get -o 0)
        if $key != null {
            $dir = ($dir | str replace --all $"%($m.name)%" ($env | get $key | into string))
        }
    }
    # An unexpanded placeholder means the value cannot be trusted
    if ($dir =~ '%[^%]+%') { "" } else { $dir }
}

# Resolve the user's Documents folder (honoring Windows MyDocuments redirection), honoring YGG_DOCUMENTS_DIR cache.
export def resolve-documents-dir []: nothing -> string {
    let cached = ($env.YGG_DOCUMENTS_DIR? | default "")
    if ($cached != "") {
        return $cached
    }
    let from_reg = (documents-dir-from-registry)
    if ($from_reg != "") {
        return $from_reg
    }
    if ($nu.os-info.family == "windows") {
        let pwsh_res = if (which pwsh | is-not-empty) {
            try { ^pwsh -NoProfile -NonInteractive -Command "[Environment]::GetFolderPath('MyDocuments')" | complete } catch { { exit_code: 1, stdout: "" } }
        } else if (which powershell.exe | is-not-empty) {
            try {
                do {
                    hide-env -i PSModulePath
                    ^powershell.exe -NoProfile -NonInteractive -Command "[Environment]::GetFolderPath('MyDocuments')" | complete
                }
            } catch { { exit_code: 1, stdout: "" } }
        } else if (which powershell | is-not-empty) {
            try {
                do {
                    hide-env -i PSModulePath
                    ^powershell -NoProfile -NonInteractive -Command "[Environment]::GetFolderPath('MyDocuments')" | complete
                }
            } catch { { exit_code: 1, stdout: "" } }
        } else {
            { exit_code: 1, stdout: "" }
        }
        let { exit_code: $code, stdout: $out } = $pwsh_res
        let resolved = ($out | str trim)
        if ($code == 0) and ($resolved != "") {
            return $resolved
        }
    }
    (("~" | path expand) | path join "Documents")
}

# Expand target paths with support for ~, $APPDATA, $LOCALAPPDATA, $DOCUMENTS
# and full re-rooting inside sandbox when specified or YGG_SANDBOX is set.
# Marked `--env` so Windows $DOCUMENTS lookup is cached in $env.YGG_DOCUMENTS_DIR across sequential calls.
export def --env expand-target-path [raw_path: string, --sandbox: string = ""]: nothing -> string {
    let sb = if ($sandbox != "") {
        $sandbox
    } else {
        ($env.YGG_SANDBOX? | default "")
    }

    let norm = $raw_path

    if ($norm == "~") {
        if ($sb != "") {
            return $sb
        } else {
            return ("~" | path expand)
        }
    }

    if ($norm | str starts-with "~/") or ($norm | str starts-with "~\\") {
        let rel = ($norm | str substring 2.. | str replace --all "/" (char path_sep) | str replace --all "\\" (char path_sep))
        if ($sb != "") {
            return ($sb | path join $rel)
        } else {
            return (("~" | path expand) | path join $rel)
        }
    }

    if ($norm == "$APPDATA") or ($norm | str starts-with "$APPDATA/") or ($norm | str starts-with "$APPDATA\\") {
        let rel = if ($norm == "$APPDATA") { "" } else { ($norm | str substring 9.. | str replace --all "/" (char path_sep) | str replace --all "\\" (char path_sep)) }
        let base = if ($sb != "") {
            ($sb | path join "AppData" "Roaming")
        } else if ($nu.os-info.family == "windows") {
            ($env.APPDATA? | default (("~" | path expand) | path join "AppData" "Roaming"))
        } else {
            (("~" | path expand) | path join ".config")
        }
        return (if ($rel == "") { $base } else { ($base | path join $rel) })
    }

    if ($norm == "$LOCALAPPDATA") or ($norm | str starts-with "$LOCALAPPDATA/") or ($norm | str starts-with "$LOCALAPPDATA\\") {
        let rel = if ($norm == "$LOCALAPPDATA") { "" } else { ($norm | str substring 14.. | str replace --all "/" (char path_sep) | str replace --all "\\" (char path_sep)) }
        let base = if ($sb != "") {
            ($sb | path join "AppData" "Local")
        } else if ($nu.os-info.family == "windows") {
            ($env.LOCALAPPDATA? | default (("~" | path expand) | path join "AppData" "Local"))
        } else {
            (("~" | path expand) | path join ".local" "share")
        }
        return (if ($rel == "") { $base } else { ($base | path join $rel) })
    }

    if ($norm == "$DOCUMENTS") or ($norm | str starts-with "$DOCUMENTS/") or ($norm | str starts-with "$DOCUMENTS\\") {
        let rel = if ($norm == "$DOCUMENTS") { "" } else { ($norm | str substring 11.. | str replace --all "/" (char path_sep) | str replace --all "\\" (char path_sep)) }
        let base = if ($sb != "") {
            ($sb | path join "Documents")
        } else if ($nu.os-info.family == "windows") {
            let dir = (resolve-documents-dir)
            $env.YGG_DOCUMENTS_DIR = $dir
            $dir
        } else {
            (("~" | path expand) | path join "Documents")
        }
        return (if ($rel == "") { $base } else { ($base | path join $rel) })
    }

    # If it is already an absolute path under home-path and sandbox is active, re-root it
    if ($sb != "") {
        let home = ("~" | path expand)
        let exp = ($raw_path | path expand -n)
        let sb_exp = ($sb | path expand -n)
        let ygg_home_exp = if (($env.YGG_HOME? | default "") != "") {
            ($env.YGG_HOME | path expand -n)
        } else {
            ""
        }
        let temp_bases = ([
            ($env.TEMP? | default ""),
            ($env.TMP? | default ""),
            ($env.TMPDIR? | default ""),
            ($env.RUNNER_TEMP? | default "")
        ] | where { |d| $d != "" } | each { |d| $d | path expand -n } | uniq)

        let in_excluded_base = (
            (is-path-under $exp $sb_exp)
            or (is-path-under $exp $ygg_home_exp)
            or ($temp_bases | any { |t| is-path-under $exp $t })
        )

        if (not $in_excluded_base) and (is-path-under $exp $home) {
            let rel = ($exp | str substring (($home | str length)..) | str trim -c "/" | str trim -c "\\")
            return ($sb | path join $rel)
        }
        return $exp
    }

    $raw_path | path expand -n
}

# True when a path contains wildcard characters invalid on Win32 ("*" or "?").
# Check strings before `path exists` / `path type` to avoid ERROR_INVALID_NAME on Windows.
export def has-wildcard [p: string]: nothing -> bool {
    ($p | str contains "*") or ($p | str contains "?")
}

# Return the directory path (expanding symlinks), or "" when missing, wildcarded, or not a directory.
export def resolve-dir-path [p: string]: nothing -> string {
    if (has-wildcard $p) {
        return ""
    }
    let pt = (try { $p | path type } catch { null })
    if ($pt == "dir") {
        $p
    } else if ($pt == "symlink") {
        let real = (try { $p | path expand } catch { "" })
        if ($real != "") and (try { ($real | path type) == "dir" } catch { false }) { $real } else { "" }
    } else {
        ""
    }
}

# Convert a path to Windows form for cmd.exe arguments. Uses `path expand -n` so
# symlinks are NOT resolved to their targets (Zero-Data-Loss for del/rmdir).
export def to-win32-path [p: string]: nothing -> string {
    $p | path expand -n | str replace -a "/" "\\"
}
