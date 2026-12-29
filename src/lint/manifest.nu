# src/lint/manifest.nu
# L1 schema validation, L3 scope expressions, compose validation, L5 plan simulation, L6 packages & run-lint orchestrator

use ../types.nu [YGG_SRC_DIR]
use ../manifest.nu [load-module-manifest, eval-scope-expression, list-module-scopes, resolve-effective-plan, YGG_MANIFEST_KEYS, KNOWN_OS_VALUES]
use ../engine.nu [parse-semver, check-min-ygg]
use ../change_plan.nu [build-change-plan, preflight-change-plan]
use ../state.nu [detect-host-os, has-wildcard]
use ../pkg.nu [KNOWN_PKG_MANAGERS, probe-packages]
use ../container.nu [detect-container-runtime, run-compose, find-override-file]
use targets.nu [
    COMPANION_TOMLS,
    COMPOSE_DEFAULT_NAMES,
    is-record,
    native-rel,
    to-str-list,
    safe-path-type,
    safe-dir-exists,
    safe-file-exists,
    parse-toml-file,
    lint-finding,
    compute-lint-targets,
    compute-scope-sets
]
use links.nu [lint-sources, lint-setup]
use secrets.nu [lint-leaks]
use templates.nu [lint-templates, lint-secret-files]

const MANIFEST_COMPANIONS = ["packages.toml", "links.toml", "env.toml", "aliases.toml", "services.toml"]
# Plan problems of the linted module that lint-templates / lint-secret-files also report
const STATIC_REASONS = ["template_syntax", "undeclared_var", "reserved_var", "private_link_mode", "unknown_provider", "missing_source"]

def validate-semver-field [field: string, raw: any, check_engine: bool, skip_non_string: bool = false]: nothing -> list<record> {
    if ($raw == null) {
        return []
    }
    if (($raw | describe) != "string") {
        if $skip_non_string {
            return []
        }
        let example = (if $field == "min_ygg" { "0.3.0" } else { "0.1.0" })
        return [(lint-finding "schema" "error" $"ygg.toml \(($field)\)" $"Field '($field)' must be a SemVer string" $"Set ($field) = \"($example)\" in ygg.toml")]
    }
    let v = ($raw | str trim)
    if ($v == "") {
        return []
    }
    if $check_engine {
        let chk = (check-min-ygg $v)
        if not $chk.ok {
            return [(lint-finding "schema" "error" $"ygg.toml \(($field)\)" $chk.detail $chk.fix)]
        }
    } else if not (parse-semver $v).valid {
        return [(lint-finding "schema" "error" $"ygg.toml \(($field)\)" $"Invalid ($field) '($v)': expected SemVer \(e.g. '0.1.0' or '1.2.3-rc.1'\)" $"Use a valid SemVer string for '($field)' in ygg.toml")]
    }
    []
}

def validate-os-field [os_raw: any]: nothing -> list<record> {
    if ($os_raw == null) or ($os_raw == []) or ($os_raw == "") {
        return []
    }
    let os_list = if (($os_raw | describe) starts-with "list") { $os_raw } else { [$os_raw] }
    mut out = []
    for val in $os_list {
        let ok = (($val | describe) == "string") and (($val | str lowercase) in $KNOWN_OS_VALUES)
        if not $ok {
            $out = ($out | append (lint-finding "schema" "error" "ygg.toml os" $"Unknown OS value '($val)' in ygg.toml" $"Use supported OS values: ($KNOWN_OS_VALUES | str join ', ')"))
        }
    }
    $out
}

def validate-pkg-managers [pkg_map: any, target_prefix: string]: nothing -> list<record> {
    if $pkg_map == null {
        return []
    }
    if not (is-record $pkg_map) {
        return [(lint-finding "schema" "error" $target_prefix $"($target_prefix) must be a table mapping package managers to package lists" $"Fix ($target_prefix) structure")]
    }
    mut out = []
    for mgr in ($pkg_map | columns) {
        if $mgr not-in $KNOWN_PKG_MANAGERS {
            let tgt = ($target_prefix + " " + $mgr)
            $out = ($out | append (lint-finding "schema" "error" $tgt $"Unknown package manager '($mgr)' in ($target_prefix)" $"Use a supported package manager: ($KNOWN_PKG_MANAGERS | str join ', ')"))
        }
    }
    $out
}

