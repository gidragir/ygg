# src/completions.nu
# Yggdrasil configuration manager — shell completion generators (RFC-039 / RFC-052)

use state.nu [has-wildcard, resolve-dir-path]
use manifest.nu [load-module-manifest, list-module-scopes, extract-scope-tokens]
use pkg.nu [KNOWN_PKG_MANAGERS]

# Subcommands hidden from generated completions (SDK helpers for setup.nu)
const SDK_SUBCOMMANDS = ["onchange", "merge-json", "export-secrets", "safe-link", "fetch-archive", "fetch-github-release", "ensure-file-lines"]
# Internal machine-readable subcommands hidden from user-facing completions
const HIDDEN_SUBCOMMANDS = ["__complete"]
export const COMPLETE_KINDS = ["modules", "scopes", "commands"]
const DQ = '"'
export const COMPLETION_SHELLS = ["nu", "zsh", "bash", "fish", "ps1", "powershell", "carapace"]

# Flags of one `scope commands` signature: table<long, short, takes_value, description>
export def signature-flags [signatures: record]: nothing -> table {
    $signatures
    | values
    | first
    | where { |p| $p.parameter_type in ["switch", "named"] }
    | each { |p|
        {
            long: $p.parameter_name
            short: ($p.short_flag? | default "")
            takes_value: ($p.parameter_type == "named")
            description: ($p.description? | default "" | lines | first | default "" | str trim)
        }
    }
}

# Positional names of one signature; optional ones carry a trailing "?"
export def signature-positionals [signatures: record]: nothing -> list<string> {
    $signatures
    | values
    | first
    | where { |p| $p.parameter_type == "positional" }
    | each { |p| if $p.is_optional { $p.parameter_name + "?" } else { $p.parameter_name } }
}

# One-line command description without internal RFC references
export def clean-description [text: string]: nothing -> string {
    $text | lines | first | default "" | str replace --all --regex ' ?\(RFC-[0-9]+\)' '' | str trim
}

# RFC-052: the single source for all shell completions, built from the real `main *` signatures
export def cli-signature-table []: nothing -> table {
    scope commands
    | where { |c| $c.name | str starts-with "main " }
    | each { |c|
        {
            command: ($c.name | str substring 5..)
            description: (clean-description $c.description)
            flags: (signature-flags $c.signatures)
            positionals: (signature-positionals $c.signatures)
        }
    }
    | where { |r| ($r.command not-in $SDK_SUBCOMMANDS) and ($r.command not-in $HIDDEN_SUBCOMMANDS) }
}

# Flags of the bare `ygg` command (--version)
export def cli-root-flags []: nothing -> table {
    let root = (scope commands | where name == "main" | first)
    signature-flags $root.signatures
}

# Completion source for a positional: modules (host.toml), shells (completions), path (add, lint)
export def completion-kind [command: string, positional: string]: nothing -> string {
    match ($command + " " + ($positional | str replace '?' '')) {
        "remove name" => "modules"
        "pin module" => "modules"
        "unpin module" => "modules"
        "versions module" => "modules"
        "rollback module" => "modules"
        "completions shell" => "shells"
        "add source" => "path"
        "lint path" => "path"
        _ => ""
    }
}

# Completion source for a named flag value
export def flag-completion-kind [command: string, flag_name: string]: nothing -> string {
    match ($command + " --" + $flag_name) {
        "add --scope" => "scopes"
        "add --pkg" | "apply --pkg" | "diff --pkg" => "pkg-managers"
        _ => ""
    }
}

# Read [[modules]] entries from host.toml safely (returns [] if missing, unreadable, or non-list)
def read-host-module-entries [ygg_home: string]: nothing -> list<record> {
    let host_file = ($ygg_home | path join "host.toml")
    if (has-wildcard $host_file) or (($host_file | path type) != "file") {
        return []
    }
    let raw_mods = (try {
        open $host_file | get -o modules | default []
    } catch {
        return []
    })
    let desc = ($raw_mods | describe)
    if ($desc starts-with "record") or (not (($desc starts-with "table") or ($desc starts-with "list"))) {
        return []
    }
    $raw_mods | where { |m| (($m | describe) starts-with "record") and (($m.name? | default "" | str trim) != "") }
}

