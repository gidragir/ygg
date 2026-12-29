# src/manifest.nu
# Yggdrasil configuration manager — Manifest parser, OS guard & scope resolution

use state.nu [detect-host-os, expand-target-path]
use types.nu [SetupSpec, SecretsConfig, LINKS_TOML_DATA_KEYS]
use container.nu [discover-stacks]

# Load host configuration from $YGG_HOME/host.toml (defaults to { modules: [] })
export def load-host-config [ygg_home: string]: nothing -> record {
    let host_file = ($ygg_home | path join "host.toml")
    let default_cfg = { modules: [] }

    if not ($host_file | path exists) {
        return $default_cfg
    }

    try {
        let loaded = (open $host_file)
        let mods = ($loaded.modules? | default [])
        $loaded | merge { modules: $mods }
    } catch { |e|
        error make { msg: $"Cannot parse ($host_file): ($e.msg). Refusing to continue." }
    }
}

# Save host configuration atomically to $YGG_HOME/host.toml
export def save-host-config [ygg_home: string, cfg: record]: nothing -> nothing {
    if not ($ygg_home | path exists) {
        mkdir $ygg_home
    }
    let host_file = ($ygg_home | path join "host.toml")
    let rand_id = (random chars --length 8)
    let tmp_file = ($ygg_home | path join $"host.toml.tmp.($rand_id)")

    $cfg | to toml | save -f $tmp_file
    mv -f $tmp_file $host_file
}

# Check if module supports the current host OS
export def validate-module-os [manifest: record, host_os: record]: nothing -> bool {
    let host_tokens = ([$host_os.os, $host_os.distro]
        | append ($host_os.auto_scopes? | default [])
        | uniq
        | each { |s| $s | str lowercase })

    let mod_os_raw = ($manifest.os? | default [])
    let mod_os = if (($mod_os_raw | describe) starts-with "list") {
        $mod_os_raw
    } else if ($mod_os_raw != "") and ($mod_os_raw != null) {
        [$mod_os_raw]
    } else {
        []
    }

    $mod_os | any { |req| ($req | str lowercase) in $host_tokens }
}

# Merge service trees deeply (RFC-037)
export def merge-services-deep [base: any, overlay: any]: any -> any {
    if $base == null or ($base | is-empty) {
        return (if $overlay == null { {} } else { $overlay })
    }
    if $overlay == null or ($overlay | is-empty) {
        return $base
    }
    let base_is_record = (($base | describe) starts-with "record")
    let over_is_record = (($overlay | describe) starts-with "record")
    if $base_is_record and $over_is_record {
        mut res = $base
        for col in ($overlay | columns) {
            let ov = ($overlay | get $col)
            if ($col in ($res | columns)) {
                let bv = ($res | get $col)
                $res = ($res | upsert $col (merge-services-deep $bv $ov))
            } else {
                $res = ($res | upsert $col $ov)
            }
        }
        $res
    } else if (($base | describe) starts-with "list") or (($overlay | describe) starts-with "list") {
        let bl = if (($base | describe) starts-with "list") { $base } else if ($base == null or $base == "") { [] } else { [$base] }
        let ol = if (($overlay | describe) starts-with "list") { $overlay } else if ($overlay == null or $overlay == "") { [] } else { [$overlay] }
        $bl | append $ol | uniq
    } else {
        $overlay
    }
}

# Top-level keys recognized in ygg.toml
export const YGG_MANIFEST_KEYS = ["name", "version", "min_ygg", "os", "depends_on", "description", "config", "packages", "links", "save", "services", "env", "aliases", "path", "scope", "doctor", "containers", "setup", "vars", "required_vars", "templates", "secret_files"]

# Supported OS and distribution tokens for ygg.toml `os` field
export const KNOWN_OS_VALUES = ["linux", "windows", "macos", "darwin", "unix", "arch", "cachyos", "ubuntu", "debian", "pop", "mint", "fedora", "rhel", "centos", "opensuse", "sles", "opensuse-tumbleweed", "opensuse-leap"]

# Distribution auto-scopes emitted by detect-host-os
export const DISTRO_AUTO_SCOPES = ["arch", "cachyos", "ubuntu", "debian", "pop", "mint", "fedora", "rhel", "centos", "opensuse", "sles", "opensuse-tumbleweed", "opensuse-leap"]

# Read an optional string field from a manifest table, rejecting non-string values.
def read-optional-str [raw: record, key: string, mod_dir: string]: nothing -> string {
    let val = ($raw | get -o $key | default "")
    if ($val | describe) != "string" {
        error make { msg: $"Module manifest in '($mod_dir)': field '($key)' must be a string" }
    }
    $val | str trim
}

# Type errors of vars / required_vars / templates / secret_files in one manifest table.
# `where` is "<file>" or "<file> [scope.<name>]"; links.toml errors hint at the same-named link case.
def check-data-sections [mod_name: string, where: string, tbl: any]: nothing -> nothing {
    if not (($tbl | describe) starts-with "record") {
        return
    }
    let in_links = ($where | str starts-with "links.toml")
    let in_scope = ($where | str contains "[scope.")
    let prefix = $"Module '($mod_name)': ($where)"
    let hint = { |base: string| if $in_links { $"($base); a same-named link goes under [links]" } else { $base } }

    for key in ["vars", "templates", "secret_files"] {
        if $key not-in ($tbl | columns) {
            continue
        }
        let section = ($tbl | get $key)
        if not (($section | describe) starts-with "record") {
            error make { msg: $"($prefix) key '($key)' must be a table (do $hint $'declare it as [($key)]')" }
        }
        if $key == "vars" {
            continue
        }
        # `templates = { target = ... }` is a link table form, not a section
        if $in_links and ("target" in ($section | columns)) {
            error make { msg: $"($prefix) key '($key)' looks like a link table (do $hint $'each entry of [($key)] is a source file')" }
        }
        for entry in ($section | columns) {
            let value = ($section | get $entry)
            if not (($value | describe) starts-with "record") {
                continue
            }
            if ("private" in ($value | columns)) and (($value.private | describe) != "bool") {
                error make { msg: $"($prefix) [($key)] '($entry)': 'private' must be true or false \(remove the quotes\)" }
            }
            if ("on_change" in ($value | columns)) and (($value.on_change | describe) != "string") {
                error make { msg: $"($prefix) [($key)] '($entry)': 'on_change' must be a string \(a single command line\)" }
            }
        }
    }

    if "required_vars" not-in ($tbl | columns) {
        return
    }
    if $in_scope {
        error make { msg: $"($prefix) key 'required_vars' is not supported in scopes (do $hint 'declare it at the top level')" }
    }
    let names = $tbl.required_vars
    let is_name_list = ((($names | describe) starts-with "list") and ($names | all { |n|
        (($n | describe) == "string") and ($n =~ '^[A-Za-z_][A-Za-z0-9_-]*(\.[A-Za-z_][A-Za-z0-9_-]*)*$')
    }))
    if not $is_name_list {
        error make { msg: $"($prefix) key 'required_vars' must be a list of variable names (do $hint 'for example ["email"]')" }
    }
}

