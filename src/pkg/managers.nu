# src/pkg/managers.nu
# Package manager definitions, spec parsers, argv builders, and timeout runner

use ../progress.nu [is-tty-progress, term-columns, read-progress-tail, progress-clear-line, format-progress-line, format-progress-done]

const SPINNER_FRAMES = ["⠋" "⠙" "⠹" "⠸" "⠼" "⠴" "⠦" "⠧" "⠇" "⠏"]

# All package managers supported across ygg target platforms
export const KNOWN_PKG_MANAGERS = ["winget", "scoop", "psgallery", "pacman", "paru", "apt", "dnf", "zypper", "brew", "mise", "cargo", "pnpm", "uv"]

const PS_VER_PART = '[0-9]+(?:\.[0-9]+){0,3}(?:-[A-Za-z0-9][A-Za-z0-9.-]*)?'

# RFC-048: environment forcing non-interactive behaviour of a manager
export def pkg-env [mgr: string]: nothing -> record {
    match $mgr {
        "apt" => { DEBIAN_FRONTEND: "noninteractive" },
        "brew" => { HOMEBREW_NO_AUTO_UPDATE: "1", NONINTERACTIVE: "1" },
        _ => ({})
    }
}

# Executable name used to invoke or check presence of a package manager
export def pkg-bin [mgr: string]: nothing -> string {
    if ($mgr == "psgallery") { "pwsh" } else { $mgr }
}

# Internal helper: whether mock package logging mode is active
export def is-mock-mode []: nothing -> bool {
    ($env.YGG_MOCK_PKG_LOG? | default "") != ""
}

# Internal helper: parse a comma-separated environment variable into trimmed non-empty strings
export def csv-env [name: string]: nothing -> list<string> {
    $env | get -o $name | default "" | split row "," | each { |s| $s | str trim } | where { |it| $it != "" }
}

# Internal helper: normalize a manifest package entry (string or list) into list<string>
export def normalize-pkg-list [raw: any]: nothing -> list<string> {
    if (($raw | describe) starts-with "list") {
        $raw | where { |p| ($p != null) and ($p != "") } | each { |p| $p | into string }
    } else if ($raw != null) and ($raw != "") {
        [($raw | into string)]
    } else {
        []
    }
}

# Single-quote escape a string for safe embedding in a PowerShell -Command expression
def ps-quote [s: string]: nothing -> string {
    "'" + ($s | str replace --all "'" "''") + "'"
}

def is-valid-ps-version [ver: string]: nothing -> bool {
    ($ver != "") and ($ver =~ ('^' + $PS_VER_PART + '$'))
}

# Validate and normalize a NuGet version range (e.g. `[1.2.3]`, `[1.0.0,2.0.0)`, `[5.0.0,)`)
def normalize-nuget-range [raw: string]: nothing -> string {
    let s = ($raw | str trim)
    let n = ($s | str length)
    if $n < 3 {
        return ""
    }
    let open = ($s | str substring 0..0)
    let close = ($s | str substring ($n - 1)..($n - 1))
    if not (($open in ["[", "("]) and ($close in ["]", ")"])) {
        return ""
    }
    let inner = ($s | str substring 1..<($n - 1))
    if not ($inner | str contains ",") {
        let v = ($inner | str trim)
        if ($open == "[") and ($close == "]") and (is-valid-ps-version $v) {
            return ("[" + $v + "]")
        }
        return ""
    }
    let parts = ($inner | split row ",")
    if ($parts | length) != 2 {
        return ""
    }
    let lo = ($parts.0 | str trim)
    let hi = ($parts.1 | str trim)
    if ($lo == "") and ($hi == "") {
        return ""
    }
    if ($lo != "") and (not (is-valid-ps-version $lo)) {
        return ""
    }
    if ($hi != "") and (not (is-valid-ps-version $hi)) {
        return ""
    }
    $open + $lo + "," + $hi + $close
}

