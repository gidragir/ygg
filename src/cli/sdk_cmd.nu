# src/cli/sdk_cmd.nu
# CLI handlers for SDK subcommands (for setup.nu scripts)

use ../sdk.nu [onchange, merge-json, export-secrets, safe-link, fetch-archive]

export def cmd-onchange [
    key: string,
    watch: string,
    cmd: string,
    --target: string = ""
]: nothing -> any {
    let globs = ($watch | split row "," | each { |g| $g | str trim } | where { |g| $g != "" })
    onchange $key $globs { ^nu -c $cmd } --target=$target
}

export def cmd-merge-json [
    src_fragment: string,
    dest_json: string,
    --mode: string = "0600"
]: nothing -> any {
    merge-json $src_fragment $dest_json --mode=$mode
}

export def cmd-export-secrets [
    dest_dotenv: string,
    --keys: string = ""
]: nothing -> any {
    let key_list = if ($keys != "") {
        ($keys | split row "," | each { |k| $k | str trim } | where { |k| $k != "" })
    } else {
        []
    }
    export-secrets $dest_dotenv --keys=$key_list
}

export def cmd-safe-link [src: string, dest: string]: nothing -> any {
    safe-link $src $dest
}

export def cmd-fetch-archive [
    url: string,
    dest: string,
    --version: string = "",
    --sha256: string = "",
    --subpath: string = "",
    --force,
    --dry-run
]: nothing -> any {
    fetch-archive $url $dest --version=$version --sha256=$sha256 --subpath=$subpath --force=$force --dry-run=$dry_run
}
