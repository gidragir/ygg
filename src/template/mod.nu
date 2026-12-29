# src/template/mod.nu
# Yggdrasil configuration manager — template analysis (read-only, never resolves secrets)

export use parser.nu *
export use render.nu *

use ../state.nu [has-wildcard]
use ../env/secrets.nu [load-secrets-env, classify-secret-value]

def problem [module: string, key: string, reason: string, detail: string]: nothing -> record<module: string, key: string, reason: string, detail: string> {
    { module: $module, key: $key, reason: $reason, detail: $detail }
}

# Module-relative segments of a manifest key
def key-segments [key: string]: nothing -> list<string> {
    $key | split row --regex '[/\\]' | where { |s| $s not-in ["", "."] }
}

# Read and parse one template source: { reason, detail, hash, parsed }; reason "" means usable
def read-source [key: string, src_path: string]: nothing -> record {
    let fail = { |reason: string, detail: string| { reason: $reason, detail: $detail, hash: "", parsed: null } }
    if (has-wildcard $key) {
        return (do $fail "missing_source" "globs are not supported in [templates]; list each file")
    }
    if ($key =~ '^([A-Za-z]:|[/\\])') or (".." in (key-segments $key)) {
        return (do $fail "missing_source" "the key must be a path inside the module")
    }
    let is_file = (try { ($src_path | path expand | path type) == "file" } catch { false })
    if not $is_file {
        return (do $fail "missing_source" $"template file not found in the module: ($src_path)")
    }
    let bytes = (open --raw $src_path | into binary)
    # `decode` drops the BOM and replaces invalid bytes, so keep the BOM aside and compare
    let has_bom = ($bytes | bytes starts-with 0x[ef bb bf])
    let body = if $has_bom { $bytes | bytes at 3.. } else { $bytes }
    let text = ($body | decode utf-8)
    if ($text | into binary) != $body {
        return (do $fail "template_syntax" "file is not valid UTF-8")
    }
    let parsed = (parse-template (if $has_bom { "\u{feff}" + $text } else { $text }))
    if ($parsed.errors | is-not-empty) {
        let detail = ($parsed.errors | each { |e| $"line ($e.line): ($e.detail)" } | str join "; ")
        return (do $fail "template_syntax" $detail)
    }
    { reason: "", detail: "", hash: ($bytes | hash sha256), parsed: $parsed }
}

# Names of a module that are reserved or required but not set
def module-var-problems [mod: record]: nothing -> record<reserved: list<string>, missing: list<string>> {
    let reserved_names = ($TEMPLATE_BUILTINS | append "secret")
    let reserved = ($mod.vars | columns
        | append $mod.vars_declared
        | append ($mod.required_vars | each { |n| $n | split row "." | first })
        | uniq
        | where { |n| $n in $reserved_names })
    let missing = ($mod.required_vars | uniq | where { |n|
        let hit = (lookup-template-var $mod.vars $n)
        (($n | split row "." | first) not-in $reserved_names) and ((not $hit.found) or ($hit.value == null))
    })
    { reserved: $reserved, missing: $missing }
}

# State of one reference: "" (usable), "missing_required" (reported per module) or an error detail
def check-ref [ref: string, mod: record, missing: list<string>]: nothing -> string {
    let segments = ($ref | split row ".")
    let root = ($segments | first)
    if $root == "secret" {
        return (if ($segments | length) == 2 { "" } else { $"'($ref)': secrets are referenced as 'secret.KEY'" })
    }
    if $root in $TEMPLATE_BUILTINS {
        return (if ($segments | length) == 1 { "" } else { $"'($ref)': built-in '($root)' has no fields" })
    }
    let known = ($mod.vars_declared | append ($mod.required_vars | each { |n| $n | split row "." | first }))
    if $root not-in $known {
        return $"'($ref)' is not declared; add it to [vars] or required_vars"
    }
    let hit = (lookup-template-var $mod.vars $ref)
    if $hit.found and ($hit.value != null) {
        return (if (($hit.value | describe) starts-with "record") { $"'($ref)' is a table; use a nested field" } else { "" })
    }
    let covered = ($missing | any { |m| ($m == $ref) or ($ref | str starts-with $"($m).") or ($m | str starts-with $"($ref).") })
    if $covered { "missing_required" } else { $"'($ref)' is not defined; add it to [vars] or required_vars" }
}

