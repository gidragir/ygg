# src/state/schema.nu
# Yggdrasil configuration manager — state.json schema version, defaults & migration checks (#86)
# Read-only: nothing here writes to disk (migrate-state-file lives in io.nu next to save-state).

use ../types.nu STATE_SCHEMA_VERSION

# Empty state of the current schema version
export def default-state []: nothing -> record {
    {
        schema_version: $STATE_SCHEMA_VERSION,
        links: {},
        copies: {},
        hashes: {},
        packages: {},
        acks: {},
        containers: [],
        templates: {},
        secret_files: {}
    }
}

# Bring a loaded state (v0 has no schema_version) to the current schema in memory
export def normalize-state [loaded: record]: nothing -> record {
    default-state | items { |key, fallback|
        let value = if $key == "schema_version" { $fallback } else { $loaded | get -o $key | default $fallback }
        { key: $key, value: $value }
    } | transpose -r -d
}

# Classify .state/state.json: missing | ok | outdated | newer | corrupt. Never fails, never writes.
export def inspect-state-file [ygg_home: string]: nothing -> record<status: string, version: int, detail: string> {
    let state_file = ($ygg_home | path join ".state" "state.json")
    if not ($state_file | path exists) {
        return { status: "missing", version: 0, detail: "" }
    }
    try {
        let val = (open $state_file)
        if not (($val | describe) starts-with "record") {
            return { status: "corrupt", version: 0, detail: "top-level value is not an object" }
        }
        if "schema_version" not-in ($val | columns) {
            return { status: "outdated", version: 0, detail: "" }
        }
        let version = $val.schema_version
        if (($version | describe) != "int") or ($version < 0) {
            return { status: "corrupt", version: 0, detail: "schema_version is not a non-negative integer" }
        }
        let status = if $version > $STATE_SCHEMA_VERSION {
            "newer"
        } else if $version < $STATE_SCHEMA_VERSION {
            "outdated"
        } else {
            "ok"
        }
        { status: $status, version: $version, detail: "" }
    } catch { |e|
        { status: "corrupt", version: 0, detail: $e.msg }
    }
}
