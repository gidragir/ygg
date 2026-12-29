# src/container.nu
# Yggdrasil configuration manager — module containers (RFC-059): compose stack discovery

use pkg.nu [run-with-timeout]
use progress.nu [progress-clear-line]
use state.nu [load-state, save-state]

# Whitelist of container runtimes (docker compose / podman compose)
export const CONTAINER_RUNTIMES = ["docker", "podman"]

const COMPOSE_DEFAULT_NAMES = ["compose.yaml" "compose.yml" "docker-compose.yaml" "docker-compose.yml"]

def native-rel-path [rel: string]: nothing -> string {
    $rel | str replace --all "\\" "/" | str replace --all "/" (char path_sep)
}

# Normalize a compose project name: lowercase, [a-z0-9_-] only, collapsed dashes, trimmed edges
export def normalize-project-name [raw: string]: nothing -> string {
    $raw
    | str lowercase
    | str replace --all --regex '[^a-z0-9_-]' '-'
    | str replace --all --regex '-{2,}' '-'
    | str replace --all --regex '^[-_]+|[-_]+$' ''
}

# Absolute path of `<stem>.override.<ext>` next to the compose file, or "" if absent
export def find-override-file [file: string]: nothing -> string {
    let { parent: $parent, stem: $stem, extension: $extension } = ($file | path parse)
    let ext = if ($extension | is-empty) { "" } else { $".($extension)" }
    let cand = ($parent | path join $"($stem).override($ext)")
    if ($cand | path type) == "file" { $cand } else { "" }
}

# Top-level `name:` of a compose file ("" if missing / unreadable); regex fallback for YAML tags
def read-compose-name [file: string]: nothing -> string {
    let raw = (try { open --raw $file } catch { return "" })
    let parsed = (try {
        let y = ($raw | from yaml)
        let n = (if (($y | describe) starts-with "record") { $y.name? } else { null })
        if ($n != null) and (($n | describe) == "string") { $n } else { "" }
    } catch {
        let m = ($raw | lines | each { |l| $l | parse --regex '^name:\s*(?<n>["\x27]?[A-Za-z0-9][^\s#]*)' } | flatten)
        if ($m | is-empty) { "" } else { ($m | first | get n | str trim --char '"' | str trim --char "'") }
    })
    $parsed
}

# Compose project name: top-level `name:` or `<module>[-<parent dir>]`, normalized
export def compose-project-name [module: string, mod_dir: string, file: string]: nothing -> string {
    let declared = (read-compose-name $file)
    let raw = if ($declared != "") {
        $declared
    } else {
        let rel_parts = (try { (($file | path expand -n | path relative-to ($mod_dir | path expand -n)) | str replace --all "\\" "/" | split row "/") } catch { [] })
        if ($rel_parts | length) <= 1 { $module } else { $"($module)-($rel_parts | drop 1 | last)" }
    }
    normalize-project-name $raw
}

# Discover compose stacks of a module (enabled flag is set by the caller)
export def discover-stacks [module: string, mod_dir: string, cfg: record, scope_files: list<string>]: nothing -> list<record> {
    let base = if ($cfg.files? != null) {
        let f = $cfg.files
        if (($f | describe) starts-with "list") { $f } else { [$f] }
    } else {
        let found = ($COMPOSE_DEFAULT_NAMES | where { |n| (($mod_dir | path join $n) | path type) == "file" })
        if ($found | is-empty) { [] } else { [($found | first)] }
    }
    $base | append $scope_files | each { |r| $r | str replace --all "\\" "/" | str replace --regex '^\./' '' } | uniq | each { |rel|
        let file = ($mod_dir | path join (native-rel-path $rel))
        {
            module: $module,
            rel: $rel,
            file: $file,
            override: (find-override-file $file),
            project: (compose-project-name $module $mod_dir $file),
            enabled: false
        }
    }
}

