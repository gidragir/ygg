# src/lint/links.nu
# L2 source validation and L4 setup.nu syntax checks for `ygg lint`

use ../types.nu [YGG_SRC_DIR, LINKS_TOML_DATA_KEYS]
use targets.nu [
    COMPOSE_DEFAULT_NAMES,
    is-record,
    native-rel,
    to-str-list,
    safe-path-type,
    safe-path-exists,
    safe-dir-exists,
    safe-file-exists,
    parse-toml-file,
    lint-finding
]

def has-wildcard-chars [s: string]: nothing -> bool {
    ($s | str contains "*") or ($s | str contains "?") or ($s | str contains "[")
}

def check-source-key [
    mod_dir: string,
    target: string,
    key: string,
    mode: string = "",
    expect_file: bool = false
]: nothing -> list<record> {
    let clean = ($key | str replace --regex '^\.[\\/]' '')
    if $clean == "" {
        return [(lint-finding "source" "error" $target $"Empty source path '($key)'" "Specify a valid relative path inside the module")]
    }

    if $clean =~ '[\\/]\*$' {
        let base_rel = ($clean | str replace --regex '[\\/]\*$' '')
        if not (has-wildcard-chars $base_rel) {
            let full = if ($base_rel == "") { $mod_dir } else { $mod_dir | path join (native-rel $base_rel) }
            if not (safe-path-exists $full) {
                return [(lint-finding "source" "error" $target $"Glob source directory '($base_rel)' not found in module" $"Create directory '($base_rel)' or fix entry '($key)'")]
            }
            if not (safe-dir-exists $full) {
                return [(lint-finding "source" "error" $target $"Glob source '($key)' requires a directory, but '($base_rel)' is not a directory" $"Use a directory for '($base_rel)' or remove /*")]
            }
            return []
        }
    }

    if (has-wildcard-chars $clean) {
        let segs = ($clean | str replace --all "\\" "/" | split row "/")
        mut prefix_segs = []
        for seg in $segs {
            if (has-wildcard-chars $seg) {
                break
            }
            $prefix_segs = ($prefix_segs | append $seg)
        }
        let base_dir = if ($prefix_segs | is-empty) {
            $mod_dir
        } else {
            $mod_dir | path join (native-rel ($prefix_segs | str join "/"))
        }
        if not (safe-dir-exists $base_dir) {
            let base_desc = if ($prefix_segs | is-empty) { "." } else { $prefix_segs | str join "/" }
            return [(lint-finding "source" "error" $target $"Wildcard base directory '($base_desc)' not found in module" $"Create directory '($base_desc)' or fix pattern '($key)'")]
        }
        return []
    }

    let full = ($mod_dir | path join (native-rel $clean))
    let ptype = (safe-path-type $full)
    if not (safe-path-exists $full) {
        let detail = if ($ptype == "symlink") {
            $"Source '($clean)' is a broken symlink in module"
        } else {
            $"Source '($clean)' not found in module"
        }
        return [(lint-finding "source" "error" $target $detail $"Add '($clean)' to module or remove entry '($key)'")]
    }
    if ($mode == "dir") and ($ptype != "dir") {
        return [(lint-finding "source" "error" $target $"mode = \"dir\" requires a directory source, but '($clean)' is ($ptype)" $"Point '($key)' to a directory or remove mode = \"dir\"")]
    }
    if $expect_file and not (safe-file-exists $full) {
        return [(lint-finding "source" "error" $target $"Compose file '($clean)' is not a regular file" $"Provide a valid compose file at '($clean)'")]
    }
    []
}

def check-link-map [
    mod_dir: string,
    file_name: string,
    section: string,
    entries: any,
    --check-mode
]: nothing -> list<record> {
    if not (is-record $entries) {
        return []
    }
    mut out = []
    for key in ($entries | columns) {
        let val = ($entries | get $key)
        let mode = if $check_mode and (is-record $val) { ($val.mode? | default "") } else { "" }
        let tgt = ($file_name + " " + $section + " " + $key)
        $out = ($out | append (check-source-key $mod_dir $tgt $key $mode))
    }
    $out
}

def check-container-files [
    mod_dir: string,
    file_name: string,
    section: string,
    cfg: any
]: nothing -> list<record> {
    if not (is-record $cfg) {
        return []
    }
    mut out = []
    for cf in (to-str-list ($cfg.files? | default null)) {
        if $cf != "" {
            let tgt = ($file_name + " " + $section + " " + $cf)
            $out = ($out | append (check-source-key $mod_dir $tgt $cf "" true))
        }
    }
    $out
}

