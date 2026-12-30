# src/sdk/setup_helpers.nu
# Small helpers for setup.nu scripts: context, GitHub release assets, lines in a config section.

use ../state.nu [expand-target-path, get-ygg-home]
use ../link/backup.nu [backup-with-notice]
use archive.nu [fetch-archive]

const ARCHIVE_NAME_REGEX = '(?i)\.(tar\.gz|tgz|tar\.xz|txz|tar\.bz2|tbz2|tar|zip)$'

def env-flag [value: any]: nothing -> bool {
    ($value | default "" | into string | str lowercase) in ["true", "1"]
}

# Typed view of the YGG_* variables passed to setup.nu.
export def ygg-context []: nothing -> record<dry_run: bool, sandbox: string, force: bool, scopes: list<string>, module_dir: string, ygg_home: string> {
    let raw_scopes = ($env.YGG_SCOPES? | default "")
    {
        dry_run: (env-flag $env.YGG_DRY_RUN?)
        sandbox: ($env.YGG_SANDBOX? | default "")
        force: (env-flag $env.YGG_FORCE?)
        scopes: (if $raw_scopes == "" { [] } else { $raw_scopes | from json })
        module_dir: ($env.YGG_MODULE_DIR? | default "")
        ygg_home: ($env.YGG_HOME? | default "")
    }
}

# Release metadata from the GitHub API, or from the YGG_MOCK_GITHUB_RELEASE file.
def read-release [repo: string, tag: string]: nothing -> record {
    let mock = ($env.YGG_MOCK_GITHUB_RELEASE? | default "")
    if $mock != "" {
        return (open --raw $mock | from json)
    }
    let suffix = if $tag == "" { "latest" } else { $"tags/($tag | url encode)" }
    let url = $"https://api.github.com/repos/($repo)/releases/($suffix)"
    let token = ($env.GITHUB_TOKEN? | default "")
    # The token goes only into the header and never into messages
    let headers = if $token == "" { {} } else { { Authorization: $"Bearer ($token)" } }
    let resp = (http get --raw --full --allow-errors --max-time 60sec --headers $headers $url)
    if $resp.status != 200 {
        error make { msg: $"fetch-github-release: request for '($repo)' failed: HTTP ($resp.status) \(check the repo and --tag; set GITHUB_TOKEN if rate limited\)" }
    }
    $resp.body | from json
}

# Download a release asset (http, https or file://) to a file; returns whether the file changed.
# A differing file already there is backed up first, an identical one is left untouched.
def download-asset [url: string, file: string]: nothing -> bool {
    let tmp = $"($file).tmp.(random chars --length 8)"
    try {
        if ($url | str starts-with "file://") {
            let path = ($url | str substring 7.. | url decode | str replace --regex '^/([A-Za-z]:)' '$1')
            open --raw $path | save --raw -f $tmp
        } else {
            let resp = (http get --raw --full --allow-errors --max-time 120sec $url)
            if $resp.status != 200 {
                error make { msg: $"fetch-github-release: failed to download '($url)': HTTP ($resp.status)" }
            }
            $resp.body | save --raw -f $tmp
        }
        let same = (($file | path expand | path type | default "") == "file") and ((open --raw $file | hash sha256) == (open --raw $tmp | hash sha256))
        if $same {
            rm -f $tmp
        } else {
            if ($file | path type) != null {
                backup-with-notice (get-ygg-home) $file | ignore
            }
            mv $tmp $file
        }
        not $same
    } catch { |err|
        if (($tmp | path type) != null) { try { rm -f $tmp } catch { } }
        error make { msg: $err.msg }
    }
}

# Marker of one (repo, pattern) pair installed into dest.
def release-marker-path [dest: string, repo: string, pattern: string]: nothing -> string {
    let id = ($"($repo)\n($pattern)" | hash sha256 | str substring 0..<12)
    $dest | path join $".ygg-release-($id).json"
}

# Marker content if what it describes is still present in dest, otherwise null.
def installed-release [dest: string, marker: string]: nothing -> any {
    if ($marker | path type) != "file" { return null }
    let info = (try { open --raw $marker | from json } catch { null })
    if $info == null { return null }
    let present = if ($info.asset =~ $ARCHIVE_NAME_REGEX) {
        let version_file = ($dest | path join ".version")
        (($version_file | path type) == "file") and ((open --raw $version_file | str trim) == $info.tag)
    } else {
        ($dest | path join $info.asset | path type) == "file"
    }
    if $present { $info } else { null }
}

# Extract an archive asset into dest. fetch-archive replaces dest and deletes what was there,
# so a non-empty dest is moved to $YGG_HOME/.state/backups first and moved back on failure.
def extract-with-backup [url: string, target: string, version: string]: nothing -> nothing {
    let kind = ($target | path type | default "")
    let keep = $kind != "" and ($kind != "dir" or (ls -a $target | is-not-empty))
    let bkp = if $keep { backup-with-notice (get-ygg-home) $target } else { "" }
    try {
        # --force: the release marker already decided that dest is stale
        fetch-archive $url $target --version $version --force
    } catch { |err|
        if $bkp != "" and ($target | path type) == null {
            mv $bkp $target
        }
        error make { msg: $err.msg }
    }
}

