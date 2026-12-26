# src/state.nu
# Yggdrasil configuration manager — state & path utilities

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

# Load current state from .state/state.json
export def load-state [ygg_home: string]: nothing -> record {
    let state_file = ($ygg_home | path join ".state" "state.json")
    let default_state = { links: {}, copies: {}, hashes: {}, packages: {}, acks: {}, containers: [] }

    if not ($state_file | path exists) {
        return $default_state
    }

    let loaded = (try {
        let val = (open $state_file)
        if not (($val | describe) starts-with "record") {
            error make { msg: "top-level value is not an object" }
        }
        $val
    } catch { |e|
        error make { msg: $"Cannot parse ($state_file): ($e.msg). Refusing to continue; restore from .state/state.json.bak or delete the file." }
    })
    {
        links: ($loaded.links? | default {}),
        copies: ($loaded.copies? | default {}),
        hashes: ($loaded.hashes? | default {}),
        packages: ($loaded.packages? | default {}),
        acks: ($loaded.acks? | default {}),
        containers: ($loaded.containers? | default [])
    }
}

# Atomically save state to .state/state.json (no-op when unchanged; state.json.bak is managed once per journal transaction)
export def save-state [ygg_home: string, state: record]: nothing -> nothing {
    let state_dir = ($ygg_home | path join ".state")
    if not ($state_dir | path exists) {
        mkdir $state_dir
    }
    let state_file = ($state_dir | path join "state.json")
    let serialized = ($state | to json --indent 2)
    let has_existing = (($state_file | path type) == "file")
    if $has_existing {
        let current = (try { open --raw $state_file } catch { null })
        if ($current != null) and (($current | str trim) == ($serialized | str trim)) {
            return
        }
    }
    # During a journal transaction, state.json.bak is snapshotted once in begin-journal-transaction (ADR-01).
    let journal_active = (($state_dir | path join "journal.json" | path type) == "file")
    if $has_existing and (not $journal_active) {
        cp -f $state_file ($state_dir | path join "state.json.bak")
    }
    atomic-save $state_file $serialized
}

# Physical filesystem strategy (RFC-006): 3-way copies for files, junctions for directories, ACL
# instead of chmod. Always on a real Windows host, whatever YGG_HOST_OS_OVERRIDE says (there is no
# native `ln -s`); on Unix only with the override "windows" (tests emulate junctions with symlinks).
# Scopes and package managers keep following the logical OS from detect-host-os.
export def fs-windows []: nothing -> bool {
    ($nu.os-info.family == "windows") or (($env.YGG_HOST_OS_OVERRIDE? | default "" | str lowercase) == "windows")
}

