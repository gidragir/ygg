# src/change_plan.nu
# Yggdrasil configuration manager — one change plan for links, copies, templates and private files (#84)
#
# build-change-plan only reads. write-artifacts is the single writer of public rendered files under
# $YGG_HOME/.state/rendered/; private content goes through private.nu only.

use state.nu [load-state, atomic-save, fs-windows, has-wildcard]
use template.nu [analyze-templates, render-public]
use link/resolve.nu [resolve-link-targets, winning-templates]
use link/plan.nu [compute-link-ops, preflight-check, private-key]
use link/backup.nu [backup-with-notice]
use private.nu [plan-private-ops]

# State records of public templates, one row per dest
def public-records [state: record]: nothing -> list<any> {
    $state.templates? | default {}
    | items { |dest, rec| $rec | upsert dest $dest }
    | where { |r| not ($r.private? | default false) }
}

# Rows of link and copy targets that come from a public template
def template-rows [rows: list<any>]: nothing -> list<any> {
    $rows | where { |r| ($r.origin? | default "") == "template" }
}

# What to do with the artifact of every public template that has a target. Read-only.
# The user can change an artifact only through a link: only then is a difference a host edit.
export def plan-artifacts [
    state: record,
    resolved: record,
    items: list<any>,
    --force
]: nothing -> list<record> {
    let linked = (template-rows ($resolved.targets? | default []) | get -o src | default [])
    let used = ($linked | append (template-rows ($resolved.save_targets? | default []) | get -o src | default []))
    let records = (public-records $state)

    $items
    | where { |i| (not $i.private) and ($i.artifact in $used) }
    | uniq-by artifact
    | each { |i|
        let out = (render-public $i)
        let current = if ($i.artifact | path type) == "file" { open --raw $i.artifact | into binary | hash sha256 } else { "" }
        let own = ($records | where { |r| ($r.artifact? | default "") == $i.artifact })
        let action = if $current == "" {
            "write"
        } else if $current == $out.output_hash {
            "ok"
        } else if $current in ($own | get -o output_hash | default []) {
            "write"
        } else if ($own | is-empty) {
            "backup_write"
        } else if (fs-windows) or (not ($own | any { |r| ($r.mode? | default "") == "link" })) {
            "write"
        } else if ($i.artifact in $linked) and (not $force) {
            "conflict"
        } else {
            "backup_write"
        }
        {
            artifact: $i.artifact, module: $i.module, key: $i.key, action: $action,
            content: $out.content, output_hash: $out.output_hash, input_hash: $i.input_hash,
            current_hash: $current
        }
    }
}

# Write the public artifacts of plan-artifacts. A failed artifact does not stop the others.
# An artifact that changed after planning is never overwritten: it may hold a fresh host edit.
export def write-artifacts [
    ygg_home: string,
    artifacts: list<any>
]: nothing -> record<written: list<string>, failed: list<record<dest: string, src: string, module: string, stderr: string>>> {
    mut written = []
    mut failed = []
    for a in ($artifacts | where { |x| $x.action in ["write", "backup_write"] }) {
        let error = (try {
            let ptype: any = ($a.artifact | path type)
            # mv would drop the new file INSIDE a directory and report success
            if $ptype == "dir" {
                error make { msg: $"'($a.artifact)' is a directory; remove it and re-run ygg apply" }
            }
            let now = if $ptype == "file" { open --raw $a.artifact | into binary | hash sha256 } else { "" }
            if $now != $a.current_hash {
                error make { msg: $"'($a.artifact)' changed after planning; re-run ygg apply" }
            }
            if ($a.action == "backup_write") and ($ptype == "file") {
                backup-with-notice $ygg_home $a.artifact | ignore
            }
            atomic-save $a.artifact $a.content
            ""
        } catch { |e| $e.msg })
        if $error == "" {
            $written = ($written | append $a.artifact)
        } else {
            $failed = ($failed | append { dest: $a.artifact, src: $a.artifact, module: $a.module, stderr: $"key '($a.key)': ($error)" })
        }
    }
    { written: $written, failed: $failed }
}

# Copy record of a planned row is what apply-links would leave there
def copy-current [state: record, row: record]: nothing -> bool {
    let rec = ($state.copies | get -o $row.dest)
    if ($rec == null) or ($rec.module? != $row.module) or ($rec.src? != $row.src) {
        return false
    }
    ($row.src_hash != $row.dest_hash) or ($row.src_hash == "") or ($rec.last_synced_hash? == $row.dest_hash)
}

