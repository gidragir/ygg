# src/private.nu
# Yggdrasil configuration manager — private targets: templates with secrets and [secret_files] (#84, #85)
#
# A PrivateTarget is { kind, module, key, src, dest, on_change, provider, input_hash, external,
# tokens, context, secret_keys }; kind is "template" or "secret_file". Secret values and
# plaintext live in memory only and reach the disk through `stage-atomic-file --private`.

use state.nu [load-state, save-state, stage-atomic-file, commit-atomic-file]
use manifest.nu [load-host-config]
use link/backup.nu [backup-with-notice]
use link/primitives.nu [is-link-or-junction, remove-link-only, normalize-case]
use env/secrets.nu [load-secrets-env, classify-secret-value, resolve-secret-value]
use env/encrypted_files.nu [decrypt-file]
use template/render.nu [render-tokens]

# Comparison key of a path (macOS volumes are case-insensitive by default)
def fold-path [p: string]: nothing -> string {
    let n = (normalize-case $p)
    if $nu.os-info.name == "macos" { $n | str lowercase } else { $n }
}

# SHA-256 of a regular file; "" for anything else
def file-hash [p: string]: nothing -> string {
    if ($p | path type) != "file" {
        return ""
    }
    try { open --raw $p | into binary | hash sha256 } catch { "" }
}

# Private records of the state, one row per dest
def private-records [state: record]: nothing -> list<any> {
    let templates = ($state.templates? | default {} | items { |dest, rec| { dest: $dest, kind: "template", section: "templates", rec: $rec } })
        | where { |r| $r.rec.private? | default false }
    let files = ($state.secret_files? | default {} | items { |dest, rec| { dest: $dest, kind: "secret_file", section: "secret_files", rec: $rec } })
    $templates | append $files | each { |r| $r | insert norm (fold-path $r.dest) }
}

# Decide what to do with every private target and every private record. Read-only.
# --incomplete: `targets` is missing rows (analyze-templates reported problems), so a record
# without a target is not treated as removed from the manifest.
export def plan-private-ops [
    state: record,
    targets: list<any>,
    claimed_dests: list<string>,
    --force,
    --refresh-secrets,
    --incomplete
]: nothing -> list<record> {
    let records = (private-records $state)
    let wanted = ($targets | each { |t| fold-path $t.dest })
    let claimed = ($claimed_dests | each { |d| fold-path $d })
    mut ops = []

    for r in $records {
        if $r.norm in $wanted {
            continue
        }
        let detail = if $r.norm in $claimed { "forget" } else { "removed" }
        if $incomplete and ($detail == "removed") {
            continue
        }
        $ops = ($ops | append {
            op: "PRUNE", dest: $r.dest, src: "", module: ($r.rec.module? | default ""),
            key: ($r.rec.key? | default ""), detail: $detail,
            src_hash: ($r.rec.input_hash? | default ""), dest_hash: (file-hash $r.dest), kind: $r.kind
        })
    }

    for t in $targets {
        let norm = (fold-path $t.dest)
        let found = ($records | where norm == $norm)
        let rec = if ($found | is-empty) { null } else { $found.0.rec }
        let dest_hash = (file-hash $t.dest)
        let ptype: any = ($t.dest | path type)
        let decision = if (is-link-or-junction $t.dest) {
            ["BACKUP_REPLACE", "replace_link"]
        } else if $ptype == null {
            ["COPY", "target_missing"]
        } else if $rec == null {
            ["BACKUP_REPLACE", "unmanaged"]
        } else if $dest_hash != ($rec.output_hash? | default "") {
            if $force { ["BACKUP_REPLACE", "target_modified"] } else { ["CONFLICT", "target_modified"] }
        } else if $t.input_hash != ($rec.input_hash? | default "") {
            ["COPY", "source_changed"]
        } else if $t.external and ($refresh_secrets or $force) {
            ["REFRESH", "refresh"]
        } else {
            ["OK", "unchanged"]
        }
        $ops = ($ops | append {
            op: $decision.0, dest: $t.dest, src: $t.src, module: $t.module, key: $t.key, detail: $decision.1,
            src_hash: $t.input_hash, dest_hash: $dest_hash, kind: $t.kind
        })
    }
    $ops
}