# Parse and strictly validate a psgallery manifest entry (`Name`, `Name@1.2.3`, `Name@>=5.0.0`, `Name@[1.0.0,2.0.0)`)
# into `{ name, version, nuget_range }`. Raises on invalid or unsafe characters to prevent command injection.
export def parse-psgallery-spec [spec: string]: nothing -> record<name: string, version: string, nuget_range: string> {
    if ($spec == "") {
        error make { msg: "Invalid empty psgallery module specifier" }
    }
    let parts = ($spec | split row "@")
    if ($parts | length) > 2 {
        error make { msg: $"Invalid psgallery module specifier '($spec)'" }
    }
    let name = $parts.0
    if not ($name =~ '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
        error make { msg: $"Invalid psgallery module name in '($spec)'" }
    }
    let ver = if ($parts | length) == 2 { $parts.1 } else { "" }
    if ($ver == "") or ($ver == "latest") {
        return { name: $name, version: $ver, nuget_range: "" }
    }
    let nuget_range = if ($ver | str starts-with ">=") {
        let v = ($ver | str substring 2..)
        if not (is-valid-ps-version $v) {
            error make { msg: $"Invalid psgallery version specifier in '($spec)'" }
        }
        "[" + $v + ",)"
    } else if ($ver | str starts-with ">") {
        let v = ($ver | str substring 1..)
        if not (is-valid-ps-version $v) {
            error make { msg: $"Invalid psgallery version specifier in '($spec)'" }
        }
        "(" + $v + ",)"
    } else if ($ver | str starts-with "<=") {
        let v = ($ver | str substring 2..)
        if not (is-valid-ps-version $v) {
            error make { msg: $"Invalid psgallery version specifier in '($spec)'" }
        }
        "(," + $v + "]"
    } else if ($ver | str starts-with "<") {
        let v = ($ver | str substring 1..)
        if not (is-valid-ps-version $v) {
            error make { msg: $"Invalid psgallery version specifier in '($spec)'" }
        }
        "(," + $v + ")"
    } else if ($ver | str starts-with "[") or ($ver | str starts-with "(") {
        let r = (normalize-nuget-range $ver)
        if ($r == "") {
            error make { msg: $"Invalid psgallery NuGet version range in '($spec)'" }
        }
        $r
    } else if (is-valid-ps-version $ver) {
        "[" + $ver + "]"
    } else {
        error make { msg: $"Invalid psgallery version specifier in '($spec)'" }
    }
    { name: $name, version: $ver, nuget_range: $nuget_range }
}

# Build safe argv for installing a single PSGallery module via PSResourceGet
export def psgallery-install-argv [spec: string]: nothing -> list<string> {
    let { name: $name, nuget_range: $nuget_range } = (parse-psgallery-spec $spec)
    let ver_arg = if ($nuget_range != "") { " -Version " + (ps-quote $nuget_range) } else { "" }
    let pre_arg = if ($nuget_range | str contains "-") { " -Prerelease" } else { "" }
    let cmd = "Install-PSResource -Name " + (ps-quote $name) + $ver_arg + $pre_arg + " -Scope CurrentUser -TrustRepository -AcceptLicense -ErrorAction Stop"
    ["pwsh", "-NoProfile", "-NonInteractive", "-Command", $cmd]
}

# Build safe argv for uninstalling a single PSGallery module via PSResourceGet
def psgallery-uninstall-argv [spec: string]: nothing -> list<string> {
    let { name: $name, nuget_range: $nuget_range } = (parse-psgallery-spec $spec)
    let ver_arg = if ($nuget_range != "") { " -Version " + (ps-quote $nuget_range) } else { "" }
    let pre_arg = if ($nuget_range | str contains "-") { " -Prerelease" } else { "" }
    let cmd = "Uninstall-PSResource -Name " + (ps-quote $name) + $ver_arg + $pre_arg + " -Scope CurrentUser -Confirm:$false -ErrorAction Stop"
    ["pwsh", "-NoProfile", "-NonInteractive", "-Command", $cmd]
}

# Internal helper: build safe argv for probing a single PSGallery module via PSResourceGet
export def psgallery-probe-argv [spec: string]: nothing -> list<string> {
    let { name: $name, nuget_range: $nuget_range } = (parse-psgallery-spec $spec)
    let ver_arg = if ($nuget_range != "") { " -Version " + (ps-quote $nuget_range) } else { "" }
    let pre_arg = if ($nuget_range | str contains "-") { " -Prerelease" } else { "" }
    let cmd = "$r = Find-PSResource -Name " + (ps-quote $name) + $ver_arg + $pre_arg + " -Repository PSGallery -ErrorAction Stop; if (-not $r) { exit 44 }; $r | Select-Object -First 1 -ExpandProperty Name"
    ["pwsh", "-NoProfile", "-NonInteractive", "-Command", $cmd]
}