# Check a manifest file table and each of its [scope.<name>] tables
def check-manifest-types [mod_name: string, file: string, tbl: record]: nothing -> nothing {
    check-data-sections $mod_name $file $tbl
    let scopes = ($tbl.scope? | default {})
    if (($scopes | describe) starts-with "record") {
        for s_name in ($scopes | columns) {
            check-data-sections $mod_name $"($file) [scope.($s_name)]" ($scopes | get $s_name)
        }
    }
}

# Apply a [setup] table on top of the current spec: dry_run_safe is overridden, watch is appended.
# watch stays null while no table declares it.
def merge-setup [base: record, overlay: any]: nothing -> SetupSpec {
    let watch = $overlay.watch?
    {
        dry_run_safe: ($overlay.dry_run_safe? | default $base.dry_run_safe),
        watch: (if $watch == null { $base.watch } else { $base.watch | default [] | append (to-string-list $watch) | uniq })
    }
}

# Load module manifest ygg.toml and merge optional packages.toml, links.toml, env.toml, aliases.toml
export def load-module-manifest [mod_dir: string]: nothing -> record {
    let ygg_path = ($mod_dir | path join "ygg.toml")
    if not ($ygg_path | path exists) {
        error make { msg: $"Module manifest 'ygg.toml' not found in '($mod_dir)'" }
    }

    let raw = (open $ygg_path)

    # Validate name
    let mod_name = ($raw.name? | default "")
    if ($mod_name == "") {
        error make { msg: $"Module manifest in '($mod_dir)' missing required field 'name'" }
    }

    check-manifest-types $mod_name "ygg.toml" $raw

    let mod_version = (read-optional-str $raw "version" $mod_dir)
    let mod_min_ygg = (read-optional-str $raw "min_ygg" $mod_dir)

    # Validate os
    let mod_os_raw = ($raw.os? | default null)
    if ($mod_os_raw == null) or ($mod_os_raw == []) or ($mod_os_raw == "") {
        error make { msg: $"Module manifest in '($mod_dir)' missing required field 'os'" }
    }
    let norm_os = if (($mod_os_raw | describe) starts-with "list") {
        $mod_os_raw
    } else {
        [$mod_os_raw]
    }

    mut raw_path = ($raw.path? | default [])
    if not (($raw_path | describe) starts-with "list") {
        $raw_path = [$raw_path]
    }

    mut raw_depends = ($raw.depends_on? | default [])
    if not (($raw_depends | describe) starts-with "list") {
        $raw_depends = (if ($raw_depends == "") { [] } else { [$raw_depends] })
    }

    mut manifest = {
        name: $mod_name,
        version: $mod_version,
        min_ygg: $mod_min_ygg,
        os: $norm_os,
        depends_on: $raw_depends,
        description: ($raw.description? | default ""),
        config: ($raw.config? | default {}),
        packages: ($raw.packages? | default {}),
        links: ($raw.links? | default {}),
        save: ($raw.save? | default {}),
        services: ($raw.services? | default {}),
        env: ($raw.env? | default {}),
        aliases: ($raw.aliases? | default {}),
        path: $raw_path,
        scope: ($raw.scope? | default {}),
        doctor: ($raw.doctor? | default {}),
        containers: ($raw.containers? | default {}),
        setup: (merge-setup { dry_run_safe: false, watch: null } $raw.setup?),
        vars: ($raw.vars? | default {}),
        required_vars: ($raw.required_vars? | default []),
        templates: ($raw.templates? | default {}),
        secret_files: ($raw.secret_files? | default {})
    }

    if ($manifest.env.path? != null) {
        let ep = if (($manifest.env.path | describe) starts-with "list") { $manifest.env.path } else { [$manifest.env.path] }
        $manifest.path = ($manifest.path | append $ep | uniq)
        $manifest.env = ($manifest.env | reject path)
    }

    for s_name in ($manifest.scope | columns) {
        let s_val = ($manifest.scope | get $s_name)
        mut s_scope = $s_val
        mut s_path = ($s_val.path? | default [])
        if not (($s_path | describe) starts-with "list") {
            $s_path = [$s_path]
        }
        if ($s_val.env?.path? != null) {
            let p = if (($s_val.env.path | describe) starts-with "list") { $s_val.env.path } else { [$s_val.env.path] }
            $s_path = ($s_path | append $p | uniq)
            let clean_env = ($s_val.env | reject path)
            $s_scope = ($s_scope | upsert env $clean_env)
        }
        if not ($s_path | is-empty) {
            $s_scope = ($s_scope | upsert path $s_path)
        }
        $manifest.scope = ($manifest.scope | upsert $s_name $s_scope)
    }

    # 1. packages.toml
    let pkg_file = ($mod_dir | path join "packages.toml")
    if ($pkg_file | path exists) {
        let ext = (open $pkg_file)
        if ($ext.packages? != null) {
            for mgr in ($ext.packages | columns) {
                let cur = ($manifest.packages | get -o $mgr | default [])
                let added = ($ext.packages | get $mgr)
                $manifest.packages = ($manifest.packages | upsert $mgr ($cur | append $added | uniq))
            }
        }
        for col in ($ext | columns | where { |c| $c != "packages" and $c != "scope" }) {
            let val = ($ext | get $col)
            if (($val | describe) starts-with "list") {
                let cur = ($manifest.packages | get -o $col | default [])
                $manifest.packages = ($manifest.packages | upsert $col ($cur | append $val | uniq))
            }
        }
        if ($ext.scope? != null) {
            for s_name in ($ext.scope | columns) {
                let s_val = ($ext.scope | get $s_name)
                let s_pkgs = if ($s_val.packages? != null) { $s_val.packages } else { $s_val }
                let cur_scope = ($manifest.scope | get -o $s_name | default {})
                let cur_scope_pkgs = ($cur_scope.packages? | default {})
                mut updated_pkgs = $cur_scope_pkgs
                for mgr in ($s_pkgs | columns) {
                    let cur_mgr = ($updated_pkgs | get -o $mgr | default [])
                    let added = ($s_pkgs | get $mgr)
                    $updated_pkgs = ($updated_pkgs | upsert $mgr ($cur_mgr | append $added | uniq))
                }
                let updated_scope = ($cur_scope | upsert packages $updated_pkgs)
                $manifest.scope = ($manifest.scope | upsert $s_name $updated_scope)
            }
        }
    }

    # 2. links.toml
    let links_file = ($mod_dir | path join "links.toml")
    if ($links_file | path exists) {
        let ext = (open $links_file)
        check-manifest-types $mod_name "links.toml" $ext
        if ($ext.services? != null) {
            $manifest.services = (merge-services-deep $manifest.services $ext.services)
        }
        if ($ext.links? != null) {
            $manifest.links = ($manifest.links | merge $ext.links)
        }
        $manifest.vars = ($manifest.vars | merge deep --strategy=overwrite ($ext.vars? | default {}))
        $manifest.required_vars = ($manifest.required_vars | append ($ext.required_vars? | default []) | uniq)
        $manifest.templates = ($manifest.templates | merge ($ext.templates? | default {}))
        $manifest.secret_files = ($manifest.secret_files | merge ($ext.secret_files? | default {}))
        for col in ($ext | columns | where { |c| $c not-in (["links", "scope", "services"] | append $LINKS_TOML_DATA_KEYS) }) {
            $manifest.links = ($manifest.links | upsert $col ($ext | get $col))
        }
        if ($ext.scope? != null) {
            for s_name in ($ext.scope | columns) {
                let s_val = ($ext.scope | get $s_name)
                let s_links = if ($s_val.links? != null) { $s_val.links } else {
                    $LINKS_TOML_DATA_KEYS | reduce -f $s_val { |k, acc| if $k in ($acc | columns) { $acc | reject $k } else { $acc } }
                }
                let cur_scope = ($manifest.scope | get -o $s_name | default {})
                let cur_scope_links = ($cur_scope.links? | default {})
                mut updated_scope = ($cur_scope | upsert links ($cur_scope_links | merge $s_links))
                if ($s_val.vars? != null) {
                    $updated_scope = ($updated_scope | upsert vars ($cur_scope.vars? | default {} | merge deep --strategy=overwrite $s_val.vars))
                }
                for section in ["templates", "secret_files"] {
                    let added = ($s_val | get -o $section)
                    if $added != null {
                        $updated_scope = ($updated_scope | upsert $section ($cur_scope | get -o $section | default {} | merge $added))
                    }
                }
                if ($s_val.services? != null) {
                    let cur_scope_services = ($updated_scope.services? | default {})
                    $updated_scope = ($updated_scope | upsert services (merge-services-deep $cur_scope_services $s_val.services))
                }
                $manifest.scope = ($manifest.scope | upsert $s_name $updated_scope)
            }
        }
    }

    # 3. env.toml
    let env_file = ($mod_dir | path join "env.toml")
    if ($env_file | path exists) {
        let ext = (open $env_file)
        if ($ext.path? != null) {
            let p = if (($ext.path | describe) starts-with "list") { $ext.path } else { [$ext.path] }
            let cur_path = ($manifest.path? | default [])
            $manifest.path = ($cur_path | append $p | uniq)
        }
        if ($ext.env? != null) {
            mut env_map = $ext.env
            if ($env_map.path? != null) {
                let p = if (($env_map.path | describe) starts-with "list") { $env_map.path } else { [$env_map.path] }
                let cur_path = ($manifest.path? | default [])
                $manifest.path = ($cur_path | append $p | uniq)
                $env_map = ($env_map | reject path)
            }
            $manifest.env = ($manifest.env | merge $env_map)
        }
        for col in ($ext | columns | where { |c| $c != "env" and $c != "scope" and $c != "path" }) {
            $manifest.env = ($manifest.env | upsert $col ($ext | get $col))
        }
        if ($ext.scope? != null) {
            for s_name in ($ext.scope | columns) {
                let s_val = ($ext.scope | get $s_name)
                mut s_env = if ($s_val.env? != null) { $s_val.env } else { $s_val }
                let cur_scope = ($manifest.scope | get -o $s_name | default {})
                let cur_scope_env = ($cur_scope.env? | default {})
                let cur_scope_path = ($cur_scope.path? | default [])

                mut new_scope_path = $cur_scope_path
                if ($s_val.path? != null) {
                    let p = if (($s_val.path | describe) starts-with "list") { $s_val.path } else { [$s_val.path] }
                    $new_scope_path = ($new_scope_path | append $p | uniq)
                }
                if ($s_env.path? != null) {
                    let p = if (($s_env.path | describe) starts-with "list") { $s_env.path } else { [$s_env.path] }
                    $new_scope_path = ($new_scope_path | append $p | uniq)
                    $s_env = ($s_env | reject path)
                }

                mut updated_scope = ($cur_scope | upsert env ($cur_scope_env | merge $s_env))
                if not ($new_scope_path | is-empty) {
                    $updated_scope = ($updated_scope | upsert path $new_scope_path)
                }
                $manifest.scope = ($manifest.scope | upsert $s_name $updated_scope)
            }
        }
    }

    # 4. aliases.toml
    let aliases_file = ($mod_dir | path join "aliases.toml")
    if ($aliases_file | path exists) {
        let ext = (open $aliases_file)
        if ($ext.aliases? != null) {
            $manifest.aliases = ($manifest.aliases | merge $ext.aliases)
        }
        for col in ($ext | columns | where { |c| $c != "aliases" and $c != "scope" }) {
            $manifest.aliases = ($manifest.aliases | upsert $col ($ext | get $col))
        }
        if ($ext.scope? != null) {
            for s_name in ($ext.scope | columns) {
                let s_val = ($ext.scope | get $s_name)
                let s_aliases = if ($s_val.aliases? != null) { $s_val.aliases } else { $s_val }
                let cur_scope = ($manifest.scope | get -o $s_name | default {})
                let cur_scope_aliases = ($cur_scope.aliases? | default {})
                let updated_scope = ($cur_scope | upsert aliases ($cur_scope_aliases | merge $s_aliases))
                $manifest.scope = ($manifest.scope | upsert $s_name $updated_scope)
            }
        }
    }

    # 5. services.toml
    let services_file = ($mod_dir | path join "services.toml")
    if ($services_file | path exists) {
        let ext = (open $services_file)
        if ($ext.services? != null) {
            $manifest.services = (merge-services-deep $manifest.services $ext.services)
        }
        for col in ($ext | columns | where { |c| $c != "services" and $c != "scope" }) {
            let cur = ($manifest.services | get -o $col | default {})
            $manifest.services = ($manifest.services | upsert $col (merge-services-deep $cur ($ext | get $col)))
        }
        if ($ext.scope? != null) {
            for s_name in ($ext.scope | columns) {
                let s_val = ($ext.scope | get $s_name)
                let s_svc = if ($s_val.services? != null) { $s_val.services } else { $s_val }
                let cur_scope = ($manifest.scope | get -o $s_name | default {})
                let cur_scope_services = ($cur_scope.services? | default {})
                let updated_scope = ($cur_scope | upsert services (merge-services-deep $cur_scope_services $s_svc))
                $manifest.scope = ($manifest.scope | upsert $s_name $updated_scope)
            }
        }
    }

    $manifest
}