# Physical path of p: links of the deepest existing ancestor resolved, the missing tail appended
def real-path [p: string]: nothing -> string {
    mut base = $p
    mut tail = []
    while ($base | path type) == null {
        let parent = ($base | path dirname)
        if ($parent == "") or ($parent == $base) {
            break
        }
        $tail = ($tail | prepend ($base | path basename))
        $base = $parent
    }
    if (is-link-or-junction $base) and (not ($base | path exists)) {
        error make { msg: $"'($base)' is a broken link; remove it and re-run" }
    }
    let real = ($base | path expand)
    if ($tail | is-empty) { $real } else { $real | path join ...$tail }
}

# Directories private content must never be written into: every module and the rendered artifacts
def guarded-roots [ygg_home: string]: nothing -> list<string> {
    let modules = ($ygg_home | path join "modules")
    let installed = if ($modules | path type) == null { [] } else { ls -a $modules | get name }
    let custom = (load-host-config $ygg_home).modules
        | each { |m| $m.path? | default "" }
        | where { |p| $p != "" }
    [$modules, ($ygg_home | path join ".state" "rendered")]
    | append $installed
    | append $custom
    | each { |d| try { real-path $d } catch { $d } }
    | uniq
}

def is-inside [path: string, root: string]: nothing -> bool {
    let p = (fold-path $path)
    let r = (fold-path $root)
    ($p == $r) or ($p | str starts-with ($r + (char path_sep)))
}

# Why dest must not be touched, or "". Checks the physical parent directory, and for a real
# directory at dest also that no guarded root sits inside it.
def refuse-reason [dest: string, roots: list<string>]: nothing -> string {
    let parent = (real-path ($dest | path dirname))
    let hit = ($roots | where { |r| is-inside $parent $r })
    if ($hit | is-not-empty) {
        return $"'($dest)' resolves to a path inside module or rendered directory '($hit.0)'; change the target"
    }
    if ($dest | path type) == "dir" {
        let real = (real-path $dest)
        let holds = ($roots | where { |r| is-inside $r $real })
        if ($holds | is-not-empty) {
            return $"'($dest)' is a directory inside module or rendered data '($holds.0)'; change the target"
        }
    }
    ""
}

# One secret key -> { ok, value, error }; error text never carries the value
def resolve-secret [secrets: record, key: string]: nothing -> record<ok: bool, value: string, error: string> {
    let fail = { |error: string| { ok: false, value: "", error: $error } }
    let raw = ($secrets | get -o $key)
    if $raw == null {
        return (do $fail $"secret '($key)' is not set; add it to secrets.toml")
    }
    let type = ($raw | describe)
    if ($type starts-with "record") or ($type starts-with "table") or ($type starts-with "list") {
        return (do $fail $"secret '($key)' must be a single value in secrets.toml")
    }
    let text = if $type == "string" { $raw } else { $raw | to json --raw }
    let kind = (classify-secret-value $text).kind
    let resolved = (try {
        { ok: true, value: (resolve-secret-value $text), error: "" }
    } catch { |e|
        # an eval: reference is a command line that may itself hold sensitive text
        let why = if $kind == "eval" { "eval command failed" } else { $e.msg | lines | get -o 0 | default "" }
        do $fail $"cannot resolve secret '($key)': ($why)"
    })
    if $resolved.ok and ($resolved.value == "") {
        return (do $fail $"secret '($key)' is empty; set its value")
    }
    $resolved
}

# Plaintext of a target; `cache` keeps each secret key resolved at most once per apply
def produce-content [target: record, secrets: record, cache: record, config: record]: nothing -> record {
    if $target.kind == "secret_file" {
        let r = (decrypt-file $target.provider $target.src $config)
        return { ok: $r.ok, content: $r.content, error: $r.error, cache: $cache }
    }
    mut resolved = $cache
    mut values = {}
    for key in $target.secret_keys {
        if $key not-in ($resolved | columns) {
            $resolved = ($resolved | insert $key (resolve-secret $secrets $key))
        }
        let secret = ($resolved | get $key)
        if not $secret.ok {
            return { ok: false, content: "", error: $secret.error, cache: $resolved }
        }
        $values = ($values | upsert $key $secret.value)
    }
    let context = ($target.context | upsert secret $values)
    let out = (try {
        { ok: true, content: (render-tokens $target.tokens $context), error: "" }
    } catch { |e|
        { ok: false, content: "", error: $e.msg }
    })
    $out | insert cache $resolved
}