# RFC-030 / RFC-044: package uninstallation command as argv list
export def pkg-uninstall-argv [mgr: string, pkg: string]: nothing -> list<string> {
    match $mgr {
        "uv" => ["uv", "tool", "uninstall", $pkg],
        "mise" => ["mise", "uninstall", $pkg],
        "pnpm" => ["pnpm", "remove", "-g", $pkg],
        "cargo" => ["cargo", "uninstall", $pkg],
        "pacman" => ["sudo", "pacman", "-R", "--noconfirm", $pkg],
        "paru" => ["paru", "-R", "--noconfirm", $pkg],
        "apt" => ["sudo", "apt-get", "remove", "-y", $pkg],
        "dnf" => ["sudo", "dnf", "remove", "-y", $pkg],
        "zypper" => ["sudo", "zypper", "remove", "-y", $pkg],
        "brew" => ["brew", "uninstall", $pkg],
        "winget" => ["winget", "uninstall", "--exact", $pkg],
        "scoop" => ["scoop", "uninstall", $pkg],
        "psgallery" => (psgallery-uninstall-argv $pkg),
        _ => [$mgr, "uninstall", $pkg]
    }
}

# Installed packages from a user-space manager listing as {name, version, requested}
# (`requested` is the version mise was asked for); unparseable output yields []
export def parse-installed-pkgs [mgr: string, text: string]: nothing -> list<record<name: string, version: string, requested: string>> {
    match $mgr {
        "cargo" | "uv" => {
            # `ripgrep v14.1.0:` / `ruff v0.5.0`; binaries follow as indented or `- ` lines
            $text | lines
            | where { |l| not (($l starts-with " ") or ($l starts-with "\t") or ($l starts-with "-")) }
            | parse --regex '^(?<name>\S+) v(?<version>[^\s:]+)'
            | each { |r| { name: $r.name, version: $r.version, requested: "" } }
        },
        "pnpm" => {
            let data = (try { $text | from json } catch { null })
            let roots = if (($data | describe) =~ '^(list|table)') { $data } else { [] }
            $roots | each { |root|
                let deps = ($root | get -o dependencies | default {})
                if (($deps | describe) starts-with "record") {
                    $deps | transpose name info | each { |d|
                        { name: $d.name, version: ($d.info | get -o version | default "" | into string), requested: "" }
                    }
                } else { [] }
            } | flatten
        },
        "mise" => {
            let data = (try { $text | from json } catch { null })
            if not (($data | describe) starts-with "record") {
                return []
            }
            $data | transpose name entries | each { |t|
                $t.entries | where { |e| ($e | get -o installed | default false) == true } | each { |e|
                    {
                        name: $t.name,
                        version: ($e | get -o version | default "" | into string),
                        requested: ($e | get -o requested_version | default "" | into string)
                    }
                }
            } | flatten
        },
        "psgallery" => {
            let trimmed = ($text | str trim)
            if $trimmed == "" {
                return []
            }
            let data = (try { $trimmed | from json } catch { null })
            let desc = ($data | describe)
            let rows = if ($desc starts-with "record") {
                [$data]
            } else if (($desc starts-with "list") or ($desc starts-with "table")) {
                $data
            } else {
                []
            }
            $rows | where { |it| ($it | describe) starts-with "record" } | each { |r|
                let name = ($r | get -o Name | default ($r | get -o name | default "") | into string | str trim)
                let ver_raw = ($r | get -o Version | default ($r | get -o version | default ""))
                let ver_base = if ($ver_raw == null) { "" } else { $ver_raw | into string | str trim }
                let pre = ($r | get -o Prerelease | default ($r | get -o prerelease | default "") | into string | str trim)
                let version = if ($pre != "") and ($ver_base != "") and (not ($ver_base | str contains "-")) {
                    $ver_base + "-" + $pre
                } else {
                    $ver_base
                }
                { name: $name, version: $version, requested: "" }
            } | where { |r| $r.name != "" }
        },
        _ => []
    }
}

