# src/lint/templates.nu
# Static checks of [templates], [secret_files], template vars and [setup] watch for every scope (#84, #85).
# Read-only: no host.toml, no secret values, no providers. A finding about a manifest key or a variable
# targets "<module>: <key>", the same as the L5 plan finding it replaces.

use ../state.nu [has-wildcard]
use ../template.nu [parse-template, TEMPLATE_BUILTINS]
use ../env/secrets.nu [secret-keys]
use targets.nu [is-record, native-rel, to-str-list, safe-file-exists, lint-finding]

const SECRETS_EXAMPLE = "secrets.example.toml"

def scope-tables [manifest: record]: nothing -> list<any> {
    $manifest.scope? | default {} | values | where { |s| is-record $s }
}

# Entries of a section in the base table and in every scope: { key, value }
def section-entries [manifest: record, section: string]: nothing -> list<record> {
    [$manifest]
    | append (scope-tables $manifest)
    | each { |t| $t | get -o $section | default {} | items { |k, v| { key: $k, value: $v } } }
    | flatten
    | uniq
}

# Why the key does not name one file of the module ("" = it does)
def source-problem [mod_dir: string, key: string]: nothing -> string {
    if (has-wildcard $key) {
        return "globs are not supported; list each file"
    }
    if ($key =~ '^([A-Za-z]:|[/\\])') or (".." in ($key | split row --regex '[/\\]')) {
        return "the key must be a path inside the module"
    }
    let path = ($mod_dir | path join (native-rel ($key | str replace --regex '^\./' '')))
    let kind = (try { $path | path expand | path type } catch { null })
    match $kind {
        "file" => ""
        "dir" => $"'($key)' is a directory; list each file"
        _ => $"'($key)' not found in the module"
    }
}

# Syntax errors and placeholders of one template file
def read-template [path: string]: nothing -> record<error: string, refs: list<string>> {
    let bytes = (open --raw $path | into binary)
    let body = if ($bytes | bytes starts-with 0x[ef bb bf]) { $bytes | bytes at 3.. } else { $bytes }
    let text = ($body | decode utf-8)
    if ($text | into binary) != $body {
        return { error: "file is not valid UTF-8", refs: [] }
    }
    let parsed = (parse-template $text)
    let error = ($parsed.errors | each { |e| $"line ($e.line): ($e.detail)" } | str join "; ")
    { error: $error, refs: $parsed.refs }
}

# Error of one placeholder, judged by the names declared anywhere in the module ("" = fine)
def ref-problem [ref: string, declared: list<string>, secrets: any]: nothing -> string {
    let segments = ($ref | split row ".")
    let root = ($segments | first)
    if $root == "secret" {
        if ($segments | length) != 2 {
            return $"'($ref)': secrets are referenced as 'secret.KEY'"
        }
        if ($secrets != null) and ($segments.1 not-in $secrets) {
            return $"'($ref)' is not listed in ($SECRETS_EXAMPLE)"
        }
    } else if $root in $TEMPLATE_BUILTINS {
        if ($segments | length) != 1 {
            return $"'($ref)': built-in '($root)' has no fields"
        }
    } else if $root not-in $declared {
        return $"'($ref)' is not declared; add it to [vars] or required_vars"
    }
    ""
}

def lint-watch [mod_dir: string, manifest: record]: nothing -> list<record> {
    let patterns = ([$manifest]
        | append (scope-tables $manifest)
        | each { |t| to-str-list $t.setup?.watch? }
        | flatten
        | uniq)
    cd $mod_dir
    $patterns | each { |pattern|
        let found = if (has-wildcard $pattern) {
            try { glob $pattern --no-dir | is-not-empty } catch { false }
        } else if (safe-file-exists $pattern) {
            true
        } else {
            ($pattern | path type) == "dir" and (ls -a $pattern | is-not-empty)
        }
        if not $found {
            lint-finding "template" "warn" "ygg.toml [setup].watch" $"watch pattern '($pattern)' matches no files in the module" "Fix the pattern or remove it from [setup].watch"
        }
    }
}

export def lint-templates [mod_dir: string, manifest: record]: nothing -> list<record> {
    let name = $manifest.name
    let error = { |key: string, detail: string, fix: string|
        lint-finding "template" "error" $"($name): ($key)" $detail $fix
    }

    let var_names = ([$manifest]
        | append (scope-tables $manifest)
        | each { |t| $t.vars? | default {} | columns }
        | flatten
        | append ($manifest.required_vars? | default [] | each { |n| $n | split row "." | first })
        | uniq)
    let reserved_names = ($TEMPLATE_BUILTINS | append "secret")
    mut findings = ($var_names | where { |n| $n in $reserved_names } | each { |n|
        do $error $n $"'($n)' is a built-in name; rename the variable" "Rename the variable in [vars] / required_vars"
    })

    let example = ($mod_dir | path join $SECRETS_EXAMPLE)
    let secrets = if (safe-file-exists $example) { secret-keys $example | columns } else { null }

    for entry in (section-entries $manifest "templates") {
        let source = (source-problem $mod_dir $entry.key)
        if $source != "" {
            $findings = ($findings | append (do $error $entry.key $source "Point the [templates] key to a file inside the module"))
            continue
        }
        let template = (read-template ($mod_dir | path join (native-rel $entry.key)))
        if $template.error != "" {
            $findings = ($findings | append (do $error $entry.key $template.error "Fix the template syntax; write '\\{{' for a literal '{{'"))
            continue
        }
        for ref in $template.refs {
            let problem = (ref-problem $ref $var_names $secrets)
            if $problem != "" {
                $findings = ($findings | append (do $error $entry.key $problem "Declare the name or fix the placeholder"))
            }
        }
        let opts = if (is-record $entry.value) { $entry.value } else { {} }
        let private = (($opts.private? | default false) or ($template.refs | any { |r| $r starts-with "secret." }))
        if $private and (($opts.mode? | default "") == "link") {
            $findings = ($findings | append (do $error $entry.key "a private template cannot use mode = \"link\"" "Remove 'mode' or set mode = \"copy\""))
        }
    }

    $findings | append (lint-watch $mod_dir $manifest) | uniq
}

export def lint-secret-files [mod_dir: string, manifest: record]: nothing -> list<record> {
    section-entries $manifest "secret_files" | each { |entry|
        let target = $"($manifest.name): ($entry.key)"
        let source = (source-problem $mod_dir $entry.key)
        if $source != "" {
            return (lint-finding "secret_file" "error" $target $source "Point the [secret_files] key to an encrypted file inside the module")
        }
        let explicit = if (is-record $entry.value) { $entry.value.provider? | default "" } else { "" }
        let file = ($entry.key | path basename)
        let problem = if $explicit not-in ["", "age", "sops"] {
            $"unknown provider '($explicit)' \(expected 'age' or 'sops'\)"
        } else if $explicit == "" and not (($file | str ends-with ".age") or ($file | str contains ".sops.")) {
            $"cannot derive a provider from '($entry.key)'"
        } else {
            ""
        }
        if $problem != "" {
            lint-finding "secret_file" "error" $target $problem "Set provider = \"age\" or \"sops\", or name the file *.age / *.sops.*"
        }
    } | uniq
}