# Preflight validation of container stacks (RFC-059); only enabled stacks are checked for files/collisions
export def check-container-stacks [plan: record]: nothing -> list<record<module: string, key: string, reason: string, detail: string>> {
    mut problems = []
    let mods = ($plan.modules? | default [])
    let settings = ($plan.container_settings? | default { runtime: "", timeout: 600 })
    let rt = ($settings.runtime? | default "")
    if $rt != "" and ($rt not-in $CONTAINER_RUNTIMES) {
        $problems = ($problems | append {
            module: "containers", key: "runtime", reason: "invalid_container_runtime",
            detail: $"Unsupported container runtime '($rt)' \(allowed: ($CONTAINER_RUNTIMES | str join ', ')\)"
        })
    }
    for m in $mods {
        let raw = ($m.containers_raw? | default null)
        if $raw != null and (($raw | describe) != "bool") {
            $problems = ($problems | append {
                module: $m.name, key: "containers", reason: "invalid_containers_flag",
                detail: $"Module '($m.name)': 'containers' must be true or false, got '($raw)'"
            })
        }
    }
    let enabled = ($plan.containers? | default [] | where enabled == true)
    mut valid = []
    for st in $enabled {
        let mod_dir = ($mods | where name == $st.module | get -o 0.dir | default "")
        let rel = ($st.rel | str replace --all "\\" "/")
        let abs_rel = ($rel | str starts-with "/") or ($rel =~ '^[A-Za-z]:')
        let parts = ($rel | split row "/")
        let outside = $abs_rel or (".." in $parts) or ($mod_dir != "" and (not (($st.file | path expand -n) | str starts-with (($mod_dir | path expand -n) + (char path_sep)))))
        if $outside {
            $problems = ($problems | append {
                module: $st.module, key: $st.rel, reason: "container_path_outside_module",
                detail: $"Compose file '($st.rel)' is outside module '($st.module)'"
            })
        } else if (($st.file | path type) != "file") {
            $problems = ($problems | append {
                module: $st.module, key: $st.rel, reason: "container_file_missing",
                detail: $"Compose file '($st.rel)' of module '($st.module)' not found"
            })
        } else {
            $valid = ($valid | append $st)
        }
    }
    for g in ($valid | group-by project | transpose project stacks) {
        if ($g.stacks | length) > 1 {
            let who = ($g.stacks | each { |s| $"($s.module): ($s.rel)" } | str join ", ")
            $problems = ($problems | append {
                module: ($g.stacks | first | get module), key: $g.project, reason: "container_project_collision",
                detail: $"Compose project name '($g.project)' is used by several stacks \(($who)\)"
            })
        }
    }
    $problems
}

# True when `docker compose version` output reports Compose v2+ (v1 / podman-compose are rejected)
export def compose-version-ok [output: string]: nothing -> bool {
    let m = ($output | lines | each { |l| $l | parse --regex 'Docker Compose version v?(?<major>\d+)\.' } | flatten)
    if ($m | is-empty) { return false }
    ($m | first | get major | into int) >= 2
}

def container-sandbox [sandbox: string]: nothing -> string {
    if ($sandbox != "") { $sandbox } else { ($env.YGG_SANDBOX? | default "") }
}

# Probe a single runtime: ok | no_runtime | unsupported_provider | daemon_down
def probe-runtime [rt: string]: nothing -> record<runtime: string, status: string, detail: string> {
    if (which $rt | is-empty) {
        return { runtime: $rt, status: "no_runtime", detail: $"($rt) not found in PATH" }
    }
    let { exit_code: $v_code, stdout: $v_out, stderr: $v_err } = (run-with-timeout [$rt "compose" "version"] 30)
    if $v_code != 0 or not (compose-version-ok ($v_out + "\n" + $v_err)) {
        return { runtime: $rt, status: "unsupported_provider", detail: "install the docker-compose v2 plugin" }
    }
    let { exit_code: $d_code, stderr: $d_err } = (run-with-timeout [$rt "compose" "ls" "--format" "json"] 30)
    if $d_code != 0 {
        return { runtime: $rt, status: "daemon_down", detail: ($d_err | str trim) }
    }
    { runtime: $rt, status: "ok", detail: "" }
}

