# src/doctor/secrets_check.nu
# Yggdrasil configuration manager — `ygg doctor` checks of [secret_files] providers and private
# targets (#85). Read-only: no provider is ever run.

use ../types.nu DoctorFinding

def secret-finding [target: string, detail: string, fix: string]: nothing -> DoctorFinding {
    { check: "secret_file", severity: "error", target: $target, detail: $detail, fix: $fix }
}

# Destinations of every deployed private template and secret file
export def private-state-dests [state: record]: nothing -> list<string> {
    $state.templates? | default {}
    | items { |dest, rec| if ($rec.private? | default false) { $dest } }
    | compact
    | append ($state.secret_files? | default {} | columns)
    | uniq
}

# Provider binaries and key files needed by the [secret_files] of the plan
export def check-secret-files [ygg_home: string, plan: record]: nothing -> list<DoctorFinding> {
    let providers = ($plan.secret_files? | default [] | each { |f| $f.provider? | default "" }
        | where { |p| $p in ["age", "sops"] } | uniq)
    let config = ($plan.secrets_config? | default {})
    mut rows = []
    for p in $providers {
        if (which $p | is-empty) {
            $rows = ($rows | append (secret-finding $p $"($p) is required by [secret_files] but is not found in PATH" $"install ($p)"))
        }
        let setting = if $p == "age" { "age_identity" } else { "sops_age_key_file" }
        let key_file = ($config | get -o $setting | default "")
        if $key_file == "" {
            # sops has its own key lookup rules, age does not
            if $p == "age" {
                $rows = ($rows | append (secret-finding "host.toml" "age identity is not configured" "set [ygg.secrets].age_identity in host.toml or YGG_AGE_IDENTITY"))
            }
        } else if not ($key_file | path exists) {
            $rows = ($rows | append (secret-finding $key_file $"key file of ($p) does not exist" $"restore the key file or fix [ygg.secrets].($setting) in host.toml"))
        }
    }
    $rows
}