def validate-scope-pkg-managers [scopes_rec: any]: nothing -> list<record> {
    if not (is-record $scopes_rec) {
        return []
    }
    mut out = []
    for s_name in ($scopes_rec | columns) {
        let s_val = ($scopes_rec | get $s_name)
        if (is-record $s_val) and ($s_val.packages? != null) {
            let prefix = ("[scope." + $s_name + ".packages]")
            $out = ($out | append (validate-pkg-managers $s_val.packages $prefix))
        }
    }
    $out
}

def validate-containers [cfg: any, target_prefix: string]: nothing -> list<record> {
    if $cfg == null {
        return []
    }
    if not (is-record $cfg) {
        return [(lint-finding "schema" "error" $target_prefix ($target_prefix + " must be a table with 'files'") ("Fix " + $target_prefix + " structure in ygg.toml"))]
    }
    let files = ($cfg.files? | default null)
    if $files == null {
        return []
    }
    let desc = ($files | describe)
    let valid = if ($desc == "string") {
        true
    } else if ($desc starts-with "list") {
        $files | all { |x| ($x | describe) == "string" }
    } else {
        false
    }
    if not $valid {
        let tgt = ($target_prefix + " files")
        return [(lint-finding "schema" "error" $tgt ($target_prefix + ".files must be a string or list of strings") ("Set files to a list of compose paths in " + $target_prefix))]
    }
    []
}

def validate-scope-containers [scopes_rec: any]: nothing -> list<record> {
    if not (is-record $scopes_rec) {
        return []
    }
    mut out = []
    for s_name in ($scopes_rec | columns) {
        let s_val = ($scopes_rec | get $s_name)
        if (is-record $s_val) and ($s_val.containers? != null) {
            let prefix = ("[scope." + $s_name + ".containers]")
            $out = ($out | append (validate-containers $s_val.containers $prefix))
        }
    }
    $out
}

# L1: Validate ygg.toml, companion TOML files, top-level keys, OS values, and package managers
export def lint-schemas [mod_dir: string]: nothing -> record<findings: list<record>, manifest: any> {
    if not (safe-dir-exists $mod_dir) {
        return {
            findings: [(lint-finding "schema" "error" "ygg.toml" $"Module directory '($mod_dir)' does not exist or is not a directory" "Provide an existing module directory")],
            manifest: null
        }
    }

    let ygg_path = ($mod_dir | path join "ygg.toml")
    if (safe-path-type $ygg_path) == null {
        return {
            findings: [(lint-finding "schema" "error" "ygg.toml" $"Missing 'ygg.toml' in '($mod_dir)'" "Create a valid ygg.toml manifest")],
            manifest: null
        }
    }

    let ygg_parse = (parse-toml-file $ygg_path "ygg.toml")
    if not $ygg_parse.ok {
        return {
            findings: [(lint-finding "schema" "error" "ygg.toml" $"Failed to parse ygg.toml: ($ygg_parse.err)" "Fix TOML syntax in ygg.toml")],
            manifest: null
        }
    }

    let raw_ygg = $ygg_parse.data
    mut findings = []

    for k in ($raw_ygg | columns) {
        if $k not-in $YGG_MANIFEST_KEYS {
            $findings = ($findings | append (lint-finding "schema" "warn" $"ygg.toml ($k)" $"Unknown top-level key '($k)' in ygg.toml" $"Remove or rename unknown key '($k)' in ygg.toml"))
        }
    }

    mut manifest_companion_failed = false
    for fname in $COMPANION_TOMLS {
        let p = ($mod_dir | path join $fname)
        if (safe-path-type $p) != null {
            let res = (parse-toml-file $p $fname)
            if not $res.ok {
                $findings = ($findings | append (lint-finding "schema" "error" $fname $"Failed to parse ($fname): ($res.err)" $"Fix TOML syntax in ($fname)"))
                if $fname in $MANIFEST_COMPANIONS {
                    $manifest_companion_failed = true
                }
            }
        }
    }

    mut manifest: any = null
    if not $manifest_companion_failed {
        let loaded = (try {
            { ok: true, data: (load-module-manifest $mod_dir), err: "" }
        } catch { |e|
            { ok: false, data: null, err: ($e.rendered? | default $e.msg) }
        })
        if $loaded.ok {
            $manifest = $loaded.data
        } else {
            $findings = ($findings | append (lint-finding "schema" "error" "ygg.toml" $loaded.err "Fix manifest validation error in ygg.toml"))
        }
    }

    if $manifest != null {
        $findings = ($findings | append (validate-os-field $manifest.os))
        $findings = ($findings | append (validate-semver-field "version" ($manifest.version? | default "") false))
        $findings = ($findings | append (validate-semver-field "min_ygg" ($manifest.min_ygg? | default "") true))
        $findings = ($findings | append (validate-pkg-managers ($manifest.packages? | default {}) "[packages]"))
        $findings = ($findings | append (validate-scope-pkg-managers ($manifest.scope? | default {})))
        $findings = ($findings | append (validate-containers ($manifest.containers? | default null) "[containers]"))
        $findings = ($findings | append (validate-scope-containers ($manifest.scope? | default {})))
    } else {
        $findings = ($findings | append (validate-os-field ($raw_ygg.os? | default null)))
        $findings = ($findings | append (validate-semver-field "version" ($raw_ygg.version? | default null) false true))
        $findings = ($findings | append (validate-semver-field "min_ygg" ($raw_ygg.min_ygg? | default null) true true))
        $findings = ($findings | append (validate-pkg-managers ($raw_ygg.packages? | default null) "[packages]"))
        $findings = ($findings | append (validate-scope-pkg-managers ($raw_ygg.scope? | default null)))
        $findings = ($findings | append (validate-containers ($raw_ygg.containers? | default null) "[containers]"))
        $findings = ($findings | append (validate-scope-containers ($raw_ygg.scope? | default null)))
    }

    { findings: $findings, manifest: $manifest }
}