# Detect host OS, distribution, and auto-discovered scopes
export def detect-host-os []: nothing -> record<os: string, distro: string, auto_scopes: list<string>> {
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

# Resolve the user's Documents folder (honoring Windows MyDocuments redirection), honoring YGG_DOCUMENTS_DIR cache.
export def resolve-documents-dir []: nothing -> string {
    let cached = ($env.YGG_DOCUMENTS_DIR? | default "")
    if ($cached != "") {
        return $cached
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
        let resolved = ($pwsh_res.stdout | str trim)
        if ($pwsh_res.exit_code == 0) and ($resolved != "") {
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

# Generate a unique backup run identifier (RFC-063)
export def new-backup-id []: nothing -> string {
    date now | date to-timezone utc | format date "%Y%m%d_%H%M%S_%f"
}

# Move regular file or directory to centralized backup directory
export def backup-existing [
    ygg_home: string,
    target_path: string,
    --backup-id: string = ""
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
            let run = (read-backup-run $ygg_home $bid)
            {
                id: $bid,
                dir: $d.name,
                created_at: $run.created_at,
                targets: ($run.entries | get target),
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

# Restrict file permissions to current user only (0600 on Unix, inheritance reset & owner:F on Windows) (RFC-049)
export def restrict-file-access [path: string]: nothing -> bool {
    let mock_log = ($env.YGG_MOCK_ICACLS_LOG? | default "")
    if ($mock_log != "") {
        $"restrict:($path)\n" | save -a $mock_log
        return true
    }
    let is_windows = (fs-windows)
    if $is_windows {
        let cmd = if (which icacls.exe | is-not-empty) {
            "icacls.exe"
        } else if (which icacls | is-not-empty) {
            "icacls"
        } else {
            ""
        }
        if ($cmd == "") {
            if ($nu.os-info.family != "windows") {
                # Emulating Windows on Unix without icacls: still enforce 0600
                let res = (try { ^chmod 0600 $path | complete } catch { { exit_code: 1 } })
                return ($res.exit_code == 0)
            }
            return false
        }
        let win_path = (to-win32-path $path)
        let env_user = ($env.USERNAME? | default "" | str trim)
        let raw_user = if ($env_user != "") { $env_user } else { ($env.USER? | default "" | str trim) }
        let user = if ($raw_user != "") {
            $raw_user
        } else {
            try {
                let w = (^whoami | complete)
                if $w.exit_code == 0 { $w.stdout | str trim } else { "" }
            } catch { "" }
        }
        if ($user == "") {
            # Never run /inheritance:r without /grant:r: empty DACL locks out the owner (ADR-03)
            return false
        }
        let res = (try {
            ^$cmd $win_path /inheritance:r $"/grant:r" $"($user):F" | complete
        } catch { { exit_code: 1 } })
        $res.exit_code == 0
    } else {
        let res = (try { ^chmod 0600 $path | complete } catch { { exit_code: 1 } })
        $res.exit_code == 0
    }
}

# Create and populate a temporary file next to dest, ready for atomic move.
# With --private, creates an empty temp file and restricts permissions (0600 / Windows ACL)
# BEFORE writing content, eliminating the TOCTOU exposure window (ADR-03).
export def stage-atomic-file [
    dest: string,
    content: string,
    --private,
    --mode: string = ""
]: nothing -> string {
    let dir = ($dest | path dirname)
    if ($dir != "") and (($dir | path type) == null) {
        mkdir $dir
    }
    let tmp_file = $"($dest).tmp.(random chars --length 8)"
    try {
        if $private {
            "" | save -f $tmp_file
            if not (restrict-file-access $tmp_file) {
                error make { msg: $"Failed to restrict permissions on temporary file '($tmp_file)'" }
            }
        }
        $content | save -f $tmp_file
        if (not $private) and ($mode != "") and (not (fs-windows)) {
            let r = (try { ^chmod $mode $tmp_file | complete } catch { { exit_code: 1 } })
            if $r.exit_code != 0 {
                error make { msg: $"Failed to chmod ($mode) temporary file '($tmp_file)'" }
            }
        }
        $tmp_file
    } catch { |err|
        if (($tmp_file | path type) != null) {
            try { rm -f $tmp_file } catch { }
        }
        error make { msg: $err.msg }
    }
}

# Atomically save content to dest via a temp file in the same directory.
# With --private, creates an empty temp file and restricts permissions (0600 / Windows ACL)
# BEFORE writing content, eliminating the TOCTOU exposure window (ADR-03).
export def atomic-save [
    dest: string,
    content: string,
    --private,
    --mode: string = ""
]: nothing -> nothing {
    let tmp_file = (stage-atomic-file $dest $content --private=$private --mode=$mode)
    try {
        mv -f $tmp_file $dest
    } catch { |err|
        if (($tmp_file | path type) != null) {
            try { rm -f $tmp_file } catch { }
        }
        error make { msg: $err.msg }
    }
}


# Coerce a PID read from a journal or lock file to int; anything unparsable becomes 0 (dead)
def coerce-pid [value: any]: nothing -> int {
    try { $value | into int } catch { 0 }
}

# Check if a process with given PID is still running (EPERM on Unix counts as alive, RFC-046)
export def check-process-alive [pid: int]: nothing -> bool {
    if $pid <= 0 {
        return false
    }
    if $nu.os-info.family == "windows" {
        let res = (try {
            ^tasklist /FI $"PID eq ($pid)" /FO CSV /NH | complete
        } catch {
            { exit_code: 1, stdout: "" }
        })
        if $res.exit_code != 0 {
            return false
        }
        let pids = ($res.stdout | lines | where { |l| $l | str trim | is-not-empty } | each { |l|
            let cols = (try { $l | from csv --noheaders } catch { [] })
            if ($cols | is-empty) { "" } else { $cols | first | get -o column1 | default "" | into string | str trim }
        })
        $pids | any { |c| $c == ($pid | into string) }
    } else {
        let res = (try {
            ^kill -0 $pid | complete
        } catch {
            { exit_code: 1, stderr: "" }
        })
        ($res.exit_code == 0) or ($res.stderr? | default "" | str contains "Operation not permitted")
    }
}

# Create hard link $link -> $target; true on success (fails if $link exists)
def hard-link-file [target: string, link: string]: nothing -> bool {
    let res = (try {
        if $nu.os-info.family == "windows" {
            ^cmd /c mklink /H (to-win32-path $link) (to-win32-path $target) | complete
        } else {
            ^ln $target $link | complete
        }
    } catch { { exit_code: 1 } })
    $res.exit_code == 0
}

# Acquire exclusive advisory host lock in $YGG_HOME/.state/host.lock (RFC-026, RFC-046)
export def acquire-host-lock [ygg_home: string, command: string, --no-lock]: nothing -> string {
    if $no_lock or (($env.YGG_NO_LOCK? | default "") == "1") {
        return ""
    }
    ensure-ygg-dirs $ygg_home
    let state_dir = ($ygg_home | path join ".state")
    let lock_file = ($state_dir | path join "host.lock")
    let my_host = (try { sys host | get hostname } catch { "" })

    # Legacy lock name: live PID refuses, otherwise removed (RFC-046 p.6)
    let legacy = ($state_dir | path join "ygg.lock")
    if ($legacy | path exists) {
        let ld = (try { open $legacy | from json | if (($in | describe) starts-with "record") { $in } else { {} } } catch { {} })
        let lpid = (coerce-pid ($ld.pid? | default 0))
        if (check-process-alive $lpid) {
            error make { msg: $"Host is locked by another ygg instance \(PID: ($lpid), legacy lock '($legacy)'\). Aborting." }
        }
        try { rm -f $legacy } catch { }
    }

    let payload = {
        pid: $nu.pid,
        timestamp: (date now | date to-timezone utc | format date "%Y-%m-%dT%H:%M:%SZ"),
        command: $command,
        user: ($env.USER? | default ($env.USERNAME? | default "")),
        host: $my_host
    }
    let tmp = ($state_dir | path join $"host.lock.($nu.pid).(random int 0..2147483646)")
    $payload | to json | save -f $tmp

    let result = (try {
        mut taken = (hard-link-file $tmp $lock_file)
        if not $taken {
            if (($lock_file | path type) == null) {
                error make { msg: $"Failed to acquire host lock '($lock_file)': hard link creation failed \(filesystem may not support hard links or directory permissions denied\)." }
            }
            let lock_data = (try { open $lock_file | from json | if (($in | describe) starts-with "record") { $in } else { {} } } catch { {} })
            let lock_pid = (coerce-pid ($lock_data.pid? | default 0))
            let lock_host = ($lock_data.host? | default $my_host)
            if $lock_host != $my_host {
                error make { msg: $"Host lock '($lock_file)' is held by another machine '($lock_host)' \(PID: ($lock_pid)\). Remove the file manually if it is stale." }
            }
            if (check-process-alive $lock_pid) {
                error make { msg: $"Host is locked by another ygg instance \(PID: ($lock_pid), Command: '($lock_data.command? | default "unknown")', Started: ($lock_data.timestamp? | default "")\). Aborting." }
            }
            print -e $"[ygg] Warning: Removing stale lock from terminated process \(PID ($lock_pid)\)."
            let stale = ($state_dir | path join $"host.lock.stale.(random int 0..2147483646)")
            let moved = (try { mv $lock_file $stale; true } catch { false })
            if $moved {
                let moved_pid = (coerce-pid (try { open $stale | from json | get -o pid | default 0 } catch { 0 }))
                if $moved_pid != $lock_pid {
                    # Took over a lock that was acquired meanwhile: put it back
                    hard-link-file $stale $lock_file | ignore
                    try { rm -f $stale } catch { }
                    error make { msg: "Host lock changed during stale takeover. Aborting." }
                }
                try { rm -f $stale } catch { }
                $taken = (hard-link-file $tmp $lock_file)
            }
            if not $taken {
                error make { msg: "Host is locked by another ygg instance (lost stale takeover race). Aborting." }
            }
        }
        { ok: true }
    } catch { |e|
        { ok: false, msg: ($e.msg? | default "lock failed") }
    })
    try { rm -f $tmp } catch { }
    if not $result.ok {
        error make { msg: $result.msg }
    }
    $lock_file
}

# Release advisory host lock; only if owned by the current process (RFC-026, RFC-046)
export def release-host-lock [lock_file: string]: nothing -> nothing {
    if ($lock_file != "") and ($lock_file | path exists) {
        let owner = (try { open $lock_file | from json | get -o pid | default 0 } catch { 0 })
        if $owner == $nu.pid {
            try { rm -f $lock_file } catch { }
        }
    }
}

# Canonical step order shared by journal.json and apply-plan (RFC-043)
export const APPLY_STEPS = ["prune_packages", "packages", "links", "env", "setup", "services", "containers", "finalize"]

# Begin transaction journal in $YGG_HOME/.state/journal.json (RFC-043)
export def begin-journal-transaction [ygg_home: string, plan: record, command: string = "apply"]: nothing -> string {
    ensure-ygg-dirs $ygg_home
    let state_dir = ($ygg_home | path join ".state")
    # Snapshot pre-transaction state.json.bak once before any mutation (ADR-01).
    let state_file = ($state_dir | path join "state.json")
    if (($state_file | path type) == "file") {
        cp -f $state_file ($state_dir | path join "state.json.bak")
    }
    let journal_file = ($state_dir | path join "journal.json")
    let plan_str = ($plan | to json)
    let plan_hash = ($plan_str | hash sha256)
    let steps = ($APPLY_STEPS | reduce -f {} { |k, acc| $acc | insert $k "PENDING" })
    let payload = {
        version: 2,
        pid: $nu.pid,
        command: $command,
        started: (date now | date to-timezone utc | format date "%Y-%m-%dT%H:%M:%SZ"),
        plan_hash: $plan_hash,
        status: "in_progress",
        failed_step: "",
        error: "",
        steps: $steps
    }
    atomic-save $journal_file ($payload | to json --indent 2) --private
    $journal_file
}

# Atomically update step status in transaction journal (RFC-043).
# Does not invoke restrict-file-access on step transitions to avoid 2x icacls spawns per step on Windows (ADR-04).
export def record-journal-step [ygg_home: string, step_name: string, status: string]: nothing -> nothing {
    let state_dir = ($ygg_home | path join ".state")
    let journal_file = ($state_dir | path join "journal.json")
    if not ($journal_file | path exists) {
        return
    }
    let loaded = (try {
        let val = (open $journal_file)
        if (($val | describe) starts-with "record") { $val } else { {} }
    } catch { {} })
    let steps = ($loaded.steps? | default {})
    let updated_steps = ($steps | upsert $step_name $status)
    let updated_payload = ($loaded | upsert steps $updated_steps)
    let serialized = ($updated_payload | to json --indent 2)
    if (fs-windows) and ($journal_file | path exists) {
        # Write in-place to preserve the restricted DACL created by begin-journal-transaction with 0 icacls spawns (ADR-04).
        $serialized | save -f $journal_file
    } else {
        atomic-save $journal_file $serialized --private
    }
}

# Fail transaction journal by recording failure status, failed step, and error message (RFC-043)
export def fail-journal-transaction [ygg_home: string, error_msg: string]: nothing -> nothing {
    let state_dir = ($ygg_home | path join ".state")
    let journal_file = ($state_dir | path join "journal.json")
    if not ($journal_file | path exists) {
        return
    }
    let loaded = (try {
        let val = (open $journal_file)
        if (($val | describe) starts-with "record") { $val } else { {} }
    } catch { {} })

    let steps = ($loaded.steps? | default {})
    let cols = ($steps | columns)
    let step_keys = ($APPLY_STEPS | where { |k| $k in $cols } | append ($cols | where { |k| $k not-in $APPLY_STEPS }))

    mut failed_step = ""
    for k in $step_keys {
        let st = ($steps | get -o $k | default "PENDING")
        if $st in ["IN_PROGRESS", "FAILED"] {
            $failed_step = $k
            break
        }
    }
    if $failed_step == "" {
        for k in $step_keys {
            let st = ($steps | get -o $k | default "PENDING")
            if $st != "COMMITTED" {
                $failed_step = $k
                break
            }
        }
    }

    mut updated_steps = $steps
    if ($failed_step != "") {
        $updated_steps = ($updated_steps | upsert $failed_step "FAILED")
    }

    let updated_payload = ($loaded
        | upsert status "failed"
        | upsert failed_step $failed_step
        | upsert error $error_msg
        | upsert steps $updated_steps
    )

    atomic-save $journal_file ($updated_payload | to json --indent 2) --private
}

# Commit transaction journal by removing $YGG_HOME/.state/journal.json (RFC-043)
export def commit-journal-transaction [ygg_home: string]: nothing -> nothing {
    let journal_file = ($ygg_home | path join ".state" "journal.json")
    if ($journal_file | path exists) {
        try { rm -f $journal_file } catch { }
    }
}

# Check for transaction journal state in $YGG_HOME/.state/journal.json (RFC-043)
# State enum: "none" (file absent), "active" (in_progress with live PID),
# "interrupted" (in_progress with dead PID, v1 format, unreadable), "failed" (failed status)
export def check-pending-journal [ygg_home: string]: nothing -> record<state: string, started: string, failed_step: string, error: string, plan_hash: string> {
    let journal_file = ($ygg_home | path join ".state" "journal.json")
    if not ($journal_file | path exists) {
        return {
            state: "none",
            started: "",
            failed_step: "",
            error: "",
            plan_hash: "",
            steps: {}
        }
    }

    let data = (try {
        let val = (open $journal_file)
        if (($val | describe) starts-with "record") { $val } else { null }
    } catch { null })

    if ($data == null) {
        return {
            state: "interrupted",
            started: "",
            failed_step: "",
            error: "unreadable journal",
            plan_hash: "",
            steps: {}
        }
    }

    let started = ($data.started? | default ($data.timestamp? | default ""))
    let plan_hash = ($data.plan_hash? | default "")
    let steps = ($data.steps? | default {})
    let error_text = ($data.error? | default "")

    # v1 journal (missing version or not 2) is treated as interrupted
    if (($data.version? | default 0) != 2) {
        mut failed_step = ($data.failed_step? | default "")
        if $failed_step == "" {
            let cols = ($steps | columns)
            let order = ($APPLY_STEPS | where { |k| $k in $cols } | append ($cols | where { |k| $k not-in $APPLY_STEPS }))
            for k in $order {
                let st = ($steps | get -o $k | default "PENDING")
                if $st in ["IN_PROGRESS", "FAILED"] {
                    $failed_step = $k
                    break
                }
            }
            if $failed_step == "" {
                for k in $order {
                    let st = ($steps | get -o $k | default "PENDING")
                    if $st != "COMMITTED" {
                        $failed_step = $k
                        break
                    }
                }
            }
        }
        return {
            state: "interrupted",
            started: $started,
            failed_step: $failed_step,
            error: $error_text,
            plan_hash: $plan_hash,
            steps: $steps
        }
    }

    # Version 2
    let status = ($data.status? | default "")
    mut failed_step = ($data.failed_step? | default "")
    if $failed_step == "" {
        let cols = ($steps | columns)
        let order = ($APPLY_STEPS | where { |k| $k in $cols } | append ($cols | where { |k| $k not-in $APPLY_STEPS }))
        for k in $order {
            let st = ($steps | get -o $k | default "PENDING")
            if $st in ["IN_PROGRESS", "FAILED"] {
                $failed_step = $k
                break
            }
        }
        if $failed_step == "" {
            for k in $order {
                let st = ($steps | get -o $k | default "PENDING")
                if $st != "COMMITTED" {
                    $failed_step = $k
                    break
                }
            }
        }
    }

    let state = if $status == "failed" {
        "failed"
    } else if $status == "in_progress" {
        let pid = (coerce-pid ($data.pid? | default 0))
        let is_alive = (check-process-alive $pid)
        if $is_alive {
            "active"
        } else {
            "interrupted"
        }
    } else {
        "interrupted"
    }

    {
        state: $state,
        started: $started,
        failed_step: $failed_step,
        error: $error_text,
        plan_hash: $plan_hash,
        steps: $steps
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
                    let r = ($m | first)
                    $"($r.y)-($r.m)-($r.d)T($r.H):($r.M):($r.S)Z" | into datetime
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

# Garbage collect orphaned hashes from state.hashes by key namespace (RFC-028, RFC-053)
# pkg:/on_change:/svc: keys are removed unless active; setup:<module>:* only when the module
# is no longer in host.toml; keys with an unknown prefix are never removed.
export def gc-state-hashes [
    ygg_home: string,
    active_keys: list<string>,
    active_modules: list<string>,
    --dry-run
]: nothing -> int {
    let st = (load-state $ygg_home)
    let hashes = ($st.hashes? | default {})
    if not (($hashes | describe) starts-with "record") {
        return 0
    }

    let orphans = ($hashes | columns | where { |k|
        if (($k | str starts-with "pkg:") or ($k | str starts-with "on_change:") or ($k | str starts-with "svc:") or ($k | str starts-with "containers:")) {
            $k not-in $active_keys
        } else if ($k | str starts-with "setup:") {
            let rest = ($k | str substring 6..)
            let mod = (($rest | split row ":" | first) | default "")
            $mod not-in $active_modules
        } else {
            false
        }
    })
    let count = ($orphans | length)

    if ($count == 0) {
        return 0
    }

    if not $dry_run {
        let cleaned = ($hashes | reject ...$orphans)
        save-state $ygg_home ($st | upsert hashes $cleaned)
    }

    $count
}

# Collect all active hash keys from the effective plan (RFC-028, RFC-053)
export def collect-active-hash-keys [plan: record]: nothing -> list<string> {
    mut active = []

    # 1. Package manager hashes: pkg:<mgr>
    for mgr in ($plan.packages? | default {} | columns) {
        $active = ($active | append $"pkg:($mgr)")
    }

    # 2. Links on_change hooks: on_change:<module>:<key>
    for l in ($plan.links? | default []) {
        if (($l.on_change? | default "") != "") {
            $active = ($active | append $"on_change:($l.module):($l.key)")
        }
    }

    # 3. Services: svc:<manager>:<service>
    let services = ($plan.services? | default {})
    if (($services | describe) starts-with "record") {
        let action_keys = ["enable", "reload_on_change", "restart_on_change"]
        mut groups = []
        for top_key in ($services | columns) {
            let top_val = ($services | get $top_key)
            if not (($top_val | describe) starts-with "record") { continue }
            let sub_cols = ($top_val | columns)
            if ($sub_cols | any { |c| $c in $action_keys }) {
                let mgr = if $top_key == "systemd" { "systemd-user" } else { $top_key }
                $groups = ($groups | append { manager: $mgr, data: $top_val })
            } else {
                for sub_key in $sub_cols {
                    let sub_val = ($top_val | get $sub_key)
                    if (($sub_val | describe) starts-with "record") {
                        $groups = ($groups | append { manager: $"($top_key)-($sub_key)", data: $sub_val })
                    }
                }
            }
        }
        for g in $groups {
            let en = ($g.data.enable? | default [])
            let en_list = if (($en | describe) starts-with "list") { $en } else { [$en] }
            for svc in $en_list {
                $active = ($active | append $"svc:($g.manager):($svc)")
            }
            for act in ["reload_on_change", "restart_on_change"] {
                let m = ($g.data | get -o $act | default {})
                if (($m | describe) starts-with "record") {
                    let short_act = if $act == "reload_on_change" { "reload" } else { "restart" }
                    for svc in ($m | columns) {
                        $active = ($active | append $"svc:($g.manager):($svc)")
                        $active = ($active | append $"svc:($g.manager):($svc):($short_act)")
                    }
                }
            }
        }
    }

    # 4. Container stacks: containers:<module>:<project>
    for st in ($plan.containers? | default [] | where enabled == true) {
        $active = ($active | append $"containers:($st.module):($st.project)")
    }

    $active | uniq
}
