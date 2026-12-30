# src/state/io.nu
# Yggdrasil configuration manager — state persistence, atomic private writes & hash GC

use paths.nu [fs-windows, to-win32-path]
use schema.nu [default-state, normalize-state, inspect-state-file]

# Load current state from .state/state.json (older schema is normalized in memory, never written)
export def load-state [ygg_home: string]: nothing -> record {
    let state_file = ($ygg_home | path join ".state" "state.json")
    let { status: $status, version: $version, detail: $detail } = (inspect-state-file $ygg_home)
    match $status {
        "missing" => (default-state),
        "corrupt" => {
            error make { msg: $"Cannot parse ($state_file): ($detail). Refusing to continue; restore from .state/state.json.bak or delete the file." }
        },
        "newer" => {
            error make { msg: $"($state_file) has schema_version ($version), created by a newer ygg. Refusing to continue; run 'ygg self-update'." }
        },
        _ => (normalize-state (open $state_file))
    }
}

# Persist an outdated state.json in the current schema (state.json.bak is handled by save-state)
export def migrate-state-file [ygg_home: string]: nothing -> bool {
    if (inspect-state-file $ygg_home).status != "outdated" {
        return false
    }
    save-state $ygg_home (load-state $ygg_home)
    true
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
    content: oneof<string, binary>,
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
    content: oneof<string, binary>,
    --private,
    --mode: string = ""
]: nothing -> nothing {
    commit-atomic-file (stage-atomic-file $dest $content --private=$private --mode=$mode) $dest
}

# Move a file made by stage-atomic-file over dest; the temp file is removed when that fails
export def commit-atomic-file [tmp_file: string, dest: string]: nothing -> nothing {
    try {
        mv -f $tmp_file $dest
    } catch { |err|
        if (($tmp_file | path type) != null) {
            try { rm -f $tmp_file } catch { }
        }
        error make { msg: $err.msg }
    }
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

    # 2. on_change hooks of links, templates and secret files: on_change:<module>:<key>
    for l in ($plan.links? | default [] | append ($plan.templates? | default []) | append ($plan.secret_files? | default [])) {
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
            let { manager: $mgr, data: $data } = $g
            let en = ($data.enable? | default [])
            let en_list = if (($en | describe) starts-with "list") { $en } else { [$en] }
            for svc in $en_list {
                $active = ($active | append $"svc:($mgr):($svc)")
            }
            for act in ["reload_on_change", "restart_on_change"] {
                let m = ($data | get -o $act | default {})
                if (($m | describe) starts-with "record") {
                    let short_act = if $act == "reload_on_change" { "reload" } else { "restart" }
                    for svc in ($m | columns) {
                        $active = ($active | append $"svc:($mgr):($svc)")
                        $active = ($active | append $"svc:($mgr):($svc):($short_act)")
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
