# src/engine.nu
# The ygg engine checkout itself: version, release channels and self-update

use progress.nu [progress-step]

const STABLE_TAG = '^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)$'
const SEMVER_RE = '^v?(?<major>0|[1-9]\d*)\.(?<minor>0|[1-9]\d*)\.(?<patch>0|[1-9]\d*)(?:-(?<pre>[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?$'
const CHANNELS = ["stable", "main"]
const ENGINE_YGG_BIN = (path self | path dirname | path join ".." "bin" "ygg.nu")

# Parse a SemVer 2.0.0 string (optional leading `v` and build metadata `+...`).
export def parse-semver [v: string]: nothing -> record<valid: bool, raw: string, major: int, minor: int, patch: int, prerelease: string> {
    let raw = ($v | str trim)
    if ($raw == "") {
        return { valid: false, raw: $raw, major: 0, minor: 0, patch: 0, prerelease: "" }
    }
    let m = ($raw | parse --regex $SEMVER_RE)
    if ($m | is-empty) {
        return { valid: false, raw: $raw, major: 0, minor: 0, patch: 0, prerelease: "" }
    }
    let row = ($m | first)
    {
        valid: true,
        raw: $raw,
        major: ($row.major | into int),
        minor: ($row.minor | into int),
        patch: ($row.patch | into int),
        prerelease: ($row.pre? | default "")
    }
}

# Compare two SemVer 2.0.0 strings: returns -1 if a < b, 0 if a == b, 1 if a > b.
export def compare-semver [a: string, b: string]: nothing -> int {
    let pa = (parse-semver $a)
    let pb = (parse-semver $b)
    if not $pa.valid {
        error make { msg: $"Invalid semver '($a)'" }
    }
    if not $pb.valid {
        error make { msg: $"Invalid semver '($b)'" }
    }
    if $pa.major != $pb.major {
        return (if $pa.major < $pb.major { -1 } else { 1 })
    }
    if $pa.minor != $pb.minor {
        return (if $pa.minor < $pb.minor { -1 } else { 1 })
    }
    if $pa.patch != $pb.patch {
        return (if $pa.patch < $pb.patch { -1 } else { 1 })
    }
    if $pa.prerelease == $pb.prerelease {
        return 0
    }
    if $pa.prerelease == "" { return 1 }
    if $pb.prerelease == "" { return (-1) }

    let ia = ($pa.prerelease | split row ".")
    let ib = ($pb.prerelease | split row ".")
    let n = ([$ia, $ib] | each { |x| $x | length } | math min)
    for i in 0..<$n {
        let xa = ($ia | get $i)
        let xb = ($ib | get $i)
        if $xa == $xb { continue }
        let na = ($xa =~ '^[0-9]+$')
        let nb = ($xb =~ '^[0-9]+$')
        if $na and $nb {
            let va = ($xa | into int)
            let vb = ($xb | into int)
            return (if $va < $vb { -1 } else { 1 })
        } else if $na {
            return (-1)
        } else if $nb {
            return 1
        } else {
            return (if $xa < $xb { -1 } else { 1 })
        }
    }
    if ($ia | length) < ($ib | length) { -1 } else { 1 }
}

# Current running ygg engine version (mockable via YGG_MOCK_ENGINE_VERSION).
export def current-engine-version []: nothing -> string {
    let mock = ($env.YGG_MOCK_ENGINE_VERSION? | default "" | str trim)
    if ($mock != "") {
        return $mock
    }
    read-ygg-version $ENGINE_YGG_BIN
}

# Verify that running ygg version satisfies a module's optional `min_ygg` constraint.
export def check-min-ygg [
    min_ygg: string,
    current: string = ""
]: nothing -> record<ok: bool, reason: string, current: string, required: string> {
    let req = ($min_ygg | str trim)
    let cur = (if ($current | str trim) != "" { $current | str trim } else { current-engine-version })
    if ($req == "") {
        return { ok: true, reason: "", current: $cur, required: "" }
    }
    if not (parse-semver $req).valid {
        return { ok: false, reason: "invalid_min_ygg", current: $cur, required: $req }
    }
    if not (parse-semver $cur).valid {
        return { ok: true, reason: "", current: $cur, required: $req }
    }
    if (compare-semver $cur $req) < 0 {
        return { ok: false, reason: "incompatible_ygg_version", current: $cur, required: $req }
    }
    { ok: true, reason: "", current: $cur, required: $req }
}

# Version from `const YGG_VERSION = "..."` in bin/ygg.nu (the single source of truth)
export def read-ygg-version [file: string]: nothing -> string {
    let m = (open --raw $file | parse --regex '(?m)^const YGG_VERSION = "(?<v>[^"]+)"')
    if ($m | is-empty) {
        error make { msg: $"YGG_VERSION constant not found in '($file)'" }
    }
    $m | first | get v
}

# Highest stable v<major>.<minor>.<patch> tag (pre-releases excluded), "" when there is none
export def latest-stable-tag [tags: list<string>]: nothing -> string {
    let stable = ($tags
        | each { |t| $t | str trim }
        | where { |t| $t =~ $STABLE_TAG }
        | each { |t|
            let p = ($t | str substring 1.. | split row "." | each { |n| $n | into int })
            { tag: $t, major: $p.0, minor: $p.1, patch: $p.2 }
        })
    if ($stable | is-empty) {
        return ""
    }
    $stable | sort-by major minor patch | last | get tag
}