# Detect the container runtime (docker -> podman unless forced by --runtime / settings.runtime)
export def detect-container-runtime [
    settings: record,
    --runtime: string = "",
    --sandbox: string = ""
]: nothing -> record<runtime: string, status: string, detail: string> {
    let forced = if ($runtime != "") { $runtime } else { ($settings.runtime? | default "") }
    let mock_log = ($env.YGG_MOCK_PKG_LOG? | default "")
    let sb = (container-sandbox $sandbox)
    let first_rt = if ($forced != "") { $forced } else { "docker" }
    if ($mock_log == "") and ($sb != "") {
        return { runtime: $first_rt, status: "skipped_sandbox", detail: "sandbox" }
    }
    if ($mock_log != "") {
        $"container-probe: ($first_rt) compose version\n" | save --append $mock_log
        let st = ($env.YGG_MOCK_CONTAINER_STATUS? | default "ok")
        return { runtime: $first_rt, status: (if ($st == "") { "ok" } else { $st }), detail: "mock" }
    }
    if ($forced != "") {
        return (probe-runtime $forced)
    }
    let results = ($CONTAINER_RUNTIMES | each { |r| probe-runtime $r })
    let ok = ($results | where status == "ok")
    if not ($ok | is-empty) { return ($ok | first) }
    let pick = ($results | where status != "no_runtime")
    if ($pick | is-empty) {
        { runtime: "", status: "no_runtime", detail: "neither docker nor podman found in PATH" }
    } else {
        $pick | first
    }
}

# argv for a compose action (no -v / --volumes / --rmi ever)
export def build-compose-argv [runtime: string, action: string, stack: record]: nothing -> list<string> {
    let files = (["-f" $stack.file] | append (if (($stack.override? | default "") != "") { ["-f" $stack.override] } else { [] }))
    match $action {
        "up" => ([$runtime "compose"] | append $files | append ["-p" $stack.project "up" "-d" "--remove-orphans"]),
        "down" => [$runtime "compose" "-p" $stack.project "down"],
        "pull" => ([$runtime "compose"] | append $files | append ["-p" $stack.project "pull" "--ignore-buildable"]),
        "build" => ([$runtime "compose"] | append $files | append ["-p" $stack.project "build" "--pull"]),
        _ => (error make { msg: $"Unknown compose action '($action)'" })
    }
}

# Execute a compose argv (mock / sandbox / dry-run aware)
export def run-compose [
    argv: list<string>,
    timeout: int,
    --dry-run,
    --sandbox: string = "",
    --label: string = ""
]: nothing -> record<status: string, stderr: string> {
    if $dry_run { return { status: "dry_run", stderr: "" } }
    let mock_log = ($env.YGG_MOCK_PKG_LOG? | default "")
    let sb = (container-sandbox $sandbox)
    if ($mock_log == "") and ($sb != "") { return { status: "skipped_sandbox", stderr: "" } }
    let cmd_str = ($argv | str join " ")
    if ($mock_log != "") {
        let fails = ($env.YGG_MOCK_CONTAINER_FAIL? | default "" | split row "," | each { |c| $c | str trim } | where { |c| $c != "" })
        $"container: ($cmd_str)\n" | save --append $mock_log
        if ($fails | any { |f| $cmd_str | str contains $f }) {
            return { status: "failed", stderr: $"mock failure: ($cmd_str)" }
        }
        return { status: "ok", stderr: "" }
    }
    let r = (run-with-timeout $argv $timeout --label $label)
    if $r.exit_code == 0 { { status: "ok", stderr: "" } } else { { status: "failed", stderr: ($r.stderr | str trim) } }
}

# True when any service of the compose file declares `build`; YAML is parsed, regex fallback for tags
export def stack-has-build [file: string]: nothing -> bool {
    let raw = (try { open --raw $file } catch { return false })
    try {
        let y = ($raw | from yaml)
        let svc = (if (($y | describe) starts-with "record") { $y.services? } else { null })
        if $svc == null or not (($svc | describe) starts-with "record") { return false }
        $svc | values | any { |v| (($v | describe) starts-with "record") and ($v.build? != null) }
    } catch {
        $raw | lines | any { |l| $l =~ '^\s+build:' }
    }
}

# SHA-256 over compose file, override and sibling .env (missing files skipped)
export def stack-inputs-hash [stack: record]: nothing -> string {
    let dir = ($stack.file | path dirname)
    let cands = ([$stack.file ($stack.override? | default "") ($dir | path join ".env")] | where { |f| $f != "" })
    $cands | each { |f|
        if (($f | path type) == "file") { $"($f | path basename):(open --raw $f | hash sha256)" } else { null }
    } | compact | str join "\n" | hash sha256
}