# List all declared scope names/expressions in a loaded manifest without activation
export def list-module-scopes [manifest: record]: nothing -> list<string> {
    let scope_rec = ($manifest.scope? | default {})
    if not (($scope_rec | describe) starts-with "record") {
        return []
    }
    $scope_rec | columns | uniq
}

# Extract normalized scope identifiers from a boolean scope expression
export def extract-scope-tokens [expr: string]: nothing -> list<string> {
    let raw = ($expr | str trim)
    if $raw == "" {
        return []
    }
    $raw
    | str replace --all "(" " ( "
    | str replace --all ")" " ) "
    | str replace --all "!" " not "
    | str replace --all "&&" " and "
    | str replace --all "||" " or "
    | split row -r '\s+'
    | each { |t| $t | str lowercase | str replace --all '"' '' | str replace --all "'" "" }
    | where { |t| $t not-in ["and", "or", "not", "(", ")", ""] }
    | uniq
}

# Normalize a scalar-or-list value to list<string> (RFC-003)
def to-string-list [value: any]: nothing -> list<string> {
    if (($value | describe) starts-with "list") { $value } else { [$value] }
}

# Normalize a link value (string | list | table { target, on_change, mode }) (RFC-003, RFC-015, RFC-021)
def normalize-link-value [key: string, value: any]: nothing -> record<targets: list<string>, on_change: string, mode: string> {
    if not (($value | describe) starts-with "record") {
        return { targets: (to-string-list $value), on_change: "", mode: "" }
    }
    if ($value.target? == null) {
        error make { msg: $"Link '($key)': table form requires 'target'" }
    }
    let mode = ($value.mode? | default "")
    if $mode not-in ["", "dir"] {
        error make { msg: $"Link '($key)': unknown mode '($mode)' \(expected 'dir'\)" }
    }
    if ($mode != "") and ($key | str ends-with "/*") {
        error make { msg: $"Link '($key)': mode cannot be combined with /*" }
    }
    { targets: (to-string-list $value.target), on_change: ($value.on_change? | default ""), mode: $mode }
}

