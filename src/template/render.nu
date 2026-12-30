# src/template/render.nu
# Template context and substitution

use ../state.nu [detect-host-os, expand-target-path]

export const TEMPLATE_BUILTINS: list<string> = ["os", "distro", "arch", "hostname", "user", "scopes", "home"]

# Builtins override module vars; secret values are added by the caller as `secret`.
# `hostname` is looked up only when the template refers to it.
export def build-template-context [mod: record, --sandbox: string = "", --refs: list<string> = []]: nothing -> record {
    let host = (detect-host-os)
    let builtins = {
        os: $host.os,
        distro: $host.distro,
        arch: $nu.os-info.arch,
        user: ($env.USER? | default ($env.USERNAME? | default "")),
        scopes: ($mod.scopes? | default []),
        home: (expand-target-path "~" --sandbox $sandbox)
    }
    let ctx = (($mod.vars? | default {}) | merge $builtins)
    if "hostname" in $refs {
        $ctx | upsert hostname (sys host | get hostname)
    } else {
        $ctx
    }
}

# Value of a dotted name: { found: bool, value: any }
export def lookup-template-var [context: record, name: string]: nothing -> record<found: bool, value: any> {
    mut value: any = $context
    for segment in ($name | split row ".") {
        if (not (($value | describe) starts-with "record")) or ($segment not-in ($value | columns)) {
            return { found: false, value: null }
        }
        $value = ($value | get $segment)
    }
    { found: true, value: $value }
}

# Substitute in one pass: values are joined as they are, never re-parsed
export def render-tokens [tokens: list<any>, context: record]: nothing -> string {
    $tokens | each { |t|
        if $t.kind == "text" {
            $t.value
        } else {
            let hit = (lookup-template-var $context $t.value)
            if not $hit.found {
                error make { msg: $"Template line ($t.line): '($t.value)' is not defined" }
            }
            let kind = ($hit.value | describe)
            if ($kind starts-with "record") or ($kind == "nothing") {
                error make { msg: $"Template line ($t.line): '($t.value)' is a ($kind | split row '<' | first), not a value; use a nested field" }
            }
            # `into string` follows the host locale (1.5 -> "1,5"), so numbers go through JSON
            if ($kind == "string") {
                $hit.value
            } else if ($kind == "datetime") {
                $hit.value | format date "%+"
            } else {
                $hit.value | to json --raw
            }
        }
    } | str join ""
}

# Content of a non-private template row of analyze-templates
export def render-public [item: record]: nothing -> record<content: string, output_hash: string> {
    let content = (render-tokens $item.tokens $item.context)
    { content: $content, output_hash: ($content | hash sha256) }
}