# Set `enabled` on stacks of the given modules (`--containers` / `--no-containers` overrides)
export def apply-container-overrides [plan: record, enable: list<string>, disable: list<string>]: nothing -> record {
    let stacks = ($plan.containers? | default [])
    if ($stacks | is-empty) or (($enable | is-empty) and ($disable | is-empty)) { return $plan }
    let updated = ($stacks | each { |s|
        if ($s.module in $enable) {
            $s | upsert enabled true
        } else if ($s.module in $disable) {
            $s | upsert enabled false
        } else {
            $s
        }
    })
    $plan | upsert containers $updated
}

def container-hash-key [module: string, project: string]: nothing -> string {
    $"containers:($module):($project)"
}

def skipped-status-of [det_status: string]: nothing -> string {
    if $det_status == "daemon_down" { "skipped_daemon_down" } else { "skipped_no_runtime" }
}

# containers step of apply (RFC-059 §5.6): down for vanished/disabled stacks, up for new/changed ones
export def run-container-step [
    ygg_home: string,
    plan: record,
    --dry-run,
    --force-up: list<string> = [],
    --strict,
    --sandbox: string = ""
]: nothing -> record<status: string, results: list<record<module: string, project: string, action: string, status: string, stderr: string, reason: string>>> {
    let settings = ($plan.container_settings? | default { runtime: "", timeout: 600 })
    let timeout = ($settings.timeout? | default 600)
    let stacks = ($plan.containers? | default [])
    let enabled = ($stacks | where enabled == true)
    let plan_mods = ($plan.modules? | default [] | each { |m| $m.name })
    let state = (load-state $ygg_home)
    let st_entries = ($state.containers? | default [])
    let st_hashes = ($state.hashes? | default {})

    let downs = ($st_entries | where { |e|
        ($enabled | where { |s| $s.module == $e.module and $s.project == $e.project } | is-empty)
    } | each { |e|
        let reason = if ($e.module not-in $plan_mods) {
            "module removed"
        } else if ($stacks | where { |s| $s.module == $e.module and $s.project == $e.project } | is-empty) {
            "removed from manifest"
        } else {
            "disabled"
        }
        { module: $e.module, project: $e.project, action: "down", reason: $reason, stack: $e, runtime: ($e.runtime? | default "") }
    })
    let ups = ($enabled | where { |s|
        let in_state = ($st_entries | where { |e| $e.module == $s.module and $e.project == $s.project } | is-not-empty)
        let saved = ($st_hashes | get -o (container-hash-key $s.module $s.project))
        ($s.module in $force_up) or (not $in_state) or ($saved != (stack-inputs-hash $s))
    } | each { |s|
        { module: $s.module, project: $s.project, action: "up", reason: $s.rel, stack: $s, runtime: "" }
    })
    let cands = ($downs | append $ups)
    if ($cands | is-empty) { return { status: "noop", results: [] } }

    let mk = { |c, status, stderr| { module: $c.module, project: $c.project, action: $c.action, status: $status, stderr: $stderr, reason: $c.reason } }

    if $dry_run {
        return { status: "dry_run", results: ($cands | each { |c| do $mk $c "dry_run" "" }) }
    }

    let mock_log = ($env.YGG_MOCK_PKG_LOG? | default "")
    if ($mock_log == "") and ((container-sandbox $sandbox) != "") {
        return { status: "skipped_sandbox", results: ($cands | each { |c| do $mk $c "skipped_sandbox" "" }) }
    }

    # runtime detection: once for `up`, once per distinct recorded runtime for `down`
    mut det = {}
    if ($ups | is-not-empty) {
        $det = ($det | insert "up" (detect-container-runtime $settings --sandbox $sandbox))
    }
    for rt in ($downs | get runtime | uniq) {
        let r = if $rt == "" { detect-container-runtime $settings --sandbox $sandbox } else { detect-container-runtime $settings --runtime $rt --sandbox $sandbox }
        $det = ($det | insert $"down:($rt)" $r)
    }
    for k in ($det | columns) {
        let r = ($det | get $k)
        if $r.status != "ok" {
            let msg = $"[ygg] Container runtime '($r.runtime)' unavailable \(($r.status)\): ($r.detail). Start the daemon / install docker-compose v2 and rerun 'ygg apply'."
            if $strict { error make { msg: $msg } }
            progress-clear-line
            print -e $msg
        }
    }

    mut new_entries = $st_entries
    mut new_hashes = $st_hashes
    mut results = []
    for c in $downs {
        let r = ($det | get $"down:($c.runtime)")
        if $r.status != "ok" {
            $results = ($results | append (do $mk $c (skipped-status-of $r.status) ""))
            continue
        }
        let res = (run-compose (build-compose-argv $r.runtime "down" $c.stack) $timeout --sandbox $sandbox --label $"[containers] down ($c.module)/($c.project)")
        $results = ($results | append (do $mk $c $res.status $res.stderr))
        if $res.status == "ok" {
            $new_entries = ($new_entries | where { |e| not ($e.module == $c.module and $e.project == $c.project) })
            $new_hashes = ($new_hashes | reject -o (container-hash-key $c.module $c.project))
        }
    }
    for c in $ups {
        let r = ($det | get "up")
        if $r.status != "ok" {
            $results = ($results | append (do $mk $c (skipped-status-of $r.status) ""))
            continue
        }
        let res = (run-compose (build-compose-argv $r.runtime "up" $c.stack) $timeout --sandbox $sandbox --label $"[containers] up ($c.module)/($c.project)")
        $results = ($results | append (do $mk $c $res.status $res.stderr))
        if $res.status == "ok" {
            let s = $c.stack
            $new_entries = ($new_entries | where { |e| not ($e.module == $c.module and $e.project == $c.project) } | append { module: $c.module, project: $c.project, file: $s.file, override: ($s.override? | default ""), runtime: $r.runtime })
            $new_hashes = ($new_hashes | upsert (container-hash-key $c.module $c.project) (stack-inputs-hash $s))
        }
    }

    if ($results | where status == "ok" | is-not-empty) {
        save-state $ygg_home ($state | upsert containers $new_entries | upsert hashes $new_hashes)
    }
    let statuses = ($results | get status)
    let overall = if ("failed" in $statuses) { "failed" } else if ("ok" in $statuses) { "ok" } else { $statuses | first }
    { status: $overall, results: $results }
}

