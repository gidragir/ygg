# src/sdk/services.nu
# Declarative system service actions (RFC-037 / RFC-055).

use ../state.nu [load-state, save-state]
use ../link.nu [parse-services-tree]
use ../pkg.nu [run-with-timeout, sudo-available, prepare-sudo-for-progress]
use ../progress.nu [progress-clear-line]
use fs.nu [hash-watch-set]
use hooks.nu [module-dir-map, private-output-hashes]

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

# Aggregate hash of existing source paths and private outputs for matched service trigger ops
# (excludes PRUNE, CONFLICT, dir_copy preserved).
def hash-service-ops [ygg_home: string, matched_ops: list<record>, mod_dirs: record, state: record]: nothing -> string {
    let live_ops = ($matched_ops
        | where { |o|
            (($o.op? | default "") not-in ["PRUNE", "CONFLICT"]) and (($o.detail? | default "") != "dir_copy preserved") and (($o.src? | default "") != "")
        })
    let src_ops = ($live_ops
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
    let outputs = (private-output-hashes $state ($live_ops | get -o dest | default []) | each { |h| $"output:($h)" })
    $entries | append $outputs | sort | str join "\n" | hash sha256
}

# RFC-037: Declarative management of system daemons and services
export def run-service-actions [
    ygg_home: string,
    plan: record,
    ops: any,
    --dry-run,
    --force,
    --quiet, # with --dry-run: return the scheduled actions without printing them
    --sandbox: string = ""
]: nothing -> list<record> {
    let services = ($plan.services? | default {})
    if not (($services | describe) starts-with "record") or ($services | columns | is-empty) {
        return []
    }

    let changed_ops_names = ["LINK", "RELINK", "RETARGET", "BACKUP_REPLACE", "COPY", "RENDER"]
    let all_ops = ($ops | default [])

    let configs = (parse-services-tree $services)
    if ($configs | is-empty) {
        return []
    }

    let mock_log = ($env.YGG_MOCK_PKG_LOG? | default "")
    let mock_fail = ($env.YGG_MOCK_SERVICE_FAIL? | default "" | split row "," | each { |c| $c | str trim } | where { |c| $c != "" })
    let sb = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }

    let state = (load-state $ygg_home)
    let hashes = ($state.hashes? | default {})
    let mod_dirs = (module-dir-map ($plan.modules? | default []))
    mut raw_by_link = {}
    for l in ($plan.links? | default [] | append ($plan.templates? | default []) | append ($plan.secret_files? | default [])) {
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
                let cur_hash = (hash-service-ops $ygg_home $matched_all $mod_dirs $state)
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
            if not $quiet {
                print $"[ygg] \(dry-run\) SERVICE ($svc) \(($action) ($mgr)\)"
            }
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