# L3: Validate every declared scope expression via eval-scope-expression
export def lint-scopes [manifest: record]: nothing -> list<record> {
    mut findings = []
    for expr in (list-module-scopes $manifest) {
        if ($expr | str trim) == "" {
            $findings = ($findings | append (lint-finding "scope" "error" "[scope.]" "Empty scope expression" "Provide a non-empty scope name or boolean expression"))
            continue
        }
        let res = (try {
            eval-scope-expression $expr [] | ignore
            { ok: true, err: "" }
        } catch { |e|
            { ok: false, err: ($e.rendered? | default $e.msg) }
        })
        if not $res.ok {
            let tgt = ("[scope." + $expr + "]")
            $findings = ($findings | append (lint-finding "scope" "error" $tgt $"Invalid scope expression '($expr)': ($res.err)" "Fix boolean scope expression syntax (operators: and/&&, or/||, not/!, parentheses)"))
        }
    }
    $findings
}

def collect-compose-files [mod_dir: string, manifest: record]: nothing -> list<record<rel: string, full: string>> {
    let base_cfg = ($manifest.containers? | default null)
    let base_raw = if (is-record $base_cfg) {
        $base_cfg.files? | default null
    } else {
        null
    }
    let base_rels = if $base_raw != null {
        to-str-list $base_raw
    } else {
        $COMPOSE_DEFAULT_NAMES | where { |n| safe-file-exists ($mod_dir | path join $n) }
    }

    mut scope_rels = []
    let scopes = ($manifest.scope? | default {})
    if (is-record $scopes) {
        for s_val in ($scopes | values) {
            if (is-record $s_val) {
                let sc = ($s_val.containers? | default null)
                if (is-record $sc) and ($sc.files? != null) {
                    $scope_rels = ($scope_rels | append (to-str-list $sc.files))
                }
            }
        }
    }

    $base_rels
    | append $scope_rels
    | each { |r| $r | str replace --all "\\" "/" | str replace --regex '^\./' '' }
    | where { |r| $r != "" }
    | uniq
    | each { |rel| { rel: $rel, full: ($mod_dir | path join (native-rel $rel)) } }
    | where { |item| safe-file-exists $item.full }
}

# Validate module compose files via `<runtime> compose -f <file> config -q`
export def lint-compose [mod_dir: string, manifest: record]: nothing -> list<record> {
    let files = (collect-compose-files $mod_dir $manifest)
    if ($files | is-empty) {
        return []
    }

    with-env { YGG_HOST_OS_OVERRIDE: null } {
        let rt = (detect-container-runtime {})
        if $rt.status != "ok" {
            let rel_target = ($files | get rel | str join ", ")
            let why = if $rt.detail != "" { $"($rt.status): ($rt.detail)" } else { $rt.status }
            return [(lint-finding "compose" "info" $rel_target $"Container runtime unavailable \(($why)\); compose validation skipped" "Install or start Docker / Podman Compose v2+ to validate compose files")]
        }

        mut findings = []
        for item in $files {
            let override = (find-override-file $item.full)
            let argv = (
                [$rt.runtime, "compose", "-f", $item.full]
                | append (if $override != "" { ["-f", $override] } else { [] })
                | append ["config", "-q"]
            )
            let res = (run-compose $argv 30)
            if $res.status != "ok" {
                let err_detail = if $res.stderr != "" { $res.stderr } else { $"compose config -q failed with status '($res.status)'" }
                $findings = ($findings | append (lint-finding "compose" "error" $item.rel $err_detail $"Fix compose syntax or configuration in ($item.rel)"))
            }
        }
        $findings
    }
}

