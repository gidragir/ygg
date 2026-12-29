# src/lint/targets.nu
# Shared lint helpers, finding constructor, and L5 target/scope matrix builders

use ../types.nu [DoctorFinding]
use ../manifest.nu [list-module-scopes, extract-scope-tokens, KNOWN_OS_VALUES, DISTRO_AUTO_SCOPES]
use ../state.nu [has-wildcard]

export const COMPANION_TOMLS = ["packages.toml", "links.toml", "env.toml", "aliases.toml", "services.toml", "secrets.example.toml"]
export const COMPOSE_DEFAULT_NAMES = ["compose.yaml", "compose.yml", "docker-compose.yaml", "docker-compose.yml"]

export def is-record [v: any]: nothing -> bool {
    ($v | describe) starts-with "record"
}

export def native-rel [rel: string]: nothing -> string {
    $rel | str replace --all "/" (char path_sep) | str replace --all "\\" (char path_sep)
}

export def to-str-list [v: any]: nothing -> list<string> {
    if $v == null {
        []
    } else if (($v | describe) starts-with "list") {
        $v | where { |x| ($x | describe) == "string" }
    } else if (($v | describe) == "string") {
        [$v]
    } else {
        []
    }
}

export def safe-path-type [p: string]: nothing -> any {
    if ($p == "") or (has-wildcard $p) {
        return null
    }
    try { $p | path type } catch { null }
}

export def safe-path-exists [p: string]: nothing -> bool {
    if ($p == "") or (has-wildcard $p) {
        return false
    }
    try { $p | path exists } catch { false }
}

export def safe-dir-exists [p: string]: nothing -> bool {
    if not (safe-path-exists $p) {
        return false
    }
    try { ($p | path expand | path type) == "dir" } catch { false }
}

export def safe-file-exists [p: string]: nothing -> bool {
    if not (safe-path-exists $p) {
        return false
    }
    try { ($p | path expand | path type) == "file" } catch { false }
}

export def parse-toml-file [path: string, label: string]: nothing -> record<ok: bool, data: any, err: string> {
    let ptype = (safe-path-type $path)
    if ($ptype == "symlink") and (not (safe-path-exists $path)) {
        return { ok: false, data: null, err: $"($label) is a broken symlink" }
    }
    if not (safe-file-exists $path) {
        return { ok: false, data: null, err: $"($label) is not a regular file" }
    }
    try {
        let data = (open $path)
        if not (is-record $data) {
            { ok: false, data: null, err: $"($label) must parse as a TOML table" }
        } else {
            { ok: true, data: $data, err: "" }
        }
    } catch { |e|
        { ok: false, data: null, err: ($e.rendered? | default $e.msg) }
    }
}

# Construct a finding record matching `src/doctor.nu` schema
export def lint-finding [
    check: string,
    severity: string,
    target: string,
    detail: string,
    fix: string
]: nothing -> DoctorFinding {
    { check: $check, severity: $severity, target: $target, detail: $detail, fix: $fix }
}

# Compute target OS/distro values to simulate in L5 from manifest.os and declared distro scopes
export def compute-lint-targets [manifest: record, os_filter: list<string> = []]: nothing -> list<string> {
    let base_os = (to-str-list ($manifest.os? | default [])
        | each { |s| $s | str lowercase }
        | where { |s| $s != "" })
    mut scope_distros = []
    for expr in (list-module-scopes $manifest) {
        for tok in (extract-scope-tokens $expr) {
            if $tok in $DISTRO_AUTO_SCOPES {
                $scope_distros = ($scope_distros | append $tok)
            }
        }
    }
    let targets = ($base_os | append $scope_distros | uniq)
    if ($os_filter | is-empty) {
        $targets
    } else {
        let norm_filter = ($os_filter | each { |s| $s | str lowercase } | where { |s| $s != "" })
        $targets | where { |t| $t in $norm_filter }
    }
}

# Compute default L5 scope sets: empty scopes plus each non-OS scope token individually
export def compute-scope-sets [manifest: record]: nothing -> list<list<string>> {
    mut user_scopes = []
    for expr in (list-module-scopes $manifest) {
        for tok in (extract-scope-tokens $expr) {
            if $tok not-in $KNOWN_OS_VALUES {
                $user_scopes = ($user_scopes | append $tok)
            }
        }
    }
    let unique_scopes = ($user_scopes | uniq)
    [[]] | append ($unique_scopes | each { |s| [$s] })
}
