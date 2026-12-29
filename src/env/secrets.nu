# src/env/secrets.nu
# Yggdrasil configuration manager — Secret keys, classification, validation & resolvers

use ../state.nu [has-wildcard]

# Read secret key/value record from a TOML file ([env] section or top-level keys)
export def secret-keys [p: string]: nothing -> record {
    if (has-wildcard $p) {
        return {}
    }
    let pt = (try { $p | path type } catch { null })
    let is_file = if ($pt == "file") {
        true
    } else if ($pt == "symlink") {
        try { ($p | path expand | path type) == "file" } catch { false }
    } else {
        false
    }
    if not $is_file {
        return {}
    }
    let d = (try { open $p } catch { {} })
    let extracted = if "env" in $d { $d.env } else { $d }
    if (($extracted | describe) starts-with "record") { $extracted } else { {} }
}

# Keys declared in a secrets template that are absent or empty in the secrets file (names only)
export def missing-secret-keys [template: string, secrets: string]: nothing -> list<string> {
    let have = (secret-keys $secrets)
    secret-keys $template
    | columns
    | where { |k|
        let v = ($have | get -o $k)
        if ($v == null) {
            true
        } else {
            let d = ($v | describe)
            if ($d starts-with "record") or ($d starts-with "table") or ($d starts-with "list") {
                true
            } else {
                ($v | into string) == ""
            }
        }
    }
}

# Classify secret value by URI scheme prefix (RFC-041)
# kind in "literal" | "op" | "bw" | "pass" | "eval"
# ref: stripped string for literal:/pass:/eval:; untouched whole URI for op:// and bw://
export def classify-secret-value [raw: string]: nothing -> record<kind: string, ref: string> {
    if ($raw | str starts-with "literal:") {
        { kind: "literal", ref: ($raw | str substring 8..) }
    } else if ($raw | str starts-with "op://") {
        { kind: "op", ref: $raw }
    } else if ($raw | str starts-with "bw://") {
        { kind: "bw", ref: $raw }
    } else if ($raw | str starts-with "pass:") {
        { kind: "pass", ref: ($raw | str substring 5..) }
    } else if ($raw | str starts-with "eval:") {
        { kind: "eval", ref: ($raw | str substring 5..) }
    } else {
        { kind: "literal", ref: $raw }
    }
}

# Load secrets record from $ygg_home/secrets.toml ([env] section or top-level keys)
export def load-secrets-env [ygg_home: string]: nothing -> record {
    let sec_file = ($ygg_home | path join "secrets.toml")
    secret-keys $sec_file
}

# Validate that required CLIs for secret schemes in secrets.toml exist in PATH (RFC-041)
export def validate-secret-providers [ygg_home: string]: nothing -> list<string> {
    let sec_env = (load-secrets-env $ygg_home)
    if ($sec_env | is-empty) {
        return []
    }
    let kinds = ($sec_env
        | values
        | where { |v| not (($v | describe) starts-with "record") and not (($v | describe) starts-with "table") and not (($v | describe) starts-with "list") }
        | each { |v| (classify-secret-value ($v | into string)).kind }
        | uniq
    )

    let provider_map = {
        op: "op"
        bw: "bw"
        pass: "pass"
        eval: "nu"
    }

    mut missing = []
    for kind in $kinds {
        if $kind in $provider_map {
            let cli = ($provider_map | get $kind)
            let exists = (try {
                which $cli | where { |it| ($it.path? | default "" | str trim | is-not-empty) } | is-not-empty
            } catch { false })
            if not $exists {
                $missing = ($missing | append $"Required secret provider CLI '($cli)' for scheme '($kind)' is missing from PATH")
            }
        }
    }
    $missing
}

# Build provider command line arguments for lazy shell execution (RFC-042)
export def secret-provider-argv [kind: string, ref: string]: nothing -> list<string> {
    match $kind {
        "op" => {
            ["op", "read", $ref]
        }
        "bw" => {
            let stripped = if ($ref | str starts-with "bw://") { ($ref | str substring 5..) } else { $ref }
            let parts = ($stripped | split row "/")
            if ($parts | length) >= 2 {
                ["bw", "get", ($parts | get 1), ($parts | get 0)]
            } else {
                ["bw", "get", "password", ($parts | get 0)]
            }
        }
        "pass" => {
            let stripped = if ($ref | str starts-with "pass:") { ($ref | str substring 5..) } else { $ref }
            ["pass", "show", $stripped]
        }
        "eval" => {
            let stripped = if ($ref | str starts-with "eval:") { ($ref | str substring 5..) } else { $ref }
            ["nu", "-c", $stripped]
        }
        _ => {
            []
        }
    }
}

def run-secret-provider [label: string, ref: string, argv: list<string>]: nothing -> string {
    let res = try {
        ^($argv.0) ...($argv | skip 1) | complete
    } catch { |err|
        { exit_code: 1, stdout: "", stderr: ($err | into string) }
    }
    if $res.exit_code != 0 {
        let err_msg = if ($res.stderr | str trim | is-not-empty) {
            $res.stderr | str trim
        } else {
            $"command exited with code ($res.exit_code)"
        }
        error make { msg: $"Failed to resolve ($label) secret '($ref)': ($err_msg)" }
    }
    $res.stdout
}

# Resolve secret value using external resolvers if URI prefix is present (RFC-034, RFC-041)
# Supported schemas:
#   - `op://<vault>/<item>/<field>` -> 1Password CLI: `^op read ...`
#   - `bw://<item>/<field>` -> Bitwarden CLI: `^bw get ...`
#   - `pass:<path>` -> Pass: `^pass show ...`
#   - `eval:<command>` -> In-memory execution: `nu -c ... | complete`
#   - `literal:<val>` -> Strips literal: prefix, returns remaining string untouched
export def resolve-secret-value [raw: string]: nothing -> string {
    let { kind: $kind, ref: $ref } = (classify-secret-value $raw)
    let argv = (secret-provider-argv $kind $ref)
    match $kind {
        "op" => {
            (run-secret-provider "1Password" $ref $argv | str replace --regex '[\r\n]+$' '')
        }
        "bw" => {
            (run-secret-provider "Bitwarden" $ref $argv | str replace --regex '[\r\n]+$' '')
        }
        "pass" => {
            (run-secret-provider "Pass" $ref $argv | lines | first | default "")
        }
        "eval" => {
            (run-secret-provider "eval" $ref $argv | str replace --regex '[\r\n]+$' '')
        }
        _ => {
            $ref
        }
    }
}
