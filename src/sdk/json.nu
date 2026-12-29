# src/sdk/json.nu
# Deep JSON fragment merge with atomic private writes.

use ../state.nu [expand-target-path, stage-atomic-file]
use ../link.nu [is-link-or-junction, remove-link-only]
use fs.nu [is-path-absolute]

# Merge a JSON fragment into destination JSON file, preserving existing host keys and removing old symlinks.
export def merge-json [
    src_fragment: string,
    dest_json: string,
    --mode: string = "0600"
]: nothing -> nothing {
    # 1. Resolve source fragment
    let src_path = if (is-path-absolute $src_fragment) {
        $src_fragment
    } else {
        let mod_dir = ($env.YGG_MODULE_DIR? | default ".")
        ($mod_dir | path join $src_fragment)
    }

    let fragment = if ($src_path | path exists) {
        open $src_path
    } else {
        try {
            $src_fragment | from json
        } catch {
            error make { msg: $"Fragment file '($src_path)' does not exist and argument is not valid JSON" }
        }
    }

    if not (($fragment | describe) starts-with "record") {
        error make { msg: $"Source fragment '($src_fragment)' is not a JSON object/record" }
    }

    # 2. Resolve destination path with sandbox / token expansion
    let dest = (expand-target-path $dest_json)
    let dest_dir = ($dest | path dirname)

    # 3. Read existing JSON before making any changes
    mut existing_record = {}
    let is_link = (is-link-or-junction $dest)

    if ($dest | path exists) {
        let raw = (open --raw $dest)
        let trimmed = ($raw | str trim)
        if ($trimmed != "") {
            let parsed = (try {
                $raw | from json
            } catch {
                error make { msg: $"Destination file '($dest)' contains invalid JSON" }
            })
            if not (($parsed | describe) starts-with "record") {
                error make { msg: $"Destination file '($dest)' JSON is not an object/record" }
            }
            $existing_record = $parsed
        }
    } else if $is_link {
        # Dangling symlink produces empty record {}
        $existing_record = {}
    } else {
        # Missing destination produces empty record {}
        $existing_record = {}
    }

    let is_dry = (($env.YGG_DRY_RUN? | default "false") == "true")
    if $is_dry {
        print $"[ygg] dry-run: merge-json would write '($dest)'"
        return
    }

    if not ($dest_dir | path exists) {
        mkdir $dest_dir
    }

    # 4. Merge deep: existing host data + declarative module fragment
    let merged = ($existing_record | merge deep $fragment)

    # 5. Atomic write: create & restrict tmp file in same directory before writing content, then mv -f
    let tmp_file = (stage-atomic-file $dest ($merged | to json --indent 2) --private=($mode == "0600") --mode=$mode)
    try {
        if $is_link {
            remove-link-only $dest
        }
        mv -f $tmp_file $dest
    } catch { |err|
        if (($tmp_file | path type) != null) {
            try { rm -f $tmp_file } catch { }
        }
        error make { msg: $err.msg }
    }
}