# Tag names from `git ls-remote --tags --refs` output
export def parse-remote-tags [output: string]: nothing -> list<string> {
    $output | lines | each { |l| $l | parse --regex 'refs/tags/(?<t>\S+)$' | get -o t.0 } | compact
}

def git-out [dir: string, ...args: string]: nothing -> record {
    ^git -C $dir ...$args | complete
}

def engine-version-or-unknown [engine_dir: string]: nothing -> string {
    try { read-ygg-version ($engine_dir | path join "bin" "ygg.nu") } catch { "unknown" }
}

def assert-engine-checkout [engine_dir: string]: nothing -> nothing {
    if not (($engine_dir | path join ".git") | path exists) {
        error make { msg: $"ygg engine at '($engine_dir)' is not a git checkout; reinstall it with scripts/install.sh or scripts/install.ps1" }
    }
}

# Latest stable release on the remote vs the installed version, without touching the checkout
export def engine-check-update [engine_dir: string]: nothing -> record<current: string, latest: string, update_available: bool> {
    assert-engine-checkout $engine_dir
    let res = (git-out $engine_dir "ls-remote" "--tags" "--refs" "origin" "v*")
    if $res.exit_code != 0 {
        error make { msg: $"cannot list remote tags: ($res.stderr | str trim)" }
    }
    let current = (engine-version-or-unknown $engine_dir)
    let tag = (latest-stable-tag (parse-remote-tags $res.stdout))
    let latest = if $tag == "" { "" } else { $tag | str substring 1.. }
    { current: $current, latest: $latest, update_available: (($latest != "") and ($latest != $current)) }
}

# Move the engine checkout to the latest stable tag (default) or to the tip of `main`.
# Refuses a checkout with uncommitted changes to tracked files and never rewrites local history.
export def engine-self-update [
    engine_dir: string,
    --channel: string = "stable" # stable: latest v<semver> tag; main: tip of origin/main
]: nothing -> record<status: string, channel: string, ref: string, from: string, to: string> {
    if $channel not-in $CHANNELS {
        error make { msg: $"unknown channel '($channel)'; expected one of: ($CHANNELS | str join ', ')" }
    }
    assert-engine-checkout $engine_dir

    let st = (git-out $engine_dir "status" "--porcelain" "--untracked-files=no")
    if $st.exit_code != 0 {
        error make { msg: $"cannot read git status of the engine: ($st.stderr | str trim)" }
    }
    if ($st.stdout | str trim) != "" {
        error make { msg: $"engine checkout '($engine_dir)' has uncommitted changes; commit or stash them first" }
    }

    let from = (engine-version-or-unknown $engine_dir)
    let head_before = ((git-out $engine_dir "rev-parse" "HEAD").stdout | str trim)

    progress-step "engine" "fetching releases"
    let fetch = (git-out $engine_dir "fetch" "--quiet" "--tags" "--force" "origin")
    if $fetch.exit_code != 0 {
        error make { msg: $"git fetch failed: ($fetch.stderr | str trim)" }
    }

    let ref = if $channel == "stable" {
        let tag = (latest-stable-tag ((git-out $engine_dir "tag" "--list" "v*").stdout | lines))
        if $tag == "" {
            error make { msg: "no stable release tags found on origin; use --channel main" }
        }
        let target = ((git-out $engine_dir "rev-parse" $"($tag)^{commit}").stdout | str trim)
        let branch = ((git-out $engine_dir "branch" "--show-current").stdout | str trim)
        if ($target != $head_before) or ($branch != "") {
            let co = (git-out $engine_dir "-c" "advice.detachedHead=false" "checkout" "--quiet" "--detach" $tag)
            if $co.exit_code != 0 {
                error make { msg: $"cannot check out ($tag): ($co.stderr | str trim)" }
            }
        }
        $tag
    } else {
        let has_main = ((git-out $engine_dir "rev-parse" "--verify" "--quiet" "refs/heads/main").exit_code == 0)
        let co = if $has_main {
            git-out $engine_dir "checkout" "--quiet" "main"
        } else {
            git-out $engine_dir "checkout" "--quiet" "-b" "main" "--track" "origin/main"
        }
        if $co.exit_code != 0 {
            error make { msg: $"cannot check out main: ($co.stderr | str trim)" }
        }
        let ff = (git-out $engine_dir "merge" "--quiet" "--ff-only" "origin/main")
        if $ff.exit_code != 0 {
            error make { msg: $"local main has diverged from origin/main; resolve it manually: ($ff.stderr | str trim)" }
        }
        "main"
    }

    let head_after = ((git-out $engine_dir "rev-parse" "HEAD").stdout | str trim)
    {
        status: (if $head_after == $head_before { "up_to_date" } else { "updated" })
        channel: $channel
        ref: $ref
        from: $from
        to: (engine-version-or-unknown $engine_dir)
    }
}