def is-git-url [src: string]: nothing -> bool {
    ($src | str starts-with "http://") or ($src | str starts-with "https://") or ($src | str starts-with "git@") or ($src | str starts-with "ssh://") or ($src | str starts-with "file://")
}

def clone-fixture-dep [
    rel_label: string,
    dep_name: string,
    git_url: string,
    ref: string,
    deps_dir: string
]: nothing -> record<ok: bool, path: string, findings: list<record>> {
    if ($dep_name == "") or ($dep_name | str contains "/") or ($dep_name | str contains "\\") or ($dep_name | str contains "..") or (has-wildcard $dep_name) {
        return {
            ok: false,
            path: "",
            findings: [(lint-finding "fixture" "error" $rel_label $"Invalid dependency name '($dep_name)' in ($rel_label)" "Use a valid module name without path separators")]
        }
    }
    if ($git_url | str starts-with "-") or ($ref | str starts-with "-") {
        return {
            ok: false,
            path: "",
            findings: [(lint-finding "fixture" "error" $rel_label $"Invalid git source or ref for '($dep_name)' in ($rel_label)" "Provide a valid git URL and ref")]
        }
    }

    let dep_dir = ($deps_dir | path join $dep_name)
    if (safe-dir-exists $dep_dir) {
        return { ok: true, path: $dep_dir, findings: [] }
    }

    let argv = (
        ["clone", "--depth", "1"]
        | append (if $ref != "" { ["--branch", $ref] } else { [] })
        | append ["--", $git_url, $dep_dir]
    )
    let clone_res = (try {
        with-env { GIT_TERMINAL_PROMPT: "0" } {
            ^git ...$argv | complete
        }
    } catch { |e|
        { exit_code: 1, stdout: "", stderr: ($e.rendered? | default $e.msg) }
    })
    if $clone_res.exit_code != 0 {
        try { rm -rf $dep_dir } catch {}
        let err_tail = ($clone_res.stderr | ansi strip | str trim)
        let msg = if $err_tail != "" {
            $"Failed to clone dependency '($dep_name)' from '($git_url)': ($err_tail)"
        } else {
            $"Failed to clone dependency '($dep_name)' from '($git_url)'"
        }
        return {
            ok: false,
            path: "",
            findings: [(lint-finding "fixture" "error" $rel_label $msg $"Check 'source' and 'ref' for '($dep_name)' in ($rel_label)")]
        }
    }
    { ok: true, path: $dep_dir, findings: [] }
}

def read-fixture-str [
    entry: record,
    field: string,
    rel_label: string
]: nothing -> record<ok: bool, val: string, findings: list<record>> {
    let raw = ($entry | get -o $field)
    if $raw == null {
        return { ok: true, val: "", findings: [] }
    }
    let desc = ($raw | describe)
    if $desc != "string" {
        return {
            ok: false,
            val: "",
            findings: [(lint-finding "fixture" "error" $rel_label ("Field '" + $field + "' in " + $rel_label + " must be a string (got " + $desc + ")") ("Set '" + $field + "' to a string in [[modules]] in " + $rel_label))]
        }
    }
    { ok: true, val: ($raw | str trim), findings: [] }
}