# Write one target. Returns { op, detail, record }: `record` is what belongs in the state.
def write-target [
    ygg_home: string,
    op: record,
    target: record,
    content: any,
    old: any
]: nothing -> record<op: string, detail: string, output_hash: string> {
    let dest = $op.dest
    let output_hash = ($content | hash sha256)
    let ptype: any = ($dest | path type)
    let current = (file-hash $dest)
    # only BACKUP_REPLACE may overwrite something the plan did not see
    if ($op.op != "BACKUP_REPLACE") and ($ptype != null) and (($ptype != "file") or ($current != $op.dest_hash)) {
        error make { msg: $"'($dest)' changed after planning; re-run ygg apply" }
    }
    if ($op.op == "REFRESH") and ($old != null) and ($current == $output_hash) and ($old.output_hash? == $output_hash) {
        return { op: "OK", detail: "unchanged", output_hash: $output_hash }
    }
    # the user's file or link leaves its place only once the new content is staged next to it
    let staged = (stage-atomic-file --private $dest $content)
    try {
        if $ptype == "symlink" {
            remove-link-only $dest
        } else if ($ptype != null) and ($op.op == "BACKUP_REPLACE") {
            backup-with-notice $ygg_home $dest --private | ignore
        }
    } catch { |err|
        try { rm -f $staged } catch { }
        error make { msg: $err.msg }
    }
    commit-atomic-file $staged $dest
    let done = if $op.op == "REFRESH" { "COPY" } else { $op.op }
    { op: $done, detail: $op.detail, output_hash: $output_hash }
}

# State record of a written target (design §4.3)
def state-record [target: record, output_hash: string]: nothing -> record {
    let own = if $target.kind == "template" {
        { mode: "copy", private: true, artifact: "" }
    } else {
        { provider: $target.provider, private: true }
    }
    { module: $target.module, key: $target.key }
    | merge $own
    | merge { input_hash: $target.input_hash, output_hash: $output_hash }
}

# Drop the private records of dest from one section (other spellings of the path included).
# --keep leaves that exact key, so rewriting it later keeps its place and state.json unchanged.
def drop-record [state: record, section: string, dest: string, --keep: string = ""]: nothing -> record {
    let norm = (fold-path $dest)
    let table = ($state | get -o $section | default {})
    let gone = ($table | columns | where { |k|
        ($k != $keep) and ((fold-path $k) == $norm) and ($section == "secret_files" or (($table | get $k).private? | default false))
    })
    $state | upsert $section ($gone | reduce -f $table { |k, acc| $acc | reject $k })
}