# Modules targeted by `apply --containers` / `--no-containers` (mode: enable | disable); empty `modules` = all eligible
export def resolve-container-targets [plan: record, modules: list<string>, mode: string]: nothing -> list<string> {
    let stacks = ($plan.containers? | default [])
    let plan_mods = ($plan.modules? | default [] | each { |m| $m.name })
    if ($modules | is-empty) {
        let pool = if $mode == "disable" { $stacks | where enabled == true } else { $stacks }
        return ($pool | get module | uniq)
    }
    for m in $modules {
        if $m not-in $plan_mods {
            error make { msg: $"Module '($m)' not found" }
        }
        if ($stacks | where module == $m | is-empty) {
            error make { msg: $"Module '($m)' declares no containers" }
        }
    }
    $modules | uniq
}

# y / yes (case-insensitive, trimmed) -> true, anything else -> false
export def parse-yes-answer [answer: string]: nothing -> bool {
    ($answer | str trim | str lowercase) in ["y" "yes"]
}

# Ask whether to start the containers of a freshly added module; false without a terminal
export def ask-containers [name: string, rels: list<string>]: nothing -> bool {
    if (($env.YGG_NONINTERACTIVE? | default "") == "1") or (not (is-terminal --stdin)) {
        print -e $"[ygg] Containers of '($name)' are not started. Run: ygg apply --containers ($name)"
        return false
    }
    let answer = (try { input $"Module '($name)' declares containers \(($rels | str join ', ')\). Start them now? [y/N]: " } catch { "" })
    parse-yes-answer $answer
}

def container-warn-down [rt: string, project: string, why: string]: nothing -> nothing {
    let r = if $rt == "" { "docker" } else { $rt }
    progress-clear-line
    print -e $"[ygg] Could not stop containers of project '($project)' \(($why)\). Run manually: ($r) compose -p ($project) down"
}

