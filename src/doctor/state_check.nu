# src/doctor/state_check.nu
# Yggdrasil configuration manager — `ygg doctor` findings about state.json itself (#86). Read-only.

use ../types.nu DoctorFinding
use ../state.nu [inspect-state-file]

export def check-state-file [ygg_home: string]: nothing -> list<DoctorFinding> {
    let state_file = ($ygg_home | path join ".state" "state.json")
    let { status: $status, version: $version, detail: $detail } = (inspect-state-file $ygg_home)
    match $status {
        "corrupt" => [{
            check: "state_corrupt", severity: "error", target: $state_file,
            detail: $"state.json cannot be read: ($detail)",
            fix: $"restore '($state_file).bak' over state.json, or delete state.json"
        }],
        "newer" => [{
            check: "state_schema_newer", severity: "error", target: $state_file,
            detail: $"state.json has schema_version ($version), created by a newer ygg",
            fix: "ygg self-update"
        }],
        "outdated" => [{
            check: "state_schema_outdated", severity: "warn", target: $state_file,
            detail: $"state.json has the older schema_version ($version)",
            fix: "ygg apply (migrates state.json, keeping state.json.bak)"
        }],
        _ => []
    }
}