# Execute the ops of plan-private-ops: PRUNE first, then writes. A failed target does not stop
# the others and keeps its old state record. OK and CONFLICT touch no file, but their record
# follows the target to its current module and key. The state is re-read and saved once at the end.
export def apply-private-files [
    ygg_home: string,
    targets: list<any>,
    ops: list<any>,
    config: record
]: nothing -> record<ops: list<any>, pruned: list<string>, failed: list<record<dest: string, src: string, module: string, stderr: string>>> {
    let work = ($ops | where { |o| $o.op not-in ["OK", "CONFLICT"] })
    let records = (private-records (load-state $ygg_home))
    # records whose owner differs from the target; input_hash does not depend on module or key
    let moved = ($ops | where { |o| $o.op in ["OK", "CONFLICT"] } | each { |o|
        let norm = (fold-path $o.dest)
        $records
        | where { |r| ($r.norm == $norm) and (($r.rec.module? != $o.module) or ($r.rec.key? != $o.key)) }
        | each { |r| { section: $r.section, dest: $r.dest, module: $o.module, key: $o.key } }
    } | flatten)
    if ($work | is-empty) and ($moved | is-empty) {
        return { ops: $ops, pruned: [], failed: [] }
    }
    let roots = if ($work | is-empty) { [] } else { guarded-roots $ygg_home }
    let secrets = if ($work | is-empty) { {} } else { load-secrets-env $ygg_home }

    mut pruned = []
    mut failed = []
    mut removed = []
    for op in ($work | where op == "PRUNE") {
        let section = if $op.kind == "template" { "templates" } else { "secret_files" }
        let error = (try {
            if ($op.detail == "removed") and (($op.dest | path type) != null) {
                # only our own regular file is moved away; a link, a directory or a path that now
                # leads into a module is left alone and merely forgotten
                let reason = (refuse-reason $op.dest $roots)
                if ($reason == "") and (($op.dest | path type) == "file") {
                    backup-with-notice $ygg_home $op.dest --private | ignore
                } else {
                    print -e $"[ygg] Warning: left '($op.dest)' in place \(module '($op.module)', key '($op.key)'\): it is no longer a file managed by ygg"
                }
            }
            ""
        } catch { |e| $e.msg })
        if $error == "" {
            $pruned = ($pruned | append $op.dest)
            $removed = ($removed | append { section: $section, dest: $op.dest })
        } else {
            $failed = ($failed | append { dest: $op.dest, src: $op.src, module: $op.module, stderr: $"key '($op.key)': ($error)" })
        }
    }

    mut cache = {}
    mut written = []
    mut done = []
    for op in ($work | where op != "PRUNE") {
        let norm = (fold-path $op.dest)
        let target = ($targets | where { |t| (fold-path $t.dest) == $norm } | get -o 0)
        let found = ($records | where norm == $norm)
        let old = if ($found | is-empty) { null } else { $found.0.rec }

        # refuse before resolving anything: no provider is called for a target that cannot be written
        mut error = if $target == null {
            "no private target for this operation"
        } else {
            try { refuse-reason $op.dest $roots } catch { |e| $e.msg }
        }
        mut content: any = ""
        if $error == "" {
            let produced = (produce-content $target $secrets $cache $config)
            $cache = $produced.cache
            $error = $produced.error
            $content = $produced.content
        }
        mut result: any = null
        if $error == "" {
            let data = $content
            let outcome = (try {
                # checked again right before the write: a provider may run for a long time
                let reason = (refuse-reason $op.dest $roots)
                if $reason != "" {
                    error make { msg: $reason }
                }
                { error: "", result: (write-target $ygg_home $op $target $data $old) }
            } catch { |e|
                { error: $e.msg, result: null }
            })
            $error = $outcome.error
            $result = $outcome.result
        }

        if $error == "" {
            $written = ($written | append { dest: $op.dest, kind: $target.kind, record: (state-record $target $result.output_hash) })
            $done = ($done | append { dest: $op.dest, op: $result.op, detail: $result.detail })
        } else {
            $failed = ($failed | append { dest: $op.dest, src: $op.src, module: $op.module, stderr: $"key '($op.key)': ($error)" })
            if $op.op == "REFRESH" {
                $done = ($done | append { dest: $op.dest, op: "COPY", detail: $op.detail })
            }
        }
    }

    if ($removed | is-not-empty) or ($written | is-not-empty) or ($moved | is-not-empty) {
        mut state = (load-state $ygg_home)
        for m in $moved {
            let table = ($state | get $m.section)
            let rec = ($table | get $m.dest | merge { module: $m.module, key: $m.key })
            $state = ($state | upsert $m.section ($table | upsert $m.dest $rec))
        }
        for r in $removed {
            $state = (drop-record $state $r.section $r.dest)
        }
        for w in $written {
            let section = if $w.kind == "template" { "templates" } else { "secret_files" }
            # a dest has one private owner: drop the record of the other kind too
            let other = if $w.kind == "template" { "secret_files" } else { "templates" }
            $state = (drop-record (drop-record $state $other $w.dest) $section $w.dest --keep $w.dest)
            $state = ($state | upsert $section ($state | get $section | upsert $w.dest $w.record))
        }
        save-state $ygg_home $state
    }

    let results = $done
    let out_ops = ($ops | each { |o|
        let hit = ($results | where dest == $o.dest)
        if ($o.op == "PRUNE") or ($hit | is-empty) { $o } else { $o | merge { op: $hit.0.op, detail: $hit.0.detail } }
    })
    { ops: $out_ops, pruned: $pruned, failed: $failed }
}
