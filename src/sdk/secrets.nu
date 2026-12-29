# src/sdk/secrets.nu
# Secret export helper from $YGG_HOME/secrets.toml to dotenv files.

use ../state.nu [get-ygg-home, expand-target-path, atomic-save]
use ../env.nu [resolve-secret-value]

# Export secrets from $YGG_HOME/secrets.toml to a destination .env file with 0600 permissions.
# NOTE: Uses single quotes (KEY='value') with '\' -> '\\' and '\'' -> '\''.
# Limitation: python-dotenv interpolates ${VAR} even within single quotes; avoid ${...} in secrets or escape if needed.
export def export-secrets [
    dest_dotenv: string,
    --keys: list<string> = []
]: nothing -> nothing {
    let ygg_home = (get-ygg-home)
    let sec_file = ($ygg_home | path join "secrets.toml")

    if not ($sec_file | path exists) {
        if ($keys | is-not-empty) {
            print -e $"[ygg] Warning: export-secrets: secrets.toml not found, missing requested keys: ($keys | str join ', ')"
        }
        return
    }

    let sec_data = (try { open $sec_file } catch { {} })
    let sec_env = if "env" in $sec_data {
        $sec_data.env
    } else {
        $sec_data
    }

    if (not (($sec_env | describe) starts-with "record")) or ($sec_env | is-empty) {
        if ($keys | is-not-empty) {
            print -e $"[ygg] Warning: export-secrets: no secrets available, missing requested keys: ($keys | str join ', ')"
        }
        return
    }

    let available_keys = ($sec_env | columns)
    let target_keys = if ($keys | is-empty) {
        $available_keys
    } else {
        let missing_keys = ($keys | where { |k| (($sec_env | get -o $k | default "") | into string) == "" })
        if ($missing_keys | is-not-empty) {
            print -e $"[ygg] Warning: export-secrets: missing or empty requested keys: ($missing_keys | str join ', ')"
        }
        $keys | where { |k| not ($k in $missing_keys) }
    }

    mut lines: list<string> = []
    for k in $target_keys {
        let raw_val = ($sec_env | get $k | into string)
        let resolved_val = (resolve-secret-value $raw_val)
        let escaped_val = ($resolved_val
            | str replace --all '\' '\\'
            | str replace --all "'" "\\'")
        $lines = ($lines | append $"($k)='($escaped_val)'")
    }

    let dest = (expand-target-path $dest_dotenv)
    let dest_dir = ($dest | path dirname)

    let is_dry = (($env.YGG_DRY_RUN? | default "false") == "true")
    if $is_dry {
        print $"[ygg] dry-run: export-secrets would write '($dest)'"
        return
    }

    if not ($dest_dir | path exists) {
        mkdir $dest_dir
    }

    let content = if ($lines | is-empty) { "" } else { ($lines | str join "\n") + "\n" }
    atomic-save $dest $content --private
}