# Normalize a [templates] / [secret_files] value: target string | list, or a table with 'target'
def normalize-file-value [kind: string, key: string, value: any]: nothing -> record<targets: list<string>, on_change: string, opts: record> {
    if not (($value | describe) starts-with "record") {
        return { targets: (to-string-list $value), on_change: "", opts: {} }
    }
    if ($value.target? == null) {
        error make { msg: $"($kind) '($key)': table form requires 'target'" }
    }
    { targets: (to-string-list $value.target), on_change: ($value.on_change? | default ""), opts: $value }
}

# Provider of an encrypted source: explicit, else derived from the file name ("" = unknown)
def secret-provider [key: string, explicit: string]: nothing -> string {
    if $explicit not-in ["", "age", "sops"] {
        error make { msg: $"Secret file '($key)': unknown provider '($explicit)' \(expected 'age' or 'sops'\)" }
    }
    if $explicit != "" {
        return $explicit
    }
    let name = ($key | path basename)
    if ($name | str ends-with ".age") {
        "age"
    } else if ($name | str contains ".sops.") {
        "sops"
    } else {
        ""
    }
}

# [ygg.secrets] key locations; environment variables win, paths are expanded
def resolve-secrets-config [host_cfg: record]: nothing -> SecretsConfig {
    let cfg = ($host_cfg.ygg?.secrets? | default {})
    let pick = { |env_value: string, key: string|
        let raw = if $env_value != "" { $env_value } else { $cfg | get -o $key | default "" }
        if $raw == "" { "" } else { expand-target-path $raw }
    }
    {
        age_identity: (do $pick ($env.YGG_AGE_IDENTITY? | default "") "age_identity"),
        sops_age_key_file: (do $pick ($env.SOPS_AGE_KEY_FILE? | default "") "sops_age_key_file")
    }
}