# True when state.links, state.copies and the public state.templates already describe the plan and
# every recorded .cmd shim exists. CONFLICT rows keep their records. Does not judge the ops themselves.
export def links-state-current [state: record, resolved: record, ops: list<any>]: nothing -> bool {
    let is_windows = (fs-windows)
    let targets = ($resolved.targets? | default [])
    let rows = ($ops | where op != "PRUNE")
    let link_rows = ($rows | first ($targets | length))
    let save_rows = ($rows | skip ($targets | length))

    let target_dests = ($targets | get -o dest | default [])
    let copy_dests = ($targets | where { |t| $is_windows and not $t.is_dir } | get -o dest | default []
        | append ($save_rows | get -o dest | default []))
    if ($state.links | columns | any { |d| $d not-in $target_dests }) {
        return false
    }
    if ($state.copies | columns | any { |d| $d not-in $copy_dests }) {
        return false
    }

    for pair in ($targets | zip $link_rows) {
        let t = $pair.0
        let row = $pair.1
        if $row.op == "CONFLICT" {
            continue
        }
        let link = ($state.links | get -o $t.dest)
        if ($link == null) or ($link.module? != $t.module) or ($link.src? != $t.src) {
            return false
        }
        let copied = ($is_windows and not $t.is_dir)
        let types = if $copied {
            ["copy"]
        } else if $row.detail == "dir_copy preserved" {
            ["dir_copy"]
        } else if $is_windows {
            ["junction", "symlink"]
        } else {
            ["symlink"]
        }
        if ($link.type? | default "") not-in $types {
            return false
        }
        let shim = ($link.cmd_shim? | default "")
        if ($shim != "") and (($shim | path type) != "file") {
            return false
        }
        if $copied and not (copy-current $state $row) {
            return false
        }
    }
    for row in $save_rows {
        if ($row.op != "CONFLICT") and not (copy-current $state $row) {
            return false
        }
    }

    let tpl = (template-rows $targets | each { |t| $t | upsert tpl_mode "link" }
        | append (template-rows ($resolved.save_targets? | default []) | each { |t| $t | upsert tpl_mode "copy" }))
    let tpl_dests = ($tpl | get -o dest | default [])
    if (public-records $state | any { |r| $r.dest not-in $tpl_dests }) {
        return false
    }
    for t in $tpl {
        if ($rows | any { |r| ($r.dest == $t.dest) and ($r.op == "CONFLICT") }) {
            continue
        }
        let rec = ($state.templates? | default {} | get -o $t.dest)
        if ($rec == null) or ($rec.module? != $t.module) or ($rec.key? != $t.key) or ($rec.mode? != $t.tpl_mode) or ($rec.artifact? != $t.src) or ($rec.input_hash? != $t.input_hash) {
            return false
        }
    }
    true
}

# Template rows carry the hash of the planned render: apply-links records it, never what it finds on disk
def with-output-hash [rows: list<any>, artifacts: list<any>]: nothing -> list<any> {
    $rows | each { |r|
        if ($r.origin? | default "") != "template" {
            $r
        } else {
            $r | upsert output_hash ($artifacts | where artifact == $r.src | first | get output_hash)
        }
    }
}

# Source problems of the winning [secret_files] rows (templates are checked by analyze-templates)
def secret-file-problems [targets: list<any>]: nothing -> list<record> {
    $targets | where kind == "secret_file" | each { |t|
        let outside = ($t.key =~ '^([A-Za-z]:|[/\\])') or (".." in ($t.key | split row --regex '[/\\]'))
        let is_file = if (has-wildcard $t.key) or $outside {
            false
        } else {
            try { ($t.src | path expand | path type) == "file" } catch { false }
        }
        if not $is_file {
            { module: $t.module, key: $t.key, reason: "missing_source", detail: $"encrypted file '($t.key)' not found in the module; list each file by its path inside the module" }
        } else if $t.provider == "" {
            { module: $t.module, key: $t.key, reason: "unknown_provider", detail: $"cannot derive a provider from '($t.key)'; set provider = \"age\" or \"sops\"" }
        }
    } | uniq
}

# Everything apply is going to change, computed before the first write. Read-only.
export def build-change-plan [
    ygg_home: string,
    plan: record,
    --state: record = {},
    --force,
    --refresh-secrets,
    --sandbox: string = ""
]: nothing -> record<resolved: record, ops: list<any>, private_ops: list<any>, artifacts: list<any>, templates: list<any>, problems: list<any>> {
    let sb = if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
    let state = if ($state | columns | is-empty) { load-state $ygg_home } else { $state }

    # a template that loses its target to another resource is not analysed
    let winners = (winning-templates $plan --sandbox $sb)
    let analysis = (analyze-templates $ygg_home ($plan | upsert templates $winners) --sandbox $sb)
    let resolved = (resolve-link-targets $plan --sandbox $sb --templates $analysis.items)
    let problems = ($analysis.problems | append (secret-file-problems $resolved.private_targets))

    let artifacts = (plan-artifacts $state $resolved $analysis.items --force=$force)
    let resolved = ($resolved
        | upsert targets (with-output-hash $resolved.targets $artifacts)
        | upsert save_targets (with-output-hash $resolved.save_targets $artifacts))
    let all_ops = (compute-link-ops $ygg_home $resolved --force=$force --sandbox $sb --state $state --artifacts $artifacts)
    # a template with a problem has no target row: that is not a removal from the manifest
    let ops = if ($problems | is-empty) {
        $all_ops
    } else {
        let templated = (public-records $state | get -o dest | default [])
        $all_ops | where { |o| ($o.op != "PRUNE") or ($o.dest not-in $templated) }
    }
    let claimed = ($ops | where op != "PRUNE" | get -o dest | default [])
    # a private file taken over by [save] is backed up and forgotten by apply-links itself
    let released = ($ops | where detail == "private_target" | get -o dest | default [] | each { |d| private-key $d })
    let private_ops = (plan-private-ops $state $resolved.private_targets $claimed --force=$force --refresh-secrets=$refresh_secrets --incomplete=($problems | is-not-empty)
        | where { |o| (private-key $o.dest) not-in $released })

    { resolved: $resolved, ops: $ops, private_ops: $private_ops, artifacts: $artifacts, templates: $analysis.items, problems: $problems }
}

# Every reason to refuse the plan before any mutation
export def preflight-change-plan [
    ygg_home: string,
    plan: record,
    change: record,
    --force,
    --quiet,
    --sandbox: string = ""
]: nothing -> list<record<module: string, key: string, reason: string, detail: string>> {
    $change.problems
    | append (preflight-check $ygg_home $plan $change.resolved $change.ops --force=$force --quiet=$quiet --sandbox $sandbox)
}