# Check every template of the plan. `items` holds only the rows that can be rendered
# (plan.templates fields plus private, secret_keys, external, input_hash, artifact, tokens, context).
export def analyze-templates [ygg_home: string, plan: record, --sandbox: string = ""]: nothing -> record<items: list<any>, problems: list<record<module: string, key: string, reason: string, detail: string>>> {
    mut items = []
    mut problems = []

    mut missing_by_module = {}
    for mod in $plan.modules {
        let found = (module-var-problems $mod)
        $missing_by_module = ($missing_by_module | upsert $mod.name $found.missing)
        for name in $found.reserved {
            $problems = ($problems | append (problem $mod.name $name "reserved_var" $"'($name)' is a built-in name; rename the variable"))
        }
        for name in $found.missing {
            $problems = ($problems | append (problem $mod.name $name "missing_required_var" $"set '($name)' in [vars] or [[modules]].vars of host.toml"))
        }
    }

    let secrets = (load-secrets-env $ygg_home)
    mut sources = {}
    for row in $plan.templates {
        if $row.src_path not-in ($sources | columns) {
            $sources = ($sources | insert $row.src_path (read-source $row.key $row.src_path))
        }
        let source = ($sources | get $row.src_path)
        if $source.reason != "" {
            $problems = ($problems | append (problem $row.module $row.key $source.reason $source.detail))
            continue
        }

        let mod = ($plan.modules | where name == $row.module | first)
        let missing = ($missing_by_module | get $row.module)
        let refs = $source.parsed.refs
        let checks = ($refs | each { |r| check-ref $r $mod $missing })
        let errors = ($checks | where { |c| $c not-in ["", "missing_required"] })
        if ($errors | is-not-empty) {
            $problems = ($problems | append (problem $row.module $row.key "undeclared_var" ($errors | str join "; ")))
            continue
        }

        let secret_keys = ($refs | where { |r| $r starts-with "secret." } | each { |r| $r | split row "." | get 1 } | sort)
        let private = ($row.private or ($secret_keys | is-not-empty))
        if $private and ($row.mode == "link") {
            $problems = ($problems | append (problem $row.module $row.key "private_link_mode" "a private template cannot use mode = \"link\"; remove 'mode' or set \"copy\""))
        }
        if "missing_required" in $checks {
            continue
        }

        # Raw secrets.toml strings (the reference, not the value); "" when the key is absent
        let raw_secrets = ($secret_keys | each { |k|
            let raw = ($secrets | get -o $k)
            { key: $k, raw: (if $raw == null { "" } else if ($raw | describe) == "string" { $raw } else { $raw | to json --raw }) }
        })
        let external = ($raw_secrets | any { |s| (classify-secret-value $s.raw).kind != "literal" })

        let context = (build-template-context $mod --sandbox $sandbox --refs $refs)
        let used_vars = ($refs | where { |r| not ($r starts-with "secret.") } | sort
            | each { |r| { name: $r, value: (lookup-template-var $context $r).value } })
        let input_hash = ({ source: $source.hash, vars: $used_vars, secrets: $raw_secrets } | to json --raw | hash sha256)

        let artifact = if $private {
            ""
        } else {
            [$ygg_home ".state" "rendered" $row.module] | append (key-segments $row.key) | path join
        }

        $items = ($items | append ($row | merge {
            private: $private,
            secret_keys: $secret_keys,
            external: $external,
            input_hash: $input_hash,
            artifact: $artifact,
            tokens: $source.parsed.tokens,
            context: $context
        }))
    }

    { items: $items, problems: ($problems | uniq) }
}