# Replace base entries whose key is redefined in a scope; scoped entries take the scope origin_rank (RFC-010)
def merge-link-entries [base: table, scoped: table]: nothing -> table {
    if ($scoped | is-empty) {
        return $base
    }
    let scoped_keys = ($scoped | get key)
    $base | where { |b| $b.key not-in $scoped_keys } | append $scoped
}

# Convert a links/save record of a manifest into a candidate table with origin_rank
def entries-with-rank [section: any, origin_rank: int]: nothing -> table {
    if ($section == null) or (($section | describe) !~ '^record') {
        return []
    }
    $section | transpose key value | each { |e| { key: $e.key, value: $e.value, origin_rank: $origin_rank } }
}

# Names (in original order) of pending nodes that lie on a dependency cycle (RFC-054)
def find-cycle-members [pending: list<record>]: nothing -> list<string> {
    $pending | where { |node|
        mut frontier = $node.deps
        mut seen = []
        mut found = false
        while ($frontier | is-not-empty) and (not $found) {
            let cur = ($frontier | first)
            $frontier = ($frontier | skip 1)
            if $cur == $node.name {
                $found = true
            } else if $cur not-in $seen {
                $seen = ($seen | append $cur)
                let nxt = ($pending | where { |p| $p.name == $cur } | get -o 0.deps | default [])
                $frontier = ($frontier | append $nxt)
            }
        }
        $found
    } | get name
}

# Topologically sort modules by their declared dependencies using Kahn's algorithm (RFC-031);
# stable: each step takes the ready module with the lowest host.toml index (RFC-054)
export def sort-modules-dag [modules: list<record>]: nothing -> list<record> {
    if ($modules | length) <= 1 {
        return $modules
    }

    let all_names = ($modules | each { |m| $m.name })

    mut pending = ($modules | each { |m|
        let raw_deps = ($m | get -o depends_on | default [])
        let norm_deps = if (($raw_deps | describe) starts-with "list") {
            $raw_deps
        } else if ($raw_deps == "") {
            []
        } else {
            [$raw_deps]
        }
        let internal_deps = ($norm_deps | where { |d| $d in $all_names } | uniq)
        {
            name: $m.name,
            item: $m,
            deps: $internal_deps
        }
    })

    mut sorted = []

    while ($pending | is-not-empty) {
        # RFC-054: pick the single ready node with the lowest original index
        let idx = ($pending | enumerate | where { |e| ($e.item.deps | is-empty) } | get -o 0.index)
        if $idx == null {
            let cycle_mods = (find-cycle-members $pending | str join ", ")
            error make { msg: $"Cyclic module dependency detected among: ($cycle_mods)" }
        }

        let picked = ($pending | get $idx)
        $sorted = ($sorted | append $picked.item)
        $pending = ($pending | enumerate | where { |e| $e.index != $idx } | each { |e|
            $e.item | upsert deps ($e.item.deps | where { |d| $d != $picked.name })
        })
    }

    $sorted
}

# Evaluate a boolean scope expression against active scopes (RFC-033)
# Supports: scope identifiers, and / &&, or / ||, not / !, parentheses (...)
export def eval-scope-expression [expr: string, active_scopes: list<string>]: nothing -> bool {
    let raw = ($expr | str trim)
    if ($raw == "") {
        return false
    }

    let norm_scopes = ($active_scopes | each { |s| $s | str lowercase })
    let tokens = ($raw
        | str replace --all "(" " ( "
        | str replace --all ")" " ) "
        | str replace --all "!" " not "
        | str replace --all "&&" " and "
        | str replace --all "||" " or "
        | split row -r '\s+'
        | where { |t| $t != "" }
    )

    if ($tokens | is-empty) {
        return false
    }

    mut output = []
    mut op_stack = []

    for tok in $tokens {
        let t = ($tok | str lowercase)
        if $t == "(" {
            $op_stack = ($op_stack | append "(")
        } else if $t == ")" {
            while (($op_stack | length) > 0) and (($op_stack | last) != "(") {
                let op = ($op_stack | last)
                $op_stack = ($op_stack | drop 1)
                $output = ($output | append $op)
            }
            if (($op_stack | length) > 0) and (($op_stack | last) == "(") {
                $op_stack = ($op_stack | drop 1)
            } else {
                error make { msg: $"Mismatched parentheses in expression: ($expr)" }
            }
        } else if $t == "not" {
            $op_stack = ($op_stack | append "not")
        } else if $t == "and" {
            while (($op_stack | length) > 0) and (($op_stack | last) != "(") and ((($op_stack | last) == "not") or (($op_stack | last) == "and")) {
                let op = ($op_stack | last)
                $op_stack = ($op_stack | drop 1)
                $output = ($output | append $op)
            }
            $op_stack = ($op_stack | append "and")
        } else if $t == "or" {
            while (($op_stack | length) > 0) and (($op_stack | last) != "(") and ((($op_stack | last) == "not") or (($op_stack | last) == "and") or (($op_stack | last) == "or")) {
                let op = ($op_stack | last)
                $op_stack = ($op_stack | drop 1)
                $output = ($output | append $op)
            }
            $op_stack = ($op_stack | append "or")
        } else {
            let clean_ident = ($t | str replace --all '"' '' | str replace --all "'" "")
            $output = ($output | append { ident: $clean_ident })
        }
    }

    while (($op_stack | length) > 0) {
        let op = ($op_stack | last)
        $op_stack = ($op_stack | drop 1)
        if $op == "(" {
            error make { msg: $"Mismatched parentheses in expression: ($expr)" }
        }
        $output = ($output | append $op)
    }

    mut eval_stack = []
    for item in $output {
        if (($item | describe) starts-with "record") {
            let id = $item.ident
            let val = ($id in $norm_scopes)
            $eval_stack = ($eval_stack | append $val)
        } else if $item == "not" {
            if ($eval_stack | is-empty) {
                error make { msg: $"Invalid expression syntax near not: ($expr)" }
            }
            let a = ($eval_stack | last)
            $eval_stack = ($eval_stack | drop 1 | append (not $a))
        } else if $item == "and" {
            if (($eval_stack | length) < 2) {
                error make { msg: $"Invalid expression syntax near and: ($expr)" }
            }
            let b = ($eval_stack | last)
            let a = ($eval_stack | get (($eval_stack | length) - 2))
            $eval_stack = ($eval_stack | drop 2 | append ($a and $b))
        } else if $item == "or" {
            if (($eval_stack | length) < 2) {
                error make { msg: $"Invalid expression syntax near or: ($expr)" }
            }
            let b = ($eval_stack | last)
            let a = ($eval_stack | get (($eval_stack | length) - 2))
            $eval_stack = ($eval_stack | drop 2 | append ($a or $b))
        }
    }

    if ($eval_stack | length) != 1 {
        error make { msg: $"Invalid boolean expression: ($expr)" }
    }
    $eval_stack | first
}