# Compare two SemVer / System.Version strings (`a` vs `b`), returning -1, 0, or 1
def compare-ps-version [a: string, b: string]: nothing -> int {
    let a_split = ($a | split row -n 2 "-")
    let b_split = ($b | split row -n 2 "-")
    let a_core = ($a_split.0 | split row "." | each { |x| try { $x | into int } catch { 0 } })
    let b_core = ($b_split.0 | split row "." | each { |x| try { $x | into int } catch { 0 } })
    let max_len = ([$a_core $b_core] | each { |l| $l | length } | math max)
    let pad_len = if $max_len < 4 { 4 } else { $max_len }
    for i in 0..<$pad_len {
        let av = ($a_core | get -o $i | default 0)
        let bv = ($b_core | get -o $i | default 0)
        if $av < $bv { return (-1) }
        if $av > $bv { return 1 }
    }
    let a_pre = if ($a_split | length) > 1 { $a_split.1 } else { "" }
    let b_pre = if ($b_split | length) > 1 { $b_split.1 } else { "" }
    if ($a_pre == $b_pre) { return 0 }
    if ($a_pre == "") { return 1 }
    if ($b_pre == "") { return (-1) }
    let ap_parts = ($a_pre | split row ".")
    let bp_parts = ($b_pre | split row ".")
    let min_p = ([($ap_parts | length) ($bp_parts | length)] | math min)
    for i in 0..<$min_p {
        let ap = ($ap_parts | get $i)
        let bp = ($bp_parts | get $i)
        if $ap == $bp { continue }
        let a_num = ($ap =~ '^[0-9]+$')
        let b_num = ($bp =~ '^[0-9]+$')
        if $a_num and $b_num {
            let ai = ($ap | into int)
            let bi = ($bp | into int)
            if $ai < $bi { return (-1) }
            if $ai > $bi { return 1 }
        } else if $a_num {
            return (-1)
        } else if $b_num {
            return 1
        } else {
            let al = ($ap | str lowercase)
            let bl = ($bp | str lowercase)
            if $al < $bl { return (-1) }
            if $al > $bl { return 1 }
        }
    }
    if ($ap_parts | length) < ($bp_parts | length) { -1 } else if ($ap_parts | length) > ($bp_parts | length) { 1 } else { 0 }
}

# Whether an installed version satisfies a normalized NuGet version range
def psgallery-range-matches [range: string, version: string]: nothing -> bool {
    if ($range == "") { return true }
    if ($version == "") { return false }
    let norm = (normalize-nuget-range $range)
    if ($norm == "") { return false }
    let n = ($norm | str length)
    let min_inc = ($norm | str starts-with "[")
    let max_inc = ($norm | str ends-with "]")
    let inner = ($norm | str substring 1..<($n - 1))
    if not ($inner | str contains ",") {
        return ((compare-ps-version $version $inner) == 0)
    }
    let parts = ($inner | split row ",")
    let lo = $parts.0
    let hi = $parts.1
    let lo_ok = if ($lo == "") {
        true
    } else {
        let c = (compare-ps-version $version $lo)
        if $min_inc { $c >= 0 } else { $c > 0 }
    }
    let hi_ok = if ($hi == "") {
        true
    } else {
        let c = (compare-ps-version $version $hi)
        if $max_inc { $c <= 0 } else { $c < 0 }
    }
    $lo_ok and $hi_ok
}

# Split `name@version` at the last `@` that does not open a scope (`@scope/pkg`, `npm:@scope/pkg`)
export def split-pkg-spec [spec: string]: nothing -> record<name: string, version: string> {
    let idx = ($spec | str index-of --end "@")
    if ($idx <= 0) {
        return { name: $spec, version: "" }
    }
    if (($spec | str substring ($idx - 1)..($idx - 1)) in [":", "/"]) {
        return { name: $spec, version: "" }
    }
    { name: ($spec | str substring 0..<$idx), version: ($spec | str substring ($idx + 1)..) }
}

# PEP 503 normalized Python package name
def pep503-name [name: string]: nothing -> string {
    $name | str lowercase | str replace --all --regex '[-_.]+' "-"
}