def load-lint-fixtures [
    mod_dir: string,
    mod_name: string,
    deps_dir: string
]: nothing -> record<has_fixtures: bool, fixtures: list<record>, findings: list<record>> {
    let hosts_dir = ($mod_dir | path join "ci" "hosts")
    if not (safe-dir-exists $hosts_dir) {
        return { has_fixtures: false, fixtures: [], findings: [] }
    }

    let files = (try { ls -a $hosts_dir } catch { [] }
        | where { |it|
            let b = ($it.name | path basename)
            ($b not-in [".", ".."]) and ($b | str ends-with ".toml")
        }
        | sort-by name)

    if ($files | is-empty) {
        return { has_fixtures: false, fixtures: [], findings: [] }
    }

    mut fixtures = []
    mut findings = []

    for f in $files {
        let fname = ($f.name | path basename)
        let rel_label = $"ci/hosts/($fname)"
        let parsed = (parse-toml-file $f.name $rel_label)
        if not $parsed.ok {
            $findings = ($findings | append (lint-finding "fixture" "error" $rel_label $"Failed to parse ($rel_label): ($parsed.err)" $"Fix TOML syntax in ($rel_label)"))
            continue
        }

        let data = $parsed.data
        let has_os = ($data.os? != null)
        let fx_os = if $has_os {
            to-str-list $data.os | each { |s| $s | str lowercase } | where { |s| $s != "" } | uniq
        } else {
            []
        }

        let fx_vars = ($data.vars? | default {})
        let raw_mods = ($data.modules? | default [])
        let mods_desc = ($raw_mods | describe)
        if not (($mods_desc starts-with "list") or ($mods_desc starts-with "table")) {
            $findings = ($findings | append (lint-finding "fixture" "error" $rel_label $"Invalid 'modules' in ($rel_label): expected array of tables [[modules]]" $"Fix [[modules]] structure in ($rel_label)"))
            continue
        }

        mut extra_mods = []
        mut self_scopes = []
        mut has_self = false
        mut fx_ok = true

        for entry in $raw_mods {
            if not (is-record $entry) {
                $findings = ($findings | append (lint-finding "fixture" "error" $rel_label $"Each [[modules]] entry in ($rel_label) must be a TOML table" $"Fix [[modules]] entry in ($rel_label)"))
                $fx_ok = false
                continue
            }

            let name_res = (read-fixture-str $entry "name" $rel_label)
            if not $name_res.ok {
                $findings = ($findings | append $name_res.findings)
                $fx_ok = false
                continue
            }
            let entry_name = $name_res.val
            if $entry_name == "" {
                $findings = ($findings | append (lint-finding "fixture" "error" $rel_label $"Module entry in ($rel_label) missing required field 'name'" $"Add 'name' to each [[modules]] entry in ($rel_label)"))
                $fx_ok = false
                continue
            }

            let scopes = (to-str-list ($entry.scopes? | default []))
            if $entry_name == $mod_name {
                $has_self = true
                $self_scopes = $scopes
                $extra_mods = ($extra_mods | append ($entry | upsert name $entry_name | upsert path $mod_dir | upsert scopes $scopes))
            } else {
                let src_res = (read-fixture-str $entry "source" $rel_label)
                if not $src_res.ok {
                    $findings = ($findings | append $src_res.findings)
                    $fx_ok = false
                    continue
                }
                let src = $src_res.val
                if $src == "" {
                    $findings = ($findings | append (lint-finding "fixture" "error" $rel_label $"Dependency '($entry_name)' in ($rel_label) is missing 'source'" $"Specify 'source' (relative path or git URL) for '($entry_name)' in ($rel_label)"))
                    $fx_ok = false
                    continue
                }

                let ref_res = (read-fixture-str $entry "ref" $rel_label)
                if not $ref_res.ok {
                    $findings = ($findings | append $ref_res.findings)
                    $fx_ok = false
                    continue
                }
                let ref = $ref_res.val
                if (is-git-url $src) {
                    let cloned = (clone-fixture-dep $rel_label $entry_name $src $ref $deps_dir)
                    if not $cloned.ok {
                        $findings = ($findings | append $cloned.findings)
                        $fx_ok = false
                        continue
                    }
                    $extra_mods = ($extra_mods | append ($entry | upsert name $entry_name | upsert path $cloned.path | upsert scopes $scopes))
                } else {
                    let rel_path = ($mod_dir | path join (native-rel $src) | path expand -n)
                    if not (safe-dir-exists $rel_path) {
                        $findings = ($findings | append (lint-finding "fixture" "error" $rel_label $"Dependency '($entry_name)' source '($src)' not found at '($rel_path)'" $"Fix relative 'source' path for '($entry_name)' in ($rel_label)"))
                        $fx_ok = false
                        continue
                    }
                    $extra_mods = ($extra_mods | append ($entry | upsert name $entry_name | upsert path $rel_path | upsert scopes $scopes))
                }
            }
        }

        if not $has_self {
            $extra_mods = ($extra_mods | append { name: $mod_name, path: $mod_dir, scopes: [] })
        }

        if $fx_ok {
            $fixtures = ($fixtures | append {
                file: $rel_label,
                has_os: $has_os,
                os: $fx_os,
                self_scopes: $self_scopes,
                extra_modules: $extra_mods,
                vars: (if (is-record $fx_vars) { $fx_vars } else { {} })
            })
        }
    }

    { has_fixtures: true, fixtures: $fixtures, findings: $findings }
}