# Resolve a module directory path from its host.toml entry
def resolve-host-module-dir [ygg_home: string, mod_entry: record]: nothing -> string {
    let raw_path = ($mod_entry.path? | default "")
    if ($raw_path != "") {
        $raw_path
    } else {
        $ygg_home | path join "modules" ($mod_entry.name? | default "")
    }
}

# Safely load a module manifest for completion metadata (returns null if missing/invalid)
def try-load-manifest-for-complete [mod_dir: string]: nothing -> any {
    let real_dir = (resolve-dir-path $mod_dir)
    if $real_dir == "" {
        return null
    }
    try { load-module-manifest $real_dir } catch { null }
}

# Collect module completion items: { value, description }
export def complete-modules [ygg_home: string]: nothing -> list<record<value: string, description: string>> {
    let entries = (read-host-module-entries $ygg_home)
    mut seen = []
    mut items = []
    for entry in $entries {
        let name = ($entry.name | str trim)
        if $name in $seen { continue }
        $seen = ($seen | append $name)
        let mod_dir = (resolve-host-module-dir $ygg_home $entry)
        let manifest = (try-load-manifest-for-complete $mod_dir)
        let desc = if $manifest != null {
            clean-description ($manifest.description? | default "")
        } else {
            ""
        }
        $items = ($items | append { value: $name, description: $desc })
    }
    $items | sort-by value
}

# Collect scope completion items from host.toml and module manifests: { value, description }
export def complete-scopes [ygg_home: string]: nothing -> list<record<value: string, description: string>> {
    let entries = (read-host-module-entries $ygg_home)
    mut pairs = []
    for entry in $entries {
        let mod_name = ($entry.name | str trim)
        let host_scopes = ($entry.scopes? | default [])
        if (($host_scopes | describe) starts-with "list") {
            for s in $host_scopes {
                let norm = ($s | into string | str trim | str lowercase)
                if $norm != "" {
                    $pairs = ($pairs | append { scope: $norm, module: $mod_name })
                }
            }
        }
        let mod_dir = (resolve-host-module-dir $ygg_home $entry)
        let manifest = (try-load-manifest-for-complete $mod_dir)
        if $manifest != null {
            for expr in (list-module-scopes $manifest) {
                for tok in (extract-scope-tokens $expr) {
                    $pairs = ($pairs | append { scope: $tok, module: $mod_name })
                }
            }
        }
    }
    if ($pairs | is-empty) {
        return []
    }
    $pairs
    | group-by scope
    | transpose scope rows
    | each { |g|
        let mods = ($g.rows | get module | uniq | sort | str join ", ")
        { value: $g.scope, description: $mods }
    }
    | sort-by value
}

# Collect completion entries for a given kind (modules, scopes, commands)
export def complete-entries [kind: string, ygg_home: string]: nothing -> list<record<value: string, description: string>> {
    match $kind {
        "modules" => (complete-modules $ygg_home)
        "scopes" => (complete-scopes $ygg_home)
        "commands" => {
            cli-signature-table
            | each { |c| { value: $c.command, description: $c.description } }
            | sort-by value
        }
        _ => {
            let valid = ($COMPLETE_KINDS | str join ", ")
            error make { msg: $"Unknown completion kind: '($kind)'. Supported kinds: ($valid)" }
        }
    }
}

# Every spelling of a flag: [-s, --long] (short first when present)
export def flag-spellings [f: record]: nothing -> list<string> {
    let { long: $long_name, short: $short_name } = $f
    let long = ("--" + $long_name)
    if ($short_name != "") { [("-" + $short_name), $long] } else { [$long] }
}

