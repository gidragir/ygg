# src/sdk/hooks.nu
# Declarative on_change link hook runner (RFC-015).

use ../state.nu [load-state, save-state]
use ../pkg.nu [run-with-timeout]
use ../progress.nu [progress-clear-line]
use fs.nu [hash-watch-set]

export def module-dir-map [modules: list<record>]: nothing -> record {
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