def map-preflight-fix [reason: string]: nothing -> string {
    match $reason {
        "missing_dependency" => "Add a ci/hosts/*.toml fixture declaring this dependency, or add the module to host.toml",
        "invalid_min_ygg" => "Use a valid SemVer string for 'min_ygg' in ygg.toml",
        "incompatible_ygg_version" => "Run 'ygg self-update' or lower 'min_ygg' in ygg.toml",
        "nesting_conflict" => "Do not link both a parent directory and a path inside it; split the directory link into per-file links or glob /*",
        "ownership_conflict" => "Point the glob destination to a regular directory instead of an unmanaged symlink/junction",
        "missing_source" => "Add the missing source file/directory to the module or fix the link key",
        "invalid_mode_source" => "Point the link key to a directory or remove mode = \"dir\"",
        "shadowed_files" => "Link entries individually (glob /*) or confirm replacement with mode = \"dir\"",
        "template_syntax" => "Fix the template syntax; write '\\{{' for a literal '{{'",
        "undeclared_var" => "Declare the variable in [vars] or required_vars for every scope that renders the template",
        "missing_required_var" => "Set the variable in [vars] or [[modules]].vars of the ci/hosts/ fixture",
        "reserved_var" => "Rename the variable",
        "private_link_mode" => "Remove 'mode' or set mode = \"copy\"",
        "unknown_provider" => "Set provider = \"age\" or \"sops\"",
        "target_conflict" => "Keep only one resource per target",
        _ => "Resolve pre-flight conflict shown in detail"
    }
}

def run-single-plan-check [
    mod_name: string,
    target_os: string,
    scopes: list<string>,
    extra_mods: list<record>,
    fixture: string,
    host_vars: record,
    static_targets: list<string>,
    native: record,
    tmp_ygg: string,
    tmp_sb: string,
    tmp_mock_log: string
]: nothing -> list<record> {
    let has_fixture = ($fixture != "")
    # global [vars] of a fixture reach the plan the same way as those of host.toml
    let host_file = ($tmp_ygg | path join "host.toml")
    if ($host_vars | is-empty) {
        rm -f $host_file
    } else {
        { vars: $host_vars } | to toml | save -f $host_file
    }
    let is_cross_os = (
        ($target_os != $native.os)
        and ($target_os != $native.distro)
        and ($target_os not-in $native.auto_scopes)
    )
    let cross_note = if $is_cross_os {
        $" [план для ($target_os) построен на ($native.os); окончательная проверка — нативный прогон в CI]"
    } else {
        ""
    }
    let prev_override = ($env.YGG_HOST_OS_OVERRIDE? | default null)
    let plan_override = if $is_cross_os { $target_os } else { $prev_override }

    let res = (with-env {
        YGG_HOME: $tmp_ygg,
        YGG_SANDBOX: $tmp_sb,
        YGG_MOCK_PKG_LOG: $tmp_mock_log,
        YGG_HOST_OS_OVERRIDE: $plan_override
    } {
        try {
            let plan = (resolve-effective-plan $tmp_ygg --extra-modules $extra_mods)
            let change = (build-change-plan $tmp_ygg $plan --sandbox $tmp_sb)
            let problems = (preflight-change-plan $tmp_ygg $plan $change --sandbox $tmp_sb --quiet)
            { ok: true, collisions: ($change.resolved.collisions? | default []), problems: $problems, resource_problems: $change.problems, err: "" }
        } catch { |e|
            { ok: false, collisions: [], problems: [], resource_problems: [], err: ($e.rendered? | default $e.msg) }
        }
    })

    if not $res.ok {
        # an unknown explicit provider stops plan resolution; it is already reported statically
        let reported = ($static_targets | any { |t|
            let key = ($t | str replace $"($mod_name): " "")
            $res.err | str contains $"Secret file '($key)': unknown provider"
        })
        if $reported {
            return []
        }
        let detail = ($res.err + $cross_note)
        return [((lint-finding "plan" "error" $"($mod_name): plan" $detail "Fix manifest or scope configuration causing plan resolution failure")
            | merge { os: $target_os, scopes: $scopes, cross_os: $is_cross_os })]
    }

    mut findings = []

    for c in $res.collisions {
        let target = $"($c.winner_module): ($c.winner_key)"
        let detail = ($"Target collision for '($c.dest)': '($c.winner_module): ($c.winner_key)' overrides '($c.loser_module): ($c.loser_key)'" + $cross_note)
        $findings = ($findings | append (
            (lint-finding "plan" "error" $target $detail "Remove or exclude the conflicting link/save target in one of the modules or adjust module scopes")
            | merge { os: $target_os, scopes: $scopes, cross_os: $is_cross_os }
        ))
    }

    for p in $res.problems {
        # L1 (lint-schemas) already reports min_ygg findings once for the linted module.
        if ($p.module == $mod_name) and ($p.reason in ["invalid_min_ygg", "incompatible_ygg_version"]) {
            continue
        }
        # only problems of templates and encrypted files; link problems keep their per-plan reports
        let is_resource = ($p in $res.resource_problems)
        let target = $"($p.module): ($p.key)"
        if $is_resource and ($p.reason in $STATIC_REASONS) and ($target in $static_targets) {
            continue
        }
        # required values come from the host: only a fixture can be checked for them
        if ($p.reason == "missing_required_var") and (not $has_fixture) {
            continue
        }
        let is_unverified_dep = (not $has_fixture) and ($p.reason == "missing_dependency")
        let sev = if $is_unverified_dep { "warn" } else { "error" }
        let base_detail = if $is_unverified_dep {
            $"($p.detail) \(dependency not verified without ci/hosts/ fixture\)"
        } else {
            $p.detail
        }
        let fixture_note = if $p.reason == "missing_required_var" { $" \(fixture ($fixture)\)" } else { "" }
        let detail = ($base_detail + $fixture_note + $cross_note)
        let once = if $is_resource { $"($p.reason)|($target)|($base_detail)($fixture_note)" } else { "" }
        $findings = ($findings | append (
            (lint-finding "plan" $sev $target $detail (map-preflight-fix $p.reason))
            | merge { os: $target_os, scopes: $scopes, cross_os: $is_cross_os, once: $once }
        ))
    }

    $findings
}