# L2: Traverse raw ygg.toml and links.toml directly to validate all declared sources across all scopes
export def lint-sources [mod_dir: string]: nothing -> list<record> {
    if not (safe-dir-exists $mod_dir) {
        return []
    }

    mut findings = []

    let ygg_path = ($mod_dir | path join "ygg.toml")
    if (safe-file-exists $ygg_path) {
        let ygg_res = (parse-toml-file $ygg_path "ygg.toml")
        if $ygg_res.ok {
            let raw = $ygg_res.data
            $findings = ($findings | append (check-link-map $mod_dir "ygg.toml" "[links]" ($raw.links? | default null) --check-mode))
            $findings = ($findings | append (check-link-map $mod_dir "ygg.toml" "[save]" ($raw.save? | default null)))
            $findings = ($findings | append (check-container-files $mod_dir "ygg.toml" "[containers]" ($raw.containers? | default null)))

            if (is-record ($raw.scope? | default null)) {
                for expr in ($raw.scope | columns) {
                    let sv = ($raw.scope | get $expr)
                    if (is-record $sv) {
                        $findings = ($findings | append (check-link-map $mod_dir "ygg.toml" ("[scope." + $expr + ".links]") ($sv.links? | default null) --check-mode))
                        $findings = ($findings | append (check-link-map $mod_dir "ygg.toml" ("[scope." + $expr + ".save]") ($sv.save? | default null)))
                        $findings = ($findings | append (check-container-files $mod_dir "ygg.toml" ("[scope." + $expr + ".containers]") ($sv.containers? | default null)))
                    }
                }
            }
        }
    }

    let links_path = ($mod_dir | path join "links.toml")
    if (safe-file-exists $links_path) {
        let links_res = (parse-toml-file $links_path "links.toml")
        if $links_res.ok {
            let raw = $links_res.data
            $findings = ($findings | append (check-link-map $mod_dir "links.toml" "[links]" ($raw.links? | default null) --check-mode))

            let root_entries = ($raw
                | columns
                | where { |c| $c not-in (["links", "scope", "services"] | append $LINKS_TOML_DATA_KEYS) }
                | reduce -f {} { |c, acc| $acc | upsert $c ($raw | get $c) })
            $findings = ($findings | append (check-link-map $mod_dir "links.toml" "[links]" $root_entries --check-mode))

            if (is-record ($raw.scope? | default null)) {
                for expr in ($raw.scope | columns) {
                    let sv = ($raw.scope | get $expr)
                    if (is-record $sv) {
                        let s_links = if ($sv.links? != null) {
                            $sv.links
                        } else {
                            $sv | columns | where { |c| $c not-in (["services"] | append $LINKS_TOML_DATA_KEYS) } | reduce -f {} { |c, acc| $acc | upsert $c ($sv | get $c) }
                        }
                        $findings = ($findings | append (check-link-map $mod_dir "links.toml" ("[scope." + $expr + "]") $s_links --check-mode))
                    }
                }
            }
        }
    }

    for cname in $COMPOSE_DEFAULT_NAMES {
        let cp = ($mod_dir | path join $cname)
        if ((safe-path-type $cp) == "symlink") and (not (safe-path-exists $cp)) {
            $findings = ($findings | append (lint-finding "source" "error" $cname $"Compose file '($cname)' is a broken symlink" $"Fix or remove broken symlink '($cname)'"))
        }
    }

    $findings
}

# L4: Check setup.nu syntax via `nu-check --debug` with engine src include path
export def lint-setup [mod_dir: string, src_dir: string = ""]: nothing -> list<record> {
    let setup_path = ($mod_dir | path join "setup.nu")
    let ptype = (safe-path-type $setup_path)
    if $ptype == null {
        return []
    }
    if ($ptype == "symlink") and (not (safe-path-exists $setup_path)) {
        return [(lint-finding "setup" "error" "setup.nu" "setup.nu is a broken symlink" "Fix or replace broken setup.nu symlink")]
    }
    if not (safe-file-exists $setup_path) {
        return [(lint-finding "setup" "error" "setup.nu" "setup.nu exists but is not a regular file" "Replace setup.nu with a valid Nushell script")]
    }

    let eff_src = if ($src_dir == "") { $YGG_SRC_DIR } else { $src_dir }
    let abs_src = ($eff_src | path expand)
    let abs_setup = ($setup_path | path expand -n)
    let res = (with-env { YGG_HOST_OS_OVERRIDE: null, YGG_LINT_SETUP: $abs_setup } {
        ^nu -I $abs_src -c 'nu-check --debug $env.YGG_LINT_SETUP' | complete
    })
    if $res.exit_code == 0 {
        return []
    }

    let ide = (with-env { YGG_HOST_OS_OVERRIDE: null } {
        ^nu -I $abs_src --ide-check 10 $abs_setup | complete
    })
    let ide_msgs = if ($ide.exit_code == 0) and (($ide.stdout | str trim) != "") {
        let diags = ($ide.stdout
            | lines
            | each { |l| try { $l | from json } catch { null } }
            | where { |x| ($x != null) and ($x.type? == "diagnostic") })
        let errs = ($diags | where { |d| ($d.severity? | default "") == "Error" })
        let chosen = if ($errs | is-not-empty) { $errs } else { $diags }
        $chosen | each { |d| $d.message? | default "" } | where { |m| $m != "" } | uniq
    } else {
        []
    }

    let diag = if ($ide_msgs | is-not-empty) {
        $ide_msgs | str join "; "
    } else {
        let raw_err = ($res.stderr | ansi strip | str trim)
        if $raw_err != "" { $raw_err } else { "Syntax or parse check failed in setup.nu" }
    }
    [(lint-finding "setup" "error" "setup.nu" $diag "Fix syntax error in setup.nu")]
}