# Download exactly one asset of a GitHub release into dest; archives are extracted by fetch-archive.
# An archive asset replaces dest: previous content is kept in $YGG_HOME/.state/backups.
# With --tag an already installed asset is reported without any network request.
export def fetch-github-release [
    repo: string,               # owner/name
    --asset-pattern: string,    # regex matching exactly one asset name
    --dest: string,             # destination directory (an archive asset replaces it, old content is backed up)
    --tag: string = ""          # pinned release tag; latest release if empty
]: nothing -> record<tag: string, asset: string, changed: bool> {
    if not ($repo =~ '^[\w.-]+/[\w.-]+$') {
        error make { msg: $"fetch-github-release: invalid repo '($repo)' \(expected owner/name\)" }
    }
    if ($asset_pattern | default "") == "" or ($dest | default "") == "" {
        error make { msg: "fetch-github-release: --asset-pattern and --dest are required" }
    }
    let target = (expand-target-path $dest | path expand -n)
    if (env-flag $env.YGG_DRY_RUN?) {
        print $"[ygg] dry-run: fetch-github-release would fetch '($repo)' asset '($asset_pattern)' to '($target)'"
        return { tag: $tag, asset: "", changed: false }
    }

    let marker = (release-marker-path $target $repo $asset_pattern)
    let installed = if (env-flag $env.YGG_FORCE?) { null } else { installed-release $target $marker }
    if $installed != null and $installed.tag == $tag {
        return { tag: $tag, asset: $installed.asset, changed: false }
    }

    let release = (read-release $repo $tag)
    let resolved = $release.tag_name
    let assets = ($release.assets? | default [])
    let matches = ($assets | where { |a| $a.name =~ $asset_pattern })
    if ($matches | length) != 1 {
        let listed = if ($matches | is-empty) { $assets } else { $matches }
        let names = ($listed | each { |a| $a.name } | str join ", ")
        error make { msg: $"fetch-github-release: pattern '($asset_pattern)' matched ($matches | length) assets in '($repo)' ($resolved), expected exactly one; assets: ($names)" }
    }
    let asset = ($matches | first)
    let name = $asset.name
    if ($name =~ '[/\\]') or ($name in ["", ".", ".."]) {
        error make { msg: $"fetch-github-release: unsafe asset name '($name)' in '($repo)'" }
    }
    if $installed != null and $installed.tag == $resolved and $installed.asset == $name {
        return { tag: $resolved, asset: $name, changed: false }
    }

    let changed = if ($name =~ $ARCHIVE_NAME_REGEX) {
        extract-with-backup $asset.browser_download_url $target $resolved
        true
    } else {
        mkdir $target
        download-asset $asset.browser_download_url ($target | path join $name)
    }
    { tag: $resolved, asset: $name } | to json | save -f $marker
    { tag: $resolved, asset: $name, changed: $changed }
}

# Add missing lines to the section that starts with the header line; returns whether the file changed.
# The file is rewritten in place, so its mode, ACL and line endings survive and a link stays a link.
export def ensure-file-lines [
    path: string,
    --header: string,           # section header line, e.g. "[core]"
    --lines: list<string>       # lines that must be present in the section
]: nothing -> bool {
    if ($header | default "" | str trim) == "" {
        error make { msg: "ensure-file-lines: --header is required" }
    }
    if (($lines | default []) | any { |l| $l =~ '[\r\n]' }) or ($header =~ '[\r\n]') {
        error make { msg: $"ensure-file-lines: header and lines for '($path)' must not contain line breaks" }
    }
    let file = (expand-target-path $path)
    let kind = ($file | path expand | path type | default "")
    if $kind == "dir" {
        error make { msg: $"ensure-file-lines: '($path)' is a directory" }
    }
    let content = if $kind == "file" { open --raw $file } else { "" }
    if ($content | describe) != "string" {
        error make { msg: $"ensure-file-lines: '($path)' is not a UTF-8 text file" }
    }

    let cr = if ($content | str contains "\r\n") { "\r" } else { "" }
    let eol = $cr + "\n"
    # Parts keep their trailing "\r", so untouched lines are written back byte for byte
    let parts = if $content == "" { [] } else { $content | split row "\n" }
    let clean = ($parts | each { |l| $l | str replace --regex '^\x{FEFF}' '' | str trim --right })
    # A section header may carry a trailing comment: "[core] # note"
    let comment = '^(\s*\[[^\]]*\]+)\s*[#;].*$'
    let wanted = ($header | str trim --right | str replace --regex $comment '$1')
    let start = ($clean | enumerate | where { |e| ($e.item | str replace --regex $comment '$1') == $wanted } | get -o 0.index)

    let body = if $start == null {
        []
    } else {
        $clean | skip ($start + 1) | take while { |l| not ($l =~ '^\s*\[[^\]]*\]+\s*([#;].*)?$') }
    }
    let missing = ($lines | default [] | where { |l| ($l | str trim --right) not-in $body } | uniq)
    if ($missing | is-empty) { return false }

    let updated = if $start == null {
        let head = if $content == "" or ($content | str ends-with "\n") { $content } else { $content + $eol }
        $head + (([$header] ++ $missing) | str join $eol) + $eol
    } else {
        # Insert after the last non-blank line of the section, before the separator blank lines
        let filled = ($body | enumerate | where { |e| $e.item != "" })
        let at = $start + 1 + (if ($filled | is-empty) { 0 } else { ($filled | last).index + 1 })
        let before = ($parts | take $at)
        let after = ($parts | skip $at)
        if ($after | is-empty) {
            # The file does not end with a newline: keep it that way
            ($before | str join "\n") + $eol + ($missing | str join $eol)
        } else {
            ($before ++ ($missing | each { |l| $l + $cr }) ++ $after) | str join "\n"
        }
    }

    if not (env-flag $env.YGG_DRY_RUN?) {
        mkdir ($file | path dirname)
        $updated | save --raw -f $file
    }
    true
}