# A problem of a template or encrypted file repeats for every OS and scope set: keep one, native first
def dedupe-once [findings: list<any>]: nothing -> list<any> {
    let rows = ($findings | enumerate)
    let repeated = ($rows | where { |r| ($r.item.once? | default "") != "" })
    $rows
    | where { |r| ($r.item.once? | default "") == "" }
    | append ($repeated | group-by { |r| $r.item.once } | values | each { |g|
        $g | where { |r| not $r.item.cross_os } | append $g | first
    })
    | sort-by index
    | each { |r| if "once" in ($r.item | columns) { $r.item | reject once } else { $r.item } }
}

def lint-plan [
    mod_dir: string,
    manifest: record,
    native: record,
    os_filter: list<string>,
    tmp_ygg: string,
    tmp_sb: string,
    deps_dir: string,
    tmp_mock_log: string,
    static_targets: list<string>
]: nothing -> list<record> {
    let fx_res = (load-lint-fixtures $mod_dir $manifest.name $deps_dir)
    mut findings = $fx_res.findings

    if not $fx_res.has_fixtures {
        let targets = (compute-lint-targets $manifest $os_filter)
        let scope_sets = (compute-scope-sets $manifest)
        for target_os in $targets {
            for scopes in $scope_sets {
                let extra_mods = [{ name: $manifest.name, path: $mod_dir, scopes: $scopes }]
                $findings = ($findings | append (
                    run-single-plan-check $manifest.name $target_os $scopes $extra_mods "" {} $static_targets $native $tmp_ygg $tmp_sb $tmp_mock_log
                ))
            }
        }
        return (dedupe-once $findings)
    }

    let norm_filter = ($os_filter | each { |s| $s | str lowercase } | where { |s| $s != "" })
    let default_targets = (compute-lint-targets $manifest $os_filter)

    for fx in $fx_res.fixtures {
        let fx_targets = if $fx.has_os {
            if ($norm_filter | is-empty) {
                $fx.os
            } else {
                $fx.os | where { |t| $t in $norm_filter }
            }
        } else {
            $default_targets
        }
        for target_os in $fx_targets {
            $findings = ($findings | append (
                run-single-plan-check $manifest.name $target_os $fx.self_scopes $fx.extra_modules $fx.file $fx.vars $static_targets $native $tmp_ygg $tmp_sb $tmp_mock_log
            ))
        }
    }

    dedupe-once $findings
}