# `ygg upgrade --containers`: pull -> [build] -> down -> up for enabled stacks (RFC-059 §5.8)
export def upgrade-containers [
    ygg_home: string,
    plan: record,
    modules: list<string>,
    --dry-run,
    --sandbox: string = ""
]: nothing -> list<record<module: string, project: string, status: string, stderr: string>> {
    let settings = ($plan.container_settings? | default { runtime: "", timeout: 600 })
    let timeout = ($settings.timeout? | default 600)
    let stacks = ($plan.containers? | default [])
    for m in $modules {
        let ms = ($stacks | where module == $m)
        if ($ms | is-empty) {
            error make { msg: (if $m in ($plan.modules? | default [] | get name) { $"Module '($m)' declares no containers" } else { $"Module '($m)' not found" }) }
        }
        if ($ms | where enabled == true | is-empty) {
            error make { msg: $"Containers of '($m)' are disabled. Run: ygg apply --containers ($m)" }
        }
    }
    let targets = ($stacks | where enabled == true | where { |s| ($modules | is-empty) or ($s.module in $modules) })
    if ($targets | is-empty) { return [] }
    let mk = { |s, status, stderr| { module: $s.module, project: $s.project, status: $status, stderr: $stderr } }
    let steps_of = { |rt, s|
        ["pull"] | append (if (stack-has-build $s.file) { ["build"] } else { [] }) | append ["down" "up"] | each { |a| build-compose-argv $rt $a $s }
    }

    if $dry_run {
        let rt = (let r = ($settings.runtime? | default ""); if $r == "" { "docker" } else { $r })
        for s in $targets {
            for argv in (do $steps_of $rt $s) {
                print ("  " + ("CONTAINER" | fill -w 15) + " " + ($argv | str join " "))
            }
        }
        return ($targets | each { |s| do $mk $s "dry_run" "" })
    }

    let mock_log = ($env.YGG_MOCK_PKG_LOG? | default "")
    if ($mock_log == "") and ((container-sandbox $sandbox) != "") {
        return ($targets | each { |s| do $mk $s "skipped_sandbox" "" })
    }

    let det = (detect-container-runtime $settings --sandbox $sandbox)
    if $det.status != "ok" {
        error make { msg: $"Container runtime '($det.runtime)' unavailable \(($det.status)\): ($det.detail)" }
    }
    let rt = $det.runtime

    let state = (load-state $ygg_home)
    mut entries = ($state.containers? | default [])
    mut hashes = ($state.hashes? | default {})
    mut results = []
    mut changed = false
    for s in $targets {
        let existing = ($entries | where { |e| $e.module == $s.module and $e.project == $s.project })
        let entry_rt = if ($existing | is-empty) { "" } else { ($existing | first | get -o runtime | default "") }
        let pre_steps = (["pull"] | append (if (stack-has-build $s.file) { ["build"] } else { [] }))
        mut res = { status: "ok", stderr: "" }
        for a in $pre_steps {
            $res = (run-compose (build-compose-argv $rt $a $s) $timeout --sandbox $sandbox --label $"[containers] ($a) ($s.module)/($s.project)")
            if $res.status != "ok" { break }
        }
        if $res.status == "ok" {
            let down_rt = if ($entry_rt != "") and ($entry_rt != $rt) {
                let d = (detect-container-runtime $settings --runtime $entry_rt --sandbox $sandbox)
                if $d.status != "ok" {
                    $res = { status: "failed", stderr: $"Container runtime '($d.runtime)' unavailable \(($d.status)\): ($d.detail)" }
                    ""
                } else {
                    $d.runtime
                }
            } else {
                $rt
            }
            if $res.status == "ok" {
                $res = (run-compose (build-compose-argv $down_rt "down" $s) $timeout --sandbox $sandbox --label $"[containers] down ($s.module)/($s.project)")
            }
            if $res.status == "ok" {
                $res = (run-compose (build-compose-argv $rt "up" $s) $timeout --sandbox $sandbox --label $"[containers] up ($s.module)/($s.project)")
            }
        }
        $results = ($results | append (do $mk $s $res.status $res.stderr))
        if $res.status == "ok" {
            $changed = true
            $entries = ($entries | where { |e| not ($e.module == $s.module and $e.project == $s.project) } | append { module: $s.module, project: $s.project, file: $s.file, override: ($s.override? | default ""), runtime: $rt })
            $hashes = ($hashes | upsert (container-hash-key $s.module $s.project) (stack-inputs-hash $s))
        }
    }
    if $changed {
        save-state $ygg_home ($state | upsert containers $entries | upsert hashes $hashes)
    }
    $results
}