# `ruff`, `ruff[extra]`, `ruff==0.5.0`, `ruff@0.5.0`; range specifiers (`>=`) do not pin a version
export def uv-pkg-spec [spec: string]: nothing -> record<name: string, version: string> {
    let m = ($spec | parse --regex '^(?<name>[A-Za-z0-9][A-Za-z0-9._-]*)(?:\[[^\]]*\])?\s*(?:(?:==|@)\s*(?<version>[^\s,;]+))?')
    if ($m | is-empty) {
        return { name: (pep503-name $spec), version: "" }
    }
    let r = ($m | first)
    { name: (pep503-name $r.name), version: ($r.version | default "") }
}

# A requested version is met by an exact version, mise's requested version or a `<want>.` prefix
def pkg-version-matches [want: string, have: record]: nothing -> bool {
    ($want in ["", "latest"]) or ($want == $have.version) or ($want == $have.requested) or ($have.version | str starts-with $"($want).")
}

# Whether the package spec of a user-space manager is satisfied by its installed listing
export def pkg-spec-installed [mgr: string, spec: string, installed: list]: nothing -> bool {
    if ($mgr == "psgallery") {
        let want = (parse-psgallery-spec $spec)
        let want_name = ($want.name | str lowercase)
        return ($installed | any { |p|
            (($p.name | str lowercase) == $want_name) and (psgallery-range-matches $want.nuget_range $p.version)
        })
    }
    let want = if ($mgr == "uv") { uv-pkg-spec $spec } else { split-pkg-spec $spec }
    $installed | any { |p|
        let name = if ($mgr == "uv") { pep503-name $p.name } else { $p.name }
        ($name == $want.name) and (pkg-version-matches $want.version $p)
    }
}

# Kill a job and its whole process tree. The pids are read from `job list` strictly
# BEFORE `job kill`: afterwards the entry is gone and child processes would be orphaned.
def kill-job-tree [jid: int]: nothing -> nothing {
    let pids = (try { job list | where id == $jid | get -o 0.pids | default [] } catch { [] })
    if ($nu.os-info.family == "windows") {
        for pid in $pids {
            try { ^taskkill /T /F /PID ($pid | into string) | complete | ignore } catch { }
        }
    } else {
        for pid in $pids {
            try { ^pkill -KILL -P ($pid | into string) | complete | ignore } catch { }
            try { ^kill -KILL ($pid | into string) | complete | ignore } catch { }
        }
    }
    try { job kill $jid | ignore } catch { }
}