export def generate-completions-nu []: nothing -> string {
    let header = r#'
# Nushell completions for ygg (generated from the CLI signatures)
def "nu-complete ygg-modules" [] {
    let ygg_home = ($env.YGG_HOME? | default ($env.HOME? | default "~" | path join ".ygg"))
    let host_file = ($ygg_home | path join "host.toml")
    if ($host_file | path exists) {
        try {
            open $host_file | get -o modules | default [] | get -o name | default []
        } catch { [] }
    } else { [] }
}

def "nu-complete ygg-scopes" [] {
    try {
        let res = (^ygg __complete scopes | complete)
        if $res.exit_code == 0 {
            $res.stdout | lines | where { |l| $l != "" }
        } else { [] }
    } catch { [] }
}

def "nu-complete ygg-shells" [] {
    __YGG_SHELLS__
}
'# | str trim --left | str replace "__YGG_SHELLS__" ("[" + ($COMPLETION_SHELLS | each { |s| $DQ + $s + $DQ } | str join ", ") + "]")
    let flag_line = { |cmd, f|
        let short = if ($f.short != "") { "(-" + $f.short + ")" } else { "" }
        let comp = match (flag-completion-kind $cmd $f.long) {
            "modules" => ("@" + $DQ + "nu-complete ygg-modules" + $DQ)
            "scopes" => ("@" + $DQ + "nu-complete ygg-scopes" + $DQ)
            _ => ""
        }
        let typ = if $f.takes_value { ": string" + $comp } else { "" }
        "    --" + $f.long + $short + $typ + " # " + $f.description
    }
    let root = ("export extern ygg [\n" + (cli-root-flags | each { |f| do $flag_line "" $f } | str join "\n") + "\n]")
    let blocks = (cli-signature-table | each { |c|
        let pos = ($c.positionals | each { |p|
            let comp = match (completion-kind $c.command $p) {
                "modules" => ("@" + $DQ + "nu-complete ygg-modules" + $DQ)
                "shells" => ("@" + $DQ + "nu-complete ygg-shells" + $DQ)
                _ => ""
            }
            "    " + $p + ": string" + $comp
        })
        let lines = ($pos | append ($c.flags | each { |f| do $flag_line $c.command $f }))
        "# " + $c.description + "\nexport extern " + $DQ + "ygg " + $c.command  + $DQ + " [\n" + ($lines | str join "\n") + (if ($lines | is-empty) { "" } else { "\n" }) + "]"
    })
    $header + "\n" + $root + "\n\n" + ($blocks | str join "\n\n")
}