# `down` of all recorded stacks of a module (before `ygg remove`); entries are always dropped, never `-v`
export def down-module-stacks [
    ygg_home: string,
    module: string,
    settings: record,
    --sandbox: string = ""
]: nothing -> list<record> {
    let state = (load-state $ygg_home)
    let mine = ($state.containers? | default [] | where module == $module)
    if ($mine | is-empty) { return [] }
    let timeout = ($settings.timeout? | default 600)
    let mock_log = ($env.YGG_MOCK_PKG_LOG? | default "")
    let sandboxed = ($mock_log == "") and ((container-sandbox $sandbox) != "")
    mut results = []
    for e in $mine {
        let rt = ($e.runtime? | default "")
        if $sandboxed {
            container-warn-down $rt $e.project "sandbox"
            $results = ($results | append { module: $module, project: $e.project, status: "skipped_sandbox", stderr: "" })
            continue
        }
        let det = if $rt == "" { detect-container-runtime $settings --sandbox $sandbox } else { detect-container-runtime $settings --runtime $rt --sandbox $sandbox }
        if $det.status != "ok" {
            container-warn-down $rt $e.project $"runtime ($det.status)"
            $results = ($results | append { module: $module, project: $e.project, status: $"skipped_($det.status)", stderr: "" })
            continue
        }
        let res = (run-compose (build-compose-argv $det.runtime "down" { project: $e.project, file: ($e.file? | default ""), override: ($e.override? | default "") }) $timeout --sandbox $sandbox --label $"[containers] down ($module)/($e.project)")
        if $res.status != "ok" {
            container-warn-down $det.runtime $e.project (if $res.stderr == "" { $res.status } else { $res.stderr })
        }
        $results = ($results | append { module: $module, project: $e.project, status: $res.status, stderr: $res.stderr })
    }
    let fresh = (load-state $ygg_home)
    let keep = ($fresh.containers? | default [] | where { |e| $e.module != $module })
    let hashes = ($fresh.hashes? | default {} | reject -o ...($mine | each { |e| container-hash-key $module $e.project }))
    save-state $ygg_home ($fresh | upsert containers $keep | upsert hashes $hashes)
    $results
}

# List running compose project names via `<runtime> compose ls --format json` (read-only).
# In mock mode (`YGG_MOCK_PKG_LOG` non-empty) reads `YGG_MOCK_CONTAINER_RUNNING` without logging.
export def list-running-projects [runtime: string]: nothing -> list<string> {
    let mock_log = ($env.YGG_MOCK_PKG_LOG? | default "")
    if ($mock_log != "") {
        return ($env.YGG_MOCK_CONTAINER_RUNNING? | default "" | split row "," | each { |s| $s | str trim } | where { |s| $s != "" })
    }
    if (($env.YGG_SANDBOX? | default "") != "") or ($runtime == "") {
        return []
    }
    let r = (run-with-timeout [$runtime "compose" "ls" "--format" "json"] 30)
    if $r.exit_code != 0 {
        return []
    }
    try {
        $r.stdout
        | from json
        | each { |row| $row.Name? | default ($row.name? | default "") }
        | where { |n| $n != "" }
    } catch {
        []
    }
}

# Pure status label for a module's containers column:
# "-" | "off" | "on N/M running" | "on (no runtime)" | "on (daemon down)"
export def container-status-label [
    stacks: list,
    state_containers: list,
    runtime: record,
    running: list<string>
]: nothing -> string {
    if ($stacks | is-empty) {
        return "-"
    }
    let enabled = ($stacks | where enabled == true)
    if ($enabled | is-empty) {
        return "off"
    }
    if $runtime.status == "daemon_down" {
        return "on (daemon down)"
    }
    if $runtime.status != "ok" {
        return "on (no runtime)"
    }
    let total = ($enabled | length)
    let active = ($enabled | where { |s| $s.project in $running } | length)
    $"on ($active)/($total) running"
}