def merge-pkg-map [acc: record, pkg_map: any]: nothing -> record {
    if not (is-record $pkg_map) {
        return $acc
    }
    mut out = $acc
    for mgr in ($pkg_map | columns) {
        if $mgr not-in $KNOWN_PKG_MANAGERS {
            continue
        }
        let pkgs = (to-str-list ($pkg_map | get $mgr) | where { |p| $p != "" })
        if ($pkgs | is-not-empty) {
            let cur = ($out | get -o $mgr | default [])
            $out = ($out | upsert $mgr ($cur | append $pkgs | uniq))
        }
    }
    $out
}

def collect-module-packages [manifest: record]: nothing -> record {
    mut all_pkgs = (merge-pkg-map {} ($manifest.packages? | default {}))
    let scopes = ($manifest.scope? | default {})
    if (is-record $scopes) {
        for s_val in ($scopes | values) {
            if (is-record $s_val) {
                $all_pkgs = (merge-pkg-map $all_pkgs ($s_val.packages? | default null))
            }
        }
    }
    $all_pkgs
}

def lint-packages [manifest: record, native: record]: nothing -> list<record> {
    let all_pkgs = (collect-module-packages $manifest)
    if ($all_pkgs | is-empty) {
        return []
    }
    let probed = (probe-packages $all_pkgs --host-os $native)
    mut findings = []
    for r in $probed {
        if $r.status == "ok" {
            continue
        }
        let target = $"($r.mgr): ($r.pkg)"
        if $r.status == "not_found" {
            $findings = ($findings | append (lint-finding "packages" "error" $target $r.detail $"Verify package name/ID for ($r.mgr) or remove it from manifest"))
        } else if $r.status == "info" {
            $findings = ($findings | append (lint-finding "packages" "info" $target $r.detail $"Package manager ($r.mgr) is verified natively on its target OS in CI"))
        } else {
            $findings = ($findings | append (lint-finding "packages" "warn" $target $r.detail $"Ensure ($r.mgr) is installed and reachable, or re-run in CI"))
        }
    }
    $findings
}

# Run full read-only lint pipeline (L1-L5, compose, leaks, optional L6 --packages) in isolated temp sandbox
export def run-lint [
    mod_dir: string,
    --packages,
    --os: list<string> = [],
    --src-dir: string = ""
]: nothing -> list<record> {
    let native = (detect-host-os)
    let eff_src = if ($src_dir == "") { $YGG_SRC_DIR } else { $src_dir }
    let tmp_root = (mktemp -d -t ygg-lint-XXXXXX)

    let findings = (try {
        let tmp_ygg = ($tmp_root | path join "ygg")
        let tmp_sb = ($tmp_root | path join "sandbox")
        let deps_dir = ($tmp_root | path join "deps")
        let tmp_mock_log = ($tmp_root | path join "mock.log")
        mkdir $tmp_ygg
        mkdir $tmp_sb
        mkdir $deps_dir
        "" | save -f $tmp_mock_log

        let l1 = (lint-schemas $mod_dir)
        mut out = $l1.findings
        if (safe-dir-exists $mod_dir) {
            let abs_mod_dir = ($mod_dir | path expand -n)
            $out = ($out | append (lint-leaks $abs_mod_dir))
            if $l1.manifest != null {
                let manifest = $l1.manifest
                $out = ($out | append (lint-sources $abs_mod_dir))
                $out = ($out | append (lint-scopes $manifest))
                $out = ($out | append (lint-setup $abs_mod_dir $eff_src))
                let static = (lint-templates $abs_mod_dir $manifest | append (lint-secret-files $abs_mod_dir $manifest))
                $out = ($out | append $static)
                $out = ($out | append (lint-plan $abs_mod_dir $manifest $native $os $tmp_ygg $tmp_sb $deps_dir $tmp_mock_log ($static | where severity == "error" | get -o target | default [])))
                $out = ($out | append (lint-compose $abs_mod_dir $manifest))
                if $packages {
                    $out = ($out | append (lint-packages $manifest $native))
                }
            }
        }
        $out
    } catch { |e|
        try { rm -rf $tmp_root } catch {}
        error make { msg: ($e.rendered? | default $e.msg) }
    })

    try { rm -rf $tmp_root } catch {}
    $findings
}
