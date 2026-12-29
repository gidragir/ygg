# src/sdk/hooks.nu
# Declarative on_change link hook runner (RFC-015).

use ../state.nu [load-state, save-state]
use ../pkg.nu [run-with-timeout]
use ../progress.nu [progress-clear-line]
use ../link/plan.nu [private-key]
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

# Recorded content hashes of the private files among `dests`. The source of a private target is its
# template or ciphertext, so only these change when a secret or a variable does.
export def private-output-hashes [state: record, dests: list<string>]: nothing -> list<string> {
    let records = ($state.templates? | default {} | items { |dest, rec| { dest: $dest, rec: $rec } })
        | where { |r| $r.rec.private? | default false }
        | append ($state.secret_files? | default {} | items { |dest, rec| { dest: $dest, rec: $rec } })
    if ($records | is-empty) {
        return []
    }
    let wanted = ($dests | each { |d| private-key $d })
    $records
    | where { |r| (private-key $r.dest) in $wanted }
    | each { |r| $r.rec.output_hash? | default "" }
    | sort
}

# RFC-015: run `on_change` hooks of resolved targets (links, templates, private files) after deployment.
# A hook fires when the hash of its key's sources (and private outputs) changed, when its key got a LINK / RELINK /
# RETARGET / BACKUP_REPLACE / COPY / RENDER op, or with --force. An identical command runs once per call.
# One key may carry several commands (the same source in [links] and in [templates]): they share the mark
# state.hashes."on_change:<module>:<key>", recorded only when every command of the key succeeded.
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
    let state = (load-state $ygg_home)
    let hashes = ($state.hashes? | default {})
    let mod_dirs = (module-dir-map $modules)
    let changed_ops = ["LINK", "RELINK", "RETARGET", "BACKUP_REPLACE", "COPY", "RENDER"]

    # 1-3. One group per (module, key); keep the commands of the keys that have to fire
    mut fired = []
    for g in ($hook_rows | group-by --to-table module key) {
        let rows = $g.items
        let first_row = ($rows | first)
        let module = $first_row.module
        let key = $first_row.key
        let raw_base = ($mod_dirs | get -o $module | default ($ygg_home | path join "modules" $module))
        let base_dir = (try { $raw_base | path expand } catch { $raw_base })
        let sources = (hash-watch-set ($rows | get src | uniq) $base_dir)
        let outputs = (private-output-hashes $state ($rows | get -o dest | default []))
        let current = if ($outputs | is-empty) { $sources } else { [$sources] | append $outputs | str join "\n" | hash sha256 }
        let hkey = ("on_change:" + $module + ":" + $key)
        let prev = ($hashes | get -o $hkey | default "")
        let op_hit = ($ops | default [] | any { |o| ($o.module == $module) and ($o.key == $key) and ($o.op in $changed_ops) })
        if $force or ($current != $prev) or $op_hit {
            for cmd in ($rows | get on_change | uniq) {
                $fired = ($fired | append { module: $module, key: $key, cmd: $cmd, hkey: $hkey, hash: $current })
            }
        }
    }

    # 4-5. Deduplicate by command, run once, record the hashes of the keys whose commands all succeeded
    mut results = []
    mut unfinished = []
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
        if ($outcome.status != "ok") {
            $unfinished = ($unfinished | append ($items | get hkey))
        }
        $results = ($results | append { module: $modules, keys: $keys, cmd: $cmd, status: $outcome.status, stderr: $outcome.stderr })
    }

    let failed_marks = $unfinished
    let new_hashes = ($fired
        | where { |f| $f.hkey not-in $failed_marks }
        | reduce -f {} { |f, acc| $acc | upsert $f.hkey $f.hash })
    if ($new_hashes | columns | is-not-empty) {
        let st = (load-state $ygg_home)
        save-state $ygg_home ($st | upsert hashes (($st.hashes? | default {}) | merge $new_hashes))
    }
    $results
}