# Zsh: escape text for use inside "..." and [...] of an _arguments spec
export def zsh-escape [text: string]: nothing -> string {
    $text
    | str replace --all '\' '\\'
    | str replace --all $DQ ("\\" + $DQ)
    | str replace --all '$' '\$'
    | str replace --all (char -u '60') ('\' + (char -u '60'))
    | str replace --all '[' '\['
    | str replace --all ']' '\]'
}

export def generate-completions-zsh []: nothing -> string {
    let table = (cli-signature-table)
    let commands = ($table | each { |c| "        " + $DQ  + $c.command + ":" + (zsh-escape $c.description)  + $DQ } | str join "\n")
    let root_spec = (cli-root-flags | each { |f|
        let d = (zsh-escape $f.description)
        if ($f.short != "") {
            "        " + $DQ + "(-" + $f.short + " --" + $f.long + ")" + $DQ + "{-" + $f.short + ",--" + $f.long + "}" + $DQ + "[" + $d + "]" + $DQ + " \\"
        } else {
            "        " + $DQ + "--" + $f.long + "[" + $d + "]" + $DQ + " \\"
        }
    } | str join "\n")
    let branches = ($table | each { |c|
        let flag_specs = ($c.flags | each { |f|
            let d = (zsh-escape $f.description)
            let val = if $f.takes_value {
                match (flag-completion-kind $c.command $f.long) {
                    "modules" => (":" + $f.long + ":_ygg_modules")
                    "scopes" => (":" + $f.long + ":_ygg_scopes")
                    _ => (":" + $f.long + ":")
                }
            } else { "" }
            if ($f.short != "") {
                $DQ + "(-" + $f.short + " --" + $f.long + ")" + $DQ + "{-" + $f.short + ",--" + $f.long + "}" + $DQ + "[" + $d + "]" + $val  + $DQ
            } else {
                $DQ + "--" + $f.long + "[" + $d + "]" + $val  + $DQ
            }
        })
        let pos_specs = ($c.positionals | each { |p|
            let name = ($p | str replace '?' '')
            let prefix = if ($p | str ends-with "?") { "::" } else { "1:" }
            let action = match (completion-kind $c.command $p) {
                "modules" => "_ygg_modules"
                "shells" => ("(" + ($COMPLETION_SHELLS | str join " ") + ")")
                "path" => "_files"
                _ => ""
            }
            $DQ  + $prefix + $name + ":" + $action  + $DQ
        })
        let specs = ($flag_specs | append $pos_specs)
        let body = if ($specs | is-empty) {
            "                    true"
        } else {
            "                    _arguments \\\n" + ($specs | each { |s| "                        " + $s } | str join " \\\n")
        }
        "                " + $c.command + ")\n" + $body + "\n                    ;;"
    } | str join "\n")
    let helpers = r#'
_ygg_modules() {
    local -a modules
    modules=(${(f)"$(ygg __complete modules 2>/dev/null)"})
    (( ${#modules} )) && _describe -t modules 'module' modules
}

_ygg_scopes() {
    local -a scopes
    scopes=(${(f)"$(ygg __complete scopes 2>/dev/null)"})
    (( ${#scopes} )) && _describe -t scopes 'scope' scopes
}
'# | str trim --left
    let head = "#compdef ygg\n\n# Zsh completion for ygg (generated from the CLI signatures)\n" + $helpers + "\n_ygg() {\n    local -a commands\n    commands=(\n"
    let mid = "\n    )\n\n    _arguments -C \\\n"
    let after_root = "\n        " + $DQ + "1: :->command" + $DQ + " \\\n        " + $DQ + "*:: :->args" + $DQ + "\n\n    case $state in\n        command)\n            _describe -t commands " + $DQ + "ygg command" + $DQ + " commands\n            ;;\n        args)\n            case $words[1] in\n"
    let tail = "\n            esac\n            ;;\n    esac\n}\n\n_ygg " + $DQ + "$@" + $DQ
    $head + $commands + $mid + $root_spec + $after_root + $branches + $tail
}

export def generate-completions-bash []: nothing -> string {
    let table = (cli-signature-table)
    let names = ($table | get command | str join " ")
    let root_opts = (cli-root-flags | each { |f| flag-spellings $f } | flatten | str join " ")
    let branches = ($table | each { |c|
        let opts = ($c.flags | each { |f| flag-spellings $f } | flatten | str join " ")
        let kinds = ($c.positionals | each { |p| completion-kind $c.command $p })
        let shells = ($COMPLETION_SHELLS | str join " ")
        let scope_flags = ($c.flags | where { |f| (flag-completion-kind $c.command $f.long) == "scopes" } | each { |f| flag-spellings $f } | flatten)
        let scope_guard = if ($scope_flags | is-not-empty) {
            let cond = ($scope_flags | each { |sp| $DQ + "$prev" + $DQ + " == " + $DQ + $sp + $DQ } | str join " || ")
            "            if [[ " + $cond + " ]]; then\n                COMPREPLY=($(compgen -W " + $DQ + "$(ygg __complete scopes 2>/dev/null)" + $DQ + " -- " + $DQ + "$cur" + $DQ + "))\n                return 0\n            fi\n"
        } else { "" }
        let body = if ("shells" in $kinds) {
            "            COMPREPLY=($(compgen -W " + $DQ  + $shells  + $DQ + " -- " + $DQ + "$cur" + $DQ + "))"
        } else if ("path" in $kinds) {
            $scope_guard + "            if [[ " + $DQ + "$cur" + $DQ + " == -* ]]; then\n                COMPREPLY=($(compgen -W " + $DQ  + $opts  + $DQ + " -- " + $DQ + "$cur" + $DQ + "))\n            else\n                _filedir\n            fi"
        } else if ("modules" in $kinds) {
            $scope_guard + "            if [[ " + $DQ + "$cur" + $DQ + " == -* ]]; then\n                COMPREPLY=($(compgen -W " + $DQ  + $opts  + $DQ + " -- " + $DQ + "$cur" + $DQ + "))\n            else\n                COMPREPLY=($(compgen -W " + $DQ + "$(ygg __complete modules 2>/dev/null)" + $DQ + " -- " + $DQ + "$cur" + $DQ + "))\n            fi"
        } else {
            $scope_guard + "            local opts=" + $DQ  + $opts  + $DQ + "\n            COMPREPLY=($(compgen -W " + $DQ + "$opts" + $DQ + " -- " + $DQ + "$cur" + $DQ + "))"
        }
        "        " + $c.command + ")\n" + $body + "\n            ;;"
    } | str join "\n")
    let head = "# Bash completion for ygg (generated from the CLI signatures)\n\n_ygg() {\n    local cur prev words cword\n    _init_completion -s || return\n\n    local commands=" + $DQ  + $names  + $DQ + "\n\n    if [[ $cword -eq 1 ]]; then\n        COMPREPLY=($(compgen -W " + $DQ + "$commands " + $root_opts  + $DQ + " -- " + $DQ + "$cur" + $DQ + "))\n        return 0\n    fi\n\n    case " + $DQ + "${words[1]}" + $DQ + " in\n"
    let tail = "\n        *)\n            ;;\n    esac\n}\n\ncomplete -F _ygg ygg"
    $head + $branches + $tail
}

# Fish: escape text for use inside '...'
export def fish-escape [text: string]: nothing -> string {
    $text | str replace --all '\' '\\' | str replace --all "'" "\\'"
}

export def generate-completions-fish []: nothing -> string {
    let table = (cli-signature-table)
    let header = r#'
# Fish completion for ygg (generated from the CLI signatures)

function __fish_ygg_needs_command
    set -l cmd (commandline -opc)
    if test (count $cmd) -eq 1
        return 0
    end
    return 1
end

function __fish_ygg_using_subcommand -a sub
    set -l cmd (commandline -opc)
    if test (count $cmd) -gt 1
        if test $cmd[2] = $sub
            return 0
        end
    end
    return 1
end

complete -c ygg -f
'# | str trim --left
    let flag_args = { |cmd, f|
        let s = if ($f.short != "") { " -s " + $f.short } else { "" }
        let r = if $f.takes_value { " -r" } else { "" }
        let a = match (flag-completion-kind $cmd $f.long) {
            "modules" => (" -a " + $DQ + "(ygg __complete modules 2>/dev/null)" + $DQ)
            "scopes" => (" -a " + $DQ + "(ygg __complete scopes 2>/dev/null)" + $DQ)
            _ => ""
        }
        " -l " + $f.long + $s + $r + $a + " -d '" + (fish-escape $f.description) + "'"
    }
    let root = (cli-root-flags | each { |f| "complete -c ygg" + (do $flag_args "" $f) } | str join "\n")
    let subs = ($table | each { |c| "complete -c ygg -n " + $DQ + "__fish_ygg_needs_command" + $DQ + " -a " + $c.command + " -d '" + (fish-escape $c.description) + "'" } | str join "\n")
    let per_cmd = ($table | each { |c|
        let cond = " -n " + $DQ + "__fish_ygg_using_subcommand " + $c.command  + $DQ
        let flags = ($c.flags | each { |f| "complete -c ygg" + $cond + (do $flag_args $c.command $f) })
        let pos = ($c.positionals | each { |p|
            match (completion-kind $c.command $p) {
                "shells" => [("complete -c ygg" + $cond + " -a " + $DQ  + ($COMPLETION_SHELLS | str join " ")  + $DQ + " -d " + $DQ + "Shell" + $DQ)]
                "modules" => [("complete -c ygg" + $cond + " -a " + $DQ + "(ygg __complete modules 2>/dev/null)" + $DQ + " -d " + $DQ + "Module" + $DQ)]
                _ => []
            }
        } | flatten)
        $flags | append $pos | str join "\n"
    } | where { |b| $b != "" } | str join "\n\n")
    $header + "\n# General options\n" + $root + "\n\n# Subcommands\n" + $subs + "\n\n# Subcommand flags and arguments\n" + $per_cmd
}

# PowerShell: escape text for use inside '...'
export def ps1-escape [text: string]: nothing -> string {
    $text | str replace --all "'" "''"
}

export def generate-completions-ps1 []: nothing -> string {
    let table = (cli-signature-table)
    let subs = ($table | each { |c| "        '" + $c.command + "' = '" + (ps1-escape $c.description) + "'" } | str join "\n")
    # Flags are pair arrays, not hashtable keys: PowerShell hashtable keys are case-insensitive and
    # `-s` / `-S` (add: --scope / --skip-packages) would collide.
    let flags = ($table | each { |c|
        let entries = ($c.flags | each { |f|
            let d = (ps1-escape $f.description)
            flag-spellings $f | each { |sp| "            [pscustomobject]@{ N = '" + $sp + "'; D = '" + $d + "' }" }
        } | flatten)
        if ($entries | is-empty) {
            "        '" + $c.command + "' = @()"
        } else {
            "        '" + $c.command + "' = @(\n" + ($entries | str join ",\n") + "\n        )"
        }
    } | str join "\n")
    let values = ($table | each { |c|
        if ($c.positionals | any { |p| (completion-kind $c.command $p) == "shells" }) {
            [("        '" + $c.command + "' = @(" + ($COMPLETION_SHELLS | each { |s| "'" + $s + "'" } | str join ", ") + ")")]
        } else { [] }
    } | flatten | str join "\n")
    let dynamic_pos = ($table | each { |c|
        let kind = ($c.positionals | each { |p| completion-kind $c.command $p } | where { |k| $k in ["modules", "scopes"] } | get -o 0 | default "")
        if ($kind != "") {
            [("        '" + $c.command + "' = '" + $kind + "'")]
        } else { [] }
    } | flatten | str join "\n")
    let dynamic_flags = ($table | each { |c|
        $c.flags | each { |f|
            let kind = (flag-completion-kind $c.command $f.long)
            if ($kind in ["modules", "scopes"]) {
                flag-spellings $f | each { |sp| "        [pscustomobject]@{ Cmd = '" + $c.command + "'; Flag = '" + $sp + "'; Kind = '" + $kind + "' }" }
            } else { [] }
        } | flatten
    } | flatten | str join ",\n")
    let head = "# PowerShell completion for ygg (generated from the CLI signatures)\n\nRegister-ArgumentCompleter -Native -CommandName 'ygg' -ScriptBlock {\n    param($wordToComplete, $commandAst, $cursorPosition)\n\n    $subcommands = [ordered]@{\n"
    let mid1 = "\n    }\n\n    $flags = @{\n"
    let mid2 = "\n    }\n\n    $values = @{\n"
    let mid3 = "\n    }\n\n    $dynamic = @{\n"
    let mid4 = "\n    }\n\n    $flagDynamic = @(\n"
    let tail = r#'
    )

    $elements = $commandAst.CommandElements
    if ($elements.Count -le 2) {
        $subcommands.GetEnumerator() | Where-Object { $_.Key -like "$wordToComplete*" } | ForEach-Object {
            [System.Management.Automation.CompletionResult]::new($_.Key, $_.Key, 'Command', $_.Value)
        }
        return
    }

    $subcmd = $elements[1].Value
    $prev = if ($wordToComplete -ne '' -and $elements.Count -ge 2) {
        $elements[$elements.Count - 2].Value
    } elseif ($wordToComplete -eq '' -and $elements.Count -ge 1) {
        $elements[$elements.Count - 1].Value
    } else {
        ''
    }

    $flagMatch = $flagDynamic | Where-Object { $_.Cmd -eq $subcmd -and $_.Flag -ceq $prev } | Select-Object -First 1
    if ($null -ne $flagMatch) {
        try {
            @(& ygg __complete $flagMatch.Kind 2>$null) | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
                [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
            }
        } catch {}
        return
    }

    $candidates = @()
    if ($flags.ContainsKey($subcmd)) {
        $candidates += $flags[$subcmd]
    }
    if ($values.ContainsKey($subcmd)) {
        foreach ($v in $values[$subcmd]) { $candidates += [pscustomobject]@{ N = $v; D = $v } }
    }

    $candidates | Where-Object { $_.N -like "$wordToComplete*" } | ForEach-Object {
        [System.Management.Automation.CompletionResult]::new($_.N, $_.N, 'ParameterName', $_.D)
    }

    if (-not $wordToComplete.StartsWith('-') -and $dynamic.ContainsKey($subcmd)) {
        try {
            @(& ygg __complete $dynamic[$subcmd] 2>$null) | Where-Object { $_ -like "$wordToComplete*" } | ForEach-Object {
                [System.Management.Automation.CompletionResult]::new($_, $_, 'ParameterValue', $_)
            }
        } catch {}
    }
}'#
    $head + $subs + $mid1 + $flags + $mid2 + $values + $mid3 + $dynamic_pos + $mid4 + $dynamic_flags + $tail
}

# Build a carapace-spec YAML completion file from the RFC-052 CLI signature table
export def generate-completions-carapace []: nothing -> string {
    let format_flags = { |rows|
        $rows | sort-by long | reduce --fold {} { |f, acc|
            let eq = if $f.takes_value { "=" } else { "" }
            let key = if ($f.short != "") {
                "-" + $f.short + ", --" + $f.long + $eq
            } else {
                "--" + $f.long + $eq
            }
            $acc | insert $key $f.description
        }
    }
    let root_flags = (do $format_flags (cli-root-flags))
    let commands = (cli-signature-table | sort-by command | each { |c|
        let flags = (do $format_flags $c.flags)
        let flag_comp = ($c.flags | sort-by long | reduce --fold {} { |f, acc|
            if not $f.takes_value {
                $acc
            } else {
                let actions = match (flag-completion-kind $c.command $f.long) {
                    "modules" => ["$(ygg __complete modules)"]
                    "scopes" => ["$uniquelist(,)", "$(ygg __complete scopes)"]
                    "pkg-managers" => (["$uniquelist(,)"] | append $KNOWN_PKG_MANAGERS)
                    _ => []
                }
                if ($actions | is-empty) {
                    $acc
                } else {
                    $acc | insert $f.long $actions
                }
            }
        })
        let pos_comp = ($c.positionals | each { |p|
            match (completion-kind $c.command $p) {
                "modules" => ["$(ygg __complete modules)"]
                "shells" => $COMPLETION_SHELLS
                "path" => ["$files"]
                _ => []
            }
        })
        let has_pos_comp = ($pos_comp | any { |items| $items | is-not-empty })
        let comp = (
            {}
            | if ($flag_comp | is-not-empty) { insert flag $flag_comp } else { $in }
            | if $has_pos_comp { insert positional $pos_comp } else { $in }
        )
        { name: $c.command, description: $c.description }
        | if ($flags | is-not-empty) { insert flags $flags } else { $in }
        | if ($comp | is-not-empty) { insert completion $comp } else { $in }
    })
    let spec = {
        name: "ygg"
        description: "Minimalist cross-platform modular configuration manager"
        flags: $root_flags
        commands: $commands
    }
    "# yaml-language-server: $schema=https://carapace.sh/schemas/command.json\n" + ($spec | to yaml | str trim --right)
}