# ygg.toml keys are portable module-relative paths: "/" and "\\" become the native separator
# (as expand-target-path does for destinations), so src_path never mixes separators
def native-rel [rel: string]: nothing -> string {
    $rel | str replace --all "/" (char path_sep) | str replace --all "\\" (char path_sep)
}

# Collect container stack file paths declared under active [scope.<expr>.containers].files (RFC-059)
export def collect-scope-container-files [manifest: record, active_scopes: list<string>]: nothing -> list<string> {
    mut files = []
    let manifest_scopes = ($manifest.scope? | default {})
    let scope_keys = if (($manifest_scopes | describe) starts-with "record") {
        $manifest_scopes | columns
    } else {
        []
    }
    for scope_key in $scope_keys {
        if (eval-scope-expression $scope_key $active_scopes) {
            let scope_data = ($manifest_scopes | get -o $scope_key)
            if ($scope_data != null) and ($scope_data.containers?.files? != null) {
                let cf = if (($scope_data.containers.files | describe) starts-with "list") {
                    $scope_data.containers.files
                } else {
                    [$scope_data.containers.files]
                }
                $files = ($files | append $cf | uniq)
            }
        }
    }
    $files
}

# Resolve effective plan across active modules and scopes
# --extra-modules: virtual { name, path, scopes } entries (RFC-012, `ygg add` preview / pre-flight);
# an entry replaces the host.toml module of the same name and goes last, as a real `add` would.
export def resolve-effective-plan [
    ygg_home: string,
    --modules-filter: list<string> = [],
    --extra-modules: list<record> = []
]: nothing -> record {
    let host_cfg = (load-host-config $ygg_home)
    let host_os = (detect-host-os)

    let extra_names = ($extra_modules | each { |m| $m.name })
    let all_modules = ($host_cfg.modules? | default [] | where { |m| $m.name not-in $extra_names } | append $extra_modules)
    let active_modules = if ($modules_filter | is-empty) {
        $all_modules
    } else {
        $all_modules | where { |m| $m.name in $modules_filter }
    }

    let prepared_modules = ($active_modules | each { |mod_entry|
        let mod_name = $mod_entry.name
        let mod_dir = if ($mod_entry.path? != null) and ($mod_entry.path != "") {
            if not ($mod_entry.path | path exists) {
                error make { msg: $"Custom path for module '($mod_name)' not found at '($mod_entry.path)'" }
            }
            $mod_entry.path
        } else {
            let default_dir = ($ygg_home | path join "modules" $mod_name)
            if not ($default_dir | path exists) {
                error make { msg: $"Module directory for '($mod_name)' not found at '($default_dir)'" }
            }
            $default_dir
        }

        let manifest = (load-module-manifest $mod_dir)
        let entry_deps = if ($mod_entry.depends_on? | default null) == null {
            []
        } else if (($mod_entry.depends_on | describe) starts-with "list") {
            $mod_entry.depends_on
        } else {
            [$mod_entry.depends_on]
        }
        let manifest_deps = ($manifest.depends_on? | default [])
        let all_deps = ($manifest_deps | append $entry_deps | uniq)
        {
            name: $mod_name,
            depends_on: $all_deps,
            mod_entry: $mod_entry,
            mod_dir: $mod_dir,
            manifest: $manifest
        }
    })

    let sorted_modules = (sort-modules-dag $prepared_modules)

    mut plan_modules = []
    mut plan_links = []
    mut plan_save = []
    mut plan_packages = {}
    mut plan_services = {}
    mut plan_env = {}
    mut plan_aliases = {}
    mut plan_path = []
    mut plan_containers = []
    mut plan_templates = []
    mut plan_secret_files = []
    mut key_order = 0
    mut mod_rank = -1

    for item in $sorted_modules {
        $mod_rank = $mod_rank + 1
        let { mod_entry: $mod_entry, name: $mod_name, mod_dir: $mod_dir } = $item
        mut manifest = $item.manifest

        # OS Guard check
        if not (validate-module-os $manifest $host_os) {
            error make { msg: $"Module '($mod_name)' does not support host OS '($host_os.os)' \(required: ($manifest.os | to json -r)\)" }
        }

        # Active scopes for this module: host auto_scopes + host.toml scopes
        let mod_entry_scopes = ($mod_entry.scopes? | default [])
        let active_scopes = ($host_os.auto_scopes | append $mod_entry_scopes | uniq)

        # Merge config: module manifest config overridden by host.toml config
        let effective_config = ($manifest.config | merge ($mod_entry.config? | default {}))

        # Collect module's packages
        mut mod_packages = $manifest.packages
        # Collect module's services
        mut mod_services = ($manifest.services? | default {})
        # Collect module's links / save as candidate tables (origin_rank 0 = base, RFC-010)
        mut mod_links = (entries-with-rank $manifest.links 0)
        mut mod_save = (entries-with-rank $manifest.save 0)
        # Templates and encrypted files use the same candidate tables as links
        mut mod_templates = (entries-with-rank $manifest.templates 0)
        mut mod_secret_files = (entries-with-rank $manifest.secret_files 0)
        # Module vars, then active scopes in manifest order (host vars are applied after the loop)
        mut mod_vars = $manifest.vars
        # Collect module's env
        mut mod_env = $manifest.env
        # Collect module's aliases
        mut mod_aliases = $manifest.aliases
        # Collect module's path
        let mod_scope_container_files = (collect-scope-container-files $manifest $active_scopes)
        mut mod_path = ($manifest.path? | default [])
        if not (($mod_path | describe) starts-with "list") {
            $mod_path = [$mod_path]
        }

        # Merge in active scopes for this module (origin_rank 1..N follows the order of the scope keys in the manifest, not the host's active scope order)
        mut scope_rank = 0
        let manifest_scopes = ($manifest.scope? | default {})
        let scope_keys = if (($manifest_scopes | describe) starts-with "record") {
            $manifest_scopes | columns
        } else {
            []
        }
        for scope_key in $scope_keys {
            if (eval-scope-expression $scope_key $active_scopes) {
                $scope_rank = $scope_rank + 1
                let scope_data = ($manifest_scopes | get -o $scope_key)
                if ($scope_data != null) {
                    # packages in scope
                    if ($scope_data.packages? != null) {
                        for mgr in ($scope_data.packages | columns) {
                            let cur = ($mod_packages | get -o $mgr | default [])
                            let added = ($scope_data.packages | get $mgr)
                            $mod_packages = ($mod_packages | upsert $mgr ($cur | append $added | uniq))
                        }
                    }
                    # links in scope
                    if ($scope_data.links? != null) {
                        $mod_links = (merge-link-entries $mod_links (entries-with-rank $scope_data.links $scope_rank))
                    }
                    # services in scope
                    if ($scope_data.services? != null) {
                        $mod_services = (merge-services-deep $mod_services $scope_data.services)
                    }
                    # save in scope
                    if ($scope_data.save? != null) {
                        $mod_save = (merge-link-entries $mod_save (entries-with-rank $scope_data.save $scope_rank))
                    }
                    # env in scope
                    if ($scope_data.env? != null) {
                        $mod_env = ($mod_env | merge $scope_data.env)
                    }
                    # aliases in scope
                    if ($scope_data.aliases? != null) {
                        $mod_aliases = ($mod_aliases | merge $scope_data.aliases)
                    }
                    # path in scope
                    if ($scope_data.path? != null) {
                        let p = if (($scope_data.path | describe) starts-with "list") { $scope_data.path } else { [$scope_data.path] }
                        $mod_path = ($mod_path | append $p | uniq)
                    }
                    # setup in scope
                    if ($scope_data.setup? != null) {
                        $manifest = ($manifest | upsert setup (merge-setup $manifest.setup $scope_data.setup))
                    }
                    # templates, encrypted files and vars in scope
                    if ($scope_data.templates? != null) {
                        $mod_templates = (merge-link-entries $mod_templates (entries-with-rank $scope_data.templates $scope_rank))
                    }
                    if ($scope_data.secret_files? != null) {
                        $mod_secret_files = (merge-link-entries $mod_secret_files (entries-with-rank $scope_data.secret_files $scope_rank))
                    }
                    if ($scope_data.vars? != null) {
                        $mod_vars = ($mod_vars | merge deep --strategy=overwrite $scope_data.vars)
                    }
                }
            }
        }

        for p in $mod_path {
            if ($p | str contains "%") {
                error make { msg: $"Path entry '($p)' contains '%' which is not supported on Windows user Path (.NET writes REG_SZ where % variables are not expanded)" }
            }
        }
        $plan_path = ($plan_path | append $mod_path | uniq)

        # Handle excludes for links and save
        let excludes = ($mod_entry.exclude? | default [])

        # Collect ALL link candidates; priority is resolved by resolve-link-targets (RFC-003, RFC-010)
        for entry in $mod_links {
            let link_key = $entry.key
            let spec = (normalize-link-value $link_key $entry.value)
            for dest_raw in $spec.targets {
                if ($link_key in $excludes) or ($dest_raw in $excludes) {
                    continue
                }
                let clean_key = ($link_key | str replace --regex '^\./' '')
                let base_rel = ($clean_key | str replace --regex '/\*$' '')
                let src_path = ($mod_dir | path join (native-rel $base_rel))
                let is_glob = (($link_key | str ends-with "/*") or ($dest_raw | str ends-with "/*"))

                $plan_links = ($plan_links | append {
                    module: $mod_name,
                    module_rank: $mod_rank,
                    origin_rank: $entry.origin_rank,
                    key_order: $key_order,
                    key: $link_key,
                    src_rel: $clean_key,
                    src_path: $src_path,
                    dest_raw: $dest_raw,
                    is_glob: $is_glob,
                    on_change: $spec.on_change,
                    mode: $spec.mode
                })
                $key_order = $key_order + 1
            }
        }

        # Collect ALL save candidates (1-to-N targets)
        for entry in $mod_save {
            let save_key = $entry.key
            let spec = (normalize-link-value $save_key $entry.value)
            for dest_raw in $spec.targets {
                if ($save_key in $excludes) or ($dest_raw in $excludes) {
                    continue
                }
                let clean_key = ($save_key | str replace --regex '^\./' '')
                $plan_save = ($plan_save | append {
                    module: $mod_name,
                    module_rank: $mod_rank,
                    origin_rank: $entry.origin_rank,
                    key_order: $key_order,
                    key: $save_key,
                    src_rel: $clean_key,
                    src_path: ($mod_dir | path join (native-rel $clean_key)),
                    dest_raw: $dest_raw
                })
                $key_order = $key_order + 1
            }
        }

        # Template candidates, one row per target
        for entry in $mod_templates {
            let tpl_key = $entry.key
            let spec = (normalize-file-value "Template" $tpl_key $entry.value)
            let mode = ($spec.opts.mode? | default "")
            if $mode not-in ["", "link", "copy"] {
                error make { msg: $"Template '($tpl_key)': unknown mode '($mode)' \(expected 'link' or 'copy'\)" }
            }
            for dest_raw in $spec.targets {
                if ($tpl_key in $excludes) or ($dest_raw in $excludes) {
                    continue
                }
                $plan_templates = ($plan_templates | append {
                    module: $mod_name,
                    module_rank: $mod_rank,
                    origin_rank: $entry.origin_rank,
                    key_order: $key_order,
                    key: $tpl_key,
                    src_path: ($mod_dir | path join (native-rel ($tpl_key | str replace --regex '^\./' ''))),
                    dest_raw: $dest_raw,
                    mode: $mode,
                    private: ($spec.opts.private? | default false),
                    on_change: $spec.on_change
                })
                $key_order = $key_order + 1
            }
        }

        # Encrypted file candidates, one row per target
        for entry in $mod_secret_files {
            let file_key = $entry.key
            let spec = (normalize-file-value "Secret file" $file_key $entry.value)
            let provider = (secret-provider $file_key ($spec.opts.provider? | default ""))
            for dest_raw in $spec.targets {
                if ($file_key in $excludes) or ($dest_raw in $excludes) {
                    continue
                }
                $plan_secret_files = ($plan_secret_files | append {
                    module: $mod_name,
                    module_rank: $mod_rank,
                    origin_rank: $entry.origin_rank,
                    key_order: $key_order,
                    key: $file_key,
                    src_path: ($mod_dir | path join (native-rel ($file_key | str replace --regex '^\./' ''))),
                    dest_raw: $dest_raw,
                    provider: $provider,
                    on_change: $spec.on_change
                })
                $key_order = $key_order + 1
            }
        }

        # Vars: host [vars] only for names the module declares, then [[modules]].vars as a whole
        let vars_declared = ($mod_vars | columns)
        let known_names = ($manifest.required_vars | each { |n| $n | split row "." | first } | prepend $vars_declared | uniq)
        let host_vars = ($host_cfg.vars? | default {})
        let shared_vars = ($host_vars | columns | where { |c| $c in $known_names }
            | reduce -f {} { |k, acc| $acc | insert $k ($host_vars | get $k) })
        let effective_vars = ($mod_vars
            | merge deep --strategy=overwrite $shared_vars
            | merge deep --strategy=overwrite ($mod_entry.vars? | default {}))

        # Merge packages across modules
        for mgr in ($mod_packages | columns) {
            let cur = ($plan_packages | get -o $mgr | default [])
            let added = ($mod_packages | get $mgr)
            $plan_packages = ($plan_packages | upsert $mgr ($cur | append $added | uniq))
        }

        # Merge services across modules
        $plan_services = (merge-services-deep $plan_services $mod_services)

        # Merge env across modules (later module overrides earlier)
        $plan_env = ($plan_env | merge $mod_env)

        # Merge aliases across modules (later module overrides earlier)
        $plan_aliases = ($plan_aliases | merge $mod_aliases)

        # Container stacks (RFC-059)
        let containers_raw = ($mod_entry.containers? | default null)
        let mod_stacks = (discover-stacks $mod_name $mod_dir ($manifest.containers? | default {}) $mod_scope_container_files
            | each { |st| $st | upsert enabled ($containers_raw == true) })
        $plan_containers = ($plan_containers | append $mod_stacks)

        # Record active module entry
        $plan_modules = ($plan_modules | append {
            name: $mod_name,
            dir: $mod_dir,
            config: $effective_config,
            scopes: $active_scopes,
            manifest: $manifest,
            vars: $effective_vars,
            vars_declared: $vars_declared,
            required_vars: $manifest.required_vars,
            depends_on: $item.depends_on,
            has_setup: ($mod_dir | path join "setup.nu" | path exists),
            pin: ($mod_entry.pin? | default false),
            ref: ($mod_entry.ref? | default ""),
            rev: ($mod_entry.rev? | default ""),
            containers_raw: $containers_raw
        })
    }

    {
        modules: $plan_modules,
        links: $plan_links,
        save: $plan_save,
        packages: $plan_packages,
        services: $plan_services,
        env: $plan_env,
        aliases: $plan_aliases,
        path: $plan_path,
        containers: $plan_containers,
        templates: $plan_templates,
        secret_files: $plan_secret_files,
        secrets_config: (resolve-secrets-config $host_cfg),
        container_settings: {
            runtime: ($host_cfg.ygg?.containers?.runtime? | default ""),
            timeout: ($host_cfg.ygg?.containers?.timeout? | default 600)
        }
    }
}

# Write `containers = <value>` into the host.toml entries of the given modules (RFC-059)
export def set-modules-containers [ygg_home: string, names: list<string>, value: bool]: nothing -> nothing {
    if ($names | is-empty) { return }
    let cfg = (load-host-config $ygg_home)
    let mods = ($cfg.modules? | default [] | each { |m|
        if $m.name in $names { $m | upsert containers $value } else { $m }
    })
    save-host-config $ygg_home ($cfg | upsert modules $mods)
}

# Container settings of [ygg.containers] from host.toml (RFC-059)
export def load-container-settings [ygg_home: string]: nothing -> record {
    let cfg = (try { load-host-config $ygg_home } catch { {} })
    {
        runtime: ($cfg.ygg?.containers?.runtime? | default ""),
        timeout: ($cfg.ygg?.containers?.timeout? | default 600)
    }
}