# Run an external command (argv form) with an optional timeout in seconds (<= 0: no timeout,
# runs inline without `job spawn`). On timeout the process tree is killed and
# { exit_code: 124, timed_out: true } is returned.
export def run-with-timeout [
    argv: list<string>
    timeout_sec: int
    --label: string = ""
    --no-tty-progress
    --soft-fail
    --ok-codes: list<int> = [0]
]: nothing -> record {
    let bin = ($argv | first)
    let args = ($argv | skip 1)
    if $label == "" {
        if $timeout_sec <= 0 {
            return (try {
                ^$bin ...$args | complete
            } catch { |e|
                { exit_code: 127, stdout: "", stderr: $e.msg }
            } | insert timed_out false)
        }
        # A unique tag is required: a killed job still delivers its result later, and an
        # untagged `job recv` in the next call would receive that stale message.
        let tag = (random int 1..1000000000)
        let jid = (job spawn {
            let r = (try {
                ^$bin ...$args | complete
            } catch { |e|
                { exit_code: 127, stdout: "", stderr: $e.msg }
            })
            $r | job send 0 --tag $tag
        })
        return (try {
            job recv --tag $tag --timeout ($timeout_sec * 1sec) | insert timed_out false
        } catch { |e|
            let is_timeout = (
                (($e.debug? | default "") | str contains "RecvTimeout")
                or (($e.msg? | default "") | str contains "No message was received")
            )
            let still_running = (try { job list | any { |j| $j.id == $jid } } catch { false })
            if $is_timeout and $still_running {
                kill-job-tree $jid
                { exit_code: 124, stdout: "", stderr: $"timed out after ($timeout_sec)s", timed_out: true }
            } else if $is_timeout {
                let late = (try { job recv --tag $tag --timeout 50ms } catch { null })
                if $late != null {
                    $late | insert timed_out false
                } else {
                    kill-job-tree $jid
                    error make $e
                }
            } else {
                kill-job-tree $jid
                error make $e
            }
        })
    }

    let use_tty = (not $no_tty_progress) and (is-tty-progress)
    let tag = (random int 1..1000000000)
    let start_ts = (date now)

    let out_log = (mktemp -t --suffix .log ygg-proc-XXXXXX)
    let err_log = (try {
        mktemp -t --suffix .log ygg-proc-XXXXXX
    } catch { |e|
        try { rm -f $out_log } catch { }
        error make $e
    })

    let jid = (try {
        if not $use_tty {
            print -e $"($label)..."
        }
        job spawn {
            let r = (with-env {
                PYTHONUNBUFFERED: ($env.PYTHONUNBUFFERED? | default "1")
                COMPOSE_PROGRESS: ($env.COMPOSE_PROGRESS? | default "plain")
            } {
                try {
                    ^$bin ...$args o> $out_log e> $err_log
                    { exit_code: 0, spawn_err: "" }
                } catch { |e|
                    let code = ($env.LAST_EXIT_CODE? | default 1)
                    let missing = (which $bin | is-empty)
                    let spawn_err = if (not $missing) and ($e.msg == "External command had a non-zero exit code") { "" } else { $e.msg }
                    {
                        exit_code: (if $missing { 127 } else if $code == 0 { 1 } else { $code })
                        spawn_err: $spawn_err
                    }
                }
            })
            $r | job send 0 --tag $tag
        }
    } catch { |e|
        try { rm -f $out_log } catch { }
        try { rm -f $err_log } catch { }
        error make $e
    })

    mut res: any = null
    mut timed_out = false
    mut tick = 0

    try {
        loop {
            let msg = (try {
                job recv --tag $tag --timeout 250ms
            } catch {
                null
            })
            if $msg != null {
                $res = $msg
                break
            }
            let elapsed_dur = ((date now) - $start_ts)
            let elapsed_sec = ($elapsed_dur / 1sec | math floor | into int)
            if ($timeout_sec > 0) and ($elapsed_sec >= $timeout_sec) {
                $timed_out = true
                kill-job-tree $jid
                break
            }
            if $use_tty {
                let spinner = ($SPINNER_FRAMES | get ($tick mod ($SPINNER_FRAMES | length)))
                let tail = (read-progress-tail $err_log $out_log)
                let line = (format-progress-line $spinner $label $tail $elapsed_sec (term-columns))
                print -e -n $"\r\x1b[2K($line)"
            }
            $tick = $tick + 1
        }
    } catch { |e|
        kill-job-tree $jid
        progress-clear-line
        try { rm -f $out_log } catch { }
        try { rm -f $err_log } catch { }
        error make $e
    }

    let stdout_str = (try { open --raw $out_log } catch { "" })
    let raw_stderr = (try { open --raw $err_log } catch { "" })
    try { rm -f $out_log } catch { }
    try { rm -f $err_log } catch { }

    let elapsed_float = (((date now) - $start_ts) / 1sec)
    if $use_tty {
        progress-clear-line
    }

    if $timed_out {
        print -e (format-progress-done "timeout" $label $elapsed_float)
        let timeout_msg = $"timed out after ($timeout_sec)s"
        let trimmed_err = ($raw_stderr | str trim -r)
        return {
            exit_code: 124
            stdout: $stdout_str
            stderr: (if $trimmed_err != "" { $"($trimmed_err)\n($timeout_msg)" } else { $timeout_msg })
            timed_out: true
        }
    }

    let exit_code = ($res.exit_code? | default 1)
    let spawn_err = ($res.spawn_err? | default "")
    let stderr_str = if $raw_stderr != "" { $raw_stderr } else { $spawn_err }
    let status = if ($exit_code in $ok_codes) { "ok" } else if $soft_fail { "warn" } else { "fail" }
    print -e (format-progress-done $status $label $elapsed_float)

    {
        exit_code: $exit_code
        stdout: $stdout_str
        stderr: $stderr_str
        timed_out: false
    }
}
